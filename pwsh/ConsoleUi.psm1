#Requires -Version 5.1

# Interactive console menus in the style of HyperV-Scripts/New-Vhdx.ps1: fastfetch-like
# header (logo + facts), arrow-key blades, flicker-free repaint. Colours are the standard
# ConsoleColors, the same family Write-Log uses. Every blade answers with a value, $null
# (Esc = cancel) or the back marker (Backspace = one blade back, see Test-MenuBack).

$script:palette = @{
    fg = "White"; muted = "DarkGray"; accent = "Cyan"
    success = "Green"; danger = "Red"; warn = "Yellow"
}
$script:menuBackId      = "__back__"
$script:vtEnabled       = $false
$script:maxVisibleRows  = 16
$script:ruleWidth       = 62
$script:defaultWidth    = 80
$script:labelWidth      = 8

$keyEnter     = 13
$keyEscape    = 27
$keyBackspace = 8
$keySpace     = 32
$keyUp        = 38
$keyDown      = 40

# The WinGet logo as truecolor pixel art (half blocks, 24 x 24 pixels), like the server
# logo in HyperV-Scripts. Stored Base64-encoded so this file stays pure ASCII; decoded at
# render time on ANSI-capable consoles.
$script:logoAnsiBase64 = @(
    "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"
)
$script:logoAnsiWidth = 24

# Plain fallback for consoles without ANSI: a package box. Characters map to palette keys
# in Write-LogoLine: letters white, the arrow (v) yellow, the box cyan.
$script:logoLines = @(
    "     _________________   ",
    "    /        /       /|  ",
    "   /________/_______/ |  ",
    "   |                | |  ",
    "   |     WinGet     | |  ",
    "   |       v        | |  ",
    "   |       v        | |  ",
    "   |     Intune     | /  ",
    "   |________________|/   "
)
$script:logoWidth = 26

# ---------------------------[ Console capabilities ]---------------------------

function Enable-VirtualTerminal {
    # conhost on Windows renders ANSI only after ENABLE_VIRTUAL_TERMINAL_PROCESSING (0x4).
    if ($script:vtEnabled) { return }
    $script:vtEnabled = $true
    if ($env:OS -ne "Windows_NT") { return }

    try {
        $console = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll", SetLastError=true)]
public static extern IntPtr GetStdHandle(int nStdHandle);
[DllImport("kernel32.dll", SetLastError=true)]
public static extern bool GetConsoleMode(IntPtr hConsoleHandle, out uint lpMode);
[DllImport("kernel32.dll", SetLastError=true)]
public static extern bool SetConsoleMode(IntPtr hConsoleHandle, uint dwMode);
"@ -Name IntuneWinGetVtConsole -Namespace IntuneWinGet -PassThru -ErrorAction Stop
        $outputHandle = $console::GetStdHandle(-11)
        $mode = [uint32]0
        if ($console::GetConsoleMode($outputHandle, [ref]$mode)) {
            [void]$console::SetConsoleMode($outputHandle, ($mode -bor 0x4))
        }
    }
    catch {
        # No VT on this host: Test-AnsiSupported decides, and Write-UiText still prints plain colours.
        $script:vtEnabled = $true
    }
}

function Test-AnsiSupported {
    if ($env:NO_COLOR) { return $false }
    try { if ($Host.UI.SupportsVirtualTerminal) { return $true } } catch { return $false }
    return [bool]($env:WT_SESSION -or $env:TERM_PROGRAM -or $env:TERM)
}

function Test-InteractiveConsole {
    # Arrow-key blades need RawUI.ReadKey on a real console: not ISE, no redirected input.
    try {
        if ($null -eq $Host.UI.RawUI) { return $false }
        if ($Host.Name -match "ISE") { return $false }
        return -not [Console]::IsInputRedirected
    }
    catch {
        return $false
    }
}

function Get-ConsoleWidth {
    try {
        $width = $Host.UI.RawUI.WindowSize.Width
        if ($width -gt 20) { return [int]$width }
    }
    catch {
        # No RawUI dimensions on this host.
        return $script:defaultWidth
    }
    return $script:defaultWidth
}

# ---------------------------[ Output ]---------------------------

function Write-UiText {
    # The one console write: takes a palette KEY, never a colour.
    param(
        [AllowEmptyString()][string]$Text = "",
        [string]$Key = "fg",
        [switch]$NoNewline
    )

    $color = [string]$script:palette[$Key]
    if (-not $color) { $color = $script:palette["fg"] }
    Write-Host $Text -NoNewline:$NoNewline -ForegroundColor $color
}

function Get-TruncatedText {
    param([string]$Text, [int]$MaxLength)
    if ($MaxLength -lt 4) { $MaxLength = 4 }
    if ($Text.Length -le $MaxLength) { return $Text }
    return $Text.Substring(0, $MaxLength - 3) + "..."
}

function Write-LogoLine {
    param([string]$Line)

    foreach ($character in $Line.ToCharArray()) {
        $paletteKey = "accent"
        if ($character -ceq "v") { $paletteKey = "warn" }
        elseif ([char]::IsLetter($character)) { $paletteKey = "fg" }
        Write-UiText -Text ([string]$character) -Key $paletteKey -NoNewline
    }
}

function Write-InfoRow {
    # "label: value", values in one column, truncated so nothing wraps into the logo.
    param([string]$Label, [string]$Value, [int]$ReservedWidth)

    $labelCells = [Math]::Max($script:labelWidth, $Label.Length)
    $available  = (Get-ConsoleWidth) - 1 - $ReservedWidth - $labelCells - 2
    Write-UiText -Text ("{0,-$($script:labelWidth)}: " -f $Label) -Key "accent" -NoNewline
    Write-UiText -Text (Get-TruncatedText -Text $Value -MaxLength $available) -Key "fg"
}

function Show-MenuHeader {
    # Logo left, facts right. $StatusLines: ordered dictionary label -> value.
    param(
        [string]$Toolkit,
        [string]$Title,
        [System.Collections.IDictionary]$StatusLines
    )

    Enable-VirtualTerminal
    Clear-Host
    Write-Host ""

    $infoRows = New-Object System.Collections.Generic.List[object]
    $infoRows.Add(@("", $Toolkit))
    $infoRows.Add(@("menu", $Title))
    $infoRows.Add(@("", ""))
    if ($StatusLines -and $StatusLines.Count -gt 0) {
        foreach ($statusLabel in $StatusLines.Keys) {
            $infoRows.Add(@(([string]$statusLabel).ToLowerInvariant(), [string]$StatusLines[$statusLabel]))
        }
        $infoRows.Add(@("", ""))
    }
    $infoRows.Add(@("host", [Environment]::MachineName))
    $infoRows.Add(@("user", [Environment]::UserName))
    $infoRows.Add(@("shell", "PS $($PSVersionTable.PSVersion)"))

    $isAnsiLogo = Test-AnsiSupported
    $logoWidth  = $script:logoWidth
    $logoLines  = $script:logoLines
    if ($isAnsiLogo) {
        $logoWidth = $script:logoAnsiWidth
        $logoLines = @($script:logoAnsiBase64 | ForEach-Object { [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($_)) })
    }

    $reservedWidth = $logoWidth + 5   # 2 indent + logo + 3 gap
    $rowCount = [Math]::Max($logoLines.Count, $infoRows.Count)
    for ($row = 0; $row -lt $rowCount; $row++) {
        Write-Host "  " -NoNewline
        if ($row -ge $logoLines.Count) { Write-Host (" " * $logoWidth) -NoNewline }
        elseif ($isAnsiLogo) { Write-Host $logoLines[$row] -NoNewline }
        else { Write-LogoLine -Line $logoLines[$row].PadRight($logoWidth) }
        Write-Host "   " -NoNewline

        if ($row -ge $infoRows.Count) { Write-Host ""; continue }
        $label = $infoRows[$row][0]
        $value = $infoRows[$row][1]
        if (-not $label -and -not $value) { Write-Host ""; continue }
        if (-not $label) { Write-UiText -Text $value -Key "fg"; continue }
        Write-InfoRow -Label $label -Value $value -ReservedWidth $reservedWidth
    }

    Write-Host ""
    Write-UiText -Text ("  " + ("-" * $script:ruleWidth)) -Key "muted"
    Write-Host ""
}

function Write-BladeLegend {
    param([string[]]$Keys = @(), [switch]$AllowBack)

    $parts = @($Keys)
    if ($AllowBack) { $parts += "Backspace back" }
    $parts += "Esc cancel"
    Write-UiText -Text ("  " + ("-" * $script:ruleWidth)) -Key "muted"
    Write-UiText -Text ("  " + ($parts -join "   ")) -Key "muted"
    Write-Host ""
}

function Write-BladeHeading {
    param([string]$Heading, [string]$HeadingHint)

    if (-not $Heading) { return }
    Write-UiText -Text "  $Heading" -Key "fg"
    if ($HeadingHint) { Write-UiText -Text "  $HeadingHint" -Key "muted" }
    Write-Host ""
}

# ---------------------------[ Flicker-free repaint ]---------------------------
# Header and heading are drawn once; each keypress rewinds the cursor to the anchor
# below them, erases downwards (ESC[0J) and redraws only the rows. Any host that cannot
# place the cursor, or a buffer that scrolled, falls back to a full redraw.

function New-MenuFrame {
    return @{ Anchor = $null; WindowTop = $null }
}

function Restore-MenuFrame {
    # Returns $true when the rows can be redrawn in place under the existing header.
    param([hashtable]$Frame)

    if ($null -eq $Frame.Anchor -or -not (Test-AnsiSupported)) { return $false }
    try {
        if ($Host.UI.RawUI.WindowPosition.Y -ne $Frame.WindowTop) { return $false }
        $Host.UI.RawUI.CursorPosition = $Frame.Anchor
        Write-Host ("{0}[0J" -f [char]27) -NoNewline
        return $true
    }
    catch {
        return $false
    }
}

function Save-MenuAnchor {
    param([hashtable]$Frame)
    try { $Frame.Anchor = $Host.UI.RawUI.CursorPosition }
    catch { $Frame.Anchor = $null }
}

function Save-MenuWindowTop {
    # Measured once the frame is complete, so a frame taller than the window settles
    # after the first paint instead of forcing a full redraw on every key.
    param([hashtable]$Frame)
    try { $Frame.WindowTop = [int]$Host.UI.RawUI.WindowPosition.Y }
    catch { $Frame.WindowTop = $null }
}

function Get-VisibleWindowStart {
    param([int]$Index, [int]$ItemCount)

    if ($ItemCount -le $script:maxVisibleRows) { return 0 }
    $windowStart = $Index - [Math]::Floor($script:maxVisibleRows / 2)
    $windowStart = [Math]::Max(0, $windowStart)
    return [Math]::Min($windowStart, $ItemCount - $script:maxVisibleRows)
}

function Write-MenuRow {
    # One row: caret + label in fg when current, indented muted label otherwise,
    # optional muted detail after the label.
    param([string]$Label, [string]$Detail, [bool]$IsCurrent)

    if ($IsCurrent) { Write-UiText -Text "  > " -Key "accent" -NoNewline }
    else { Write-Host "    " -NoNewline }

    $labelKey = "muted"
    if ($IsCurrent) { $labelKey = "fg" }
    if (-not $Detail) {
        Write-UiText -Text $Label -Key $labelKey
        return
    }
    Write-UiText -Text $Label -Key $labelKey -NoNewline
    $detailRoom = (Get-ConsoleWidth) - 1 - 4 - $Label.Length - 3
    Write-UiText -Text ("   " + (Get-TruncatedText -Text $Detail -MaxLength $detailRoom)) -Key "muted"
}

function Get-NextSelectableIndex {
    # Steps from $Index in direction $Step, wrapping, over Separator rows. Bounded by the
    # row count so a list of separators only cannot spin.
    param([object[]]$Items, [int]$Index, [int]$Step)

    $candidate = $Index
    for ($hop = 0; $hop -lt $Items.Count; $hop++) {
        $candidate = Get-WrappedIndex -Index $candidate -Step $Step -ItemCount $Items.Count
        if (-not $Items[$candidate].Separator) { return $candidate }
    }
    return $Index
}

function Get-WrappedIndex {
    param([int]$Index, [int]$Step, [int]$ItemCount)
    return (($Index + $Step) % $ItemCount + $ItemCount) % $ItemCount
}

# ---------------------------[ Blades ]---------------------------

function Test-MenuBack {
    param($Value)
    return ($Value -is [string] -and $Value -eq $script:menuBackId)
}

function Read-BladeText {
    # Typed answer read key by key: Enter answers, Esc returns $null, Backspace on an
    # empty field returns the back marker (only after a pause, so a held key that
    # empties the field does not also step back).
    param([string]$Prompt, [switch]$AllowBack)

    Write-UiText -Text "  ${Prompt}: " -Key "fg" -NoNewline
    $buffer = New-Object System.Text.StringBuilder
    $sinceBackspace = $null
    $backspaceRepeatMs = 400

    while ($true) {
        $key = $Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown")
        $virtualKey = [int]$key.VirtualKeyCode

        if ($virtualKey -eq $keyEnter)  { Write-Host ""; return $buffer.ToString() }
        if ($virtualKey -eq $keyEscape) { Write-Host ""; return $null }
        if ($virtualKey -eq $keyBackspace) {
            $isRepeat = ($null -ne $sinceBackspace -and $sinceBackspace.ElapsedMilliseconds -lt $backspaceRepeatMs)
            if ($buffer.Length -gt 0) {
                [void]$buffer.Remove($buffer.Length - 1, 1)
                Write-Host ("{0} {0}" -f [char]8) -NoNewline
            }
            elseif ($AllowBack -and -not $isRepeat) {
                Write-Host ""
                return $script:menuBackId
            }
            $sinceBackspace = [System.Diagnostics.Stopwatch]::StartNew()
            continue
        }
        if ([int]$key.Character -ge $keySpace) {
            [void]$buffer.Append($key.Character)
            Write-Host $key.Character -NoNewline
        }
    }
}

function Show-Menu {
    # Single choice. $Items: objects with Id, Label and optional Detail. Returns the Id.
    # An item with Separator = $true is a section heading (its Label, accent) or, with an
    # empty Label, a blank line - drawn, never selectable.
    param(
        [string]$Toolkit,
        [string]$Title,
        [object[]]$Items,
        [System.Collections.IDictionary]$StatusLines,
        [string]$Heading,
        [string]$HeadingHint,
        [switch]$AllowBack
    )

    if (-not $Items -or $Items.Count -eq 0) { throw "Show-Menu requires at least one item." }

    $index = 0
    if ($Items[0].Separator) { $index = Get-NextSelectableIndex -Items $Items -Index 0 -Step 1 }
    $frame = New-MenuFrame
    while ($true) {
        if (-not (Restore-MenuFrame -Frame $frame)) {
            Show-MenuHeader -Toolkit $Toolkit -Title $Title -StatusLines $StatusLines
            Write-BladeHeading -Heading $Heading -HeadingHint $HeadingHint
            Save-MenuAnchor -Frame $frame
        }

        $windowStart = Get-VisibleWindowStart -Index $index -ItemCount $Items.Count
        $windowEnd   = [Math]::Min($windowStart + $script:maxVisibleRows, $Items.Count) - 1
        if ($windowStart -gt 0) { Write-UiText -Text "    ..." -Key "muted" }
        for ($row = $windowStart; $row -le $windowEnd; $row++) {
            if ($Items[$row].Separator) {
                if ($Items[$row].Label) { Write-UiText -Text "  $($Items[$row].Label)" -Key "accent" }
                else { Write-Host "" }
                continue
            }
            Write-MenuRow -Label $Items[$row].Label -Detail $Items[$row].Detail -IsCurrent ($row -eq $index)
        }
        if ($windowEnd -lt $Items.Count - 1) { Write-UiText -Text "    ..." -Key "muted" }

        Write-Host ""
        Write-BladeLegend -Keys @("Up/Down move", "Enter select") -AllowBack:$AllowBack
        Save-MenuWindowTop -Frame $frame

        $virtualKey = [int]$Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown").VirtualKeyCode
        switch ($virtualKey) {
            $keyUp        { $index = Get-NextSelectableIndex -Items $Items -Index $index -Step (-1) }
            $keyDown      { $index = Get-NextSelectableIndex -Items $Items -Index $index -Step 1 }
            $keyEnter     { return $Items[$index].Id }
            $keyEscape    { return $null }
            $keyBackspace { if ($AllowBack) { return $script:menuBackId } }
        }
    }
}

function Show-MultiSelectMenu {
    # Checkbox list. $Items: objects with Id, Label, optional Detail and Selected.
    # Returns the selected Ids (possibly empty with -AllowEmpty), $null, or the back marker.
    param(
        [string]$Toolkit,
        [string]$Title,
        [object[]]$Items,
        [System.Collections.IDictionary]$StatusLines,
        [string]$Heading,
        [string]$HeadingHint,
        [switch]$AllowEmpty,
        [switch]$AllowBack
    )

    if (-not $Items -or $Items.Count -eq 0) { throw "Show-MultiSelectMenu requires at least one item." }

    $isChecked = @{}
    foreach ($item in $Items) { $isChecked[[string]$item.Id] = [bool]$item.Selected }

    $index = 0
    $frame = New-MenuFrame
    while ($true) {
        if (-not (Restore-MenuFrame -Frame $frame)) {
            Show-MenuHeader -Toolkit $Toolkit -Title $Title -StatusLines $StatusLines
            Write-BladeHeading -Heading $Heading -HeadingHint $HeadingHint
            Save-MenuAnchor -Frame $frame
        }

        $windowStart = Get-VisibleWindowStart -Index $index -ItemCount $Items.Count
        $windowEnd   = [Math]::Min($windowStart + $script:maxVisibleRows, $Items.Count) - 1
        if ($windowStart -gt 0) { Write-UiText -Text "    ..." -Key "muted" }
        for ($row = $windowStart; $row -le $windowEnd; $row++) {
            $mark = "[ ]"
            if ($isChecked[[string]$Items[$row].Id]) { $mark = "[x]" }
            Write-MenuRow -Label "$mark  $($Items[$row].Label)" -Detail $Items[$row].Detail -IsCurrent ($row -eq $index)
        }
        if ($windowEnd -lt $Items.Count - 1) { Write-UiText -Text "    ..." -Key "muted" }

        $checkedCount = @($isChecked.Values | Where-Object { $_ }).Count
        Write-Host ""
        Write-UiText -Text "  $checkedCount of $($Items.Count) selected" -Key "muted"
        Write-BladeLegend -Keys @("Up/Down move", "Space toggle", "Enter continue") -AllowBack:$AllowBack
        Save-MenuWindowTop -Frame $frame

        $virtualKey = [int]$Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown").VirtualKeyCode
        switch ($virtualKey) {
            $keyUp    { $index = Get-WrappedIndex -Index $index -Step (-1) -ItemCount $Items.Count }
            $keyDown  { $index = Get-WrappedIndex -Index $index -Step 1 -ItemCount $Items.Count }
            $keySpace {
                $currentId = [string]$Items[$index].Id
                $isChecked[$currentId] = -not $isChecked[$currentId]
            }
            $keyEnter {
                $chosenIds = @($Items | Where-Object { $isChecked[[string]$_.Id] } | ForEach-Object { [string]$_.Id })
                if ($chosenIds.Count -gt 0 -or $AllowEmpty) {
                    # Comma: a bare empty array would unroll to $null, which reads as "cancelled".
                    return , $chosenIds
                }
            }
            $keyEscape    { return $null }
            $keyBackspace { if ($AllowBack) { return $script:menuBackId } }
        }
    }
}

Export-ModuleMember -Function Test-InteractiveConsole, Write-UiText, Show-MenuHeader, Read-BladeText, Show-Menu, Show-MultiSelectMenu, Test-MenuBack
