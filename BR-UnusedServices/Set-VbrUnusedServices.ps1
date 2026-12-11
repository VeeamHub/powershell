#Requires -Version 5.1
<#
.SYNOPSIS
    Finds Veeam Backup & Replication services that KB4848 allows disabling and that the
    local VBR server does not use, then lets you disable or re-enable them from a GUI.

.DESCRIPTION
    For each service listed in https://www.veeam.com/kb4848 the script looks for usage
    evidence in the VBR configuration database (read-only SELECTs, SQL Server or PostgreSQL):
      - Platform plug-ins: registered servers, workers, appliances, jobs and backups that
        reference the plug-in's platform ID.
      - CDP: CDP policies and Universal CDP guests.
      - Cloud Connect: tenants and cloud gateway pools.
      - DataAI Command Platform and OpenTelemetry: no reliable signal, always "Review".

    The startup type chosen at the bottom of the window is applied to the checked rows:
      - Manual (default) or Disabled: set the type and stop the service. Manual avoids
        errors some VBR upgrades hit on Disabled services.
      - Installation default: restore each service's default type (the automatic type
        saved before the script first changed it, else its current automatic type, else
        Automatic (Delayed Start) as KB4848 says) and start it.
    Unchecked rows are never changed. Rows start checked when the service is already
    Manual or Disabled, or the script found no usage.
    Original start types are saved to %ProgramData%\VbrServiceTrimmer\original-start-types.json.

    Local VBR server only. Re-run after every VBR upgrade: upgrades may re-enable services.

.PARAMETER ReportOnly
    Print the analysis to the console and exit. Changes nothing, no GUI.

.EXAMPLE
    .\Set-VbrUnusedServices.ps1
.EXAMPLE
    .\Set-VbrUnusedServices.ps1 -ReportOnly
#>
[CmdletBinding()]
param(
    [switch]$ReportOnly
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$KbUrl          = 'https://www.veeam.com/kb4848'
$KbVersion      = '13.2'
$StateDir       = Join-Path $env:ProgramData 'VbrServiceTrimmer'
$StateFile      = Join-Path $StateDir 'original-start-types.json'
$LogFile        = Join-Path $StateDir 'changes.log'
$VbrRegPath     = 'HKLM:\SOFTWARE\Veeam\Veeam Backup and Replication'

#region Elevation (the GUI changes services, so it needs admin)
function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not $ReportOnly -and -not (Test-IsAdmin)) {
    $exe = (Get-Process -Id $PID).Path
    Start-Process -FilePath $exe -Verb RunAs -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
    return
}
#endregion

#region KB4848 service rules
# Kind: Platform (match platform IDs in the config DB), Cdp, CloudConnect, NoSignal.
# Platform IDs come from [Backup.Model.BackupPlatforms]. Extra IDs only make a rule more
# conservative (more places to find usage), so when unsure an ID is included.
$Rules = @(
    @{ Service='VeeamAHVSvc';            Purpose='Nutanix AHV plug-in';                          Kind='Platform'; Ids=@('799A5A3E-AE1E-4EAF-86EB-8A9ACC2670E2') }
    @{ Service='VeeamAWSSvc';            Purpose='Veeam Plug-In for AWS';                        Kind='Platform'; Ids=@('9A8806C7-85C8-4ECD-8EEA-F6FDE055E802') }
    @{ Service='VeeamAzureSvc';          Purpose='Veeam Plug-In for Microsoft Azure';            Kind='Platform'; Ids=@('89622F35-9E48-424B-9D52-A74DC03B65C2') }
    @{ Service='VeeamGCPSvc';            Purpose='Veeam Plug-In for Google Cloud';               Kind='Platform'; Ids=@('30D473AA-1164-4842-959A-C80A776F8CB6') }
    @{ Service='VeeamHpeMorpheusVmeSvc'; Purpose='HPE Morpheus VM Essentials plug-in';           Kind='Platform'; Ids=@('2D470D24-B6BB-4FA3-B7FF-F0FC1137CA52') }
    @{ Service='VeeamKVMSvc';            Purpose='oVirt KVM / Oracle Linux Virtualization Mgr';  Kind='Platform'; Ids=@('427BE563-0674-4E10-B904-8C62B6C7FFC1', '2E9CB37D-9D87-4748-B878-97A2794E4A35') }
    @{ Service='VeeamKastenSvc';         Purpose='Veeam Kasten for Kubernetes';                  Kind='Platform'; Ids=@('21C55B86-A09C-454B-A751-07B26C4787C4') }
    @{ Service='VeeamKbvSvc';            Purpose='KubeVirt / OpenShift Virtualization plug-in';  Kind='Platform'; Ids=@('3B4A0124-3FC3-4557-A577-B795BE2B2F2E') }
    @{ Service='VeeamPl9Svc';            Purpose='Platform9 plug-in';                            Kind='Platform'; Ids=@('2444CD7F-7195-48A2-8C03-BAA1D1F34F56') }
    @{ Service='VeeamPVESvc';            Purpose='Proxmox VE plug-in';                           Kind='Platform'; Ids=@('01208EE8-47FE-4EA8-8727-5115874DA1AD') }
    @{ Service='VeeamRhoSvc';            Purpose='Red Hat OpenStack plug-in';                    Kind='Platform'; Ids=@('B9E71D63-3362-47F4-9A1D-2D8EAD8E605E') }
    @{ Service='VeeamHyperCoreSvc';      Purpose='Scale Computing HyperCore plug-in';            Kind='Platform'; Ids=@('39AB72E7-618A-4B07-B1EB-934F59C4D2FA') }
    @{ Service='VeeamVrgSvc';            Purpose='VergeOS plug-in';                              Kind='Platform'; Ids=@('C4E8F5B7-D2A9-4E1C-8F3B-A6D7E5C290B4') }
    @{ Service='VeeamVtzSvc';            Purpose='Virtuozzo Infrastructure plug-in';             Kind='Platform'; Ids=@('8673760F-B52F-4641-9C88-B0E537E0D76A') }
    @{ Service='VeeamXenSvc';            Purpose='XenServer / XCP-ng plug-in';                   Kind='Platform'; Ids=@('3F447976-9453-4A57-AB1E-AB29E3CE58BA') }
    @{ Service='VeeamBackupCdpSvc';      Purpose='CDP policies, incl. Universal CDP';            Kind='Cdp';          Ids=@() }
    @{ Service='VeeamCloudSvc';          Purpose='Cloud Connect service provider';               Kind='CloudConnect'; Ids=@() }
    @{ Service='VeeamDataAICommandPlatformService'; Purpose='DataAI Command Platform';           Kind='NoSignal';     Ids=@(); Pair='VeeamComProxySvc' }
    @{ Service='VeeamComProxySvc';       Purpose='Communication Proxy (DataAI Command Platform)'; Kind='NoSignal';    Ids=@(); Pair='VeeamDataAICommandPlatformService' }
    @{ Service='otel-collector-cloud';   Purpose='Telemetry to Veeam cloud services';            Kind='NoSignal';     Ids=@() }
)

# Tables whose rows tie a platform ID to real usage. Strong = something configured that
# needs the service. Weak = only existing data (restores may still need the plug-in).
$PlatformSources = @(
    @{ Table='PlatformServices.Servers';       Label='server';    Strong=$true  }
    @{ Table='PlatformServices.MasterServers'; Label='master';    Strong=$true  }
    @{ Table='PlatformServices.Workers';       Label='worker';    Strong=$true  }
    # VBR auto-creates two port-0 rows per plug-in ("Virtual proxy...", "Virtual backup appliance"); skip those.
    @{ Table='PlatformServices.Proxies';       Label='appliance'; Strong=$true; RealOnly=$true }
    @{ Table='BJobs';                          Label='job';       Strong=$true  }
    @{ Table='Backup.Model.Backups';           Label='backup';    Strong=$false }
)
$FeatureSources = @{
    Cdp          = @(
        @{ Table='CDP.Jobs';          Label='CDP policy';           Strong=$true  }
        @{ Table='Backup.Model.EpCdpGuests'; Label='Universal CDP guest'; Strong=$true }
        @{ Table='CDP.Proxies';       Label='CDP proxy';            Strong=$false }
    )
    CloudConnect = @(
        @{ Table='Tenants';           Label='tenant';               Strong=$true  }
        @{ Table='CloudGatewayPools'; Label='gateway pool';         Strong=$false }
    )
}
#endregion

#region Config DB access (read-only)
function Get-VbrDbConfig {
    $root = Get-ItemProperty -Path "$VbrRegPath\DatabaseConfigurations" -ErrorAction SilentlyContinue
    if (-not $root) { throw 'VBR database configuration not found in the registry. Is VBR installed on this server?' }
    $active = $root.SqlActiveConfiguration
    $cfg = Get-ItemProperty -Path "$VbrRegPath\DatabaseConfigurations\$active"
    if ($active -eq 'MsSql') {
        $server = $cfg.SqlServerName
        if ($cfg.SqlInstanceName) { $server = "$server\$($cfg.SqlInstanceName)" }
        return [pscustomobject]@{ Provider='MsSql'; Server=$server; Database=$cfg.SqlDatabaseName; Port=$null; User=$null }
    }
    $user = $cfg.SqlUserName
    if (-not $user) { $user = $cfg.PostgresUserForWindowsAuth }
    return [pscustomobject]@{ Provider='PostgreSql'; Server=$cfg.SqlHostName; Database=$cfg.SqlDatabaseName; Port=$cfg.SqlHostPort; User=$user }
}

function Find-Psql {
    $candidates = Get-ChildItem -Path "$env:ProgramFiles\PostgreSQL\*\bin\psql.exe" -ErrorAction SilentlyContinue |
        Sort-Object { [int]($_.Directory.Parent.Name -replace '\D', '') } -Descending
    if ($candidates) { return @($candidates)[0].FullName }
    $cmd = Get-Command psql.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    throw 'psql.exe not found. It is needed to read a PostgreSQL configuration database.'
}

# Returns rows as arrays of strings.
function Invoke-VbrQuery {
    param([Parameter(Mandatory)]$Conn, [Parameter(Mandatory)][string]$Sql)
    if ($Conn.Provider -eq 'MsSql') {
        $conn = New-Object System.Data.SqlClient.SqlConnection("Server=$($Conn.Server);Database=$($Conn.Database);Integrated Security=True;Application Name=VbrServiceTrimmer;ApplicationIntent=ReadOnly")
        try {
            $conn.Open()
            $cmd = $conn.CreateCommand()
            $cmd.CommandText = $Sql
            $cmd.CommandTimeout = 60
            $reader = $cmd.ExecuteReader()
            $rows = New-Object System.Collections.Generic.List[object]
            while ($reader.Read()) {
                $vals = New-Object string[] $reader.FieldCount
                for ($i = 0; $i -lt $reader.FieldCount; $i++) { $vals[$i] = [string]$reader.GetValue($i) }
                $rows.Add($vals)
            }
            $reader.Close()
            return ,$rows
        } finally { $conn.Dispose() }
    }
    $psql = Find-Psql
    # The SQL goes through a file: Windows PowerShell strips embedded double quotes from
    # native-command arguments, which would break the quoted dotted table names.
    $sqlFile = [System.IO.Path]::GetTempFileName()
    try {
        [System.IO.File]::WriteAllText($sqlFile, $Sql, (New-Object System.Text.UTF8Encoding($false)))
        $psqlArgs = @('-X', '-q', '-A', '-t', '-F', '|', '-v', 'ON_ERROR_STOP=1', '-h', $Conn.Server, '-d', $Conn.Database, '-f', $sqlFile)
        if ($Conn.Port) { $psqlArgs += @('-p', [string]$Conn.Port) }
        if ($Conn.User) { $psqlArgs += @('-U', $Conn.User) }
        $out = & $psql @psqlArgs 2>&1
        if ($LASTEXITCODE -ne 0) { throw "psql failed: $($out -join ' ')" }
    } finally { Remove-Item -LiteralPath $sqlFile -Force -ErrorAction SilentlyContinue }
    $rows = New-Object System.Collections.Generic.List[object]
    foreach ($line in $out) { if ([string]$line -ne '') { $rows.Add(([string]$line).Split('|')) } }
    return ,$rows
}

function Format-TableName {
    param($Conn, [string]$Name)
    if ($Conn.Provider -eq 'MsSql') { return "[dbo].[$Name]" }
    return "`"public`".`"$Name`""
}

# Collects every count the rules need. Tables missing from this VBR version are skipped.
function Get-UsageEvidence {
    param($Conn)
    $tables = @{}
    $sql = "SELECT table_name FROM information_schema.tables WHERE table_type = 'BASE TABLE'"
    if ($Conn.Provider -eq 'PostgreSql') { $sql += " AND table_schema = 'public'" }
    foreach ($r in (Invoke-VbrQuery -Conn $Conn -Sql $sql)) { $tables[$r[0].ToLowerInvariant()] = $r[0] }

    $knownPlatforms = @{}
    if ($tables.ContainsKey('backup.model.backupplatforms')) {
        $t = Format-TableName $Conn $tables['backup.model.backupplatforms']
        foreach ($r in (Invoke-VbrQuery -Conn $Conn -Sql "SELECT id FROM $t")) { $knownPlatforms[([guid]$r[0]).ToString()] = $true }
    }

    # platformCounts[label][guid] = count
    $platformCounts = @{}
    $missing = New-Object System.Collections.Generic.List[string]
    foreach ($src in $PlatformSources) {
        $key = $src.Table.ToLowerInvariant()
        if (-not $tables.ContainsKey($key)) { $missing.Add($src.Table); continue }
        $t = Format-TableName $Conn $tables[$key]
        $pidCol = if ($Conn.Provider -eq 'MsSql') { '[platform_id]' } else { '"platform_id"' }
        $where = "$pidCol IS NOT NULL"
        if ($src.ContainsKey('RealOnly')) {
            $portCol = if ($Conn.Provider -eq 'MsSql') { '[port]' } else { '"port"' }
            $where += " AND $portCol <> 0"
        }
        $counts = @{}
        foreach ($r in (Invoke-VbrQuery -Conn $Conn -Sql "SELECT $pidCol, COUNT(*) FROM $t WHERE $where GROUP BY $pidCol")) {
            $counts[([guid]$r[0]).ToString()] = [int]$r[1]
        }
        $platformCounts[$src.Label] = $counts
    }

    $featureCounts = @{}
    foreach ($kind in $FeatureSources.Keys) {
        foreach ($src in $FeatureSources[$kind]) {
            $key = $src.Table.ToLowerInvariant()
            if (-not $tables.ContainsKey($key)) { $missing.Add($src.Table); continue }
            $t = Format-TableName $Conn $tables[$key]
            $featureCounts[$src.Table] = [int](Invoke-VbrQuery -Conn $Conn -Sql "SELECT COUNT(*) FROM $t")[0][0]
        }
    }

    return [pscustomobject]@{
        KnownPlatforms = $knownPlatforms
        PlatformCounts = $platformCounts
        FeatureCounts  = $featureCounts
        MissingTables  = $missing
    }
}
#endregion

#region Service state
function Get-ServiceInfo {
    param([string]$Name)
    $svc = $null
    try { $svc = Get-CimInstance -ClassName Win32_Service -Filter "Name='$Name'" -ErrorAction Stop }
    catch { $svc = Get-WmiObject -Class Win32_Service -Filter "Name='$Name'" }
    if (-not $svc) { return $null }

    $start = switch ($svc.StartMode) {
        'Auto'     { if ($svc.DelayedAutoStart) { 'DelayedAuto' } else { 'Auto' } }
        'Manual'   { 'Manual' }
        'Disabled' { 'Disabled' }
        default    { [string]$svc.StartMode }
    }
    $memMB = $null
    if ($svc.ProcessId) {
        $shared = @(Get-CimInstance -ClassName Win32_Service -Filter "ProcessId=$($svc.ProcessId)" -ErrorAction SilentlyContinue).Count -gt 1
        $proc = Get-Process -Id $svc.ProcessId -ErrorAction SilentlyContinue
        if ($proc -and -not $shared) { $memMB = [math]::Round($proc.PrivateMemorySize64 / 1MB) }
    }
    return [pscustomobject]@{
        DisplayName = $svc.DisplayName
        State       = [string]$svc.State
        StartType   = $start
        MemoryMB    = $memMB
    }
}

function Format-StartType {
    param([string]$StartType)
    switch ($StartType) {
        'DelayedAuto' { 'Automatic (Delayed)' }
        'Auto'        { 'Automatic' }
        default       { $StartType }
    }
}
#endregion

#region Analysis
function Join-Evidence {
    param([System.Collections.IDictionary]$Found)
    $parts = foreach ($k in $Found.Keys) {
        $n = $Found[$k]
        if ($n -eq 1) { "1 $k" } else { "$n ${k}s" }
    }
    return ($parts -join ', ')
}

function Get-ServiceAnalysis {
    $dbError = $null
    $evidence = $null
    try { $evidence = Get-UsageEvidence -Conn (Get-VbrDbConfig) }
    catch { $dbError = $_.Exception.Message }

    foreach ($rule in $Rules) {
        $info = Get-ServiceInfo -Name $rule.Service
        $verdict = 'Unused'
        $detail = ''

        if (-not $info) {
            $verdict = 'NotInstalled'
            $detail = 'Not installed on this server'
        }
        elseif ($dbError) {
            $verdict = 'Review'
            $detail = 'Config DB not readable, usage unknown'
        }
        elseif ($rule.Kind -eq 'NoSignal') {
            $verdict = 'Review'
            $detail = 'No reliable usage signal, decide manually'
        }
        else {
            $strong = [ordered]@{}
            $weak = [ordered]@{}
            $unknownId = $false

            if ($rule.Kind -eq 'Platform') {
                foreach ($id in $rule.Ids) {
                    $g = ([guid]$id).ToString()
                    if ($evidence.KnownPlatforms.Count -gt 0 -and -not $evidence.KnownPlatforms.ContainsKey($g)) { $unknownId = $true }
                    foreach ($src in $PlatformSources) {
                        if (-not $evidence.PlatformCounts.ContainsKey($src.Label)) { continue }
                        $n = $evidence.PlatformCounts[$src.Label][$g]
                        if ($n) {
                            $bucket = if ($src.Strong) { $strong } else { $weak }
                            if ($bucket.Contains($src.Label)) { $bucket[$src.Label] += $n } else { $bucket[$src.Label] = $n }
                        }
                    }
                }
            }
            else {
                foreach ($src in $FeatureSources[$rule.Kind]) {
                    if (-not $evidence.FeatureCounts.ContainsKey($src.Table)) { continue }
                    $n = $evidence.FeatureCounts[$src.Table]
                    if ($n) {
                        $bucket = if ($src.Strong) { $strong } else { $weak }
                        $bucket[$src.Label] = $n
                    }
                }
            }

            if ($strong.Count -gt 0) {
                $verdict = 'InUse'
                foreach ($k in $weak.Keys) { $strong[$k] = $weak[$k] }
                $detail = Join-Evidence $strong
            }
            elseif ($weak.Count -gt 0) {
                $verdict = 'Review'
                $detail = (Join-Evidence $weak) + ' (existing data only, restores may need it)'
            }
            elseif ($unknownId) {
                $verdict = 'Review'
                $detail = 'Platform ID not found in this DB, rules may be outdated'
            }
            else {
                $detail = 'No usage found'
            }
        }

        [pscustomobject]@{
            Service     = $rule.Service
            Purpose     = $rule.Purpose
            Pair        = $(if ($rule.ContainsKey('Pair')) { $rule.Pair } else { $null })
            Installed   = [bool]$info
            State       = $(if ($info) { $info.State } else { '' })
            StartType   = $(if ($info) { $info.StartType } else { '' })
            MemoryMB    = $(if ($info) { $info.MemoryMB } else { $null })
            Verdict     = $verdict
            Evidence    = $detail
            DbError     = $dbError
        }
    }
}

function Get-VbrVersion {
    $exe = Join-Path (Get-ItemProperty $VbrRegPath -ErrorAction SilentlyContinue).CorePath 'Veeam.Backup.Service.exe'
    if ($exe -and (Test-Path $exe)) { return (Get-Item $exe).VersionInfo.ProductVersion }
    return $null
}
#endregion

#region Applying changes
function Read-OriginalStartTypes {
    if (Test-Path $StateFile) {
        $h = @{}
        (Get-Content $StateFile -Raw | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $h[$_.Name] = $_.Value }
        return $h
    }
    return @{}
}

function Write-Log {
    param([string]$Message)
    if (-not (Test-Path $StateDir)) { New-Item -ItemType Directory -Path $StateDir -Force | Out-Null }
    Add-Content -Path $LogFile -Value ('{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $Message)
}

function Set-ServiceStartType {
    param([string]$Name, [string]$StartType)
    $scType = switch ($StartType) {
        'DelayedAuto' { 'delayed-auto' }
        'Auto'        { 'auto' }
        'Manual'      { 'demand' }
        'Disabled'    { 'disabled' }
    }
    $out = & sc.exe config $Name start= $scType 2>&1
    if ($LASTEXITCODE -ne 0) { throw "sc.exe config failed: $($out -join ' ')" }
}

function Test-IsOff {
    param([string]$StartType)
    return ($StartType -eq 'Manual' -or $StartType -eq 'Disabled')
}

function Test-IsAuto {
    param([string]$StartType)
    return ($StartType -eq 'Auto' -or $StartType -eq 'DelayedAuto')
}

# Installation default: the automatic type saved before the script first changed the
# service, else its current type if automatic, else Automatic (Delayed Start) (KB4848).
function Get-DefaultStartType {
    param([hashtable]$Originals, [string]$Service, [string]$Current)
    if ($Originals.ContainsKey($Service) -and (Test-IsAuto $Originals[$Service])) { return [string]$Originals[$Service] }
    if (Test-IsAuto $Current) { return $Current }
    return 'DelayedAuto'
}

# Each change: @{ Row = <analysis row>; Target = 'Manual' | 'Disabled' | 'Auto' | 'DelayedAuto' }
function Invoke-ServiceChanges {
    param([object[]]$Changes)
    $originals = Read-OriginalStartTypes
    $results = New-Object System.Collections.Generic.List[string]

    foreach ($c in $Changes) {
        $row = $c.Row; $target = $c.Target
        try {
            # Remember the automatic type so "Installation default" can restore it later.
            if (Test-IsAuto $row.StartType) { $originals[$row.Service] = $row.StartType }
            if ($row.StartType -ne $target) { Set-ServiceStartType -Name $row.Service -StartType $target }
            $svc = Get-Service -Name $row.Service
            if (Test-IsAuto $target) {
                if ($svc.Status -ne 'Running') {
                    Start-Service -Name $row.Service
                    $svc.WaitForStatus('Running', [TimeSpan]::FromSeconds(60))
                }
                $results.Add("Set to $(Format-StartType $target) and started: $($row.Service)")
            } else {
                if ($svc.Status -ne 'Stopped') {
                    Stop-Service -Name $row.Service -Force
                    $svc.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(60))
                }
                $results.Add("Set to $target and stopped: $($row.Service)")
            }
            Write-Log "SET $($row.Service) -> $target (was $($row.StartType), $($row.State))"
        } catch {
            $results.Add("FAILED to set $($row.Service) to $(Format-StartType $target): $($_.Exception.Message)")
            Write-Log "SET FAILED $($row.Service) -> ${target}: $($_.Exception.Message)"
        }
    }

    if (-not (Test-Path $StateDir)) { New-Item -ItemType Directory -Path $StateDir -Force | Out-Null }
    $originals | ConvertTo-Json | Set-Content -Path $StateFile -Encoding UTF8
    return $results
}
#endregion

#region Report mode
$analysis = @(Get-ServiceAnalysis)
$savedOriginals = Read-OriginalStartTypes
foreach ($a in $analysis) {
    $def = if ($a.Installed) { Get-DefaultStartType $savedOriginals $a.Service $a.StartType } else { '' }
    $a | Add-Member -NotePropertyName DefaultStartType -NotePropertyValue $def
}
$version = Get-VbrVersion
$warnings = New-Object System.Collections.Generic.List[string]
if (-not $version) { $warnings.Add('Could not read the VBR version.') }
elseif (-not $version.StartsWith("$KbVersion.")) { $warnings.Add("VBR $version detected. KB4848 lists services for $KbVersion only; the rules may not match this version.") }
if ($analysis[0].DbError) { $warnings.Add("Config DB not readable: $($analysis[0].DbError)") }

if ($ReportOnly) {
    foreach ($w in $warnings) { Write-Warning $w }
    $analysis | Sort-Object @{ e = { @{ Unused=0; Review=1; InUse=2; NotInstalled=3 }[$_.Verdict] } }, Service |
        Format-Table Service, Verdict, State, @{ n='Startup'; e={ Format-StartType $_.StartType } }, @{ n='Default'; e={ Format-StartType $_.DefaultStartType } },
                     @{ n='MemMB'; e={ $_.MemoryMB } }, Evidence -AutoSize -Wrap |
        Out-String -Width 220 | Write-Host
    $todo = @($analysis | Where-Object { $_.Verdict -eq 'Unused' -and (-not (Test-IsOff $_.StartType) -or $_.State -ne 'Stopped') })
    if ($todo.Count -eq 0) {
        Write-Host "All 'Unused' services are already turned off (Manual or Disabled, and stopped)."
    } else {
        $free = 0; foreach ($a in $todo) { if ($a.MemoryMB) { $free += $a.MemoryMB } }
        Write-Host ("{0} 'Unused' service(s) still on; turning them off would free about {1} MB of private memory." -f $todo.Count, [int]$free)
    }
    return
}
#endregion

#region GUI
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

if (-not ('VbrTrimmer.NativeTheme' -as [type])) {
    Add-Type -Namespace VbrTrimmer -Name NativeTheme -MemberDefinition @'
[DllImport("dwmapi.dll")] public static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);
[DllImport("uxtheme.dll", CharSet = CharSet.Unicode)] public static extern int SetWindowTheme(IntPtr hwnd, string appName, string idList);
'@
}

# Windows "app mode" setting: AppsUseLightTheme = 0 means dark.
function Test-SystemDarkMode {
    $v = Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -Name AppsUseLightTheme -ErrorAction SilentlyContinue
    return ($v -and $v.AppsUseLightTheme -eq 0)
}

function New-Rgb { param([int]$R, [int]$G, [int]$B) [System.Drawing.Color]::FromArgb($R, $G, $B) }

$themes = @{
    Light = @{
        Back = [System.Drawing.SystemColors]::Control; Fore = [System.Drawing.SystemColors]::ControlText
        GridBack = [System.Drawing.Color]::White; GridLine = (New-Rgb 210 210 210)
        HeaderBack = [System.Drawing.SystemColors]::Control; HeaderFore = [System.Drawing.SystemColors]::ControlText
        Input = [System.Drawing.SystemColors]::Window; Button = [System.Drawing.SystemColors]::Control; Border = (New-Rgb 173 173 173)
        Link = (New-Rgb 0 102 204); Warning = [System.Drawing.Color]::DarkRed; Muted = [System.Drawing.Color]::Gray
        SelectShift = -12
        Rows = @{ Unused = (New-Rgb 220 245 220); Review = (New-Rgb 255 240 200); InUse = [System.Drawing.Color]::White; NotInstalled = (New-Rgb 235 235 235) }
    }
    Dark = @{
        Back = (New-Rgb 32 32 32); Fore = (New-Rgb 232 232 232)
        GridBack = (New-Rgb 25 25 25); GridLine = (New-Rgb 62 62 62)
        HeaderBack = (New-Rgb 45 45 45); HeaderFore = (New-Rgb 232 232 232)
        Input = (New-Rgb 45 45 45); Button = (New-Rgb 55 55 55); Border = (New-Rgb 95 95 95)
        Link = (New-Rgb 110 175 255); Warning = (New-Rgb 255 125 125); Muted = (New-Rgb 140 140 140)
        SelectShift = 22
        Rows = @{ Unused = (New-Rgb 30 62 36); Review = (New-Rgb 78 61 22); InUse = (New-Rgb 36 36 36); NotInstalled = (New-Rgb 44 44 44) }
    }
}

function Get-ShiftedColor {
    param([System.Drawing.Color]$Color, [int]$By)
    $c = { param($x) [Math]::Max(0, [Math]::Min(255, $x + $By)) }
    return [System.Drawing.Color]::FromArgb((& $c $Color.R), (& $c $Color.G), (& $c $Color.B))
}
$verdictText = @{
    Unused       = 'Unused, safe to turn off'
    Review       = 'Review'
    InUse        = 'In use, keep'
    NotInstalled = 'Not installed'
}

$form = New-Object System.Windows.Forms.Form
$form.Text = 'Veeam services from KB4848'
$form.Size = New-Object System.Drawing.Size(1250, 720)
$form.StartPosition = 'CenterScreen'
$form.Font = New-Object System.Drawing.Font('Segoe UI', 9)

$top = New-Object System.Windows.Forms.FlowLayoutPanel
$top.Dock = 'Top'
$top.AutoSize = $true
$top.FlowDirection = 'TopDown'
# One column only: with wrapping on, a long description pushed the link into a second column.
$top.WrapContents = $false
$top.Padding = New-Object System.Windows.Forms.Padding(8)
$form.Controls.Add($top)

$intro = New-Object System.Windows.Forms.Label
$intro.AutoSize = $true
$intro.MaximumSize = New-Object System.Drawing.Size(1220, 0)
$intro.Text = "The startup type chosen below is applied to the checked services: Manual or Disabled also stops them, Installation default restores each one's default (see Default column) and starts it. Unchecked services are left alone. VBR $version."
$top.Controls.Add($intro)

$link = New-Object System.Windows.Forms.LinkLabel
$link.AutoSize = $true
$link.Text = "KB4848: $KbUrl"
$link.Add_LinkClicked({ Start-Process $KbUrl })
$top.Controls.Add($link)

$banners = New-Object System.Collections.Generic.List[object]
foreach ($w in $warnings) {
    $banner = New-Object System.Windows.Forms.Label
    $banners.Add($banner)
    $banner.AutoSize = $true
    $banner.MaximumSize = New-Object System.Drawing.Size(1200, 0)
    $banner.Font = New-Object System.Drawing.Font('Segoe UI', 9, [System.Drawing.FontStyle]::Bold)
    $banner.Text = "Warning: $w"
    $top.Controls.Add($banner)
}

$grid = New-Object System.Windows.Forms.DataGridView
$grid.Dock = 'Fill'
$grid.AllowUserToAddRows = $false
$grid.AllowUserToDeleteRows = $false
$grid.AllowUserToResizeRows = $false
$grid.RowHeadersVisible = $false
$grid.SelectionMode = 'FullRowSelect'
$grid.MultiSelect = $false
$grid.AutoSizeColumnsMode = 'Fill'
$grid.BackgroundColor = [System.Drawing.Color]::White

$chk = New-Object System.Windows.Forms.DataGridViewCheckBoxColumn
$chk.Name = 'Disable'; $chk.HeaderText = 'Apply'; $chk.FillWeight = 6
[void]$grid.Columns.Add($chk)
foreach ($c in @(
    @('Service', 'Service', 20), @('Purpose', 'Used for', 22), @('Status', 'Status', 8),
    @('Startup', 'Startup type', 13), @('Default', 'Default', 13), @('Memory', 'Memory (MB)', 11), @('Evidence', 'Found in config DB', 26),
    @('Verdict', 'Recommendation', 15))) {
    $col = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
    $col.Name = $c[0]; $col.HeaderText = $c[1]; $col.FillWeight = $c[2]; $col.ReadOnly = $true
    [void]$grid.Columns.Add($col)
}
$grid.Columns['Memory'].DefaultCellStyle.Alignment = 'MiddleRight'

$order = @{ Unused = 0; Review = 1; InUse = 2; NotInstalled = 3 }
$rowData = @{}
foreach ($a in ($analysis | Sort-Object @{ e = { $order[$_.Verdict] } }, Service)) {
    $initial = ($a.Installed -and ((Test-IsOff $a.StartType) -or $a.Verdict -eq 'Unused'))
    $mem = if ($null -ne $a.MemoryMB) { [string]$a.MemoryMB } else { '' }
    $i = $grid.Rows.Add($initial, $a.Service, $a.Purpose, $a.State, (Format-StartType $a.StartType), (Format-StartType $a.DefaultStartType), $mem, $a.Evidence, $verdictText[$a.Verdict])
    $row = $grid.Rows[$i]
    if (-not $a.Installed) { $row.Cells['Disable'].ReadOnly = $true }
    $rowData[$a.Service] = $a
}

$bottom = New-Object System.Windows.Forms.Panel
$bottom.Dock = 'Bottom'
$bottom.Height = 48
$form.Controls.Add($bottom)

$typeLabel = New-Object System.Windows.Forms.Label
$typeLabel.AutoSize = $true
$typeLabel.Text = 'Startup type for checked services:'
$typeLabel.Location = New-Object System.Drawing.Point(10, 15)
$bottom.Controls.Add($typeLabel)

$typeBox = New-Object System.Windows.Forms.ComboBox
$typeBox.DropDownStyle = 'DropDownList'
[void]$typeBox.Items.AddRange(@('Manual', 'Disabled', 'Installation default'))
$typeBox.SelectedIndex = 0
$typeBox.Width = 140
$typeBox.Location = New-Object System.Drawing.Point(205, 11)
$bottom.Controls.Add($typeBox)

$summary = New-Object System.Windows.Forms.Label
$summary.AutoSize = $true
$summary.Location = New-Object System.Drawing.Point(365, 15)
$bottom.Controls.Add($summary)

$themeLabel = New-Object System.Windows.Forms.Label
$themeLabel.AutoSize = $true
$themeLabel.Text = 'Theme:'
$themeLabel.Anchor = 'Right, Bottom'
$themeLabel.Location = New-Object System.Drawing.Point(($bottom.Width - 330), 15)
$bottom.Controls.Add($themeLabel)

$themeBox = New-Object System.Windows.Forms.ComboBox
$themeBox.DropDownStyle = 'DropDownList'
[void]$themeBox.Items.AddRange(@('Light', 'Dark'))
$themeBox.SelectedIndex = $(if (Test-SystemDarkMode) { 1 } else { 0 })
$themeBox.Width = 80
$themeBox.Anchor = 'Right, Bottom'
$themeBox.Location = New-Object System.Drawing.Point(($bottom.Width - 283), 11)
$bottom.Controls.Add($themeBox)

$ok = New-Object System.Windows.Forms.Button
$ok.Text = 'OK'
$ok.Size = New-Object System.Drawing.Size(90, 28)
$ok.Anchor = 'Right, Bottom'
$ok.Location = New-Object System.Drawing.Point(($bottom.Width - 200), 10)
$bottom.Controls.Add($ok)

$cancel = New-Object System.Windows.Forms.Button
$cancel.Text = 'Cancel'
$cancel.Size = New-Object System.Drawing.Size(90, 28)
$cancel.Anchor = 'Right, Bottom'
$cancel.Location = New-Object System.Drawing.Point(($bottom.Width - 100), 10)
$cancel.DialogResult = 'Cancel'
$bottom.Controls.Add($cancel)
$form.CancelButton = $cancel

$form.Controls.Add($grid)
$grid.BringToFront()

function Get-PendingChanges {
    $mode = [string]$typeBox.SelectedItem
    $changes = New-Object System.Collections.Generic.List[object]
    foreach ($row in $grid.Rows) {
        $a = $rowData[[string]$row.Cells['Service'].Value]
        if (-not $a.Installed -or -not [bool]$row.Cells['Disable'].Value) { continue }
        $target = if ($mode -eq 'Installation default') { $a.DefaultStartType } else { $mode }
        $wantState = if (Test-IsAuto $target) { 'Running' } else { 'Stopped' }
        if ($a.StartType -ne $target -or $a.State -ne $wantState) {
            $changes.Add([pscustomobject]@{ Row = $a; Target = $target })
        }
    }
    return [pscustomobject]@{ Mode = $mode; Changes = $changes }
}

function Update-Summary {
    $p = Get-PendingChanges
    $n = $p.Changes.Count
    if ($p.Mode -eq 'Installation default') {
        $summary.Text = '{0} to restore to installation default and start' -f $n
    } else {
        $mb = 0; foreach ($c in $p.Changes) { if ($c.Row.MemoryMB) { $mb += $c.Row.MemoryMB } }
        $frees = if ($mb -gt 0) { ' (frees about {0} MB)' -f [int]$mb } else { '' }
        $summary.Text = '{0} to set to {1} and stop{2}' -f $n, $p.Mode, $frees
    }
}

$typeBox.Add_SelectedIndexChanged({ Update-Summary })

# Commit checkbox clicks immediately so CellValueChanged fires on click.
$grid.Add_CurrentCellDirtyStateChanged({
    if ($grid.IsCurrentCellDirty) { $grid.CommitEdit([System.Windows.Forms.DataGridViewDataErrorContexts]::Commit) }
})

$script:suppress = $false
$grid.Add_CellValueChanged({
    param($s, $e)
    if ($script:suppress -or $e.RowIndex -lt 0 -or $e.ColumnIndex -ne 0) { return }
    $row = $grid.Rows[$e.RowIndex]
    $a = $rowData[[string]$row.Cells['Service'].Value]
    $checked = [bool]$row.Cells['Disable'].Value
    $script:suppress = $true
    try {
        if ($checked -and $a.Verdict -eq 'InUse' -and [string]$typeBox.SelectedItem -ne 'Installation default') {
            $answer = [System.Windows.Forms.MessageBox]::Show(
                "$($a.Service) looks in use: $($a.Evidence).`n`nTurning it off can make rescans and jobs for this platform or feature fail. Turn it off anyway?",
                'Service in use', 'YesNo', 'Warning')
            if ($answer -ne 'Yes') { $row.Cells['Disable'].Value = $false; return }
        }
        if ($a.Pair) {
            foreach ($other in $grid.Rows) {
                if ([string]$other.Cells['Service'].Value -eq $a.Pair -and $rowData[$a.Pair].Installed) {
                    $other.Cells['Disable'].Value = $checked
                }
            }
        }
    } finally {
        $script:suppress = $false
        Update-Summary
    }
})

$ok.Add_Click({
    $p = Get-PendingChanges
    if ($p.Changes.Count -eq 0) {
        [void][System.Windows.Forms.MessageBox]::Show('Nothing to change.', 'No changes', 'OK', 'Information')
        $form.Close()
        return
    }
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add($(if ($p.Mode -eq 'Installation default') { 'Restore installation default and start:' } else { "Set to $($p.Mode) and stop:" }))
    foreach ($c in $p.Changes) {
        $lines.Add("    $($c.Row.Service):  $(Format-StartType $c.Row.StartType), $($c.Row.State)  ->  $(Format-StartType $c.Target)")
    }
    $lines.Add('')
    $lines.Add('Proceed?')
    $answer = [System.Windows.Forms.MessageBox]::Show(($lines -join "`n"), 'Confirm changes', 'YesNo', 'Question')
    if ($answer -ne 'Yes') { return }

    $form.Cursor = 'WaitCursor'
    $ok.Enabled = $false
    try { $results = Invoke-ServiceChanges -Changes $p.Changes }
    finally { $form.Cursor = 'Default' }

    $icon = if ($results | Where-Object { $_ -like 'FAILED*' }) { 'Warning' } else { 'Information' }
    [void][System.Windows.Forms.MessageBox]::Show((($results -join "`n") + "`n`nLog: $LogFile"), 'Results', 'OK', $icon)
    $form.Close()
})

function Set-Theme {
    param([string]$Name)
    $t = $themes[$Name]
    $dark = ($Name -eq 'Dark')

    foreach ($c in @($form, $top, $bottom, $intro, $typeLabel, $summary, $themeLabel)) { $c.BackColor = $t.Back; $c.ForeColor = $t.Fore }
    $link.LinkColor = $t.Link; $link.ActiveLinkColor = $t.Link; $link.VisitedLinkColor = $t.Link
    foreach ($b in $banners) { $b.ForeColor = $t.Warning }

    foreach ($cb in @($typeBox, $themeBox)) {
        $cb.FlatStyle = $(if ($dark) { 'Flat' } else { 'Standard' })
        $cb.BackColor = $t.Input; $cb.ForeColor = $t.Fore
    }
    foreach ($btn in @($ok, $cancel)) {
        if ($dark) {
            $btn.FlatStyle = 'Flat'; $btn.BackColor = $t.Button; $btn.ForeColor = $t.Fore
            $btn.FlatAppearance.BorderColor = $t.Border
        } else {
            $btn.FlatStyle = 'Standard'; $btn.BackColor = $t.Button; $btn.ForeColor = $t.Fore; $btn.UseVisualStyleBackColor = $true
        }
    }

    $grid.EnableHeadersVisualStyles = -not $dark
    $grid.BackgroundColor = $t.GridBack
    $grid.GridColor = $t.GridLine
    $grid.ColumnHeadersDefaultCellStyle.BackColor = $t.HeaderBack
    $grid.ColumnHeadersDefaultCellStyle.ForeColor = $t.HeaderFore
    $grid.ColumnHeadersDefaultCellStyle.SelectionBackColor = $t.HeaderBack
    $grid.ColumnHeadersDefaultCellStyle.SelectionForeColor = $t.HeaderFore
    foreach ($row in $grid.Rows) {
        $a = $rowData[[string]$row.Cells['Service'].Value]
        $back = $t.Rows[$a.Verdict]
        $fore = $(if ($a.Installed) { $t.Fore } else { $t.Muted })
        $row.DefaultCellStyle.BackColor = $back
        $row.DefaultCellStyle.ForeColor = $fore
        $row.DefaultCellStyle.SelectionBackColor = Get-ShiftedColor $back $t.SelectShift
        $row.DefaultCellStyle.SelectionForeColor = $fore
    }

    # Title bar and scroll bars follow the theme where Windows supports it (Windows 10 20H1+).
    if ($form.IsHandleCreated) {
        $on = [int]$dark
        if ([VbrTrimmer.NativeTheme]::DwmSetWindowAttribute($form.Handle, 20, [ref]$on, 4) -ne 0) {
            [void][VbrTrimmer.NativeTheme]::DwmSetWindowAttribute($form.Handle, 19, [ref]$on, 4)
        }
        $scrollTheme = $(if ($dark) { 'DarkMode_Explorer' } else { 'Explorer' })
        foreach ($child in $grid.Controls) {
            if ($child -is [System.Windows.Forms.ScrollBar]) { [void][VbrTrimmer.NativeTheme]::SetWindowTheme($child.Handle, $scrollTheme, $null) }
        }
        # Nudge the non-client area so the title bar repaints right away.
        $form.Width += 1; $form.Width -= 1
    }
    $form.Refresh()
}

$themeBox.Add_SelectedIndexChanged({ Set-Theme ([string]$themeBox.SelectedItem) })
Set-Theme ([string]$themeBox.SelectedItem)

$form.Add_HandleCreated({ Set-Theme ([string]$themeBox.SelectedItem) })
# Wrap the header text to the window width, so it reflows when the window is resized.
function Update-HeaderWidth {
    $w = [int][Math]::Max(300, $form.ClientSize.Width - $top.Padding.Horizontal - 8)
    $size = New-Object System.Drawing.Size -ArgumentList $w, 0
    $intro.MaximumSize = $size
    foreach ($l in $banners) { $l.MaximumSize = $size }
}
$form.Add_Resize({ Update-HeaderWidth })
Update-HeaderWidth

$form.Add_Shown({ Update-Summary; $grid.ClearSelection() })
[void]$form.ShowDialog()
#endregion
