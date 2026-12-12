#Requires -Version 5.1

# Puts WinGet apps into Intune as Win32 apps and keeps them current.
#
#   One package for every app   templates/install.ps1 + uninstall.ps1 take the app as a
#                               parameter, so the same .intunewin content is uploaded for
#                               each app; only the command line differs.
#   Settings token              -Base64 <UTF-8 JSON>: wingetAppId, context, override, custom.
#                               Written into the install/uninstall command line and stamped
#                               into detection.ps1 (Intune runs detection without arguments).
#   Tag                         JSON in the app's notes: tool, templates (hash of the three
#                               templates) and the settings token. It identifies the apps
#                               this toolkit owns and tells which ones a template change
#                               made outdated - those are updated in place, assignments stay.

Import-Module (Join-Path $PSScriptRoot 'IntuneGraph.psm1')
Import-Module (Join-Path $PSScriptRoot 'WebRequest.psm1')
Import-Module (Join-Path $PSScriptRoot 'WingetCatalog.psm1')

$toolName                  = "Intune-WinGet"
$mobileAppsPath            = "deviceAppManagement/mobileApps"
$win32AppType              = "#microsoft.graph.win32LobApp"
$displayVersion            = "WinGet"
$templateFileNames         = @("install.ps1", "uninstall.ps1", "detection.ps1")
$settingsPlaceholder       = "__SETTINGS_BASE64__"
$templateHashLength        = 8
$commandLineMaxLength      = 1024
$maxRunTimeMinutes         = 60
$mailNicknameMaxLength     = 64
$pollIntervalSeconds       = 3
$uploadStateTimeoutSeconds = 300
$publishTimeoutSeconds     = 90
$contentVersionAttempts    = 10
$contentVersionDelaySeconds = 15
$blobUploadAttempts        = 6
$blobUploadDelaySeconds    = 5

# 32-bit Intune agent: sysnative reaches the 64-bit PowerShell.
$systemShell = "%WINDIR%\sysnative\WindowsPowerShell\v1.0\powershell.exe -ExecutionPolicy Bypass"
$userShell   = "powershell.exe -ExecutionPolicy Bypass -NoProfile -NonInteractive -WindowStyle Hidden"

$allDevicesTarget = @{ "@odata.type" = "#microsoft.graph.allDevicesAssignmentTarget" }

# ---------------------------[ Settings token and tag ]---------------------------

function New-AppSettingsToken {
    # The -Base64 value the templates decode.
    param(
        [Parameter(Mandatory)][string]$WingetAppId,
        [ValidateSet("system", "user")][string]$Context = "system",
        [string]$Override = "",
        [string]$Custom = ""
    )

    $settings = [ordered]@{
        wingetAppId = $WingetAppId
        context     = $Context
        override    = $Override
        custom      = $Custom
    }
    $json = $settings | ConvertTo-Json -Compress
    return [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($json))
}

function ConvertFrom-AppSettingsToken {
    param([Parameter(Mandatory)][string]$Token)

    $settings = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Token)) | ConvertFrom-Json
    $context = [string]$settings.context
    if (-not $context) { $context = "system" }
    return [PSCustomObject]@{
        WingetAppId = [string]$settings.wingetAppId
        Context     = $context
        Override    = [string]$settings.override
        Custom      = [string]$settings.custom
    }
}

function Get-TemplateHash {
    # Short SHA-256 over the three templates. Line endings are normalized first, so a
    # checkout with LF and one with CRLF agree.
    param([Parameter(Mandatory)][string]$TemplatesDirectory)

    $combined = New-Object System.Text.StringBuilder
    foreach ($templateFileName in $templateFileNames) {
        $text = [System.IO.File]::ReadAllText((Join-Path $TemplatesDirectory $templateFileName))
        [void]$combined.Append($text.Replace("`r`n", "`n"))
    }
    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try { $hashBytes = $sha256.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($combined.ToString())) }
    finally { $sha256.Dispose() }
    $hashText = ($hashBytes | ForEach-Object { $_.ToString("x2") }) -join ""
    return $hashText.Substring(0, $templateHashLength)
}

function New-AppTag {
    # wingetId repeats what the token holds, readable for whoever opens the app in the portal.
    param([Parameter(Mandatory)][string]$SettingsToken, [Parameter(Mandatory)][string]$TemplateHash)

    $tag = [ordered]@{
        tool      = $toolName
        wingetId  = (ConvertFrom-AppSettingsToken -Token $SettingsToken).WingetAppId
        templates = $TemplateHash
        settings  = $SettingsToken
    }
    return ($tag | ConvertTo-Json -Compress)
}

function ConvertFrom-AppTag {
    # The tag of an app's notes, or $null when the notes are not this toolkit's.
    param([AllowNull()][AllowEmptyString()][string]$Notes)

    if ([string]::IsNullOrWhiteSpace($Notes) -or -not $Notes.TrimStart().StartsWith("{")) { return $null }
    try { $tag = $Notes | ConvertFrom-Json } catch { return $null }
    if ($tag.tool -ne $toolName -or -not $tag.settings) { return $null }
    return $tag
}

function ConvertFrom-LegacyDetectionScript {
    # The WinGet id out of a detection script of the toolkit before tags existed
    # ($wingetAppId = '7zip.7zip'); $null when the script is not one of those.
    param([string]$ScriptContent)

    if (-not $ScriptContent) { return $null }
    try { $scriptText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($ScriptContent)) }
    catch { return $null }
    $idMatch = [regex]::Match($scriptText, '(?im)^\s*\$wingetAppId\s*=\s*[''"]([^''"\r\n]+)[''"]')
    if (-not $idMatch.Success -or $idMatch.Groups[1].Value -like "__*__") { return $null }
    return $idMatch.Groups[1].Value.Trim()
}

function Test-LegacyAppVersion {
    # The older toolkit wrote the app version as winget, Winget or WinGet over the years
    # (-eq ignores case). Nothing else counts: "WinGet 2" or "1.0" is somebody else's app.
    param([string]$AppVersion)
    return (([string]$AppVersion).Trim() -eq $displayVersion)
}

function Get-LegacyAppSettingsToken {
    # Settings of an app the older toolkit uploaded: id from its detection script, context
    # from the install experience. An installer override only lived inside the package and
    # cannot be read back. $null when the app is not recognisable.
    param([Parameter(Mandatory)][string]$AppId)

    $app = Invoke-IntuneGraphRequest -Path "$mobileAppsPath/$AppId"
    $wingetAppId = @(@($app.rules) + @($app.detectionRules) | Where-Object { $_ } |
            ForEach-Object { ConvertFrom-LegacyDetectionScript -ScriptContent $_.scriptContent } | Where-Object { $_ }) | Select-Object -First 1
    if (-not $wingetAppId) { return $null }
    $context = "system"
    if ($app.installExperience.runAsAccount -eq "user") { $context = "user" }
    return (New-AppSettingsToken -WingetAppId $wingetAppId -Context $context)
}

function Get-ManagedApp {
    # Every Win32 app in the tenant that carries this toolkit's tag, plus the apps of the
    # older toolkit: no tag, app version "WinGet" in any casing. Those count as outdated.
    param([Parameter(Mandatory)][string]$TemplateHash)

    $filter = [uri]::EscapeDataString("isof('microsoft.graph.win32LobApp')")
    # No $select: displayVersion belongs to the Win32 type and cannot be selected on the base collection.
    $apps = Get-IntuneGraphCollection -Path "$($mobileAppsPath)?`$filter=$filter"
    foreach ($app in $apps) {
        $tag = ConvertFrom-AppTag -Notes $app.notes
        $isLegacy = $false
        if ($null -eq $tag) {
            if (-not (Test-LegacyAppVersion -AppVersion $app.displayVersion)) { continue }
            try { $legacyToken = Get-LegacyAppSettingsToken -AppId $app.id }
            catch {
                Write-Log "$($app.displayName): app version '$($app.displayVersion)' but not readable, app ignored - $($_.Exception.Message)" -Tag "Warn"
                continue
            }
            if (-not $legacyToken) {
                Write-Log "$($app.displayName): app version '$($app.displayVersion)' but no WinGet id in its detection script, app ignored." -Tag "Warn"
                continue
            }
            $tag = @{ settings = $legacyToken; templates = "older toolkit" }
            $isLegacy = $true
        }
        try { $settings = ConvertFrom-AppSettingsToken -Token $tag.settings }
        catch {
            Write-Log "$($app.displayName): tag unreadable, app ignored - $($_.Exception.Message)" -Tag "Warn"
            continue
        }
        [PSCustomObject]@{
            Id            = $app.id
            DisplayName   = $app.displayName
            WingetAppId   = $settings.WingetAppId
            Settings      = $settings
            SettingsToken = [string]$tag.settings
            TemplateHash  = [string]$tag.templates
            IsCurrent     = ([string]$tag.templates -eq $TemplateHash)
            # Uploaded by the toolkit before tags: adopted (and tagged) with its first update.
            IsLegacy      = $isLegacy
            # No committed content: left behind by an upload that never finished.
            IsUnfinished  = ([string]$app.publishingState -eq "notPublished")
        }
    }
}

# ---------------------------[ App body ]---------------------------

function Get-AppCommandLine {
    param(
        [Parameter(Mandatory)][ValidateSet("install", "uninstall")][string]$Action,
        [Parameter(Mandatory)][ValidateSet("system", "user")][string]$Context,
        [Parameter(Mandatory)][string]$SettingsToken
    )

    $shell = $systemShell
    if ($Context -eq "user") { $shell = $userShell }
    $commandLine = "$shell -File .\$Action.ps1 -Base64 $SettingsToken"
    if ($commandLine.Length -gt $commandLineMaxLength) {
        throw "The $Action command line is $($commandLine.Length) characters; Intune allows $commandLineMaxLength. Shorten the override."
    }
    return $commandLine
}

function Get-DetectionRule {
    # detection.ps1 with the settings stamped in, as an Intune script rule.
    param([Parameter(Mandatory)][string]$TemplatesDirectory, [Parameter(Mandatory)][string]$SettingsToken)

    $template = [System.IO.File]::ReadAllText((Join-Path $TemplatesDirectory "detection.ps1"))
    if (-not $template.Contains($settingsPlaceholder)) { throw "detection.ps1 has no $settingsPlaceholder placeholder." }
    $script = $template.Replace($settingsPlaceholder, $SettingsToken)
    # With BOM: Windows PowerShell 5.1 runs it on the device.
    $encoding = New-Object System.Text.UTF8Encoding($true)
    [byte[]]$scriptBytes = $encoding.GetPreamble() + $encoding.GetBytes($script)
    return @{
        "@odata.type"         = "#microsoft.graph.win32LobAppPowerShellScriptRule"
        ruleType              = "detection"
        scriptContent         = [Convert]::ToBase64String($scriptBytes)
        enforceSignatureCheck = $false
        runAs32Bit            = $false
    }
}

function Get-AllowedArchitecture {
    # x86-only packages also run on x64; nothing known means x64.
    param([string[]]$Architectures)

    $known = @($Architectures | Where-Object { $_ })
    if ($known.Count -eq 0) { return "x64" }
    if ($known.Count -eq 1 -and $known[0] -eq "x86") { return "x86,x64" }
    return ($known -join ",")
}

function New-IconContent {
    param([Parameter(Mandatory)][string]$IconBase64)
    return @{ "@odata.type" = "microsoft.graph.mimeContent"; type = "image/png"; value = $IconBase64 }
}

function New-Win32AppBody {
    param(
        [Parameter(Mandatory)]$Package,
        [Parameter(Mandatory)]$Settings,
        [Parameter(Mandatory)][string]$SettingsToken,
        [Parameter(Mandatory)]$Session
    )

    $description = $Package.Description
    if (-not $description) { $description = $Package.Name }
    $publisher = $Package.Publisher
    if (-not $publisher) { $publisher = ($Package.Id -split "\.")[0] }
    $developer = $publisher
    if ($publisher -eq "Microsoft Corporation") { $developer = "Microsoft" }

    return @{
        "@odata.type"                  = $win32AppType
        displayName                    = $Package.Name
        displayVersion                 = $displayVersion
        description                    = $description
        publisher                      = $publisher
        developer                      = $developer
        owner                          = ""
        notes                          = New-AppTag -SettingsToken $SettingsToken -TemplateHash $Session.TemplateHash
        informationUrl                 = $Package.InformationUrl
        privacyInformationUrl          = $Package.PrivacyUrl
        isFeatured                     = $false
        applicableArchitectures        = "none"
        allowedArchitectures           = Get-AllowedArchitecture -Architectures $Package.Architectures
        allowAvailableUninstall        = $true
        fileName                       = $Session.Content.FileName
        setupFilePath                  = $Session.Content.SetupFile
        installCommandLine             = Get-AppCommandLine -Action "install" -Context $Settings.Context -SettingsToken $SettingsToken
        uninstallCommandLine           = Get-AppCommandLine -Action "uninstall" -Context $Settings.Context -SettingsToken $SettingsToken
        installExperience              = @{
            deviceRestartBehavior = "basedOnReturnCode"
            runAsAccount          = $Settings.Context
            maxRunTimeInMinutes   = $maxRunTimeMinutes
        }
        returnCodes                    = @(
            @{ returnCode = 0; type = "success" },
            @{ returnCode = 1; type = "failed" }
        )
        rules                          = @(Get-DetectionRule -TemplatesDirectory $Session.TemplatesDirectory -SettingsToken $SettingsToken)
        msiInformation                 = $null
        minimumSupportedWindowsRelease = $Session.Config.minimumWindowsRelease
        runAs32Bit                     = $false
    }
}

# ---------------------------[ Icon ]---------------------------

function Get-LocalIconBase64 {
    # icons/<name>.png: exact match on any candidate first, then the longest file name a
    # candidate starts with ("Microsoft Visual C++.png" serves every VCRedist).
    param([Parameter(Mandatory)][string]$IconsDirectory, [Parameter(Mandatory)][string[]]$Candidates)

    if (-not (Test-Path -Path $IconsDirectory)) { return $null }
    $iconFiles = @(Get-ChildItem -Path $IconsDirectory -Filter "*.png" -File)
    $names     = @($Candidates | Where-Object { $_ } | Select-Object -Unique)

    $iconFile = $iconFiles | Where-Object { $names -contains $_.BaseName } | Select-Object -First 1
    if ($null -eq $iconFile) {
        $iconFile = $iconFiles |
            Where-Object { $baseName = $_.BaseName; @($names | Where-Object { $_.StartsWith($baseName, [System.StringComparison]::OrdinalIgnoreCase) }).Count -gt 0 } |
            Sort-Object { $_.BaseName.Length } -Descending |
            Select-Object -First 1
    }
    if ($null -eq $iconFile) { return $null }
    Write-Log "$($names[0]): icon $($iconFile.Name) (icons folder)." -Tag "Get"
    return [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($iconFile.FullName))
}

function Get-AppIconContent {
    # A PNG in the icons folder always wins - nothing is downloaded then. Otherwise the
    # icon the app in Intune already has is kept; the catalog's icon is only for an app
    # without one. Returns the largeIcon value, or $null.
    param([Parameter(Mandatory)]$Package, [Parameter(Mandatory)]$Session, [string]$ExistingAppId)

    # File names cannot hold every character an app name can ("Foo: Bar" -> "Foo_ Bar.png").
    $invalidCharacters = "[" + [regex]::Escape(([System.IO.Path]::GetInvalidFileNameChars() -join "")) + ':*?"<>|]'
    $candidates = @($Package.Name, ($Package.Name -replace $invalidCharacters, "_"), $Package.Id)
    $iconBase64 = Get-LocalIconBase64 -IconsDirectory $Session.IconsDirectory -Candidates $candidates
    if ($iconBase64) { return (New-IconContent -IconBase64 $iconBase64) }

    if ($ExistingAppId) {
        $existing = Invoke-IntuneGraphRequest -Path "$mobileAppsPath/$($ExistingAppId)?`$select=id,largeIcon"
        if ($existing.largeIcon -and $existing.largeIcon.value) {
            Write-Log "$($Package.Name): icon kept from Intune." -Tag "Get"
            $iconType = [string]$existing.largeIcon.type
            if (-not $iconType) { $iconType = "image/png" }
            return @{ "@odata.type" = "microsoft.graph.mimeContent"; type = $iconType; value = [string]$existing.largeIcon.value }
        }
    }

    try {
        $catalogIcon = Get-WingetIconPng -Package $Package
        if ($null -ne $catalogIcon) {
            Write-Log "$($Package.Name): icon from the WinGet catalog." -Tag "Get"
            return (New-IconContent -IconBase64 ([Convert]::ToBase64String($catalogIcon)))
        }
    }
    catch {
        Write-Log "$($Package.Name): catalog icon not downloaded - $($_.Exception.Message)" -Tag "Warn"
    }
    Write-Log "$($Package.Name): no icon (none in icons/, no PNG in the catalog)." -Tag "Info"
    return $null
}

# ---------------------------[ Content upload ]---------------------------

function Wait-UploadState {
    # Polls the content file until it leaves $PendingState; returns the file resource.
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter(Mandatory)][string]$PendingState,
        [Parameter(Mandatory)][string]$SuccessState
    )

    $deadline = (Get-Date).AddSeconds($uploadStateTimeoutSeconds)
    while ($true) {
        $file = Invoke-IntuneGraphRequest -Path $FilePath
        if ($file.uploadState -eq $SuccessState) { return $file }
        if ($file.uploadState -ne $PendingState) { throw "Upload state '$($file.uploadState)', expected '$SuccessState'." }
        if ((Get-Date) -gt $deadline) { throw "Upload state still '$PendingState' after $uploadStateTimeoutSeconds seconds." }
        Start-Sleep -Seconds $pollIntervalSeconds
    }
}

function New-ContentVersion {
    # Intune answers 412 while an earlier revision of the app is still publishing.
    param([Parameter(Mandatory)][string]$VersionsPath)

    for ($attempt = 1; $attempt -le $contentVersionAttempts; $attempt++) {
        try {
            return (Invoke-IntuneGraphRequest -Method POST -Path $VersionsPath -Body @{}).id
        }
        catch {
            $isBusy = "$($_.Exception.Message)" -match "412|PreconditionFailed|Precondition Failed|ConditionNotMet"
            if (-not $isBusy -or $attempt -eq $contentVersionAttempts) { throw }
            Write-Log "Intune still publishing the previous revision - retry $attempt/$contentVersionAttempts in $contentVersionDelaySeconds s." -Tag "Info"
            Start-Sleep -Seconds $contentVersionDelaySeconds
        }
    }
}

function Send-BlobRequest {
    # PUT against the Azure storage URL; transient DNS / network errors are retried.
    param(
        [Parameter(Mandatory)][string]$Uri,
        [Parameter(Mandatory)]$Body,
        [Parameter(Mandatory)][string]$ContentType,
        [hashtable]$Headers = @{}
    )

    for ($attempt = 1; $attempt -le $blobUploadAttempts; $attempt++) {
        try {
            Invoke-WebRequest -Uri $Uri -Method Put -Headers $Headers -Body $Body -ContentType $ContentType -UseBasicParsing -ErrorAction Stop | Out-Null
            return
        }
        catch {
            # Azure names the offending header or parameter in the response body.
            $reason = "$($_.Exception.Message) $([string]$_.ErrorDetails.Message)".Trim()
            if ($attempt -eq $blobUploadAttempts) { throw "Storage upload failed: $reason" }
            Write-Log "Storage upload failed ($reason) - retry $attempt/$blobUploadAttempts." -Tag "Warn"
            Start-Sleep -Seconds $blobUploadDelaySeconds
        }
    }
}

function Send-AppContent {
    # Uploads the encrypted package as a new content version and commits it.
    # shortcut: one block, no SAS renewal - the package is a few scripts, never megabytes.
    param([Parameter(Mandatory)][string]$AppId, [Parameter(Mandatory)]$Content)

    $versionsPath = "$mobileAppsPath/$AppId/microsoft.graph.win32LobApp/contentVersions"
    $versionId    = New-ContentVersion -VersionsPath $versionsPath

    $fileBody = @{
        "@odata.type" = "#microsoft.graph.mobileAppContentFile"
        name          = $Content.FileName
        size          = $Content.UnencryptedSize
        sizeEncrypted = [long]$Content.EncryptedBytes.Length
        manifest      = $null
        isDependency  = $false
    }
    $file     = Invoke-IntuneGraphRequest -Method POST -Path "$versionsPath/$versionId/files" -Body $fileBody
    $filePath = "$versionsPath/$versionId/files/$($file.id)"
    $file     = Wait-UploadState -FilePath $filePath -PendingState "azureStorageUriRequestPending" -SuccessState "azureStorageUriRequestSuccess"

    $blockId = [Convert]::ToBase64String([System.Text.Encoding]::ASCII.GetBytes("0000"))
    Send-BlobRequest -Uri "$($file.azureStorageUri)&comp=block&blockid=$blockId" -Body $Content.EncryptedBytes -ContentType "application/octet-stream" -Headers @{ "x-ms-blob-type" = "BlockBlob" }
    $blockList = "<?xml version=`"1.0`" encoding=`"utf-8`"?><BlockList><Latest>$blockId</Latest></BlockList>"
    Send-BlobRequest -Uri "$($file.azureStorageUri)&comp=blocklist" -Body $blockList -ContentType "application/xml"

    $encryptionInfo = @{ "@odata.type" = "#microsoft.graph.fileEncryptionInfo" }
    foreach ($key in $Content.EncryptionInfo.Keys) { $encryptionInfo[$key] = $Content.EncryptionInfo[$key] }
    Invoke-IntuneGraphRequest -Method POST -Path "$filePath/commit" -Body @{ fileEncryptionInfo = $encryptionInfo } | Out-Null
    Wait-UploadState -FilePath $filePath -PendingState "commitFilePending" -SuccessState "commitFileSuccess" | Out-Null

    Invoke-IntuneGraphRequest -Method PATCH -Path "$mobileAppsPath/$AppId" -Body @{ "@odata.type" = $win32AppType; committedContentVersion = $versionId } | Out-Null
}

function Wait-AppPublished {
    # Later PATCHes (icon) are lost while Intune still processes the new content.
    param([Parameter(Mandatory)][string]$AppId, [Parameter(Mandatory)][string]$AppName)

    $deadline = (Get-Date).AddSeconds($publishTimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $app = Invoke-IntuneGraphRequest -Path "$mobileAppsPath/$($AppId)?`$select=id,publishingState"
        if ($app.publishingState -eq "published") { return }
        Start-Sleep -Seconds $pollIntervalSeconds
    }
    Write-Log "${AppName}: still not published after $publishTimeoutSeconds s - continuing." -Tag "Warn"
}

# ---------------------------[ Groups ]---------------------------

function Get-AssignmentGroupName {
    # config.json groupNameFormat, e.g. "Win - SW - {intent} - {app}" -> "Win - SW - RQ - 7-Zip".
    param(
        [Parameter(Mandatory)][ValidateSet("RQ", "AV")][string]$Intent,
        [Parameter(Mandatory)][string]$AppName,
        [Parameter(Mandatory)][string]$Format
    )
    return $Format.Replace("{intent}", $Intent).Replace("{app}", $AppName)
}

function Test-GroupBlacklisted {
    param([Parameter(Mandatory)][string]$AppName, [string[]]$Patterns)

    foreach ($pattern in $Patterns) {
        if ($AppName -like $pattern) { return $true }
    }
    return $false
}

function Resolve-AssignmentGroup {
    # Id of the Entra security group with that display name; created when missing.
    param([Parameter(Mandatory)][string]$GroupName, [Parameter(Mandatory)][string]$WingetAppId, [Parameter(Mandatory)][string]$Intent)

    $filter = [uri]::EscapeDataString("displayName eq '$($GroupName.Replace("'", "''"))'")
    $existing = @(Get-IntuneGraphCollection -Path "groups?`$filter=$filter&`$select=id,displayName") | Select-Object -First 1
    if ($null -ne $existing) {
        Write-Log "Group '$GroupName' exists." -Tag "Get"
        return $existing.id
    }

    # mailNickname: required even for security groups; letters, digits and "-" only.
    $mailNickname = ("win-sw-$Intent-$WingetAppId".ToLowerInvariant() -replace "[^a-z0-9-]", "-")
    if ($mailNickname.Length -gt $mailNicknameMaxLength) { $mailNickname = $mailNickname.Substring(0, $mailNicknameMaxLength) }
    $purpose = "offered in Company Portal"
    if ($Intent -eq "RQ") { $purpose = "installed" }
    $body = @{
        displayName     = $GroupName
        description     = "${toolName}: $WingetAppId. Members get the app $purpose."
        mailEnabled     = $false
        mailNickname    = $mailNickname
        securityEnabled = $true
    }
    Write-Log "Group '$GroupName' missing - creating..." -Tag "Run"
    $group = Invoke-IntuneGraphRequest -Method POST -Path "groups" -Body $body
    Write-Log "Group '$GroupName' created." -Tag "Ok"
    return $group.id
}

function Set-AppGroupAssignment {
    # RQ group = required (no toast), AV group = available in Company Portal.
    param([Parameter(Mandatory)][string]$AppId, [Parameter(Mandatory)]$Package, [Parameter(Mandatory)]$Session)

    $format     = $Session.Config.groupNameFormat
    $requiredId = Resolve-AssignmentGroup -GroupName (Get-AssignmentGroupName -Intent "RQ" -AppName $Package.Name -Format $format) -WingetAppId $Package.Id -Intent "RQ"
    $availableId = Resolve-AssignmentGroup -GroupName (Get-AssignmentGroupName -Intent "AV" -AppName $Package.Name -Format $format) -WingetAppId $Package.Id -Intent "AV"

    $assignments = @(
        @{
            "@odata.type" = "#microsoft.graph.mobileAppAssignment"
            intent        = "required"
            target        = @{ "@odata.type" = "#microsoft.graph.groupAssignmentTarget"; groupId = $requiredId }
            settings      = @{ "@odata.type" = "#microsoft.graph.win32LobAppAssignmentSettings"; notifications = "hideAll" }
        },
        @{
            "@odata.type" = "#microsoft.graph.mobileAppAssignment"
            intent        = "available"
            target        = @{ "@odata.type" = "#microsoft.graph.groupAssignmentTarget"; groupId = $availableId }
            settings      = @{ "@odata.type" = "#microsoft.graph.win32LobAppAssignmentSettings" }
        }
    )
    Invoke-IntuneGraphRequest -Method POST -Path "$mobileAppsPath/$AppId/assign" -Body @{ mobileAppAssignments = $assignments } | Out-Null
    Write-Log "$($Package.Name): assigned to its RQ and AV group." -Tag "Ok"
}

function Restore-AppAssignment {
    # An update never changes assignments. This proves it after every update, and puts
    # back what is gone should Intune ever drop one.
    param([Parameter(Mandatory)][string]$AppId, [Parameter(Mandatory)][string]$AppName, [object[]]$AssignmentsBefore = @())

    if ($AssignmentsBefore.Count -eq 0) { return }
    $assignmentIdsNow = @(Get-IntuneGraphCollection -Path "$mobileAppsPath/$AppId/assignments" | ForEach-Object { $_.id })
    $lostAssignments  = @($AssignmentsBefore | Where-Object { $assignmentIdsNow -notcontains $_.id })
    if ($lostAssignments.Count -eq 0) {
        Write-Log "${AppName}: $($AssignmentsBefore.Count) assignment(s) kept." -Tag "Get"
        return
    }

    Write-Log "${AppName}: $($lostAssignments.Count) of $($AssignmentsBefore.Count) assignment(s) gone after the update - restoring..." -Tag "Warn"
    $assignments = @($AssignmentsBefore | ForEach-Object {
            @{ "@odata.type" = "#microsoft.graph.mobileAppAssignment"; intent = $_.intent; target = $_.target; settings = $_.settings }
        })
    Invoke-IntuneGraphRequest -Method POST -Path "$mobileAppsPath/$AppId/assign" -Body @{ mobileAppAssignments = $assignments } | Out-Null
    Write-Log "${AppName}: assignments restored." -Tag "Ok"
}

# ---------------------------[ Dependencies ]---------------------------

function Set-AppDependency {
    # updateRelationships replaces the whole relationship set, so supersedence already on
    # the app is sent back with the dependencies.
    param([Parameter(Mandatory)][string]$AppId, [Parameter(Mandatory)][string[]]$DependencyAppIds)

    $relationships = New-Object System.Collections.Generic.List[object]
    $existing = Invoke-IntuneGraphRequest -Path "$mobileAppsPath/$AppId/relationships"
    foreach ($relationship in @($existing.value)) {
        if ($null -ne $relationship -and $relationship.'@odata.type' -eq "#microsoft.graph.mobileAppSupersedence") { $relationships.Add($relationship) }
    }
    foreach ($dependencyAppId in $DependencyAppIds) {
        $relationships.Add(@{
                "@odata.type"  = "#microsoft.graph.mobileAppDependency"
                targetId       = $dependencyAppId
                dependencyType = "autoInstall"
            })
    }
    Invoke-IntuneGraphRequest -Method POST -Path "$mobileAppsPath/$AppId/updateRelationships" -Body @{ relationships = $relationships.ToArray() } | Out-Null
}

function Publish-AppDependency {
    # Makes sure every WinGet dependency of $Package is an Intune app (system context, no
    # groups) and links them as auto-install dependencies. A dependency that cannot be
    # deployed is logged and left out - the app itself is already in Intune.
    param([Parameter(Mandatory)][string]$AppId, [Parameter(Mandatory)]$Package, [Parameter(Mandatory)]$Session)

    $dependencyAppIds = New-Object System.Collections.Generic.List[string]
    foreach ($dependencyId in $Package.Dependencies) {
        try {
            $managed = $Session.ManagedApps | Where-Object { $_.WingetAppId -eq $dependencyId } | Select-Object -First 1
            if ($null -ne $managed) {
                Write-Log "$($Package.Name): dependency $dependencyId is in Intune." -Tag "Get"
                $dependencyAppIds.Add($managed.Id)
                continue
            }
            Write-Log "$($Package.Name): dependency $dependencyId missing in Intune - deploying..." -Tag "Run"
            $result = Publish-WingetApp -WingetAppId $dependencyId -Session $Session
            $dependencyAppIds.Add($result.Id)
        }
        catch {
            Write-Log "$($Package.Name): dependency $dependencyId not deployed - $($_.Exception.Message)" -Tag "Error"
        }
    }
    if ($dependencyAppIds.Count -eq 0) { return }
    Set-AppDependency -AppId $AppId -DependencyAppIds $dependencyAppIds.ToArray()
    Write-Log "$($Package.Name): $($dependencyAppIds.Count) dependency app(s) linked." -Tag "Ok"
}

# ---------------------------[ Publish ]---------------------------

function New-DeploySession {
    # What every publish of one run shares: config, the package content (built once), the
    # catalog index and the tagged apps of the tenant.
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][object[]]$Index,
        [Parameter(Mandatory)]$Content,
        [Parameter(Mandatory)][string]$TemplatesDirectory,
        [Parameter(Mandatory)][string]$IconsDirectory
    )

    $templateHash = Get-TemplateHash -TemplatesDirectory $TemplatesDirectory
    $managedApps  = New-Object System.Collections.Generic.List[object]
    foreach ($managedApp in (Get-ManagedApp -TemplateHash $templateHash)) { $managedApps.Add($managedApp) }

    return [PSCustomObject]@{
        Config             = $Config
        Index              = $Index
        Content            = $Content
        TemplatesDirectory = $TemplatesDirectory
        IconsDirectory     = $IconsDirectory
        TemplateHash       = $templateHash
        ManagedApps        = $managedApps
    }
}

function Publish-WingetApp {
    # Creates the Intune app for $WingetAppId, or updates the one this toolkit already
    # uploaded (same WinGet id) in place - assignments are never touched on an update.
    # Returns Id, Name and IsNew.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$WingetAppId,
        [Parameter(Mandatory)]$Session,
        [ValidateSet("system", "user")][string]$Context = "system",
        [string]$Override = "",
        [string]$Custom = "",
        [switch]$CreateGroups
    )

    $package       = Get-WingetPackage -Index $Session.Index -Id $WingetAppId
    $settingsToken = New-AppSettingsToken -WingetAppId $package.Id -Context $Context -Override $Override -Custom $Custom
    $settings      = ConvertFrom-AppSettingsToken -Token $settingsToken
    $isUserOnly    = ($package.Scopes.Count -gt 0) -and ($package.Scopes -notcontains "machine")
    if ($Context -eq "system" -and $isUserOnly) {
        Write-Log "$($package.Name): the catalog lists per-user installers only - a system install may fail." -Tag "Warn"
    }

    $existing = $Session.ManagedApps | Where-Object { $_.WingetAppId -eq $package.Id } | Select-Object -First 1
    if ($null -ne $existing -and $existing.IsUnfinished) {
        # Intune accepts neither new content nor new properties for such an app, and it
        # cannot have assignments - so it is replaced, not updated.
        Write-Log "$($package.Name): the app in Intune has no content (an earlier upload never finished) - removing it and creating it again." -Tag "Warn"
        Invoke-IntuneGraphRequest -Method DELETE -Path "$mobileAppsPath/$($existing.Id)" | Out-Null
        [void]$Session.ManagedApps.Remove($existing)
        $existing = $null
    }
    $body     = New-Win32AppBody -Package $package -Settings $settings -SettingsToken $settingsToken -Session $Session
    $existingAppId = ""
    if ($null -ne $existing) { $existingAppId = $existing.Id }
    $iconContent = Get-AppIconContent -Package $package -Session $Session -ExistingAppId $existingAppId
    if ($iconContent) { $body["largeIcon"] = $iconContent }

    $isNew = ($null -eq $existing)
    if ($isNew) {
        Write-Log "$($package.Name) ($($package.Id)): creating the app..." -Tag "Run"
        $appId = (Invoke-IntuneGraphRequest -Method POST -Path $mobileAppsPath -Body $body).id
        try {
            Send-AppContent -AppId $appId -Content $Session.Content
        }
        catch {
            # An app without content can neither be assigned nor updated; do not leave it behind.
            Write-Log "$($package.Name): content upload failed - removing the app created a moment ago." -Tag "Warn"
            Invoke-IntuneGraphRequest -Method DELETE -Path "$mobileAppsPath/$appId" | Out-Null
            throw
        }
    }
    else {
        # Content first, properties once Intune has published it.
        Write-Log "$($package.Name) ($($package.Id)): updating the app in place..." -Tag "Run"
        if ($existing.IsLegacy) {
            Write-Log "$($package.Name): uploaded by the older toolkit - an installer override it had is not carried over (deploy with -Override to set one)." -Tag "Warn"
        }
        $appId = $existing.Id
        $assignmentsBefore = @(Get-IntuneGraphCollection -Path "$mobileAppsPath/$appId/assignments")
        Send-AppContent -AppId $appId -Content $Session.Content
        [void]$Session.ManagedApps.Remove($existing)
    }
    Wait-AppPublished -AppId $appId -AppName $package.Name

    if (-not $isNew) {
        Invoke-IntuneGraphRequest -Method PATCH -Path "$mobileAppsPath/$appId" -Body $body | Out-Null
        Restore-AppAssignment -AppId $appId -AppName $package.Name -AssignmentsBefore $assignmentsBefore
    }
    elseif ($iconContent) {
        # Intune drops the icon while it processes new content; set it again.
        Invoke-IntuneGraphRequest -Method PATCH -Path "$mobileAppsPath/$appId" -Body @{ "@odata.type" = $win32AppType; largeIcon = $iconContent } | Out-Null
    }
    $Session.ManagedApps.Add([PSCustomObject]@{
            Id = $appId; DisplayName = $package.Name; WingetAppId = $package.Id; Settings = $settings
            SettingsToken = $settingsToken; TemplateHash = $Session.TemplateHash; IsCurrent = $true; IsLegacy = $false; IsUnfinished = $false
        })

    if ($Session.Config.deployDependencies -and $package.Dependencies.Count -gt 0) {
        Publish-AppDependency -AppId $appId -Package $package -Session $Session
    }

    if ($CreateGroups -and $isNew) {
        if (Test-GroupBlacklisted -AppName $package.Name -Patterns $Session.Config.groupBlacklist) {
            Write-Log "$($package.Name): no groups (matches groupBlacklist in config.json)." -Tag "Info"
        }
        else {
            Set-AppGroupAssignment -AppId $appId -Package $package -Session $Session
        }
    }

    $verb = "updated"
    if ($isNew) { $verb = "created" }
    Write-Log "$($package.Name): $verb in Intune ($($settings.Context) context)." -Tag "Ok"
    return [PSCustomObject]@{ Id = $appId; Name = $package.Name; IsNew = $isNew }
}

# ---------------------------[ Scripts: platform script and remediation ]---------------------------
# Scripts this toolkit keeps in Intune. Recognised by display name; current when the
# SHA-256 in the description equals the local file(s).

$hashMarker = "sha256:"

# Daily, device time. Noon: most devices are switched on then.
$remediationSchedule = @{
    "@odata.type" = "#microsoft.graph.deviceHealthScriptDailySchedule"
    interval      = 1
    useUtc        = $false
    time          = "12:00:00.0000000"
}

function Get-ManagedScript {
    # The scripts of this toolkit. Name is the display name without its emoji (console
    # fonts and the source files are ASCII); FormerNames are adopted and renamed on deploy.
    param([Parameter(Mandatory)][string]$ToolkitRoot)

    $gearEmoji   = [string][char]0x2699 + [string][char]0xFE0F
    $puzzleEmoji = [char]::ConvertFromUtf32(0x1F9E9)
    $cycleEmoji  = [char]::ConvertFromUtf32(0x1F504)
    $pairFolder  = Join-Path $ToolkitRoot "remediations"
    return @(
        [PSCustomObject]@{
            Key          = "prerequisite"
            Kind         = "platform script"
            Name         = "Enable - WinGet for SYSTEM"
            DisplayName  = "$puzzleEmoji Enable - WinGet for SYSTEM"
            FormerNames  = @("Winget - System Context", "$gearEmoji Set - WinGet System Context")
            Description  = "Makes winget usable for the SYSTEM account."
            FilePaths    = @(Join-Path (Join-Path $ToolkitRoot "prerequisites") "Enable-WingetSystemContext.ps1")
            GraphPath    = "deviceManagement/deviceManagementScripts"
        },
        [PSCustomObject]@{
            Key          = "remediation"
            Kind         = "remediation"
            Name         = "Update - WinGet Apps"
            DisplayName  = "$cycleEmoji Update - WinGet Apps"
            FormerNames  = @()
            Description  = "Upgrades installed apps with winget."
            FilePaths    = @((Join-Path $pairFolder "detection.ps1"), (Join-Path $pairFolder "remediation.ps1"))
            GraphPath    = "deviceManagement/deviceHealthScripts"
        }
    )
}

function Get-FileSha256 {
    param([Parameter(Mandatory)][string]$Path)

    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try { $hashBytes = $sha256.ComputeHash([System.IO.File]::ReadAllBytes($Path)) } finally { $sha256.Dispose() }
    return (($hashBytes | ForEach-Object { $_.ToString("x2") }) -join "")
}

function Get-ManagedScriptHash {
    # One hash for the script; a pair is hashed file by file, shortened to fit the description.
    param([Parameter(Mandatory)]$Script)

    $fileHashes = @($Script.FilePaths | ForEach-Object { Get-FileSha256 -Path $_ })
    if ($fileHashes.Count -eq 1) { return $fileHashes[0] }
    return (($fileHashes | ForEach-Object { $_.Substring(0, 16) }) -join "-")
}

function Get-ManagedScriptState {
    # Id, State (missing / outdated / ok) and IsAssignedToAllDevices. Read-only.
    param([Parameter(Mandatory)]$Script)

    $knownNames = @($Script.DisplayName) + @($Script.FormerNames)
    $existing = @(Get-IntuneGraphCollection -Path "$($Script.GraphPath)?`$select=id,displayName,description") |
        Where-Object { $knownNames -contains $_.displayName } | Select-Object -First 1
    if ($null -eq $existing) {
        return [PSCustomObject]@{ Id = $null; State = "missing"; IsAssignedToAllDevices = $false }
    }

    $isCurrent = ($existing.displayName -eq $Script.DisplayName) -and ([string]$existing.description -like "*$hashMarker$(Get-ManagedScriptHash -Script $Script)*")
    $state = "outdated"
    if ($isCurrent) { $state = "ok" }
    $assignments = @(Get-IntuneGraphCollection -Path "$($Script.GraphPath)/$($existing.id)/assignments")
    $isAssigned  = @($assignments | Where-Object { $_.target.'@odata.type' -eq $allDevicesTarget["@odata.type"] }).Count -gt 0
    return [PSCustomObject]@{ Id = $existing.id; State = $state; IsAssignedToAllDevices = $isAssigned }
}

function ConvertTo-Base64File {
    param([Parameter(Mandatory)][string]$Path)
    return [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($Path))
}

function New-ManagedScriptBody {
    param([Parameter(Mandatory)]$Script)

    $body = @{
        displayName           = $Script.DisplayName
        description           = "$($Script.Description) Managed by $toolName - edits in the portal are overwritten. $hashMarker$(Get-ManagedScriptHash -Script $Script)"
        runAsAccount          = "system"
        enforceSignatureCheck = $false
        runAs32Bit            = $false
    }
    if ($Script.Kind -eq "remediation") {
        $body["@odata.type"]              = "#microsoft.graph.deviceHealthScript"
        $body["publisher"]                = $toolName
        $body["detectionScriptContent"]   = ConvertTo-Base64File -Path $Script.FilePaths[0]
        $body["remediationScriptContent"] = ConvertTo-Base64File -Path $Script.FilePaths[1]
        return $body
    }
    $body["@odata.type"]   = "#microsoft.graph.deviceManagementScript"
    $body["fileName"]      = Split-Path -Leaf $Script.FilePaths[0]
    $body["scriptContent"] = ConvertTo-Base64File -Path $Script.FilePaths[0]
    return $body
}

function New-AllDevicesAssignment {
    # Body of the assign action. It replaces the assignments the script has.
    param([Parameter(Mandatory)]$Script)

    if ($Script.Kind -eq "remediation") {
        return @{
            deviceHealthScriptAssignments = @(
                @{
                    "@odata.type"        = "#microsoft.graph.deviceHealthScriptAssignment"
                    target               = $allDevicesTarget
                    runRemediationScript = $true
                    runSchedule          = $remediationSchedule
                }
            )
        }
    }
    return @{
        deviceManagementScriptAssignments = @(
            @{ "@odata.type" = "#microsoft.graph.deviceManagementScriptAssignment"; target = $allDevicesTarget }
        )
    }
}

function Publish-ManagedScript {
    # Creates or updates the script in Intune. -AssignAllDevices also assigns it to All
    # devices; without it existing assignments are left alone. Returns the state afterwards.
    param([Parameter(Mandatory)]$Script, [switch]$AssignAllDevices)

    $current  = Get-ManagedScriptState -Script $Script
    $scriptId = $current.Id
    if ($current.State -eq "missing") {
        Write-Log "$($Script.Name): missing - creating the $($Script.Kind)..." -Tag "Run"
        $scriptId = (Invoke-IntuneGraphRequest -Method POST -Path $Script.GraphPath -Body (New-ManagedScriptBody -Script $Script)).id
    }
    elseif ($current.State -eq "outdated") {
        Write-Log "$($Script.Name): outdated - updating the $($Script.Kind)..." -Tag "Run"
        Invoke-IntuneGraphRequest -Method PATCH -Path "$($Script.GraphPath)/$scriptId" -Body (New-ManagedScriptBody -Script $Script) | Out-Null
    }
    else {
        Write-Log "$($Script.Name): up to date." -Tag "Ok"
    }

    if ($AssignAllDevices -and -not $current.IsAssignedToAllDevices) {
        Write-Log "$($Script.Name): assigning to All devices..." -Tag "Run"
        Invoke-IntuneGraphRequest -Method POST -Path "$($Script.GraphPath)/$scriptId/assign" -Body (New-AllDevicesAssignment -Script $Script) | Out-Null
        Write-Log "$($Script.Name): assigned to All devices." -Tag "Ok"
    }
    return (Get-ManagedScriptState -Script $Script)
}

Export-ModuleMember -Function New-AppSettingsToken, ConvertFrom-AppSettingsToken, Get-TemplateHash, Get-AppCommandLine, Get-AssignmentGroupName, `
    Get-ManagedApp, New-DeploySession, Publish-WingetApp, Get-ManagedScript, Get-ManagedScriptState, Publish-ManagedScript,
    New-ManagedScriptBody, New-AllDevicesAssignment, ConvertFrom-LegacyDetectionScript, Test-LegacyAppVersion
