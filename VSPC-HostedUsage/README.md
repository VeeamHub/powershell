# Veeam Service Provider Console (VSPC) Hosted Usage Report

## Author

Chris Arceneaux

## Function

`Get-VspcHostedUsage.ps1` returns point in time usage for virtual machines protected by *hosted* Veeam Backup & Replication (VBR) servers. Usage is separated for each VSPC Company and includes **all** hypervisors [supported by VSPC](https://helpcenter.veeam.com/wn/vac/9.4/broader_hypervisor_coverage.html), not only VMware Cloud Director (VCD).

| Property | Description |
| --- | --- |
| `CompanyName` / `CompanyId` | VSPC Company or Service Provider |
| `Type` | `Company` or `Provider` |
| `ProtectedCount` | Number of protected VMs |
| `LicensedCount` | Number of protected VMs with a restore point created in the current calendar month |
| `StorageGB` | Total size of all restore points |
| `Jobs` / `VMs` | VM backup jobs and protected VMs (*only included when using `-Detailed`*) |

For usage report numbers to be accurate and holistic:

* **All** hosted VBR servers must have a *Healthy* connection to VSPC.
* **All** VM backup jobs on hosted VBR servers must be assigned to a VSPC Company.

The script will provide a warning(s) if this is not the case.

## Assigning Jobs to Companies

Earlier versions of this collection included `Sync-VcdOrganizationMapping.ps1` and `Set-HostedVbrJobAssignment.ps1`. Both have been removed as VSPC now provides multi-tenant job management natively:

* **VBR 13.2 or later**: Use the VSPC [Self-Service Portal](https://helpcenter.veeam.com/docs/vac/provider_admin/self_service_portal.html), where a Company's access to a hosted server is controlled by VBR roles.
* **VBR earlier than 13.2**: Use [VCD organization mapping](https://helpcenter.veeam.com/docs/vac/provider_admin/vbr_mapping.html). Jobs that only protect a single mapped VCD Organization are assigned to the Company automatically.
  * *VCD mapping has no effect on Companies that use the role-based access model.*
* **Any job**: Jobs can be [manually assigned to a Company](https://helpcenter.veeam.com/docs/vac/provider_admin/assign_vbr_jobs.html).

## Known Issues

* *None*

## Requirements

* Veeam Service Provider Console v9.4
  * Portal Administrator account used to access the REST API
  * REST API version used: `3.8`
* Hosted VBR server(s) managed by VSPC. [See Veeam documentation for more information.](https://helpcenter.veeam.com/docs/vac/provider_quick_start/manage_vbr_hosted.html)
* Network connectivity
  * The server executing the script needs to be able to access the VSPC REST API
* PowerShell 7.3 or newer

## Usage

Get-Help .\Get-VspcHostedUsage.ps1 -Full

```powershell
.\Get-VspcHostedUsage.ps1 -Server "vspc.contoso.local" -Credential (Get-Credential)
```

Sample output:

![sample output](sample_usage.png)

## Upgrading from v1.0

* Usage now includes every hypervisor. Previously, only VCD backup jobs were included, so **expect numbers to increase** if hosted servers protect other platforms.
* Usage is now collected per hosted server instead of per job, so VMs that no longer belong to a backup job can also be included.
* Workloads assigned to the Service Provider are now included as a separate entry. Use the new `Type` property to identify it.
* VSPC v9.4 is now required. REST API v3.4, used by v1.0, is [no longer supported by Veeam](https://helpcenter.veeam.com/references/vac/9.4/rest/3.6.1/tag/SectionChangelog) as of VSPC v9.1.
