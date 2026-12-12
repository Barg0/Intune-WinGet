#Requires -Version 5.1
<#
.SYNOPSIS
    Offline self-test for the modules in pwsh/ and the templates. Runs on 5.1 and 7, any OS.

.DESCRIPTION
    1. IntuneWinPackage: a package is built and read back - outer zip layout, Detection.xml,
       HMAC, AES decryption, file digest, and the files inside are byte-identical.
    2. WingetCatalog: the SQLite reader against fixtures/index-sample.db (interior pages,
       an overflow row, NULL and non-ASCII values), search ranking, manifest parsing
       against saved manifests, the MSZIP version list, PNG extraction from an .ico.
    3. Win32Deploy: settings token round-trip, command lines, the 1024 character limit,
       group names, template hash independent of line endings.
    4. Templates: every template parses; a run with unreadable settings exits 1, writes
       yyyyMMdd-<kind>.log and keeps the newest 7 log files of its kind.
    5. Guidelines: every .ps1 / .psm1 is UTF-8 with BOM and ASCII only.
    6. No exported function is shadowed by an alias from Microsoft.Graph.Authentication.
    8. Scripts deployed to Intune: names, Graph bodies and the remediation assignment.
    9. Apps of the older toolkit: the WinGet id is read from their detection script.
    7. Remediation pair: both scripts parse, their shared functions and list config are
       identical, the upgrade table parser, and the upgrade steps against a fake winget.
    Exits 0 when every check passes.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$rootDirectory      = Split-Path $PSScriptRoot -Parent
$modulesDirectory   = Join-Path $rootDirectory "pwsh"
$templatesDirectory = Join-Path $rootDirectory "templates"
$fixturesDirectory  = Join-Path $PSScriptRoot "fixtures"
foreach ($moduleName in @("Logging", "WebRequest", "IntuneWinPackage", "WingetCatalog", "Win32Deploy")) {
    Import-Module (Join-Path $modulesDirectory "$moduleName.psm1") -Force
}
Add-Type -AssemblyName System.IO.Compression

$macSizeBytes      = 32
$ivSizeBytes       = 16
$logFileRetention  = 7
$commandLineLimit  = 1024

$failureCount = 0
$workDirectory = Join-Path ([System.IO.Path]::GetTempPath()) "intune-winget-test-$([guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $workDirectory -Force | Out-Null

function Write-CheckResult {
    param([string]$Name, [bool]$IsPassed)
    if ($IsPassed) {
        Write-Host "[ pass ] $Name" -ForegroundColor Green
        return
    }
    Write-Host "[ FAIL ] $Name" -ForegroundColor Red
    $script:failureCount++
}

function Test-ByteArrayEqual {
    param([byte[]]$Left, [byte[]]$Right)
    if ($Left.Length -ne $Right.Length) { return $false }
    for ($position = 0; $position -lt $Left.Length; $position++) {
        if ($Left[$position] -ne $Right[$position]) { return $false }
    }
    return $true
}

function Read-ZipEntries {
    # Entry name -> bytes.
    param([byte[]]$ZipBytes)

    $entries = @{}
    $stream  = New-Object System.IO.MemoryStream -ArgumentList (, $ZipBytes)
    $archive = New-Object System.IO.Compression.ZipArchive($stream, [System.IO.Compression.ZipArchiveMode]::Read)
    try {
        foreach ($entry in $archive.Entries) {
            $entryStream = $entry.Open()
            $buffer = New-Object System.IO.MemoryStream
            $entryStream.CopyTo($buffer)
            $entries[$entry.FullName] = $buffer.ToArray()
            $entryStream.Dispose(); $buffer.Dispose()
        }
    }
    finally { $archive.Dispose(); $stream.Dispose() }
    return $entries
}

try {
    # ---------------------------[ 1. IntuneWinPackage ]---------------------------
    $sourceFiles = @((Join-Path $templatesDirectory "install.ps1"), (Join-Path $templatesDirectory "uninstall.ps1"))
    $packagePath = Join-Path $workDirectory "sample.intunewin"
    $package     = New-IntuneWinPackage -SourceFiles $sourceFiles -SetupFile "install.ps1" -OutputPath $packagePath

    $outerEntries = Read-ZipEntries -ZipBytes ([System.IO.File]::ReadAllBytes($packagePath))
    $contentName  = "IntuneWinPackage/Contents/IntunePackage.intunewin"
    $metadataName = "IntuneWinPackage/Metadata/Detection.xml"
    Write-CheckResult "package: outer zip holds exactly content and Detection.xml" (($outerEntries.Keys | Sort-Object) -join "|" -eq "$contentName|$metadataName")

    [xml]$detectionXml = [System.Text.Encoding]::UTF8.GetString($outerEntries[$metadataName])
    $applicationInfo = $detectionXml.ApplicationInfo
    $encryptionInfo  = $applicationInfo.EncryptionInfo
    Write-CheckResult "package: Detection.xml names setup file and encrypted file" (($applicationInfo.SetupFile -eq "install.ps1") -and ($applicationInfo.FileName -eq "IntunePackage.intunewin"))
    Write-CheckResult "package: Detection.xml keys equal the returned encryption info" (($encryptionInfo.EncryptionKey -eq $package.EncryptionInfo.encryptionKey) -and ($encryptionInfo.Mac -eq $package.EncryptionInfo.mac) -and ($encryptionInfo.ProfileIdentifier -eq "ProfileVersion1"))

    [byte[]]$encrypted = $outerEntries[$contentName]
    Write-CheckResult "package: returned bytes equal the content in the file" (Test-ByteArrayEqual $encrypted $package.EncryptedBytes)

    [byte[]]$storedMac   = $encrypted[0..($macSizeBytes - 1)]
    [byte[]]$signedBytes = $encrypted[$macSizeBytes..($encrypted.Length - 1)]
    $hmac = New-Object System.Security.Cryptography.HMACSHA256 -ArgumentList (, [Convert]::FromBase64String($encryptionInfo.MacKey))
    Write-CheckResult "package: HMAC-SHA256 over IV + ciphertext matches" (Test-ByteArrayEqual $storedMac $hmac.ComputeHash($signedBytes))
    Write-CheckResult "package: stored IV equals the announced IV" (Test-ByteArrayEqual ([byte[]]$signedBytes[0..($ivSizeBytes - 1)]) ([Convert]::FromBase64String($encryptionInfo.InitializationVector)))

    $aes = [System.Security.Cryptography.Aes]::Create()
    $aes.Key = [Convert]::FromBase64String($encryptionInfo.EncryptionKey)
    $aes.IV  = [Convert]::FromBase64String($encryptionInfo.InitializationVector)
    $plain   = $aes.CreateDecryptor().TransformFinalBlock($signedBytes, $ivSizeBytes, $signedBytes.Length - $ivSizeBytes)
    Write-CheckResult "package: decrypted size equals UnencryptedContentSize" (($plain.Length -eq [long]$applicationInfo.UnencryptedContentSize) -and ($plain.Length -eq $package.UnencryptedSize))
    $digest = [System.Security.Cryptography.SHA256]::Create().ComputeHash($plain)
    Write-CheckResult "package: FileDigest is the SHA-256 of the plain zip" ([Convert]::ToBase64String($digest) -eq $encryptionInfo.FileDigest)

    $innerEntries = Read-ZipEntries -ZipBytes $plain
    $isContentIntact = ($innerEntries.Count -eq 2)
    foreach ($sourceFile in $sourceFiles) {
        $entryName = Split-Path -Leaf $sourceFile
        $isContentIntact = $isContentIntact -and $innerEntries.ContainsKey($entryName) -and (Test-ByteArrayEqual $innerEntries[$entryName] ([System.IO.File]::ReadAllBytes($sourceFile)))
    }
    Write-CheckResult "package: install.ps1 and uninstall.ps1 inside are byte-identical" $isContentIntact

    # ---------------------------[ 2. WingetCatalog ]---------------------------
    $database = [System.IO.File]::ReadAllBytes((Join-Path $fixturesDirectory "index-sample.db"))
    $rows = @(Read-SqliteTable -Database $database -TableName "packages")
    Write-CheckResult "sqlite: all 603 rows read across interior pages ($($rows.Count))" ($rows.Count -eq 603)
    $sevenZipRow = $rows | Where-Object { $_[1] -eq "7zip.7zip" }
    Write-CheckResult "sqlite: text, NULL and blob columns decoded" (($sevenZipRow[2] -eq "7-Zip") -and ($sevenZipRow[4] -eq "26.06") -and ($null -eq $sevenZipRow[5]) -and ($sevenZipRow[7][0] -eq 0xA7))
    $longRow = $rows | Where-Object { $_[1] -eq "Long.Name" }
    Write-CheckResult "sqlite: 9000 character value read through overflow pages" (($longRow[2].Length -eq 9000) -and ($longRow[2] -eq ("L" * 9000)) -and ($longRow[4] -eq "2.0"))
    $umlautRow = $rows | Where-Object { $_[1] -eq "Uml.Aut" }
    $expectedUmlautName = "Caf" + [char]0xE9 + " " + [char]0xDC + "ber"
    Write-CheckResult "sqlite: UTF-8 text decoded" ($umlautRow[2] -eq $expectedUmlautName)

    $index = @($rows | ForEach-Object { [PSCustomObject]@{ Id = [string]$_[1]; Name = [string]$_[2]; Moniker = [string]$_[3]; Version = [string]$_[4]; Hash = "" } })
    $hits = @(Find-WingetPackage -Index $index -Query "7zip")
    Write-CheckResult "search: exact id / moniker first ($($hits[0].Id))" ($hits[0].Id -eq "7zip.7zip")
    $hits = @(Find-WingetPackage -Index $index -Query "sample app 1")
    Write-CheckResult "search: name prefix, shortest name first ($($hits[0].Name)), limited to 40 ($($hits.Count))" (($hits[0].Name -eq "Sample App 1") -and ($hits.Count -eq 40))
    Write-CheckResult "search: one character is not a query" (@(Find-WingetPackage -Index $index -Query "7").Count -eq 0)

    # A fresh cache file is read without any download.
    $cacheDirectory = Join-Path $workDirectory "cache"
    New-Item -ItemType Directory -Path $cacheDirectory -Force | Out-Null
    [System.IO.File]::WriteAllLines((Join-Path $cacheDirectory "winget-index.tsv"), [string[]]@("7zip.7zip`t7-Zip`t7zip`t26.06`ta701c043", "Notepad++.Notepad++`tNotepad++`t`t8.9`tb655d900"))
    $cachedIndex = @(Get-WingetIndex -CacheDirectory $cacheDirectory)
    $cachedEntry = $cachedIndex | Where-Object { $_.Id -eq "7zip.7zip" }
    Write-CheckResult "index cache: read back as a flat list of packages ($($cachedIndex.Count))" (($cachedIndex.Count -eq 2) -and ($cachedEntry.Name -eq "7-Zip") -and ($cachedEntry.Hash -eq "a701c043") -and ($cachedIndex[1].Moniker -eq ""))

    $sevenZip = ConvertFrom-WingetManifest -Manifest ([System.IO.File]::ReadAllText((Join-Path $fixturesDirectory "manifest-7zip.yml"))) -Id "7zip.7zip"
    Write-CheckResult "manifest 7zip: name, publisher, version" (($sevenZip.Name -eq "7-Zip") -and ($sevenZip.Publisher -eq "Igor Pavlov") -and ($sevenZip.Version -eq "26.06"))
    Write-CheckResult "manifest 7zip: architectures without arm ($($sevenZip.Architectures -join ','))" (($sevenZip.Architectures -join ",") -eq "x86,x64,arm64")
    Write-CheckResult "manifest 7zip: top-level scope applies to every installer ($($sevenZip.Scopes -join ','))" (($sevenZip.Scopes -join ",") -eq "machine")
    Write-CheckResult "manifest 7zip: urls and icon" (($sevenZip.InformationUrl -eq "https://7-zip.org/download.html") -and ($sevenZip.IconUrl -like "https://cdn.winget.microsoft.com/icons/*.ico") -and ($sevenZip.Dependencies.Count -eq 0))

    $keePass = ConvertFrom-WingetManifest -Manifest ([System.IO.File]::ReadAllText((Join-Path $fixturesDirectory "manifest-keepassxc.yml"))) -Id "KeePassXCTeam.KeePassXC"
    Write-CheckResult "manifest keepassxc: per-installer dependency, x64 decides ($($keePass.Dependencies -join ','))" (($keePass.Dependencies -join ",") -eq "Microsoft.VCRedist.2015+.x64")

    $terminal = ConvertFrom-WingetManifest -Manifest ([System.IO.File]::ReadAllText((Join-Path $fixturesDirectory "manifest-windowsterminal.yml"))) -Id "Microsoft.WindowsTerminal"
    Write-CheckResult "manifest terminal: top-level dependency ($($terminal.Dependencies -join ','))" (($terminal.Dependencies -join ",") -eq "Microsoft.UI.Xaml.2.8")

    $notepad = ConvertFrom-WingetManifest -Manifest ([System.IO.File]::ReadAllText((Join-Path $fixturesDirectory "manifest-notepadplusplus.yml"))) -Id "Notepad++.Notepad++"
    $hasDecodedQuote = $notepad.Description.Contains([string][char]0x201C)
    Write-CheckResult "manifest notepad++: quoted multi-line description unescaped and folded" ($hasDecodedQuote -and -not $notepad.Description.Contains("\u") -and $notepad.Description.StartsWith("Notepad++ is a free"))

    Import-Module (Join-Path $modulesDirectory "WingetCatalog.psm1") -Force
    $versionData  = & (Get-Module WingetCatalog) { param($bytes) Expand-MszipText -Bytes $bytes } ([System.IO.File]::ReadAllBytes((Join-Path $fixturesDirectory "versiondata-7zip.mszyml")))
    $manifestPath = & (Get-Module WingetCatalog) { param($text) Get-ManifestPath -VersionData $text -Version "26.05" } $versionData
    Write-CheckResult "version list: MSZIP expanded, manifest path of a given version ($manifestPath)" ($manifestPath -eq "manifests/7/7zip/7zip/26.05/16cd")
    $manifestPath = & (Get-Module WingetCatalog) { param($text) Get-ManifestPath -VersionData $text -Version "0.0-unlisted" } $versionData
    Write-CheckResult "version list: unknown version falls back to the newest" ($manifestPath -eq "manifests/7/7zip/7zip/26.06/67fd")

    $arpVersionData = "sV: 1.0`nvD:`n- v: 10.0.16`n  aMiV: 10.0.16.50000`n  aMaV: 10.0.16.50000`n  rP: manifests/m/a/10.0.16/0e5f`n  s256H: 3e49`n- v: 10.0.15`n  rP: manifests/m/a/10.0.15/3516`n"
    $manifestPath = & (Get-Module WingetCatalog) { param($text) Get-ManifestPath -VersionData $text -Version "10.0.16" } $arpVersionData
    Write-CheckResult "version list: keys between version and path (ARP version range) are skipped" ($manifestPath -eq "manifests/m/a/10.0.16/0e5f")

    $pngImage = [byte[]](0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3)
    $bmpImage = [byte[]](0x28, 0, 0, 0, 9, 9, 9, 9)
    $iconHeader = [byte[]](0, 0, 1, 0, 2, 0)
    $firstOffset  = 6 + 32
    $secondOffset = $firstOffset + $bmpImage.Length
    $bmpEntry = [byte[]](16, 16, 0, 0, 1, 0, 32, 0) + [BitConverter]::GetBytes([uint32]$bmpImage.Length) + [BitConverter]::GetBytes([uint32]$firstOffset)
    $pngEntry = [byte[]](0, 0, 0, 0, 1, 0, 32, 0) + [BitConverter]::GetBytes([uint32]$pngImage.Length) + [BitConverter]::GetBytes([uint32]$secondOffset)
    [byte[]]$iconFile = $iconHeader + $bmpEntry + $pngEntry + $bmpImage + $pngImage
    Write-CheckResult "icon: PNG image taken out of an .ico" (Test-ByteArrayEqual (ConvertFrom-IconFile -IconBytes $iconFile) $pngImage)
    [byte[]]$bitmapOnlyIcon = [byte[]](0, 0, 1, 0, 1, 0) + [byte[]](16, 16, 0, 0, 1, 0, 32, 0) + [BitConverter]::GetBytes([uint32]$bmpImage.Length) + [BitConverter]::GetBytes([uint32]22) + $bmpImage
    Write-CheckResult "icon: bitmap-only .ico yields nothing" ($null -eq (ConvertFrom-IconFile -IconBytes $bitmapOnlyIcon))

    # ---------------------------[ 3. Win32Deploy ]---------------------------
    $override = '/S /CUSTOMCONFIGID="a b" /D=C:\Program Files\X'
    $token    = New-AppSettingsToken -WingetAppId "TeamViewer.TeamViewer.Host" -Context "user" -Override $override -Custom "/x"
    $settings = ConvertFrom-AppSettingsToken -Token $token
    Write-CheckResult "settings token: round-trip keeps quotes, spaces and backslashes" (($settings.WingetAppId -eq "TeamViewer.TeamViewer.Host") -and ($settings.Context -eq "user") -and ($settings.Override -ceq $override) -and ($settings.Custom -eq "/x"))
    Write-CheckResult "settings token: Base64 alphabet only" ($token -match "^[A-Za-z0-9+/=]+$")

    $systemToken = New-AppSettingsToken -WingetAppId "7zip.7zip"
    $installLine = Get-AppCommandLine -Action "install" -Context "system" -SettingsToken $systemToken
    Write-CheckResult "command line: system uses sysnative PowerShell, -File and -Base64" ($installLine -eq "%WINDIR%\sysnative\WindowsPowerShell\v1.0\powershell.exe -ExecutionPolicy Bypass -File .\install.ps1 -Base64 $systemToken")
    $uninstallLine = Get-AppCommandLine -Action "uninstall" -Context "user" -SettingsToken $token
    Write-CheckResult "command line: user context runs hidden, uninstall.ps1" (($uninstallLine -like "powershell.exe *-WindowStyle Hidden -File .\uninstall.ps1 -Base64 $token"))

    $isTooLongRefused = $false
    try { Get-AppCommandLine -Action "install" -Context "system" -SettingsToken (New-AppSettingsToken -WingetAppId "A.B" -Override ("x" * $commandLineLimit)) | Out-Null }
    catch { $isTooLongRefused = $true }
    Write-CheckResult "command line: more than $commandLineLimit characters is refused" $isTooLongRefused

    Write-CheckResult "group name: format from config.json" ((Get-AssignmentGroupName -Intent "RQ" -AppName "7-Zip" -Format "Win - SW - {intent} - {app}") -eq "Win - SW - RQ - 7-Zip")

    $lfTemplates = Join-Path $workDirectory "templates-lf"
    New-Item -ItemType Directory -Path $lfTemplates -Force | Out-Null
    foreach ($templateName in @("install.ps1", "uninstall.ps1", "detection.ps1")) {
        $templateText = [System.IO.File]::ReadAllText((Join-Path $templatesDirectory $templateName)).Replace("`r`n", "`n")
        [System.IO.File]::WriteAllText((Join-Path $lfTemplates $templateName), $templateText)
    }
    $templateHash = Get-TemplateHash -TemplatesDirectory $templatesDirectory
    Write-CheckResult "template hash: 8 hex characters, same for LF and CRLF ($templateHash)" (($templateHash -match "^[0-9a-f]{8}$") -and ($templateHash -eq (Get-TemplateHash -TemplatesDirectory $lfTemplates)))

    # ---------------------------[ 4. Templates ]---------------------------
    foreach ($templateName in @("install.ps1", "uninstall.ps1", "detection.ps1")) {
        $parseErrors = $null
        [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $templatesDirectory $templateName), [ref]$null, [ref]$parseErrors) | Out-Null
        Write-CheckResult "template ${templateName}: parses" ($parseErrors.Count -eq 0)
    }
    $detectionText = [System.IO.File]::ReadAllText((Join-Path $templatesDirectory "detection.ps1"))
    Write-CheckResult "template detection.ps1: one settings placeholder to stamp" (([regex]::Matches($detectionText, "'__SETTINGS_BASE64__'")).Count -eq 1)

    # Unreadable settings end the run before winget is touched, so this is safe on any
    # machine. The templates log below ProgramData, pointed at the work directory here.
    $shellPath        = (Get-Process -Id $PID).Path
    $logDirectory     = Join-Path (Join-Path (Join-Path $workDirectory "IntuneLogs") "Applications") "Unknown"
    New-Item -ItemType Directory -Path $logDirectory -Force | Out-Null
    foreach ($day in 1..9) { Set-Content -Path (Join-Path $logDirectory "2020010$day-install.log") -Value "old" }
    Set-Content -Path (Join-Path $logDirectory "20200101-uninstall.log") -Value "other kind"

    $savedProgramData = $env:ProgramData
    $env:ProgramData  = $workDirectory
    try {
        & $shellPath -NoProfile -ExecutionPolicy Bypass -File (Join-Path $templatesDirectory "install.ps1") -Base64 "bm90anNvbg==" | Out-Null
        $templateExitCode = $LASTEXITCODE
    }
    finally { $env:ProgramData = $savedProgramData }

    $todayLogName = "$(Get-Date -Format 'yyyyMMdd')-install.log"
    $installLogs  = @(Get-ChildItem -Path $logDirectory -Filter "*-install.log" | Sort-Object Name)
    Write-CheckResult "template install.ps1: unreadable -Base64 exits 1" ($templateExitCode -eq 1)
    Write-CheckResult "template install.ps1: writes $todayLogName" (Test-Path (Join-Path $logDirectory $todayLogName))
    Write-CheckResult "template install.ps1: keeps the newest $logFileRetention install logs ($($installLogs.Count))" (($installLogs.Count -eq $logFileRetention) -and ($installLogs[0].Name -eq "20200104-install.log"))
    Write-CheckResult "template install.ps1: logs of another kind untouched" (Test-Path (Join-Path $logDirectory "20200101-uninstall.log"))

    # ---------------------------[ 5. Guidelines: BOM and ASCII ]---------------------------
    $scriptFiles = @(Get-ChildItem -Path $rootDirectory -Recurse -Include *.ps1, *.psm1 -File)
    $offenders = foreach ($scriptFile in $scriptFiles) {
        $bytes  = [System.IO.File]::ReadAllBytes($scriptFile.FullName)
        $hasBom = ($bytes.Length -ge 3) -and ($bytes[0] -eq 0xEF) -and ($bytes[1] -eq 0xBB) -and ($bytes[2] -eq 0xBF)
        $isAscii = $true
        for ($position = 3; $position -lt $bytes.Length; $position++) {
            if ($bytes[$position] -gt 0x7F) { $isAscii = $false; break }
        }
        if (-not ($hasBom -and $isAscii)) { $scriptFile.Name }
    }
    $offenders = @($offenders)
    Write-CheckResult "guidelines: $($scriptFiles.Count) script files are UTF-8 with BOM, ASCII only ($($offenders -join ', '))" ($offenders.Count -eq 0)

    # ---------------------------[ 6. No name clashes with the Graph module ]---------------------------
    # Microsoft.Graph.Authentication exports aliases (e.g. Invoke-GraphRequest), and an alias
    # beats a function of the same name - every call then silently goes to the Graph cmdlet.
    if (Get-Module -ListAvailable -Name Microsoft.Graph.Authentication) {
        Import-Module Microsoft.Graph.Authentication
        $ourFunctions = Get-ChildItem -Path $modulesDirectory -Filter *.psm1 | ForEach-Object {
            (Import-Module $_.FullName -Force -PassThru).ExportedFunctions.Keys
        }
        $shadowed = @($ourFunctions | Where-Object { (Get-Command -Name $_ -ErrorAction SilentlyContinue).CommandType -ne "Function" })
        Write-CheckResult "no exported function is shadowed by a Graph alias ($($shadowed -join ', '))" ($shadowed.Count -eq 0)

        $graphAliases = @((Get-Module Microsoft.Graph.Authentication).ExportedAliases.Keys)
        $sourceFiles  = @(Get-ChildItem -Path $modulesDirectory -Filter *.psm1) + @(Get-Item (Join-Path $rootDirectory "Start-IntuneWinGet.ps1"))
        $aliasUses = foreach ($sourceFile in $sourceFiles) {
            $sourceText = [System.IO.File]::ReadAllText($sourceFile.FullName)
            foreach ($graphAlias in $graphAliases) {
                if ($sourceText -match "(?<![\w-])$([regex]::Escape($graphAlias))(?![\w-])") { "$($sourceFile.Name): $graphAlias" }
            }
        }
        $aliasUses = @($aliasUses)
        Write-CheckResult "no Graph alias used as a command in our code ($($aliasUses -join ', '))" ($aliasUses.Count -eq 0)
    }
    else {
        Write-Host "[ skip ] Microsoft.Graph.Authentication not installed - clash check skipped" -ForegroundColor DarkGray
    }
    # ---------------------------[ 9. Apps of the older toolkit ]---------------------------
    $legacyScript = "# detection`r`n`$applicationName  = '7-Zip'`r`n`$wingetAppId      = '7zip.7zip'`r`n`$installContext   = 'system'`r`n"
    $legacyBase64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($legacyScript))
    Write-CheckResult "older toolkit: WinGet id read from its detection script" ((ConvertFrom-LegacyDetectionScript -ScriptContent $legacyBase64) -eq "7zip.7zip")
    $earlyScript = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes("`$applicationName = `"7-Zip`"`n`$wingetAppID = `"7zip.7zip`"`n"))
    Write-CheckResult "older toolkit: earliest spelling (`$wingetAppID, double quotes) is read too" ((ConvertFrom-LegacyDetectionScript -ScriptContent $earlyScript) -eq "7zip.7zip")
    $acceptedVersions = @(@("winget", "Winget", "WinGet", " WINGET ") | Where-Object { Test-LegacyAppVersion -AppVersion $_ })
    $rejectedVersions = @(@("WinGet 2", "1.0", "", "WinGet-Update") | Where-Object { Test-LegacyAppVersion -AppVersion $_ })
    Write-CheckResult "older toolkit: app version winget / Winget / WinGet counts, nothing else does" (($acceptedVersions.Count -eq 4) -and ($rejectedVersions.Count -eq 0))
    $currentDetection = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes((Join-Path $templatesDirectory "detection.ps1")))
    $foreignScript    = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes("if (Test-Path 'C:\x') { 'found' }"))
    $unfilledScript   = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes("`$wingetAppId      = '__WINGET_APP_ID__'"))
    $isRejected = ($null -eq (ConvertFrom-LegacyDetectionScript -ScriptContent $foreignScript)) -and ($null -eq (ConvertFrom-LegacyDetectionScript -ScriptContent $unfilledScript)) -and
        ($null -eq (ConvertFrom-LegacyDetectionScript -ScriptContent "not base64 !")) -and ($null -eq (ConvertFrom-LegacyDetectionScript -ScriptContent ""))
    Write-CheckResult "older toolkit: foreign script, unfilled placeholder, broken and empty content give no id" $isRejected
    Write-CheckResult "older toolkit: today's detection template is not taken for an old one ($(ConvertFrom-LegacyDetectionScript -ScriptContent $currentDetection))" ($null -eq (ConvertFrom-LegacyDetectionScript -ScriptContent $currentDetection))

    # ---------------------------[ 8. Scripts deployed to Intune ]---------------------------
    $managedScripts = @(Get-ManagedScript -ToolkitRoot $rootDirectory)
    $missingFiles   = @($managedScripts | ForEach-Object { $_.FilePaths } | Where-Object { -not (Test-Path -Path $_) })
    Write-CheckResult "scripts: prerequisite and remediation, every file exists ($($missingFiles -join ', '))" (($managedScripts.Count -eq 2) -and ($missingFiles.Count -eq 0))

    $prerequisiteScript = $managedScripts | Where-Object { $_.Key -eq "prerequisite" }
    $remediationScript  = $managedScripts | Where-Object { $_.Key -eq "remediation" }
    $isNamed = ($prerequisiteScript.DisplayName -eq ([char]::ConvertFromUtf32(0x1F9E9) + " Enable - WinGet for SYSTEM")) -and
        ($remediationScript.DisplayName -eq ([char]::ConvertFromUtf32(0x1F504) + " Update - WinGet Apps")) -and
        ($prerequisiteScript.FormerNames -contains "Winget - System Context")
    Write-CheckResult "scripts: display names carry their emoji, former prerequisite names are adopted" $isNamed

    $platformBody = New-ManagedScriptBody -Script $prerequisiteScript
    $platformText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($platformBody.scriptContent))
    $isPlatformBody = ($platformBody."@odata.type" -eq "#microsoft.graph.deviceManagementScript") -and ($platformBody.fileName -eq "Enable-WingetSystemContext.ps1") -and
        ($platformBody.runAsAccount -eq "system") -and (-not $platformBody.runAs32Bit) -and $platformText.Contains("Enable-WingetSystemContext") -and ($platformBody.description -match "sha256:[0-9a-f]{64}$")
    Write-CheckResult "scripts: platform script body (system, 64-bit, file content, hash in description)" $isPlatformBody

    $pairBody      = New-ManagedScriptBody -Script $remediationScript
    $detectionText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($pairBody.detectionScriptContent))
    $remedyText    = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($pairBody.remediationScriptContent))
    $isPairBody = ($pairBody."@odata.type" -eq "#microsoft.graph.deviceHealthScript") -and ($pairBody.runAsAccount -eq "system") -and (-not $pairBody.runAs32Bit) -and
        $detectionText.Contains('$logKind          = "detection"') -and $remedyText.Contains('$logKind          = "remediation"') -and ($pairBody.description -match "sha256:[0-9a-f]{16}-[0-9a-f]{16}$")
    Write-CheckResult "scripts: remediation body (detection and remediation in their fields, hash of both)" $isPairBody

    $pairAssignment = (New-AllDevicesAssignment -Script $remediationScript).deviceHealthScriptAssignments[0]
    $isPairAssignment = $pairAssignment.runRemediationScript -and ($pairAssignment.target."@odata.type" -eq "#microsoft.graph.allDevicesAssignmentTarget") -and
        ($pairAssignment.runSchedule."@odata.type" -eq "#microsoft.graph.deviceHealthScriptDailySchedule") -and ($pairAssignment.runSchedule.interval -eq 1)
    Write-CheckResult "scripts: remediation assignment (All devices, remediation on, daily)" $isPairAssignment

    # ---------------------------[ 7. Remediation pair ]---------------------------
    # detection.ps1 and remediation.ps1 are uploaded separately, so each carries its own
    # copy of the shared code. The copies must not drift.
    $remediationsDirectory = Join-Path $rootDirectory "remediations"
    $pairTexts      = @{}
    $pairFunctions  = @{}
    $pairStatements = @{}
    foreach ($pairName in @("detection", "remediation")) {
        $pairPath    = Join-Path $remediationsDirectory "$pairName.ps1"
        $parseErrors = $null
        $scriptAst   = [System.Management.Automation.Language.Parser]::ParseFile($pairPath, [ref]$null, [ref]$parseErrors)
        Write-CheckResult "remediations $pairName.ps1: parses" ($parseErrors.Count -eq 0)

        $pairTexts[$pairName]      = [System.IO.File]::ReadAllText($pairPath)
        $pairFunctions[$pairName]  = @{}
        $pairStatements[$pairName] = New-Object System.Collections.Generic.List[string]
        foreach ($statement in $scriptAst.EndBlock.Statements) {
            $isFunction = $statement -is [System.Management.Automation.Language.FunctionDefinitionAst]
            if ($isFunction) { $pairFunctions[$pairName][$statement.Name] = $statement.Extent.Text }
            if ($isFunction -or ($statement -is [System.Management.Automation.Language.AssignmentStatementAst])) {
                $pairStatements[$pairName].Add($statement.Extent.Text)
            }
        }
    }
    $sharedNames = @($pairFunctions["detection"].Keys | Where-Object { $pairFunctions["remediation"].ContainsKey($_) })
    $driftedNames = @($sharedNames | Where-Object { $pairFunctions["detection"][$_] -ne $pairFunctions["remediation"][$_] })
    Write-CheckResult "remediations: $($sharedNames.Count) shared functions identical in both scripts ($($driftedNames -join ', '))" (($sharedNames.Count -ge 10) -and ($driftedNames.Count -eq 0))

    $listConfigPattern = '(?s)\$listMode = .*?\$whitelistApps = @\(.*?\)'
    $detectionLists    = [regex]::Match($pairTexts["detection"], $listConfigPattern).Value
    $remediationLists  = [regex]::Match($pairTexts["remediation"], $listConfigPattern).Value
    Write-CheckResult "remediations: list mode, blacklist and whitelist identical in both scripts" (($detectionLists.Length -gt 0) -and ($detectionLists -eq $remediationLists))

    # Functions and settings of remediation.ps1, without its main part, in a child scope.
    $fakeWingetPath = Join-Path $workDirectory "fake-winget.ps1"
    Set-Content -Path $fakeWingetPath -Value @'
$joined = $args -join ' '
Add-Content -Path $env:FAKE_WINGET_CALLS -Value $joined
foreach ($rule in ($env:FAKE_WINGET_RULES -split ';')) {
    $pattern, $code, $text = $rule -split '=>'
    if ($joined -like $pattern) { if ($text) { $text }; exit ([int]$code) }
}
exit 0
'@
    $env:FAKE_WINGET_CALLS = Join-Path $workDirectory "fake-winget-calls.txt"
    & {
        . ([scriptblock]::Create(($pairStatements["remediation"] -join "`n")))
        function Write-Log { param([string]$Message, [string]$Tag) }
        $wingetPath                     = $fakeWingetPath
        $wingetInProgressWaitSeconds    = 0
        $wingetDownloadRetryWaitSeconds = 0
        $wingetInProgressMaxRetries     = 2
        $wingetScopeLadderOrder         = @("machine", "none")
        $wingetInstallFallbackAllowlist = @("Listed.*")

        $ellipsis = [string][char]0x2026
        $tableText = @(
            "   - ",
            "Name               Id             Version  Available",
            "----------------------------------------------------",
            "7-Zip 24.08 (x64)  7zip.7zip      24.08    24.09",
            "Some Tool          Vendor.Tool    Unknown  2.0",
            "Same Tool          Vendor.Same    1.0      1.0",
            "2 upgrades available.",
            "The following packages require explicit targeting for upgrade:",
            "Name     Id            Version  Available",
            "-----------------------------------------",
            "Discord  Discord.Dis$ellipsis  1.0.9    1.0.10",
            "short.line"
        ) -join "`r`n"
        $rows = @(ConvertFrom-WingetUpgradeOutput -RawOutput $tableText)
        $rowText = ($rows | ForEach-Object { "$($_.AppId)|$($_.CurrentVersion)|$($_.AvailableVersion)" }) -join ","
        Write-CheckResult "remediations parser: two tables, unknown and equal versions left out ($rowText)" ($rowText -eq "7zip.7zip|24.08|24.09,Discord.Dis|1.0.9|1.0.10")

        $noPackage = "-1978335212"
        $stillListedTable = @("Name   Id         Version  Available", "------------------------------------", "Plain  Plain.App  1.0      2.0") -join "`n"
        $cases = @(
            @{ Name = "next scope after 'no package' in machine scope"; AppId = "Plain.App"; Rules = "*--scope machine*=>$noPackage"
               Outcome = "Updated"; Calls = 2; LastCall = "upgrade --id Plain.App*winget" }
            @{ Name = "exit 0 with 'No applicable upgrade' is not a success"; AppId = "Plain.App"; Rules = "*--scope machine*=>0=>No applicable upgrade found."
               Outcome = "Updated"; Calls = 2; LastCall = "upgrade --id Plain.App*winget" }
            @{ Name = "locale pass, then no install fallback off the allowlist"; AppId = "Plain.App"; Rules = "*=>$noPackage"
               Outcome = "Failed"; Calls = 4; LastCall = "upgrade *--locale en-US" }
            @{ Name = "install fallback for an allowlisted id"; AppId = "Listed.App"; Rules = "upgrade*=>$noPackage"
               Outcome = "Updated"; Calls = 5; LastCall = "install --id Listed.App -e --version 2.0 *--scope machine" }
            @{ Name = "installation in progress is waited for, then deferred"; AppId = "Plain.App"; Rules = "*=>-1978334974"
               Outcome = "Deferred"; Calls = 3; LastCall = "*--scope machine" }
            @{ Name = "download error is retried once, then deferred"; AppId = "Plain.App"; Rules = "*=>-1978335224"
               Outcome = "Deferred"; Calls = 2; LastCall = "*--scope machine" }
            @{ Name = "'another version already installed' is a failure"; AppId = "Plain.App"; Rules = "*=>-1978334963"
               Outcome = "Failed"; Calls = 1; LastCall = "*--scope machine" }
            @{ Name = "success exit code with the old version still listed is a failure"; AppId = "Plain.App"; Rules = "upgrade --source*=>0=>$stillListedTable"
               Outcome = "Failed"; Calls = 1; LastCall = "upgrade --id Plain.App*--scope machine" }
            @{ Name = "source error resets the winget source once and runs again"; AppId = "Plain.App"; Rules = "upgrade*=>-1978335222"
               Outcome = "Failed"; Calls = 4; LastCall = "upgrade *--scope machine" }
        )
        foreach ($case in $cases) {
            Set-Content -Path $env:FAKE_WINGET_CALLS -Value $null
            $env:FAKE_WINGET_RULES   = $case.Rules
            $script:isSourceRepaired = $false
            $update  = [PSCustomObject]@{ AppId = $case.AppId; CurrentVersion = "1.0"; AvailableVersion = "2.0" }
            $outcome = Update-Application -Update $update
            # Without the list calls that check a reported success.
            $calls   = @(Get-Content -Path $env:FAKE_WINGET_CALLS | Where-Object { $_ -and ($_ -notlike "upgrade --source*") })
            $isAsExpected = ($outcome -eq $case.Outcome) -and ($calls.Count -eq $case.Calls) -and ($calls[-1] -like $case.LastCall)
            Write-CheckResult "remediations steps: $($case.Name) ($outcome, $($calls.Count) winget calls)" $isAsExpected
        }
    }
}
finally {
    Remove-Item -Path $workDirectory -Recurse -Force -ErrorAction SilentlyContinue
}

if ($failureCount -gt 0) {
    Write-Host "$failureCount check(s) failed." -ForegroundColor Red
    exit 1
}
Write-Host "All checks passed." -ForegroundColor Green
exit 0
