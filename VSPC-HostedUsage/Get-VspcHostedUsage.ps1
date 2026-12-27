<#
.SYNOPSIS
Veeam Service Provider Console (VSPC) Hosted Usage Report

.DESCRIPTION
This script will return VSPC point in time usage for virtual machines protected by hosted Veeam Backup & Replication servers. All hypervisors supported by VSPC are included. Usage is separated for each VSPC Company.

Workloads assigned to the Service Provider are included as a separate entry (Type: Provider). VSPC assigns workloads to the Service Provider by default and when their backup job has been deleted.

VMs protected by backup servers that are not hosted (e.g. Client or Cloud Connect servers) are not included.

.PARAMETER Server
VSPC Server IP or FQDN

.PARAMETER User
VSPC Portal Administrator account username

.PARAMETER Pass
VSPC Portal Administrator account password

.PARAMETER Credential
VSPC Portal Administrator account PS Credential Object

.PARAMETER Port
VSPC Rest API port

.PARAMETER Detailed
Flag to include detailed usage in the output

.PARAMETER AllowSelfSignedCerts
Flag allowing self-signed certificates (insecure)

.OUTPUTS
Get-VspcHostedUsage.ps1 returns a PowerShell Object containing all data

.EXAMPLE
Get-VspcHostedUsage.ps1 -Server "vspc.contoso.local" -User "contoso\jsmith" -Pass "password"

Description
-----------
Connect to the specified VSPC server using the username/password specified

.EXAMPLE
Get-VspcHostedUsage.ps1 -Server "vspc.contoso.local" -Credential (Get-Credential)

Description
-----------
PowerShell credentials object is supported

.EXAMPLE
Get-VspcHostedUsage.ps1 -Server "vspc.contoso.local" -User "contoso\jsmith" -Pass "password" -Port 9999

Description
-----------
Connecting to a VSPC server using a non-standard API port

.EXAMPLE
Get-VspcHostedUsage.ps1 -Server "vspc.contoso.local" -User "contoso\jsmith" -Pass "password" -Detailed

Description
-----------
Include detailed usage in the output results

.EXAMPLE
Get-VspcHostedUsage.ps1 -Server "vspc.contoso.local" -User "contoso\jsmith" -Pass "password" -AllowSelfSignedCerts

Description
-----------
Connecting to a VSPC server that uses Self-Signed Certificates (insecure)

.NOTES
NAME:  Get-VspcHostedUsage.ps1
VERSION: 2.0
AUTHOR: Chris Arceneaux
GITHUB: https://github.com/carceneaux

.LINK
https://arsano.ninja/

.LINK
https://helpcenter.veeam.com/references/vac/9.4/rest/3.8/tag/SectionAbout

#>
#Requires -Version 7.3
[CmdletBinding(DefaultParametersetName = "UsePass")]
param(
	[Parameter(Mandatory = $true)]
	[string] $Server,
	[Parameter(Mandatory = $true, ParameterSetName = "UsePass")]
	[string] $User,
	[Parameter(Mandatory = $false, ParameterSetName = "UsePass")]
	[string] $Pass = $true,
	[Parameter(Mandatory = $true, ParameterSetName = "UseCred")]
	[System.Management.Automation.PSCredential]$Credential,
	[Parameter(Mandatory = $false)]
	[Int] $Port = 1280,
	[Parameter(Mandatory = $false)]
	[Switch] $Detailed,
	[Parameter(Mandatory = $false)]
	[Switch] $AllowSelfSignedCerts
)


Function Get-AsyncAction {
	param(
		[string] $ActionId,
		[string] $Token
	)

	# x-request-id header is intentionally excluded as it's not needed
	$headers = @{
		"Authorization"    = "Bearer $Token"
		"x-client-version" = $vspcApiVersion
	}

	# GET - /api/v3/asyncActions/{actionId} - Retrieve Async Action
	[string] $url = $baseUrl + "/api/v3/asyncActions/" + $ActionId
	Write-Verbose "GET - $url"

	:loop while ($true) {
		$response = Invoke-RestMethod $url -Method 'GET' -Headers $headers -HttpVersion $httpVersion -ErrorAction Stop -SkipCertificateCheck:$AllowSelfSignedCerts
		switch ($response.data.status) {
			"running" {
				Start-Sleep -Seconds 10
				break
			}
			"succeed" {
				break loop
			}
			"canceled" {
				throw "Async Action ID (" + $ActionId + ") was cancelled."
			}
			"failed" {
				throw "Async Action ID (" + $ActionId + ") failed with the following error message(s): " + $response.errors.message
			}
			Default	{ throw "An unknown Async Action response was detected." }
		}
	}

	# Action complete...obtaining result...
	[string] $url = $baseUrl + "/api/v3/asyncActions/" + $ActionId + "/result"
	Write-Verbose "GET - $url"
	return Invoke-RestMethod $url -Method 'GET' -Headers $headers -HttpVersion $httpVersion -ErrorAction Stop -SkipCertificateCheck:$AllowSelfSignedCerts
	# End Retrieve Async Action
}

Function Get-VspcApiResult {
	param(
		[string] $URL,
		[string] $Token,
		[string] $Type
	)

	$limit = 500  # maximum page size supported by the API
	$offset = 0
	$separator = $URL.Contains("?") ? "&" : "?"

	try {
		do {
			# Setting headers - each request requires a unique x-request-id
			$guid = (New-Guid).Guid
			$headers = @{
				"Authorization"    = "Bearer $Token"
				"x-request-id"     = $guid
				"x-client-version" = $vspcApiVersion  # API versioning used for backwards compatibility
			}

			# Making API call
			[string] $pageUrl = "{0}{1}limit={2}&offset={3}" -f $URL, $separator, $limit, $offset
			Write-Verbose "GET - $pageUrl"
			Write-Verbose "x-request-id: $guid"
			$response = Invoke-RestMethod $pageUrl -Method 'GET' -Headers $headers -HttpVersion $httpVersion -ErrorAction Stop -SkipCertificateCheck:$AllowSelfSignedCerts -StatusCodeVariable responseCode
			if (202 -eq $responseCode) {
				# retrieve async action response
				$response = Get-AsyncAction -ActionId $guid -Token $Token
			}

			# Sending individual resources (not pages) to the pipeline
			$page = @($response.data | Where-Object { $null -ne $_ })
			$page

			$offset += $page.Count
			# Paging information might not be present. If so, a full page means there could be more results.
			$total = $response.meta.pagingInfo.total
			$more = ($null -ne $total) ? ($offset -lt $total) : ($page.Count -eq $limit)
		} while ($more -and $page.Count -gt 0)
	}
	catch {
		Write-Error "ERROR: Retrieving $Type Failed!" -ErrorAction Continue
		throw
	}
}

# Processing credentials
if ($Credential) {
	$User = $Credential.UserName  # includes domain, if specified
	$Pass = $Credential.GetNetworkCredential().Password
}
else {
	if ($Pass -eq $true) {
		[securestring] $secureString = Read-Host "Enter password for '$($User)'" -AsSecureString
		[string] $Pass = [System.Net.NetworkCredential]::new("", $secureString).Password
	}
}

# Initializing global variables
[string] $baseUrl = "https://" + $Server + ":" + $Port
[string] $vspcApiVersion = "3.8"
[version] $httpVersion = "2.0"  # some VSPC servers reject HTTP/1.1 (PowerShell default). Falls back to HTTP/1.1 if HTTP/2 is unavailable.
[datetime] $date = (Get-Date -Day 1).Date  # start of the current calendar month
$usage = [System.Collections.ArrayList]::new()

# Logging into VSPC API
[string] $url = $baseUrl + "/api/v3/token"
Write-Verbose "POST - $url"
$headers = New-Object "System.Collections.Generic.Dictionary[[string],[string]]"
$headers.Add("Content-Type", "application/x-www-form-urlencoded")
$headers.Add("x-client-version", $vspcApiVersion)  # API versioning using for backwards compatibility
$body = @{  # values are URL-encoded by Invoke-RestMethod
	grant_type = "password"
	username   = $User
	password   = $Pass
}
try {
	$response = Invoke-RestMethod $url -Method 'POST' -Headers $headers -Body $body -HttpVersion $httpVersion -ErrorAction Stop -SkipCertificateCheck:$AllowSelfSignedCerts
	[string] $token = $response.access_token
}
catch {
	Write-Error "ERROR: Authorization Failed! Make sure the correct server and port were specified."
	throw
}

# Retrieve hosted VBR servers
[string] $url = $baseUrl + "/api/v3/infrastructure/backupServers?filter=[{'property':'backupServerRoleType','operation':'equals','value':'Hosted'}]"
$hostedServers = @(Get-VspcApiResult -URL $url -Type "Hosted VBR Servers" -Token $token)
if (-not $hostedServers) {
	Write-Warning "No hosted Veeam Backup & Replication servers were found."
}

### Checking for active alarms that could cause incorrect numbers on the report

# Retrieving unique alarm IDs for the following built-in VSPC Alarms...
# Alarm 17: Veeam Service Provider Console lost connection to the managed Veeam Backup & Replication server.
[string] $url = $baseUrl + "/api/v3/alarms/templates?filter=[{'property':'internalId','operation':'equals','value':17}]"
$alarmUids = @(Get-VspcApiResult -URL $url -Type "Alarm IDs" -Token $token)

# Retrieving active alarms for the specified ID
$alarm17 = @()
if ($alarmUids) {
	[string] $url = $baseUrl + "/api/v3/alarms/active?filter=[{'property':'alarmTemplateUid','operation':'equals','value':'$($alarmUids[0].instanceUid)'}]"
	$alarm17 = @(Get-VspcApiResult -URL $url -Type "Active Alarms $($alarmUids[0].instanceUid)" -Token $token)
}

# Filtering out resolved alarms and servers that aren't hosted
$alarmObjectUids = @($alarm17 | Where-Object { "Resolved" -ne $_.lastActivation.status } | ForEach-Object { $_.object.objectUid })
$disconnected = @($hostedServers | Where-Object { $_.instanceUid -in $alarmObjectUids })

# Display warning if alarms found
if ($disconnected) {
	Write-Warning "`nActive alarms are present that will cause usage report numbers to be inaccurate.`nPlease resolve these alarms and re-run this script to ensure accurate numbers.`nVeeam Service Provider Console lost connection to the following managed Veeam Backup & Replication server(s):`n$(
		$disconnected | ForEach-Object {
			"`n- $($_.name) ($($_.instanceUid))"
		}
	)"
}

### End - Checking for active alarms

### Retrieving usage numbers

# Retrieve Service Provider
[string] $url = $baseUrl + "/api/v3/organizations?filter=[{'property':'type','operation':'equals','value':'Provider'}]"
$provider = @(Get-VspcApiResult -URL $url -Type "Service Provider Organization" -Token $token)

# Retrieve Companies
[string] $url = $baseUrl + "/api/v3/organizations/companies"
$companies = @(Get-VspcApiResult -URL $url -Type "Companies" -Token $token)

# Organizations included in the report
$organizations = @(
	$provider | Select-Object name, instanceUid, @{ Name = "type"; Expression = { "Provider" } }
	$companies | Select-Object name, instanceUid, @{ Name = "type"; Expression = { "Company" } }
)

# Retrieve VM backup jobs (all hypervisors) located on hosted VBR servers
[string] $url = $baseUrl + "/api/v3/infrastructure/backupServers/jobs/backupVmJobs?expand=BackupServerJob"
$jobs = @(Get-VspcApiResult -URL $url -Type "VM Backup Jobs" -Token $token | Where-Object {
		$_._embedded.backupServerJob.backupServerUid -in $hostedServers.instanceUid
	})

# Retrieve VMs protected by hosted VBR servers
# - Retrieved by server instead of by job as a VM only references the job that created its latest restore point.
$vms = @(foreach ($hostedServer in $hostedServers) {
		[string] $url = $baseUrl + "/api/v3/protectedWorkloads/virtualMachines?filter=[{'property':'backupServerUid','operation':'equals','value':'$($hostedServer.instanceUid)'}]"
		Get-VspcApiResult -URL $url -Type "VMs" -Token $token
	})

### End - Retrieving usage numbers

### Calculating per-Organization usage

# Are there VM backup jobs not assigned to a Company?
$unassignedJobs = @($jobs | Where-Object { $_._embedded.backupServerJob.mappedOrganizationUid -notin $companies.instanceUid })
if ($unassignedJobs) {
	Write-Warning "`nThe following hosted VM backup job(s) are not assigned to a VSPC Company. Workloads assigned to the Service Provider are reported under the Service Provider. If a job belongs to a Company, please assign it in Veeam Service Provider Console:`n$($unassignedJobs | ForEach-Object {"`n- $($_._embedded.backupServerJob.name) ($($_.instanceUid))"})"
}

# Are there protected VMs not assigned to a Company?
$providerVms = @($vms | Where-Object { $_.organizationUid -in $provider.instanceUid })
if ($providerVms) {
	Write-Warning "$($providerVms.Count) protected VM(s) on hosted servers do not belong to a VSPC Company and are reported under the Service Provider."
}

# Are there protected VMs that don't belong to the Service Provider or a Company?
$unknownVms = @($vms | Where-Object { $_.organizationUid -notin $organizations.instanceUid })
if ($unknownVms) {
	Write-Warning "$($unknownVms.Count) protected VM(s) on hosted servers do not belong to the Service Provider or a VSPC Company and are not included in this report."
}

# Loop through each organization (Service Provider & Companies)
foreach ($organization in $organizations) {
	Write-Verbose "Retrieving usage for $($organization.name) ($($organization.instanceUid))"

	# Filtering usage to the specified Organization Id
	$filteredJobs = @($jobs | Where-Object { $_._embedded.backupServerJob.mappedOrganizationUid -eq $organization.instanceUid })
	$filteredVms = @($vms | Where-Object { $_.organizationUid -eq $organization.instanceUid })

	# Calculating licensed workloads
	$licensedVms = @($filteredVms | Where-Object { $_.latestRestorePointDate -and ([datetime]$_.latestRestorePointDate).ToLocalTime() -ge $date })

	# Calculating storage
	$storage = $filteredVms | Measure-Object totalRestorePointSize -Sum

	# Generating usage object
	$object = [ordered] @{
		CompanyName    = $organization.name
		CompanyId      = $organization.instanceUid
		# Provider = Service Provider, Company = VSPC Company
		Type           = $organization.type
		# Protected is number of unique VMs protected in backups
		ProtectedCount = $filteredVms.Count
		# Licensed is number of unique VMs protected within the current calendar month
		LicensedCount  = $licensedVms.Count
		StorageGB      = [math]::round($storage.Sum / 1Gb, 2) #convert bytes to GB
	}
	if ($Detailed) {
		$object.Jobs = $filteredJobs
		$object.VMs = $filteredVms
	}
	[ref] $null = $usage.Add([PSCustomObject] $object)
}
### End - Calculating per-Organization usage

return $usage
