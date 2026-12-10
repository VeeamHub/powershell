# Add-VBRGatewayToObjectRepos

## Author

Markus Hartmann (@markushartmann-dev)

Source repository: https://github.com/markushartmann-dev/vbr-objectstorage-gatewaymanager

***NOTE:*** Before executing this script in a production environment, I strongly recommend you:

* Create a configuration backup
* Fully understand what the script is doing
* Test the script in a lab environment (dry run first)
* Execute the script on the VBR server

## Known Issues

* Archive tier extents are not covered
* Only tested in production with S3 compatible repositories (Object First Ootbi). Other object storage types are mapped based on the Veeam PowerShell reference.

PowerShell script for **Veeam Backup & Replication 13.x** that adds an additional gateway server to many object storage repositories at once, without touching the existing gateway servers.

> [!WARNING]
> **Create a VBR configuration backup before you run this script with `-Apply`.**
> See [Before you run `-Apply`](#before-you-run--apply).

## Why

You deploy a new proxy and want it to act as gateway server for your object storage repositories. With 30, 50 or more repositories, editing each one in the console (*Edit > Account > Connection mode > Choose...*) gets tedious and error-prone.

The obvious one-liner is dangerous:

```powershell
# DON'T do this
Get-VBRObjectStorageRepository | ForEach-Object {
    Set-VBRAmazonS3CompatibleRepository -Repository $_ -ConnectionType Gateway -GatewayServer $newGw
}
```

`-GatewayServer` **replaces** the complete gateway list. The loop above would leave every repository with only the new server.

This script reads the current list per repository, appends the new server and writes the full list back.

## Features

- **Dry run by default:** nothing changes without `-Apply`
- **Plan view:** action per repository (`ADD`, `SKIP: already present`, `SKIP: Direct mode`, ...)
- **SOBR awareness:** shows which SOBR and tier (performance / capacity / archive) each repository belongs to
- **Gateway matrix:** host names sorted, one column per existing gateway combination; deviations are highlighted
- **Rollback baseline:** current state saved as CSV before any change
- **Pilot first:** one repository is changed, you verify in the console, then confirm the rest
- **Verification:** each repository is read back after the change and compared with the target list
- **Rollback mode:** restore the gateway lists from the baseline CSV
- **Full transcript** of every run

## Requirements

- Veeam Backup & Replication 13.x (tested with 13.2)
- PowerShell version 7.0 or newer
- Run on the VBR server (connects to `localhost` if no session exists)
- The new gateway server is already added under *Managed Servers*
- Repositories in **Gateway** connection mode. Repositories in Direct mode are skipped.

Supported repository types (anything else is skipped):

| Object type | Cmdlet |
|---|---|
| S3 compatible (incl. Object First, smart object storage integrated) | `Set-VBRAmazonS3CompatibleRepository` |
| Amazon S3 | `Set-VBRAmazonS3Repository` |
| Azure Blob | `Set-VBRAzureBlobRepository` |
| Google Cloud | `Set-VBRGoogleCloudRepository` |
| IBM Cloud | `Set-VBRIBMCloudRepository` |
| Wasabi | `Set-VBRWasabiRepository` |

Tested in production with S3 compatible repositories only. The other types are mapped based on the Veeam PowerShell reference.

## Usage

```powershell
# 1. Dry run: review plan and gateway matrix
.\Add-VBRGatewayToObjectRepos.ps1 -GatewayName gw05.lab.local

# 2. Optional: limit to repositories by name or object storage endpoint
.\Add-VBRGatewayToObjectRepos.ps1 -GatewayName gw05.lab.local -RepositoryFilter 'obj-repo-*'
.\Add-VBRGatewayToObjectRepos.ps1 -GatewayName gw05.lab.local -ServicePointFilter '*10.0.0.10*'

# 3. Apply (confirmation + pilot repository + confirmation for the rest)
.\Add-VBRGatewayToObjectRepos.ps1 -GatewayName gw05.lab.local -Apply

# 4. Rollback
.\Add-VBRGatewayToObjectRepos.ps1 -RollbackCsv 'C:\Temp\VBR-GatewayChange\20261210-1015_Before.csv'
```

### Parameters

| Parameter | Description |
|---|---|
| `-GatewayName` | Name of the new gateway server, exactly as listed under Managed Servers |
| `-RepositoryFilter` | Wildcard filter on repository name (default `*`) |
| `-ServicePointFilter` | Wildcard filter on the service point (default `*`) |
| `-Apply` | Perform the changes. Without it: dry run |
| `-NoPilot` | Skip the pilot repository (not recommended) |
| `-Force` | Pass `-Force` to the Veeam Set cmdlet |
| `-RollbackCsv` | Restore gateway lists from a `*_Before.csv` |
| `-OutputPath` | Folder for logs and CSVs (default `C:\Temp\VBR-GatewayChange`) |

### Output files

| File | Content |
|---|---|
| `<timestamp>_Before.csv` | Current state per repository incl. gateway IDs (rollback baseline) |
| `<timestamp>_Plan.csv` | Planned action per repository |
| `<timestamp>_Result.csv` | Result per repository after `-Apply` |
| `<timestamp>_Transcript.log` | Full PowerShell transcript |

## Example output (dry run, shortened)

```
Gateway matrix (host names sorted, X = gateway active on repository):
  Gateway                       V1 (31 repos)   V2 (3 repos)
  ------------------------------------------------------------
  gw01.lab.local                X               X
  gw02.lab.local                X               X
  gw03.lab.local                -               X                 <-- deviation
  gw04.lab.local                X               X
  gw05.lab.local                +               +                 <-- will be added

  V1: 31 repos (see plan CSV)
  V2: obj-repo-09, obj-repo-10, obj-repo-11
```

## Screenshots from a production run

36 S3 compatible repositories (Object First Ootbi) in two SOBRs, one Linux gateway to add. The gateway was already present on 32 repositories, so this run only touched the 2 missing ones. Two repositories in Direct mode were skipped. Host, repository and job names are blurred.

**Steps 1 and 2:** dry run first, then the same call with `-Apply`. Gateway validation and repository scan.

![Gateway validation and repository scan](images/01-validate-and-scan.png)

**Step 3:** plan per repository with SOBR/tier, summary and gateway matrix. Only the 2 repositories without the new gateway get `ADD`.

![Plan per repository and gateway matrix](images/02-plan-and-matrix.png)

**Step 4:** running sessions are listed, confirmation, pilot repository (9 -> 10 gateways), second confirmation for the rest.

![Apply with pilot repository](images/03-apply-with-pilot.png)

**Done:** result per repository, paths to result CSV, rollback command and transcript.

![Result and rollback command](images/04-done.png)

## What about the SOBR?

A scale-out backup repository has no gateway setting of its own. For object storage extents, gateway list and connection mode live on the extent repository, and that's what this script changes. The SOBR picks up the new gateway automatically.

**Not covered:** archive tier extents (`Get-VBRArchiveObjectStorageRepository`) have their own gateway settings. Change those separately.

## Before you run `-Apply`

The script does **not** check:

- network access from the new gateway to all object storage endpoints (HTTPS/443)
- certificate trust for the object storage endpoints on the new gateway
- whether the new gateway has the same hardening/role as the existing ones

> [!WARNING]
> **Create a VBR configuration backup first.**
> The `*_Before.csv` only restores the gateway lists. If anything else goes wrong, the configuration backup brings back the complete VBR configuration.

Run it outside the backup window. The script lists running sessions before asking for confirmation.

## Disclaimer

Not an official Veeam tool. Use at your own risk, always start with a dry run and keep the `*_Before.csv`.
