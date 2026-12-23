<#
.SYNOPSIS
	Upgrades Veeam Environment to v13.2

.DESCRIPTION
    This script will upgrade Veeam Backup Enterprise Manager and/or
    Veeam Backup & Replication Server depending on what's installed. The script
    is designed to be executed on the server to be upgraded. It's also
    possible to execute the script from a remote PowerShell session.

    The script requires PowerShell 7.2 or later. Veeam Backup & Replication
    v13 cmdlets only run in PowerShell 7, while v12 cmdlets only run in
    Windows PowerShell 5.1. When the server starts at v12, the pre-upgrade
    Veeam cmdlets are run in a Windows PowerShell 5.1 session instead.

.PARAMETER ISO
	Location of Veeam ISO containing upgrade files. If not specified, script will attempt to download the ISO from Veeam's public servers.

.PARAMETER License
	Veeam License key file. Optional: if not specified, the currently installed license is kept for both Veeam Backup Enterprise Manager and Veeam Backup & Replication.

.PARAMETER ServicePassword
	Password (SecureString) for the account under which the Veeam Backup Service will run (only required if LocalSystem account is not used). Example: (Read-Host -AsSecureString)

.PARAMETER PreserveServiceAccount
	Boolean to determine if you want to keep the existing account under which the Veeam Backup Service is running. If not specified, the installer default is used.

.PARAMETER EntraIDDatabaseInstall
    Boolean to determine if you want to install bundled PostgreSQL server for Microsoft EntraID

.PARAMETER LicenseAutoupdate
	Boolean to determine if you want to update license automatically

.PARAMETER ProactiveSupport
    Boolean to determine if you want to receive proactive support (enables diagnostic data sharing). For Community Edition, NFR and Evaluation licenses it must be set to $true. For licenses without license ID information it must be set to $false.

.PARAMETER AutoUpgrade
	Boolean to automatically upgrade existing components in the backup infrastructure

.PARAMETER Force
	Flag to force upgrade answer file generation even if one already exists

.OUTPUTS
	Update-Veeam.ps1 returns exit code of 0 upon success

.EXAMPLE
	Update-Veeam.ps1 -License "C:\license.lic"

	Description
	-----------
	Upgrades Veeam environment using the specified license file and downloads the Veeam 13.2 ISO from Veeam's public servers

.EXAMPLE
	Update-Veeam.ps1

	Description
	-----------
	Upgrades Veeam environment keeping the currently installed license and downloads the Veeam 13.2 ISO from Veeam's public servers

.EXAMPLE
	Update-Veeam.ps1 -ISO "C:\VeeamBackup&Replication_13.2.0.193_20261126.iso" -License "C:\license.lic"

	Description
	-----------
	Upgrades Veeam environment using the specified license file and uses the specified local ISO

.EXAMPLE
	Update-Veeam.ps1 -ISO "C:\VeeamBackup&Replication_13.2.0.193_20261126.iso" -License "C:\license.lic" -EntraIDDatabaseInstall $false -LicenseAutoupdate $false -ProactiveSupport $false

	Description
	-----------
	Upgrades Veeam environment without installing PostgreSQL locally for EntraID and with license autoupdate and proactive support disabled.

.EXAMPLE
	Update-Veeam.ps1 -ISO "C:\VeeamBackup&Replication_13.2.0.193_20261126.iso" -License "C:\license.lic" -Force

	Description
	-----------
	Upgrades Veeam environment forcing regeneration of upgrade answer files even if they already exist in the default log folder (C:\temp\veeam-upgrade).

.EXAMPLE
	Update-Veeam.ps1 -License "C:\license.lic" -ServicePassword (Read-Host -AsSecureString "Service password") -PreserveServiceAccount $true

	Description
	-----------
	Upgrades Veeam environment where the Veeam Backup Service runs under a custom account, keeping that account after the upgrade.

.NOTES
	NAME:  Update-Veeam.ps1
	VERSION: 1.0
	AUTHOR: Chris Arceneaux
	BLOG: https://arsano.ninja
	GITHUB: https://github.com/carceneaux

.LINK
    https://helpcenter.veeam.com/docs/vbr/userguide/upgrade_vbr_byb.html?ver=13

.LINK
    https://helpcenter.veeam.com/docs/vbr/userguide/upgrade_vbr_answer_file.html?ver=13

.LINK
    https://helpcenter.veeam.com/docs/vbr/em/em_silent_upgrade.html?ver=13

.LINK
    https://helpcenter.veeam.com/rn/veeam_backup_13_2_release_notes.html

#>
#Requires -Version 7.2
#Requires -RunAsAdministrator
[CmdletBinding(DefaultParametersetName = "None")]
param(
    [Parameter(Mandatory = $false)]
    [String] $ISO = "download",
    [Parameter(Mandatory = $false)]
    [String] $License,
    [Parameter(Mandatory = $false)]
    [SecureString] $ServicePassword,
    [Parameter(Mandatory = $false)]
    [bool] $PreserveServiceAccount,
    [Parameter(Mandatory = $false)]
    [bool] $EntraIDDatabaseInstall = $true,
    [Parameter(Mandatory = $false)]
    [bool] $LicenseAutoupdate = $true,
    [Parameter(Mandatory = $false)]
    [bool] $ProactiveSupport = $true,
    [Parameter(Mandatory = $false)]
    [bool] $AutoUpgrade = $true,
    [Parameter(Mandatory = $false)]
    [switch] $Force
)

# Target release information
$targetVersion = [version]"13.2.0.193"
$minimumVersion = [version]"12.3.1.1139"
$minimumSilentInstallerVersion = [version]"3.0.1.52"
$isoName = "VeeamBackup&Replication_13.2.0.193_20261126.iso"
$isoUrl = "https://download2.veeam.com/VBR/v13/$isoName"

# Setting Log Location
$logFolder = $env:SYSTEMDRIVE + "\temp\veeam-upgrade"
New-Item -ItemType Directory -Force -Path $logFolder | Out-Null  #makes sure folder exists
$logFile = "$logFolder\upgrade.log"
Clear-Content $logFile -ErrorAction SilentlyContinue

Function Get-Software {
    # Sourced from https://mcpmag.com/articles/2017/07/27/gathering-installed-software-using-powershell.aspx
    [OutputType('System.Software.Inventory')]
    [Cmdletbinding()]
    Param(
        [Parameter(ValueFromPipeline = $True, ValueFromPipelineByPropertyName = $True)]
        [String[]]$Computername = $env:COMPUTERNAME
    )
    Begin {
    }
    Process {
        ForEach ($Computer in  $Computername) {
            If (Test-Connection -ComputerName  $Computer -Count  1 -Quiet) {
                $Paths = @("SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Uninstall", "SOFTWARE\\Wow6432node\\Microsoft\\Windows\\CurrentVersion\\Uninstall")
                ForEach ($Path in $Paths) {
                    Write-Verbose  "Checking Path: $Path"
                    #  Create an instance of the Registry Object and open the HKLM base key
                    Try {
                        $reg = [microsoft.win32.registrykey]::OpenRemoteBaseKey('LocalMachine', $Computer, 'Registry64')
                    }
                    Catch {
                        Write-Error $_
                        Continue
                    }
                    #  Drill down into the Uninstall key using the OpenSubKey Method
                    Try {
                        $regkey = $reg.OpenSubKey($Path)
                        # Retrieve an array of string that contain all the subkey names
                        $subkeys = $regkey.GetSubKeyNames()
                        # Open each Subkey and use GetValue Method to return the required  values for each
                        ForEach ($key in $subkeys) {
                            Write-Verbose "Key: $Key"
                            $thisKey = $Path + "\\" + $key
                            Try {
                                $thisSubKey = $reg.OpenSubKey($thisKey)
                                # Prevent Objects with empty DisplayName
                                $DisplayName = $thisSubKey.getValue("DisplayName")
                                If ($DisplayName -AND $DisplayName -notmatch '^Update  for|rollup|^Security Update|^Service Pack|^HotFix') {
                                    $Date = $thisSubKey.GetValue('InstallDate')
                                    If ($Date) {
                                        Try {
                                            $Date = [datetime]::ParseExact($Date, 'yyyyMMdd', $Null)
                                        }
                                        Catch {
                                            Write-Warning "$($Computer): $_ <$($Date)>"
                                            $Date = $Null
                                        }
                                    }
                                    # Create New Object with empty Properties
                                    $Publisher = Try {
                                        $thisSubKey.GetValue('Publisher').Trim()
                                    }
                                    Catch {
                                        $thisSubKey.GetValue('Publisher')
                                    }
                                    $Version = Try {
                                        #Some weirdness with trailing [char]0 on some strings
                                        $thisSubKey.GetValue('DisplayVersion').TrimEnd(([char[]](32, 0)))
                                    }
                                    Catch {
                                        $thisSubKey.GetValue('DisplayVersion')
                                    }
                                    $UninstallString = Try {
                                        $thisSubKey.GetValue('UninstallString').Trim()
                                    }
                                    Catch {
                                        $thisSubKey.GetValue('UninstallString')
                                    }
                                    $InstallLocation = Try {
                                        $thisSubKey.GetValue('InstallLocation').Trim()
                                    }
                                    Catch {
                                        $thisSubKey.GetValue('InstallLocation')
                                    }
                                    $InstallSource = Try {
                                        $thisSubKey.GetValue('InstallSource').Trim()
                                    }
                                    Catch {
                                        $thisSubKey.GetValue('InstallSource')
                                    }
                                    $HelpLink = Try {
                                        $thisSubKey.GetValue('HelpLink').Trim()
                                    }
                                    Catch {
                                        $thisSubKey.GetValue('HelpLink')
                                    }
                                    $Object = [pscustomobject]@{
                                        Computername    = $Computer
                                        DisplayName     = $DisplayName
                                        Version         = $Version
                                        InstallDate     = $Date
                                        Publisher       = $Publisher
                                        UninstallString = $UninstallString
                                        InstallLocation = $InstallLocation
                                        InstallSource   = $InstallSource
                                        HelpLink        = $HelpLink
                                        EstimatedSizeMB = [decimal]([math]::Round(($thisSubKey.GetValue('EstimatedSize') * 1024) / 1MB, 2))
                                    }
                                    $Object.pstypenames.insert(0, 'System.Software.Inventory')
                                    Write-Output $Object
                                }
                            }
                            Catch {
                                Write-Warning "$Key : $_"
                            }
                        }
                    }
                    Catch { }
                    $reg.Close()
                }
            }
            Else {
                Write-Error  "$($Computer): unable to reach remote system!"
            }
        }
    }
}

Function Get-PendingRebootReason {
    # Returns the reasons this server is waiting for a reboot (empty if none).
    # Reads the local registry directly so it works in PowerShell 7 (Invoke-WmiMethod no longer exists).
    # Signals that are known to survive a reboot are left out:
    #   - Netlogon\AvoidSpnSet: often remains set long after a domain join has completed
    #   - PendingFileRenameOperations: applications regularly queue file deletes here, and some re-add
    #     entries at every boot. They are logged for information but do not block the upgrade.
    [CmdletBinding()]
    [OutputType([string[]])]
    param()

    $reasons = @()

    # Windows servicing (CBS) and Windows Update
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') {
        $reasons += "Windows component servicing (Component Based Servicing\RebootPending)"
    }
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') {
        $reasons += "Windows Update (WindowsUpdate\Auto Update\RebootRequired)"
    }

    # Pending domain join
    if (Test-Path 'HKLM:\SYSTEM\CurrentControlSet\Services\Netlogon\JoinDomain') {
        $reasons += "Pending domain join (Netlogon\JoinDomain)"
    }

    # Pending computer rename
    $activeName = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ActiveComputerName' -Name ComputerName -ErrorAction SilentlyContinue).ComputerName
    $pendingName = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ComputerName' -Name ComputerName -ErrorAction SilentlyContinue).ComputerName
    if ($activeName -and $pendingName -and ($activeName -ne $pendingName)) {
        $reasons += "Pending computer rename ($activeName -> $pendingName)"
    }

    # Configuration Manager client, if installed
    try {
        $ccm = Invoke-CimMethod -Namespace 'root\ccm\ClientSDK' -ClassName 'CCM_ClientUtilities' -MethodName 'DetermineIfRebootPending' -ErrorAction Stop
        if ($ccm -and ($ccm.RebootPending -or $ccm.IsHardRebootPending)) {
            $reasons += "Configuration Manager client (CCM_ClientUtilities)"
        }
    }
    catch {
        # Configuration Manager client not installed
    }

    # Informational only: queued file rename/delete operations
    $fileOps = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction SilentlyContinue).PendingFileRenameOperations |
        Where-Object { $_ } | ForEach-Object { $_ -replace '^\\\?\?\\', '' }
    if ($fileOps) {
        Write-Log "INFO: $(@($fileOps).Count) queued file operation(s) found in PendingFileRenameOperations. These do not block the upgrade: $(@($fileOps | Select-Object -First 5) -join ', ')" | Write-Host  # Write-Log writes to the output stream, which would become part of the return value
    }

    return $reasons
}

Function Write-Log {
    Param ([string]$logString)

    $logEntry = "$('[{0:MM/dd/yyyy} {0:HH:mm:ss}]' -f (Get-Date)) $logString"
    Write-Output $logEntry
    Write-Output $logEntry | Out-file $logFile -Append
}

Function Update-Veeam {
    Param(
        [String]$SilentInstallExe,
        [String]$Answer,
        [String]$Logs
    )

    $params = @(
        "/AnswerFile"
        '"{0}"' -f $Answer
        "/SkipNetworkLogonErrors"
        "/LogFolder"
        '"{0}"' -f $Logs
    )
    return (Start-Process "$SilentInstallExe" -Wait -ArgumentList $params -Passthru).ExitCode
}

Function Connect-VeeamPowerShell {
    # Loads the Veeam PowerShell module in the PowerShell edition the installed version supports:
    # v13+ -> PowerShell 7 (this session), v12 -> Windows PowerShell 5.1 (separate session)
    Param([version]$Version)

    if ($Version.Major -lt 13) {
        Write-Log "Veeam Backup & Replication v$($Version.Major) cmdlets require Windows PowerShell 5.1. Opening a Windows PowerShell session..."
        $script:veeamSession = New-PSSession -UseWindowsPowerShell -ErrorAction Stop
        Invoke-Command -Session $script:veeamSession -ErrorAction Stop -ScriptBlock {
            $ErrorActionPreference = "Stop"
            Import-Module Veeam.Backup.PowerShell -DisableNameChecking -WarningAction SilentlyContinue
        }
    }
    else {
        $script:veeamSession = $null
        Import-Module Veeam.Backup.PowerShell -DisableNameChecking -WarningAction SilentlyContinue -ErrorAction Stop
    }
    Write-Log "Veeam PowerShell module loaded"
}

Function Invoke-VeeamCommand {
    # Runs Veeam cmdlets in the session opened by Connect-VeeamPowerShell
    Param([scriptblock]$ScriptBlock)

    if ($script:veeamSession) {
        return Invoke-Command -Session $script:veeamSession -ErrorAction Stop -ScriptBlock $ScriptBlock
    }
    return & $ScriptBlock
}

Function Disconnect-VeeamPowerShell {
    if ($script:veeamSession) {
        Remove-PSSession -Session $script:veeamSession -ErrorAction SilentlyContinue
        $script:veeamSession = $null
    }
}

Write-Log "INFO: Upgrade logs for this script can be found here: $logFile"

# Pending reboot check
$rebootReasons = Get-PendingRebootReason
if ($rebootReasons) {
    foreach ($reason in $rebootReasons) { Write-Log "Pending reboot detected: $reason" }
    throw "This Windows server requires a reboot prior to beginning the Veeam Backup & Replication upgrade. After rebooting this server, you can proceed with the upgrade."
}

# Enforcing absolute paths
if ($iso -ne "download") {
    $iso = Resolve-Path $iso
}
if ($license) {
    $license = Resolve-Path $license
}

# Determining installed software
$vbem = Get-Software | Where-Object { $_.DisplayName -eq "Veeam Backup Enterprise Manager" } | Select-Object DisplayName, Version
$vbr = Get-Software | Where-Object { $_.DisplayName -eq "Veeam Backup & Replication Server" } | Select-Object DisplayName, Version
if ((-not $vbem) -and (-not $vbr)) {
    throw "At least 1 Veeam product must be installed on this server: Veeam Backup Enterprise Manager or Veeam Backup & Replication Server"
}
if ($vbem) { Write-Log "Veeam Backup Enterprise Manager found: $($vbem.Version)" }
if ($vbr) { Write-Log "Veeam Backup & Replication Server found: $($vbr.Version)" }

# Validating installed versions are eligible for upgrade to 13.2
foreach ($product in @($vbem, $vbr) | Where-Object { $_ }) {
    if ([version]$product.Version -lt $minimumVersion) {
        throw "$($product.DisplayName) $($product.Version) cannot be upgraded directly to $targetVersion. Version $minimumVersion or later is required. Please upgrade to 12.3.1 or later first and re-run this script."
    }
}
if ($vbem -and ([version]$vbem.Version -ge $targetVersion)) {
    Write-Log "Veeam Backup Enterprise Manager is already at version $($vbem.Version). Skipping its upgrade."
    $vbem = $null
}
if ($vbr -and ([version]$vbr.Version -ge $targetVersion)) {
    Write-Log "Veeam Backup & Replication Server is already at version $($vbr.Version). Skipping its upgrade."
    $vbr = $null
}
if ((-not $vbem) -and (-not $vbr)) {
    Write-Log "All installed Veeam products are already at version $targetVersion or later. Nothing to upgrade."
    return 0
}

if (-not $license) {
    Write-Log "License not specified. The currently installed license will be kept."
}

# If ISO wasn't specified, download it from Veeam's public servers
if ($iso -eq "download") {
    try {
        $iso = "$logFolder\$isoName"
        Write-Log "ISO not specified. Checking if previously downloaded..."
        if (Test-Path $iso) {
            Write-Log "ISO found: $iso"
        }
        else {
            Write-Log "ISO not found. Downloading ISO now..."
            Start-BitsTransfer -Source $isoUrl -Destination $iso
            Write-Log "ISO downloaded to: $iso"
        }
    }
    catch {
        Write-Log $_
        throw "ISO download failed. Please check upgrade log for more information: $logFile"
    }
}

# Mounting ISO
try {
    Write-Log "Mounting ISO in Operating System"
    $driveLetter = (Mount-DiskImage -ImagePath $iso -PassThru | Get-Volume).DriveLetter
    $mountDrive = $driveLetter + ":"
}
catch {
    Write-Log $_
    throw "ISO mount failed. Please check upgrade log for more information: $logFile"
}

# Validating ISO major version
$fileInfo = Get-Content "$mountDrive\autorun.inf"
if ($fileInfo -match "13") {
    Write-Log "ISO validated for version 13"
}
else {
    Write-Log "ISO failed validation! Non-v13 ISO detected."
    Write-Log "Unmounting Veeam ISO"
    Dismount-DiskImage -ImagePath $iso
    throw "Incorrect ISO detected! This script was designed to work with a Veeam Backup & Replication v13 ISO. Please correct and re-run this script."
}

# Validating v13.2 Silent Installer EXE
# Note: autorun.inf only identifies the major version (13), so the Silent Installer version is used to tell 13.2 apart from 13.0/13.1
try {
    # Identifying Silent Installer EXE
    $file = Get-ChildItem -Recurse -Filter "Veeam.Silent.Install.exe" -File -Path ("{0}\Setup\Silent" -f $mountDrive)
    $exe = $file.FullName

    if ([version]$file.VersionInfo.ProductVersion -ge $minimumSilentInstallerVersion) {
        Write-Log "Silent Installer validated for version 13.2 (Silent Installer $($file.VersionInfo.ProductVersion))"
    } else {
        Write-Log "Silent Installer failed validation! Version $($file.VersionInfo.ProductVersion) found but $minimumSilentInstallerVersion or later is required. Is this a v13.2 ISO?"
        Write-Log "Unmounting Veeam ISO"
        Dismount-DiskImage -ImagePath $iso
        throw
    }
}
catch {
    Write-Log $_
    Write-Log "Unable to validate Silent Installer. Please investigate and resolve. Logs can be found here: $logFile"
    Write-Log "Unmounting Veeam ISO"
    Dismount-DiskImage -ImagePath $iso
    throw
}

### VBR PRE-UPGRADE ACTIONS
if ($vbr) {
    try {
        # Loading Veeam cmdlets in the PowerShell edition supported by the installed version
        Connect-VeeamPowerShell -Version ([version]$vbr.Version)
    }
    catch {
        Write-Log $_
        Write-Log "Unable to load the Veeam PowerShell module. Please investigate and resolve. Logs can be found here: $logFile"
        Disconnect-VeeamPowerShell
        Write-Log "Unmounting Veeam ISO"
        Dismount-DiskImage -ImagePath $iso
        throw "ERROR: Upgrade halted. Please check logs for more information."
    }

    try {
        # Checking for Cloud Connect environment
        $state = Invoke-VeeamCommand {
            $ErrorActionPreference = "Stop"
            (Get-VBRCloudInfrastructureState).ToString() # returns error not Cloud Connect
        }
        Write-Log "Cloud Connect instance found. Determining infrastructure state..."
        $vcc = $true
    }
    catch {
        Write-Log "No Cloud Connect instance found."
        $vcc = $false
    }

    try {
        if ($vcc) {
            # Pre-upgrade actions for Cloud Connect environment
            if ($state -eq "Active") {
                Write-Log "ACTIVE: Enabling maintenance mode and waiting for all active sessions to complete"
                Invoke-VeeamCommand {
                    $ErrorActionPreference = "Stop"
                    Enable-VBRCloudMaintenanceMode
                }
            }
            else {
                Write-Log "MAINTENANCE: Maintenance mode already enabled. Currently waiting for all active sessions to complete"
            }
            $sw = [System.Diagnostics.Stopwatch]::StartNew()  #stopwatch
            # Forever loop until Cloud Connect active sessions complete or manual user interrupt
            while ($true) {
                $sessions = Invoke-VeeamCommand {
                    $ErrorActionPreference = "Stop"
                    @([Veeam.Backup.Core.CCloudSession]::GetRunning() | Where-Object { $_.JobName -ne "Console" } | Where-Object { $_.JobName -ne "Malware Detection" } | Where-Object { $_.JobName -ne "Infrastructure rescan" } | Where-Object { $_.State -eq "Working" }).Count
                }
                if ($sessions -eq 0) {
                    Write-Log "All active sessions have gracefully ended. Total time waiting: $([int]$sw.Elapsed.TotalMinutes) minutes"
                    $sw.Stop()
                    break
                }
                Clear-Host
                Write-Host "Still waiting for $sessions active sessions to complete after $([int]$sw.Elapsed.TotalMinutes) minutes..."
                Write-Host "To interrupt the wait and forcefully close active sessions, press (I)"
                # Allows manual escape from loop
                if ($host.UI.RawUI.KeyAvailable) {
                    $key = $host.UI.RawUI.ReadKey("NoEcho,IncludeKeyUp,IncludeKeyDown")
                    if ("i" -like $key.Character) {
                        Write-Log "Manual interrupt received, proceeding with upgrade. $sessions active sessions will be forcefully closed."
                        $sw.Stop()
                        break
                    }
                }
                Start-Sleep -Seconds 5
            }
        }

        # Performing Configuration Backup prior to upgrade
        Write-Log "Performing Configuration Backup prior to upgrade"
        Invoke-VeeamCommand {
            $ErrorActionPreference = "Stop"
            Start-VBRConfigurationBackupJob
        }
    }
    catch {
        Write-Log $_
        Write-Log "One of the pre-upgrade actions failed. Please investigate and resolve. Logs can be found here: $logFile"
        Disconnect-VeeamPowerShell
        Write-Log "Unmounting Veeam ISO"
        Dismount-DiskImage -ImagePath $iso
        throw "ERROR: Upgrade halted. Please check logs for more information."
    }

    # Closing the Veeam PowerShell session before Veeam binaries are replaced
    Disconnect-VeeamPowerShell
}
### END VBR PRE-UPGRADE ACTIONS

### VBEM UPGRADE
if ($vbem) {
    # Closing open Console sessions
    Write-Log "Closing open Console sessions"
    Stop-Process -Name "Veeam.Backup.Shell" -Force -ErrorAction SilentlyContinue

    # Stopping all Veeam services prior to upgrade
    Write-Log "Stopping all Veeam services"
    $service = Get-Service veeam* | Where-Object {"Running" -eq $_.Status}
    if ($service) {$service | Stop-Service -Force -ErrorAction SilentlyContinue}

    try {
        # Generate upgrade answer file
        $answerFile = "$logFolder\EmAnswerFile_upgrade.xml"

        Write-Log "Checking if Enterprise Manager answer file already exists..."
        if (-not ($Force) -and (Test-Path $answerFile)) {
            Write-Log "Answer file: $answerFile"
        }
        else {
            if ($Force) {
                Write-Log "Forcing regeneration of answer file as per user request"
            }
            else {
                Write-Log "Answer file not found. Generating file now..."
            }
            Add-Content $answerFile @"
<?xml version="1.0" encoding="utf-8"?>
<unattendedInstallationConfiguration bundle="Em" mode="upgrade" version="1.1">
<!--[Required] Parameter 'mode' defines installation mode that silent install should operate in-->
<!--Supported values: install/upgrade/uninstall-->

<!--Note: unused [Optional] parameters should be removed from the answer file-->

    <properties>

        <!--License agreements-->
        <!--Specify parameters to accept all the license agreements during silent installation or upgrade-->

            <!--[Required] Parameter ACCEPT_EULA specifies if you want to accept the Veeam license agreement. Specify '1' to accept the license agreement and proceed with installation or upgrade-->
                <!--Supported values: 0/1-->
                <property name="ACCEPT_EULA" value="1" />

            <!--[Required] Parameter ACCEPT_LICENSING_POLICY specifies if you want to accept Veeam licensing policy. Specify '1' to accept the licensing policy and proceed with installation or upgrade-->
                <!--Supported values: 0/1-->
                <property name="ACCEPT_LICENSING_POLICY" value="1" />

            <!--[Required] Parameter ACCEPT_THIRDPARTY_LICENSES specifies if you want to accept all the 3rd party licenses used. Specify '1' to accept the license agreements and proceed with installation or upgrade-->
                <!--Supported values: 0/1-->
                <property name="ACCEPT_THIRDPARTY_LICENSES" value="1" />

            <!--[Required] Parameter ACCEPT_REQUIRED_SOFTWARE specifies if you want to accept all the required software licenses. Specify '1' to accept the license agreements and proceed with installation or upgrade-->
                <!--Supported values: 0/1-->
                <property name="ACCEPT_REQUIRED_SOFTWARE" value="1" />

        <!--License file-->
        <!--Specify path to a license file and autoupdate option-->

            <!--[Required] Parameter VBREM_LICENSE_FILE specifies a full path to the license file. This parameter is required for installation mode and can be removed when using upgrade mode to force use of a current license file-->
                <!--Supported values: file path-->
                $(if ($License){
                    '<property name="VBREM_LICENSE_FILE" value="' + $License + '" />'
                })

            <!--[Optional] Parameter VBREM_LICENSE_AUTOUPDATE specifies if you want to update license automatically. If you do not specify this parameter, autoupdate will be enabled. For NFR and Evaluation licenses it must be set to 1. For licenses without license ID information it must be set to 0-->
                <!--Supported values: 0/1-->
                $(if ($LicenseAutoupdate){
                    '<property name="VBREM_LICENSE_AUTOUPDATE" value="1" />'
                } else {
                    '<property name="VBREM_LICENSE_AUTOUPDATE" value="0" />'
                })

            <!--  [Optional] Parameter VBREM_PROACTIVE_SUPPORT specifies if you want to receive proactive support (enables diagnostic data sharing). If you do not specify this parameter, proactive support will be enabled. For Community Edition, NFR and Evaluation licenses it must be set to 1. For licenses without license ID information it must be set to 0 -->
				<!--  Supported values: 0/1  -->
				$(if ($ProactiveSupport){
                    '<property name="VBREM_PROACTIVE_SUPPORT" value="1" />'
                } else {
                    '<property name="VBREM_PROACTIVE_SUPPORT" value="0" />'
                })

        <!--Service account-->

            <!--[Optional] Parameter VBREM_SERVICE_PASSWORD specifies a password for the account under which the Veeam Backup Enterprise Manager Service will run. You must specify this parameter together with VBREM_SERVICE_USER parameter during installation. Required during upgrade if service account is not LocalSystem account-->
            <!--Make sure you keep the answer file in a safe location whenever service account password is added to the answer file-->
                <!--Supported values: password in plain text-->
                $(if ($ServicePassword){
                    '<property name="VBREM_SERVICE_PASSWORD" value="' + [System.Security.SecurityElement]::Escape((ConvertFrom-SecureString -SecureString $ServicePassword -AsPlainText)) + '" hidden="1"/>'
                })

        <!--Setup settings-->
        <!--Specify additional setup settings-->

            <!--[Optional] Parameter REBOOT_IF_REQUIRED forces target server reboot, whenever it is required. If you do not specify this parameter, reboot is not performed automatically. Keep in mind that setup procedure will not be restarted after reboot-->
                <!--Supported values: 0/1-->
                <property name="REBOOT_IF_REQUIRED" value="0" />

    </properties>
</unattendedInstallationConfiguration>
"@
        }
    }
    catch {
        Write-Log $_
        Write-Log "Answer file generation failed. Please investigate and resolve. Logs can be found here: $logFile"
        Write-Log "Unmounting Veeam ISO"
        Dismount-DiskImage -ImagePath $iso
        throw "ERROR: Answer file generation failed. Please check logs for more information."
    }

    try {
        # Upgrading Veeam Backup Enterprise Manager
        Write-Log "Upgrading Veeam Backup Enterprise Manager using answer file: $answerFile"
        $result = Update-Veeam -SilentInstallExe $exe -Answer $answerFile -Logs $logFolder
        if ($result -eq 0 -or $result -eq 3010 -or $result -eq 3011) { Write-Log "SUCCESS: ${result}" }
        else { throw "ERROR: ${result}" }
    }
    catch {
        Write-Log $_
        Write-Log "Unmounting Veeam ISO"
        Dismount-DiskImage -ImagePath $iso
        throw "Upgrade failed. Please check debug log for more information: $logFolder\EnterpriseManager.log"
    }

    Write-Log "Veeam Backup Enterprise Manager has been successfully upgraded"

}
### END VBEM UPGRADE

### VBR UPGRADE
if ($vbr) {
    # Closing open Console sessions
    Write-Log "Closing open Console sessions"
    Stop-Process -Name "Veeam.Backup.Shell" -Force -ErrorAction SilentlyContinue

    # Stopping all Veeam services prior to upgrade
    Write-Log "Stopping all Veeam services"
    $service = Get-Service veeam* | Where-Object {"Running" -eq $_.Status}
    if ($service) {$service | Stop-Service -Force -ErrorAction SilentlyContinue}

    try {
        # Generate upgrade answer file
        $answerFile = "$logFolder\VbrAnswerFile_upgrade.xml"

        Write-Log "Checking if Veeam Backup & Replication answer file already exists..."
        if (-not ($Force) -and (Test-Path $answerFile)) {
            Write-Log "Answer file: $answerFile"
        }
        else {
            if ($Force) {
                Write-Log "Forcing regeneration of answer file as per user request"
            }
            else {
                Write-Log "Answer file not found. Generating file now..."
            }
            Add-Content $answerFile @"
<?xml version="1.0" encoding="utf-8"?>
<unattendedInstallationConfiguration bundle="Vbr" mode="upgrade" version="1.1">
<!--[Required] Parameter 'mode' defines installation mode that silent install should operate in-->
<!--Supported values: install/upgrade/uninstall-->

<!--Note: unused [Optional] parameters should be removed from the answer file-->

    <properties>

        <!--License agreements-->
        <!--Specify parameters to accept all the license agreements during silent installation or upgrade-->

            <!--[Required] Parameter ACCEPT_EULA specifies if you want to accept the Veeam license agreement. Specify '1' to accept the license agreement and proceed with installation or upgrade-->
                <!--Supported values: 0/1-->
                <property name="ACCEPT_EULA" value="1" />

            <!--[Required] Parameter ACCEPT_LICENSING_POLICY specifies if you want to accept Veeam licensing policy. Specify '1' to accept the licensing policy and proceed with installation or upgrade-->
                <!--Supported values: 0/1-->
                <property name="ACCEPT_LICENSING_POLICY" value="1" />

            <!--[Required] Parameter ACCEPT_THIRDPARTY_LICENSES specifies if you want to accept all the 3rd party licenses used. Specify '1' to accept the license agreements and proceed with installation or upgrade-->
                <!--Supported values: 0/1-->
                <property name="ACCEPT_THIRDPARTY_LICENSES" value="1" />

            <!--[Required] Parameter ACCEPT_REQUIRED_SOFTWARE specifies if you want to accept all the required software licenses. Specify '1' to accept the license agreements and proceed with installation or upgrade-->
                <!--Supported values: 0/1-->
                <property name="ACCEPT_REQUIRED_SOFTWARE" value="1" />

        <!--License file-->
        <!--Specify path to a license file and autoupdate option-->

            <!--[Optional] Parameter VBR_LICENSE_FILE specifies a full path to the license file. If you do not specify this parameter(or leave it empty value), Veeam Backup & Replication will be installed using current license file. To install Community Edition it must be set to 0-->
                <!--Supported values: file path/0(to install CE)-->
                $(if ($License){
                    '<property name="VBR_LICENSE_FILE" value="' + $License + '" />'
                })

            <!--[Optional] Parameter VBR_LICENSE_AUTOUPDATE specifies if you want to update license automatically(enables usage reporting). If you do not specify this parameter, autoupdate will be enabled. For Community Edition, NFR and Evaluation licenses it must be set to 1. For licenses without license ID information it must be set to 0-->
                <!--Supported values: 0/1-->
                $(if ($LicenseAutoupdate){
                    '<property name="VBR_LICENSE_AUTOUPDATE" value="1" />'
                } else {
                    '<property name="VBR_LICENSE_AUTOUPDATE" value="0" />'
                })

            <!--  [Optional] Parameter VBR_PROACTIVE_SUPPORT specifies if you want to receive proactive support (enables diagnostic data sharing). If you do not specify this parameter, proactive support will be enabled. For Community Edition, NFR and Evaluation licenses it must be set to 1. For licenses without license ID information it must be set to 0 -->
				<!--  Supported values: 0/1  -->
                $(if ($ProactiveSupport){
                    '<property name="VBR_PROACTIVE_SUPPORT" value="1" />'
                } else {
                    '<property name="VBR_PROACTIVE_SUPPORT" value="0" />'
                })

        <!--Service account-->

            <!--[Optional] Parameter VBR_SERVICE_PASSWORD specifies a password for the account under which the Veeam Backup Service is running. Required during upgrade if service account is not LocalSystem account-->
            <!--Make sure you keep the answer file in a safe location whenever service account password is added to the answer file-->
                <!--Supported values: password in plain text-->
                $(if ($ServicePassword){
                    '<property name="VBR_SERVICE_PASSWORD" value="' + [System.Security.SecurityElement]::Escape((ConvertFrom-SecureString -SecureString $ServicePassword -AsPlainText)) + '" hidden="1"/>'
                })

            <!-- [Optional] Parameter VBR_PRESERVE_SERVICE_ACCOUNT specifies to keep existing account under which the Veeam Backup Service is running. -->
                <!--  Supported values: 0/1  -->
                $(if ($PSBoundParameters.ContainsKey('PreserveServiceAccount')){
                    if ($PreserveServiceAccount){
                        '<property name="VBR_PRESERVE_SERVICE_ACCOUNT" value="1" />'
                    } else {
                        '<property name="VBR_PRESERVE_SERVICE_ACCOUNT" value="0" />'
                    }
                })

        <!--Database configuration-->
        <!--Specify database server installation options and required configuration parameters for Veeam Backup & Replication database-->

            <!-- Microsoft Entra ID Database configuration -->
			<!-- Specify Microsoft Entra ID database server installation options. -->
			<!-- [Optional] Parameter VBR_ENTRAID_DATABASE_INSTALL specifies if bundled PostgreSQL server for Microsoft EntraID will be installed. If set to '0', PostgreSQL Database won't be installed -->
				<!-- Supported values: 0/1 -->
				$(if ($EntraIDDatabaseInstall){
                    '<property name="VBR_ENTRAID_DATABASE_INSTALL" value="1" />'
                } else {
                    '<property name="VBR_ENTRAID_DATABASE_INSTALL" value="0" />'
                })

        <!--Automatic update settings-->
        <!--Specify Veeam B&R autoupdate settings-->

            <!--[Optional] Parameter VBR_AUTO_UPGRADE specifies if you want Veeam Backup & Replication to automatically upgrade existing components in the backup infrastructure. If you do not specify this parameter, Veeam Backup & Replication will not upgrade out of date components automatically-->
            <!--The parameter also applies when the installation media delivers a cumulative patch (mode remains "upgrade")-->
                <!--Supported values: 0/1-->
                $(if ($AutoUpgrade){
                    '<property name="VBR_AUTO_UPGRADE" value="1" />'
                } else {
                    '<property name="VBR_AUTO_UPGRADE" value="0" />'
                })

        <!--Setup settings-->
        <!--Specify additional setup settings-->

            <!--[Optional] Parameter REBOOT_IF_REQUIRED forces target server reboot, whenever it is required. If you do not specify this parameter, reboot is not performed automatically. Keep in mind that upgrade procedure will not be restarted after reboot-->
                <!--Supported values: 0/1-->
                <property name="REBOOT_IF_REQUIRED" value="0" />

    </properties>
</unattendedInstallationConfiguration>
"@
        }
    }
    catch {
        Write-Log $_
        Write-Log "Answer file generation failed. Please investigate and resolve. Logs can be found here: $logFile"
        Write-Log "Unmounting Veeam ISO"
        Dismount-DiskImage -ImagePath $iso
        throw "ERROR: Answer file generation failed. Please check logs for more information."
    }

    try {
        # Upgrading Veeam Backup & Replication Server
        Write-Log "Upgrading Veeam Backup & Replication Server using answer file: $answerFile"
        $result = Update-Veeam -SilentInstallExe $exe -Answer $answerFile -Logs $logFolder
        if ($result -eq 0 -or $result -eq 3010 -or $result -eq 3011) { Write-Log "SUCCESS: ${result}" }
        else { throw "ERROR: ${result}" }
    }
    catch {
        Write-Log $_
        Write-Log "Unmounting Veeam ISO"
        Dismount-DiskImage -ImagePath $iso
        throw "Upgrade failed. Please check debug log for more information: $logFolder\BackupServer.log"
    }

    Write-Log "Veeam Backup & Replication has been successfully upgraded"
}
### END VBR UPGRADE

### VBR POST-UPGRADE ACTIONS
if ($vbr) {
    try {
        Write-Log "Shutting down Veeam prior to reboot. This may take a while as all Veeam Proxies & Repositories are currently being upgraded."
        $service = Get-Service veeam* | Where-Object {("Running" -eq $_.Status) -and ($_.Name -ne "VeeamBackupSvc")}
        if ($service) {$service | Stop-Service -Force -ErrorAction SilentlyContinue}
        $service = Get-Service veeam* | Where-Object {"Running" -eq $_.Status}
        if ($service) {$service | Stop-Service -Force -ErrorAction SilentlyContinue}
    }
    catch {
        Write-Log $_
        Write-Log "One of the post-upgrade actions failed. Please investigate and resolve. Logs can be found here: $logFile"
        Write-Log "Unmounting Veeam ISO"
        Dismount-DiskImage -ImagePath $iso
        throw "ERROR: Post-upgrade actions failed. Please check logs for more information."
    }
}
### END VBR POST-UPGRADE ACTIONS

Write-Log "Unmounting Veeam ISO"
Dismount-DiskImage -ImagePath $iso
Write-Log "Script has completed successfully. Please reboot this server prior to using Veeam."
if ($vcc) {
    Write-Log "Don't forget to disable Cloud Connect maintenance mode after rebooting the server!"
}
Write-Host "This can be done easily in PowerShell as well: Restart-Computer -Force"
return 0
