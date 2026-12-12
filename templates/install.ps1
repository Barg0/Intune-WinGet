#Requires -Version 5.1
# ---------------------------[ Parameters ]---------------------------
# Manual run:  .\install.ps1 -WingetAppId 7zip.7zip -Context system [-Override "/S"] [-Custom "/x"]
# Intune run:  .\install.ps1 -Base64 <settings>   (written by Start-IntuneWinGet.ps1)
#
# -Base64 is UTF-8 JSON, Base64 encoded:
#   {"wingetAppId":"7zip.7zip","context":"system","override":"","custom":""}
# One opaque token means no installer switch has to survive the quoting of an Intune
# command line. Both forms end in the same variables below.
[CmdletBinding()]
param(
    [string]$WingetAppId,
    [ValidateSet('system', 'user')][string]$Context = 'system',
    # Replaces the installer's own arguments (winget --override).
    [string]$Override,
    # Appended to the installer's silent defaults (winget --custom).
    [string]$Custom,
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
        $Override     = [string]$settings.override
        $Custom       = [string]$settings.custom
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
$installOverride = [string]$Override
$installCustom   = [string]$Custom

# The log folder is named after the WinGet id; without one the run still has to log why it failed.
$applicationName = $wingetAppId -replace '[\\/:*?"<>|]', '_'
if ([string]::IsNullOrWhiteSpace($applicationName)) { $applicationName = 'Unknown' }

# ---------------------------[ Logging Setup ]---------------------------
$log           = $true
$logDebug      = $false   # Set to $true for verbose DEBUG logging
$logGet        = $true    # enable/disable all [Get] logs
$logRun        = $true    # enable/disable all [Run] logs
$enableLogFile = $true

# One file per day and kind (20261212-install.log); the newest $logFileRetention are kept.
$logKind          = "install"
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

# ---------------------------[ Argument Escaping for Winget Override ]---------------------------
# Winget requires --override as a single argument; spaces, quotes, backslashes must be preserved.
# .NET Core/5+ ProcessStartInfo.ArgumentList handles this; .NET Framework needs manual escaping.
# Uses CommandLineToArgvW rules: \" for literal ", backslashes before " or at end doubled.
# Ref: https://github.com/dotnet/runtime/blob/main/src/libraries/System.Private.CoreLib/src/System/PasteArguments.cs
function Join-ArgumentsForProcess {
    param([string[]]$ArgumentList)
    $escaped = foreach ($arg in $ArgumentList) {
        $needsQuoting = $arg.Length -eq 0 -or $arg -match '[\s"]'
        if (-not $needsQuoting) {
            $arg
        } else {
            $sb = [System.Text.StringBuilder]::new()
            [void]$sb.Append('"')
            $i = 0
            while ($i -lt $arg.Length) {
                $c = $arg[$i]
                $i++
                if ($c -eq [char]0x5C) {
                    $n = 1
                    while ($i -lt $arg.Length -and $arg[$i] -eq [char]0x5C) { $i++; $n++ }
                    if ($i -eq $arg.Length) {
                        [void]$sb.Append([char]0x5C, $n * 2)
                    } elseif ($arg[$i] -eq '"') {
                        [void]$sb.Append([char]0x5C, $n * 2 + 1)
                        [void]$sb.Append('"')
                        $i++
                    } else {
                        [void]$sb.Append([char]0x5C, $n)
                    }
                    continue
                }
                if ($c -eq '"') {
                    [void]$sb.Append([char]0x5C)
                    [void]$sb.Append('"')
                } else {
                    [void]$sb.Append($c)
                }
            }
            [void]$sb.Append('"')
            $sb.ToString()
        }
    }
    $escaped -join ' '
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

# ---------------------------[ Winget Exit Code Helper ]---------------------------
# Reference: https://kb.filewave.com/books/microsoft-windows-package-manager-winget/page/troubleshooting-errors-with-winget
#
# Categories:
#   Success   - Desired state (installed or already installed). Exit 0.
#   RetryScope - No applicable installer for scope; retry without --scope. Exit 0/1 after retry.
#   RetryLater - Transient (app in use, disk full, reboot needed, etc.). Exit 0 so Intune retries.
#   RetryBusy  - Same install should be retried after a delay (in progress, shell exec, pinned cert,
#                etc.). Mapped codes use the inner wait loop ($maxInProgressRetries x $inProgressDelaySeconds);
#                add more hashtable entries here only when that backoff is appropriate.
#   Fail      - Unrecoverable (policy, unsupported, invalid param). Exit 1.
#   Unknown   - Unmapped code; same backoff as RetryBusy up to $maxUnknownRetries, then Fail.
#
# Retry engine: A loop applies workarounds based on category. RetryScope (drop --scope) at most once.
# Every install line includes --source winget (same as Intune-WinGet-Update). Every winget call
# is wrapped in a RetryBusy wait loop (see $maxInProgressRetries / $inProgressDelaySeconds).
#
# Install-specific errors (0x8A150101-0x8A150114) and general errors are included so logs are clear
# and behaviour is consistent. Some codes are unlikely in silent/automated runs but are still mapped.
#
# WinGet often returns signed 32-bit HRESULTs (negative). Do not cast those directly to [uint32] for
# hex display - it throws. Reinterpret bits via BitConverter (same as Intune-WinGet-Update remediation.ps1).
function Format-WingetExitCodeHex {
    param([int]$Code)
    $u = [System.BitConverter]::ToUInt32([System.BitConverter]::GetBytes([int32]$Code), 0)
    return ('0x{0:X8}' -f $u)
}

function Get-WingetExitCodeInfo {
    [CmdletBinding()]
    param([int]$ExitCode)

    $codeMap = @{
        # --- Success / treat as success ---
        0              = @{ Category = "Success"; Description = "Success" }
        -1978335135    = @{ Category = "Success"; Description = "Package already installed (general)" }      # PACKAGE_ALREADY_INSTALLED
        -1978334963    = @{ Category = "Success"; Description = "Another version already installed" }       # INSTALL_ALREADY_INSTALLED
        -1978334962    = @{ Category = "Success"; Description = "Higher version already installed" }         # INSTALL_DOWNGRADE
        -1978334965    = @{ Category = "Success"; Description = "Reboot initiated to finish installation" } # INSTALL_REBOOT_INITIATED

        # --- RetryScope: retry without machine scope ---
        -1978335216    = @{ Category = "RetryScope"; Description = "No applicable installer for scope" }      # NO_APPLICABLE_INSTALLER

        # --- RetryBusy: wait and re-run same winget install (see inner loop in retry engine) ---
        -1978334974    = @{ Category = "RetryBusy"; Description = "Another installation in progress" }       # INSTALL_IN_PROGRESS
        -1978335226    = @{ Category = "RetryBusy"; Description = "Shell install failed" }                  # SHELLEXEC_INSTALL_FAILED
        -1978335138    = @{ Category = "RetryBusy"; Description = "Pinned certificate mismatch" }            # PINNED_CERTIFICATE_MISMATCH
        
        # --- RetryLater: transient; exit 0 so Intune can retry ---
        -1978334975    = @{ Category = "RetryLater"; Description = "Application is currently running" }       # INSTALL_PACKAGE_IN_USE
        -1978334973    = @{ Category = "RetryLater"; Description = "One or more file is in use" }            # INSTALL_FILE_IN_USE
        -1978334971    = @{ Category = "RetryLater"; Description = "Disk full" }                             # INSTALL_DISK_FULL
        -1978334970    = @{ Category = "RetryLater"; Description = "Insufficient memory" }                    # INSTALL_INSUFFICIENT_MEMORY
        -1978334969    = @{ Category = "RetryLater"; Description = "No network connectivity" }               # INSTALL_NO_NETWORK
        -1978334967    = @{ Category = "RetryLater"; Description = "Reboot required to finish installation" } # INSTALL_REBOOT_REQUIRED_TO_FINISH
        -1978334966    = @{ Category = "RetryLater"; Description = "Reboot required then try again" }         # INSTALL_REBOOT_REQUIRED_TO_INSTALL
        -1978334959    = @{ Category = "RetryLater"; Description = "Package in use by another application" } # INSTALL_PACKAGE_IN_USE_BY_APPLICATION
        -1978335125    = @{ Category = "RetryLater"; Description = "Service busy or unavailable" }            # SERVICE_UNAVAILABLE (general)

        # --- RetryScope: some packages are not found when --scope is specified ---
        -1978335212    = @{ Category = "RetryScope"; Description = "No packages found" }                         # NO_APPLICATIONS_FOUND
        -1978335217    = @{ Category = "RetryScope"; Description = "No applicable installer" }                     # NO_APPLICABLE_INSTALLER (general)
        
        # --- Fail: unrecoverable without admin or script change ---
        # The vendor replaced the download and the manifest still has the old hash. Waiting
        # within a run does not help, and the check cannot be overridden as SYSTEM.
        -1978335215    = @{ Category = "Fail"; Description = "Installer hash does not match the WinGet manifest - the vendor replaced the download; works again once the manifest is updated" } # INSTALLER_HASH_MISMATCH
        -1978334972    = @{ Category = "Fail"; Description = "Missing dependency" }                          # INSTALL_MISSING_DEPENDENCY
        -1978334968    = @{ Category = "Fail"; Description = "Installation error; contact support" }         # INSTALL_CONTACT_SUPPORT
        -1978334964    = @{ Category = "Fail"; Description = "Installation cancelled by user" }            # INSTALL_CANCELLED_BY_USER
        -1978334961    = @{ Category = "Fail"; Description = "Blocked by organization policy" }              # INSTALL_BLOCKED_BY_POLICY
        -1978334960    = @{ Category = "Fail"; Description = "Failed to install dependencies" }             # INSTALL_DEPENDENCIES
        -1978334958    = @{ Category = "Fail"; Description = "Invalid parameter" }                            # INSTALL_INVALID_PARAMETER
        -1978334957    = @{ Category = "Fail"; Description = "Package not supported on this system" }        # INSTALL_SYSTEM_NOT_SUPPORTED
        -1978334956    = @{ Category = "Fail"; Description = "Installer does not support upgrade" }         # INSTALL_UPGRADE_NOT_SUPPORTED
    }

    if ($codeMap.ContainsKey($ExitCode)) {
        return $codeMap[$ExitCode]
    }
    $hex = Format-WingetExitCodeHex -Code $ExitCode
    return @{ Category = "Unknown"; Description = "Unmapped exit code $ExitCode ($hex)" }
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
# Accepts full path (system) or "winget" (user context, resolved via PATH).
function Test-WingetVersion {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$wingetPath)

    Write-Log "WinGet check" -Tag "Debug"
    $versionOutput = & $wingetPath --version 2>&1
    $exitCode = $LASTEXITCODE
    $versionString = ($versionOutput | Out-String).Trim()
    $isHealthy = ($exitCode -eq 0)
    if (-not $isHealthy) {
        Write-Log "WinGet --version: exit $exitCode $(Format-WingetExitCodeHex $exitCode)" -Tag "Debug"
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

# ---------------------------[ Winget Install ]---------------------------
# User context: call winget directly (available in PATH). System context: resolve path from WindowsApps.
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
        $ec = $wingetCheck.ExitCode
        Write-Log "WinGet unavailable (exit $ec $(Format-WingetExitCodeHex $ec)); retry later or repair App Installer / system context" -Tag "Error"
        Complete-Script -ExitCode 0
    }

    # One-time source refresh before install (aligned with Intune-WinGet-Update remediation.ps1).
    Write-Log "WinGet source update" -Tag "Run"
    $null = & $wingetExe source update 2>&1
    Write-Log "Sources OK" -Tag "Debug"

    # ---------------------------[ Retry Engine ]---------------------------
    # Workaround flags - each is applied at most once. The engine loops until success or
    # no more workarounds remain. Every winget invocation is wrapped in the RetryBusy wait loop
    # (codes mapped as RetryBusy in Get-WingetExitCodeInfo). Unmapped (Unknown) exits use a
    # separate capped wait/retry loop ($maxUnknownRetries) before failing.
    $defaultScope      = if ($isUserContext) { 'user' } else { 'machine' }
    $useScope          = $true
    $triedNoScope      = $false

    # Used only for Category RetryBusy (default: INSTALL_IN_PROGRESS).
    $maxInProgressRetries   = 15
    $inProgressDelaySeconds = 120

    # Unknown (unmapped) exit codes: re-run the same winget line after a delay, capped per attempt.
    $maxUnknownRetries      = 3
    $unknownDelaySeconds    = $inProgressDelaySeconds

    # Intune ends an install after 60 minutes (maxRunTimeInMinutes). Waiting stops early
    # enough that the script still exits on its own and the log says why.
    $retryBudgetMinutes     = 45
    $retryDeadline          = $scriptStartTime.AddMinutes($retryBudgetMinutes)
    function Test-RetryTimeLeft {
        return ((Get-Date).AddSeconds($inProgressDelaySeconds) -lt $retryDeadline)
    }

    if (-not [string]::IsNullOrWhiteSpace($installOverride)) {
        Write-Log "Override: $installOverride" -Tag "Info"
    }
    if (-not [string]::IsNullOrWhiteSpace($installCustom)) {
        Write-Log "Custom: $installCustom" -Tag "Info"
    }

    while ($true) {
        $currentArgs = @('install', '-e', '--id', $wingetAppId, '--silent', '--disable-interactivity',
                         '--skip-dependencies', '--accept-package-agreements', '--accept-source-agreements', '--force')
        if ($useScope) { $currentArgs += '--scope', $defaultScope }
        $currentArgs += '--source', 'winget'
        if (-not [string]::IsNullOrWhiteSpace($installOverride)) {
            $currentArgs += '--override'
            $currentArgs += $installOverride
        }
        if (-not [string]::IsNullOrWhiteSpace($installCustom)) {
            $currentArgs += '--custom'
            $currentArgs += $installCustom
        }

        $attemptLabel = if ($useScope) { "scope $defaultScope" } else { "no scope" }

        $unknownRetryCount = 0
        :unknownRetryLoop while ($true) {
            # --- RetryBusy: wait and re-invoke winget (category-driven; see Get-WingetExitCodeInfo) ---
            $inProgressCount = 0
            do {
                if ($inProgressCount -gt 0) {
                    Write-Log "RetryBusy; wait ${inProgressDelaySeconds}s ($inProgressCount/$maxInProgressRetries)" -Tag "Info"
                    Start-Sleep -Seconds $inProgressDelaySeconds
                }

                $runLabel = "Install ($attemptLabel)"
                if ($inProgressCount -gt 0) { $runLabel += " [RetryBusy $inProgressCount/$maxInProgressRetries]" }
                if ($unknownRetryCount -gt 0) { $runLabel += " [Unknown retry $unknownRetryCount/$maxUnknownRetries]" }
                Write-Log "$runLabel" -Tag "Run"
                Write-Log "winget $($currentArgs -join ' ')" -Tag "Debug"

                # Use ProcessStartInfo so --override is passed as exactly one argument.
                # PowerShell's & splatting can split args with spaces; winget fails with
                # "An argument was provided that can only be used for single package".
                # Ref: https://github.com/microsoft/winget-cli/issues/1317, https://github.com/microsoft/winget-cli/issues/5240
                $psi = [System.Diagnostics.ProcessStartInfo]::new()
                $psi.FileName = $wingetExe
                $psi.UseShellExecute = $false
                $psi.CreateNoWindow = $true
                if ($psi.PSObject.Properties['ArgumentList']) {
                    foreach ($arg in $currentArgs) { [void]$psi.ArgumentList.Add($arg) }
                } else {
                    $psi.Arguments = Join-ArgumentsForProcess -ArgumentList $currentArgs
                }
                $p = [System.Diagnostics.Process]::Start($psi)
                $p.WaitForExit()
                $exitCode = $p.ExitCode
                $exitInfo = Get-WingetExitCodeInfo -exitCode $exitCode
                Write-Log "Exit $exitCode $(Format-WingetExitCodeHex $exitCode) | $($exitInfo.Category) | $($exitInfo.Description)" -Tag "Info"

                if ($exitInfo.Category -ne "RetryBusy") { break }

                $inProgressCount++
            } while (($inProgressCount -le $maxInProgressRetries) -and (Test-RetryTimeLeft))

            # Still RetryBusy after max waits or the retry budget; exit 0 so Intune can retry later
            if ($exitInfo.Category -eq "RetryBusy") {
                Write-Log "RetryBusy (max waits or ${retryBudgetMinutes} min budget used); exit 0 for retry" -Tag "Error"
                Complete-Script -ExitCode 0
            }

            # --- Success ---
            if ($exitCode -eq 0 -or $exitInfo.Category -eq "Success") {
                if ($triedNoScope) {
                    Write-Log "Install OK ($attemptLabel)" -Tag "Success"
                } else {
                    Write-Log "Install OK" -Tag "Success"
                }
                Complete-Script -ExitCode 0
            }

            # --- RetryLater (transient); exit 0 so Intune can retry later ---
            if ($exitInfo.Category -eq "RetryLater") {
                Write-Log "Defer: $($exitInfo.Description); exit 0" -Tag "Info"
                Complete-Script -ExitCode 0
            }

            # --- Unknown: bounded wait/retry (same delay as RetryBusy); then fall through to workarounds/Fail ---
            if ($exitInfo.Category -eq "Unknown" -and $unknownRetryCount -lt $maxUnknownRetries -and (Test-RetryTimeLeft)) {
                $unknownRetryCount++
                Write-Log "Unknown exit; wait ${unknownDelaySeconds}s (retry $unknownRetryCount/$maxUnknownRetries)" -Tag "Info"
                Start-Sleep -Seconds $unknownDelaySeconds
                continue unknownRetryLoop
            }

            break
        }

        # --- Apply known workarounds ---
        $workaroundApplied = $false

        if ($exitInfo.Category -eq "RetryScope" -and -not $triedNoScope) {
            Write-Log "Retry: no --scope" -Tag "Info"
            $useScope      = $false
            $triedNoScope  = $true
            $workaroundApplied = $true
        }

        if (-not $workaroundApplied) {
            Write-Log "No workaround: $($exitInfo.Category) $($exitInfo.Description)" -Tag "Debug"
            Write-Log "Fail: $($exitInfo.Description)" -Tag "Error"
            Complete-Script -ExitCode 1
        }

        Write-Log "Retry winget" -Tag "Debug"
    }
}
catch {
    Write-Log "Unhandled: $_" -Tag "Error"
    Write-Log "$($_.ScriptStackTrace)" -Tag "Debug"
    Complete-Script -ExitCode 1
}
