#Requires -Version 5.1
<#
.SYNOPSIS
    Deploys WinGet apps to Microsoft Intune as Win32 apps.

.DESCRIPTION
    Started from an interactive console it opens a menu: search the WinGet catalog, tick
    apps, set context and installer override per app, deploy them to Intune, update the
    apps this toolkit uploaded earlier, deploy the toolkit's scripts (the platform script
    "Enable - WinGet for SYSTEM" and the remediation "Update - WinGet Apps").

    Every app gets the same package (templates/install.ps1 + uninstall.ps1); the app itself
    is a parameter on the command line. Each uploaded app is tagged in its notes, so a
    change to the templates can be rolled out to every app with -Update - in place,
    assignments stay.

    Needs neither winget nor IntuneWinAppUtil.exe. Runs on Windows PowerShell 5.1 and
    PowerShell 7 (Windows, Linux, macOS). Requires the Microsoft.Graph.Authentication module.

.PARAMETER WingetId
    No menu. Deploys these WinGet package ids (exact ids, e.g. 7zip.7zip).

.PARAMETER Context
    With -WingetId: install as system (default) or user.

.PARAMETER Override
    With one -WingetId: replaces the installer's arguments (winget --override).

.PARAMETER Custom
    With one -WingetId: appended to the installer's silent arguments (winget --custom).

.PARAMETER NoGroups
    With -WingetId: no assignment groups, whatever config.json says.

.PARAMETER Update
    No menu. Updates every app in Intune that this toolkit uploaded and whose templates
    are older than the ones in templates/.

.PARAMETER DeployPrerequisite
    No menu. Creates or updates the platform script "Enable - WinGet for SYSTEM".

.PARAMETER DeployRemediation
    No menu. Creates or updates the remediation "Update - WinGet Apps" from
    remediations/detection.ps1 and remediations/remediation.ps1.

.PARAMETER AssignAllDevices
    With -DeployPrerequisite / -DeployRemediation: also assigns to All devices (the
    remediation daily at 12:00 device time). Replaces the assignments the script has.

.PARAMETER UseDeviceCode
    Sign in with a device code instead of the browser (hosts without a browser, SSH).

.PARAMETER ConfigPath
    Configuration. Defaults to config.json next to this script.

.EXAMPLE
    ./Start-IntuneWinGet.ps1
.EXAMPLE
    ./Start-IntuneWinGet.ps1 -WingetId 7zip.7zip, Notepad++.Notepad++
.EXAMPLE
    ./Start-IntuneWinGet.ps1 -WingetId TeamViewer.TeamViewer.Host -Override '/S /CUSTOMCONFIGID=abc123'
.EXAMPLE
    ./Start-IntuneWinGet.ps1 -Update
.EXAMPLE
    ./Start-IntuneWinGet.ps1 -DeployPrerequisite -AssignAllDevices
#>
[CmdletBinding()]
param (
    [string[]]$WingetId,
    [ValidateSet("system", "user")][string]$Context = "system",
    [string]$Override = "",
    [string]$Custom = "",
    [switch]$NoGroups,
    [switch]$Update,
    [switch]$DeployPrerequisite,
    [switch]$DeployRemediation,
    [switch]$AssignAllDevices,
    [switch]$UseDeviceCode,
    [string]$ConfigPath = (Join-Path $PSScriptRoot "config.json")
)

$ErrorActionPreference = "Stop"

$modulesDirectory = Join-Path $PSScriptRoot "pwsh"
foreach ($moduleName in @("Logging", "WebRequest", "WingetCatalog", "IntuneWinPackage", "IntuneGraph", "Win32Deploy", "ConsoleUi")) {
    Import-Module (Join-Path $modulesDirectory "$moduleName.psm1") -Force
}

$scriptName         = "Start-IntuneWinGet"
$menuToolkit        = "Intune-WinGet"
$templatesDirectory = Join-Path $PSScriptRoot "templates"
$iconsDirectory     = Join-Path $PSScriptRoot "icons"
$cacheDirectory     = Join-Path $PSScriptRoot "cache"
$packagePath        = Join-Path (Join-Path $PSScriptRoot "build") "IntuneWinGet.intunewin"
$managedScripts     = @(Get-ManagedScript -ToolkitRoot $PSScriptRoot)
$configBooleanNames = @("createAssignmentGroups", "deployDependencies")
$nameColumnWidth    = 38

Initialize-Log -LogFileDirectory (Join-Path $PSScriptRoot "logs") -LogFileName "$(Get-Date -Format 'yyyy-MM-dd').log"
Write-Log "==================== Start ====================" -Tag "Start"
Write-Log "$([Environment]::MachineName) | $([Environment]::UserName) | $scriptName" -Tag "Info"
Write-Log "PowerShell $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))" -Tag "Debug"

# ---------------------------[ Config ]---------------------------

function Get-ToolkitConfig {
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -Path $Path)) { throw "Config file not found: $Path" }
    $config = Get-Content -Path $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    # [bool]"false" is $true in PowerShell, so a quoted value would silently flip the setting.
    foreach ($settingName in $configBooleanNames) {
        if ($config.$settingName -isnot [bool]) { throw "'$settingName' in '$Path' must be true or false (unquoted)." }
    }
    if (-not $config.groupNameFormat -or -not ([string]$config.groupNameFormat).Contains("{app}") -or -not ([string]$config.groupNameFormat).Contains("{intent}")) {
        throw "'groupNameFormat' in '$Path' must contain {intent} and {app}."
    }
    return $config
}

# ---------------------------[ Session state ]---------------------------

# WinGet id -> app to deploy (Id, Name, Context, Override, Custom); survives across menu actions.
$script:selection = [ordered]@{}
$script:catalogIndex        = $null
$script:deploySession       = $null
$script:tenantText          = $null
# Script key (prerequisite / remediation) -> state in the tenant, once read.
$script:scriptStates        = @{}

function Get-TenantText {
    # "Name (id)" of the signed-in tenant, read once. A Graph session outlives the script
    # in the same PowerShell process, so this cannot hang on the sign-in of this run.
    $connection = Get-IntuneConnection
    if ($null -eq $connection) { return "not signed in" }
    if (-not $script:tenantText) {
        $script:tenantText = $connection.TenantId
        $tenantName = Get-IntuneTenantName
        if ($tenantName) { $script:tenantText = "$tenantName ($($connection.TenantId))" }
    }
    return $script:tenantText
}

function Connect-IntuneSession {
    # Signs in once per run, on first need. Returns $true when a Graph session exists.
    if ($null -ne (Get-IntuneConnection)) { return $true }
    try {
        Write-Log "Signing in to Microsoft Graph..." -Tag "Run"
        $connection = Connect-IntuneGraph -TenantId $config.tenantId -UseDeviceCode:$UseDeviceCode
        Write-Log "Signed in: $($connection.Account) | tenant $(Get-TenantText)" -Tag "Ok"
        return $true
    }
    catch {
        Write-Log "Sign-in failed: $($_.Exception.Message)" -Tag "Error"
        return $false
    }
}

function Get-CatalogIndex {
    if ($null -eq $script:catalogIndex) {
        Write-Log "Loading the WinGet catalog (4 MB download once a day, then cached)..." -Tag "Get"
        $script:catalogIndex = @(Get-WingetIndex -CacheDirectory $cacheDirectory)
        Write-Log "WinGet catalog: $($script:catalogIndex.Count) packages." -Tag "Ok"
    }
    return , $script:catalogIndex
}

function Get-DeploySession {
    # Signs in, builds the one package every app shares and reads the tagged apps of the
    # tenant - once per run. $null when any of that fails (logged).
    if ($null -ne $script:deploySession) { return $script:deploySession }
    if (-not (Connect-IntuneSession)) { return $null }
    try {
        $index   = Get-CatalogIndex
        $content = New-IntuneWinPackage -SourceFiles @((Join-Path $templatesDirectory "install.ps1"), (Join-Path $templatesDirectory "uninstall.ps1")) -SetupFile "install.ps1" -OutputPath $packagePath
        Write-Log "Package built: $packagePath" -Tag "Ok"
        $script:deploySession = New-DeploySession -Config $config -Index $index -Content $content -TemplatesDirectory $templatesDirectory -IconsDirectory $iconsDirectory
        $outdatedCount = @($script:deploySession.ManagedApps | Where-Object { -not $_.IsCurrent }).Count
        Write-Log "Apps in Intune uploaded by this toolkit: $($script:deploySession.ManagedApps.Count) ($outdatedCount outdated) | templates $($script:deploySession.TemplateHash)" -Tag "Get"
    }
    catch {
        Write-Log "Preparing the deployment failed: $($_.Exception.Message)" -Tag "Error"
    }
    return $script:deploySession
}

# ---------------------------[ Deploy ]---------------------------

function Invoke-AppDeployment {
    # Deploys every app (objects with Id, Context, Override, Custom); apps in $GroupIds get
    # their RQ / AV groups when they are new. Returns IsDeployed + Note.
    param([Parameter(Mandatory)][object[]]$Apps, [AllowEmptyCollection()][string[]]$GroupIds = @())

    $session = Get-DeploySession
    if ($null -eq $session) { return [PSCustomObject]@{ IsDeployed = $false; Note = "not deployed - see log" } }

    $failedIds = New-Object System.Collections.Generic.List[string]
    foreach ($app in $Apps) {
        Write-Host ""
        try {
            Publish-WingetApp -WingetAppId $app.Id -Session $session -Context $app.Context -Override $app.Override -Custom $app.Custom `
                -CreateGroups:($GroupIds -contains $app.Id) | Out-Null
        }
        catch {
            Write-Log "$($app.Id): deploy failed - $($_.Exception.Message)" -Tag "Error"
            $failedIds.Add($app.Id)
        }
    }

    $deployedCount = $Apps.Count - $failedIds.Count
    Write-Host ""
    if ($failedIds.Count -gt 0) {
        Write-Log "Deployed: $deployedCount | failed: $($failedIds -join ', ')" -Tag "Error"
        return [PSCustomObject]@{ IsDeployed = $false; Note = "deployed $deployedCount, failed $($failedIds.Count)" }
    }
    Write-Log "Deployed: $deployedCount app(s) to Intune." -Tag "Ok"
    return [PSCustomObject]@{ IsDeployed = $true; Note = "deployed $deployedCount app(s)" }
}

function ConvertTo-DeployApp {
    # A tagged tenant app -> the shape Invoke-AppDeployment takes, settings unchanged.
    param([Parameter(Mandatory)]$ManagedApp)

    return [PSCustomObject]@{
        Id       = $ManagedApp.WingetAppId
        Name     = $ManagedApp.DisplayName
        Context  = $ManagedApp.Settings.Context
        Override = $ManagedApp.Settings.Override
        Custom   = $ManagedApp.Settings.Custom
    }
}

function Invoke-OutdatedAppUpdate {
    # No menu: every tagged app whose templates are older than templates/.
    $session = Get-DeploySession
    if ($null -eq $session) { return [PSCustomObject]@{ IsDeployed = $false; Note = "not updated - see log" } }

    $outdatedApps = @($session.ManagedApps | Where-Object { -not $_.IsCurrent } | ForEach-Object { ConvertTo-DeployApp -ManagedApp $_ })
    if ($outdatedApps.Count -eq 0) {
        Write-Log "Update: every app in Intune already uses templates $($session.TemplateHash)." -Tag "Ok"
        return [PSCustomObject]@{ IsDeployed = $true; Note = "nothing to update" }
    }
    return (Invoke-AppDeployment -Apps $outdatedApps)
}

function Invoke-SignIn {
    # Returns a note for the menu status.
    if (Connect-IntuneSession) { return "signed in" }
    return "sign-in failed - see log"
}

function Invoke-SignOut {
    # Ends the Graph session. Returns a note for the menu status.
    $connection = Get-IntuneConnection
    Disconnect-IntuneGraph
    # What was read belongs to the tenant just left.
    $script:deploySession = $null
    $script:scriptStates  = @{}
    $script:tenantText    = $null
    Write-Log "Signed out: $($connection.Account)" -Tag "Ok"
    return "signed out"
}

function Invoke-SignInCheck {
    # Read-only: who is signed in, whether Graph answers, and whether every permission
    # the toolkit needs was granted. Returns a note for the menu status.
    $connection = Get-IntuneConnection
    if ($null -eq $connection) {
        Write-Log "Not signed in." -Tag "Warn"
        return "not signed in"
    }
    Write-Log "Signed in: $($connection.Account) | tenant $(Get-TenantText)" -Tag "Info"
    if ($connection.MissingScopes.Count -gt 0) {
        Write-Log "Permissions not granted: $($connection.MissingScopes -join ', ') - sign in again and consent." -Tag "Error"
        return "sign-in lacks permissions - see log"
    }
    try {
        Invoke-IntuneGraphRequest -Path "deviceManagement/deviceManagementScripts?`$select=id&`$top=1" | Out-Null
    }
    catch {
        Write-Log "Graph does not answer with this sign-in: $($_.Exception.Message)" -Tag "Error"
        return "sign-in not working - see log"
    }
    Write-Log "Sign-in works: Graph answers, all permissions granted." -Tag "Ok"
    return "sign-in ok"
}

function Invoke-ScriptCheck {
    # Read-only: state of every script in the tenant. Returns a note for the menu status.
    if (-not (Update-ScriptState)) { return "scripts not read - see log" }
    foreach ($managedScript in $managedScripts) {
        $stateTag = "Warn"
        if ($script:scriptStates[$managedScript.Key].State -eq "ok") { $stateTag = "Ok" }
        Write-Log "$($managedScript.Name) ($($managedScript.Kind)): $(Get-ScriptStateText -Key $managedScript.Key)" -Tag $stateTag
    }
    return "scripts checked"
}

function Get-ScriptStateText {
    # "up to date, assigned to All devices"; "not checked" before the tenant was read.
    param([Parameter(Mandatory)][string]$Key)

    $state = $script:scriptStates[$Key]
    if ($null -eq $state) { return "not checked" }
    if ($state.State -eq "missing") { return "not in the tenant" }

    $stateText = "outdated"
    if ($state.State -eq "ok") { $stateText = "up to date" }
    $assignmentText = "not assigned to All devices"
    if ($state.IsAssignedToAllDevices) { $assignmentText = "assigned to All devices" }
    return "$stateText, $assignmentText"
}

function Update-ScriptState {
    # Reads the state of every script from the tenant. $false when that fails (logged).
    if (-not (Connect-IntuneSession)) { return $false }
    try {
        foreach ($managedScript in $managedScripts) {
            $script:scriptStates[$managedScript.Key] = Get-ManagedScriptState -Script $managedScript
        }
        return $true
    }
    catch {
        Write-Log "Scripts not read from Intune: $($_.Exception.Message)" -Tag "Error"
        return $false
    }
}

function Invoke-ScriptDeployment {
    # Returns IsDeployed + Note.
    param([Parameter(Mandatory)][string]$Key, [switch]$AssignAllDevices)

    $managedScript = $managedScripts | Where-Object { $_.Key -eq $Key }
    if (-not (Connect-IntuneSession)) { return [PSCustomObject]@{ IsDeployed = $false; Note = "sign-in failed - see log" } }
    try {
        $script:scriptStates[$Key] = Publish-ManagedScript -Script $managedScript -AssignAllDevices:$AssignAllDevices
        return [PSCustomObject]@{ IsDeployed = $true; Note = "$($managedScript.Name): $(Get-ScriptStateText -Key $Key)" }
    }
    catch {
        Write-Log "$($managedScript.Name): deployment failed - $($_.Exception.Message)" -Tag "Error"
        return [PSCustomObject]@{ IsDeployed = $false; Note = "$($managedScript.Name): deployment failed - see log" }
    }
}

# ---------------------------[ Interactive menu ]---------------------------

function Get-MenuStatus {
    param([string]$Note)

    $selectedText = "none"
    if ($script:selection.Count -gt 0) { $selectedText = (@($script:selection.Values | ForEach-Object { $_.Name }) -join ", ") }
    $intuneText = "not signed in"
    $connection = Get-IntuneConnection
    if ($null -ne $connection) { $intuneText = "$($connection.Account)" }
    $tenantText = Get-TenantText
    $appsText = "not read"
    if ($null -ne $script:deploySession) {
        $outdatedCount = @($script:deploySession.ManagedApps | Where-Object { -not $_.IsCurrent }).Count
        $appsText = "$($script:deploySession.ManagedApps.Count) by this toolkit, $outdatedCount outdated"
    }
    $status = [ordered]@{
        selected = $selectedText
        intune   = $intuneText
        tenant   = $tenantText
        apps     = $appsText
    }
    if ($Note) { $status["note"] = $Note }
    return $status
}

function Wait-MenuReturn {
    # Keeps the log lines of an action on screen until the user is done reading them.
    Write-Host ""
    [void](Read-BladeText -Prompt "Enter = back to the menu")
}

function New-MenuSection {
    # A heading row for Show-Menu (empty Label = blank line); never selectable.
    param([AllowEmptyString()][string]$Label)
    return [PSCustomObject]@{ Id = ""; Label = $Label; Separator = $true }
}

function Get-NameLabel {
    # Display name as a fixed-width menu column; long names are cut so the details line up.
    param([Parameter(Mandatory)][string]$Name)

    if ($Name.Length -gt $nameColumnWidth) { return $Name.Substring(0, $nameColumnWidth - 3) + "..." }
    return $Name.PadRight($nameColumnWidth)
}

function Get-AppSettingText {
    param([Parameter(Mandatory)]$App)

    $parts = @($App.Context)
    if ($App.Override) { $parts += "override: $($App.Override)" }
    if ($App.Custom)   { $parts += "custom: $($App.Custom)" }
    return ($parts -join " | ")
}

function Invoke-PackageSearch {
    # One search round: query, result list, ticks. Returns a note for the status line.
    Show-MenuHeader -Toolkit $menuToolkit -Title "Search WinGet" -StatusLines (Get-MenuStatus)
    $query = Read-BladeText -Prompt "Search WinGet (app name)" -AllowBack
    if ([string]::IsNullOrWhiteSpace($query) -or (Test-MenuBack $query)) { return "" }

    try {
        $index = Get-CatalogIndex
    }
    catch {
        Write-Log "WinGet catalog download failed: $($_.Exception.Message)" -Tag "Error"
        return "catalog download failed - see log"
    }

    $results = @(Find-WingetPackage -Index $index -Query $query)
    if ($results.Count -eq 0) { return "nothing matches '$query'" }

    $tenantIds = @()
    if ($null -ne $script:deploySession) { $tenantIds = @($script:deploySession.ManagedApps | ForEach-Object { $_.WingetAppId }) }
    $items = foreach ($result in $results) {
        $detail = "$($result.Id)  $($result.Version)"
        if ($tenantIds -contains $result.Id) { $detail = "[in Intune] $detail" }
        [PSCustomObject]@{ Id = $result.Id; Label = (Get-NameLabel -Name $result.Name); Detail = $detail; Selected = $script:selection.Contains($result.Id) }
    }
    $chosenIds = Show-MultiSelectMenu -Toolkit $menuToolkit -Title "Search results" -Items @($items) -StatusLines (Get-MenuStatus) `
        -Heading "$($results.Count) packages match '$query'" -HeadingHint "Tick the apps to deploy. Context and override are set under 'Review selection'." -AllowEmpty -AllowBack
    if ($null -eq $chosenIds -or (Test-MenuBack $chosenIds)) { return "" }

    foreach ($result in $results) {
        $isChosen = $chosenIds -contains $result.Id
        if ($isChosen -and -not $script:selection.Contains($result.Id)) {
            $script:selection[$result.Id] = [PSCustomObject]@{ Id = $result.Id; Name = $result.Name; Context = "system"; Override = ""; Custom = "" }
        }
        if (-not $isChosen) { $script:selection.Remove($result.Id) }
    }
    return "selection updated from '$query'"
}

function Edit-SelectedApp {
    # Settings blade of one selected app; returns when the user goes back.
    param([Parameter(Mandatory)]$App)

    while ($true) {
        $otherContext = "user"
        if ($App.Context -eq "user") { $otherContext = "system" }
        $items = @(
            [PSCustomObject]@{ Id = "context";  Label = "Context: $($App.Context)"; Detail = "Enter switches to $otherContext" },
            [PSCustomObject]@{ Id = "override"; Label = "Override: $($App.Override)"; Detail = "replaces the installer's arguments (winget --override)" },
            [PSCustomObject]@{ Id = "custom";   Label = "Custom: $($App.Custom)"; Detail = "appended to the silent arguments (winget --custom)" },
            [PSCustomObject]@{ Id = "remove";   Label = "Remove from selection" }
        )
        $choice = Show-Menu -Toolkit $menuToolkit -Title "App settings" -Items $items -StatusLines (Get-MenuStatus) `
            -Heading "$($App.Name) ($($App.Id))" -HeadingHint "An empty answer clears override / custom." -AllowBack
        switch ($choice) {
            "context"  { $App.Context = $otherContext }
            "override" {
                $answer = Read-BladeText -Prompt "Override (e.g. /S /CUSTOMCONFIGID=abc)"
                if ($null -ne $answer) { $App.Override = $answer.Trim() }
            }
            "custom"   {
                $answer = Read-BladeText -Prompt "Custom arguments"
                if ($null -ne $answer) { $App.Custom = $answer.Trim() }
            }
            "remove"   { $script:selection.Remove($App.Id); return }
            default    { return }
        }
    }
}

function Edit-Selection {
    while ($script:selection.Count -gt 0) {
        $items = foreach ($app in $script:selection.Values) {
            [PSCustomObject]@{ Id = $app.Id; Label = (Get-NameLabel -Name $app.Name); Detail = "$($app.Id) | $(Get-AppSettingText -App $app)" }
        }
        $choice = Show-Menu -Toolkit $menuToolkit -Title "Review selection" -Items @($items) -StatusLines (Get-MenuStatus) `
            -Heading "Selected apps" -HeadingHint "Enter opens an app: context, override, custom, remove." -AllowBack
        if ($null -eq $choice -or (Test-MenuBack $choice)) { return "selection reviewed" }
        Edit-SelectedApp -App $script:selection[$choice]
    }
    return "selection is empty"
}

function Select-GroupId {
    # Tick list of the apps about to be deployed: ticked = RQ / AV groups created (when
    # missing) and assigned. Returns the ticked ids (possibly none), or $null for back.
    $items = foreach ($app in $script:selection.Values) {
        $detail = (Get-AssignmentGroupName -Intent "RQ" -AppName $app.Name -Format $config.groupNameFormat) + " / AV"
        [PSCustomObject]@{ Id = $app.Id; Label = (Get-NameLabel -Name $app.Name); Detail = $detail; Selected = [bool]$config.createAssignmentGroups }
    }
    $groupIds = Show-MultiSelectMenu -Toolkit $menuToolkit -Title "Deploy" -Items @($items) -StatusLines (Get-MenuStatus) `
        -Heading "Create assignment groups?" -HeadingHint "Ticked: groups created (if missing) and assigned. Apps already in Intune are updated, their assignments stay." -AllowEmpty -AllowBack
    if ($null -eq $groupIds -or (Test-MenuBack $groupIds)) { return $null }
    return , @($groupIds)
}

function Invoke-SelectionDeployment {
    $groupIds = Select-GroupId
    if ($null -eq $groupIds) { return "deploy cancelled" }

    $result = Invoke-AppDeployment -Apps @($script:selection.Values) -GroupIds $groupIds
    if ($result.IsDeployed) { $script:selection.Clear() }
    Wait-MenuReturn
    return $result.Note
}

function Invoke-TenantAppUpdate {
    # Tick list of the tagged apps in the tenant, outdated ones pre-ticked.
    $session = Get-DeploySession
    if ($null -eq $session) { Wait-MenuReturn; return "tenant not read - see log" }
    if ($session.ManagedApps.Count -eq 0) { return "no app in Intune was uploaded by this toolkit" }

    $managedApps = @($session.ManagedApps | Sort-Object DisplayName)
    $items = foreach ($managedApp in $managedApps) {
        $stateText = "current"
        if (-not $managedApp.IsCurrent) { $stateText = "outdated (templates $($managedApp.TemplateHash))" }
        if ($managedApp.IsLegacy) { $stateText = "older toolkit version" }
        [PSCustomObject]@{
            Id       = $managedApp.WingetAppId
            Label    = Get-NameLabel -Name $managedApp.DisplayName
            Detail   = "$stateText | $($managedApp.WingetAppId) | $(Get-AppSettingText -App (ConvertTo-DeployApp -ManagedApp $managedApp))"
            Selected = -not $managedApp.IsCurrent
        }
    }
    $chosenIds = Show-MultiSelectMenu -Toolkit $menuToolkit -Title "Update apps" -Items @($items) -StatusLines (Get-MenuStatus) `
        -Heading "Apps in Intune uploaded by this toolkit (templates now: $($session.TemplateHash))" `
        -HeadingHint "Ticked apps get the current templates, in place - settings, assignments and icon stay. 'older toolkit version': an override is not carried over." -AllowEmpty -AllowBack
    if ($null -eq $chosenIds -or (Test-MenuBack $chosenIds) -or $chosenIds.Count -eq 0) { return "update cancelled" }

    $apps = @($managedApps | Where-Object { $chosenIds -contains $_.WingetAppId } | ForEach-Object { ConvertTo-DeployApp -ManagedApp $_ })
    $result = Invoke-AppDeployment -Apps $apps
    Wait-MenuReturn
    return $result.Note
}

function Show-ScriptMenu {
    # Actions for one script, with its state in the tenant. Returns a note for the main menu.
    param([Parameter(Mandatory)]$ManagedScript)

    if (-not (Update-ScriptState)) {
        Wait-MenuReturn
        return "scripts not read - see log"
    }
    $statusLines = [ordered]@{
        script = $ManagedScript.Name
        kind   = $ManagedScript.Kind
        intune = Get-ScriptStateText -Key $ManagedScript.Key
    }
    $menuItems = @(
        [PSCustomObject]@{ Id = "deploy"; Label = "Deploy (assignments untouched)" },
        [PSCustomObject]@{ Id = "assign"; Label = "Deploy and assign to All devices" },
        (New-MenuSection -Label ""),
        [PSCustomObject]@{ Id = "back"; Label = "Back" }
    )
    $choice = Show-Menu -Toolkit $menuToolkit -Title "Scripts" -Items $menuItems -StatusLines $statusLines -Heading $ManagedScript.Name `
        -HeadingHint "Deploy creates the $($ManagedScript.Kind) in Intune or updates it from the local file."
    if (@("deploy", "assign") -notcontains $choice) { return "" }

    $result = Invoke-ScriptDeployment -Key $ManagedScript.Key -AssignAllDevices:($choice -eq "assign")
    Wait-MenuReturn
    return $result.Note
}

function Start-MainMenu {
    # Menu loop; returns when the user leaves.
    $note = ""
    while ($true) {
        $menuItems = @(
            (New-MenuSection -Label "Apps"),
            [PSCustomObject]@{ Id = "search"; Label = "Search WinGet and select apps" }
        )
        if ($script:selection.Count -gt 0) {
            $menuItems += [PSCustomObject]@{ Id = "edit"; Label = "Review selection - context, override ($($script:selection.Count))" }
            $menuItems += [PSCustomObject]@{ Id = "deploy"; Label = "Deploy selected apps to Intune ($($script:selection.Count))" }
        }
        $menuItems += New-MenuSection -Label ""
        $menuItems += New-MenuSection -Label "Intune"
        $menuItems += [PSCustomObject]@{ Id = "update"; Label = "Update apps already in Intune (new templates)" }
        $menuItems += New-MenuSection -Label ""
        $menuItems += New-MenuSection -Label "Scripts"
        $menuItems += [PSCustomObject]@{ Id = "check-scripts"; Label = "Check scripts in Intune (read-only)" }
        foreach ($managedScript in $managedScripts) {
            $menuItems += [PSCustomObject]@{ Id = "script:$($managedScript.Key)"; Label = (Get-NameLabel -Name $managedScript.Name); Detail = (Get-ScriptStateText -Key $managedScript.Key) }
        }
        $menuItems += New-MenuSection -Label ""
        $menuItems += New-MenuSection -Label "Tenant"
        if ($null -eq (Get-IntuneConnection)) { $menuItems += [PSCustomObject]@{ Id = "sign-in"; Label = "Sign in" } }
        else { $menuItems += [PSCustomObject]@{ Id = "sign-out"; Label = "Sign out" } }
        $menuItems += [PSCustomObject]@{ Id = "check-sign-in"; Label = "Check sign-in (read-only)" }
        $menuItems += New-MenuSection -Label ""
        $menuItems += [PSCustomObject]@{ Id = "exit"; Label = "Exit" }

        $choice = Show-Menu -Toolkit $menuToolkit -Title "Main" -Items $menuItems -StatusLines (Get-MenuStatus -Note $note) -Heading "What do you want to do?"
        switch ($choice) {
            "search"              { $note = Invoke-PackageSearch }
            "edit"                { $note = Edit-Selection }
            "deploy"              { $note = Invoke-SelectionDeployment }
            "update"              { $note = Invoke-TenantAppUpdate }
            "sign-in"             { $note = Invoke-SignIn; Wait-MenuReturn }
            "sign-out"            { $note = Invoke-SignOut; Wait-MenuReturn }
            "check-sign-in"       { $note = Invoke-SignInCheck; Wait-MenuReturn }
            "check-scripts"       { $note = Invoke-ScriptCheck; Wait-MenuReturn }
            { $_ -like "script:*" } {
                $scriptKey = $choice.Substring("script:".Length)
                $note = Show-ScriptMenu -ManagedScript ($managedScripts | Where-Object { $_.Key -eq $scriptKey })
            }
            default               { return }
        }
    }
}

# ---------------------------[ Main ]---------------------------

try {
    $config = Get-ToolkitConfig -Path $ConfigPath
}
catch {
    Write-Log "Config unreadable: $($_.Exception.Message)" -Tag "Error"
    Complete-Script -ExitCode 1
}

Enable-ModernTls

$wingetIds    = @($WingetId | Where-Object { $_ })
$isUnattended = ($wingetIds.Count -gt 0) -or $Update -or $DeployPrerequisite -or $DeployRemediation

if (-not $isUnattended) {
    if (-not (Test-InteractiveConsole)) {
        Write-Log "No interactive console and nothing to do: pass -WingetId, -Update, -DeployPrerequisite or -DeployRemediation." -Tag "Error"
        Complete-Script -ExitCode 1
    }
    Start-MainMenu
    Write-Log "Menu closed." -Tag "Info"
    Complete-Script -ExitCode 0
}

if ($wingetIds.Count -gt 1 -and ($Override -or $Custom)) {
    Write-Log "-Override and -Custom belong to one app: pass a single -WingetId with them." -Tag "Error"
    Complete-Script -ExitCode 1
}

$results = New-Object System.Collections.Generic.List[object]
if ($DeployPrerequisite) {
    $results.Add((Invoke-ScriptDeployment -Key "prerequisite" -AssignAllDevices:$AssignAllDevices))
}
if ($DeployRemediation) {
    $results.Add((Invoke-ScriptDeployment -Key "remediation" -AssignAllDevices:$AssignAllDevices))
}
if ($wingetIds.Count -gt 0) {
    $apps = @($wingetIds | ForEach-Object { [PSCustomObject]@{ Id = $_; Context = $Context; Override = $Override; Custom = $Custom } })
    $groupIds = @()
    if ($config.createAssignmentGroups -and -not $NoGroups) { $groupIds = $wingetIds }
    $results.Add((Invoke-AppDeployment -Apps $apps -GroupIds $groupIds))
}
if ($Update) {
    $results.Add((Invoke-OutdatedAppUpdate))
}

foreach ($result in $results) {
    $resultTag = "Error"
    if ($result.IsDeployed) { $resultTag = "Ok" }
    Write-Log "Result: $($result.Note)" -Tag $resultTag
}
if (@($results | Where-Object { -not $_.IsDeployed }).Count -gt 0) {
    Complete-Script -ExitCode 1
}
Complete-Script -ExitCode 0
