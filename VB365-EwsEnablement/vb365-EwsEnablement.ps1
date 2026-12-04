<#
.SYNOPSIS
    Adds the Exchange Online Application ID used by Veeam Backup for Microsoft 365 (VB365)
    to the EwsAllowedAppIDs allow list in Exchange Online, without overwriting existing entries.

    Two modes are offered at start:
      [1] Existing VB365 organization  - the Application ID is read from VB365.
      [2] New organization registration - the organization is not yet added to VB365, so the
          Application ID is selected from the app registrations / service principals in Entra ID.

    This script was created with the assistance of an AI coding tool (Claude/Anthropic).
    Review and test it in a lab environment before relying on it in production; provided
    as-is, with no warranty.

.NOTES
    Author: David Bewernick
    Last Modification Date: 2026-12-04
    License: MIT

.PARAMETER ArchiverModulePath
    Path to the root Veeam.Archiver.PowerShell.dll of the VB365 install. Importing by DLL
    path loads the module natively in-process. Importing by module name instead goes through
    the pwsh 7 Windows PowerShell compatibility/implicit-remoting layer, which is known to
    silently drop -Confirm:$false on some VB365 cmdlets. The .psd1 manifest under
    Veeam.Archiver.PowerShell\ loads an outdated module version (6.0) on current VB365 builds.
    Only used in mode 1 (existing organization).
#>

#Requires -Version 7.0

[CmdletBinding()]
param(
    [string]$ArchiverModulePath = 'C:\Program Files\Veeam\Backup365\Veeam.Archiver.PowerShell.dll'
)

#region Helper functions

# Pattern matching modules bundled inside the VB365 install folder (e.g. its own copy of
# ExchangeOnlineManagement). Those copies must not be used; the official module is loaded instead.
$vb365BundledPathPattern = '\\Veeam\\Backup365\\'

function Read-YesNo {
    param(
        [Parameter(Mandatory)][string]$Prompt,
        [System.ConsoleColor]$Color
    )
    # Only pass a color when one was given: [Console]::ForegroundColor can be -1 in some hosts
    # (e.g. redirected output), which makes Write-Host fail and hides the prompt text.
    $colorArgs = @{}
    if ($PSBoundParameters.ContainsKey('Color')) { $colorArgs.ForegroundColor = $Color }
    do {
        Write-Host "$Prompt (y/n): " @colorArgs -NoNewline
        $answer = Read-Host
    } until ($answer -match '^[yYnN]$')
    return $answer -match '^[yY]$'
}

function Read-Index {
    param(
        [Parameter(Mandatory)][string]$Prompt,
        [Parameter(Mandatory)][int]$Count,
        [int]$Start = 0
    )
    $index = -1
    do {
        $selection = Read-Host $Prompt
    } until ([int]::TryParse($selection, [ref]$index) -and $index -ge $Start -and $index -lt ($Start + $Count))
    return $index
}

function Import-StandaloneModule {
    # Ensures the official (PSGallery) copy of a module is imported, never the copy bundled with VB365.
    # Installs it for the current user if no standalone copy is available.
    param([Parameter(Mandatory)][string]$Name)

    $loaded = Get-Module -Name $Name
    if ($loaded -and $loaded.Path -match $vb365BundledPathPattern) {
        Write-Warning "$Name is currently loaded from the VB365-bundled copy ('$($loaded.Path)'). Removing it so the official module can be loaded instead."
        Remove-Module -Name $Name -Force
        $loaded = $null
    }
    if ($loaded) { return }

    $findStandalone = {
        Get-Module -Name $Name -ListAvailable |
            Where-Object { $_.Path -notmatch $vb365BundledPathPattern } |
            Sort-Object Version -Descending |
            Select-Object -First 1
    }

    $module = & $findStandalone
    if (-not $module) {
        Write-Host "No standalone $Name module found. Installing the official module from PSGallery..." -ForegroundColor Yellow
        Install-Module -Name $Name -Scope CurrentUser -Force -ErrorAction Stop
        $module = & $findStandalone
    }

    Import-Module $module.Path -ErrorAction Stop
}

function Import-Vb365Module {
    if (-not (Get-Module -Name Veeam.Archiver.PowerShell)) {
        if (-not (Test-Path $ArchiverModulePath)) {
            throw "Veeam.Archiver.PowerShell.dll not found at '$ArchiverModulePath'. Set -ArchiverModulePath to its location."
        }
        Import-Module $ArchiverModulePath -ErrorAction Stop
    }
}

function Test-ModulesLoaded {
    # Prints the load state of each module; stops the script if any is missing.
    param([Parameter(Mandatory)][string[]]$Names)

    $missing = @($Names | Where-Object { -not (Get-Module -Name $_) })
    if ($missing.Count -eq 0) {
        Write-Host "Modules loaded successfully: $($Names -join ', ')." -ForegroundColor Green
        return
    }
    $status = ($Names | ForEach-Object { "   ${_} loaded: $([bool](Get-Module -Name $_))" }) -join "`n"
    throw "PowerShell module load check failed:`n$status"
}

function Get-AppIdFromVb365 {
    # Mode 1: select an existing VB365 organization and return its Exchange Online Application ID.
    try {
        $organizations = @(Get-VBOOrganization -ErrorAction Stop)
    } catch {
        $vbServer = Read-Host "Not connected to VB365. Enter VB365 server name to connect"
        Connect-VBOServer -Server $vbServer -ErrorAction Stop
        $organizations = @(Get-VBOOrganization)
    }

    if ($organizations.Count -eq 0) {
        Write-Warning "No organizations found in VB365."
        return $null
    }

    Write-Host "`nAvailable VB365 organizations:" -ForegroundColor Cyan
    for ($i = 0; $i -lt $organizations.Count; $i++) {
        Write-Host "  [$i] $($organizations[$i].Name)"
    }

    $org = $organizations[(Read-Index -Prompt "`nSelect organization number" -Count $organizations.Count)]
    $appId = $org.Office365ExchangeConnectionSettings.ApplicationId

    if ([string]::IsNullOrWhiteSpace($appId)) {
        Write-Warning "Organization '$($org.Name)' has no Exchange Online Application ID. Nothing to do."
        return $null
    }

    return [pscustomobject]@{ Name = "VB365 organization '$($org.Name)'"; AppId = [string]$appId }
}

function Get-AppIdFromEntra {
    # Mode 2: select an app registration / service principal from Entra ID and return its Application ID.

    # AuditLog.Read.All is only needed for the "last modified" timestamps (Entra ID keeps no
    # last-modified property on applications). If it cannot be granted, continue without it.
    $auditAvailable = $true
    try {
        Connect-MgGraph -Scopes 'Application.Read.All', 'AuditLog.Read.All' -NoWelcome -ErrorAction Stop
    } catch {
        Write-Warning "Could not connect to Microsoft Graph with AuditLog.Read.All ($($_.Exception.Message)). Retrying with Application.Read.All only; last modified timestamps will not be shown."
        $auditAvailable = $false
        Connect-MgGraph -Scopes 'Application.Read.All' -NoWelcome -ErrorAction Stop
    }

    $nameFilter = $null
    if (Read-YesNo "`nFilter the applications by name?") {
        do {
            $nameFilter = (Read-Host "Enter the name or part of the name").Trim()
        } until ($nameFilter)
    }

    Write-Host "`nReading app registrations and service principals from Entra ID..." -ForegroundColor Yellow

    $apps = [System.Collections.Generic.List[object]]::new()

    foreach ($app in Get-MgApplication -All -Property 'Id', 'AppId', 'DisplayName', 'CreatedDateTime' -ErrorAction Stop) {
        $apps.Add([pscustomobject]@{
            ObjectId    = $app.Id
            DisplayName = $app.DisplayName
            AppId       = $app.AppId
            Type        = 'App registration'
            Created     = $app.CreatedDateTime
            Modified    = $null
        })
    }

    # Service principals cover apps registered in another tenant (multi-tenant apps).
    # Microsoft first-party service principals and those already listed as app registrations are skipped.
    $microsoftTenantId = 'f8cdef31-a31e-4b4a-93e4-5f571e91255a'
    $knownAppIds = [System.Collections.Generic.HashSet[string]]::new([string[]]@($apps.AppId), [System.StringComparer]::OrdinalIgnoreCase)

    foreach ($sp in Get-MgServicePrincipal -All -Property 'Id', 'AppId', 'DisplayName', 'AppOwnerOrganizationId', 'ServicePrincipalType' -ErrorAction Stop) {
        if ($sp.ServicePrincipalType -ne 'Application') { continue }
        if ($sp.AppOwnerOrganizationId -eq $microsoftTenantId) { continue }
        if (-not $knownAppIds.Add($sp.AppId)) { continue }
        $apps.Add([pscustomobject]@{
            ObjectId    = $sp.Id
            DisplayName = $sp.DisplayName
            AppId       = $sp.AppId
            Type        = 'Service principal'
            Created     = $null   # service principals have no created timestamp; taken from the audit log if present
            Modified    = $null
        })
    }

    $candidates = $apps
    if ($nameFilter) {
        $pattern = "*$([WildcardPattern]::Escape($nameFilter))*"
        $candidates = $apps | Where-Object { $_.DisplayName -like $pattern }
    }
    $candidates = @($candidates | Sort-Object DisplayName)

    if ($candidates.Count -eq 0) {
        if ($nameFilter) {
            Write-Warning "No applications found in Entra ID with a name containing '$nameFilter'."
        } else {
            Write-Warning "No applications found in Entra ID."
        }
        return $null
    }

    # Last modified (and service principal created) timestamps from the directory audit log.
    # One query for all ApplicationManagement events; the log only covers its retention period
    # (7 days for Entra ID Free, 30 days for P1/P2).
    if ($auditAvailable) {
        Write-Host "Reading application changes from the Entra ID audit log..." -ForegroundColor Yellow
        try {
            $byObjectId = @{}
            foreach ($c in $candidates) { $byObjectId[$c.ObjectId] = $c }

            $events = Get-MgAuditLogDirectoryAudit -All -Filter "category eq 'ApplicationManagement'" -ErrorAction Stop
            foreach ($e in $events) {
                if ($e.Result -ne 'success' -or -not $e.ActivityDateTime) { continue }
                $isUpdate = $e.ActivityDisplayName -like 'Update application*' -or $e.ActivityDisplayName -like 'Update service principal*'
                $isSpAdd  = $e.ActivityDisplayName -eq 'Add service principal'
                if (-not ($isUpdate -or $isSpAdd)) { continue }

                foreach ($target in $e.TargetResources) {
                    $c = $byObjectId[$target.Id]
                    if (-not $c) { continue }
                    if ($isUpdate -and (-not $c.Modified -or $e.ActivityDateTime -gt $c.Modified)) {
                        $c.Modified = $e.ActivityDateTime
                    }
                    if ($isSpAdd -and $c.Type -eq 'Service principal' -and -not $c.Created) {
                        $c.Created = $e.ActivityDateTime
                    }
                }
            }
        } catch {
            Write-Warning "Could not read the Entra ID audit log ($($_.Exception.Message)). Last modified timestamps will not be shown."
            $auditAvailable = $false
        }
    }

    $formatTime = {
        param($Value, [string]$Missing)
        if (-not $Value) { return $Missing }
        return ([datetime]$Value).ToUniversalTime().ToString('yyyy-MM-dd HH:mm') + ' UTC'
    }
    $notInLog = if ($auditAvailable) { 'not in audit log' } else { 'n/a' }

    Write-Host "`nAvailable Entra ID applications:" -ForegroundColor Cyan
    if ($auditAvailable) {
        Write-Host "  (Last modified is taken from the audit log and only covers its retention period, 7 days for Entra ID Free or 30 days for P1/P2.)" -ForegroundColor DarkGray
    }
    for ($i = 0; $i -lt $candidates.Count; $i++) {
        $c = $candidates[$i]
        Write-Host ("  [{0}] {1}  ({2}, {3})" -f $i, $c.DisplayName, $c.AppId, $c.Type)
        Write-Host ("        Created: {0}   Last modified: {1}" -f (& $formatTime $c.Created $notInLog), (& $formatTime $c.Modified $notInLog)) -ForegroundColor DarkGray
    }

    $selected = $candidates[(Read-Index -Prompt "`nSelect application number" -Count $candidates.Count)]
    return [pscustomobject]@{ Name = "Entra ID application '$($selected.DisplayName)'"; AppId = [string]$selected.AppId }
}

function Split-AppIdList {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return @() }
    return @($Value -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
}

#endregion

#region Mode selection

Write-Host "`nWhat is this run for?" -ForegroundColor Cyan
Write-Host "  [1] Existing organization in Veeam Backup for Microsoft 365 (Application ID is read from VB365)"
Write-Host "  [2] New organization registration (organization not yet in VB365; Application ID is selected from Entra ID)"
$mode = Read-Index -Prompt "`nSelect option" -Count 2 -Start 1

#endregion

$vb365Used = $false
$graphUsed = $false

try {
    #region Load modules and determine the Application ID

    if ($mode -eq 1) {
        Write-Host "`nChecking, installing and importing Veeam.Archiver.PowerShell and ExchangeOnlineManagement modules if needed." -ForegroundColor Yellow
        Import-Vb365Module
        Import-StandaloneModule -Name ExchangeOnlineManagement
        Test-ModulesLoaded -Names 'Veeam.Archiver.PowerShell', 'ExchangeOnlineManagement'

        $vb365Used = $true
        $source = Get-AppIdFromVb365
    } else {
        # Graph is imported before ExchangeOnlineManagement: both ship MSAL (Microsoft.Identity.Client)
        # and the first one loaded wins, which avoids the common assembly conflict in this order.
        Write-Host "`nChecking, installing and importing Microsoft.Graph.Applications, Microsoft.Graph.Reports and ExchangeOnlineManagement modules if needed." -ForegroundColor Yellow
        Import-StandaloneModule -Name Microsoft.Graph.Applications
        Import-StandaloneModule -Name Microsoft.Graph.Reports
        Import-StandaloneModule -Name ExchangeOnlineManagement
        Test-ModulesLoaded -Names 'Microsoft.Graph.Authentication', 'Microsoft.Graph.Applications', 'Microsoft.Graph.Reports', 'ExchangeOnlineManagement'

        $graphUsed = $true
        $source = Get-AppIdFromEntra
    }

    if (-not $source) { return }
    $appId = $source.AppId

    Write-Host "`nSelected: $($source.Name)" -ForegroundColor Cyan
    Write-Host "Application ID: $appId" -ForegroundColor Yellow

    if (-not (Read-YesNo "`nContinue enabling EwsEnabled and adding this Application ID to the Exchange Online configuration?")) {
        return
    }

    #endregion

    #region Exchange Online: EwsEnabled and EwsAllowedAppIDs

    Connect-ExchangeOnline -ErrorAction Stop

    $orgConfig = Get-OrganizationConfig -ErrorAction Stop
    Write-Host "`nCurrent EwsEnabled status:"
    $orgConfig | Format-List EwsEnabled

    if (-not $orgConfig.EwsEnabled) {
        if (Read-YesNo "EwsEnabled is not set to `$true. Enable it now?" -Color Magenta) {
            Set-OrganizationConfig -EwsEnabled $true -ErrorAction Stop
            Write-Host "EwsEnabled set to `$true." -ForegroundColor Green
        }
    }

    $ewsPolicy = Get-OrganizationConfig -RetrieveEwsOperationAccessPolicy -ErrorAction Stop
    if ($null -eq $ewsPolicy) {
        throw "Get-OrganizationConfig -RetrieveEwsOperationAccessPolicy returned nothing. Cannot safely determine the current EwsAllowedAppIDs list."
    }
    Write-Host "`nCurrent EwsAllowedAppIDs:"
    $ewsPolicy | Format-List EwsAllowedAppIDs

    $currentAppIdList = Split-AppIdList $ewsPolicy.EwsAllowedAppIDs
    if ($currentAppIdList.Count -eq 0 -and -not (Read-YesNo "`nEwsAllowedAppIDs came back empty. Confirm this Exchange Online organization genuinely has no allow list entries yet (answering 'n' aborts without changing anything)" -Color Magenta)) {
        Write-Warning "Aborting: EwsAllowedAppIDs read as empty and this was not confirmed as genuine. Refusing to write, since that could silently wipe out an existing allow list."
        return
    }

    if ($currentAppIdList -contains $appId) {
        Write-Host "`nThe Application ID is already added to EwsAllowedAppIDs." -ForegroundColor Green
    } elseif (Read-YesNo "`nApplication ID $appId was not found in EwsAllowedAppIDs. Add it?" -Color Magenta) {
        $newAppIdsString = (@($currentAppIdList) + $appId) -join ','

        $setFailed = $false
        try {
            Set-OrganizationConfig -EwsAllowedAppIDs $newAppIdsString -ErrorAction Stop
        } catch {
            $setFailed = $true
            Write-Warning "Set-OrganizationConfig failed to update EwsAllowedAppIDs: $($_.Exception.Message)"
        }

        if (-not $setFailed) {
            $verifyList = Split-AppIdList (Get-OrganizationConfig -RetrieveEwsOperationAccessPolicy -ErrorAction Stop).EwsAllowedAppIDs
            if ($verifyList -contains $appId) {
                Write-Host "EwsAllowedAppIDs updated." -ForegroundColor Green
            } else {
                Write-Warning "Set-OrganizationConfig did not report an error, but Application ID $appId is not present in EwsAllowedAppIDs. It can take some time for the update to take effect or there was an issue during updating - verify manually."
            }
        }
    } else {
        Write-Host "Skipped adding the Application ID."
    }

    Write-Host "`nEwsAllowedAppIDs after update (verification):"
    (Get-OrganizationConfig -RetrieveEwsOperationAccessPolicy -ErrorAction Stop) | Format-List EwsAllowedAppIDs

    #endregion

    Write-Host "`nScript completed." -ForegroundColor Cyan
} finally {
    if (Get-Command Disconnect-ExchangeOnline -ErrorAction SilentlyContinue) {
        Disconnect-ExchangeOnline -Confirm:$false -ErrorAction SilentlyContinue
    }
    if ($graphUsed) {
        Disconnect-MgGraph -ErrorAction SilentlyContinue | Out-Null
    }
    if ($vb365Used) {
        Write-Host "Disconnecting from VB365..."
        Disconnect-VBOServer -ErrorAction SilentlyContinue
    }
}
