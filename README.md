# Wiki.js Windows Upgrade Utility

A repeatable PowerShell upgrade workflow for **Wiki.js 3.x** installed directly on Windows and managed as a Windows service through **NSSM**.

The script downloads the latest Wiki.js release, prepares dependencies before downtime, preserves local configuration and custom assets, swaps the installation, and restarts the service. It provides console diagnostics, a timestamped transcript, and a best-effort application rollback if deployment or startup fails.

> **Important:** Back up your **database separately** before upgrading. Wiki.js database migrations may not be reversible, even if the previous application files are restored. This script is for **Wiki.js 3.x**, not upgrades from 2.x.

## Default environment

| Setting | Default |
| --- | --- |
| Script | `Updated-WikiJS.ps1` |
| Installation directory | `C:\wiki3` |
| Windows service name | `WikiJS` (case-insensitive) |
| Service manager | NSSM |
| Node.js executable | `C:\Program Files\nodejs\node.exe` |
| NSSM working directory | `C:\wiki3` |
| NSSM application arguments | `--no-experimental-webstorage backend` |
| Service identity | `LocalSystem` |
| Upgrade logs | `C:\WikiJS-Upgrade-Logs\Upgrade-YYYYMMDD-HHMMSS.log` |
| Backup folder | `C:\wiki3-backup-YYYYMMDD-HHMMSS` |

These values reflect the deployment for which the script was developed. Review the configuration variables at the top of the script before using it elsewhere.

## Requirements

- Windows PowerShell **5.1**, launched **as Administrator**.
- An existing **Wiki.js 3.x** installation with a valid, nonempty `config.yml`.
- **Node.js 26.x**, with `npm.cmd` available on `PATH`.
- `tar.exe`, `icacls.exe`, and NSSM installed and available as needed.
- A configured, running `WikiJS` Windows service.
- Network access to GitHub releases and npm packages.
- Enough disk space for the download, staging directory, and full backup of the current installation.
- A verified, separate database backup before each upgrade.

### NSSM configuration

Inspect the current service settings:

```powershell
nssm get WikiJS Application
nssm get WikiJS AppDirectory
nssm get WikiJS AppParameters
nssm get WikiJS ObjectName
```

Expected values for this installation:

```text
C:\Program Files\nodejs\node.exe
C:\wiki3
--no-experimental-webstorage backend
LocalSystem
```

If needed, update the application arguments:

```powershell
nssm set WikiJS AppParameters "--no-experimental-webstorage backend"
```

NSSM configuration changes take effect on the next service start.

## Usage

1. Save `Updated-WikiJS.ps1` on the server (for example, `C:\Updated-WikiJS.ps1`).
2. Back up the Wiki.js database independently.
3. Open **PowerShell as Administrator**.
4. Run:

```powershell
& "C:\Updated-WikiJS.ps1"
```

The script displays numbered stages and writes a transcript to `C:\WikiJS-Upgrade-Logs`.

## Upgrade workflow

1. **Validate** the installation, configuration file, required commands, and service.
2. **Download** the latest `wiki-js.tar.gz` release from GitHub.
3. **Extract** the release into a timestamped staging directory.
4. **Install production dependencies** in the staged `backend` folder using `npm.cmd ci --omit=dev`.
5. **Stop** the NSSM-managed Wiki.js service.
6. **Preserve and verify** `config.yml`, including a nonempty-file check and SHA-256 comparison.
7. **Preserve custom assets** according to the rules below.
8. **Check service permissions**. For `LocalSystem`, avoid expensive recursive ACL rewrites; diagnose specific access-denied errors if they occur.
9. **Back up and deploy** by renaming the existing installation and moving the staged installation into place.
10. **Start and check** the Windows service, then display completion details.

The service remains online during download, extraction, and dependency installation. Downtime begins when the service is stopped for the file swap.

## What is preserved?

| Path | Behavior |
| --- | --- |
| `config.yml` | Preserved and verified |
| `assets\favicon.ico` | Preserved |
| `assets\<custom-folder>\` | Every immediate subfolder other than `_assets` is copied recursively |
| `assets\_assets\` | **Not** copied from the previous installation; the new release supplies its own content |
| Other loose files directly inside `assets\` | Not preserved by the custom-assets step |
| Entire old installation | Retained as a timestamped backup on successful upgrade |

**Note:** If you use local file storage elsewhere in the installation tree, add explicit preservation logic before running the script. Custom asset folders that conflict with folders in the new release should be reviewed rather than silently overwritten.

## Logs and diagnostics

The script logs step-by-step progress, elapsed times, npm output, service operations, and failures. Look in:

```text
C:\WikiJS-Upgrade-Logs\Upgrade-YYYYMMDD-HHMMSS.log
```

NSSM's own stdout/stderr paths are configurable and may differ from the upgrade transcript. Inspect them with:

```powershell
nssm get WikiJS AppStdout
nssm get WikiJS AppStderr
```

**Recommendation:** Configure NSSM stdout/stderr logs **outside** `C:\wiki3`, so they remain accessible while the installation directory is renamed during an upgrade or rollback.

### Useful checks

```powershell
Get-Service WikiJS
(Get-Item 'C:\wiki3\config.yml').Length
node --version
```

To review recent NSSM events:

```powershell
Get-WinEvent -FilterHashtable @{
    LogName = 'Application'
    StartTime = (Get-Date).AddMinutes(-30)
} -ErrorAction SilentlyContinue |
    Where-Object { $_.ProviderName -eq 'nssm' -and $_.Message -match 'WikiJS' } |
    Select-Object TimeCreated, Id, Message |
    Format-List
```

### Troubleshooting

- **`npm warn deprecated ...`**: A warning is not necessarily a failed installation. The script should check npm's **exit code**, not treat stderr output alone as fatal. This matters especially on Windows PowerShell 5.1.
- **`config.yml` is empty**: Do not continue. Restore a valid configuration from a trusted backup before upgrading.
- **`Cannot find any service with service name ''`**: Inspect the `Wait-ServiceStatus` helper and its calls. Pass `-ServiceName $ServiceName` and the appropriate `-Status` (`Stopped` after stopping, `Running` after starting).
- **Permissions step appears frozen**: Recursive `icacls /T /Q` can touch thousands of `node_modules` files without output. For this deployment's `LocalSystem` identity, the script avoids an unnecessary recursive rewrite.
- **Service fails to start after deployment**: Inspect NSSM stdout/stderr and Windows Application events **before** discarding the failed installation. A successful Windows service status alone does not prove the Wiki.js HTTP application is healthy.

## Backups and rollback

The previous application directory is retained as:

```text
C:\wiki3-backup-YYYYMMDD-HHMMSS
```

On a deployment or startup error, the script can attempt to restore the previous application directory and restart the service. A failed upgraded directory may be retained as:

```text
C:\wiki3-failed-YYYYMMDD-HHMMSS
```

**Rollback is best-effort.** It restores application files, not the database, and cannot reverse a schema migration. Keep database backups and confirm compatibility before attempting a manual downgrade.

## After upgrading

- [ ] Confirm the Wiki.js website loads and basic navigation works.
- [ ] Check **Administration > Extensions** and reinstall any missing extensions.
- [ ] Verify the favicon and custom assets.
- [ ] Review the upgrade transcript and NSSM logs for warnings.
- [ ] Retain the backup until the site and integrations are verified.

## References

- [Official Wiki.js upgrade guide](https://docs.js.wiki/setup/upgrade)
- [Wiki.js local file system storage](https://docs.js.wiki/admin/storage/disk)
- [Latest Wiki.js release archive](https://github.com/requarks/wiki/releases/latest/download/wiki-js.tar.gz)

## Disclaimer

This is an administrative convenience script tailored to a specific Windows/NSSM deployment, not an official Wiki.js updater. Test changes in a nonproduction environment when possible. Review the PowerShell script and backup strategy before using it on another server.
