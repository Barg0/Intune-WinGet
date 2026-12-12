#Requires -Version 5.1

# Writes a .intunewin without IntuneWinAppUtil.exe, so packaging works on Windows, macOS
# and Linux. The format, as Intune expects it:
#
#   <name>.intunewin                              zip
#     IntuneWinPackage/Contents/IntunePackage.intunewin   the encrypted payload
#     IntuneWinPackage/Metadata/Detection.xml             sizes, setup file, keys
#
#   encrypted payload = HMAC-SHA256 (32 bytes) + IV (16 bytes) + AES-256-CBC ciphertext
#     plaintext  zip of the source files
#     HMAC       over IV + ciphertext, keyed with the MAC key
#     FileDigest SHA-256 of the plaintext zip
#
# The packages built here hold a few scripts, so everything is done in memory.

Add-Type -AssemblyName System.IO.Compression

$encryptedFileName   = "IntunePackage.intunewin"
$profileIdentifier   = "ProfileVersion1"
$digestAlgorithm     = "SHA256"
$toolVersion         = "1.8.4.0"
$keySizeBytes        = 32
$macSizeBytes        = 32
$ivSizeBytes         = 16

function New-RandomBytes {
    param([Parameter(Mandatory)][int]$Count)

    $bytes = New-Object byte[] $Count
    $generator = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $generator.GetBytes($bytes) } finally { $generator.Dispose() }
    return , $bytes
}

function New-ZipBytes {
    # $Entries: ordered dictionary of entry name (forward slashes) -> byte[].
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Entries)

    $stream = New-Object System.IO.MemoryStream
    $archive = New-Object System.IO.Compression.ZipArchive($stream, [System.IO.Compression.ZipArchiveMode]::Create, $true)
    try {
        foreach ($entryName in $Entries.Keys) {
            $entryStream = $archive.CreateEntry($entryName).Open()
            try {
                [byte[]]$entryBytes = $Entries[$entryName]
                $entryStream.Write($entryBytes, 0, $entryBytes.Length)
            }
            finally { $entryStream.Dispose() }
        }
    }
    finally { $archive.Dispose() }

    $zipBytes = $stream.ToArray()
    $stream.Dispose()
    return , $zipBytes
}

function Protect-PackageContent {
    # Returns the encrypted payload and the fileEncryptionInfo Intune needs on commit.
    param([Parameter(Mandatory)][byte[]]$PlainBytes)

    $encryptionKey = New-RandomBytes -Count $keySizeBytes
    $macKey        = New-RandomBytes -Count $keySizeBytes
    $initializationVector = New-RandomBytes -Count $ivSizeBytes

    $aes = [System.Security.Cryptography.Aes]::Create()
    try {
        $aes.Mode    = [System.Security.Cryptography.CipherMode]::CBC
        $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
        $aes.Key     = $encryptionKey
        $aes.IV      = $initializationVector
        $encryptor   = $aes.CreateEncryptor()
        try { $cipherBytes = $encryptor.TransformFinalBlock($PlainBytes, 0, $PlainBytes.Length) }
        finally { $encryptor.Dispose() }
    }
    finally { $aes.Dispose() }

    [byte[]]$signedBytes = $initializationVector + $cipherBytes
    $hmac = New-Object System.Security.Cryptography.HMACSHA256 -ArgumentList (, $macKey)
    try { $mac = $hmac.ComputeHash($signedBytes) } finally { $hmac.Dispose() }

    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try { $fileDigest = $sha256.ComputeHash($PlainBytes) } finally { $sha256.Dispose() }

    [byte[]]$encryptedBytes = $mac + $signedBytes
    return [PSCustomObject]@{
        EncryptedBytes = $encryptedBytes
        EncryptionInfo = [ordered]@{
            encryptionKey        = [Convert]::ToBase64String($encryptionKey)
            macKey               = [Convert]::ToBase64String($macKey)
            initializationVector = [Convert]::ToBase64String($initializationVector)
            mac                  = [Convert]::ToBase64String($mac)
            profileIdentifier    = $profileIdentifier
            fileDigest           = [Convert]::ToBase64String($fileDigest)
            fileDigestAlgorithm  = $digestAlgorithm
        }
    }
}

function Get-DetectionXml {
    param(
        [Parameter(Mandatory)][string]$SetupFile,
        [Parameter(Mandatory)][long]$UnencryptedSize,
        [Parameter(Mandatory)][System.Collections.IDictionary]$EncryptionInfo
    )

    $escapedSetupFile = [System.Security.SecurityElement]::Escape($SetupFile)
    $lines = @(
        "<ApplicationInfo xmlns:xsd=`"http://www.w3.org/2001/XMLSchema`" xmlns:xsi=`"http://www.w3.org/2001/XMLSchema-instance`" ToolVersion=`"$toolVersion`">",
        "  <Name>$escapedSetupFile</Name>",
        "  <UnencryptedContentSize>$UnencryptedSize</UnencryptedContentSize>",
        "  <FileName>$encryptedFileName</FileName>",
        "  <SetupFile>$escapedSetupFile</SetupFile>",
        "  <EncryptionInfo>",
        "    <EncryptionKey>$($EncryptionInfo.encryptionKey)</EncryptionKey>",
        "    <MacKey>$($EncryptionInfo.macKey)</MacKey>",
        "    <InitializationVector>$($EncryptionInfo.initializationVector)</InitializationVector>",
        "    <Mac>$($EncryptionInfo.mac)</Mac>",
        "    <ProfileIdentifier>$($EncryptionInfo.profileIdentifier)</ProfileIdentifier>",
        "    <FileDigest>$($EncryptionInfo.fileDigest)</FileDigest>",
        "    <FileDigestAlgorithm>$($EncryptionInfo.fileDigestAlgorithm)</FileDigestAlgorithm>",
        "  </EncryptionInfo>",
        "</ApplicationInfo>"
    )
    return ($lines -join "`r`n")
}

function New-IntuneWinPackage {
    # Packs $SourceFiles (flat, by file name) into $OutputPath. Returns what the upload
    # needs: FileName, SetupFile, UnencryptedSize, EncryptedBytes, EncryptionInfo, Path.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string[]]$SourceFiles,
        [Parameter(Mandatory)][string]$SetupFile,
        [Parameter(Mandatory)][string]$OutputPath
    )

    $entries = [ordered]@{}
    foreach ($sourceFile in $SourceFiles) {
        $entries[(Split-Path -Leaf $sourceFile)] = [System.IO.File]::ReadAllBytes($sourceFile)
    }
    if (-not $entries.Contains($SetupFile)) { throw "Setup file '$SetupFile' is not among the source files." }

    $plainBytes   = New-ZipBytes -Entries $entries
    $protected    = Protect-PackageContent -PlainBytes $plainBytes
    $detectionXml = Get-DetectionXml -SetupFile $SetupFile -UnencryptedSize $plainBytes.Length -EncryptionInfo $protected.EncryptionInfo

    $packageBytes = New-ZipBytes -Entries ([ordered]@{
            "IntuneWinPackage/Contents/$encryptedFileName" = $protected.EncryptedBytes
            "IntuneWinPackage/Metadata/Detection.xml"      = [System.Text.Encoding]::UTF8.GetBytes($detectionXml)
        })
    $outputDirectory = Split-Path -Parent $OutputPath
    if (-not (Test-Path -Path $outputDirectory)) { New-Item -ItemType Directory -Path $outputDirectory -Force | Out-Null }
    [System.IO.File]::WriteAllBytes($OutputPath, $packageBytes)

    return [PSCustomObject]@{
        Path            = $OutputPath
        FileName        = $encryptedFileName
        SetupFile       = $SetupFile
        UnencryptedSize = [long]$plainBytes.Length
        EncryptedBytes  = $protected.EncryptedBytes
        EncryptionInfo  = $protected.EncryptionInfo
    }
}

Export-ModuleMember -Function New-IntuneWinPackage
