#Requires -Version 5.1

# WinGet's community catalog, read without winget - so search and package details work on
# Windows, macOS and Linux, always in English. Microsoft publishes the catalog on its CDN,
# the same files winget itself fetches:
#
#   cache/source2.msix                               zip; Public/index.db is SQLite, one row
#                                                    per package (id, name, moniker, latest
#                                                    version, hash)
#   cache/packages/<id>/<hash8>/versionData.mszyml   MSZIP-compressed YAML: every version and
#                                                    the path of its manifest
#   cache/<manifest path>                            the merged manifest, plain YAML
#
# PowerShell has no SQLite, so Read-SqliteTable below walks the one table that is needed.
# The parsed index is cached as tab-separated text (Windows PowerShell 5.1 cannot parse a
# JSON document of that size) and fetched again when it is a day old.

Import-Module (Join-Path $PSScriptRoot 'WebRequest.psm1')
Add-Type -AssemblyName System.IO.Compression

$catalogBaseUri      = "https://cdn.winget.microsoft.com/cache"
$indexEntryName      = "Public/index.db"
$indexCacheFileName  = "winget-index.tsv"
$indexMaxAgeHours    = 24
$searchResultLimit   = 40
$minimumQueryLength  = 2
$intuneArchitectures = @("x86", "x64", "arm64")

# ---------------------------[ SQLite table reader ]---------------------------
# Only what a read of one rowid table needs: table b-tree pages (interior 0x05, leaf 0x0D),
# varints, records, overflow chains. https://www.sqlite.org/fileformat2.html

$sqliteHeaderSize      = 100
$sqliteInteriorTable   = 5
$sqliteLeafTable       = 13
$sqliteMasterRootPage  = 1

function Read-SqliteVarint {
    # Returns value and the offset after it.
    param([byte[]]$Bytes, [int]$Offset)

    [long]$value = 0
    for ($byteIndex = 0; $byteIndex -lt 8; $byteIndex++) {
        $current = $Bytes[$Offset + $byteIndex]
        $value = ($value -shl 7) -bor ($current -band 0x7F)
        if ($current -lt 0x80) { return @($value, ($Offset + $byteIndex + 1)) }
    }
    # The ninth byte contributes all eight bits.
    $value = ($value -shl 8) -bor $Bytes[$Offset + 8]
    return @($value, ($Offset + 9))
}

function Read-BigEndianInteger {
    param([byte[]]$Bytes, [int]$Offset, [int]$Length)

    [long]$value = 0
    for ($byteIndex = 0; $byteIndex -lt $Length; $byteIndex++) {
        $value = ($value -shl 8) -bor $Bytes[$Offset + $byteIndex]
    }
    $isNegative = ($Length -lt 8) -and ($Bytes[$Offset] -ge 0x80)
    if ($isNegative) { $value -= ([long]1 -shl (8 * $Length)) }
    return $value
}

function ConvertFrom-SqliteRecord {
    # One record (row payload) -> its column values.
    param([byte[]]$Bytes, [int]$Offset)

    $headerSize, $cursor = Read-SqliteVarint -Bytes $Bytes -Offset $Offset
    $headerEnd  = $Offset + $headerSize
    $bodyCursor = $headerEnd
    $values = New-Object System.Collections.Generic.List[object]

    while ($cursor -lt $headerEnd) {
        $first = $Bytes[$cursor]
        if ($first -lt 0x80) { $serialType = [long]$first; $cursor++ }
        else { $serialType, $cursor = Read-SqliteVarint -Bytes $Bytes -Offset $cursor }

        if ($serialType -ge 13 -and ($serialType % 2) -eq 1) {
            $length = [int](($serialType - 13) / 2)
            $values.Add([System.Text.Encoding]::UTF8.GetString($Bytes, $bodyCursor, $length))
            $bodyCursor += $length
        }
        elseif ($serialType -ge 12) {
            $length = [int](($serialType - 12) / 2)
            $blob = New-Object byte[] $length
            [Array]::Copy($Bytes, $bodyCursor, $blob, 0, $length)
            $values.Add($blob)
            $bodyCursor += $length
        }
        elseif ($serialType -eq 0) { $values.Add($null) }
        elseif ($serialType -eq 8) { $values.Add([long]0) }
        elseif ($serialType -eq 9) { $values.Add([long]1) }
        elseif ($serialType -eq 7) {
            # Floats are not used by the catalog; skipped, not decoded.
            $values.Add($null)
            $bodyCursor += 8
        }
        else {
            $length = @(0, 1, 2, 3, 4, 6, 8)[$serialType]
            $values.Add((Read-BigEndianInteger -Bytes $Bytes -Offset $bodyCursor -Length $length))
            $bodyCursor += $length
        }
    }
    return , $values.ToArray()
}

function Get-SqlitePayload {
    # A leaf cell's payload. Returns the array to decode from and the offset in it: the
    # database itself when the payload is local, a copy when it spills into overflow pages.
    param([byte[]]$Database, [int]$Offset, [long]$PayloadSize, [int]$PageSize, [int]$UsableSize)

    $maxLocal = $UsableSize - 35
    if ($PayloadSize -le $maxLocal) { return @($Database, $Offset) }

    $minLocal  = [int][Math]::Floor((($UsableSize - 12) * 32) / 255) - 23
    $localSize = $minLocal + (($PayloadSize - $minLocal) % ($UsableSize - 4))
    if ($localSize -gt $maxLocal) { $localSize = $minLocal }

    $payload = New-Object byte[] $PayloadSize
    [Array]::Copy($Database, $Offset, $payload, 0, $localSize)
    $written      = [int]$localSize
    $overflowPage = Read-BigEndianInteger -Bytes $Database -Offset ($Offset + $localSize) -Length 4
    while ($overflowPage -ne 0 -and $written -lt $PayloadSize) {
        $pageStart = ($overflowPage - 1) * $PageSize
        $chunkSize = [Math]::Min($UsableSize - 4, $PayloadSize - $written)
        [Array]::Copy($Database, $pageStart + 4, $payload, $written, $chunkSize)
        $written += $chunkSize
        $overflowPage = Read-BigEndianInteger -Bytes $Database -Offset $pageStart -Length 4
    }
    return @($payload, 0)
}

function Read-SqliteBtree {
    # Every row (as its column values) of the table b-tree rooted at $RootPage.
    param([byte[]]$Database, [int]$RootPage, [int]$PageSize, [int]$UsableSize)

    $pending = New-Object System.Collections.Generic.Stack[int]
    $pending.Push($RootPage)
    while ($pending.Count -gt 0) {
        $pageNumber = $pending.Pop()
        $pageStart  = ($pageNumber - 1) * $PageSize
        $header     = $pageStart
        if ($pageNumber -eq $sqliteMasterRootPage) { $header += $sqliteHeaderSize }

        $pageType  = $Database[$header]
        $cellCount = ([int]$Database[$header + 3] -shl 8) -bor $Database[$header + 4]

        if ($pageType -eq $sqliteInteriorTable) {
            $pending.Push([int](Read-BigEndianInteger -Bytes $Database -Offset ($header + 8) -Length 4))
            for ($cellIndex = 0; $cellIndex -lt $cellCount; $cellIndex++) {
                $pointerOffset = $header + 12 + (2 * $cellIndex)
                $cellOffset    = $pageStart + (([int]$Database[$pointerOffset] -shl 8) -bor $Database[$pointerOffset + 1])
                $pending.Push([int](Read-BigEndianInteger -Bytes $Database -Offset $cellOffset -Length 4))
            }
            continue
        }
        if ($pageType -ne $sqliteLeafTable) { throw "Unexpected SQLite page type $pageType on page $pageNumber." }

        for ($cellIndex = 0; $cellIndex -lt $cellCount; $cellIndex++) {
            $pointerOffset = $header + 8 + (2 * $cellIndex)
            $cellOffset    = $pageStart + (([int]$Database[$pointerOffset] -shl 8) -bor $Database[$pointerOffset + 1])
            $payloadSize, $cursor = Read-SqliteVarint -Bytes $Database -Offset $cellOffset
            $null, $cursor        = Read-SqliteVarint -Bytes $Database -Offset $cursor
            $recordBytes, $recordOffset = Get-SqlitePayload -Database $Database -Offset $cursor -PayloadSize $payloadSize -PageSize $PageSize -UsableSize $UsableSize
            , (ConvertFrom-SqliteRecord -Bytes $recordBytes -Offset $recordOffset)
        }
    }
}

function Read-SqliteTable {
    # Rows of a rowid table as arrays of column values, in schema order. An INTEGER PRIMARY
    # KEY column is stored as NULL in the record (it is the rowid).
    param([Parameter(Mandatory)][byte[]]$Database, [Parameter(Mandatory)][string]$TableName)

    $headerText = [System.Text.Encoding]::ASCII.GetString($Database, 0, 15)
    if ($headerText -ne "SQLite format 3") { throw "Not a SQLite database." }

    $pageSize = ([int]$Database[16] -shl 8) -bor $Database[17]
    if ($pageSize -eq 1) { $pageSize = 65536 }
    $usableSize = $pageSize - $Database[20]

    $masterNameColumn     = 1
    $masterRootPageColumn = 3
    $tableRow = Read-SqliteBtree -Database $Database -RootPage $sqliteMasterRootPage -PageSize $pageSize -UsableSize $usableSize |
        Where-Object { $_[0] -eq "table" -and $_[$masterNameColumn] -eq $TableName } |
        Select-Object -First 1
    if ($null -eq $tableRow) { throw "Table '$TableName' is not in the database." }

    Read-SqliteBtree -Database $Database -RootPage ([int]$tableRow[$masterRootPageColumn]) -PageSize $pageSize -UsableSize $usableSize
}

# ---------------------------[ Index ]---------------------------

function Expand-ZipEntryBytes {
    param([Parameter(Mandatory)][byte[]]$ZipBytes, [Parameter(Mandatory)][string]$EntryName)

    $zipStream = New-Object System.IO.MemoryStream -ArgumentList (, $ZipBytes)
    $archive   = New-Object System.IO.Compression.ZipArchive($zipStream, [System.IO.Compression.ZipArchiveMode]::Read)
    try {
        $entry = $archive.GetEntry($EntryName)
        if ($null -eq $entry) { throw "No $EntryName in the archive." }
        $entryStream = $entry.Open()
        $buffer = New-Object System.IO.MemoryStream
        try {
            $entryStream.CopyTo($buffer)
            return , $buffer.ToArray()
        }
        finally { $entryStream.Dispose(); $buffer.Dispose() }
    }
    finally { $archive.Dispose(); $zipStream.Dispose() }
}

function ConvertTo-CatalogIndex {
    # index.db -> one object per package. Columns of [packages]:
    # rowid, id, name, moniker, latest_version, arp_min_version, arp_max_version, hash
    param([Parameter(Mandatory)][byte[]]$Database)

    $hashPrefixBytes = 4
    foreach ($row in (Read-SqliteTable -Database $Database -TableName "packages")) {
        $hashPrefix = ""
        if ($null -ne $row[7]) {
            $hashPrefix = (($row[7][0..($hashPrefixBytes - 1)] | ForEach-Object { $_.ToString("x2") }) -join "")
        }
        [PSCustomObject]@{
            Id      = [string]$row[1]
            Name    = [string]$row[2]
            Moniker = [string]$row[3]
            Version = [string]$row[4]
            Hash    = $hashPrefix
        }
    }
}

function Update-CatalogIndex {
    # Downloads the catalog and rewrites the cached index. Returns the index.
    param([Parameter(Mandatory)][string]$CachePath)

    $catalogBytes = Get-WebBytes -Uri "$catalogBaseUri/source2.msix"
    if ($null -eq $catalogBytes) { throw "WinGet catalog not found at $catalogBaseUri/source2.msix." }
    $database = Expand-ZipEntryBytes -ZipBytes $catalogBytes -EntryName $indexEntryName
    $index    = @(ConvertTo-CatalogIndex -Database $database)
    if ($index.Count -eq 0) { throw "WinGet catalog holds no packages." }

    $cacheDirectory = Split-Path -Parent $CachePath
    if (-not (Test-Path -Path $cacheDirectory)) { New-Item -ItemType Directory -Path $cacheDirectory -Force | Out-Null }
    $cacheLines = foreach ($package in $index) {
        (@($package.Id, $package.Name, $package.Moniker, $package.Version, $package.Hash) | ForEach-Object { $_ -replace "[\t\r\n]", " " }) -join "`t"
    }
    [System.IO.File]::WriteAllLines($CachePath, [string[]]$cacheLines, (New-Object System.Text.UTF8Encoding($false)))
    return $index
}

function Get-WingetIndex {
    # The catalog index: from the cache while it is fresh, otherwise downloaded. A failed
    # refresh keeps the index there is. Emits the packages one by one - collect with @().
    param([Parameter(Mandatory)][string]$CacheDirectory)

    $cachePath = Join-Path $CacheDirectory $indexCacheFileName
    $isCached  = Test-Path -Path $cachePath
    $isFresh   = $isCached -and ((Get-Item -Path $cachePath).LastWriteTime -gt (Get-Date).AddHours(-$indexMaxAgeHours))
    if (-not $isFresh) {
        try {
            return (Update-CatalogIndex -CachePath $cachePath)
        }
        catch {
            if (-not $isCached) { throw }
            Write-Log "WinGet catalog not refreshed, cached index stays: $($_.Exception.Message)" -Tag "Warn"
        }
    }
    foreach ($cacheLine in [System.IO.File]::ReadAllLines($cachePath)) {
        $fields = $cacheLine.Split("`t")
        [PSCustomObject]@{ Id = $fields[0]; Name = $fields[1]; Moniker = $fields[2]; Version = $fields[3]; Hash = $fields[4] }
    }
}

function Find-WingetPackage {
    # Packages matching $Query by display name, id or moniker. Every word of the query has
    # to occur somewhere in those three, in any order ("code visual" finds Visual Studio
    # Code). Ranking: exact name / moniker / id, then names starting with the query, names
    # containing it as typed, names holding every word, shorter names first.
    param([Parameter(Mandatory)][object[]]$Index, [Parameter(Mandatory)][string]$Query)

    $text = $Query.Trim()
    if ($text.Length -lt $minimumQueryLength) { return }
    $words = @($text -split "\s+" | Where-Object { $_ })

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $hits = foreach ($package in $Index) {
        $searchText = "$($package.Name) $($package.Id) $($package.Moniker)"
        $isHit = $true
        foreach ($word in $words) {
            if ($searchText.IndexOf($word, $comparison) -lt 0) { $isHit = $false; break }
        }
        if ($isHit) { $package }
    }
    $hits |
        Sort-Object -Property `
            @{ Expression = { ($_.Name -eq $text) -or ($_.Moniker -eq $text) -or ($_.Id -eq $text) }; Descending = $true },
            @{ Expression = { $_.Name.StartsWith($text, $comparison) }; Descending = $true },
            @{ Expression = { $_.Name.IndexOf($text, $comparison) -ge 0 }; Descending = $true },
            @{ Expression = { $name = $_.Name; @($words | Where-Object { $name.IndexOf($_, $comparison) -lt 0 }).Count -eq 0 }; Descending = $true },
            @{ Expression = { $_.Name.Length } },
            @{ Expression = { $_.Name } } |
        Select-Object -First $searchResultLimit
}

# ---------------------------[ Manifest ]---------------------------

function Expand-MszipText {
    # MSZIP: a header, then per block "CK" + one raw deflate stream. Only the first block
    # (32 KB of YAML) is read - the newest versions are listed first.
    param([Parameter(Mandatory)][byte[]]$Bytes)

    $signatureOffset = -1
    for ($offset = 0; $offset -lt ($Bytes.Length - 1); $offset++) {
        if ($Bytes[$offset] -eq 0x43 -and $Bytes[$offset + 1] -eq 0x4B) { $signatureOffset = $offset; break }
    }
    if ($signatureOffset -lt 0) { throw "Not MSZIP data." }

    $dataOffset = $signatureOffset + 2
    $compressed = New-Object System.IO.MemoryStream($Bytes, $dataOffset, ($Bytes.Length - $dataOffset))
    $deflate    = New-Object System.IO.Compression.DeflateStream($compressed, [System.IO.Compression.CompressionMode]::Decompress)
    $reader     = New-Object System.IO.StreamReader($deflate, [System.Text.Encoding]::UTF8)
    try { return $reader.ReadToEnd() }
    finally { $reader.Dispose(); $deflate.Dispose(); $compressed.Dispose() }
}

function Get-ManifestPath {
    # Manifest path of $Version from a versionData document; the first (newest) entry when
    # that version is not listed.
    param([Parameter(Mandatory)][string]$VersionData, [string]$Version)

    $entries = [regex]::Matches($VersionData, "(?m)^- v: (?<version>.+?)\r?\n(?:[ \t]+(?!rP:).*\r?\n)*[ \t]+rP: (?<path>\S+)")
    if ($entries.Count -eq 0) { throw "No manifest listed." }
    foreach ($entry in $entries) {
        $listedVersion = $entry.Groups["version"].Value.Trim().Trim('"').Trim("'")
        if ($listedVersion -eq $Version) { return $entry.Groups["path"].Value }
    }
    return $entries[0].Groups["path"].Value
}

function ConvertFrom-YamlDoubleQuoted {
    param([string]$Text)

    $evaluator = [System.Text.RegularExpressions.MatchEvaluator] {
        param($match)
        $escape = $match.Groups[1].Value
        switch -CaseSensitive ($escape[0]) {
            "n" { return "`n" }
            "t" { return "`t" }
            "r" { return "`r" }
            "x" { return [char]::ConvertFromUtf32([Convert]::ToInt32($escape.Substring(1), 16)) }
            "u" { return [string][char][Convert]::ToInt32($escape.Substring(1), 16) }
            "U" { return [char]::ConvertFromUtf32([Convert]::ToInt32($escape.Substring(1), 16)) }
            default { return $escape }
        }
    }
    return [regex]::Replace($Text, '\\(x[0-9A-Fa-f]{2}|u[0-9A-Fa-f]{4}|U[0-9A-Fa-f]{8}|.)', $evaluator)
}

function Join-YamlFoldedLine {
    # YAML line folding: a line break becomes a space, an empty line a line break.
    param([string[]]$Lines)

    $builder = New-Object System.Text.StringBuilder
    $isLineStart = $true
    foreach ($line in $Lines) {
        $part = $line.Trim()
        if ($part.Length -eq 0) {
            [void]$builder.Append("`n")
            $isLineStart = $true
            continue
        }
        if (-not $isLineStart) { [void]$builder.Append(" ") }
        [void]$builder.Append($part)
        $isLineStart = $false
    }
    return $builder.ToString().Trim()
}

function Get-ManifestValue {
    # A top-level scalar of a merged manifest ("" when absent). Handles plain, quoted,
    # folded (>) and literal (|) scalars - not nested mappings, which the callers do not need.
    param([Parameter(Mandatory)][AllowEmptyString()][string[]]$Lines, [Parameter(Mandatory)][string]$Key)

    $prefix = "${Key}:"
    for ($lineIndex = 0; $lineIndex -lt $Lines.Count; $lineIndex++) {
        if (-not $Lines[$lineIndex].StartsWith($prefix, [System.StringComparison]::Ordinal)) { continue }

        $first = $Lines[$lineIndex].Substring($prefix.Length).Trim()
        $continuation = New-Object System.Collections.Generic.List[string]
        for ($nextIndex = $lineIndex + 1; $nextIndex -lt $Lines.Count; $nextIndex++) {
            $nextLine = $Lines[$nextIndex]
            $isContinuation = ($nextLine.Length -eq 0) -or ($nextLine[0] -eq " ")
            if (-not $isContinuation) { break }
            $continuation.Add($nextLine)
        }

        if ($first -match '^[|>]') {
            $separator = " "
            if ($first[0] -eq "|") { $separator = "`n" }
            return ((@($continuation | ForEach-Object { $_.Trim() }) -join $separator).Trim())
        }
        $folded = Join-YamlFoldedLine -Lines (@($first) + $continuation.ToArray())
        if ($folded.Length -ge 2 -and $folded[0] -eq '"' -and $folded[$folded.Length - 1] -eq '"') {
            return (ConvertFrom-YamlDoubleQuoted -Text $folded.Substring(1, $folded.Length - 2))
        }
        if ($folded.Length -ge 2 -and $folded[0] -eq "'" -and $folded[$folded.Length - 1] -eq "'") {
            return $folded.Substring(1, $folded.Length - 2).Replace("''", "'")
        }
        return $folded
    }
    return ""
}

function Get-ManifestInstaller {
    # One object per entry of the Installers list: Architecture, Scope and the package ids
    # it depends on. A value missing on the installer falls back to the top-level one.
    param([Parameter(Mandatory)][AllowEmptyString()][string[]]$Lines)

    $defaultArchitecture = Get-ManifestValue -Lines $Lines -Key "Architecture"
    $defaultScope        = Get-ManifestValue -Lines $Lines -Key "Scope"

    $blocks = New-Object System.Collections.Generic.List[object]
    $isInInstallers = $false
    foreach ($line in $Lines) {
        if ($line -eq "Installers:") { $isInInstallers = $true; continue }
        if (-not $isInInstallers) { continue }
        $isListItem = $line.StartsWith("- ")
        $isIndented = $line.StartsWith(" ")
        if (-not ($isListItem -or $isIndented -or $line.Length -eq 0)) { break }
        if ($isListItem) { $blocks.Add((New-Object System.Collections.Generic.List[string])) }
        if ($blocks.Count -gt 0) { $blocks[$blocks.Count - 1].Add($line) }
    }

    foreach ($block in $blocks) {
        $blockText    = $block -join "`n"
        $architecture = $defaultArchitecture
        $scope        = $defaultScope
        # Two characters of indent ("- " or "  "): the installer's own fields, not nested ones.
        if ($blockText -match "(?m)^[- ] Architecture:\s*(\S+)") { $architecture = $Matches[1] }
        if ($blockText -match "(?m)^[- ] Scope:\s*(\S+)") { $scope = $Matches[1] }
        [PSCustomObject]@{
            Architecture = $architecture.ToLowerInvariant()
            Scope        = $scope.ToLowerInvariant()
            Dependencies = @(Get-PackageDependencyId -Text $blockText)
        }
    }
}

function Get-PackageDependencyId {
    # Package ids listed under any "PackageDependencies:" in $Text.
    param([AllowEmptyString()][string]$Text)

    $sections = [regex]::Matches($Text, "(?m)^\s*PackageDependencies:\s*\r?\n(?<items>(?:\s*(?:- )?(?:PackageIdentifier|MinimumVersion):.*(?:\r?\n|$))+)")
    foreach ($section in $sections) {
        foreach ($identifier in [regex]::Matches($section.Groups["items"].Value, "PackageIdentifier:\s*(\S+)")) {
            $identifier.Groups[1].Value.Trim('"').Trim("'")
        }
    }
}

function Get-TopLevelDependencyId {
    # Dependencies declared for the whole package (a top-level "Dependencies:" block).
    param([Parameter(Mandatory)][AllowEmptyString()][string[]]$Lines)

    $block = New-Object System.Collections.Generic.List[string]
    $isInBlock = $false
    foreach ($line in $Lines) {
        if ($line -eq "Dependencies:") { $isInBlock = $true; continue }
        if (-not $isInBlock) { continue }
        if (-not $line.StartsWith(" ")) { break }
        $block.Add($line)
    }
    Get-PackageDependencyId -Text ($block -join "`n")
}

function ConvertFrom-WingetManifest {
    # The merged manifest -> what an Intune app needs.
    param([Parameter(Mandatory)][string]$Manifest, [Parameter(Mandatory)][string]$Id)

    $lines      = $Manifest -split "\r?\n"
    $installers = @(Get-ManifestInstaller -Lines $lines)

    $architectures = New-Object System.Collections.Generic.List[string]
    foreach ($installer in $installers) {
        $installerArchitectures = @($installer.Architecture)
        # A neutral installer runs everywhere.
        if ($installer.Architecture -eq "neutral") { $installerArchitectures = $intuneArchitectures }
        foreach ($architecture in $installerArchitectures) {
            if (($intuneArchitectures -contains $architecture) -and -not $architectures.Contains($architecture)) { $architectures.Add($architecture) }
        }
    }

    # Dependencies can differ per architecture (VCRedist x64 / arm64). Intune has one list
    # per app, so the x64 installers decide when there are any.
    $dependencySources = @($installers | Where-Object { $_.Architecture -eq "x64" })
    if ($dependencySources.Count -eq 0) { $dependencySources = $installers }
    $dependencies = @(@(Get-TopLevelDependencyId -Lines $lines) + @($dependencySources | ForEach-Object { $_.Dependencies }) |
        Where-Object { $_ } | Select-Object -Unique)

    $description = Get-ManifestValue -Lines $lines -Key "Description"
    if (-not $description) { $description = Get-ManifestValue -Lines $lines -Key "ShortDescription" }
    $informationUrl = Get-ManifestValue -Lines $lines -Key "PackageUrl"
    if (-not $informationUrl) { $informationUrl = Get-ManifestValue -Lines $lines -Key "PublisherUrl" }

    $iconUrl = ""
    if ($Manifest -match "(?m)^\s+IconUrl:\s*(\S+)") { $iconUrl = $Matches[1] }

    return [PSCustomObject]@{
        Id             = $Id
        Name           = Get-ManifestValue -Lines $lines -Key "PackageName"
        Publisher      = Get-ManifestValue -Lines $lines -Key "Publisher"
        Version        = Get-ManifestValue -Lines $lines -Key "PackageVersion"
        Description    = $description
        InformationUrl = $informationUrl
        PrivacyUrl     = Get-ManifestValue -Lines $lines -Key "PrivacyUrl"
        Architectures  = @($intuneArchitectures | Where-Object { $architectures.Contains($_) })
        Scopes         = @($installers | ForEach-Object { $_.Scope } | Where-Object { $_ } | Select-Object -Unique)
        Dependencies   = $dependencies
        IconUrl        = $iconUrl
    }
}

function Get-WingetPackage {
    # Details of one package from its newest manifest. Throws when the id is not in the catalog.
    param([Parameter(Mandatory)][object[]]$Index, [Parameter(Mandatory)][string]$Id)

    $entry = $Index | Where-Object { $_.Id -eq $Id } | Select-Object -First 1
    if ($null -eq $entry) { throw "$Id is not in WinGet's catalog." }
    if ($entry -is [array]) { throw "The catalog index is nested - pass the packages themselves, not an array holding them." }

    $versionBytes = Get-WebBytes -Uri "$catalogBaseUri/packages/$($entry.Id)/$($entry.Hash)/versionData.mszyml"
    if ($null -eq $versionBytes) { throw "$Id has no version list in WinGet's catalog." }
    $manifestPath = Get-ManifestPath -VersionData (Expand-MszipText -Bytes $versionBytes) -Version $entry.Version

    $manifest = Get-WebText -Uri "$catalogBaseUri/$manifestPath"
    if ($null -eq $manifest) { throw "$Id has no manifest at $manifestPath." }

    $package = ConvertFrom-WingetManifest -Manifest $manifest -Id $entry.Id
    if (-not $package.Name) { $package.Name = $entry.Name }
    return $package
}

# ---------------------------[ Icon ]---------------------------

function ConvertFrom-IconFile {
    # The largest PNG image inside an .ico, or $null when it only holds bitmaps. Bitmaps
    # are left alone on purpose: they are small, and icons/ is the place for a good icon.
    param([Parameter(Mandatory)][byte[]]$IconBytes)

    $directoryHeaderSize = 6
    $directoryEntrySize  = 16
    $pngSignature        = @(0x89, 0x50, 0x4E, 0x47)

    if ($IconBytes.Length -lt $directoryHeaderSize) { return $null }
    $imageCount = [BitConverter]::ToUInt16($IconBytes, 4)
    $bestPng  = $null
    $bestSize = 0
    for ($imageIndex = 0; $imageIndex -lt $imageCount; $imageIndex++) {
        $entryOffset = $directoryHeaderSize + ($directoryEntrySize * $imageIndex)
        if (($entryOffset + $directoryEntrySize) -gt $IconBytes.Length) { break }
        $dataSize   = [int][BitConverter]::ToUInt32($IconBytes, $entryOffset + 8)
        $dataOffset = [int][BitConverter]::ToUInt32($IconBytes, $entryOffset + 12)
        if (($dataOffset + $dataSize) -gt $IconBytes.Length -or $dataSize -lt $pngSignature.Count) { continue }

        $isPng = $true
        for ($byteIndex = 0; $byteIndex -lt $pngSignature.Count; $byteIndex++) {
            if ($IconBytes[$dataOffset + $byteIndex] -ne $pngSignature[$byteIndex]) { $isPng = $false; break }
        }
        if ($isPng -and $dataSize -gt $bestSize) {
            $bestPng = New-Object byte[] $dataSize
            [Array]::Copy($IconBytes, $dataOffset, $bestPng, 0, $dataSize)
            $bestSize = $dataSize
        }
    }
    if ($null -eq $bestPng) { return $null }
    return , $bestPng
}

function Get-WingetIconPng {
    # PNG bytes of the package's catalog icon, or $null when there is none usable.
    param([Parameter(Mandatory)]$Package)

    if (-not $Package.IconUrl) { return $null }
    $iconBytes = Get-WebBytes -Uri $Package.IconUrl
    if ($null -eq $iconBytes) { return $null }
    if ($Package.IconUrl -like "*.png") { return , $iconBytes }
    if ($Package.IconUrl -like "*.ico") { return (ConvertFrom-IconFile -IconBytes $iconBytes) }
    return $null
}

Export-ModuleMember -Function Get-WingetIndex, Find-WingetPackage, Get-WingetPackage, Get-WingetIconPng, ConvertFrom-WingetManifest, Read-SqliteTable, ConvertFrom-IconFile
