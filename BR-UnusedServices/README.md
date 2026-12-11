# Set-VbrUnusedServices

A PowerShell script for Veeam Backup & Replication 13.2 servers on Windows. It finds the
services from [Veeam KB4848](https://www.veeam.com/kb4848) that your backup infrastructure
does not use, and turns them off from a simple checklist window to save memory.

VBR installs a service for every platform plug-in (AWS, Azure, Google Cloud, Proxmox, Xen,
KubeVirt and others) and several optional features (CDP, Cloud Connect, DataAI Command
Platform, telemetry). In 13.2 they all start automatically, whether you use them or not.
On a typical server that is about 1 GB of memory.

## Important note
Please be aware that the provided code is only an example and is not officially tested or
supported by Veeam. Use it at your own risk and test it in a lab environment first.

> This script was created with the assistance of an AI coding tool (Claude/Anthropic).
> Review and test it in a lab environment before relying on it in production. It is
> provided as-is, with no warranty.

![The Set-VbrUnusedServices window in dark mode, listing KB4848 services with their status, startup type, default, memory use, config DB evidence and recommendation](docs/screenshot.png)

## What it does

- Reads the VBR configuration database (SQL Server or PostgreSQL, read-only queries) and
  looks for real usage of each KB4848 service:
  - Platform plug-ins: registered servers, workers, appliances, jobs and backups.
  - CDP: CDP policies and Universal CDP guests.
  - Cloud Connect: tenants and cloud gateway pools.
  - DataAI Command Platform and OpenTelemetry: no reliable signal, so these are always
    marked **Review** and left for you to decide.
- Shows every service with its status, startup type, installation default, memory use,
  the evidence found and a recommendation:
  - **Unused, safe to turn off** (green, pre-checked)
  - **Review** (amber): no reliable signal, or only old backups exist and restores may
    still need the plug-in
  - **In use, keep** (asks for confirmation before you turn it off)
  - **Not installed** (grey)
- Applies the startup type you pick to the checked services:
  - **Manual** (default): set to Manual and stop. Avoids the upgrade errors that
    Disabled services can cause.
  - **Disabled**: set to Disabled and stop.
  - **Installation default**: restore each service's original automatic startup type and
    start it.
- Unchecked services are never changed.
- Light and dark themes, defaulting to your Windows app theme.

## Requirements

- Windows PowerShell 5.1 (PowerShell 7 should also work).
- Run on the VBR server itself (local server only).
- Administrator rights for the GUI; the script relaunches itself elevated if needed.
- For a PostgreSQL configuration database, `psql.exe` (installed with PostgreSQL) and
  Windows authentication to the database, as VBR sets up by default.

## Usage

```powershell
# Open the checklist window
.\Set-VbrUnusedServices.ps1

# Print the analysis to the console without changing anything
.\Set-VbrUnusedServices.ps1 -ReportOnly
```

Before changing a service, the script saves its automatic startup type to
`%ProgramData%\VbrServiceTrimmer\original-start-types.json` so
**Installation default** can restore it. Every change is logged to `changes.log` in the
same folder.

## Things to know

- **Rerun after upgrades and configuration restores.** VBR upgrades can switch these
  services back to automatic, and a configuration restore starts every Veeam service,
  including those set to Manual.
- **Turn a service back on before using its feature.** Before you add a server or create a
  job or policy for a platform or feature you turned off, select it, choose
  **Installation default** and click OK. While a plug-in service is stopped, its platform
  may not appear under Add Server in the console.
- **Expected warnings.** While the AWS, Azure or Google Cloud plug-in services are off,
  configuration backups may finish with warnings that VBR cannot connect to those plug-ins.
  KB4848 describes these as expected.
- **Version.** KB4848 covers VBR 13.2. On other versions the script shows a warning because
  the service list may differ.

## License

MIT. See the [repository license](../LICENSE).
