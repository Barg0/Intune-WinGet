#Requires -Version 5.1

# Shared logger for every script in this repo. Same Write-Log / Complete-Script as the
# standard scaffold in POWERSHELL_GUIDELINES.md, but configured once per run through
# Initialize-Log instead of being pasted into each script.

$script:scriptStartTime = Get-Date
$script:log             = $true
$script:logDebug        = $false
$script:logGet          = $true
$script:logRun          = $true
$script:enableLogFile   = $false
$script:logFile         = $null

function Initialize-Log {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)][string]$LogFileDirectory,
        [Parameter(Mandatory)][string]$LogFileName,
        [bool]$IncludeDebug = $false
    )

    $script:scriptStartTime = Get-Date
    $script:logDebug        = $IncludeDebug
    $script:logFile         = Join-Path $LogFileDirectory $LogFileName
    $script:enableLogFile   = $true

    if (-not (Test-Path -Path $LogFileDirectory)) {
        New-Item -ItemType Directory -Path $LogFileDirectory -Force | Out-Null
    }
}

function Write-Log {
    [CmdletBinding()]
    param (
        [string]$Message,
        [string]$Tag = "Info"
    )

    if (-not $script:log) { return }

    if (($Tag -eq "Debug") -and (-not $script:logDebug)) { return }
    if (($Tag -eq "Get")   -and (-not $script:logGet))   { return }
    if (($Tag -eq "Run")   -and (-not $script:logRun))   { return }

    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"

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
    # Unknown tags render as error so a typo is loud instead of invisible.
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

    if ($script:enableLogFile) {
        # A locked log file is transient (someone tailing it), so retry briefly; logging
        # must never block the run.
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            try {
                Add-Content -Path $script:logFile -Value $logMessage -Encoding UTF8 -ErrorAction Stop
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

function Complete-Script {
    param([int]$ExitCode)

    $scriptEndTime = Get-Date
    $duration      = $scriptEndTime - $script:scriptStartTime

    Write-Log "Runtime $($duration.ToString('hh\:mm\:ss\.ff'))" -Tag "Info"
    Write-Log "Exit $ExitCode" -Tag "Info"
    Write-Log "==================== End ====================" -Tag "End"

    exit $ExitCode
}

Export-ModuleMember -Function Initialize-Log, Write-Log, Complete-Script
