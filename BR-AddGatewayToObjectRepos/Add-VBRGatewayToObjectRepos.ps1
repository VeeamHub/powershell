<#
.SYNOPSIS
    Adds an additional gateway server to Veeam object storage repositories in bulk,
    while keeping all existing gateway servers. Guided, with dry run, pilot, verification and rollback.

.DESCRIPTION
    Veeam Backup & Replication 13.x

    IMPORTANT: Set-VBR*Repository -GatewayServer REPLACES the complete gateway list.
    A naive bulk change would therefore remove all existing gateways. This script reads the
    current gateway list of each repository, appends the new server and writes the complete
    list back.

    Workflow:
      1. Validate the gateway server (must exist as a managed server in VBR)
      2. Collect and filter object storage repositories
      3. Show the plan (incl. SOBR membership and a sorted gateway matrix)
         and save the current state as CSV (rollback baseline)
      4. Only with -Apply: confirmation, pilot repository, remaining repositories,
         verification per repository
      5. Rollback at any time via -RollbackCsv

    Without -Apply the script changes NOTHING (dry run).

    Scale-out backup repositories (SOBR) have no gateway setting of their own. For object
    storage extents, gateway list and connection mode are configured on the extent repository,
    which this script modifies. Archive tier extents (Get-VBRArchiveObjectStorageRepository)
    are NOT covered.

.PARAMETER GatewayName
    Name of the new gateway server, exactly as listed under Managed Servers (e.g. FQDN).

.PARAMETER RepositoryFilter
    Wildcard filter on the repository name. Default: *

.PARAMETER ServicePointFilter
    Optional wildcard filter on the service point, e.g. '*s3-cluster-a*' or '*10.0.0.10*'
    (useful if only one object storage cluster should get the new gateway).

.PARAMETER Apply
    Actually perform the changes. Without this switch: dry run only.

.PARAMETER NoPilot
    Skip the pilot repository (not recommended).

.PARAMETER Force
    Passes -Force to the Set cmdlet (suppresses Veeam warnings/prompts).

.PARAMETER RollbackCsv
    Path to a "*_Before.csv" created by this script. Restores the gateway lists recorded there.

.PARAMETER OutputPath
    Folder for transcript, plan, result and rollback CSV. Default: C:\Temp\VBR-GatewayChange

.EXAMPLE
    # 1. Dry run, review only
    .\Add-VBRGatewayToObjectRepos.ps1 -GatewayName gw05.lab.local

.EXAMPLE
    # 2. Dry run limited to one object storage endpoint
    .\Add-VBRGatewayToObjectRepos.ps1 -GatewayName gw05.lab.local -ServicePointFilter '*10.0.0.10*'

.EXAMPLE
    # 3. Apply (with pilot and confirmation prompts)
    .\Add-VBRGatewayToObjectRepos.ps1 -GatewayName gw05.lab.local -Apply

.EXAMPLE
    # 4. Rollback
    .\Add-VBRGatewayToObjectRepos.ps1 -RollbackCsv C:\Temp\VBR-GatewayChange\20261210-1015_Before.csv

.NOTES
    Author : Markus Hartmann
    Version: 1.0.0
    Tested : Veeam Backup & Replication 13.2, S3 compatible repositories (Object First Ootbi)
    Use at your own risk. Always run a dry run first.
#>

#Requires -Version 7.0

[CmdletBinding(DefaultParameterSetName = 'Change')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Change')]
    [string]$GatewayName,

    [Parameter(ParameterSetName = 'Change')]
    [string]$RepositoryFilter = '*',

    [Parameter(ParameterSetName = 'Change')]
    [string]$ServicePointFilter = '*',

    [Parameter(ParameterSetName = 'Change')]
    [switch]$Apply,

    [Parameter(ParameterSetName = 'Change')]
    [switch]$NoPilot,

    [switch]$Force,

    [Parameter(Mandatory, ParameterSetName = 'Rollback')]
    [string]$RollbackCsv,

    [string]$OutputPath = 'C:\Temp\VBR-GatewayChange'
)

$ErrorActionPreference = 'Stop'
$stamp = Get-Date -Format 'yyyyMMdd-HHmm'

# ---------------------------------------------------------------------------
# Helper functions
# ---------------------------------------------------------------------------
function Write-Step([string]$Text) {
    Write-Host ''
    Write-Host ('=' * 78) -ForegroundColor DarkCyan
    Write-Host "  $Text" -ForegroundColor Cyan
    Write-Host ('=' * 78) -ForegroundColor DarkCyan
}

function Confirm-Continue([string]$Question, [string]$Expected = 'YES') {
    $answer = Read-Host "$Question  [Type '$Expected' to continue]"
    return ($answer -ceq $Expected)
}

# Object type -> Set cmdlet. Only types whose cmdlet supports -GatewayServer are touched.
$SetCmdletMap = @{
    'VBRAmazonS3CompatibleRepository' = 'Set-VBRAmazonS3CompatibleRepository'
    'VBRAmazonS3Repository'           = 'Set-VBRAmazonS3Repository'
    'VBRAzureBlobRepository'          = 'Set-VBRAzureBlobRepository'
    'VBRGoogleCloudRepository'        = 'Set-VBRGoogleCloudRepository'
    'VBRIBMCloudRepository'           = 'Set-VBRIBMCloudRepository'
    'VBRWasabiRepository'             = 'Set-VBRWasabiRepository'
}

function Get-SetCmdlet($Repo) {
    $typeName = $Repo.GetType().Name
    if (-not $SetCmdletMap.ContainsKey($typeName)) { return $null }
    $cmd = Get-Command $SetCmdletMap[$typeName] -ErrorAction SilentlyContinue
    if (-not $cmd -or -not $cmd.Parameters.ContainsKey('GatewayServer')) { return $null }
    return $cmd.Name
}

# Determine the gateway property defensively (name may differ between object types/builds)
function Get-RepoGateways($Repo) {
    foreach ($p in 'GatewayServer', 'GatewayServers', 'Gateways') {
        if ($Repo.PSObject.Properties.Name -contains $p) {
            return [pscustomobject]@{ Found = $true; Hosts = @($Repo.$p | Where-Object { $_ }) }
        }
    }
    return [pscustomobject]@{ Found = $false; Hosts = @() }
}

function Get-RepoMode($Repo) {
    foreach ($p in 'ConnectionType', 'GatewayMode') {
        if ($Repo.PSObject.Properties.Name -contains $p) { return [string]$Repo.$p }
    }
    return 'Unknown'
}

function Get-RepoServicePoint($Repo) {
    if ($Repo.PSObject.Properties.Name -contains 'ServicePoint' -and $Repo.ServicePoint) { return [string]$Repo.ServicePoint }
    return ''
}

function Get-RepoById([guid]$Id) {
    Get-VBRObjectStorageRepository | Where-Object { $_.Id -eq $Id } | Select-Object -First 1
}

function Set-RepoGateways($Repo, [object[]]$Hosts) {
    $cmdName = Get-SetCmdlet $Repo
    if (-not $cmdName) { throw "No matching Set cmdlet for type $($Repo.GetType().Name)" }
    $splat = @{
        Repository     = $Repo
        ConnectionType = 'Gateway'
        GatewayServer  = $Hosts
    }
    if ($Force) { $splat.Force = $true }
    & $cmdName @splat | Out-Null
}

# ---------------------------------------------------------------------------
# Preparation: module, connection, logging
# ---------------------------------------------------------------------------
if (-not (Test-Path $OutputPath)) { New-Item -ItemType Directory -Path $OutputPath | Out-Null }
$logFile = Join-Path $OutputPath "${stamp}_Transcript.log"
Start-Transcript -Path $logFile | Out-Null

try {
    if (-not (Get-Module Veeam.Backup.PowerShell)) {
        Import-Module Veeam.Backup.PowerShell -DisableNameChecking -WarningAction SilentlyContinue
    }
    $session = Get-VBRServerSession -ErrorAction SilentlyContinue
    if (-not $session) {
        Write-Host 'No active VBR session, connecting to localhost ...' -ForegroundColor Yellow
        Connect-VBRServer -Server localhost
        $session = Get-VBRServerSession
    }
    Write-Host "Connected to: $($session.Server)  (User: $($session.User))" -ForegroundColor Green

    # =======================================================================
    # ROLLBACK MODE
    # =======================================================================
    if ($PSCmdlet.ParameterSetName -eq 'Rollback') {
        Write-Step "ROLLBACK from $RollbackCsv"
        # Only roll back repositories that were planned for change (Direct mode repos etc. stay untouched)
        $rows = @(Import-Csv $RollbackCsv -Delimiter ';' | Where-Object { $_.Action -eq 'ADD' })
        $rows | Format-Table RepoName, Mode, GatewayNames -AutoSize
        if (-not (Confirm-Continue "Reset gateway lists of $($rows.Count) repositories to this state?")) {
            Write-Host 'Aborted.' -ForegroundColor Yellow; return
        }
        $allServers = Get-VBRServer
        foreach ($r in $rows) {
            try {
                $repo = Get-RepoById ([guid]$r.RepoId)
                if (-not $repo) { Write-Warning "$($r.RepoName): no longer exists, skipped"; continue }
                $ids = @($r.GatewayIds -split ',' | Where-Object { $_ })
                $hosts = @($allServers | Where-Object { $ids -contains $_.Id.ToString() })
                if ($hosts.Count -ne $ids.Count) { Write-Warning "$($r.RepoName): not all gateway IDs found, skipped"; continue }
                Set-RepoGateways -Repo $repo -Hosts $hosts
                Write-Host "  [OK] $($r.RepoName) -> $($r.GatewayNames)" -ForegroundColor Green
            }
            catch { Write-Host "  [ERROR] $($r.RepoName): $($_.Exception.Message)" -ForegroundColor Red }
        }
        return
    }

    # =======================================================================
    # STEP 1: Validate gateway server
    # =======================================================================
    Write-Step "Step 1/4: Validate new gateway server ($GatewayName)"
    $newGw = @(Get-VBRServer -Name $GatewayName)
    if ($newGw.Count -ne 1) {
        throw "Server '$GatewayName' not found unambiguously (matches: $($newGw.Count)). Is the name exactly as listed under Managed Servers?"
    }
    $newGw = $newGw[0]
    Write-Host "Found: $($newGw.Name)  Type: $($newGw.Type)  Id: $($newGw.Id)" -ForegroundColor Green
    Write-Host ''
    Write-Host 'Please verify manually (NOT checked by this script):' -ForegroundColor Yellow
    Write-Host '  - The gateway can reach all object storage endpoints (service points) via HTTPS/443'
    Write-Host '  - The object storage certificate is trusted on the gateway'
    Write-Host '  - Linux: same role/hardening as the existing gateways'

    # =======================================================================
    # STEP 2: Collect repositories
    # =======================================================================
    Write-Step 'Step 2/4: Read object storage repositories'
    $repos = @(Get-VBRObjectStorageRepository |
        Where-Object { $_.Name -like $RepositoryFilter -and (Get-RepoServicePoint $_) -like $ServicePointFilter } |
        Sort-Object Name)
    Write-Host "Repositories matching filter: $($repos.Count)"
    if ($repos.Count -eq 0) { Write-Host 'Nothing to do.' -ForegroundColor Yellow; return }

    # =======================================================================
    # STEP 3: Build plan + save current state
    # =======================================================================
    Write-Step 'Step 3/4: Plan and backup of current state'

    # SOBR membership (performance / capacity / archive tier)
    $sobrMap = @{}
    foreach ($sobr in @(Get-VBRBackupRepository -ScaleOut)) {
        foreach ($tier in @(
                @{ Prop = 'Extent';         Label = 'Performance' },
                @{ Prop = 'CapacityExtent'; Label = 'Capacity' },
                @{ Prop = 'ArchiveExtent';  Label = 'Archive' })) {
            if ($sobr.PSObject.Properties.Name -notcontains $tier.Prop) { continue }
            foreach ($ext in @($sobr.($tier.Prop) | Where-Object { $_ })) {
                $rid = $null
                if ($ext.PSObject.Properties.Name -contains 'Repository' -and $ext.Repository) { $rid = $ext.Repository.Id }
                if ($rid) { $sobrMap[$rid.ToString()] = "$($sobr.Name)/$($tier.Label)" }
            }
        }
    }

    $plan = foreach ($repo in $repos) {
        $gw   = Get-RepoGateways $repo
        $gw.Hosts = @($gw.Hosts | Sort-Object Name)
        $mode = Get-RepoMode $repo
        $cmd  = Get-SetCmdlet $repo
        $sobrInfo = if ($sobrMap.ContainsKey($repo.Id.ToString())) { $sobrMap[$repo.Id.ToString()] } else { '-' }

        $action = if (-not $cmd)                                  { 'SKIP: type not supported' }
                  elseif (-not $gw.Found)                         { 'SKIP: gateway property not readable' }
                  elseif ($mode -notmatch 'Gateway')              { 'SKIP: Direct mode' }
                  elseif ($gw.Hosts.Id -contains $newGw.Id)       { 'SKIP: already present' }
                  else                                            { 'ADD' }

        [pscustomobject]@{
            RepoName      = $repo.Name
            RepoId        = $repo.Id
            ObjectType    = $repo.GetType().Name
            ServicePoint  = Get-RepoServicePoint $repo
            SOBR          = $sobrInfo
            Mode          = $mode
            GatewayCount  = $gw.Hosts.Count
            GatewayNames  = ($gw.Hosts.Name -join ',')
            GatewayIds    = ($gw.Hosts.Id -join ',')
            Action        = $action
        }
    }

    $beforeCsv = Join-Path $OutputPath "${stamp}_Before.csv"
    $plan | Export-Csv $beforeCsv -Delimiter ';' -NoTypeInformation -Encoding UTF8
    $planCsv  = Join-Path $OutputPath "${stamp}_Plan.csv"
    $plan | Select-Object RepoName, SOBR, ObjectType, Mode, GatewayCount, Action | Export-Csv $planCsv -Delimiter ';' -NoTypeInformation -Encoding UTF8

    $plan | Format-Table RepoName, SOBR, Mode, GatewayCount, Action -AutoSize
    Write-Host 'Summary:' -ForegroundColor Cyan
    $plan | Group-Object Action | Sort-Object Name | ForEach-Object { Write-Host ("  {0,-38} {1,4}" -f $_.Name, $_.Count) }
    Write-Host ''
    Write-Host 'Distribution by SOBR/tier:' -ForegroundColor Cyan
    $plan | Group-Object SOBR | Sort-Object Name | ForEach-Object { Write-Host ("  {0,-38} {1,4}" -f $_.Name, $_.Count) }

    # Gateway matrix: host names sorted, one column per gateway combination
    $variants = @($plan | Where-Object Action -eq 'ADD' | Group-Object GatewayNames | Sort-Object Count -Descending)
    if ($variants.Count -gt 0) {
        $allGw = @($variants | ForEach-Object { $_.Name -split ',' } | Where-Object { $_ } | Sort-Object -Unique)
        $colW  = 12
        $nameW = [Math]::Max(30, ($allGw + $newGw.Name | Measure-Object -Property Length -Maximum).Maximum + 2)

        Write-Host ''
        Write-Host 'Gateway matrix (host names sorted, X = gateway active on repository):' -ForegroundColor Cyan
        $header = 'Gateway'.PadRight($nameW)
        for ($v = 0; $v -lt $variants.Count; $v++) { $header += ("V{0} ({1} repos)" -f ($v + 1), $variants[$v].Count).PadRight($colW + 4) }
        Write-Host "  $header"
        Write-Host ("  " + ('-' * $header.Length))

        foreach ($g in $allGw) {
            $line = $g.PadRight($nameW)
            $inAll = $true
            foreach ($var in $variants) {
                $has = ($var.Name -split ',') -contains $g
                if (-not $has) { $inAll = $false }
                $line += $(if ($has) { 'X' } else { '-' }).PadRight($colW + 4)
            }
            $color  = if ($inAll) { 'Gray' } else { 'Yellow' }
            $suffix = if ($inAll) { '' } else { '  <-- deviation' }
            Write-Host "  $line$suffix" -ForegroundColor $color
        }
        $newLine = $newGw.Name.PadRight($nameW)
        foreach ($var in $variants) { $newLine += '+'.PadRight($colW + 4) }
        Write-Host "  $newLine  <-- will be added" -ForegroundColor Green

        Write-Host ''
        for ($v = 0; $v -lt $variants.Count; $v++) {
            $names = @($variants[$v].Group.RepoName | Sort-Object)
            $list  = if ($names.Count -le 10) { $names -join ', ' } else { "$($names.Count) repos (see plan CSV)" }
            Write-Host ("  V{0}: {1}" -f ($v + 1), $list)
        }
        if ($variants.Count -gt 1) {
            Write-Host ''
            Write-Host 'Note: The script keeps each existing combination and only adds the new server.' -ForegroundColor Yellow
        }
    }

    Write-Host ''
    Write-Host "Current state (rollback baseline): $beforeCsv" -ForegroundColor Green
    Write-Host "Plan:                              $planCsv"   -ForegroundColor Green

    $todo = @($plan | Where-Object Action -eq 'ADD')
    if (-not $Apply) {
        Write-Host ''
        Write-Host 'DRY RUN: Nothing has been changed. Run again with -Apply to perform the changes.' -ForegroundColor Magenta
        return
    }
    if ($todo.Count -eq 0) { Write-Host 'No repositories with action ADD.' -ForegroundColor Yellow; return }

    # =======================================================================
    # STEP 4: Apply
    # =======================================================================
    Write-Step "Step 4/4: Apply to $($todo.Count) repositories"
    Write-Host 'Recommendation: outside the backup window, no running jobs/offloads on the target repositories.' -ForegroundColor Yellow
    $running = @(Get-VBRBackupSession | Where-Object { $_.State -eq 'Working' })
    if ($running.Count -gt 0) {
        Write-Host "Currently running sessions: $($running.Count)" -ForegroundColor Yellow
        $running | Select-Object -First 10 JobName, State, CreationTime | Format-Table -AutoSize
    }
    if (-not (Confirm-Continue "Add gateway '$($newGw.Name)' to $($todo.Count) repositories?")) {
        Write-Host 'Aborted. Nothing changed.' -ForegroundColor Yellow; return
    }

    $results = New-Object System.Collections.Generic.List[object]

    $processRepo = {
        param($item)
        $repo = Get-RepoById $item.RepoId
        $current = @((Get-RepoGateways $repo).Hosts)
        # Use the freshly read list in case something changed since the plan was built
        if ($current.Id -contains $newGw.Id) { return [pscustomobject]@{ RepoName = $item.RepoName; Result = 'SKIP: present in the meantime' } }
        $target = @($current) + $newGw

        Set-RepoGateways -Repo $repo -Hosts $target

        # Verification
        $after = @((Get-RepoGateways (Get-RepoById $item.RepoId)).Hosts)
        $missing = @($target.Id | Where-Object { $after.Id -notcontains $_ })
        if ($missing.Count -eq 0 -and $after.Count -eq $target.Count) {
            [pscustomobject]@{ RepoName = $item.RepoName; Result = "OK ($($current.Count) -> $($after.Count) gateways)" }
        }
        else {
            [pscustomobject]@{ RepoName = $item.RepoName; Result = "CHECK: expected $($target.Count), actual $($after.Count)" }
        }
    }

    $startIndex = 0
    if (-not $NoPilot) {
        $pilot = $todo[0]
        Write-Host ''
        Write-Host "PILOT: $($pilot.RepoName)" -ForegroundColor Cyan
        try {
            $r = & $processRepo $pilot
            $results.Add($r)
            Write-Host "  $($r.Result)" -ForegroundColor Green
        }
        catch {
            Write-Host "  ERROR in pilot: $($_.Exception.Message)" -ForegroundColor Red
            Write-Host 'Aborting after pilot. Remaining repositories unchanged.' -ForegroundColor Red
            return
        }
        Write-Host ''
        Write-Host 'Check in the console now: Repository > Edit > Account > Connection mode > Choose...' -ForegroundColor Yellow
        Write-Host 'Optional: rescan the pilot repository or run a small test job.' -ForegroundColor Yellow
        if (-not (Confirm-Continue "Pilot OK? Apply to the remaining $($todo.Count - 1) repositories?")) {
            Write-Host "Stopped after pilot. Rollback for the pilot: -RollbackCsv $beforeCsv" -ForegroundColor Yellow
            return
        }
        $startIndex = 1
    }

    for ($i = $startIndex; $i -lt $todo.Count; $i++) {
        $item = $todo[$i]
        Write-Progress -Activity 'Adding gateway' -Status $item.RepoName -PercentComplete (($i + 1) / $todo.Count * 100)
        try {
            $r = & $processRepo $item
            $results.Add($r)
            $color = if ($r.Result -like 'OK*') { 'Green' } else { 'Yellow' }
            Write-Host ("  [{0,3}/{1}] {2,-30} {3}" -f ($i + 1), $todo.Count, $item.RepoName, $r.Result) -ForegroundColor $color
        }
        catch {
            $results.Add([pscustomobject]@{ RepoName = $item.RepoName; Result = "ERROR: $($_.Exception.Message)" })
            Write-Host ("  [{0,3}/{1}] {2,-30} ERROR: {3}" -f ($i + 1), $todo.Count, $item.RepoName, $_.Exception.Message) -ForegroundColor Red
        }
    }
    Write-Progress -Activity 'Adding gateway' -Completed

    $resultCsv = Join-Path $OutputPath "${stamp}_Result.csv"
    $results | Export-Csv $resultCsv -Delimiter ';' -NoTypeInformation -Encoding UTF8

    Write-Step 'Done'
    $results | Group-Object { ($_.Result -split '[ :(]')[0] } | ForEach-Object { Write-Host ("  {0,-10} {1,4}" -f $_.Name, $_.Count) }
    Write-Host ''
    Write-Host "Result:    $resultCsv"
    Write-Host "Rollback:  .\$(Split-Path $PSCommandPath -Leaf) -RollbackCsv `"$beforeCsv`""
}
finally {
    Stop-Transcript | Out-Null
    Write-Host "Log: $logFile" -ForegroundColor DarkGray
}
