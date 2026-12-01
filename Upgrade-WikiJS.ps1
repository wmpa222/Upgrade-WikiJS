#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Automated Wiki.js 3.x Upgrade for Windows / NSSM

.DESCRIPTION
    Downloads the latest Wiki.js release.
    Extracts the application into a staging directory.
    Installs backend dependencies.
    Preserves configuration and custom assets.
    Stops the NSSM service.
    Backs up the existing installation.
    Deploys the new version.
    Restarts and verifies the service.

    Preserves:
      config.yml
      assets\favicon.ico
      All directories under assets except _assets

    Logs:
      Download progress
      Extraction details
      npm output
      Service operations
      Permissions
      Errors and timings

.NOTES
    Installation: C:\wiki3
    Service: wikiJS
    Requires: Administrator PowerShell
    Supported: Wiki.js 3.x
#>

$ErrorActionPreference = "Stop"
$ProgressPreference = "Continue"

# ============================================================
# CONFIGURATION
# ============================================================

$WikiPath = "C:\wiki3"
$ServiceName = "wikiJS"

$DownloadURL = "https://github.com/requarks/wiki/releases/latest/download/wiki-js.tar.gz"

$Timestamp = Get-Date -Format "yyyyMMdd-HHmmss"

$ParentPath = Split-Path $WikiPath -Parent
$FolderName = Split-Path $WikiPath -Leaf

$BackupPath = Join-Path $ParentPath "$FolderName-backup-$Timestamp"
$StagePath = Join-Path $ParentPath "$FolderName-upgrade-$Timestamp"
$Archive = Join-Path $ParentPath "$FolderName-download-$Timestamp.tar.gz"

$LogDirectory = Join-Path $ParentPath "WikiJS-Upgrade-Logs"
$LogFile = Join-Path $LogDirectory "Upgrade-$Timestamp.log"

$OldMoved = $false
$ServiceStopped = $false
$TranscriptStarted = $false
$UpgradeSucceeded = $false

$TotalTimer = [System.Diagnostics.Stopwatch]::StartNew()

# ============================================================
# HELPERS
# ============================================================

function Write-Step {
    param([string]$Message)

    Write-Host ""
    Write-Host "============================================================" -ForegroundColor DarkGray
    Write-Host "==> $Message" -ForegroundColor Cyan
    Write-Host "============================================================" -ForegroundColor DarkGray
}

function Write-Info {
    param([string]$Message)

    Write-Host "[INFO] $Message" -ForegroundColor Gray
}

function Write-Success {
    param([string]$Message)

    Write-Host "[OK] $Message" -ForegroundColor Green
}

function Write-WarningMessage {
    param([string]$Message)

    Write-Host "[WARNING] $Message" -ForegroundColor Yellow
}

function Assert-ExitCode {
    param(
        [string]$Operation,
        [int]$ExitCode
    )

    if ($ExitCode -ne 0) {
        throw "$Operation failed with exit code $ExitCode"
    }
}

function Wait-ServiceStatus {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ServiceName,

        [Parameter(Mandatory = $true)]
        [System.ServiceProcess.ServiceControllerStatus]$Status
    )

    Write-Info "Waiting for service '$ServiceName' to reach '$Status'..."

    if ([string]::IsNullOrWhiteSpace($ServiceName)) {
        throw "Wait-ServiceStatus received an empty service name."
    }

    $Service = Get-Service -Name $ServiceName -ErrorAction Stop

    $Service.WaitForStatus(
        $Status,
        [TimeSpan]::FromSeconds(60)
    )

    Write-Success "Service '$ServiceName' is now $Status"
}


function Test-ConfigFile {
    param([string]$Path)

    if (!(Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Configuration file not found: $Path"
    }

    $File = Get-Item -LiteralPath $Path

    if ($File.Length -eq 0) {
        throw "Configuration file is EMPTY: $Path"
    }

    if ([string]::IsNullOrWhiteSpace(
        [System.IO.File]::ReadAllText($Path)
    )) {
        throw "Configuration file contains only whitespace: $Path"
    }

    Write-Success "Configuration exists ($($File.Length) bytes)"
}

function Invoke-NativeCommand {
    param(
        [string]$Command,
        [string]$Description
    )

    Write-Info "Executing: $Command"
    Write-Info "Working directory: $(Get-Location)"
    Write-Host ""

    $Timer = [System.Diagnostics.Stopwatch]::StartNew()

    # Run through cmd.exe so npm warnings on stderr
    # do not become PowerShell terminating errors.
    #
    # Merge stderr into stdout inside cmd.exe.
    # PowerShell receives normal output.
    #
    # The actual process exit code determines success.

    & cmd.exe /d /s /c "$Command 2>&1" |
        ForEach-Object {
            Write-Host $_
        }

    $ExitCode = $LASTEXITCODE

    $Timer.Stop()

    Write-Host ""
    Write-Info "$Description duration: $($Timer.Elapsed.ToString())"
    Write-Info "$Description exit code: $ExitCode"

    Assert-ExitCode $Description $ExitCode

    Write-Success "$Description completed successfully"
}

function Grant-ServicePermissions {
    param(
        [string]$Path,
        [string]$ServiceAccount
    )

    Write-Info "Checking service account permissions"
    Write-Info "Account: $ServiceAccount"
    Write-Info "Directory: $Path"

    if ($ServiceAccount -in @(
        "LocalSystem",
        "NT AUTHORITY\SYSTEM"
    )) {
        Write-Success "Service runs as LocalSystem."
        Write-Info "Skipping recursive permission changes."
        return
    }

    Write-Info "Granting service account access..."

    $Identity = New-Object System.Security.Principal.NTAccount($ServiceAccount)

    $SID = $Identity.Translate(
        [System.Security.Principal.SecurityIdentifier]
    ).Value

    $Permission = "*${SID}:(OI)(CI)M"

    # Apply inheritable permissions to the root directory.
    # Existing children are not modified recursively.
    & icacls.exe $Path /grant $Permission

    if ($LASTEXITCODE -ne 0) {
        throw "Failed to configure permissions."
    }

    Write-Success "Permissions configured"
}

function Show-WikiJSDiagnostics {
    param(
        [string]$ServiceName = "WikiJS",
        [string]$WikiPath = "C:\wiki3",
        [datetime]$Since = (Get-Date).AddMinutes(-10)
    )

    if ([string]::IsNullOrWhiteSpace($ServiceName)) {
        $ServiceName = "WikiJS"
    }

    Write-Step "DIAGNOSTICS - Investigating Wiki.js startup failure"

    # --------------------------------------------------------
    # Service status
    # --------------------------------------------------------

    Write-Host "`n--- Windows Service ---" -ForegroundColor Yellow

    Get-Service -Name $ServiceName -ErrorAction SilentlyContinue |
        Format-List Name, DisplayName, Status

    # --------------------------------------------------------
    # NSSM configuration
    # --------------------------------------------------------

    Write-Host "`n--- NSSM Configuration ---" -ForegroundColor Yellow

    foreach ($Setting in @(
        "Application",
        "AppDirectory",
        "AppParameters",
        "ObjectName",
        "AppStdout",
        "AppStderr"
    )) {

        Write-Host "${Setting}: " -NoNewline

        & nssm.exe get $ServiceName $Setting

    }

    # --------------------------------------------------------
    # Node.js processes
    # --------------------------------------------------------

    Write-Host "`n--- Running Node.js Processes ---" -ForegroundColor Yellow

    Get-CimInstance Win32_Process |
        Where-Object {
            $_.Name -eq "node.exe"
        } |
        Select-Object ProcessId, ParentProcessId, CommandLine |
        Format-List

    # --------------------------------------------------------
    # Windows Application Event Log
    # --------------------------------------------------------

    Write-Host "`n--- Recent NSSM Events ---" -ForegroundColor Yellow

    Get-WinEvent -FilterHashtable @{
        LogName = "Application"
        StartTime = $Since
    } -ErrorAction SilentlyContinue |
        Where-Object {
            $_.ProviderName -eq "nssm" -and
            $_.Message -match [regex]::Escape($ServiceName)
        } |
        Select-Object -First 20 TimeCreated, Id, Message |
        Format-List

    # --------------------------------------------------------
    # Windows Service Control Manager Events
    # --------------------------------------------------------

    Write-Host "`n--- Windows Service Errors ---" -ForegroundColor Yellow

    Get-WinEvent -FilterHashtable @{
        LogName = "System"
        StartTime = $Since
    } -ErrorAction SilentlyContinue |
        Where-Object {
            $_.ProviderName -eq "Service Control Manager" -and
            $_.Message -match [regex]::Escape($ServiceName)
        } |
        Select-Object -First 15 TimeCreated, Id, Message |
        Format-List

    # --------------------------------------------------------
    # Wiki.js Logs
    # --------------------------------------------------------

    Write-Host "`n--- Wiki.js Application Logs ---" -ForegroundColor Yellow

    $LogDirectories = @(
        (Join-Path $WikiPath "logs"),
        "C:\WikiJS-Logs"
    )

    foreach ($Directory in $LogDirectories) {

        if (!(Test-Path -LiteralPath $Directory)) {
            continue
        }

        Write-Host "`nChecking $Directory" -ForegroundColor Cyan

        $Logs = Get-ChildItem `
            -LiteralPath $Directory `
            -File `
            -Filter "*.log" |
            Where-Object {
                $_.LastWriteTime -ge $Since
            } |
            Sort-Object LastWriteTime -Descending |
            Select-Object -First 5

        foreach ($Log in $Logs) {

            Write-Host ""
            Write-Host "FILE: $($Log.FullName)" -ForegroundColor Cyan
            Write-Host "SIZE: $($Log.Length) bytes"
            Write-Host "MODIFIED: $($Log.LastWriteTime)"
            Write-Host "----------------------------------------"

            Get-Content -LiteralPath $Log.FullName -Tail 80

        }

    }

    Write-Host ""
    Write-Host "========== END DIAGNOSTICS ==========" -ForegroundColor Cyan
}

# ============================================================
# INITIALIZE LOGGING
# ============================================================

New-Item `
    -ItemType Directory `
    -Path $LogDirectory `
    -Force | Out-Null

Start-Transcript -Path $LogFile -ErrorAction Stop | Out-Null
$TranscriptStarted = $true

# ============================================================
# MAIN UPGRADE
# ============================================================

try {

    Write-Host ""
    Write-Host "============================================================" -ForegroundColor Cyan
    Write-Host "                 Wiki.js Upgrade Utility" -ForegroundColor Cyan
    Write-Host "============================================================" -ForegroundColor Cyan

    Write-Host ""
    Write-Host "Started:      $(Get-Date)"
    Write-Host "Installation: $WikiPath"
    Write-Host "Service:      $ServiceName"
    Write-Host "Backup:       $BackupPath"
    Write-Host "Log:          $LogFile"

    # --------------------------------------------------------
    # STEP 1 - VALIDATE
    # --------------------------------------------------------

    Write-Step "1/10 - Validating environment"

    Test-ConfigFile "$WikiPath\config.yml"

    foreach ($Command in @("node.exe", "npm.cmd", "tar.exe", "icacls.exe")) {

        $Found = Get-Command $Command -ErrorAction SilentlyContinue

        if (!$Found) {
            throw "Required command not found: $Command"
        }

        Write-Success "$Command found: $($Found.Source)"
    }

    Write-Info "Node version: $(& node.exe --version)"
    Write-Info "npm version: $(& npm.cmd --version)"

    $Service = Get-Service -Name $ServiceName -ErrorAction Stop

    if ($Service.Status -ne "Running") {
        throw "Service $ServiceName must be running before upgrade."
    }

    Write-Success "Service is running"

    # Get NSSM service account

    $ServiceDetails = Get-CimInstance Win32_Service |
        Where-Object { $_.Name -eq $ServiceName }

    if (!$ServiceDetails) {
        throw "Unable to retrieve Windows service configuration."
    }

    $ServiceAccount = $ServiceDetails.StartName

    Write-Info "Service account: $ServiceAccount"
    Write-Info "Service executable: $($ServiceDetails.PathName)"

    # Verify NSSM configuration

    if (Get-Command nssm.exe -ErrorAction SilentlyContinue) {

        $NSSMDirectory = & nssm.exe get $ServiceName AppDirectory
        $NSSMApplication = & nssm.exe get $ServiceName Application
        $NSSMParameters = & nssm.exe get $ServiceName AppParameters

        Write-Info "NSSM directory: $NSSMDirectory"
        Write-Info "NSSM application: $NSSMApplication"
        Write-Info "NSSM parameters: $NSSMParameters"

        if ($NSSMDirectory.TrimEnd('\') -ine $WikiPath.TrimEnd('\')) {
            throw "NSSM working directory does not match $WikiPath"
        }

    }

    # Ensure paths do not already exist

    foreach ($Path in @($BackupPath, $StagePath, $Archive)) {

        if (Test-Path -LiteralPath $Path) {
            throw "Upgrade path already exists: $Path"
        }

    }

    # --------------------------------------------------------
    # STEP 2 - DOWNLOAD
    # --------------------------------------------------------

    Write-Step "2/10 - Downloading latest Wiki.js"

    Write-Info "Source: $DownloadURL"
    Write-Info "Destination: $Archive"

    $Timer = [System.Diagnostics.Stopwatch]::StartNew()

    Invoke-WebRequest `
        -Uri $DownloadURL `
        -OutFile $Archive `
        -UseBasicParsing

    $Timer.Stop()

    if (!(Test-Path -LiteralPath $Archive)) {
        throw "Download failed."
    }

    $File = Get-Item -LiteralPath $Archive

    if ($File.Length -eq 0) {
        throw "Downloaded archive is empty."
    }

    Write-Success "Download complete"
    Write-Info "Size: $([Math]::Round($File.Length / 1MB, 2)) MB"
    Write-Info "Duration: $($Timer.Elapsed.ToString())"

    # --------------------------------------------------------
    # STEP 3 - EXTRACT
    # --------------------------------------------------------

    Write-Step "3/10 - Extracting Wiki.js"

    Write-Info "Creating staging directory: $StagePath"

    New-Item `
        -ItemType Directory `
        -Path $StagePath | Out-Null

    $Timer = [System.Diagnostics.Stopwatch]::StartNew()

    Write-Info "Extracting archive..."

    & tar.exe -xzf $Archive -C $StagePath

    Assert-ExitCode "Archive extraction" $LASTEXITCODE

    $Timer.Stop()

    $Files = @(Get-ChildItem $StagePath -Recurse -File -Force)

    Write-Success "Extraction complete"
    Write-Info "Files extracted: $($Files.Count)"
    Write-Info "Duration: $($Timer.Elapsed.ToString())"

    if (!(Test-Path "$StagePath\backend")) {
        throw "Extracted package is missing the backend directory."
    }

    if (!(Test-Path "$StagePath\backend\package-lock.json")) {
        throw "Backend package-lock.json not found."
    }

    # --------------------------------------------------------
    # STEP 4 - INSTALL DEPENDENCIES
    # --------------------------------------------------------

    Write-Step "4/10 - Installing backend dependencies"

    Write-Info "Installing production dependencies"
    Write-Info "npm warnings will not automatically stop the upgrade."
    Write-Info "A nonzero npm exit code WILL stop the upgrade."
    Write-Host ""

    Push-Location "$StagePath\backend"

    try {

        Invoke-NativeCommand `
            -Command "npm.cmd ci --omit=dev --loglevel=info --progress=true" `
            -Description "npm dependency installation"

    }
    finally {

        Pop-Location

    }

    if (!(Test-Path "$StagePath\backend\node_modules")) {
        throw "npm completed but node_modules was not created."
    }

    $Packages = @(
        Get-ChildItem "$StagePath\backend\node_modules" -Directory
    )

    Write-Success "Backend dependencies installed"
    Write-Info "Top-level package directories: $($Packages.Count)"

    # --------------------------------------------------------
    # STEP 5 - STOP SERVICE
    # --------------------------------------------------------

    Write-Step "5/10 - Stopping Wiki.js service"

    Write-Info "Stopping $ServiceName..."

    Stop-Service -Name $ServiceName -ErrorAction Stop

 Wait-ServiceStatus -ServiceName "WikiJS" -Status Stopped

    $ServiceStopped = $true

    Write-Success "Wiki.js service stopped"

    # --------------------------------------------------------
    # STEP 6 - PRESERVE CONFIGURATION
    # --------------------------------------------------------

    Write-Step "6/10 - Preserving configuration"

    $SourceConfig = Join-Path $WikiPath "config.yml"
    $DestinationConfig = Join-Path $StagePath "config.yml"

    Test-ConfigFile $SourceConfig

    Copy-Item `
        -LiteralPath $SourceConfig `
        -Destination $DestinationConfig `
        -Force

    Test-ConfigFile $DestinationConfig

    # Compare SHA256 hashes

    $OldHash = (Get-FileHash $SourceConfig -Algorithm SHA256).Hash
    $NewHash = (Get-FileHash $DestinationConfig -Algorithm SHA256).Hash

    if ($OldHash -ne $NewHash) {
        throw "Configuration verification failed. Hashes do not match."
    }

    Write-Success "Configuration copied and verified"

    # --------------------------------------------------------
    # STEP 7 - PRESERVE CUSTOM ASSETS
    # --------------------------------------------------------

    Write-Step "7/10 - Preserving custom assets"

    $OldAssets = Join-Path $WikiPath "assets"
    $NewAssets = Join-Path $StagePath "assets"

    if (Test-Path -LiteralPath $OldAssets) {

        New-Item `
            -ItemType Directory `
            -Path $NewAssets `
            -Force | Out-Null

        # Preserve favicon.ico

        $Favicon = Join-Path $OldAssets "favicon.ico"

        if (Test-Path -LiteralPath $Favicon) {

            Copy-Item `
                -LiteralPath $Favicon `
                -Destination (Join-Path $NewAssets "favicon.ico") `
                -Force

            Write-Success "Preserved assets\favicon.ico"

        }

        # Preserve folders except _assets

        $Folders = @(
            Get-ChildItem `
                -LiteralPath $OldAssets `
                -Directory `
                -Force |
                Where-Object {
                    $_.Name -ne "_assets"
                }
        )

        foreach ($Folder in $Folders) {

            Write-Info "Copying assets\$($Folder.Name)..."

            $Destination = Join-Path $NewAssets $Folder.Name

            if (Test-Path -LiteralPath $Destination) {
                throw "Custom asset conflicts with new release: $Destination"
            }

            Copy-Item `
                -LiteralPath $Folder.FullName `
                -Destination $Destination `
                -Recurse `
                -Force

            Write-Success "Preserved assets\$($Folder.Name)"

        }

        Write-Info "Custom folders preserved: $($Folders.Count)"
        Write-Info "Excluded: assets\_assets"

    }
    else {

        Write-WarningMessage "No existing assets directory found."

    }

    # --------------------------------------------------------
    # STEP 8 - CONFIGURE PERMISSIONS
    # --------------------------------------------------------

    Write-Step "8/10 - Configuring permissions"

    Grant-ServicePermissions `
        -Path $StagePath `
        -ServiceAccount $ServiceAccount

    # Verify configuration is still readable

    Test-ConfigFile $DestinationConfig

    Write-Success "Permissions configured"

    # --------------------------------------------------------
# STEP 9 - BACKUP AND DEPLOY
# --------------------------------------------------------

Write-Step "9/10 - Backing up and deploying Wiki.js"

Write-Info "Backing up existing installation..."
Write-Info "From: $WikiPath"
Write-Info "To:   $BackupPath"

# Backup existing installation
Move-Item -LiteralPath $WikiPath -Destination $BackupPath -ErrorAction Stop

$OldMoved = $true

Write-Success "Previous installation backed up"

Write-Info "Deploying new installation..."
Write-Info "From: $StagePath"
Write-Info "To:   $WikiPath"

# Deploy new installation
Move-Item -LiteralPath $StagePath -Destination $WikiPath -ErrorAction Stop

Write-Success "New installation deployed"

# Verify configuration
Test-ConfigFile "$WikiPath\config.yml"

# --------------------------------------------------------
# STEP 10 - START SERVICE
# --------------------------------------------------------

Write-Step "10/10 - Starting Wiki.js service"

Write-Info "Starting $ServiceName..."

$StartupAttemptTime = (Get-Date).AddSeconds(-5)

Start-Service -Name $ServiceName -ErrorAction Stop

Wait-ServiceStatus -ServiceName $ServiceName -Status Running

Write-Info "Waiting 10 seconds for startup..."

Start-Sleep -Seconds 10

$Service = Get-Service -Name $ServiceName -ErrorAction Stop

if ($Service.Status -ne "Running") {
    throw "Wiki.js service did not remain running."
}

$ServiceStopped = $false

Write-Success "Wiki.js service is running"

    # --------------------------------------------------------
    # COMPLETE
    # --------------------------------------------------------

    $UpgradeSucceeded = $true

    $TotalTimer.Stop()

    Write-Host ""
    Write-Host "============================================================" -ForegroundColor Green
    Write-Host "                  UPGRADE COMPLETE" -ForegroundColor Green
    Write-Host "============================================================" -ForegroundColor Green

    Write-Host ""
    Write-Host "Installation: $WikiPath"
    Write-Host "Backup:       $BackupPath"
    Write-Host "Service:      $ServiceName"
    Write-Host "Status:       Running"
    Write-Host "Duration:     $($TotalTimer.Elapsed.ToString())"
    Write-Host "Log:          $LogFile"

    Write-Host ""
    Write-Host "Preserved:"
    Write-Host "  config.yml"
    Write-Host "  assets\favicon.ico"
    Write-Host "  Custom asset directories (except _assets)"

    Write-Host ""
    Write-Host "Next steps:"
    Write-Host "  1. Verify the Wiki.js website loads."
    Write-Host "  2. Check Administration > Extensions."
    Write-Host "  3. Verify custom assets."
    Write-Host "  4. Keep the backup until verification is complete."

}
catch {

    Write-Host ""
    Write-Host "============================================================" -ForegroundColor Red
    Write-Host "                    UPGRADE FAILED" -ForegroundColor Red
    Write-Host "============================================================" -ForegroundColor Red

    Write-Host ""
    Write-Host "Error: $($_.Exception.Message)" -ForegroundColor Red

        # --------------------------------------------------------
    # DIAGNOSTICS BEFORE ROLLBACK
    # --------------------------------------------------------

    Write-Host ""
    Write-Host "Collecting startup diagnostics before rollback..." -ForegroundColor Yellow

    try {

        if ($StartupAttemptTime) {
            $DiagnosticStart = $StartupAttemptTime
        }
        else {
            $DiagnosticStart = (Get-Date).AddMinutes(-10)
        }

       Show-WikiJSDiagnostics `
    -ServiceName "WikiJS" `
    -WikiPath "C:\wiki3" `
    -Since $DiagnosticStart

    }
    catch {

        Write-Warning "Diagnostic collection encountered an error: $($_.Exception.Message)"

    }

    Write-Host ""
    Write-Host "Diagnostics complete. Beginning automatic rollback..." -ForegroundColor Yellow

    # --------------------------------------------------------
    # ROLLBACK
    # --------------------------------------------------------

    if ($OldMoved) {

        Write-Step "Attempting application rollback"

        try {

            $Service = Get-Service -Name $ServiceName

            if ($Service.Status -ne "Stopped") {

                Write-Info "Stopping service before rollback..."

                Stop-Service -Name $ServiceName -ErrorAction Stop

               Wait-ServiceStatus -ServiceName "WikiJS" -Status Stopped

            }

            if (Test-Path -LiteralPath $WikiPath) {

                $FailedPath = "$WikiPath-failed-$Timestamp"

                Write-Info "Moving failed installation to $FailedPath"

                Move-Item `
                    -LiteralPath $WikiPath `
                    -Destination $FailedPath

            }

            Write-Info "Restoring previous installation..."

            Move-Item `
                -LiteralPath $BackupPath `
                -Destination $WikiPath

            Test-ConfigFile "$WikiPath\config.yml"

            Write-Info "Restarting previous Wiki.js installation..."

            Start-Service -Name $ServiceName -ErrorAction Stop

            Wait-ServiceStatus `
                -Name $ServiceName `
                -Status Running

            Write-Success "Previous application restored"

            Write-WarningMessage "Database migrations cannot be rolled back."

        }
        catch {

            Write-Host ""
            Write-Host "ROLLBACK FAILED!" -ForegroundColor Red
            Write-Host $_.Exception.Message -ForegroundColor Red

            Write-WarningMessage "Manual recovery may be required."

        }

    }
    elseif ($ServiceStopped) {

        try {

            Write-Info "Restarting original installation..."

            Start-Service -Name $ServiceName -ErrorAction Stop

            Wait-ServiceStatus `
                -Name $ServiceName `
                -Status Running

            Write-Success "Original service restarted"

        }
        catch {

            Write-WarningMessage "Unable to restart original service."

        }

    }

    throw

}
finally {

    # --------------------------------------------------------
    # CLEANUP
    # --------------------------------------------------------

    Write-Step "Cleaning up temporary files"

    if (Test-Path -LiteralPath $Archive) {

        Remove-Item `
            -LiteralPath $Archive `
            -Force

        Write-Info "Removed downloaded archive"

    }

    if (Test-Path -LiteralPath $StagePath) {

        if ($UpgradeSucceeded -or !$OldMoved) {

            Remove-Item `
                -LiteralPath $StagePath `
                -Recurse `
                -Force

            Write-Info "Removed temporary staging directory"

        }

    }

    $TotalTimer.Stop()

    Write-Info "Total elapsed time: $($TotalTimer.Elapsed.ToString())"
    Write-Info "Upgrade log: $LogFile"

    if ($TranscriptStarted) {
        Stop-Transcript | Out-Null
    }

}
