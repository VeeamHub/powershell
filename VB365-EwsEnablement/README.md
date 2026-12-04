# VB365 EWS Enablement

`vb365-EwsEnablement.ps1` adds the Exchange Online application used by Veeam Backup for
Microsoft 365 (VB365) to the tenant's EWS allow list, without disturbing any other app IDs
already on it.

Microsoft 365 tenants can restrict EWS (Exchange Web Services) access to a list of
application IDs (`EwsAllowedAppIDs`), or disable EWS tenant-wide (`EwsEnabled`). If the
VB365 application isn't allowed, VB365 can fail to back up or process Exchange Online
mailboxes. The script determines the application ID, checks it against the Exchange Online
configuration and adds it if needed.

> This script was created with the assistance of an AI coding tool (Claude/Anthropic).
> Review and test it in a lab environment before relying on it in production; provided
> as-is, with no warranty.

## What it does

1. **Asks what the run is for:**
   - **[1] Existing organization:** the organization is already added to VB365; the
     application ID is read from VB365.
   - **[2] New organization registration:** the organization is not in VB365 yet (e.g. a new
     setup), so the application ID is selected from Entra ID instead.
2. **Loads only the modules that mode needs** (see [Requirements](#requirements)), installs
   missing ones for the current user, and stops if any fails to load. Module copies bundled
   in the VB365 install folder are never used.
3. **Determines the application ID:**
   - **Mode 1:** connects to the VB365 server (asks for the server name if not connected),
     lists the organizations and reads the selected one's
     `Office365ExchangeConnectionSettings.ApplicationId`.
   - **Mode 2:** connects to Microsoft Graph, optionally filters by a name or part of a name
     (case-insensitive), and lists the matching applications to select from. The list
     contains the tenant's app registrations plus service principals of apps registered in
     other tenants; Microsoft first-party apps and duplicates are left out. Each entry shows
     name, application ID, type, and created / last modified time (UTC), see
     [Timestamps in mode 2](#timestamps-in-mode-2).
4. **Asks for confirmation**, then connects to Exchange Online.
5. **Checks `EwsEnabled`** and offers to set it to `$true` if it isn't.
6. **Reads `EwsAllowedAppIDs`.** If the list comes back empty, you must confirm it is
   genuinely empty; otherwise the script aborts, since a failed read could lead to wiping out
   an existing list.
7. **Adds the application ID** if it isn't in the list yet (after confirmation).
   `Set-OrganizationConfig -EwsAllowedAppIDs` replaces the whole value, so the script appends
   the ID to the existing list before writing it back. It then re-reads the list and reports
   the actual result: the error if the write failed, or a warning if the ID isn't present yet.
8. **Shows the final `EwsAllowedAppIDs`** and disconnects from Exchange Online, Microsoft
   Graph and VB365, also when the script exits early or fails.

### Timestamps in mode 2

Entra ID stores no last-modified time on applications and no timestamps on service
principals, so part of the information comes from the directory audit log:

| Column        | App registration                  | Service principal                       |
|---------------|-----------------------------------|-----------------------------------------|
| Created       | `createdDateTime` of the app      | "Add service principal" audit event     |
| Last modified | Latest "Update application" event | Latest "Update service principal" event |

The audit log only covers its retention period (7 days for Entra ID Free, 30 days for
P1/P2); older events show as `not in audit log`. If `AuditLog.Read.All` can't be granted or
the log can't be read, the script continues without it and these values show as `n/a`.

## Requirements

- PowerShell 7 (enforced via `#Requires -Version 7.0`)
- `ExchangeOnlineManagement` module (installed automatically if missing)
- An account that can change the Exchange Online organization configuration (Exchange
  Administrator or equivalent)
- **Mode 1:** the VB365 console install (for `Veeam.Archiver.PowerShell.dll`) and access to
  the VB365 server
- **Mode 2:** `Microsoft.Graph.Applications` and `Microsoft.Graph.Reports` modules
  (installed automatically if missing), and consent for the delegated Graph permissions
  `Application.Read.All` and `AuditLog.Read.All`. Reading the audit log also needs a role
  such as Reports Reader, Security Reader or Global Reader.

## Parameters

| Parameter             | Default                                                          | Description |
|-----------------------|------------------------------------------------------------------|-------------|
| `-ArchiverModulePath` | `C:\Program Files\Veeam\Backup365\Veeam.Archiver.PowerShell.dll` | Mode 1 only. Path to the root `Veeam.Archiver.PowerShell.dll`; override if VB365 is installed elsewhere. Don't point it to the `.psd1` manifest, which loads an outdated module version (6.0). The DLL is imported by path because importing by module name in pwsh 7 drops `-Confirm:$false` on some VB365 cmdlets. |

## Usage

```powershell
./vb365-EwsEnablement.ps1
```

The script is interactive: it asks for the mode, then for the VB365 server and organization
(mode 1) or an optional name filter and the application (mode 2), and for confirmation (y/n)
before each change to Exchange Online.

If VB365 is installed to a non-default path:

```powershell
./vb365-EwsEnablement.ps1 -ArchiverModulePath 'D:\Veeam\Backup365\Veeam.Archiver.PowerShell.dll'
```

## Notes

- VB365 and Entra ID are only read; nothing is changed there.
- Exchange Online is only changed after you confirm each prompt.
- In mode 2, the allow list entry doesn't depend on the VB365 registration; add the
  organization to VB365 with the same application before or after running the script.

## Author

- **Author:** David Bewernick
- **Last Modification Date:** 2026-12-04
- **License:** MIT
