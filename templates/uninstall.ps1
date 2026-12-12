#Requires -Version 5.1
# ---------------------------[ Parameters ]---------------------------
# Manual run:  .\uninstall.ps1 -WingetAppId 7zip.7zip -Context system
# Intune run:  .\uninstall.ps1 -Base64 <settings>   (written by Start-IntuneWinGet.ps1)
#
# -Base64 is UTF-8 JSON, Base64 encoded:
#   {"wingetAppId":"7zip.7zip","context":"system","override":"","custom":""}
# One opaque token means no installer switch has to survive the quoting of an Intune
# command line. Both forms end in the same variables below.
[CmdletBinding()]
param(
    [string]$WingetAppId,
    [ValidateSet('system', 'user')][string]$Context = 'system',
    [string]$Base64
)

# ---------------------------[ Script Start Timestamp ]---------------------------
$scriptStartTime = Get-Date

# ---------------------------[ Settings ]---------------------------
$settingsError = ''
if (-not [string]::IsNullOrWhiteSpace($Base64)) {
    try {
        $settingsJson = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($Base64))
        $settings     = $settingsJson | ConvertFrom-Json
        $WingetAppId  = [string]$settings.wingetAppId
        if ($settings.context) { $Context = [string]$settings.context }
    }
    catch {
        $settingsError = "Settings unreadable (-Base64): $($_.Exception.Message)"
    }
}
if ((-not $settingsError) -and [string]::IsNullOrWhiteSpace($WingetAppId)) {
    $settingsError = "No WinGet app id: pass -WingetAppId or -Base64"
}

$wingetAppId     = ([string]$WingetAppId).Trim()
$installContext  = $Context

# The log folder is named after the WinGet id; without one the run still has to log why it failed.
$applicationName = $wingetAppId -replace '[\\/:*?"<>|]', '_'
if ([string]::IsNullOrWhiteSpace($applicationName)) { $applicationName = 'Unknown' }

# ---------------------------[ Logging Setup ]---------------------------
$log           = $true
$logDebug      = $false   # Set to $true for verbose DEBUG logging
$logGet        = $true    # enable/disable all [Get] logs
$logRun        = $true    # enable/disable all [Run] logs
$enableLogFile = $true

# One file per day and kind (20261212-uninstall.log); the newest $logFileRetention are kept.
$logKind          = "uninstall"
$logFileRetention = 7
$logFileName      = "$(Get-Date -Format 'yyyyMMdd')-$logKind.log"

if ($installContext -eq 'user') {
    $logFileDirectory = "$env:ProgramData\IntuneLogs\Applications\$($env:USERNAME)\$applicationName"
} else {
    $logFileDirectory = "$env:ProgramData\IntuneLogs\Applications\$applicationName"
}
$logFile          = "$logFileDirectory\$logFileName"

if ($enableLogFile -and -not (Test-Path -Path $logFileDirectory)) {
    try {
        $null = New-Item -ItemType Directory -Path $logFileDirectory -Force -ErrorAction Stop
    }
    catch {
        Write-Warning "Failed to create log directory '$logFileDirectory': $($_.Exception.Message)"
    }
}

# ---------------------------[ Logging Function ]---------------------------
function Write-Log {
    [CmdletBinding()]
    param (
        [string]$Message,
        [string]$Tag = "Info"
    )

    if (-not $log) { return }

    if (($Tag -eq "Debug") -and (-not $logDebug)) { return }
    if (($Tag -eq "Get")   -and (-not $logGet))   { return }
    if (($Tag -eq "Run")   -and (-not $logRun))   { return }

    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"

    # Five characters wide so the message column lines up. "Success" and "Warning" still
    # map, so older call sites keep working; an unknown tag renders as error so a typo is loud.
    $tagMap = @{
        "start"   = "start"
        "get"     = "get"
        "run"     = "run"
        "info"    = "info"
        "warn"    = "warn"
        "warning" = "warn"
        "ok"      = "o.k."
        "success" = "o.k."
        "error"   = "error"
        "debug"   = "debug"
        "end"     = "end"
    }

    $key = $Tag.Trim().ToLowerInvariant()
    $shown = $tagMap[$key]
    if ([string]::IsNullOrWhiteSpace($shown)) { $shown = "error" }
    $rawTag = $shown.PadRight(5)

    $color = switch ($shown) {
        "start" { "Cyan" }
        "get"   { "Blue" }
        "run"   { "Magenta" }
        "info"  { "Yellow" }
        "warn"  { "DarkYellow" }
        "o.k."  { "Green" }
        "error" { "Red" }
        "debug" { "DarkGray" }
        "end"   { "Cyan" }
        default { "White" }
    }

    $logMessage = "$timestamp [ $rawTag ] $Message"

    if ($enableLogFile) {
        # A locked log file is transient (someone tailing it): retry briefly, then drop the
        # line - logging must never block the run.
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            try {
                Add-Content -Path $logFile -Value $logMessage -Encoding UTF8 -ErrorAction Stop
                break
            }
            catch {
                if ($attempt -eq 3) { break }
                Start-Sleep -Milliseconds 120
            }
        }
    }

    Write-Host "$timestamp " -NoNewline
    Write-Host "[ " -NoNewline -ForegroundColor White
    Write-Host "$rawTag" -NoNewline -ForegroundColor $color
    Write-Host " ] " -NoNewline -ForegroundColor White
    Write-Host "$Message"
}

# ---------------------------[ Log Retention ]---------------------------
function Remove-ExpiredLogFile {
    # File names start with yyyyMMdd, so sorting by name is sorting by date.
    $expiredLogFiles = Get-ChildItem -Path $logFileDirectory -Filter "*-$logKind.log" -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match "^\d{8}-$logKind\.log$" } |
        Sort-Object Name -Descending |
        Select-Object -Skip $logFileRetention

    foreach ($expiredLogFile in $expiredLogFiles) {
        try {
            Remove-Item -LiteralPath $expiredLogFile.FullName -Force -ErrorAction Stop
            Write-Log "Log removed: $($expiredLogFile.Name) (keeping $logFileRetention)" -Tag "Debug"
        }
        catch {
            Write-Log "Log not removed: $($expiredLogFile.Name) - $($_.Exception.Message)" -Tag "Warn"
        }
    }
}

# ---------------------------[ Exit Function ]---------------------------
function Complete-Script {
    param([int]$ExitCode)

    $scriptEndTime = Get-Date
    $duration      = $scriptEndTime - $scriptStartTime

    Write-Log "Runtime $($duration.ToString('hh\:mm\:ss\.ff'))" -Tag "Info"
    Write-Log "Exit $ExitCode" -Tag "Info"
    Write-Log "==================== End ====================" -Tag "End"

    exit $ExitCode
}

# ---------------------------[ Winget Uninstall Exit Code Helper ]---------------------------
# Reference: https://kb.filewave.com/books/microsoft-windows-package-manager-winget/page/troubleshooting-errors-with-winget
function Get-WingetUninstallExitCodeInfo {
    [CmdletBinding()]
    param([int]$ExitCode)

    $codeMap = @{
        0              = @{ Category = "Success"; Description = "Success" }
        -1978335212    = @{ Category = "Success"; Description = "No packages found (already uninstalled)" }  # NO_APPLICATIONS_FOUND
        -1978335130    = @{ Category = "Fail";    Description = "One or more applications failed to uninstall" }  # MULTIPLE_UNINSTALL_FAILED
        -1978335183    = @{ Category = "Fail";    Description = "Running uninstall command failed" }  # EXEC_UNINSTALL_COMMAND_FAILED
    }

    if ($codeMap.ContainsKey($ExitCode)) {
        return $codeMap[$ExitCode]
    }
    return @{ Category = "Unknown"; Description = "Exit code $ExitCode" }
}

# ---------------------------[ Winget Path Resolver ]---------------------------
function Get-WingetPath {
    $wingetBase = "$env:ProgramW6432\WindowsApps"
    Write-Log "WinGet path: resolve" -Tag "Debug"
    try {
        $wingetFolders = Get-ChildItem -Path $wingetBase -Directory -ErrorAction Stop |
            Where-Object { $_.Name -like 'Microsoft.DesktopAppInstaller_*_x64__8wekyb3d8bbwe' }

        if (-not $wingetFolders) {
            $wingetFolders = Get-ChildItem -Path $wingetBase -Directory -ErrorAction Stop |
                Where-Object { $_.Name -like 'Microsoft.DesktopAppInstaller_*_arm64__8wekyb3d8bbwe' }
        }

        if (-not $wingetFolders) {
            throw "No DesktopAppInstaller folder (x64/arm64)."
        }

        $latestWingetFolder = $wingetFolders |
            Sort-Object CreationTime -Descending |
            Select-Object -First 1

        $resolvedPath = Join-Path $latestWingetFolder.FullName 'winget.exe'

        if (-not (Test-Path $resolvedPath)) {
            throw "winget.exe missing under $($latestWingetFolder.FullName)"
        }
        Write-Log "WinGet path: $resolvedPath" -Tag "Debug"
        return $resolvedPath
    }
    catch {
        Write-Log "WinGet path: $_" -Tag "Error"
        Complete-Script -ExitCode 1
    }
}

# ---------------------------[ Winget Version Check ]---------------------------
# If version check fails we exit 0 so Intune does not flag the app as failed and can retry after reboot.
function Test-WingetVersion {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$wingetPath)

    Write-Log "WinGet check" -Tag "Debug"
    $versionOutput = & $wingetPath --version 2>&1
    $exitCode = $LASTEXITCODE
    $versionString = ($versionOutput | Out-String).Trim()
    $isHealthy = ($exitCode -eq 0)
    if (-not $isHealthy) {
        Write-Log "WinGet --version: exit $exitCode" -Tag "Debug"
    }
    return @{ IsHealthy = $isHealthy; Version = $versionString; ExitCode = $exitCode }
}

# ---------------------------[ Script Start ]---------------------------
Write-Log "==================== Start ====================" -Tag "Start"
Write-Log "Host $env:COMPUTERNAME | $env:USERNAME | $applicationName" -Tag "Info"
Remove-ExpiredLogFile
if ($settingsError) {
    Write-Log $settingsError -Tag "Error"
    Complete-Script -ExitCode 1
}
Write-Log "Id $wingetAppId | Context $installContext" -Tag "Info"

# ---------------------------[ Winget Uninstall ]---------------------------
$isUserContext = ($installContext -eq 'user')
$wingetExe = if ($isUserContext) { 'winget' } else { (Get-WingetPath) }
if (-not $isUserContext) { Write-Log "WinGet path OK (system)" -Tag "Debug" }

try {
    $wingetCheck = Test-WingetVersion -wingetPath $wingetExe
    if ($wingetCheck.IsHealthy) {
        $verLine = $wingetCheck.Version -split "`r?`n" | Where-Object { $_ } | Select-Object -First 1
        if ($verLine -match '(\d+\.\d+(?:\.\d+)?(?:\.\d+)?)') {
            Write-Log "WinGet: v$($matches[1])" -Tag "Success"
        }
        else {
            Write-Log "WinGet OK" -Tag "Success"
        }
    }
    if (-not $wingetCheck.IsHealthy) {
        Write-Log "WinGet unavailable (exit $($wingetCheck.ExitCode)); retry later or repair App Installer / system context" -Tag "Error"
        Complete-Script -ExitCode 0
    }

    # Match install script: if install fell back to no-scope, uninstall must also try no-scope
    # before treating "no packages found" as success.
    $defaultScope = if ($isUserContext) { 'user' } else { 'machine' }
    $triedNoScope = $false

    while ($true) {
        $useScope = -not $triedNoScope
        $scopeLabel = if ($useScope) { "scope $defaultScope" } else { "no scope" }

        Write-Log "Uninstall ($scopeLabel)" -Tag "Run"
        $uninstallArgs = @('uninstall', '-e', '--id', $wingetAppId, '--silent', '--disable-interactivity', '--accept-source-agreements', '--force')
        if ($useScope) { $uninstallArgs += '--scope', $defaultScope }
        Write-Log "winget $($uninstallArgs -join ' ')" -Tag "Debug"

        & $wingetExe @uninstallArgs
        $exitCode = $LASTEXITCODE
        $exitInfo = Get-WingetUninstallExitCodeInfo -exitCode $exitCode
        Write-Log "Exit $exitCode | $($exitInfo.Category) | $($exitInfo.Description)" -Tag "Info"

        if ($exitCode -eq 0) {
            if ($triedNoScope) {
                Write-Log "Uninstall OK (no scope)" -Tag "Success"
            }
            else {
                Write-Log "Uninstall OK" -Tag "Success"
            }
            Complete-Script -ExitCode 0
        }

        # -1978335212 = NO_APPLICATIONS_FOUND. If we tried with scope first, the app may have been
        # installed without scope (install workaround). Retry without scope before treating as success.
        if ($exitCode -eq -1978335212 -and -not $triedNoScope) {
            Write-Log "Retry: no --scope (not found for scope)" -Tag "Info"
            $triedNoScope = $true
            continue
        }

        if ($exitCode -eq -1978335212) {
            Write-Log "Uninstall OK (nothing to remove)" -Tag "Success"
            Complete-Script -ExitCode 0
        }

        # Other failure - retry without scope once (same as install fallback)
        if (-not $triedNoScope) {
            Write-Log "Retry: no --scope (fail for scope)" -Tag "Info"
            $triedNoScope = $true
            continue
        }

        Write-Log "Fail: $($exitInfo.Description)" -Tag "Error"
        Complete-Script -ExitCode 1
    }
}
catch {
    Write-Log "Unhandled: $_" -Tag "Error"
    Write-Log "$($_.ScriptStackTrace)" -Tag "Debug"
    Complete-Script -ExitCode 1
}
