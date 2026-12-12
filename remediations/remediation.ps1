#Requires -Version 5.1
# ---------------------------[ Config ]---------------------------
# Keep this block identical in detection.ps1 and remediation.ps1.
# 'Blacklist' = update everything except the listed ids; 'Whitelist' = update only the listed ids.
# Ids are WinGet package ids; * and ? are wildcards.
$listMode = 'Blacklist'

$blacklistApps = @(
    '3CX.PhoneSystem',
    '3CX.Softphone',
    'Adobe.Acrobat.Pro',
    'Adobe.Acrobat.Reader.32-bit',
    'Adobe.Acrobat.Reader.64-bit',
    'Adobe.CreativeCloud',
    'Brave.Brave*',
    'dotPDN.PaintDotNet',
    'Fortinet.FortiClientVPN',
    'LANCOM.TrustedAccessClient',
    'Lenovo.SUHelper',
    'Microsoft.365Copilot',
    'Microsoft.AdministrativeTemplates',
    'Microsoft.AppInstaller',
    'Microsoft.Edge*',
    'Microsoft.GlobalSecureAccessClient',
    'Microsoft.Office',
    'Microsoft.OneDrive',
    'Microsoft.Outlook',
    'Microsoft.PowerShell',
    'Microsoft.RemoteDesktopClient',
    'Microsoft.SurfaceApp',
    'Microsoft.Teams*',
    'Microsoft.VCLibs.*',
    'Microsoft.WindowsTerminal',
    'Mozilla.Firefox*',
    'Opera.Opera*',
    'TeamViewer.TeamViewer*',
    'TrackerSoftware.PDF-XChange*'
)

$whitelistApps = @(
    '7zip.7zip',
    'Google.Chrome',
    'Microsoft.DotNet*',
    'Microsoft.VCRedist*',
    'Notepad++.Notepad++'
)

# ---------------------------[ Remediation Config ]---------------------------
# Scopes tried in this order for every package: 'machine' (--scope machine), 'none' (no
# --scope), 'user' (--scope user). The next scope is tried when WinGet finds no package
# or no applicable installer. 'user' is off by default: as SYSTEM it means the SYSTEM
# profile, not the signed-in user.
$wingetScopeLadderOrder = @('machine', 'none')

# After "No packages found" (0x8A150014) the ladder runs once more with this --locale.
# Empty string = off.
$wingetLocaleWorkaround = 'en-US'

# Another installation in progress (0x8A150102): wait and repeat the same command.
$wingetInProgressMaxRetries  = 5
$wingetInProgressWaitSeconds = 60

# Transient download error: wait, then repeat the same command once.
$wingetDownloadRetryWaitSeconds = 30

# Packages still open when this much time has passed are deferred to the next run, so
# Intune does not kill the script midway and the summary line is always written.
$runTimeLimitMinutes = 25

# Ids (wildcards allowed, '*' = all) that may fall back to "winget install --version"
# when every upgrade attempt ends in "No packages found". install matches against the
# source manifest instead of the installed-programs entry.
$wingetInstallFallbackAllowlist = @('Nextcloud.Talk')

# LAST RESORT, ids (wildcards allowed) that may use "winget upgrade --uninstall-previous".
# If the uninstall works and the install does not, the app is gone.
$wingetUninstallPreviousAllowlist = @()

# ---------------------------[ Script Start Timestamp ]---------------------------
$scriptStartTime = Get-Date

# ---------------------------[ Script Name ]---------------------------
$scriptName = 'WinGet-Update'

# ---------------------------[ Logging Setup ]---------------------------
$log           = $true
$logDebug      = $false   # Set to $true for verbose DEBUG logging
$logGet        = $true    # enable/disable all [Get] logs
$logRun        = $true    # enable/disable all [Run] logs
$enableLogFile = $true

# One file per day and kind (20261212-remediation.log); the newest $logFileRetention are kept.
$logKind          = "remediation"
$logFileRetention = 7
$logFileName      = "$(Get-Date -Format 'yyyyMMdd')-$logKind.log"
$logFileDirectory = "$env:ProgramData\IntuneLogs\Scripts\$scriptName"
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
    # The Intune portal shows only the last output line of a run: $PortalSummaryLine is
    # written last and to the console only.
    param(
        [int]$ExitCode,
        [string]$PortalSummaryLine
    )

    $scriptEndTime = Get-Date
    $duration      = $scriptEndTime - $scriptStartTime

    Write-Log "Runtime $($duration.ToString('hh\:mm\:ss\.ff'))" -Tag "Info"
    Write-Log "Exit $ExitCode" -Tag "Info"
    Write-Log "==================== End ====================" -Tag "End"

    if ($PortalSummaryLine) { Write-Host $PortalSummaryLine }

    exit $ExitCode
}

# ---------------------------[ WinGet Path ]---------------------------
function Get-WingetPath {
    # Newest winget.exe of the machine-wide App Installer (x64 before arm64), else the
    # per-user alias. Throws when there is none.
    $packageRoot = "$env:ProgramW6432\WindowsApps"
    foreach ($architecture in @('x64', 'arm64')) {
        $newestPath = Get-ChildItem -Path $packageRoot -Directory -Filter "Microsoft.DesktopAppInstaller_*_${architecture}__8wekyb3d8bbwe" -ErrorAction SilentlyContinue |
            ForEach-Object { Join-Path $_.FullName 'winget.exe' } |
            Where-Object { Test-Path -LiteralPath $_ } |
            Sort-Object { (Get-Item -LiteralPath $_).VersionInfo.FileVersionRaw } -Descending |
            Select-Object -First 1
        if ($newestPath) { return $newestPath }
    }

    $userPath = "$env:LocalAppData\Microsoft\WindowsApps\Microsoft.DesktopAppInstaller_8wekyb3d8bbwe\winget.exe"
    if (Test-Path -LiteralPath $userPath) { return $userPath }

    throw "winget.exe not found (App Installer missing)."
}

function Find-Winget {
    # Path of a winget.exe that answers, or $null (reason logged).
    try {
        $path = Get-WingetPath
    }
    catch {
        Write-Log "WinGet: $($_.Exception.Message)" -Tag "Error"
        return $null
    }

    $versionOutput = & $path --version 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-Log "WinGet --version failed: exit $LASTEXITCODE" -Tag "Error"
        return $null
    }
    Write-Log "WinGet $(($versionOutput | Out-String).Trim())" -Tag "Get"
    return $path
}

# ---------------------------[ Available Updates ]---------------------------
function Test-AppMatch {
    param([string]$AppId, [string[]]$PatternList)

    foreach ($pattern in $PatternList) {
        if ($AppId -like $pattern) { return $true }
    }
    return $false
}

function Get-DisplayWidth {
    # CJK characters take two console columns.
    param([string]$Text)
    return ($Text -replace '[\u4e00-\u9fa5]', '**').Length
}

function Get-ColumnStart {
    # Console columns where Id, Version and Available start, read from a table header
    # line (Name Id Version Available). $null when the line is no such header.
    param([string]$HeaderLine)

    $columns = @($HeaderLine -split '(?<=\s)(?!\s)')
    if ($columns.Count -lt 4) { return $null }

    $idStart        = Get-DisplayWidth -Text $columns[0]
    $versionStart   = $idStart + (Get-DisplayWidth -Text $columns[1])
    $availableStart = $versionStart + (Get-DisplayWidth -Text $columns[2])
    return [PSCustomObject]@{ Id = $idStart; Version = $versionStart; Available = $availableStart }
}

function ConvertFrom-WingetUpgradeOutput {
    # Rows of the "winget upgrade" tables as AppId / CurrentVersion / AvailableVersion.
    # winget prints fixed-width columns, so a row is cut at the offsets of its header.
    # Rows with an unknown version are left out: winget does not upgrade those by id.
    param([string]$RawOutput)

    $ellipsis = [string][char]0x2026
    $lines = @($RawOutput -split "\r?\n" | Where-Object { $_ } | ForEach-Object { $_.Replace($ellipsis, ' ') })
    $columnStart = $null
    for ($lineIndex = 1; $lineIndex -lt $lines.Count; $lineIndex++) {
        $line = $lines[$lineIndex]
        if ($line.StartsWith('-----')) {
            $columnStart = Get-ColumnStart -HeaderLine $lines[$lineIndex - 1]
            continue
        }
        if (($null -eq $columnStart) -or ($line -notmatch '\w\.\w') -or ($line.Length -le $columnStart.Id)) { continue }

        # Each wide character in the name moves the columns after it one position left.
        $shift = (Get-DisplayWidth -Text $line.Substring(0, $columnStart.Id)) - $columnStart.Id
        $availableStart = $columnStart.Available - $shift
        if ($line.Length -le $availableStart) { continue }

        $appId            = $line.Substring($columnStart.Id - $shift, $columnStart.Version - $columnStart.Id).TrimEnd()
        $currentVersion   = $line.Substring($columnStart.Version - $shift, $columnStart.Available - $columnStart.Version).TrimEnd()
        $availableVersion = $line.Substring($availableStart).TrimEnd()

        $isUnknown = ($currentVersion -eq 'Unknown') -or ($availableVersion -eq 'Unknown')
        if ($isUnknown -or ($currentVersion -eq $availableVersion)) { continue }

        [PSCustomObject]@{ AppId = $appId; CurrentVersion = $currentVersion; AvailableVersion = $availableVersion }
    }
}

function Get-AvailableUpdate {
    # Upgradable packages of the winget source: listed without a scope, per user and per
    # machine, merged by id.
    param([Parameter(Mandatory)][string]$WingetPath)

    $previousOutputEncoding = [Console]::OutputEncoding
    [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new()
    $updatesById = [ordered]@{}
    try {
        foreach ($scope in @('', 'user', 'machine')) {
            $listArguments = @('upgrade', '--source', 'winget', '--accept-source-agreements', '--disable-interactivity')
            if ($scope) { $listArguments += '--scope', $scope }

            # Lines starting with a space are winget's progress spinner.
            $rawOutput = & $WingetPath @listArguments | Where-Object { $_ -notlike ' *' } | Out-String
            foreach ($update in (ConvertFrom-WingetUpgradeOutput -RawOutput $rawOutput)) {
                if (-not $updatesById.Contains($update.AppId)) { $updatesById[$update.AppId] = $update }
            }
        }
    }
    finally {
        [Console]::OutputEncoding = $previousOutputEncoding
    }
    return @($updatesById.Values)
}

function Get-PendingUpdate {
    # The available updates that $listMode lets through.
    param([Parameter(Mandatory)][string]$WingetPath)

    if (@('Blacklist', 'Whitelist') -notcontains $listMode) { throw "listMode '$listMode' is neither Blacklist nor Whitelist." }
    $isWhitelistMode = ($listMode -eq 'Whitelist')
    $patterns = $blacklistApps
    if ($isWhitelistMode) { $patterns = $whitelistApps }

    $availableUpdates = @(Get-AvailableUpdate -WingetPath $WingetPath)
    $pendingUpdates   = @($availableUpdates | Where-Object { (Test-AppMatch -AppId $_.AppId -PatternList $patterns) -eq $isWhitelistMode })
    $skippedAppIds    = @($availableUpdates | Where-Object { $pendingUpdates -notcontains $_ } | ForEach-Object { $_.AppId })

    Write-Log "Updates: $($availableUpdates.Count) available, $($pendingUpdates.Count) pending ($listMode, $(@($patterns).Count) entries)" -Tag "Get"
    if ($skippedAppIds.Count -gt 0) { Write-Log "Left out by the ${listMode}: $($skippedAppIds -join ', ')" -Tag "Info" }
    return $pendingUpdates
}

# ---------------------------[ WinGet Exit Codes ]---------------------------
# https://github.com/microsoft/winget-cli/blob/master/doc/windows/package-manager/winget/returnCodes.md
#
# The category decides what happens next:
#   Success            Desired state reached.
#   RetryScope         Nothing applicable in this scope: try the next scope of the ladder.
#   RetrySourceRepair  Source index corrupt or missing: reset the winget source, run the ladder again.
#   RetryHashRefresh   Installer hash mismatch: update the source, repeat once, else defer.
#                      (--force does not override the hash check as admin, winget-cli #1812.)
#   RetryDownload      Transient download failure: wait, repeat once, else defer.
#   RetryLater         Transient (app in use, reboot, network): deferred to the next run.
#   Fail               Not recoverable by this script.
#   NotApplied         Not a WinGet code: success was reported, yet the old version is
#                      still installed (see Confirm-Update).
$noPackageFoundExitCode    = -1978335212   # 0x8A150014
$installInProgressExitCode = -1978334974   # 0x8A150102
$deferCategories           = @('RetryLater', 'RetryHashRefresh', 'RetryDownload')
$rebootExitCodes           = @(3010, -1978334965)   # the new version shows only after the reboot

$wingetExitCodes = @{
    0              = @{ Category = 'Success';           Description = 'Success' }
    3010           = @{ Category = 'Success';           Description = 'Success (reboot required to complete)' }
    -1978335135    = @{ Category = 'Success';           Description = 'Package already installed' }                              # 0x8A150061
    -1978334965    = @{ Category = 'Success';           Description = 'Reboot initiated to finish installation' }                # 0x8A15010B

    -1978335226    = @{ Category = 'RetryScope';        Description = 'ShellExecute install failed' }                            # 0x8A150006
    -1978335216    = @{ Category = 'RetryScope';        Description = 'No applicable installer for current scope' }              # 0x8A150010
    -1978335212    = @{ Category = 'RetryScope';        Description = 'No packages found' }                                      # 0x8A150014
    -1978335189    = @{ Category = 'RetryScope';        Description = 'No applicable upgrade for this system or scope' }         # 0x8A15002B

    -1978335222    = @{ Category = 'RetrySourceRepair'; Description = 'Index is corrupt' }                                       # 0x8A15000A
    -1978335221    = @{ Category = 'RetrySourceRepair'; Description = 'Configured source information is corrupt' }               # 0x8A15000B
    -1978335217    = @{ Category = 'RetrySourceRepair'; Description = 'Source data missing' }                                    # 0x8A15000F
    -1978335169    = @{ Category = 'RetrySourceRepair'; Description = 'Source data corrupted or tampered' }                      # 0x8A15003F
    -1978335163    = @{ Category = 'RetrySourceRepair'; Description = 'Failed to open source' }                                  # 0x8A150045
    -1978335157    = @{ Category = 'RetrySourceRepair'; Description = 'Failed to open one or more sources' }                     # 0x8A15004B

    -1978335215    = @{ Category = 'RetryHashRefresh';  Description = 'Installer hash does not match manifest' }                 # 0x8A150011

    -1978335224    = @{ Category = 'RetryDownload';     Description = 'Download failed' }                                        # 0x8A150008
    -1978335186    = @{ Category = 'RetryDownload';     Description = 'Download size mismatch' }                                 # 0x8A15002E
    -1978335098    = @{ Category = 'RetryDownload';     Description = 'Downloaded zero-byte installer' }                         # 0x8A150086

    -1978335227    = @{ Category = 'RetryLater';        Description = 'Cancellation signal received' }                           # 0x8A150005
    -1978335126    = @{ Category = 'RetryLater';        Description = 'Application shutdown signal received' }                   # 0x8A15006A
    -1978335125    = @{ Category = 'RetryLater';        Description = 'Failed to download dependencies' }                        # 0x8A15006B
    -1978335123    = @{ Category = 'RetryLater';        Description = 'Service busy or unavailable' }                            # 0x8A15006D
    -1978334975    = @{ Category = 'RetryLater';        Description = 'Application is currently running' }                       # 0x8A150101
    -1978334974    = @{ Category = 'RetryLater';        Description = 'Another installation in progress' }                       # 0x8A150102
    -1978334973    = @{ Category = 'RetryLater';        Description = 'One or more file is in use' }                             # 0x8A150103
    -1978334971    = @{ Category = 'RetryLater';        Description = 'Disk full' }                                              # 0x8A150105
    -1978334970    = @{ Category = 'RetryLater';        Description = 'Insufficient memory' }                                    # 0x8A150106
    -1978334969    = @{ Category = 'RetryLater';        Description = 'No network connectivity' }                                # 0x8A150107
    -1978334967    = @{ Category = 'RetryLater';        Description = 'Reboot required to finish installation' }                 # 0x8A150109
    -1978334966    = @{ Category = 'RetryLater';        Description = 'Reboot required then try again' }                         # 0x8A15010A
    -1978334959    = @{ Category = 'RetryLater';        Description = 'Application in use by another application' }              # 0x8A150111

    -1978335231    = @{ Category = 'Fail';              Description = 'Internal error' }                                         # 0x8A150001
    -1978335230    = @{ Category = 'Fail';              Description = 'Invalid command line arguments' }                         # 0x8A150002
    -1978335229    = @{ Category = 'Fail';              Description = 'Command failed' }                                         # 0x8A150003
    -1978335228    = @{ Category = 'Fail';              Description = 'Opening manifest failed' }                                # 0x8A150004
    -1978335225    = @{ Category = 'Fail';              Description = 'Manifest version higher than supported; update winget' }  # 0x8A150007
    -1978335210    = @{ Category = 'Fail';              Description = 'Multiple packages found matching criteria' }              # 0x8A150016
    -1978335209    = @{ Category = 'Fail';              Description = 'No manifest found matching criteria' }                    # 0x8A150017
    -1978335207    = @{ Category = 'Fail';              Description = 'Command requires administrator privileges' }              # 0x8A150019
    -1978335205    = @{ Category = 'Fail';              Description = 'Microsoft Store client blocked by policy' }               # 0x8A15001B
    -1978335204    = @{ Category = 'Fail';              Description = 'Microsoft Store app blocked by policy' }                  # 0x8A15001C
    -1978335188    = @{ Category = 'Fail';              Description = 'upgrade --all completed with failures' }                  # 0x8A15002C
    -1978335187    = @{ Category = 'Fail';              Description = 'Installer failed security check' }                        # 0x8A15002D
    -1978335174    = @{ Category = 'Fail';              Description = 'Blocked by Group Policy' }                                # 0x8A15003A
    -1978335159    = @{ Category = 'Fail';              Description = 'MSI install failed' }                                     # 0x8A150049
    -1978335153    = @{ Category = 'Fail';              Description = 'Upgrade version not newer than installed' }               # 0x8A15004F
    -1978335152    = @{ Category = 'Fail';              Description = 'Upgrade version unknown; override not specified' }        # 0x8A150050
    -1978335146    = @{ Category = 'Fail';              Description = 'Installer prohibits elevation' }                          # 0x8A150056
    -1978335138    = @{ Category = 'Fail';              Description = 'Pinned certificate mismatch' }                            # 0x8A15005E
    -1978335128    = @{ Category = 'Fail';              Description = 'Package has a pin that prevents upgrade' }                # 0x8A150068
    -1978335127    = @{ Category = 'Fail';              Description = 'Package is a stub; full package needed' }                 # 0x8A150069
    -1978335090    = @{ Category = 'Fail';              Description = 'Install technology mismatch (different installer type)' } # 0x8A15008E
    -1978334972    = @{ Category = 'Fail';              Description = 'Missing dependency on system' }                           # 0x8A150104
    -1978334968    = @{ Category = 'Fail';              Description = 'Installation error; contact support' }                    # 0x8A150108
    -1978334964    = @{ Category = 'Fail';              Description = 'Installation cancelled by user' }                         # 0x8A15010C
    # Nothing was upgraded, so the update stays pending: a failure, not a success.
    -1978334963    = @{ Category = 'Fail';              Description = 'Another version already installed' }                      # 0x8A15010D
    -1978334962    = @{ Category = 'Fail';              Description = 'Higher version already installed' }                       # 0x8A15010E
    -1978334961    = @{ Category = 'Fail';              Description = 'Blocked by organization policy' }                         # 0x8A15010F
    -1978334960    = @{ Category = 'Fail';              Description = 'Failed to install package dependencies' }                 # 0x8A150110
    -1978334958    = @{ Category = 'Fail';              Description = 'Invalid parameter' }                                      # 0x8A150112
    -1978334957    = @{ Category = 'Fail';              Description = 'Package not supported by system' }                        # 0x8A150113
    -1978334956    = @{ Category = 'Fail';              Description = 'Installer does not support upgrading existing package' }  # 0x8A150114
    -1978334955    = @{ Category = 'Fail';              Description = 'Installer custom error' }                                 # 0x8A150115

    # Win32 / WinINet codes from the installer process or WinGet's HTTP stack.
    -2147023673    = @{ Category = 'RetryLater';        Description = 'Operation cancelled (0x800704C7)' }
    -2147012894    = @{ Category = 'RetryLater';        Description = 'Connection timed out (0x80072EE2)' }
    -2147012889    = @{ Category = 'RetryLater';        Description = 'DNS name not resolved (0x80072EE7)' }
    -2147012867    = @{ Category = 'RetryLater';        Description = 'Cannot connect to server (0x80072EFD)' }
    -2147012866    = @{ Category = 'RetryLater';        Description = 'Connection aborted (0x80072EFE)' }
    -2147012465    = @{ Category = 'RetryLater';        Description = 'TLS/SSL error (0x80072F8F)' }
    -2147023286    = @{ Category = 'RetryLater';        Description = 'Windows Installer busy (0x8007064A / 1610)' }
    -2147221003    = @{ Category = 'Fail';              Description = 'Uninstaller not found, orphaned installed-programs entry (0x800401F5)' }
    -2147024891    = @{ Category = 'Fail';              Description = 'Access denied (0x80070005)' }
    -2147023293    = @{ Category = 'Fail';              Description = 'MSI fatal error (0x80070643 / 1603)' }
}

function Format-WingetExitCodeHex {
    # WinGet returns signed HRESULTs; a direct [uint32] cast of a negative number throws.
    param([int]$Code)
    $unsignedCode = [System.BitConverter]::ToUInt32([System.BitConverter]::GetBytes([int32]$Code), 0)
    return ('0x{0:X8}' -f $unsignedCode)
}

function Get-WingetExitCodeInfo {
    param([int]$ExitCode)
    if ($wingetExitCodes.ContainsKey($ExitCode)) { return $wingetExitCodes[$ExitCode] }
    return @{ Category = 'Unknown'; Description = "Unmapped exit code $ExitCode ($(Format-WingetExitCodeHex -Code $ExitCode))" }
}

# ---------------------------[ Pending Reboot ]---------------------------
function Test-PendingReboot {
    $rebootKeys = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending',
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootInProgress',
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\PackagesPending',
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired',
        'HKLM:\SOFTWARE\Microsoft\ServerManager\CurrentRebootAttempts'
    )
    foreach ($rebootKey in $rebootKeys) {
        if (Test-Path -Path $rebootKey) { return $true }
    }

    $sessionManager = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -ErrorAction SilentlyContinue
    if ($sessionManager.PendingFileRenameOperations -or $sessionManager.PendingFileRenameOperations2) { return $true }

    foreach ($updatesKey in @('HKLM:\SOFTWARE\Microsoft\Updates', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Updates')) {
        $updates = Get-ItemProperty -Path $updatesKey -Name 'UpdateExeVolatile' -ErrorAction SilentlyContinue
        if ($updates.UpdateExeVolatile) { return $true }
    }

    # A computer rename takes effect with the next start.
    $computerNameKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName'
    $pendingName = (Get-ItemProperty -Path "$computerNameKey\ComputerName" -ErrorAction SilentlyContinue).ComputerName
    $activeName  = (Get-ItemProperty -Path "$computerNameKey\ActiveComputerName" -ErrorAction SilentlyContinue).ComputerName
    return ($pendingName -and $activeName -and ($pendingName -ne $activeName))
}

# ---------------------------[ WinGet Calls ]---------------------------
$scopeArgumentsByName = @{
    machine = @('--scope', 'machine')
    system  = @('--scope', 'machine')
    none    = @()
    default = @()
    user    = @('--scope', 'user')
}

$unattendedArguments = @(
    '--force', '--accept-package-agreements', '--accept-source-agreements', '--silent',
    '--disable-interactivity', '--skip-dependencies', '--source', 'winget'
)

function Invoke-Winget {
    # One winget command, repeated while another installation is in progress. Returns
    # ExitCode / Category / Description.
    param([Parameter(Mandatory)][string[]]$Arguments)

    Write-Log "winget $($Arguments -join ' ')" -Tag "Debug"
    for ($waitCount = 0; ; $waitCount++) {
        # Lines starting with a space are winget's progress spinner.
        $output   = @(& $wingetPath @Arguments 2>&1 | Where-Object { $_ -notlike ' *' })
        $exitCode = $LASTEXITCODE
        if (($exitCode -ne $installInProgressExitCode) -or ($waitCount -ge $wingetInProgressMaxRetries)) { break }

        Write-Log "Another installation is in progress; waiting ${wingetInProgressWaitSeconds}s ($($waitCount + 1)/$wingetInProgressMaxRetries)" -Tag "Info"
        Start-Sleep -Seconds $wingetInProgressWaitSeconds
    }

    $exitInfo = Get-WingetExitCodeInfo -ExitCode $exitCode
    $category = $exitInfo.Category

    # WinGet can say "no applicable upgrade" with exit 0 while the upgrade list still
    # shows a newer version: that is a miss in this scope, not a success.
    $outputText = ($output | Out-String)
    $claimsNoUpgrade = $outputText -match '(?i)No applicable upgrade|does not apply to your system or requirements'
    if ($claimsNoUpgrade -and ($deferCategories -notcontains $category)) { $category = 'RetryScope' }

    if ($category -ne 'Success') { Write-Log "winget output: $(($output -join ' | ').Trim())" -Tag "Debug" }
    return [PSCustomObject]@{ ExitCode = $exitCode; Category = $category; Description = $exitInfo.Description }
}

function Invoke-WingetWithRetry {
    # Invoke-Winget, repeated once after a hash mismatch or a transient download error.
    param([Parameter(Mandatory)][string[]]$Arguments)

    $result = Invoke-Winget -Arguments $Arguments
    if ($result.Category -eq 'RetryHashRefresh') {
        Write-Log "Hash mismatch: updating the winget source, then one more attempt" -Tag "Info"
        & $wingetPath source update --name winget 2>&1 | Out-Null
        $result = Invoke-Winget -Arguments $Arguments
    }
    elseif ($result.Category -eq 'RetryDownload') {
        Write-Log "Download failed: one more attempt in ${wingetDownloadRetryWaitSeconds}s" -Tag "Info"
        Start-Sleep -Seconds $wingetDownloadRetryWaitSeconds
        $result = Invoke-Winget -Arguments $Arguments
    }
    return $result
}

function Invoke-ScopeLadder {
    # The command once per scope of $wingetScopeLadderOrder, until WinGet stops asking
    # for another scope. Returns the last result, with the scope it came from.
    param([Parameter(Mandatory)][string[]]$Arguments)

    foreach ($scopeName in $wingetScopeLadderOrder) {
        $result = Invoke-WingetWithRetry -Arguments ($Arguments + $scopeArgumentsByName[$scopeName])
        $result | Add-Member -NotePropertyName Scope -NotePropertyValue $scopeName
        Write-Log "Scope ${scopeName}: exit $($result.ExitCode) - $($result.Description) ($($result.Category))" -Tag "Debug"
        if ($result.Category -ne 'RetryScope') { break }
    }
    return $result
}

function Invoke-UpgradeLadder {
    # The scope ladder; after a source error the winget source is reset (once per run)
    # and the ladder runs again.
    param([Parameter(Mandatory)][string[]]$Arguments)

    $result = Invoke-ScopeLadder -Arguments $Arguments
    if (($result.Category -eq 'RetrySourceRepair') -and -not $script:isSourceRepaired) {
        Write-Log "Source error ($($result.Description)): resetting the winget source" -Tag "Run"
        & $wingetPath source reset --name winget --force 2>&1 | Out-Null
        & $wingetPath source update --name winget 2>&1 | Out-Null
        $script:isSourceRepaired = $true
        $result = Invoke-ScopeLadder -Arguments $Arguments
    }
    return $result
}

function Confirm-Update {
    # An exit code is no proof: an installer can report success and change nothing, and
    # the same update is then offered again on every run. A success only stands when the
    # installed version is no longer the one the update was listed with.
    param([Parameter(Mandatory)]$Result, [Parameter(Mandatory)]$Update)

    if (($Result.Category -ne 'Success') -or ($rebootExitCodes -contains $Result.ExitCode)) { return $Result }

    $unchanged = @(Get-AvailableUpdate -WingetPath $wingetPath |
            Where-Object { ($_.AppId -eq $Update.AppId) -and ($_.CurrentVersion -eq $Update.CurrentVersion) })
    if ($unchanged.Count -eq 0) { return $Result }

    $Result.Category    = 'NotApplied'
    $Result.Description = "WinGet reported success, but $($Update.CurrentVersion) is still installed"
    return $Result
}

# ---------------------------[ Update One Package ]---------------------------
function Update-Application {
    # Upgrades one package and returns 'Updated', 'Deferred' or 'Failed'.
    # Steps, each only while the one before left the update open:
    #   1. upgrade ladder  2. the same with --locale  3. install fallback  4. uninstall-previous
    # Every reported success is checked against the upgrade list (Confirm-Update).
    param([Parameter(Mandatory)]$Update)

    $appId = $Update.AppId
    try {
        $step = 'upgrade'
        $upgradeArguments = @('upgrade', '--id', $appId, '-e') + $unattendedArguments
        $result = Confirm-Update -Update $Update -Result (Invoke-UpgradeLadder -Arguments $upgradeArguments)

        if (($result.ExitCode -eq $noPackageFoundExitCode) -and $wingetLocaleWorkaround) {
            $step = "upgrade --locale $wingetLocaleWorkaround"
            Write-Log "${appId}: no package found, retrying with --locale $wingetLocaleWorkaround" -Tag "Info"
            $result = Confirm-Update -Update $Update -Result (Invoke-UpgradeLadder -Arguments ($upgradeArguments + @('--locale', $wingetLocaleWorkaround)))
        }

        $isUpgradeUseless = ($result.ExitCode -eq $noPackageFoundExitCode) -or ($result.Category -eq 'NotApplied')
        if ($isUpgradeUseless -and (Test-AppMatch -AppId $appId -PatternList $wingetInstallFallbackAllowlist)) {
            $step = 'install fallback'
            Write-Log "${appId}: upgrade did not work ($($result.Description)), falling back to install --version $($Update.AvailableVersion)" -Tag "Info"
            $result = Confirm-Update -Update $Update -Result (Invoke-ScopeLadder -Arguments (@('install', '--id', $appId, '-e', '--version', $Update.AvailableVersion) + $unattendedArguments))
        }

        $isOpen = ($result.Category -ne 'Success') -and ($deferCategories -notcontains $result.Category)
        if ($isOpen -and (Test-AppMatch -AppId $appId -PatternList $wingetUninstallPreviousAllowlist)) {
            $step = 'uninstall-previous'
            Write-Log "${appId}: last resort, upgrade --uninstall-previous" -Tag "Warn"
            $result = Confirm-Update -Update $Update -Result (Invoke-ScopeLadder -Arguments (@('upgrade', '--id', $appId, '-e', '--version', $Update.AvailableVersion, '--uninstall-previous') + $unattendedArguments))
        }

        if ($result.Category -eq 'Success') {
            Write-Log "${appId}: updated to $($Update.AvailableVersion) ($step, scope $($result.Scope))" -Tag "Ok"
            return 'Updated'
        }
        if ($deferCategories -contains $result.Category) {
            Write-Log "${appId}: deferred to the next run - $($result.Description)" -Tag "Info"
            return 'Deferred'
        }
        Write-Log "${appId}: failed at $step - $($result.Description) (exit $($result.ExitCode), $($result.Category))" -Tag "Error"
        return 'Failed'
    }
    catch {
        Write-Log "${appId}: failed - $($_.Exception.Message)" -Tag "Error"
        Write-Log "$($_.ScriptStackTrace)" -Tag "Debug"
        return 'Failed'
    }
}

function Format-AppList {
    param([string[]]$AppIds)
    if (@($AppIds).Count -eq 0) { return '(none)' }
    return ($AppIds -join ', ')
}

# ---------------------------[ Script Start ]---------------------------
Write-Log "==================== Start ====================" -Tag "Start"
Write-Log "$env:COMPUTERNAME | $env:USERNAME | $scriptName remediation" -Tag "Info"
Remove-ExpiredLogFile

# ---------------------------[ Remediation ]---------------------------
try {
    $wingetPath = Find-Winget
    if (-not $wingetPath) {
        Complete-Script -ExitCode 1 -PortalSummaryLine 'Updated: (none) | Failed: (none) | WinGet unavailable'
    }

    $unknownScopes = @($wingetScopeLadderOrder | Where-Object { -not $scopeArgumentsByName.ContainsKey([string]$_) })
    if ((@($wingetScopeLadderOrder).Count -eq 0) -or ($unknownScopes.Count -gt 0)) {
        Write-Log "wingetScopeLadderOrder needs at least one of machine, none, user - found: $($wingetScopeLadderOrder -join ', ')" -Tag "Error"
        Complete-Script -ExitCode 1 -PortalSummaryLine 'Updated: (none) | Failed: (none) | Invalid scope ladder config'
    }

    Write-Log "Updating the winget source" -Tag "Run"
    & $wingetPath source update --name winget 2>&1 | Out-Null
    if (Test-PendingReboot) { Write-Log "A reboot is pending on this device" -Tag "Info" }

    # Random order: a package that eats the run time must not starve the same ones every run.
    $pendingUpdates  = @(Get-PendingUpdate -WingetPath $wingetPath | Sort-Object { Get-Random })
    $appIdsByOutcome = @{ Updated = @(); Deferred = @(); Failed = @() }
    $runDeadline     = $scriptStartTime.AddMinutes($runTimeLimitMinutes)
    $updateNumber    = 0

    foreach ($update in $pendingUpdates) {
        $updateNumber++
        $progress = "[$updateNumber/$($pendingUpdates.Count)]"
        if ((Get-Date) -gt $runDeadline) {
            Write-Log "$progress $($update.AppId): deferred to the next run - run time limit of $runTimeLimitMinutes min reached" -Tag "Warn"
            $outcome = 'Deferred'
        }
        else {
            Write-Log "$progress $($update.AppId) $($update.CurrentVersion) -> $($update.AvailableVersion)" -Tag "Run"
            $outcome = Update-Application -Update $update
        }
        $appIdsByOutcome[$outcome] += $update.AppId
    }

    $summaryLine = "Updated: $(Format-AppList -AppIds $appIdsByOutcome.Updated) | Failed: $(Format-AppList -AppIds $appIdsByOutcome.Failed)"
    if ($appIdsByOutcome.Deferred.Count -gt 0) { $summaryLine += " | Deferred: $(Format-AppList -AppIds $appIdsByOutcome.Deferred)" }

    $counts = "$($appIdsByOutcome.Updated.Count) updated, $($appIdsByOutcome.Failed.Count) failed, $($appIdsByOutcome.Deferred.Count) deferred"
    if ($appIdsByOutcome.Failed.Count -gt 0) {
        Write-Log "Done with failures: $counts" -Tag "Error"
        Complete-Script -ExitCode 1 -PortalSummaryLine $summaryLine
    }
    Write-Log "Done: $counts" -Tag "Ok"
    Complete-Script -ExitCode 0 -PortalSummaryLine $summaryLine
}
catch {
    Write-Log "Remediation failed: $($_.Exception.Message)" -Tag "Error"
    Write-Log "$($_.ScriptStackTrace)" -Tag "Debug"
    Complete-Script -ExitCode 1 -PortalSummaryLine 'Updated: (unknown) | Failed: (unknown) | see the remediation log'
}
