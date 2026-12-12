#Requires -Version 5.1

# Microsoft Graph access for Intune: sign-in through the Microsoft.Graph.Authentication
# module (works on 5.1 and 7, every OS) and thin request helpers against the beta endpoint,
# which is where Intune's Win32 app and platform-script resources live.

$graphBaseUri = "https://graph.microsoft.com/beta"
$graphScopes  = @(
    "DeviceManagementApps.ReadWrite.All",            # Win32 apps
    "DeviceManagementConfiguration.ReadWrite.All",   # platform script and remediation
    "Group.ReadWrite.All"                            # Win - SW - RQ/AV - <app> groups
)
$authenticationModule = "Microsoft.Graph.Authentication"

function Connect-IntuneGraph {
    # Browser sign-in by default; -UseDeviceCode for hosts without a browser (SSH).
    param([string]$TenantId, [switch]$UseDeviceCode)

    if (-not (Get-Module -ListAvailable -Name $authenticationModule)) {
        throw "PowerShell module '$authenticationModule' is missing. Install it with: Install-Module $authenticationModule -Scope CurrentUser"
    }
    Import-Module $authenticationModule -ErrorAction Stop

    # User.Read on top: enough to read the tenant's name, and not required for anything else.
    $connectParameters = @{ Scopes = ($graphScopes + "User.Read"); NoWelcome = $true; ErrorAction = "Stop" }
    if ($TenantId) { $connectParameters["TenantId"] = $TenantId }
    if ($UseDeviceCode) { $connectParameters["UseDeviceAuthentication"] = $true }
    Connect-MgGraph @connectParameters | Out-Null

    return Get-IntuneConnection
}

function Get-IntuneConnection {
    # Account and tenant of the current Graph session, or $null when not signed in.
    if (-not (Get-Command -Name Get-MgContext -ErrorAction SilentlyContinue)) { return $null }
    $context = Get-MgContext
    if ($null -eq $context) { return $null }
    $missingScopes = @($graphScopes | Where-Object { @($context.Scopes) -notcontains $_ })
    return [PSCustomObject]@{ Account = $context.Account; TenantId = $context.TenantId; MissingScopes = $missingScopes }
}

function Get-IntuneTenantName {
    # Display name of the signed-in tenant; $null when it cannot be read (the id still shows).
    try {
        $organization = @((Invoke-IntuneGraphRequest -Path "organization?`$select=id,displayName").value) | Select-Object -First 1
        return $organization.displayName
    }
    catch {
        return $null
    }
}

function Disconnect-IntuneGraph {
    # Ends the Graph session of this process; the next request needs a new sign-in.
    if (Get-Command -Name Disconnect-MgGraph -ErrorAction SilentlyContinue) { Disconnect-MgGraph -ErrorAction SilentlyContinue | Out-Null }
}

function Invoke-IntuneGraphRequest {
    # $Path is relative to the beta endpoint ("deviceManagement/deviceShellScripts").
    param(
        [Parameter(Mandatory)][string]$Path,
        [ValidateSet("GET", "POST", "PATCH", "DELETE")][string]$Method = "GET",
        $Body
    )

    $request = @{
        Method      = $Method
        Uri         = "$graphBaseUri/$($Path.TrimStart('/'))"
        OutputType  = "PSObject"
        ErrorAction = "Stop"
    }
    if ($null -ne $Body) {
        # Non-ASCII (an emoji in a display name) as \uXXXX: valid JSON whatever encoding the request uses.
        $json = ($Body | ConvertTo-Json -Depth 10 -Compress)
        $request["Body"]        = [regex]::Replace($json, '[^\x00-\x7F]', { param($match) '\u{0:x4}' -f [int][char]$match.Value })
        $request["ContentType"] = "application/json"
    }
    try {
        return Invoke-MgGraphRequest @request
    }
    catch {
        throw "Graph $Method $Path failed: $(Get-GraphErrorText -ErrorRecord $_)"
    }
}

function Get-GraphErrorText {
    # HTTP status plus Graph's own reason (error.code / error.message from the response
    # body) - the status alone ("BadRequest") does not say what was wrong.
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $statusText = $ErrorRecord.Exception.Message
    $details    = [string]$ErrorRecord.ErrorDetails.Message
    # The SDK may put the whole HTTP response (request line, headers) before the JSON body.
    $jsonStart  = $details.IndexOf('{"error"')
    if ($jsonStart -lt 0) { return $statusText }
    try {
        $graphError = ($details.Substring($jsonStart) | ConvertFrom-Json).error
        return "$statusText | $($graphError.code): $($graphError.message)"
    }
    catch {
        return "$statusText | $($details.Substring($jsonStart))"
    }
}

function Get-IntuneGraphCollection {
    # Every item of a collection, following @odata.nextLink paging.
    param([Parameter(Mandatory)][string]$Path)

    $page = Invoke-IntuneGraphRequest -Path $Path
    while ($true) {
        foreach ($item in @($page.value)) { if ($null -ne $item) { $item } }
        $nextLink = $page.'@odata.nextLink'
        if (-not $nextLink) { return }
        try {
            $page = Invoke-MgGraphRequest -Method GET -Uri $nextLink -OutputType PSObject -ErrorAction Stop
        }
        catch {
            throw "Graph GET $nextLink failed: $(Get-GraphErrorText -ErrorRecord $_)"
        }
    }
}

Export-ModuleMember -Function Connect-IntuneGraph, Disconnect-IntuneGraph, Get-IntuneConnection, Get-IntuneTenantName, Invoke-IntuneGraphRequest, Get-IntuneGraphCollection
