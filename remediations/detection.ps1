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

# One file per day and kind (20261212-detection.log); the newest $logFileRetention are kept.
$logKind          = "detection"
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

# ---------------------------[ Script Start ]---------------------------
Write-Log "==================== Start ====================" -Tag "Start"
Write-Log "$env:COMPUTERNAME | $env:USERNAME | $scriptName detection" -Tag "Info"
Remove-ExpiredLogFile

# ---------------------------[ Detection ]---------------------------
# Exit 1 (not compliant) starts the remediation. No WinGet means nothing to remediate
# with, so that case is reported as compliant with a note.
try {
    $wingetPath = Find-Winget
    if (-not $wingetPath) {
        Complete-Script -ExitCode 0 -PortalSummaryLine 'Available: (none) | WinGet unavailable'
    }

    $pendingUpdates = @(Get-PendingUpdate -WingetPath $wingetPath)
    if ($pendingUpdates.Count -eq 0) {
        Write-Log "Compliant: no pending updates" -Tag "Ok"
        Complete-Script -ExitCode 0 -PortalSummaryLine 'Available: (none)'
    }

    $updateTexts = @($pendingUpdates | ForEach-Object { "$($_.AppId) $($_.CurrentVersion) -> $($_.AvailableVersion)" })
    foreach ($updateText in $updateTexts) {
        Write-Log "Pending: $updateText" -Tag "Info"
    }
    Write-Log "Not compliant: $($pendingUpdates.Count) pending update(s)" -Tag "Warn"
    Complete-Script -ExitCode 1 -PortalSummaryLine "Available: $($updateTexts -join '; ')"
}
catch {
    Write-Log "Detection failed: $($_.Exception.Message)" -Tag "Error"
    Write-Log "$($_.ScriptStackTrace)" -Tag "Debug"
    Complete-Script -ExitCode 1 -PortalSummaryLine 'Available: (unknown) | see the detection log'
}
