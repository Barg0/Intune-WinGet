#Requires -Version 5.1

$httpNotFound = 404

# Invoke-WebRequest's progress bar repaints per chunk and slows big downloads (the WinGet
# catalog) by orders of magnitude, worst on 5.1. Module scope keeps it local.
$ProgressPreference = "SilentlyContinue"

function Enable-ModernTls {
    # Windows PowerShell 5.1 still offers TLS 1.0/1.1 by default, which Microsoft's CDN
    # refuses. PowerShell 7 already negotiates TLS 1.2+.
    $currentProtocols = [Net.ServicePointManager]::SecurityProtocol
    [Net.ServicePointManager]::SecurityProtocol = $currentProtocols -bor [Net.SecurityProtocolType]::Tls12
}

function Test-NotFoundError {
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    # 5.1 throws WebException, 7 throws HttpResponseException; both expose Response.StatusCode.
    $response = $ErrorRecord.Exception.Response
    if ($null -eq $response) { return $false }
    return ([int]$response.StatusCode -eq $httpNotFound)
}

function Get-WebBytes {
    # Returns the response body as bytes, or $null when the server answers 404.
    param([Parameter(Mandatory)][string]$Uri)

    try {
        $response = Invoke-WebRequest -Uri $Uri -UseBasicParsing -ErrorAction Stop
    }
    catch {
        if (Test-NotFoundError -ErrorRecord $_) { return $null }
        throw
    }
    return , $response.RawContentStream.ToArray()
}

function Get-WebText {
    # Decodes the raw bytes as UTF-8 ourselves: 5.1 falls back to ISO-8859-1 when the
    # server sends no charset, which garbles non-ASCII text. $null on 404.
    param([Parameter(Mandatory)][string]$Uri)

    $bytes = Get-WebBytes -Uri $Uri
    if ($null -eq $bytes) { return $null }
    return [System.Text.Encoding]::UTF8.GetString($bytes)
}

Export-ModuleMember -Function Enable-ModernTls, Get-WebBytes, Get-WebText
