# Cross-platform tests for SnipIT's portable Core and Presentation regions.
# No Pester dependency.
# Run: pwsh -NoProfile -File ./Test-SnipIT.ps1
$ErrorActionPreference = 'Stop'

$scriptUnderTest = Join-Path $PSScriptRoot 'SnipIT.ps1'
if (-not (Test-Path -LiteralPath $scriptUnderTest -PathType Leaf)) {
    throw "SnipIT.ps1 not found next to the test script: $scriptUnderTest"
}

# Dot-source SnipIT.ps1 in CoreOnly mode: loads pure functions, then early-returns
# before any Windows-only Bootstrap / PInvoke / UI code runs.
. $scriptUnderTest -CoreOnly

$script:Pass = 0; $script:Fail = 0; $script:Failures = @()

function Describe { param($Name) Write-Host "`n$Name" -ForegroundColor Cyan }
function It {
    param([string]$Name, [scriptblock]$Body)
    try {
        & $Body
        $script:Pass++
        Write-Host "  PASS  $Name" -ForegroundColor Green
    } catch {
        $script:Fail++
        $script:Failures += "$Name :: $($_.Exception.Message)"
        Write-Host "  FAIL  $Name" -ForegroundColor Red
        Write-Host "        $($_.Exception.Message)" -ForegroundColor DarkRed
    }
}
function ShouldBe { param($Actual, $Expected)
    if ($Actual -ne $Expected) { throw "Expected '$Expected' but got '$Actual'" }
}
function ShouldBeTrue  { param($Value) if (-not $Value) { throw 'Expected $true' } }
function ShouldBeFalse { param($Value) if ($Value)      { throw 'Expected $false' } }
# Runs $Body once per case; a failure names the case (its Name, or its values).
function Format-TestCase { param($Case)
    if ($Case -is [hashtable] -and $Case.Name) { return $Case.Name }
    (@($Case) | ForEach-Object {
        if ($_ -isnot [hashtable]) { "$_" } else {
            $table = $_
            '{' + (@($table.Keys | Sort-Object | ForEach-Object { "$_=$($table[$_])" }) -join ';') + '}'
        }
    }) -join ' '
}
function ForEachCase { param([object[]]$Cases, [scriptblock]$Body)
    foreach ($__case in $Cases) {
        try { & $Body $__case } catch { throw "[$(Format-TestCase $__case)] $($_.Exception.Message)" }
    }
}

Describe 'Get-DragRectangle'
It 'normalizes every drag direction, including a negative left-side monitor' {
    ForEachCase @(
        # anchor x,y   current x,y   expected x,y,width,height
        @(10, 20,      100, 200,     '10,20,90,180'),
        @(100, 200,    10, 20,       '10,20,90,180'),
        @(10, 200,     100, 20,      '10,20,90,180'),
        @(50, 50,      50, 50,       '50,50,0,0'),
        @(-100, 50,    -300, 250,    '-300,50,200,200')
    ) {
        param($c)
        $r = Get-DragRectangle -AnchorX $c[0] -AnchorY $c[1] -CurrentX $c[2] -CurrentY $c[3]
        ShouldBe "$($r.X),$($r.Y),$($r.Width),$($r.Height)" $c[4]
    }
}

Describe 'Test-IsClickVsDrag'
It 'reports click within the threshold and drag past it on either axis' {
    ForEachCase @(
        # anchor x,y  current x,y  threshold  expected
        @(100, 100,   102, 101,    $null,     'click'),
        @(100, 100,   100, 100,    $null,     'click'),
        @(100, 100,   110, 101,    $null,     'drag'),
        @(100, 100,   102, 120,    $null,     'drag'),
        @(100, 100,   80, 100,     $null,     'drag'),
        @(0, 0,       5, 5,        10,        'click'),
        @(0, 0,       11, 0,       10,        'drag')
    ) {
        param($c)
        $threshold = if ($null -ne $c[4]) { @{ Threshold = $c[4] } } else { @{} }
        ShouldBe (Test-IsClickVsDrag -AnchorX $c[0] -AnchorY $c[1] `
            -CurrentX $c[2] -CurrentY $c[3] @threshold) $c[5]
    }
}

Describe 'Get-DefaultSnipFilename'
It 'formats snip-yyyyMMdd-HHmmss, zero-padded, with the format''s extension' {
    ForEachCase @(
        @('2026-04-15T02:46:12', $null,  'snip-20260415-024612.png'),
        @('2026-01-05T03:04:05', $null,  'snip-20260105-030405.png'),
        @('2026-04-15T02:46:12', 'Png',  'snip-20260415-024612.png'),
        @('2026-04-15T02:46:12', 'Jpeg', 'snip-20260415-024612.jpg'),
        @('2026-04-15T02:46:12', 'Bmp',  'snip-20260415-024612.bmp')
    ) {
        param($c)
        $format = if ($c[1]) { @{ Format = $c[1] } } else { @{} }
        ShouldBe (Get-DefaultSnipFilename -Timestamp ([datetime]$c[0]) @format) $c[2]
    }
}
It 'rejects a format outside the supported set' {
    $threw = $false
    try { Get-DefaultSnipFilename -Format 'Gif' } catch { $threw = $true }
    ShouldBeTrue $threw
}

Describe 'Get-ImageFormatNameFromPath'
It 'maps image extensions case-insensitively and defaults to Png' {
    ForEachCase @(
        @('a.png', 'Png'), @('a.jpg', 'Jpeg'), @('a.jpeg', 'Jpeg'), @('A.JPEG', 'Jpeg'),
        @('a.bmp', 'Bmp'), @('x.BMP', 'Bmp'), @('a.gif', 'Png'), @('x.tiff', 'Png'),
        @('a', 'Png'), @('C:/users/x/snip.jpg', 'Jpeg'), @('.hidden.jpg', 'Jpeg')
    ) { param($c) ShouldBe (Get-ImageFormatNameFromPath $c[0]) $c[1] }
}

Describe 'Test-CaptureRectValid'
It 'accepts a rect only when both sides reach MinSize' {
    ForEachCase @(
        # width height MinSize expected
        @(2, 2, $null, $true), @(1, 1, $null, $false), @(0, 100, $null, $false),
        @(100, 0, $null, $false), @(-5, 10, $null, $false), @(3840, 2160, $null, $true),
        @(5, 5, 10, $false), @(2, 2, 2, $true), @(1, 2, 2, $false)
    ) {
        param($c)
        $min = if ($null -ne $c[2]) { @{ MinSize = $c[2] } } else { @{} }
        ShouldBe ([bool](Test-CaptureRectValid -Width $c[0] -Height $c[1] @min)) $c[3]
    }
}

Describe 'Get-InstallPaths'
It 'computes AppDir under LocalAppData and shortcut paths' {
    $p = Get-InstallPaths -LocalAppData '/tmp/lad' -DesktopDir '/tmp/d' -StartupDir '/tmp/s'
    ShouldBe $p.AppDir          (Join-Path '/tmp/lad' 'SnipIT')
    ShouldBe $p.LegacyScriptPath (Join-Path (Join-Path '/tmp/lad' 'SnipIT') 'SnipIT.ps1')
    ShouldBe $p.Marker          (Join-Path (Join-Path '/tmp/lad' 'SnipIT') '.installed')
    ShouldBe $p.DesktopShortcut (Join-Path '/tmp/d' 'SnipIT.lnk')
    ShouldBe $p.StartupShortcut (Join-Path '/tmp/s' 'SnipIT.lnk')
}

It 'points the script path at the running script, not at the app folder' {
    $running = [System.IO.Path]::GetFullPath((Join-Path ([IO.Path]::GetTempPath()) 'elsewhere/SnipIT.ps1'))
    $p = Get-InstallPaths -LocalAppData '/tmp/lad' -DesktopDir '/tmp/d' -StartupDir '/tmp/s' `
        -ScriptPath $running
    ShouldBe $p.ScriptPath $running
    ShouldBeTrue ($p.ScriptPath -ne $p.LegacyScriptPath)
}
It 'has no script path when there is no script file on disk' {
    foreach ($none in $null, '') {
        $p = Get-InstallPaths -LocalAppData '/tmp/lad' -ScriptPath $none
        ShouldBe $p.ScriptPath $null
    }
}

Describe 'Remove-SnipLegacyScriptCopy'
function New-LegacyCopyCase {
    $root = Join-Path ([IO.Path]::GetTempPath()) ('snipit-legacy-' + [guid]::NewGuid())
    $paths = Get-InstallPaths -LocalAppData $root
    New-Item -ItemType Directory -Force -Path $paths.AppDir | Out-Null
    Set-Content -LiteralPath $paths.LegacyScriptPath -Value '# old copy'
    [pscustomobject]@{ Root = $root; Paths = $paths; Log = [Collections.Generic.List[string]]::new() }
}
It 'deletes the old copy when another script is running, and logs one line' {
    $case = New-LegacyCopyCase
    try {
        $other = Join-Path $case.Root 'Downloads/SnipIT.ps1'
        $log = $case.Log
        ShouldBeTrue (Remove-SnipLegacyScriptCopy -Paths $case.Paths -RunningScriptPath $other `
            -Log { param($m) $log.Add($m) }.GetNewClosure())
        ShouldBeFalse (Test-Path -LiteralPath $case.Paths.LegacyScriptPath)
        ShouldBe $log.Count 1
        # Idempotent: nothing left, nothing logged.
        ShouldBeFalse (Remove-SnipLegacyScriptCopy -Paths $case.Paths -RunningScriptPath $other `
            -Log { param($m) $log.Add($m) }.GetNewClosure())
        ShouldBe $log.Count 1
    } finally { Remove-Item -LiteralPath $case.Root -Recurse -Force -ErrorAction SilentlyContinue }
}
It 'leaves the file alone when it is the running script, whatever the casing' {
    $case = New-LegacyCopyCase
    try {
        $log = $case.Log
        $spelling = $case.Paths.LegacyScriptPath.ToUpperInvariant()
        $same = if ($IsWindows) { $spelling } else { $case.Paths.LegacyScriptPath }
        ShouldBeFalse (Remove-SnipLegacyScriptCopy -Paths $case.Paths -RunningScriptPath $same `
            -Log { param($m) $log.Add($m) }.GetNewClosure())
        ShouldBeTrue (Test-Path -LiteralPath $case.Paths.LegacyScriptPath)
        ShouldBe $log.Count 0
    } finally { Remove-Item -LiteralPath $case.Root -Recurse -Force -ErrorAction SilentlyContinue }
}
It 'keeps the old copy when there is no running script file to point shortcuts at' {
    $case = New-LegacyCopyCase
    try {
        ShouldBeFalse (Remove-SnipLegacyScriptCopy -Paths $case.Paths -RunningScriptPath $null `
            -Log { param($m) throw 'unexpected log' })
        ShouldBeTrue (Test-Path -LiteralPath $case.Paths.LegacyScriptPath)
    } finally { Remove-Item -LiteralPath $case.Root -Recurse -Force -ErrorAction SilentlyContinue }
}
It 'never throws when the delete fails' {
    $case = New-LegacyCopyCase
    try {
        # A directory at the legacy path cannot be removed as a file.
        Remove-Item -LiteralPath $case.Paths.LegacyScriptPath -Force
        New-Item -ItemType Directory -Path $case.Paths.LegacyScriptPath | Out-Null
        ShouldBeFalse (Remove-SnipLegacyScriptCopy -Paths $case.Paths `
            -RunningScriptPath (Join-Path $case.Root 'x/SnipIT.ps1') -Log { param($m) throw 'log failed too' })
    } finally { Remove-Item -LiteralPath $case.Root -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'Get-SnipHostPath'
It 'uses pwsh.exe from $PSHOME when PowerShell runs inside dotnet.exe' {
    ShouldBe (Get-SnipHostPath -ProcessPath 'C:\Program Files\dotnet\dotnet.exe') (Join-Path $PSHOME 'pwsh.exe')
}
It 'returns the process path unchanged when it is pwsh.exe' {
    ShouldBe (Get-SnipHostPath -ProcessPath 'C:\Program Files\PowerShell\7\pwsh.exe') 'C:\Program Files\PowerShell\7\pwsh.exe'
}

Describe 'Get-ShortcutArguments'
It 'builds the launcher arg string with the script path quoted' {
    $a = Get-ShortcutArguments -ScriptPath 'C:\Users\x\AppData\Local\SnipIT\SnipIT.ps1'
    ShouldBeTrue ($a -match '-NoProfile')
    ShouldBeTrue ($a -match '-WindowStyle Hidden')
    ShouldBeTrue ($a -match '-Sta')
    ShouldBeTrue ($a -match '-File "C:\\Users\\x\\AppData\\Local\\SnipIT\\SnipIT.ps1"')
}

Describe 'Test-SnipShortcutCurrent'
function New-TestShortcut {
    param([hashtable]$With = @{}, [string[]]$Without = @(), [switch]$AsHashtable)
    $fields = @{
        TargetPath   = 'C:\Program Files\PowerShell\7\pwsh.exe'
        Arguments    = '-NoProfile -WindowStyle Hidden -Sta -File "C:\App\SnipIT.ps1"'
        IconLocation = 'C:\App\SnipIT.ico,0'
    }
    foreach ($key in $With.Keys) { $fields[$key] = $With[$key] }
    foreach ($key in $Without) { $fields.Remove($key) }
    if ($AsHashtable) { $fields } else { [pscustomobject]$fields }
}
It 'reports current only when every managed field and the artwork stamp match' {
    # The stamp: same target, arguments and .ico path but new artwork inside the
    # .ico; without it the Desktop keeps Explorer's cached bitmap.
    $stampA = Get-SnipShortcutDescription -IconStamp ('a' * 64)
    $stampB = Get-SnipShortcutDescription -IconStamp ('b' * 64)
    ForEachCase @(
        @{ Name = 'no shortcut yet'; Existing = $null; Expected = $false }
        @{ Name = 'every field matches'; Existing = (New-TestShortcut); Expected = $true }
        @{ Name = 'target executable moved'; Expected = $false
           Existing = (New-TestShortcut -With @{ TargetPath = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' }) }
        @{ Name = 'script argument points elsewhere'; Expected = $false
           Existing = (New-TestShortcut -With @{ Arguments = '-NoProfile -WindowStyle Hidden -Sta -File "C:\Old\SnipIT.ps1"' }) }
        @{ Name = 'icon location drifted'; Expected = $false
           Existing = (New-TestShortcut -With @{ IconLocation = 'C:\App\Old.ico,0' }) }
        @{ Name = 'case and surrounding whitespace ignored'; Expected = $true
           Existing = (New-TestShortcut -With @{ TargetPath = '  c:\program files\powershell\7\PWSH.EXE  '; IconLocation = 'c:\app\snipit.ico,0' }) }
        @{ Name = 'empty desired field is unmanaged'; Expected = $true
           Desired = (New-TestShortcut -With @{ IconLocation = '' })
           Existing = (New-TestShortcut -With @{ IconLocation = ',0' }) }
        @{ Name = 'existing lacks a managed field'; Expected = $false
           Existing = (New-TestShortcut -Without IconLocation) }
        @{ Name = 'hashtable snapshot'; Existing = (New-TestShortcut -AsHashtable); Expected = $true }
        @{ Name = 'only the artwork stamp drifted'; Expected = $false
           Desired = (New-TestShortcut -With @{ Description = $stampA })
           Existing = (New-TestShortcut -With @{ Description = $stampB }) }
        @{ Name = 'artwork stamp still matches'; Expected = $true
           Desired = (New-TestShortcut -With @{ Description = $stampA })
           Existing = (New-TestShortcut -With @{ Description = $stampA }) }
        @{ Name = 'older shortcut carries no stamp'; Expected = $false
           Desired = (New-TestShortcut -With @{ Description = $stampA })
           Existing = (New-TestShortcut -With @{ Description = 'SnipIT - professional snipping tool' }) }
    ) {
        param($c)
        $desired = if ($c.Desired) { $c.Desired } else { New-TestShortcut }
        ShouldBe ([bool](Test-SnipShortcutCurrent -Existing $c.Existing -Desired $desired)) $c.Expected
    }
}

Describe 'Get-SnipShortcutDescription'
It 'folds the icon hash in, trimmed, lowercased and cut to 16 characters' {
    $plain = 'SnipIT - professional snipping tool'
    ShouldBe (Get-SnipShortcutDescription) $plain
    ForEachCase @(
        @('', $plain), @('   ', $plain),
        @('037CB62B5A3D6E7F0A4F160498DEFDE78D13D1764CE67E49CDA73239A0CE0161', "$plain (icon 037cb62b5a3d6e7f)"),
        @('  abcdef0123456789  ', "$plain (icon abcdef0123456789)"),
        @('abc123', "$plain (icon abc123)")
    ) { param($c) ShouldBe (Get-SnipShortcutDescription -IconStamp $c[0]) $c[1] }
    ShouldBeTrue ((Get-SnipShortcutDescription -IconStamp ('a' * 64)) -ne
        (Get-SnipShortcutDescription -IconStamp ('b' * 64)))
}

Describe 'Get-SnipShortcutField'
It 'normalizes null, missing, and whitespace values to empty string' {
    ShouldBe (Get-SnipShortcutField -Source $null -Name 'TargetPath') ''
    ShouldBe (Get-SnipShortcutField -Source ([pscustomobject]@{ A = 1 }) -Name 'TargetPath') ''
    ShouldBe (Get-SnipShortcutField -Source ([pscustomobject]@{ TargetPath = $null }) -Name 'TargetPath') ''
    ShouldBe (Get-SnipShortcutField -Source ([pscustomobject]@{ TargetPath = "  `t " }) -Name 'TargetPath') ''
}
It 'trims a present value' {
    ShouldBe (Get-SnipShortcutField -Source ([pscustomobject]@{ Arguments = '  -Sta  ' }) -Name 'Arguments') '-Sta'
}

Describe 'Resolve-SaveImagePath'
It 'keeps an image extension the user typed and otherwise applies the filter''s' {
    ForEachCase @(
        # path, filter, expected (case-sensitive wildcard)
        @('/tmp/a.png', 'Png', '/tmp/a.png'), @('/tmp/a.jpg', 'Png', '/tmp/a.jpg'),
        @('/tmp/a.jpeg', 'Jpeg', '/tmp/a.jpeg'), @('/tmp/a.PNG', 'Jpeg', '/tmp/a.PNG'),
        @('/tmp/a.txt', 'Png', '*a.png'), @('/tmp/a.txt', 'Jpeg', '*a.jpg'),
        @('/tmp/a.txt', 'Bmp', '*a.bmp'), @('/tmp/a', 'Png', '*a.png'),
        @('/tmp/sub/foo.txt', 'Bmp', '*sub*foo.bmp')
    ) {
        param($c)
        $path = Resolve-SaveImagePath -Path $c[0] -FilterFormat $c[1]
        if ($path -cnotlike $c[2]) { throw "Expected '$($c[2])' but got '$path'" }
    }
}

Describe 'Resolve-SaveDialogTarget (no silent overwrite after extension correction)'
It 'asks again when foo.txt is corrected onto an existing foo.png' {
    $seen = [System.Collections.ArrayList]::new()
    $target = Resolve-SaveDialogTarget -DialogPath '/tmp/sub/foo.txt' -FilterIndex 1 -TestPath {
        param($candidate) [void]$seen.Add($candidate); $true
    }.GetNewClosure()
    ShouldBeTrue ($target.Path -like '*sub*foo.png')
    ShouldBe $target.Format 'Png'
    ShouldBeTrue $target.Changed
    ShouldBeTrue $target.NeedsConfirmation
    ShouldBe $seen.Count 1
    ShouldBe $seen[0] $target.Path
}
It 'saves a corrected name directly when nothing is there to overwrite' {
    $target = Resolve-SaveDialogTarget -DialogPath '/tmp/foo.txt' -FilterIndex 2 -TestPath { $false }
    ShouldBeTrue ($target.Path.EndsWith('foo.jpg'))
    ShouldBe $target.Format 'Jpeg'
    ShouldBeTrue $target.Changed
    ShouldBeFalse $target.NeedsConfirmation
}
It 'trusts the dialog for a name it confirmed unchanged, existing or not' {
    $probed = @{ Count = 0 }
    $target = Resolve-SaveDialogTarget -DialogPath '/tmp/foo.bmp' -FilterIndex 1 -TestPath {
        $probed.Count++; $true
    }.GetNewClosure()
    ShouldBe $target.Path '/tmp/foo.bmp'
    ShouldBe $target.Format 'Bmp'
    ShouldBeFalse $target.Changed
    ShouldBeFalse $target.NeedsConfirmation
    ShouldBe $probed.Count 0
}
It 'maps the filter index to the corrected extension' {
    $never = { $false }
    ShouldBeTrue ((Resolve-SaveDialogTarget -DialogPath '/tmp/a.txt' -FilterIndex 3 -TestPath $never).Path.EndsWith('a.bmp'))
    ShouldBeTrue ((Resolve-SaveDialogTarget -DialogPath '/tmp/a.txt' -FilterIndex 9 -TestPath $never).Path.EndsWith('a.png'))
}

Describe 'Get-SnipShortErrorReason'
It 'reports the innermost exception message on one line' {
    $inner = [System.IO.IOException]::new("Disk`r`nfull")
    $outer = [System.Management.Automation.MethodInvocationException]::new('Exception calling "Save"', $inner)
    $record = [System.Management.Automation.ErrorRecord]::new($outer, 'x', 'WriteError', $null)
    ShouldBe (Get-SnipShortErrorReason -ErrorRecord $record) 'Disk full'
}
It 'truncates long reasons with an ellipsis' {
    $reason = Get-SnipShortErrorReason -ErrorRecord ([Exception]::new('x' * 200)) -MaxLength 20
    ShouldBe $reason.Length 20
    ShouldBeTrue ($reason.EndsWith([string][char]0x2026))
}
It 'never returns an empty reason' {
    ShouldBe (Get-SnipShortErrorReason -ErrorRecord $null) 'Unknown error'
}

Describe 'Get-SnipSaveDialogDefaults'
$saveDialogStamp = [datetime]'2026-04-15T02:46:12'
It 'names the file and picks the filter from the saved format, PNG when unknown' {
    ForEachCase @(@('Png', 'png', 1), @('Jpeg', 'jpg', 2), @('Bmp', 'bmp', 3), @('Tiff', 'png', 1)) {
        param($c)
        $d = Get-SnipSaveDialogDefaults -Now $saveDialogStamp `
            -Settings ([pscustomobject]@{ SaveFolder = '/tmp/bench'; SaveFormat = $c[0] })
        ShouldBe $d.InitialDirectory '/tmp/bench'
        ShouldBe $d.FileName "snip-20260415-024612.$($c[1])"
        ShouldBe $d.FilterIndex $c[2]
    }
}
It 'falls back to Pictures\Snips when the folder is blank or the settings are missing' {
    $snips = Join-Path '/tmp/pics' 'Snips'
    ForEachCase @(
        @{ Name = 'blank folder'; Pictures = '/tmp/pics'; Folder = $snips
           Settings = [pscustomobject]@{ SaveFolder = '   '; SaveFormat = 'Png' } }
        @{ Name = 'no settings'; Settings = $null; Pictures = '/tmp/pics'; Folder = $snips }
        @{ Name = 'no save properties'; Settings = [pscustomobject]@{ Version = 1 }; Pictures = '/tmp/pics'; Folder = $snips }
        @{ Name = 'no pictures folder known'; Settings = $null; Pictures = ''; Folder = 'Snips' }
    ) {
        param($c)
        $d = Get-SnipSaveDialogDefaults -Settings $c.Settings -Now $saveDialogStamp -PicturesDir $c.Pictures
        ShouldBe $d.InitialDirectory $c.Folder
        ShouldBe $d.FileName 'snip-20260415-024612.png'
        ShouldBe $d.FilterIndex 1
    }
}
It 'matches the format the resolver would keep for the generated name' {
    $settings = [pscustomobject]@{ SaveFolder = '/tmp/bench'; SaveFormat = 'Jpeg' }
    $d = Get-SnipSaveDialogDefaults -Settings $settings -Now $saveDialogStamp
    $path = Join-Path $d.InitialDirectory $d.FileName
    ShouldBe (Resolve-SaveImagePath -Path $path -FilterFormat 'Jpeg') $path
    ShouldBe (Get-ImageFormatNameFromPath $path) 'Jpeg'
}

Describe 'Get-SnipZoomAnchoredOffset'
It 'moves the offset by how far the zoomed pixel lands from the cursor' {
    # Image pixel (300, 200) at 2x sits (600, 400) past the image origin;
    # with the origin at (16, 16) in the scroller (the mat padding) and the
    # cursor at (400, 300), the offset must grow by 616-400 and 416-300.
    $o = Get-SnipZoomAnchoredOffset -ImageX 300 -ImageY 200 -NewScale 2 `
        -ImageOriginX 16 -ImageOriginY 16 -CursorX 400 -CursorY 300 `
        -OffsetX 0 -OffsetY 0 -ExtentWidth 2000 -ExtentHeight 1500 `
        -ViewportWidth 800 -ViewportHeight 600
    ShouldBe $o.X 216.0; ShouldBe $o.Y 116.0
}
It 'accounts for an already scrolled viewport and a centring offset' {
    # Origin is where pixel 0,0 sits in the scroller right now, so a scrolled
    # view reports a negative origin; the anchored offset is still absolute.
    $o = Get-SnipZoomAnchoredOffset -ImageX 100 -ImageY 50 -NewScale 1.5 `
        -ImageOriginX -284 -ImageOriginY -84 -CursorX 120 -CursorY 90 `
        -OffsetX 300 -OffsetY 100 -ExtentWidth 3000 -ExtentHeight 2000 `
        -ViewportWidth 1000 -ViewportHeight 700
    ShouldBe $o.X 46.0; ShouldBe $o.Y 1.0
}
It 'leaves the offset alone when the pixel is already under the cursor' {
    $o = Get-SnipZoomAnchoredOffset -ImageX 40 -ImageY 30 -NewScale 2 `
        -ImageOriginX 20 -ImageOriginY 10 -CursorX 100 -CursorY 70 `
        -OffsetX 77 -OffsetY 88 -ExtentWidth 4000 -ExtentHeight 3000 `
        -ViewportWidth 800 -ViewportHeight 600
    ShouldBe $o.X 77.0; ShouldBe $o.Y 88.0
}
It 'clamps to the scrollable range' {
    $low = Get-SnipZoomAnchoredOffset -ImageX 0 -ImageY 0 -NewScale 4 `
        -ImageOriginX 16 -ImageOriginY 16 -CursorX 500 -CursorY 400 `
        -OffsetX 0 -OffsetY 0 -ExtentWidth 4000 -ExtentHeight 3000 `
        -ViewportWidth 800 -ViewportHeight 600
    ShouldBe $low.X 0.0; ShouldBe $low.Y 0.0
    $high = Get-SnipZoomAnchoredOffset -ImageX 999 -ImageY 999 -NewScale 4 `
        -ImageOriginX 16 -ImageOriginY 16 -CursorX 0 -CursorY 0 `
        -OffsetX 0 -OffsetY 0 -ExtentWidth 4000 -ExtentHeight 3000 `
        -ViewportWidth 800 -ViewportHeight 600
    ShouldBe $high.X 3200.0; ShouldBe $high.Y 2400.0
    # Image smaller than the viewport: nothing to scroll.
    $fits = Get-SnipZoomAnchoredOffset -ImageX 50 -ImageY 50 -NewScale 0.5 `
        -ImageOriginX 300 -ImageOriginY 200 -CursorX 10 -CursorY 10 `
        -OffsetX 0 -OffsetY 0 -ExtentWidth 800 -ExtentHeight 600 `
        -ViewportWidth 800 -ViewportHeight 600
    ShouldBe $fits.X 0.0; ShouldBe $fits.Y 0.0
}

Describe 'New-SnipEditorSnapshot annotation list'
It 'returns an empty ArrayList for null input' {
    $r = (New-SnipEditorSnapshot -Annotations $null).Annotations
    ShouldBe $r.Count 0
}
It 'returns an empty ArrayList for an empty input' {
    $r = (New-SnipEditorSnapshot -Annotations @()).Annotations
    ShouldBe $r.Count 0
}
It 'rejects the retired Type/X/Y/W/H annotation shape' {
    $retired = [pscustomobject]@{ Type='rect'; Color='red'; X=5; Y=5; W=50; H=50; Text=$null; FontSize=0 }
    $message = try { New-SnipEditorSnapshot -Annotations @($retired) | Out-Null; '' } catch { $_.Exception.Message }
    ShouldBeTrue ($message -like '*must own a Kind and a Geometry*')
}
It 'undo-then-redo round trip: a sequence of copies yields identical content' {
    $original = @(
        New-SnipAnnotation -Kind Highlight -Geometry ([pscustomobject]@{
            Type='Bounds'; X=1; Y=2; Width=3; Height=4 }) -Color yellow -StrokeWidth 1 `
            -Opacity 1 -Properties ([ordered]@{}) -Z 0
        New-SnipAnnotation -Kind Text -Geometry ([pscustomobject]@{
            Type='TextBounds'; X=5; Y=6; Width=7; Height=8 }) -Color red -StrokeWidth 1 `
            -Opacity 1 -Properties ([ordered]@{ Text='hi'; FontSize=16 }) -Z 0
    )
    $snap1 = (New-SnipEditorSnapshot -Annotations $original).Annotations      # undo entry
    $snap2 = (New-SnipEditorSnapshot -Annotations $snap1).Annotations         # redo entry after "undo"
    $snap3 = (New-SnipEditorSnapshot -Annotations $snap2).Annotations         # restored after "redo"
    ShouldBe $snap3.Count 2
    ShouldBe $snap3[0].Geometry.X 1
    ShouldBe $snap3[1].Properties.Text 'hi'
    ShouldBe $snap3[0].Id $original[0].Id
    ShouldBe $snap3[1].Id $original[1].Id
    ShouldBeFalse ([object]::ReferenceEquals($snap1, $snap3))
}

Describe 'Get-ClampedAnnotationRect'
It 'pulls a rect inside the bitmap and keeps it at least 1x1' {
    ForEachCase @(
        # x, y, width, height, bitmap width, height, expected x,y,width,height
        @(10, 20, 100, 50,     1920, 1080, '10,20,100,50'),
        @(-5, -10, 100, 80,    1920, 1080, '0,0,*,*'),
        @(2500, 10, 50, 50,    1920, 1080, '1919,*,*,*'),
        @(100, 100, 5000, 50,  1920, 1080, '*,*,1820,*'),
        @(100, 100, 50, 5000,  1920, 1080, '*,*,*,980'),
        @(2000, 2000, 10, 10,  1920, 1080, '1919,1079,1,1'),
        @(0, 0, 10, 10,        1, 1,       '0,0,1,1')
    ) {
        param($c)
        $r = Get-ClampedAnnotationRect -X $c[0] -Y $c[1] -Width $c[2] -Height $c[3] `
            -BitmapWidth $c[4] -BitmapHeight $c[5]
        $actual = "$($r.X),$($r.Y),$($r.Width),$($r.Height)"
        if ($actual -notlike $c[6]) { throw "Expected '$($c[6])' but got '$actual'" }
    }
}

Describe 'Get-TrimmedRecent'
It 'returns the input unchanged when under the cap' {
    $r = Get-TrimmedRecent -Items @('c','b','a') -MaxDepth 10
    ShouldBe $r.Count 3
    ShouldBe $r[0] 'c'
}
It 'trims to the top N most recent when over cap' {
    # Stack.ToArray() returns most-recent-first. Use a fixture that lets us
    # assert the invariant (newest kept, oldest dropped) without coupling
    # to the exact index positions of the kept items.
    $newestFirst = @('newest','middle2','middle1','oldest')
    $r = Get-TrimmedRecent -Items $newestFirst -MaxDepth 2
    ShouldBe $r.Count 2
    ShouldBeTrue  ($r -contains 'newest')
    ShouldBeFalse ($r -contains 'oldest')
}
It 'returns empty array for null input' {
    $r = Get-TrimmedRecent -Items $null
    ShouldBe $r.Count 0
}
It 'handles empty array' {
    $r = Get-TrimmedRecent -Items @() -MaxDepth 5
    ShouldBe $r.Count 0
}
It 'exactly-at-cap returns the whole set' {
    $r = Get-TrimmedRecent -Items (1..100) -MaxDepth 100
    ShouldBe $r.Count 100
}

# Was 'Get-CropBounds DPI scenarios', which named a function that took no DPI
# and applied no scale — two translation tests wearing a DPI label. These
# exercise the transform that really does carry the scale.
Describe 'Mixed-DPI viewport scenarios'
It 'maps a point on a 150% 4K monitor right of a 100% laptop panel' {
    $layouts = @(Get-SnipMonitorLayouts -MonitorDescriptors @(
        [pscustomobject]@{ Id='laptop'; X=0; Y=0; Width=1920; Height=1080
            DpiX=96; DpiY=96; IsPrimary=$true },
        [pscustomobject]@{ Id='uhd'; X=1920; Y=0; Width=3840; Height=2160
            DpiX=144; DpiY=144; IsPrimary=$false }))
    ShouldBe $layouts[1].ScaleX 1.5
    ShouldBe $layouts[1].DipWidth 2560
    $dip = ConvertTo-SnipDipPoint -PhysicalX 2520 -PhysicalY 900 `
        -MonitorPhysicalX $layouts[1].PhysicalX -MonitorPhysicalY $layouts[1].PhysicalY `
        -ScaleX $layouts[1].ScaleX -ScaleY $layouts[1].ScaleY
    ShouldBe $dip.X 400
    ShouldBe $dip.Y 600
}
It 'maps a point on a monitor mounted above a negative-origin primary' {
    $layouts = @(Get-SnipMonitorLayouts -MonitorDescriptors @(
        [pscustomobject]@{ Id='above'; X=0; Y=-1080; Width=1920; Height=1080
            DpiX=120; DpiY=120; IsPrimary=$false },
        [pscustomobject]@{ Id='primary'; X=0; Y=0; Width=1920; Height=1080
            DpiX=96; DpiY=96; IsPrimary=$true }))
    $dip = ConvertTo-SnipDipPoint -PhysicalX 100 -PhysicalY -200 `
        -MonitorPhysicalX $layouts[0].PhysicalX -MonitorPhysicalY $layouts[0].PhysicalY `
        -ScaleX $layouts[0].ScaleX -ScaleY $layouts[0].ScaleY
    ShouldBe $dip.X 80
    ShouldBe $dip.Y 704
    $physical = ConvertTo-SnipPhysicalPoint -DipX $dip.X -DipY $dip.Y `
        -MonitorPhysicalX $layouts[0].PhysicalX -MonitorPhysicalY $layouts[0].PhysicalY `
        -ScaleX $layouts[0].ScaleX -ScaleY $layouts[0].ScaleY
    ShouldBe $physical.X 100
    ShouldBe $physical.Y -200
}

Describe 'Test-IsSelfWindowHandle (capture-exclusion regression)'
It 'matches only a non-zero handle that is in the self set' {
    $several = @([IntPtr]::new(1), [IntPtr]::new(2), [IntPtr]::new(3))
    $withBlanks = @($null, [IntPtr]::Zero, [IntPtr]::new(7))
    ForEachCase @(
        @{ Name = 'IntPtr zero'; Hwnd = [IntPtr]::Zero; Self = @([IntPtr]::new(5)); Expected = $false }
        @{ Name = 'untyped zero'; Hwnd = 0; Self = @(5); Expected = $false }
        @{ Name = 'untyped zero entry is ignored'; Hwnd = 7; Self = @(0, 7); Expected = $true }
        @{ Name = 'untyped zero against a zero entry'; Hwnd = 0; Self = @(0); Expected = $false }
        @{ Name = 'null handle'; Hwnd = $null; Self = @([IntPtr]::new(5)); Expected = $false }
        @{ Name = 'null self set'; Hwnd = [IntPtr]::new(42); Self = $null; Expected = $false }
        @{ Name = 'empty self set'; Hwnd = [IntPtr]::new(42); Self = @(); Expected = $false }
        @{ Name = 'single matching entry'; Hwnd = [IntPtr]::new(42); Self = @([IntPtr]::new(42)); Expected = $true }
        @{ Name = 'one of several'; Hwnd = [IntPtr]::new(2); Self = $several; Expected = $true }
        @{ Name = 'none of several'; Hwnd = [IntPtr]::new(99); Self = $several; Expected = $false }
        @{ Name = 'null and zero entries are ignored'; Hwnd = [IntPtr]::new(7); Self = $withBlanks; Expected = $true }
        @{ Name = 'zero against null and zero entries'; Hwnd = [IntPtr]::Zero; Self = $withBlanks; Expected = $false }
    ) {
        param($c)
        ShouldBe ([bool](Test-IsSelfWindowHandle -Hwnd $c.Hwnd -SelfWindowHandles $c.Self)) $c.Expected
    }
}

Describe 'Resolve-WindowCaptureTarget (capture-exclusion regression)'
It 'captures an external foreground and never a SnipIT window or a zero handle' {
    # The fallback is the last external window: the widget "Window" / tray
    # "Active window" click itself made SnipIT the foreground.
    $self = [IntPtr]::new(111); $target = [IntPtr]::new(777); $last = [IntPtr]::new(4242)
    ForEachCase @(
        @{ Name = 'zero foreground'; Foreground = [IntPtr]::Zero; Self = @([IntPtr]::new(5)); Expected = $null }
        @{ Name = 'untyped zero foreground'; Foreground = 0; Self = @(5); Expected = $null }
        @{ Name = 'SnipIT foreground'; Foreground = $self; Self = @($self); Expected = $null }
        @{ Name = 'foreground in a larger self set'; Foreground = [IntPtr]::new(20)
           Self = @([IntPtr]::new(10), [IntPtr]::new(20), [IntPtr]::new(30)); Expected = $null }
        @{ Name = 'external foreground'; Foreground = $target; Self = @($self); Expected = $target }
        @{ Name = 'empty self set'; Foreground = $target; Self = @(); Expected = $target }
        @{ Name = 'nothing registered yet'; Foreground = $target; Self = $null; Expected = $target }
        @{ Name = 'falls back from SnipIT'; Foreground = $self; Self = @($self); Fallback = $last; Expected = $last }
        @{ Name = 'falls back from an unregistered SnipIT window'; Foreground = [IntPtr]::new(222); Self = @()
           Fallback = $last; ForegroundIsSelf = $true; Expected = $last }
        @{ Name = 'falls back from no foreground'; Foreground = [IntPtr]::Zero; Fallback = $last; Expected = $last }
        @{ Name = 'external foreground beats the fallback'; Foreground = $target; Self = @($self); Fallback = $last; Expected = $target }
        @{ Name = 'never falls back to SnipIT'; Foreground = $self; Self = @($self); Fallback = $self; Expected = $null }
        @{ Name = 'never falls back to zero'; Foreground = $self; Self = @($self); Fallback = [IntPtr]::Zero; Expected = $null }
    ) {
        param($c)
        $arguments = @{ ForegroundHwnd = $c.Foreground }
        if ($c.ContainsKey('Self')) { $arguments.SelfWindowHandles = $c.Self }
        if ($c.ContainsKey('Fallback')) { $arguments.FallbackHwnd = $c.Fallback }
        if ($c.ForegroundIsSelf) { $arguments.ForegroundIsSelf = $true }
        $r = Resolve-WindowCaptureTarget @arguments
        if ($null -eq $c.Expected) { ShouldBeTrue ($null -eq $r) } else { ShouldBe $r $c.Expected }
    }
}

function ShouldThrowType {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [scriptblock]$Body,
        [Parameter(Mandatory)] [type]$ExceptionType
    )

    $caught = $null
    try {
        & $Body
    } catch {
        $caught = $_.Exception
    }
    if ($null -eq $caught) {
        throw "Expected exception '$($ExceptionType.FullName)' but no exception was thrown"
    }

    $current = $caught
    while ($null -ne $current -and -not ($current -is $ExceptionType)) {
        $current = $current.InnerException
    }
    if ($null -eq $current) {
        throw "Expected exception '$($ExceptionType.FullName)' but got '$($caught.GetType().FullName)'"
    }
}

Describe 'Approved theme and settings contracts'
It 'rejects malformed contrast colors' {
    ShouldThrowType -Body {
        Get-SnipContrastRatio -Foreground '#FFF' -Background '#000000' | Out-Null
    } -ExceptionType ([ArgumentException])
}

Describe 'Root wiring a portable load cannot run'
# The hotkey callback, the tray/widget submit adapter, Preview's New closure,
# the WinForms colour opt-in and the windows' XAML only execute in a real
# launch, so their source text is the one place a test can see them.
$script:SnipITFlatSource = (Get-Content -Raw -LiteralPath $scriptUnderTest) -replace '\s*`\r?\n\s*', ' '
It 'sends the hotkey, the utility surfaces and Preview New through the coordinator' {
    foreach ($call in
        'Request-SnipCapture -Coordinator $script:CaptureCoordinator -Mode Smart -Source Hotkey',
        'Request-SnipCapture -Coordinator $utilityState.Coordinator -Mode $Mode -Delay $Delay -Source $Source -MonitorId $MonitorId',
        'Request-SnipCapture -Coordinator $coordinatorForPreview -Mode Smart -Source PreviewNew') {
        if (-not $script:SnipITFlatSource.Contains($call)) { throw "SnipIT.ps1 no longer makes: $call" }
    }
}
It 'carries exactly one well-formed Last updated stamp in its header' {
    $stamps = @([regex]::Matches($script:SnipITFlatSource, '(?m)^\s*Last updated: (\d{4}-\d{2}-\d{2} \d{2}:\d{2}) UTC\s*$'))
    ShouldBe @([regex]::Matches($script:SnipITFlatSource, 'Last updated:')).Count 1
    ShouldBe $stamps.Count 1
    $parsed = [datetime]::MinValue
    ShouldBeTrue ([datetime]::TryParseExact($stamps[0].Groups[1].Value, 'yyyy-MM-dd HH:mm',
        [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$parsed))
}
It 'opts WinForms into its colour mode before the first form exists' {
    # WinForms latches its palette when the first control is created.
    $optIn = $script:SnipITFlatSource.IndexOf('[void](Enable-SnipWinFormsColorMode)', [StringComparison]::Ordinal)
    $firstForm = $script:SnipITFlatSource.IndexOf('New-Object System.Windows.Forms.Form', [StringComparison]::Ordinal)
    ShouldBeTrue ($optIn -gt 0)
    ShouldBeTrue ($optIn -lt $firstForm)
}
It 'names Snip* theme keys only for tokens that exist, and only one function publishes them' {
    # Surfaces may reference Snip<Token>Brush / Snip<Token>Color keys, but each
    # one has to be a real token, and Register-SnipDarkroomResources is the only
    # writer: no stray Resources['Snip...'] assignment anywhere else.
    $referenced = [regex]::Matches($script:SnipITFlatSource,
        "(?:(?:Dynamic|Static)Resource\s+|['""])(Snip(?<token>[A-Za-z0-9]+?)(?:Brush|Color))\b")
    ShouldBeTrue ($referenced.Count -gt 0)
    foreach ($match in $referenced) {
        $token = $match.Groups['token'].Value
        if (-not $script:SnipDarkroomTokens.Contains($token)) {
            throw "SnipIT.ps1 references '$($match.Groups[1].Value)', which is not a Darkroom token"
        }
    }
    ShouldBeFalse ($script:SnipITFlatSource -match "Resources\['Snip")
    ShouldBeTrue ($script:SnipITFlatSource -match 'function Register-SnipDarkroomResources')
}

Describe 'Get-SnipDarkroomPalette'
It 'returns every Darkroom token with its hardened value' {
    $palette = Get-SnipDarkroomPalette
    $expected = [ordered]@{
        Mat = '#16171A'; Chrome = '#1E1F23'; Panel = '#25262B'; Raised = '#303137'
        Hover = '#3A3B42'; Line = '#4A4C55'; Ink = '#ECECEE'; Ink2 = '#A6A7AE'
        Ink3 = '#9799A2'; Disabled = '#62646C'; Accent = '#4FD1E8'
        OnAccent = '#0B2A30'; AccentDim = '#25383F'; Mark = '#F2445A'
        Highlight = '#80FFD60A'; Error = '#FF99A4'; Success = '#6CCB5F'
    }
    ShouldBe (@($palette.psobject.Properties.Name) -join ',') (@($expected.Keys) -join ',')
    foreach ($entry in $expected.GetEnumerator()) {
        ShouldBe $palette.($entry.Key) $entry.Value
    }
}
It 'hands out a copy, so a caller cannot repaint the app' {
    $palette = Get-SnipDarkroomPalette
    $palette.Accent = '#000000'
    ShouldBe (Get-SnipDarkroomPalette).Accent '#4FD1E8'
    ShouldBe $script:SnipDarkroomTokens.Accent '#4FD1E8'
}
It 'precomputes AccentDim as the opaque 14 % cyan-over-chrome mix' {
    $palette = Get-SnipDarkroomPalette
    $accent = Get-SnipColorChannels -Color $palette.Accent
    $chrome = Get-SnipColorChannels -Color $palette.Chrome
    $dim = Get-SnipColorChannels -Color $palette.AccentDim
    ShouldBe $dim.A 255
    foreach ($channel in 'R', 'G', 'B') {
        $mixed = 0.14 * $accent.$channel + 0.86 * $chrome.$channel
        if ([math]::Abs($dim.$channel - $mixed) -gt 1) {
            throw "AccentDim.$channel is $($dim.$channel), expected ~$mixed"
        }
    }
}
It 'keeps every chrome surface opaque' {
    $palette = Get-SnipDarkroomPalette
    foreach ($property in $palette.psobject.Properties) {
        # Highlight is the user's highlighter ink over a capture; nothing else
        # may carry an alpha under Citrix.
        if ($property.Name -eq 'Highlight') { continue }
        ShouldBe (Get-SnipColorChannels -Color $property.Value).A 255
    }
}
It 'clears 4.5:1 for every text token on every surface text sits on' {
    $palette = Get-SnipDarkroomPalette
    foreach ($text in 'Ink', 'Ink2', 'Ink3', 'Accent', 'Error', 'Success') {
        foreach ($surface in 'Mat', 'Chrome', 'Panel', 'Raised') {
            $ratio = Get-SnipContrastRatio -Foreground $palette.$text -Background $palette.$surface
            if ($ratio -lt 4.5) { throw "$text on $surface is only $ratio`:1" }
        }
    }
    ShouldBeTrue ((Get-SnipContrastRatio -Foreground $palette.Ink -Background $palette.Hover) -ge 4.5)
    ShouldBeTrue ((Get-SnipContrastRatio -Foreground $palette.Ink -Background $palette.AccentDim) -ge 4.5)
    ShouldBeTrue ((Get-SnipContrastRatio -Foreground $palette.Accent -Background $palette.AccentDim) -ge 4.5)
    ShouldBeTrue ((Get-SnipContrastRatio -Foreground $palette.OnAccent -Background $palette.Accent) -ge 4.5)
}
It 'keeps the hairline visible under compression and the accent a 3:1 component' {
    $palette = Get-SnipDarkroomPalette
    # Line is one token, strong enough to survive lossy encoding on both grounds.
    ShouldBeTrue ((Get-SnipContrastRatio -Foreground $palette.Line -Background $palette.Chrome) -ge 1.6)
    ShouldBeTrue ((Get-SnipContrastRatio -Foreground $palette.Line -Background $palette.Panel) -ge 1.6)
    foreach ($surface in 'Mat', 'Chrome', 'Panel', 'Raised') {
        ShouldBeTrue ((Get-SnipContrastRatio -Foreground $palette.Accent -Background $palette.$surface) -ge 3)
        ShouldBeTrue ((Get-SnipContrastRatio -Foreground $palette.Mark -Background $palette.$surface) -ge 3)
        ShouldBeTrue ((Get-SnipContrastRatio -Foreground $palette.Ink3 -Background $palette.$surface) -ge 3)
    }
}
It 'steps the surfaces up from the mat in order' {
    $palette = Get-SnipDarkroomPalette
    $luma = { param($hex) $c = Get-SnipColorChannels -Color $hex; 0.299 * $c.R + 0.587 * $c.G + 0.114 * $c.B }
    $ladder = 'Mat', 'Chrome', 'Panel', 'Raised', 'Hover', 'Line', 'Disabled', 'Ink3', 'Ink2', 'Ink'
    for ($index = 1; $index -lt $ladder.Count; $index++) {
        if ((& $luma $palette.($ladder[$index])) -le (& $luma $palette.($ladder[$index - 1]))) {
            throw "$($ladder[$index]) is not lighter than $($ladder[$index - 1])"
        }
    }
}

Describe 'Get-SnipDarkroomResourceKey'
It 'names the brush and colour keys every surface can reference' {
    ShouldBe (Get-SnipDarkroomResourceKey Mat) 'SnipMatBrush'
    ShouldBe (Get-SnipDarkroomResourceKey AccentDim) 'SnipAccentDimBrush'
    ShouldBe (Get-SnipDarkroomResourceKey Ink2 -Kind Color) 'SnipInk2Color'
}
It 'rejects a token that does not exist' {
    ShouldThrowType -Body { Get-SnipDarkroomResourceKey 'Amber' | Out-Null } `
        -ExceptionType ([ArgumentException])
}

Describe 'Darkroom Fluent tables'
# The table entry a Fluent key has -- the group (token) name for a brush or
# colour key, the stop list for a gradient -- or $null when Fluent keeps it.
$script:FluentEntryOf = {
    param([string]$Key)
    foreach ($table in $script:SnipFluentBrushTokens, $script:SnipFluentColorTokens) {
        foreach ($group in $table.GetEnumerator()) {
            if ((-split $group.Value) -contains $Key) { return $group.Key }
        }
    }
    if ($script:SnipFluentGradientTokens.Contains($Key)) { return $script:SnipFluentGradientTokens[$Key] }
    $null
}
It 'lists every Fluent key once, in one table' {
    $seen = @{}
    foreach ($table in $script:SnipFluentBrushTokens, $script:SnipFluentColorTokens) {
        foreach ($group in $table.GetEnumerator()) {
            foreach ($key in -split $group.Value) {
                if ($key -notmatch '^[A-Za-z][A-Za-z0-9]+$') { throw "malformed key '$key'" }
                if ($seen.ContainsKey($key)) { throw "'$key' is listed twice" }
                $seen[$key] = $group.Key
            }
        }
    }
    foreach ($key in $script:SnipFluentGradientTokens.Keys) {
        if ($seen.ContainsKey($key)) { throw "'$key' is listed twice" }
    }
    ShouldBeTrue ($seen.Count -gt 400)
    # A Color key is one of Fluent's palette entries, never a brush.
    foreach ($group in $script:SnipFluentColorTokens.GetEnumerator()) {
        foreach ($key in -split $group.Value) {
            ShouldBeTrue ($key -match 'Color' -and $key -notmatch 'Brush$')
        }
    }
}
It 'names only Darkroom tokens and accent rungs, with an optional alpha' {
    $isToken = {
        param([string]$Spec)
        if ($Spec -notmatch '^(?<token>[A-Za-z0-9]+)(@[0-9A-F]{2})?$') { return $false }
        $script:SnipDarkroomTokens.Contains($Matches.token) -or
            $Matches.token -match '^Accent(Dark|Light)[123]$'
    }
    foreach ($table in $script:SnipFluentBrushTokens, $script:SnipFluentColorTokens) {
        foreach ($name in $table.Keys) {
            if (-not (& $isToken $name)) { throw "group '$name' is not a token" }
        }
    }
    foreach ($entry in $script:SnipFluentGradientTokens.GetEnumerator()) {
        foreach ($stop in -split $entry.Value) {
            if ($stop -ne '-' -and -not (& $isToken $stop)) { throw "$($entry.Key) stop '$stop'" }
        }
    }
}
It 'grounds every window key on the chrome, light mode included' {
    foreach ($key in 'ApplicationBackgroundBrush', 'ApplicationBackgroundColor',
            'ApplicationBackgroundColorDark', 'ApplicationBackgroundColorLight', 'WindowBackground') {
        ShouldBe (& $script:FluentEntryOf $key) 'Chrome'
    }
}
It 'lands Fluent''s opaque surfaces on mat, chrome and panel' {
    ShouldBe (& $script:FluentEntryOf 'SolidBackgroundFillColorBaseAlt') 'Mat'
    ShouldBe (& $script:FluentEntryOf 'SolidBackgroundFillColorBaseBrush') 'Chrome'
    ShouldBe (& $script:FluentEntryOf 'SolidBackgroundFillColorSecondary') 'Chrome'
    foreach ($key in 'FlyoutBackground', 'ContextMenuBackground', 'ToolTipBackground',
            'ComboBoxDropDownBackground', 'SolidBackgroundFillColorTertiary') {
        ShouldBe (& $script:FluentEntryOf $key) 'Panel'
    }
}
It 'resolves translucent control washes to opaque raised and hover greys' {
    ShouldBe (& $script:FluentEntryOf 'ControlFillColorDefault') 'Raised'
    ShouldBe (& $script:FluentEntryOf 'ButtonBackground') 'Raised'
    ShouldBe (& $script:FluentEntryOf 'ButtonBackgroundPointerOver') 'Hover'
    ShouldBe (& $script:FluentEntryOf 'ButtonBackgroundPressed') 'Panel'
    ShouldBe (& $script:FluentEntryOf 'CardBackgroundFillColorDefault') 'Panel'
    # The focused text box drops back to the chrome, the darkest field.
    ShouldBe (& $script:FluentEntryOf 'TextControlBackgroundFocused') 'Chrome'
}
It 'puts every border on Line, and strong strokes on the tertiary ink' {
    foreach ($key in 'DividerStrokeColorDefault', 'ControlStrokeColorDefault',
            'CardStrokeColorDefault', 'SurfaceStrokeColorDefault', 'ButtonBorderBrushPressed',
            'CardStrokeColorDefaultSolid') {
        ShouldBe (& $script:FluentEntryOf $key) 'Line'
    }
    ShouldBe (& $script:FluentEntryOf 'ControlStrongStrokeColorDefault') 'Ink3'
    ShouldBe (& $script:FluentEntryOf 'ControlElevationBorderBrush') 'Line Line'
}
It 'maps the text ladder onto Ink, Ink2, Ink3 and Disabled' {
    ShouldBe (& $script:FluentEntryOf 'TextFillColorPrimary') 'Ink'
    ShouldBe (& $script:FluentEntryOf 'TextFillColorSecondaryBrush') 'Ink2'
    ShouldBe (& $script:FluentEntryOf 'TextFillColorTertiary') 'Ink3'
    ShouldBe (& $script:FluentEntryOf 'TextFillColorDisabled') 'Disabled'
    ShouldBe (& $script:FluentEntryOf 'ButtonForeground') 'Ink'
}
It 'paints the accent, focus, selection and checked toggles in the app''s cyan' {
    foreach ($key in 'AccentFillColorDefaultBrush', 'AccentButtonBackground',
            'FocusStrokeColorOuter', 'TextControlSelectionHighlightColor',
            'ToggleButtonForegroundChecked', 'SliderThumbBackground') {
        ShouldBe (& $script:FluentEntryOf $key) 'Accent'
    }
    # Fluent Dark fills with the Windows accent's Light2 tint, so that is the
    # rung that lands on the cyan base.
    ShouldBe (& $script:FluentEntryOf 'SystemAccentColorLight2') 'Accent'
    ShouldBe (& $script:FluentEntryOf 'TextControlBorderBrushFocused') 'Accent -'
    ShouldBe (& $script:FluentEntryOf 'FocusStrokeColorInnerBrush') 'Mat'
    foreach ($key in 'ToggleButtonBackgroundChecked', 'ToggleButtonBackgroundCheckedPointerOver') {
        ShouldBe (& $script:FluentEntryOf $key) 'AccentDim'
    }
    foreach ($key in 'ToggleSwitchKnobFillOn', 'CheckBoxCheckGlyphForeground',
            'TextOnAccentFillColorPrimaryBrush', 'AccentButtonForeground') {
        ShouldBe (& $script:FluentEntryOf $key) 'OnAccent'
    }
    # Ink on an accent keeps Fluent's alpha; disabled checked is not a signal.
    ShouldBe (& $script:FluentEntryOf 'AccentButtonForegroundPressed') 'OnAccent@80'
    ShouldBe (& $script:FluentEntryOf 'ToggleButtonBackgroundCheckedDisabled') 'Line'
}
It 'leaves hues, transparency, smoke and ink-for-light-surfaces alone' {
    foreach ($key in 'SystemFillColorCaution', 'SystemFillColorCautionBackground',
            'SystemFillColorCritical', 'SystemFillColorCriticalBrush', 'SystemFillColorSuccess',
            'ControlFillColorTransparent', 'SmokeFillColorDefault', 'TextFillColorInverse',
            'CalendarViewTodayForeground') {
        ShouldBe (& $script:FluentEntryOf $key) $null
    }
}

Describe 'Get-SnipMarkSwatches'
It 'offers the eight Darkroom swatches in order, coral first' {
    $swatches = Get-SnipMarkSwatches
    ShouldBe (@($swatches.Keys) -join ',') 'Coral,Orange,Yellow,Green,Cyan,Violet,Black,White'
    ShouldBe (@($swatches.Values) -join ',') `
        '#F2445A,#FF9F1C,#FFD60A,#3DDC84,#4FD1E8,#7C8CFF,#16171A,#FFFFFF'
    ShouldBe $swatches.Coral $script:SnipDarkroomTokens.Mark
}
It 'defaults marks to coral and the highlighter to yellow' {
    ShouldBe $script:SnipMarkDefaultColor 'Coral'
    ShouldBe $script:SnipHighlightDefaultColor 'Yellow'
    ShouldBe ((Get-SnipColorChannels -Color $script:SnipDarkroomTokens.Highlight).Rgb) `
        (Get-SnipMarkSwatches).Yellow
    ShouldBe (Get-SnipColorChannels -Color $script:SnipDarkroomTokens.Highlight).A 128
}
It 'resolves the legacy colour names only when asked' {
    $plain = Get-SnipMarkSwatches
    ShouldBeFalse $plain.Contains('Red')
    $all = Get-SnipMarkSwatches -IncludeAliases
    ShouldBe $all.Red '#F2445A'
    ShouldBe $all.Pink '#F2445A'
    ShouldBe $all.Blue '#4FD1E8'
    foreach ($alias in $script:SnipMarkSwatchAliases.GetEnumerator()) {
        ShouldBeTrue $script:SnipMarkSwatches.Contains($alias.Value)
    }
}

Describe 'Get-SnipColorChannels'
It 'splits both spellings into the same four channels' {
    $long = Get-SnipColorChannels -Color '#80E81123'
    ShouldBe $long.A 128; ShouldBe $long.R 232; ShouldBe $long.G 17; ShouldBe $long.B 35
    ShouldBe $long.Hex '#80E81123'
    ShouldBe $long.Rgb '#E81123'
    # #RRGGBB is fully opaque, and .Rgb drops alpha so two colours that differ
    # only in transparency compare equal as family members.
    ShouldBe (Get-SnipColorChannels -Color '#E81123').A 255
    ShouldBe (Get-SnipColorChannels -Color '#E81123').Rgb $long.Rgb
}
It 'accepts any object exposing A/R/G/B and rejects anything else' {
    $object = Get-SnipColorChannels -Color ([pscustomobject]@{ A = 1; R = 2; G = 3; B = 4 })
    ShouldBe $object.Hex '#01020304'
    ShouldThrowType -Body { Get-SnipColorChannels -Color '#FFF' | Out-Null } `
        -ExceptionType ([ArgumentException])
    ShouldThrowType -Body { Get-SnipColorChannels -Color 42 | Out-Null } `
        -ExceptionType ([ArgumentException])
    ShouldThrowType -Body { Get-SnipColorChannels -Color '#FF00GG00' | Out-Null } `
        -ExceptionType ([FormatException])
}

Describe 'Get-SnipAccentTint'
It 'mixes toward white and black by the fraction asked for' {
    # 79,209,232 mixed 20 % toward white: 232 + 0.2 * (255 - 232) = 236.6 -> 237.
    ShouldBe (Get-SnipAccentTint -Color '#4FD1E8' -Toward White -Amount 0.2).Hex '#FF72DAED'
    # ...and 20 % toward black: 232 * 0.8 = 185.6 -> 186.
    ShouldBe (Get-SnipAccentTint -Color '#4FD1E8' -Toward Black -Amount 0.2).Hex '#FF3FA7BA'
}
It 'is the identity at 0 and the pure ceiling at 1' {
    ShouldBe (Get-SnipAccentTint -Color '#4FD1E8' -Toward White -Amount 0).Hex '#FF4FD1E8'
    ShouldBe (Get-SnipAccentTint -Color '#4FD1E8' -Toward Black -Amount 0).Hex '#FF4FD1E8'
    ShouldBe (Get-SnipAccentTint -Color '#4FD1E8' -Toward White -Amount 1).Hex '#FFFFFFFF'
    ShouldBe (Get-SnipAccentTint -Color '#4FD1E8' -Toward Black -Amount 1).Hex '#FF000000'
}
It 'rounds away from zero so the ladder stays symmetric' {
    # 0.5 cases: banker's rounding would send 128.5 down to 128 and 127.5 down
    # to 128 as well, collapsing two rungs onto one value.
    ShouldBe (Get-SnipAccentTint -Color '#FF010101' -Toward White -Amount 0.5).Hex '#FF808080'
    ShouldBe (Get-SnipAccentTint -Color '#FF010101' -Toward Black -Amount 0.5).Hex '#FF010101'
    ShouldBe (Get-SnipAccentTint -Color '#FF030303' -Toward Black -Amount 0.5).Hex '#FF020202'
}
It 'carries alpha through untouched' {
    ShouldBe (Get-SnipAccentTint -Color '#404FD1E8' -Toward White -Amount 0.4).A 64
}
It 'rejects a mix fraction outside 0..1' {
    ShouldThrowType -Body {
        Get-SnipAccentTint -Color '#4FD1E8' -Toward White -Amount 1.5 | Out-Null
    } -ExceptionType ([System.Management.Automation.ParameterBindingException])
}

Describe 'Get-SnipAccentPalette'
It 'derives the six tints from the base by 20 / 40 / 60 per cent mixes' {
    $palette = Get-SnipAccentPalette
    ShouldBe $palette.Base.Hex '#FF4FD1E8'
    ShouldBe $palette.Light1.Hex '#FF72DAED'
    ShouldBe $palette.Light2.Hex '#FF95E3F1'
    ShouldBe $palette.Light3.Hex '#FFB9EDF6'
    ShouldBe $palette.Dark1.Hex '#FF3FA7BA'
    ShouldBe $palette.Dark2.Hex '#FF2F7D8B'
    ShouldBe $palette.Dark3.Hex '#FF20545D'
}
It 'agrees with the mixer it is built from' {
    $palette = Get-SnipAccentPalette
    foreach ($step in 1, 2, 3) {
        ShouldBe $palette."Light$step".Hex `
            (Get-SnipAccentTint -Color '#4FD1E8' -Toward White -Amount ($step * 0.2)).Hex
        ShouldBe $palette."Dark$step".Hex `
            (Get-SnipAccentTint -Color '#4FD1E8' -Toward Black -Amount ($step * 0.2)).Hex
    }
}
It 'climbs monotonically from Dark3 to Light3' {
    # Fluent's accent variants land on these rungs in order, so the
    # rungs have to stay in order and distinct: no channel may fall, and the
    # luma has to rise at every rung. A channel already at 255 cannot climb
    # further toward white, so the per-channel test is non-decreasing only.
    $palette = Get-SnipAccentPalette
    $ladder = 'Dark3','Dark2','Dark1','Base','Light1','Light2','Light3' |
        ForEach-Object { $palette.$_ }
    $luma = { param($c) 0.299 * $c.R + 0.587 * $c.G + 0.114 * $c.B }
    for ($index = 1; $index -lt $ladder.Count; $index++) {
        $previous = $ladder[$index - 1]
        $current = $ladder[$index]
        foreach ($channel in 'R','G','B') {
            if ($current.$channel -lt $previous.$channel) {
                throw "channel $channel fell at rung $index"
            }
        }
        if ((& $luma $current) -le (& $luma $previous)) {
            throw "luma did not climb at rung $index"
        }
    }
}
It 'pins the ink on the accent to the Darkroom on-accent teal' {
    ShouldBe (Get-SnipAccentPalette).OnAccent.Hex '#FF0B2A30'
    ShouldBeTrue ((Get-SnipContrastRatio -Foreground '#0B2A30' -Background '#4FD1E8') -ge 7)
    # The ink holds 4.5:1 on every rung the chrome fills with: the base and
    # the three lighter tints Fluent uses for hover and pressed.
    $palette = Get-SnipAccentPalette
    foreach ($rung in 'Base', 'Light1', 'Light2', 'Light3', 'Dark1') {
        ShouldBeTrue ((Get-SnipContrastRatio -Foreground '#0B2A30' `
            -Background $palette.$rung.Rgb) -ge 4.5)
    }
}
It 'derives from whatever base it is handed' {
    $blue = Get-SnipAccentPalette -Base '#0078D4'
    ShouldBe $blue.Base.Hex '#FF0078D4'
    ShouldBe $blue.Dark1.Hex (Get-SnipAccentTint -Color '#0078D4' -Toward Black -Amount 0.2).Hex
}

Describe 'Approved theme and settings contracts (continued)'
It 'defaults to one Smart capture binding on Q' {
    $pictures = Join-Path ([IO.Path]::GetTempPath()) 'Pictures'
    $settings = Get-SnipDefaultSettings -PicturesDir $pictures
    ShouldBe $settings.Version 1
    ShouldBe $settings.Hotkey.Modifiers 0x4007
    ShouldBe $settings.Hotkey.VirtualKey 0x51
    ShouldBe (Format-SnipHotkey -Modifiers $settings.Hotkey.Modifiers -VirtualKey $settings.Hotkey.VirtualKey) 'Ctrl+Alt+Shift+Q'
    ShouldBe $settings.SaveFolder (Join-Path $pictures 'Snips')
    ShouldBe $settings.SaveFormat 'Png'
    ShouldBe $settings.LaunchAtSignIn $true
    ShouldBe $settings.WidgetVisible $false
}

Describe 'Get-SnipDispatcherCrashDisposition'
It 'leaves overlay faults unhandled so the capture fails and tears down' {
    ShouldBe (Get-SnipDispatcherCrashDisposition -OverlayActive $true -ReportInProgress $false) 'PassThrough'
    ShouldBe (Get-SnipDispatcherCrashDisposition -OverlayActive $true -ReportInProgress $true) 'PassThrough'
}
It 'reports once and only logs while a report is already showing' {
    ShouldBe (Get-SnipDispatcherCrashDisposition -OverlayActive $false -ReportInProgress $false) 'Report'
    ShouldBe (Get-SnipDispatcherCrashDisposition -OverlayActive $false -ReportInProgress $true) 'LogOnly'
}

Describe 'Test-SnipSettingsDocument (settings file shape)'
It 'accepts only a JSON object' {
    ShouldBeTrue (Test-SnipSettingsDocument -Document ('{"Version":1}' | ConvertFrom-Json))
    ShouldBeTrue (Test-SnipSettingsDocument -Document ('{}' | ConvertFrom-Json))
}
It 'rejects null and every other JSON value that would crash the loader' {
    foreach ($json in 'null', '42', '"text"', 'true', '[1,2]', '[]') {
        $document = $json | ConvertFrom-Json
        if (Test-SnipSettingsDocument -Document $document) { throw "accepted $json" }
    }
    ShouldBeFalse (Test-SnipSettingsDocument -Document $null)
}

Describe 'Get-SnipSnapshotCropRectangle (Smart crop from the frozen snapshot)'
It 'offsets a selection by a negative virtual-screen origin' {
    # A display left of and above the primary puts the virtual origin at (-1600,-200).
    $rect = Get-SnipSnapshotCropRectangle `
        -Selection ([pscustomobject]@{ X=-500; Y=100; Width=1000; Height=500 }) `
        -VirtualBounds ([pscustomobject]@{ X=-1600; Y=-200; Width=3520; Height=1280 }) `
        -SnapshotWidth 3520 -SnapshotHeight 1280
    ShouldBe $rect.X 1100
    ShouldBe $rect.Y 300
    ShouldBe $rect.Width 1000
    ShouldBe $rect.Height 500
    ShouldBe $rect.ScreenX -500
    ShouldBe $rect.ScreenY 100
}
It 'clips a selection that runs past the snapshot edges' {
    $rect = Get-SnipSnapshotCropRectangle `
        -Selection ([pscustomobject]@{ X=-1700; Y=-50; Width=300; Height=200 }) `
        -VirtualBounds ([pscustomobject]@{ X=-1600; Y=0; Width=3520; Height=1080 }) `
        -SnapshotWidth 3520 -SnapshotHeight 1080
    ShouldBe $rect.X 0
    ShouldBe $rect.Y 0
    ShouldBe $rect.Width 200
    ShouldBe $rect.Height 150
    ShouldBe $rect.ScreenX -1600
    ShouldBe $rect.ScreenY 0
}
It 'returns null for a selection entirely outside the snapshot' {
    ShouldBeTrue ($null -eq (Get-SnipSnapshotCropRectangle `
        -Selection ([pscustomobject]@{ X=5000; Y=0; Width=10; Height=10 }) `
        -VirtualBounds ([pscustomobject]@{ X=0; Y=0; Width=1920; Height=1080 }) `
        -SnapshotWidth 1920 -SnapshotHeight 1080))
}

Describe 'Get-SnipStrokeInsetBounds (export outline matches the editor)'
It 'deflates the stroked path by half the stroke on every side' {
    $inset = Get-SnipStrokeInsetBounds -X 100 -Y 50 -Width 200 -Height 120 -StrokeWidth 6
    ShouldBe $inset.X 103
    ShouldBe $inset.Y 53
    ShouldBe $inset.Width 194
    ShouldBe $inset.Height 114
}
It 'never produces negative sizes for a stroke wider than the shape' {
    $inset = Get-SnipStrokeInsetBounds -X 0 -Y 0 -Width 4 -Height 2 -StrokeWidth 10
    ShouldBe $inset.Width 0
    ShouldBe $inset.Height 0
}

Describe 'Open-SnipSaveFolder (tray Open snips folder)'
It 'opens the configured folder when it is usable' {
    $opened = [System.Collections.ArrayList]::new()
    $result = Open-SnipSaveFolder -Settings ([pscustomobject]@{ SaveFolder='/tmp/snips-ok' }) `
        -PicturesDir '/tmp/pics' -EnsureDirectory { param($path) } `
        -OpenDirectory { param($path) [void]$opened.Add($path) }.GetNewClosure()
    ShouldBe $result '/tmp/snips-ok'
    ShouldBe ($opened -join ',') '/tmp/snips-ok'
}
It 'falls back to Pictures\Snips when the configured folder is unusable' {
    $opened = [System.Collections.ArrayList]::new()
    $reports = [System.Collections.ArrayList]::new()
    $result = Open-SnipSaveFolder -Settings ([pscustomobject]@{ SaveFolder='Q:\gone' }) `
        -PicturesDir '/tmp/pics' `
        -EnsureDirectory { param($path) if ($path -eq 'Q:\gone') { throw 'no such drive' } } `
        -OpenDirectory { param($path) [void]$opened.Add($path) }.GetNewClosure() `
        -ReportFailure { param($message,$record) [void]$reports.Add($message) }.GetNewClosure()
    ShouldBe $result (Join-Path '/tmp/pics' 'Snips')
    ShouldBe ($opened -join ',') (Join-Path '/tmp/pics' 'Snips')
    ShouldBe $reports.Count 1
}
It 'reports instead of throwing when nothing can be opened' {
    $reports = [System.Collections.ArrayList]::new()
    $result = Open-SnipSaveFolder -Settings ([pscustomobject]@{ SaveFolder='/tmp/x' }) `
        -PicturesDir '/tmp/pics' -EnsureDirectory { param($path) } `
        -OpenDirectory { param($path) throw 'explorer missing' } `
        -ReportFailure { param($message,$record) [void]$reports.Add($message) }.GetNewClosure()
    ShouldBe $result $null
    ShouldBe $reports.Count 1
}

Describe 'Test-SnipSettingsUnchanged (startup write-skip decision)'
It 'skips the write only for ordinally equal content, terminator aside' {
    $crlf = "{`r`n  `"Version`": 1`r`n}"
    ForEachCase @(
        @{ Name = 'byte-identical'; Existing = '{"Version":1,"SaveFormat":"Png"}'; Candidate = '{"Version":1,"SaveFormat":"Png"}'; Expected = $true }
        @{ Name = 'CRLF terminator Set-Content appends'; Existing = "$crlf`r`n"; Candidate = $crlf; Expected = $true }
        @{ Name = 'LF terminator'; Existing = "$crlf`n"; Candidate = $crlf; Expected = $true }
        @{ Name = 'a value differs'; Existing = '{"SaveFormat":"Png"}'; Candidate = '{"SaveFormat":"Bmp"}'; Expected = $false }
        @{ Name = 'casing differs'; Existing = '{"SaveFormat":"Png"}'; Candidate = '{"saveformat":"Png"}'; Expected = $false }
        @{ Name = 'missing file, so the first write lands'; Existing = $null; Candidate = '{"Version":1}'; Expected = $false }
        @{ Name = 'empty file'; Existing = ''; Candidate = '{"Version":1}'; Expected = $false }
        @{ Name = 'nothing to compare against'; Existing = '{"Version":1}'; Candidate = $null; Expected = $false }
    ) {
        param($c)
        ShouldBe ([bool](Test-SnipSettingsUnchanged -Existing $c.Existing -Candidate $c.Candidate)) $c.Expected
    }
}

Describe 'Smart capture hotkey contract'
$validHotkeys = @(
    @{ Name = 'Space'; Modifiers = 0x4003; VirtualKey = 0x20; Display = 'Ctrl+Alt+Space' }
    @{ Name = 'digit zero'; Modifiers = 0x4006; VirtualKey = 0x30; Display = 'Ctrl+Shift+0' }
    @{ Name = 'digit nine'; Modifiers = 0x4005; VirtualKey = 0x39; Display = 'Alt+Shift+9' }
    @{ Name = 'letter A'; Modifiers = 0x4003; VirtualKey = 0x41; Display = 'Ctrl+Alt+A' }
    @{ Name = 'letter Z'; Modifiers = 0x4007; VirtualKey = 0x5A; Display = 'Ctrl+Alt+Shift+Z' }
    @{ Name = 'F1'; Modifiers = 0x4005; VirtualKey = 0x70; Display = 'Alt+Shift+F1' }
    @{ Name = 'F24'; Modifiers = 0x4006; VirtualKey = 0x87; Display = 'Ctrl+Shift+F24' }
)
foreach ($hotkeyCase in $validHotkeys) {
    It "accepts and formats $($hotkeyCase.Name)" {
        ShouldBeTrue (Test-SnipHotkeyDefinition -Modifiers $hotkeyCase.Modifiers -VirtualKey $hotkeyCase.VirtualKey)
        ShouldBe (Format-SnipHotkey -Modifiers $hotkeyCase.Modifiers -VirtualKey $hotkeyCase.VirtualKey) $hotkeyCase.Display
    }
}
$invalidHotkeys = @(
    @{ Name = 'unknown modifier bits'; Modifiers = 0x400B; VirtualKey = 0x51 }
    @{ Name = 'missing NoRepeat'; Modifiers = 0x0003; VirtualKey = 0x51 }
    @{ Name = 'only one chord modifier'; Modifiers = 0x4002; VirtualKey = 0x51 }
    @{ Name = 'bare Shift'; Modifiers = 0x4003; VirtualKey = 0x10 }
    @{ Name = 'Windows key'; Modifiers = 0x4003; VirtualKey = 0x5B }
    @{ Name = 'Escape'; Modifiers = 0x4003; VirtualKey = 0x1B }
    @{ Name = 'Tab'; Modifiers = 0x4003; VirtualKey = 0x09 }
    @{ Name = 'Enter'; Modifiers = 0x4003; VirtualKey = 0x0D }
    @{ Name = 'unlisted Delete'; Modifiers = 0x4003; VirtualKey = 0x2E }
)
foreach ($hotkeyCase in $invalidHotkeys) {
    It "rejects $($hotkeyCase.Name)" {
        ShouldBeFalse (Test-SnipHotkeyDefinition -Modifiers $hotkeyCase.Modifiers -VirtualKey $hotkeyCase.VirtualKey)
    }
}
It 'refuses to format an invalid binding' {
    ShouldThrowType -Body {
        Format-SnipHotkey -Modifiers 0x4002 -VirtualKey 0x51 | Out-Null
    } -ExceptionType ([ArgumentException])
}

Describe 'Preview responsive contract'
It 'selects all exact boundary modes' {
    ShouldBe (Get-PreviewResponsiveMode 1200 700) 'Wide'
    ShouldBe (Get-PreviewResponsiveMode 1199 700) 'Compact'
    ShouldBe (Get-PreviewResponsiveMode 1200 699) 'Compact'
    ShouldBe (Get-PreviewResponsiveMode 900 600) 'Compact'
    ShouldBe (Get-PreviewResponsiveMode 899 700) 'Narrow'
    ShouldBe (Get-PreviewResponsiveMode 1200 599) 'Narrow'
}

Describe 'Mixed-DPI point conversion contract'
It 'round-trips physical pixels through monitor-local DIPs' {
    $dip = ConvertTo-SnipDipPoint `
        -PhysicalX -1295 -PhysicalY 450 `
        -MonitorPhysicalX -1920 -MonitorPhysicalY -90 `
        -ScaleX 1.25 -ScaleY 1.5
    ShouldBe $dip.X 500.0
    ShouldBe $dip.Y 360.0
    ShouldBe ($dip.X.GetType().FullName) 'System.Double'
    ShouldBe ($dip.Y.GetType().FullName) 'System.Double'

    $physical = ConvertTo-SnipPhysicalPoint `
        -DipX $dip.X -DipY $dip.Y `
        -MonitorPhysicalX -1920 -MonitorPhysicalY -90 `
        -ScaleX 1.25 -ScaleY 1.5
    ShouldBe $physical.X -1295
    ShouldBe $physical.Y 450
    ShouldBe ($physical.X.GetType().FullName) 'System.Int32'
    ShouldBe ($physical.Y.GetType().FullName) 'System.Int32'
}
It 'rounds physical midpoint pixels away from zero' {
    $physical = ConvertTo-SnipPhysicalPoint `
        -DipX -0.25 -DipY 0.25 `
        -MonitorPhysicalX 0 -MonitorPhysicalY 0 `
        -ScaleX 2 -ScaleY 2
    ShouldBe $physical.X -1
    ShouldBe $physical.Y 1
}
It 'rejects non-positive monitor scales' {
    ShouldThrowType -Body {
        ConvertTo-SnipDipPoint -PhysicalX 1 -PhysicalY 1 -MonitorPhysicalX 0 -MonitorPhysicalY 0 -ScaleX 0 -ScaleY 1 | Out-Null
    } -ExceptionType ([ArgumentOutOfRangeException])
    ShouldThrowType -Body {
        ConvertTo-SnipDipPoint -PhysicalX 1 -PhysicalY 1 -MonitorPhysicalX 0 -MonitorPhysicalY 0 -ScaleX 1 -ScaleY -1 | Out-Null
    } -ExceptionType ([ArgumentOutOfRangeException])
    ShouldThrowType -Body {
        ConvertTo-SnipPhysicalPoint -DipX 1 -DipY 1 -MonitorPhysicalX 0 -MonitorPhysicalY 0 -ScaleX 0 -ScaleY 1 | Out-Null
    } -ExceptionType ([ArgumentOutOfRangeException])
    ShouldThrowType -Body {
        ConvertTo-SnipPhysicalPoint -DipX 1 -DipY 1 -MonitorPhysicalX 0 -MonitorPhysicalY 0 -ScaleX 1 -ScaleY -1 | Out-Null
    } -ExceptionType ([ArgumentOutOfRangeException])
}

Describe 'Export rectangle contract'
It 'covers the whole source when no crop is applied' {
    $result = Get-SnipExportRectangle -Width 1200 -Height 800 -CropRectangle $null
    ShouldBe $result.X 0
    ShouldBe $result.Y 0
    ShouldBe $result.Width 1200
    ShouldBe $result.Height 800
}
It 'returns a fully contained crop unchanged' {
    $result = Get-SnipExportRectangle -Width 1200 -Height 800 `
        -CropRectangle ([pscustomobject]@{ X = 120; Y = 90; Width = 640; Height = 480 })
    ShouldBe $result.X 120
    ShouldBe $result.Y 90
    ShouldBe $result.Width 640
    ShouldBe $result.Height 480
}
It 'clamps a crop that overhangs the source bounds' {
    $result = Get-SnipExportRectangle -Width 1200 -Height 800 `
        -CropRectangle ([pscustomobject]@{
            X = -50; Y = -20; Width = 400; Height = 300 })
    ShouldBe $result.X 0
    ShouldBe $result.Y 0
    ShouldBe $result.Width 350
    ShouldBe $result.Height 280
    $bottomRight = Get-SnipExportRectangle -Width 1200 -Height 800 `
        -CropRectangle ([pscustomobject]@{
            X = 1100; Y = 700; Width = 400; Height = 300 })
    ShouldBe $bottomRight.X 1100
    ShouldBe $bottomRight.Y 700
    ShouldBe $bottomRight.Width 100
    ShouldBe $bottomRight.Height 100
}
It 'falls back to the full source for a degenerate or off-source crop' {
    $zeroSize = Get-SnipExportRectangle -Width 1200 -Height 800 `
        -CropRectangle ([pscustomobject]@{ X = 10; Y = 10; Width = 0; Height = 50 })
    ShouldBe $zeroSize.Width 1200
    ShouldBe $zeroSize.Height 800
    $offSource = Get-SnipExportRectangle -Width 1200 -Height 800 `
        -CropRectangle ([pscustomobject]@{
            X = 2000; Y = 2000; Width = 50; Height = 50 })
    ShouldBe $offSource.X 0
    ShouldBe $offSource.Y 0
    ShouldBe $offSource.Width 1200
    ShouldBe $offSource.Height 800
}
It 'rejects non-positive source dimensions' {
    ShouldThrowType -Body {
        Get-SnipExportRectangle -Width 0 -Height 800 -CropRectangle $null | Out-Null
    } -ExceptionType ([ArgumentOutOfRangeException])
    ShouldThrowType -Body {
        Get-SnipExportRectangle -Width 1200 -Height -1 -CropRectangle $null | Out-Null
    } -ExceptionType ([ArgumentOutOfRangeException])
}
It 'returns only rectangle properties and never mutates the crop it was given' {
    $crop = [pscustomobject]@{ X = -50; Y = 10; Width = 400; Height = 300 }
    $result = Get-SnipExportRectangle -Width 1200 -Height 800 -CropRectangle $crop
    ShouldBe (@($result.PSObject.Properties.Name) -join ',') 'X,Y,Width,Height'
    ShouldBe $crop.X -50
    ShouldBe $crop.Y 10
    ShouldBe $crop.Width 400
    ShouldBe $crop.Height 300
}

Describe 'Preview key routing contract'
function Resolve-TestKey {
    param([string]$Role, [string]$Key, [string]$Modifiers, [hashtable]$State)
    $editor = @{
        PopupOpen = $false; EditingText = $false; EditingProperty = $false
        Draft = $null; SelectionId = $null; ActiveTool = 'Select'
    }
    foreach ($name in $State.Keys) { $editor[$name] = $State[$name] }
    $mods = [string[]]@(if ($Modifiers) { $Modifiers -split ',' })
    Resolve-PreviewKeyCommand -FocusedRole $Role -EditorState $editor -Key $Key -Modifiers $mods
}
It 'routes every key by focus and editor state, owners before image commands' {
    $none = @{}
    $popup = @{ PopupOpen = $true }
    $typing = @{ EditingText = $true }
    $textTool = @{ EditingText = $true; ActiveTool = 'Text' }
    $property = @{ EditingProperty = $true }
    $selected = @{ SelectionId = 'selection-1' }
    $selectedPen = @{ SelectionId = 'selection-1'; ActiveTool = 'Pen' }
    $crop = [pscustomobject]@{ Kind = 'Crop' }
    ForEachCase @(
        # role, key, modifiers, state, expected command
        # Platform commands outrank focused controls.
        ,@('TextEditor', 'C', 'cTrL,sHiFt', $typing, 'CopyKeepOpen')
        ,@('Popup', 'F4', 'Alt', $popup, 'ClosePreview')
        ,@('TextEditor', 'Space', 'Alt', $typing, 'ShowSystemMenu')
        # An open popup (or Popup focus) owns navigation and one level of Escape.
        ,@('Canvas', 'Escape', '', $popup, 'ClosePopup')
        foreach ($key in 'Up', 'Down', 'Home', 'End', 'Enter') { ,@('Canvas', $key, '', $popup, 'PopupNavigation') }
        ,@('Canvas', 'A', '', $popup, $null)
        ,@('Popup', 'Escape', '', $none, 'ClosePopup')
        # Text and property editors own their keys, whatever has focus.
        ,@('TextEditor', 'C', 'Ctrl', $textTool, 'TextCopy')
        ,@('TextEditor', 'Enter', 'Ctrl', $textTool, 'CommitText')
        ,@('TextEditor', 'Escape', '', $textTool, 'CancelTextEdit')
        ,@('TextEditor', 'A', '', $textTool, 'TextInput')
        ,@('Canvas', 'A', '', $typing, 'TextInput')
        ,@('TextEditor', 'Z', 'Ctrl', $typing, 'TextInput')
        ,@('PropertyEditor', 'Escape', '', $property, 'CancelPropertyEdit')
        ,@('PropertyEditor', 'C', 'Ctrl', $property, 'PropertyInput')
        # Focused buttons activate on unmodified Space or Enter only.
        ,@('Button', 'Space', '', $none, 'ActivateFocusedButton')
        ,@('Button', 'Enter', '', $none, 'ActivateFocusedButton')
        ,@('Button', 'Enter', 'Ctrl', $none, 'CopyAndClose')
        ,@('Button', 'Space', 'Shift', $none, $null)
        ,@('Button', 'Enter', 'Alt', $none, $null)
        ,@('Button', 'Space', 'Ctrl', $none, $null)
        # Escape: popup, editor, draft, selection, tool, then the window.
        ,@('Canvas', 'Escape', '', @{ Draft = [pscustomobject]@{ Kind = 'Rectangle' }; SelectionId = 'selection-1' }, 'CancelDraft')
        ,@('Popup', 'Escape', '', @{ PopupOpen = $true; SelectionId = 'selection-1'; ActiveTool = 'Pen' }, 'ClosePopup')
        ,@('TextEditor', 'Escape', '', @{ EditingText = $true; SelectionId = 'selection-1'; ActiveTool = 'Pen' }, 'CancelTextEdit')
        ,@('PropertyEditor', 'Escape', '', @{ EditingProperty = $true; SelectionId = 'selection-1'; ActiveTool = 'Pen' }, 'CancelPropertyEdit')
        ,@('Window', 'Escape', '', @{ Draft = $crop; SelectionId = 'selection-1'; ActiveTool = 'Pen' }, 'CancelDraft')
        foreach ($state in $selected, $selectedPen) {
            foreach ($role in 'Canvas', 'Button', 'Chrome', 'Window') { ,@($role, 'Escape', '', $state, 'ClearSelection') }
        }
        ,@('Canvas', 'Escape', '', @{ ActiveTool = 'Pen' }, 'ActivateSelect')
        ,@('Canvas', 'Escape', '', $none, 'ClosePreview')
        # Selection movement and Delete belong to the canvas alone.
        ,@('Canvas', 'Delete', '', $selected, 'DeleteSelection')
        foreach ($direction in 'Left', 'Right', 'Up', 'Down') {
            ,@('Canvas', $direction, '', $selected, "MoveSelection${direction}1")
            ,@('Canvas', $direction, 'SHIFT', $selected, "MoveSelection${direction}10")
        }
        foreach ($role in 'Button', 'Chrome', 'Window') {
            foreach ($key in 'Left', 'Right', 'Up', 'Down', 'Delete') { ,@($role, $key, '', $selected, $null) }
        }
        # Image commands, history and zoom on the canvas.
        ,@('Canvas', 'C', 'Ctrl', $none, 'CopyKeepOpen')
        ,@('Canvas', 'Enter', 'Ctrl', $none, 'CopyAndClose')
        ,@('Canvas', 'S', 'Ctrl', $none, 'Save')
        ,@('Canvas', 'N', 'Ctrl', $none, 'NewSmartCapture')
        ,@('Canvas', 'Z', 'Ctrl', $none, 'Undo')
        ,@('Canvas', 'Z', 'Ctrl,Shift', $none, 'Redo')
        ,@('Canvas', 'Z', 'Ctrl', @{ Draft = $crop }, $null)
        foreach ($key in 'Plus', 'OemPlus', 'Add') { ,@('Canvas', $key, 'Ctrl', $none, 'ZoomIn') }
        foreach ($key in 'Minus', 'OemMinus', 'Subtract') { ,@('Canvas', $key, 'Ctrl', $none, 'ZoomOut') }
        foreach ($key in 'D0', 'NumPad0') { ,@('Canvas', $key, 'Ctrl', $none, 'ZoomFit') }
        ,@('Canvas', 'Space', '', $none, 'TemporaryPan')
        ,@('Canvas', 'F9', '', $none, $null)
        # One unmodified letter picks a tool; a modifier or a text field keeps it.
        foreach ($pair in @(
            @('V', 'ActivateSelect'), @('H', 'ActivateHighlight'), @('R', 'ActivateRectangle'),
            @('E', 'ActivateEllipse'), @('A', 'ActivateArrow'), @('L', 'ActivateLine'),
            @('T', 'ActivateText'), @('P', 'ActivatePen'), @('N', 'ActivateSteps'),
            @('B', 'ActivateBlur'), @('X', 'ActivatePixelate'), @('C', 'ActivateCrop'))) {
            foreach ($role in 'Canvas', 'Window', 'Button') { ,@($role, $pair[0], '', $none, $pair[1]) }
        }
        ,@('Canvas', 'R', 'Alt', $none, $null)
        ,@('TextEditor', 'R', '', $typing, 'TextInput')
        ,@('PropertyEditor', 'R', '', $property, 'PropertyInput')
    ) {
        param($c)
        ShouldBe (Resolve-TestKey -Role $c[0] -Key $c[1] -Modifiers $c[2] -State $c[3]) $c[4]
    }
}

function Assert-SnipCoordinatorDecision {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Actual,
        [Parameter(Mandatory)] [string]$Action,
        [Parameter(Mandatory)] [string]$NextPhase,
        [bool]$QueueLatest = $false,
        [bool]$CloseSurface = $false,
        [bool]$Reject = $false
    )
    ShouldBe $Actual.Action $Action
    ShouldBe $Actual.NextPhase $NextPhase
    ShouldBe $Actual.QueueLatest $QueueLatest
    ShouldBe $Actual.CloseSurface $CloseSurface
    ShouldBe $Actual.Reject $Reject
    ShouldBe (@($Actual.PSObject.Properties.Name) -join ',') 'Action,NextPhase,QueueLatest,CloseSurface,Reject'
}

Describe 'Central coordinator decision contract'
$submitCases = @(
    @{ Phase = 'Idle'; Action = 'Start'; Next = 'CaptureStarting'; Queue = $false; Close = $false; Reject = $false }
    @{ Phase = 'DelayPending'; Action = 'CancelDelayAndStart'; Next = 'CaptureStarting'; Queue = $false; Close = $false; Reject = $false }
    @{ Phase = 'CaptureStarting'; Action = 'QueueLatest'; Next = 'CaptureStarting'; Queue = $true; Close = $false; Reject = $false }
    @{ Phase = 'Selecting'; Action = 'QueueLatestAndClose'; Next = 'Selecting'; Queue = $true; Close = $true; Reject = $false }
    @{ Phase = 'Previewing'; Action = 'QueueLatestAndClose'; Next = 'Previewing'; Queue = $true; Close = $true; Reject = $false }
    @{ Phase = 'Completing'; Action = 'QueueLatest'; Next = 'Completing'; Queue = $true; Close = $false; Reject = $false }
    @{ Phase = 'Recovering'; Action = 'QueueLatest'; Next = 'Recovering'; Queue = $true; Close = $false; Reject = $false }
    @{ Phase = 'Auxiliary'; Action = 'QueueLatestAndClose'; Next = 'Auxiliary'; Queue = $true; Close = $true; Reject = $false }
    @{ Phase = 'ShuttingDown'; Action = 'Reject'; Next = 'ShuttingDown'; Queue = $false; Close = $false; Reject = $true }
)
foreach ($decisionCase in $submitCases) {
    It "maps $($decisionCase.Phase) + Submit" {
        $actual = Get-SnipCoordinatorDecision -Phase $decisionCase.Phase -Event Submit -HasPending $false
        Assert-SnipCoordinatorDecision -Actual $actual `
            -Action $decisionCase.Action -NextPhase $decisionCase.Next `
            -QueueLatest $decisionCase.Queue -CloseSurface $decisionCase.Close -Reject $decisionCase.Reject
    }
}

$completionCases = @(
    @{ Phase = 'DelayPending'; Event = 'DelayElapsed'; WithoutAction = 'Start'; WithoutNext = 'CaptureStarting'; WithAction = 'Start'; WithNext = 'CaptureStarting' }
    @{ Phase = 'CaptureStarting'; Event = 'SmartReady'; WithoutAction = 'OpenSelector'; WithoutNext = 'Selecting'; WithAction = 'DiscardAndStartPending'; WithNext = 'CaptureStarting' }
    @{ Phase = 'CaptureStarting'; Event = 'DirectReady'; WithoutAction = 'OpenPreview'; WithoutNext = 'Previewing'; WithAction = 'DiscardAndStartPending'; WithNext = 'CaptureStarting' }
    @{ Phase = 'Selecting'; Event = 'SelectionCompleted'; WithoutAction = 'OpenPreview'; WithoutNext = 'Previewing'; WithAction = 'DiscardAndStartPending'; WithNext = 'CaptureStarting' }
    @{ Phase = 'Completing'; Event = 'CopyClosed'; WithoutAction = 'ReturnIdle'; WithoutNext = 'Idle'; WithAction = 'StartPending'; WithNext = 'CaptureStarting' }
    @{ Phase = 'Completing'; Event = 'SaveCompleted'; WithoutAction = 'ReturnPreview'; WithoutNext = 'Previewing'; WithAction = 'ClosePreviewAndStartPending'; WithNext = 'CaptureStarting' }
    @{ Phase = 'Selecting'; Event = 'SurfaceClosed'; WithoutAction = 'ReturnIdle'; WithoutNext = 'Idle'; WithAction = 'StartPending'; WithNext = 'CaptureStarting' }
    @{ Phase = 'Previewing'; Event = 'SurfaceClosed'; WithoutAction = 'ReturnIdle'; WithoutNext = 'Idle'; WithAction = 'StartPending'; WithNext = 'CaptureStarting' }
    @{ Phase = 'Auxiliary'; Event = 'SurfaceClosed'; WithoutAction = 'ReturnIdle'; WithoutNext = 'Idle'; WithAction = 'StartPending'; WithNext = 'CaptureStarting' }
    @{ Phase = 'DelayPending'; Event = 'UserCancelled'; WithoutAction = 'ReturnIdle'; WithoutNext = 'Idle'; WithAction = 'StartPending'; WithNext = 'CaptureStarting' }
    @{ Phase = 'CaptureStarting'; Event = 'UserCancelled'; WithoutAction = 'ReturnIdle'; WithoutNext = 'Idle'; WithAction = 'StartPending'; WithNext = 'CaptureStarting' }
    @{ Phase = 'Selecting'; Event = 'UserCancelled'; WithoutAction = 'ReturnIdle'; WithoutNext = 'Idle'; WithAction = 'StartPending'; WithNext = 'CaptureStarting' }
    @{ Phase = 'Previewing'; Event = 'UserCancelled'; WithoutAction = 'ReturnIdle'; WithoutNext = 'Idle'; WithAction = 'StartPending'; WithNext = 'CaptureStarting' }
    @{ Phase = 'Auxiliary'; Event = 'UserCancelled'; WithoutAction = 'ReturnIdle'; WithoutNext = 'Idle'; WithAction = 'StartPending'; WithNext = 'CaptureStarting' }
    @{ Phase = 'DelayPending'; Event = 'Preempted'; WithoutAction = 'ReturnIdle'; WithoutNext = 'Idle'; WithAction = 'StartPending'; WithNext = 'CaptureStarting' }
    @{ Phase = 'CaptureStarting'; Event = 'Preempted'; WithoutAction = 'ReturnIdle'; WithoutNext = 'Idle'; WithAction = 'StartPending'; WithNext = 'CaptureStarting' }
    @{ Phase = 'Selecting'; Event = 'Preempted'; WithoutAction = 'ReturnIdle'; WithoutNext = 'Idle'; WithAction = 'StartPending'; WithNext = 'CaptureStarting' }
    @{ Phase = 'Previewing'; Event = 'Preempted'; WithoutAction = 'ReturnIdle'; WithoutNext = 'Idle'; WithAction = 'StartPending'; WithNext = 'CaptureStarting' }
    @{ Phase = 'Auxiliary'; Event = 'Preempted'; WithoutAction = 'ReturnIdle'; WithoutNext = 'Idle'; WithAction = 'StartPending'; WithNext = 'CaptureStarting' }
    @{ Phase = 'Recovering'; Event = 'Recovered'; WithoutAction = 'ReturnIdle'; WithoutNext = 'Idle'; WithAction = 'StartPending'; WithNext = 'CaptureStarting' }
    @{ Phase = 'ShuttingDown'; Event = 'CleanupFinished'; WithoutAction = 'ShutdownComplete'; WithoutNext = 'ShuttingDown'; WithAction = 'ShutdownComplete'; WithNext = 'ShuttingDown' }
)
foreach ($decisionCase in $completionCases) {
    foreach ($hasPending in @($false, $true)) {
        $pendingLabel = if ($hasPending) { 'with pending' } else { 'without pending' }
        It "maps $($decisionCase.Phase) + $($decisionCase.Event) $pendingLabel" {
            $actual = Get-SnipCoordinatorDecision `
                -Phase $decisionCase.Phase -Event $decisionCase.Event -HasPending $hasPending
            $action = if ($hasPending) { $decisionCase.WithAction } else { $decisionCase.WithoutAction }
            $next = if ($hasPending) { $decisionCase.WithNext } else { $decisionCase.WithoutNext }
            Assert-SnipCoordinatorDecision -Actual $actual -Action $action -NextPhase $next
        }
    }
}

$coordinatorPhases = @(
    'Idle', 'DelayPending', 'CaptureStarting', 'Selecting', 'Previewing',
    'Completing', 'Recovering', 'Auxiliary', 'ShuttingDown'
)
foreach ($phaseName in $coordinatorPhases) {
    foreach ($hasPending in @($false, $true)) {
        $pendingLabel = if ($hasPending) { 'with pending' } else { 'without pending' }
        It "maps $phaseName + Failed $pendingLabel" {
            $actual = Get-SnipCoordinatorDecision -Phase $phaseName -Event Failed -HasPending $hasPending
            if ($phaseName -eq 'ShuttingDown') {
                Assert-SnipCoordinatorDecision -Actual $actual -Action Reject -NextPhase ShuttingDown -Reject $true
            } else {
                Assert-SnipCoordinatorDecision -Actual $actual -Action BeginRecovery -NextPhase Recovering
            }
        }
        It "maps $phaseName + ShutdownRequested $pendingLabel" {
            $actual = Get-SnipCoordinatorDecision -Phase $phaseName -Event ShutdownRequested -HasPending $hasPending
            Assert-SnipCoordinatorDecision -Actual $actual -Action BeginShutdown -NextPhase ShuttingDown
        }
    }
}
It 'rejects unsupported valid phase and event combinations' {
    ShouldThrowType -Body {
        Get-SnipCoordinatorDecision -Phase Idle -Event DelayElapsed -HasPending $false | Out-Null
    } -ExceptionType ([InvalidOperationException])
}
It 'rejects unknown phases and events as invalid arguments' {
    ShouldThrowType -Body {
        Get-SnipCoordinatorDecision -Phase Unknown -Event Submit -HasPending $false | Out-Null
    } -ExceptionType ([ArgumentException])
    ShouldThrowType -Body {
        Get-SnipCoordinatorDecision -Phase Idle -Event Unknown -HasPending $false | Out-Null
    } -ExceptionType ([ArgumentException])
}

function New-TestDisposeProbe {
    param([string]$Id = ([guid]::NewGuid().ToString()))
    $probe = [pscustomobject]@{
        Id = $Id
        DisposeCount = 0
        Disposed = $false
        TouchCount = 0
    }
    $probe | Add-Member -MemberType ScriptMethod -Name Touch -Value {
        if ($this.Disposed) { throw [ObjectDisposedException]::new($this.Id) }
        $this.TouchCount++
    }
    $probe | Add-Member -MemberType ScriptMethod -Name Dispose -Value {
        if ($this.Disposed) { throw [InvalidOperationException]::new("Double dispose: $($this.Id)") }
        $this.Disposed = $true
        $this.DisposeCount++
    }
    $probe
}

function New-TestCloseSurface {
    param([hashtable]$State)
    [pscustomobject]@{
        Close = {
            param([string]$Result)
            $State.CloseCount++
            $State.LastResult = $Result
        }.GetNewClosure()
    }
}

Describe 'Serialized capture coordinator runtime contract'
It 'creates immutable-shape requests with identity, mode, delay, source, and submission time' {
    $request = New-SnipCaptureRequest -Mode Smart -Delay ([timespan]::FromSeconds(3)) -Source Hotkey
    ShouldBeTrue ($request.Id -is [guid])
    ShouldBe $request.Mode 'Smart'
    ShouldBe $request.Delay ([timespan]::FromSeconds(3))
    ShouldBe $request.Source 'Hotkey'
    ShouldBeTrue ($request.SubmittedAt -is [datetimeoffset])
    ShouldBe (@($request.PSObject.Properties.Name) -join ',') 'Id,Mode,MonitorId,Delay,Source,SubmittedAt'
}

It 'creates Display requests with one stable monitor ID and no native state' {
    $request = New-SnipCaptureRequest -Mode Display -MonitorId 'display-left-125' `
        -Delay ([timespan]::FromSeconds(3)) -Source Tray

    ShouldBe $request.Mode 'Display'
    ShouldBe $request.MonitorId 'display-left-125'
    ShouldBe (@($request.PSObject.Properties.Name) -join ',') `
        'Id,Mode,MonitorId,Delay,Source,SubmittedAt'
    ShouldBeFalse ($request.PSObject.Properties.Name -contains 'Handle')
    ShouldBeFalse ($request.PSObject.Properties.Name -contains 'Window')
}

It 'rejects missing Display monitor IDs and ignores monitor IDs for non-Display requests' {
    ShouldThrowType -ExceptionType ([ArgumentException]) -Body {
        New-SnipCaptureRequest -Mode Display -Source Tray
    }
    ShouldThrowType -ExceptionType ([ArgumentException]) -Body {
        New-SnipCaptureRequest -Mode Display -MonitorId ' ' -Source Tray
    }

    $request = New-SnipCaptureRequest -Mode Full -MonitorId 'display-left-125' -Source Tray
    ShouldBe $request.MonitorId $null
}

It 'routes Display requests through DisplayCapture with the existing callback arguments' {
    $state = @{ CaptureCalls = 0; PreviewedMonitorId = $null; Probe = $null }
    $services = [pscustomobject]@{
        DisplayCapture = {
            param($coordinator,$request)
            $state.CaptureCalls++
            $state.PreviewedMonitorId = $request.MonitorId
            $state.Probe = New-TestDisposeProbe -Id $request.MonitorId
            $state.Probe
        }.GetNewClosure()
        Preview = {
            param($bitmap,$accept,$coordinator,$request)
            & $accept
            $bitmap.Dispose()
            'UserCancelled'
        }
    }
    $coordinator = New-SnipCaptureCoordinator -Services $services -Post { param($work) & $work }

    Request-SnipCapture -Coordinator $coordinator -Mode Display `
        -MonitorId 'display-left-125' -Source Tray | Out-Null

    ShouldBe $state.CaptureCalls 1
    ShouldBe $state.PreviewedMonitorId 'display-left-125'
    ShouldBe $state.Probe.DisposeCount 1
    ShouldBe $coordinator.Phase 'Idle'
}

It 'keeps only the latest pending Display request and preempts the active surface' {
    $surfaceState = @{ CloseCount = 0; LastResult = $null }
    $coordinator = New-SnipCaptureCoordinator -Post { param($work) $null }
    $coordinator.Phase = 'Previewing'
    $coordinator.ActiveRequest = New-SnipCaptureRequest -Mode Smart -Source Hotkey
    $coordinator.ActiveSurface = New-TestCloseSurface -State $surfaceState

    Request-SnipCapture -Coordinator $coordinator -Mode Display `
        -MonitorId 'display-left-125' -Source Tray | Out-Null
    Request-SnipCapture -Coordinator $coordinator -Mode Display `
        -MonitorId 'display-primary-100' -Source Tray | Out-Null

    ShouldBe $coordinator.PendingRequest.Mode 'Display'
    ShouldBe $coordinator.PendingRequest.MonitorId 'display-primary-100'
    ShouldBe $surfaceState.CloseCount 1
    ShouldBe $surfaceState.LastResult 'Preempted'
}

It 'delays Display requests and preserves their stable monitor ID through the callback' {
    $state = @{ Callback = $null; DelayedMonitorId = $null; CapturedMonitorId = $null; Probe = $null }
    $services = [pscustomobject]@{
        StartDelay = {
            param($delay,$callback,$request,$coordinator)
            $state.Callback = $callback
            $state.DelayedMonitorId = $request.MonitorId
            [pscustomobject]@{ Id = $request.Id }
        }.GetNewClosure()
        CancelDelay = { param($handle) $null }
        DisplayCapture = {
            param($coordinator,$request)
            $state.CapturedMonitorId = $request.MonitorId
            $state.Probe = New-TestDisposeProbe -Id $request.MonitorId
            $state.Probe
        }.GetNewClosure()
        Preview = {
            param($bitmap,$accept,$coordinator,$request)
            & $accept
            $bitmap.Dispose()
            'UserCancelled'
        }
    }
    $coordinator = New-SnipCaptureCoordinator -Services $services -Post { param($work) & $work }

    Request-SnipCapture -Coordinator $coordinator -Mode Display `
        -MonitorId 'display-portrait-150' -Delay ([timespan]::FromSeconds(2)) -Source Delay | Out-Null
    & $state.Callback

    ShouldBe $state.DelayedMonitorId 'display-portrait-150'
    ShouldBe $state.CapturedMonitorId 'display-portrait-150'
    ShouldBe $state.Probe.DisposeCount 1
    ShouldBe $coordinator.Phase 'Idle'
}

It 'recovers Display requests after a transient post failure without losing the latest monitor ID' {
    $state = @{ PostCalls = 0; CapturedMonitorId = $null; Probe = $null }
    $services = [pscustomobject]@{
        DisplayCapture = {
            param($coordinator,$request)
            $state.CapturedMonitorId = $request.MonitorId
            $state.Probe = New-TestDisposeProbe -Id $request.MonitorId
            $state.Probe
        }.GetNewClosure()
        Preview = {
            param($bitmap,$accept,$coordinator,$request)
            & $accept
            $bitmap.Dispose()
            'UserCancelled'
        }
    }
    $coordinator = New-SnipCaptureCoordinator -Services $services -Post {
        param($work)
        $state.PostCalls++
        if ($state.PostCalls -eq 1) { throw 'transient display post failure' }
        & $work
    }.GetNewClosure()

    Request-SnipCapture -Coordinator $coordinator -Mode Display `
        -MonitorId 'display-first' -Source Tray | Out-Null
    ShouldBe $coordinator.Phase 'Recovering'

    Request-SnipCapture -Coordinator $coordinator -Mode Display `
        -MonitorId 'display-latest' -Source Tray | Out-Null

    ShouldBe $state.CapturedMonitorId 'display-latest'
    ShouldBe $state.Probe.DisposeCount 1
    ShouldBe $coordinator.Phase 'Idle'
}

It 'applies shutdown parity to an active Display request and rejects later Display requests' {
    $state = @{ Cancels = 0; CloseCount = 0; LastResult = $null }
    $services = [pscustomobject]@{
        CancelDelay = { param($handle) $state.Cancels++ }.GetNewClosure()
    }
    $coordinator = New-SnipCaptureCoordinator -Services $services -Post { param($work) & $work }
    $coordinator.Phase = 'Selecting'
    $coordinator.ActiveRequest = New-SnipCaptureRequest -Mode Display `
        -MonitorId 'display-left-125' -Source Tray
    $coordinator.DelayHandle = [pscustomobject]@{}
    $coordinator.ActiveSurface = New-TestCloseSurface -State $state

    Stop-SnipCaptureCoordinator -Coordinator $coordinator
    $rejected = Request-SnipCapture -Coordinator $coordinator -Mode Display `
        -MonitorId 'display-primary-100' -Source Tray

    ShouldBe $coordinator.Phase 'ShuttingDown'
    ShouldBeTrue $coordinator.ShutdownRequested
    ShouldBe $state.Cancels 1
    ShouldBe $state.CloseCount 1
    ShouldBe $state.LastResult 'Shutdown'
    ShouldBe $rejected $null
}

It 'keeps only the latest pending request and marks the active surface Preempted' {
    $posts = [System.Collections.ArrayList]::new()
    $surfaceState = @{ CloseCount = 0; LastResult = $null }
    $coordinator = New-SnipCaptureCoordinator -Post {
        param($work)
        [void]$posts.Add($work)
    }.GetNewClosure()
    Request-SnipCapture -Coordinator $coordinator -Mode Smart -Source Hotkey | Out-Null
    $coordinator.Phase = 'Previewing'
    $coordinator.ActiveSurface = New-TestCloseSurface -State $surfaceState

    Request-SnipCapture -Coordinator $coordinator -Mode Full -Source Tray | Out-Null
    Request-SnipCapture -Coordinator $coordinator -Mode Window -Source Widget | Out-Null

    ShouldBe $coordinator.PendingRequest.Mode 'Window'
    ShouldBe $coordinator.PendingRequest.Source 'Widget'
    ShouldBe $surfaceState.LastResult 'Preempted'
    ShouldBe $surfaceState.CloseCount 1
}

It 'owns a one-shot delay whose callback re-enters Request-SnipCapture' {
    $posts = [System.Collections.ArrayList]::new()
    $delayState = @{ Callback = $null; Starts = 0; Cancels = 0 }
    $services = [pscustomobject]@{
        StartDelay = {
            param($delay, $callback, $request, $coordinator)
            $delayState.Starts++
            $delayState.Callback = $callback
            [pscustomobject]@{ Id = $request.Id }
        }.GetNewClosure()
        CancelDelay = {
            param($handle)
            $delayState.Cancels++
        }.GetNewClosure()
    }
    $coordinator = New-SnipCaptureCoordinator -Services $services -Post {
        param($work)
        [void]$posts.Add($work)
    }.GetNewClosure()

    $request = Request-SnipCapture -Coordinator $coordinator -Mode Smart `
        -Delay ([timespan]::FromSeconds(5)) -Source TrayDelay
    ShouldBe $coordinator.Phase 'DelayPending'
    ShouldBe $coordinator.ActiveRequest.Id $request.Id
    ShouldBe $delayState.Starts 1
    ShouldBe $posts.Count 0

    & $delayState.Callback
    ShouldBe $delayState.Cancels 1
    ShouldBe $coordinator.Phase 'CaptureStarting'
    ShouldBe $coordinator.ActiveRequest.Id $request.Id
    ShouldBe $posts.Count 1
}

It 'cancels a delayed request before any capture factory runs' {
    $state = @{ Cancels = 0; Captures = 0 }
    $services = [pscustomobject]@{
        StartDelay = { param($delay,$callback,$request,$coordinator) [pscustomobject]@{} }
        CancelDelay = { param($handle) $state.Cancels++ }.GetNewClosure()
        SmartCapture = { param($coordinator,$request) $state.Captures++; $null }.GetNewClosure()
    }
    $coordinator = New-SnipCaptureCoordinator -Services $services -Post { param($work) & $work }
    Request-SnipCapture -Coordinator $coordinator -Mode Smart `
        -Delay ([timespan]::FromSeconds(3)) -Source TrayDelay | Out-Null

    Close-SnipActiveSurface -Coordinator $coordinator -Result UserCancelled | Out-Null
    ShouldBe $state.Cancels 1
    ShouldBe $state.Captures 0
    ShouldBe $coordinator.Phase 'Idle'
    ShouldBe $coordinator.ActiveRequest $null
}

It 'queues during Completing without interrupting output, then preempts after Save completes' {
    $posts = [System.Collections.ArrayList]::new()
    $surfaceState = @{ CloseCount = 0; LastResult = $null }
    $coordinator = New-SnipCaptureCoordinator -Post {
        param($work)
        [void]$posts.Add($work)
    }.GetNewClosure()
    $coordinator.Phase = 'Completing'
    $coordinator.ActiveRequest = New-SnipCaptureRequest -Mode Smart -Source Hotkey
    $coordinator.ActiveSurface = New-TestCloseSurface -State $surfaceState

    Request-SnipCapture -Coordinator $coordinator -Mode Window -Source Tray | Out-Null
    ShouldBe $surfaceState.CloseCount 0
    ShouldBe $coordinator.PendingRequest.Mode 'Window'

    Complete-SnipSurface -Coordinator $coordinator -Result Completed -Operation Save | Out-Null
    ShouldBe $surfaceState.CloseCount 1
    ShouldBe $surfaceState.LastResult 'Preempted'
    ShouldBe $coordinator.Phase 'Previewing'
    ShouldBe $posts.Count 0
}

It 'returns a recoverable Copy failure to Previewing without losing edits' {
    $surfaceState = @{ CloseCount = 0; LastResult = $null }
    $coordinator = New-SnipCaptureCoordinator -Post { param($work) & $work }
    $coordinator.Phase = 'Completing'
    $coordinator.ActiveRequest = New-SnipCaptureRequest -Mode Smart -Source Hotkey
    $coordinator.ActiveSurface = New-TestCloseSurface -State $surfaceState

    Complete-SnipSurface -Coordinator $coordinator -Result Failed -Operation Copy | Out-Null
    ShouldBe $coordinator.Phase 'Previewing'
    ShouldBe $surfaceState.CloseCount 0
    ShouldBeTrue ($null -ne $coordinator.ActiveRequest)
}

It 'never recurses even when Post and a reentrant Preview request run synchronously' {
    $state = @{
        Captures = [System.Collections.ArrayList]::new()
        Probes = [System.Collections.ArrayList]::new()
    }
    $services = [pscustomobject]@{
        FullCapture = {
            param($coordinator,$request)
            [void]$state.Captures.Add($request.Source)
            $probe = New-TestDisposeProbe -Id $request.Source
            [void]$state.Probes.Add($probe)
            $probe
        }.GetNewClosure()
        Preview = {
            param($bitmap,$accept,$coordinator,$request)
            & $accept
            $bitmap.Touch()
            if ($request.Source -eq 'First') {
                Request-SnipCapture -Coordinator $coordinator -Mode Full -Source Second | Out-Null
            }
            $bitmap.Dispose()
            if ($request.Source -eq 'First') { 'Preempted' } else { 'UserCancelled' }
        }.GetNewClosure()
    }
    $coordinator = New-SnipCaptureCoordinator -Services $services -Post { param($work) & $work }

    Request-SnipCapture -Coordinator $coordinator -Mode Full -Source First | Out-Null

    ShouldBe $coordinator.MaxPumpDepth 1
    ShouldBe ($state.Captures -join ',') 'First,Second'
    ShouldBe $coordinator.Phase 'Idle'
    ShouldBe $state.Probes.Count 2
    foreach ($probe in $state.Probes) { ShouldBe $probe.DisposeCount 1 }
}

It 'recovers deterministically when Post throws before invoking the pump' {
    $coordinator = New-SnipCaptureCoordinator -Post {
        param($work)
        throw 'post failed'
    }
    $thrown = $null
    try {
        Request-SnipCapture -Coordinator $coordinator -Mode Full -Source ThrowingPost | Out-Null
    } catch {
        $thrown = $_
    }

    ShouldBeTrue ($null -eq $thrown)
    ShouldBeFalse $coordinator.PumpScheduled
    ShouldBeFalse $coordinator.PumpRescheduleRequested
    ShouldBe $coordinator.Phase 'Recovering'
    ShouldBeTrue ($null -ne $coordinator.LastError)
}

It 'recovers deterministically when Post explicitly declines the pump' {
    $coordinator = New-SnipCaptureCoordinator -Post {
        param($work)
        return $false
    }

    Request-SnipCapture -Coordinator $coordinator -Mode Full -Source DeclinedPost | Out-Null

    ShouldBeFalse $coordinator.PumpScheduled
    ShouldBeFalse $coordinator.PumpRescheduleRequested
    ShouldBe $coordinator.Phase 'Recovering'
    ShouldBeTrue ($null -ne $coordinator.LastError)
}

It 'resumes after transient Post failure and runs only the latest pending request' {
    foreach ($failureKind in 'Throw','Decline') {
        $state = @{
            PostCalls = 0
            Queue = [System.Collections.ArrayList]::new()
            Captures = [System.Collections.ArrayList]::new()
            Probes = [System.Collections.ArrayList]::new()
        }
        $services = [pscustomobject]@{
            FullCapture = {
                param($coordinator,$request)
                [void]$state.Captures.Add($request.Source)
                $probe = New-TestDisposeProbe -Id "$failureKind-$($request.Source)"
                [void]$state.Probes.Add($probe)
                $probe
            }.GetNewClosure()
            Preview = {
                param($bitmap,$accept,$coordinator,$request)
                & $accept
                $bitmap.Dispose()
                'UserCancelled'
            }
        }
        $coordinator = New-SnipCaptureCoordinator -Services $services -Post {
            param($work)
            $state.PostCalls++
            if ($state.PostCalls -eq 1) {
                if ($failureKind -eq 'Throw') { throw 'transient post failure' }
                return $false
            }
            [void]$state.Queue.Add($work)
            return $true
        }.GetNewClosure()

        Request-SnipCapture -Coordinator $coordinator -Mode Full -Source First | Out-Null
        ShouldBe $coordinator.Phase 'Recovering'
        ShouldBeFalse $coordinator.PumpScheduled
        ShouldBeFalse $coordinator.PumpRescheduleRequested
        ShouldBe $state.Queue.Count 0

        Request-SnipCapture -Coordinator $coordinator -Mode Full -Source Second | Out-Null
        Request-SnipCapture -Coordinator $coordinator -Mode Full -Source Latest | Out-Null
        ShouldBe $coordinator.PendingRequest.Source 'Latest'
        ShouldBe $state.Queue.Count 1

        while ($state.Queue.Count -gt 0) {
            $work = $state.Queue[0]
            $state.Queue.RemoveAt(0)
            & $work
        }

        ShouldBe ($state.Captures -join ',') 'Latest'
        ShouldBe $state.Probes.Count 1
        ShouldBe $state.Probes[0].DisposeCount 1
        ShouldBe $state.PostCalls 3
        ShouldBe $coordinator.MaxPumpDepth 1
        ShouldBe $coordinator.PendingRequest $null
        ShouldBeFalse $coordinator.PumpScheduled
        ShouldBe $coordinator.Phase 'Idle'
    }
}

It 'retries persistent Post decline only once per new external request' {
    $state = @{ PostCalls = 0 }
    $coordinator = New-SnipCaptureCoordinator -Post {
        param($work)
        $state.PostCalls++
        return $false
    }.GetNewClosure()

    Request-SnipCapture -Coordinator $coordinator -Mode Full -Source First | Out-Null
    Request-SnipCapture -Coordinator $coordinator -Mode Full -Source Second | Out-Null
    Request-SnipCapture -Coordinator $coordinator -Mode Full -Source Latest | Out-Null

    ShouldBe $state.PostCalls 3
    ShouldBe $coordinator.PendingRequest.Source 'Latest'
    ShouldBeFalse $coordinator.PumpScheduled
    ShouldBeFalse $coordinator.PumpRescheduleRequested
    ShouldBe $coordinator.Phase 'Recovering'
}

It 'does not mistake synchronous Post output for a decline after work ran' {
    $state = @{ Captures = 0 }
    $services = [pscustomobject]@{
        FullCapture = {
            param($coordinator,$request)
            $state.Captures++
            New-TestDisposeProbe -Id synchronous-post
        }.GetNewClosure()
        Preview = {
            param($bitmap,$accept,$coordinator,$request)
            & $accept
            $bitmap.Dispose()
            'UserCancelled'
        }
    }
    $coordinator = New-SnipCaptureCoordinator -Services $services -Post {
        param($work)
        & $work
        $false
    }

    Request-SnipCapture -Coordinator $coordinator -Mode Full -Source SynchronousPost | Out-Null

    ShouldBe $state.Captures 1
    ShouldBe $coordinator.Phase 'Idle'
    ShouldBeFalse $coordinator.PumpScheduled
    ShouldBe $coordinator.MaxPumpDepth 1
    ShouldBe $coordinator.LastError $null
}

It 'disposes a stale capture before a posted pending transaction begins' {
    $state = @{
        First = $null
        Second = $null
        SecondSawCleanup = $false
    }
    $services = [pscustomobject]@{
        FullCapture = {
            param($coordinator,$request)
            if ($request.Source -eq 'First') {
                $state.First = New-TestDisposeProbe -Id First
                Request-SnipCapture -Coordinator $coordinator -Mode Full -Source Second | Out-Null
                return $state.First
            }
            $state.SecondSawCleanup = ($state.First.DisposeCount -eq 1)
            $state.Second = New-TestDisposeProbe -Id Second
            $state.Second
        }.GetNewClosure()
        Preview = {
            param($bitmap,$accept,$coordinator,$request)
            & $accept
            $bitmap.Dispose()
            'UserCancelled'
        }
    }
    $coordinator = New-SnipCaptureCoordinator -Services $services -Post { param($work) & $work }

    Request-SnipCapture -Coordinator $coordinator -Mode Full -Source First | Out-Null
    ShouldBe $state.First.DisposeCount 1
    ShouldBeTrue $state.SecondSawCleanup
    ShouldBe $state.Second.DisposeCount 1
    ShouldBe $coordinator.MaxPumpDepth 1
}

It 're-resolves active-window capture data for every Window transaction' {
    $state = @{ ResolveCount = 0; Seen = [System.Collections.ArrayList]::new() }
    $services = [pscustomobject]@{
        WindowCapture = {
            param($coordinator,$request)
            $state.ResolveCount++
            $probe = New-TestDisposeProbe -Id ("window-$($state.ResolveCount)")
            $probe | Add-Member -NotePropertyName TargetVersion -NotePropertyValue $state.ResolveCount
            $probe
        }.GetNewClosure()
        Preview = {
            param($bitmap,$accept,$coordinator,$request)
            & $accept
            [void]$state.Seen.Add($bitmap.TargetVersion)
            $bitmap.Dispose()
            'UserCancelled'
        }.GetNewClosure()
    }
    $coordinator = New-SnipCaptureCoordinator -Services $services -Post { param($work) & $work }

    Request-SnipCapture -Coordinator $coordinator -Mode Window -Source Tray | Out-Null
    Request-SnipCapture -Coordinator $coordinator -Mode Window -Source Widget | Out-Null
    ShouldBe $state.ResolveCount 2
    ShouldBe ($state.Seen -join ',') '1,2'
}

It 'preserves a pending request through failed recovery and cleans owned state first' {
    $state = @{ Stale = New-TestDisposeProbe -Id Stale; Captured = $false }
    $services = [pscustomobject]@{
        FullCapture = {
            param($coordinator,$request)
            ShouldBe $state.Stale.DisposeCount 1
            $state.Captured = $true
            New-TestDisposeProbe -Id Recovered
        }.GetNewClosure()
        Preview = {
            param($bitmap,$accept,$coordinator,$request)
            & $accept
            $bitmap.Dispose()
            'UserCancelled'
        }
    }
    $coordinator = New-SnipCaptureCoordinator -Services $services -Post { param($work) & $work }
    $coordinator.Phase = 'Selecting'
    $coordinator.ActiveRequest = New-SnipCaptureRequest -Mode Smart -Source First
    $coordinator.PendingRequest = New-SnipCaptureRequest -Mode Full -Source Pending
    $coordinator.OwnedBitmap = $state.Stale

    Complete-SnipSurface -Coordinator $coordinator -Result Failed -Operation Selection | Out-Null
    ShouldBeTrue $state.Captured
    ShouldBe $state.Stale.DisposeCount 1
    ShouldBe $coordinator.Phase 'Idle'
    ShouldBe $coordinator.PendingRequest $null
}

It 'stops idempotently, cancels delay, closes surfaces, disposes ownership, and rejects later requests' {
    $state = @{ Cancels = 0; CloseCount = 0; LastResult = $null }
    $services = [pscustomobject]@{
        CancelDelay = { param($handle) $state.Cancels++ }.GetNewClosure()
    }
    $coordinator = New-SnipCaptureCoordinator -Services $services -Post { param($work) & $work }
    $coordinator.Phase = 'Selecting'
    $coordinator.ActiveRequest = New-SnipCaptureRequest -Mode Smart -Source Hotkey
    $coordinator.DelayHandle = [pscustomobject]@{}
    $coordinator.OwnedBitmap = New-TestDisposeProbe -Id Shutdown
    $coordinator.ActiveSurface = New-TestCloseSurface -State $state

    Stop-SnipCaptureCoordinator -Coordinator $coordinator
    Stop-SnipCaptureCoordinator -Coordinator $coordinator
    # A modal surface returns after the first shutdown signal.  The follow-up
    # stop must finish state cleanup without signalling or disposing twice.
    $coordinator.ActiveSurface = $null
    $coordinator.SurfaceCloseRequested = $false
    Stop-SnipCaptureCoordinator -Coordinator $coordinator
    $rejected = Request-SnipCapture -Coordinator $coordinator -Mode Full -Source Tray

    ShouldBe $coordinator.Phase 'ShuttingDown'
    ShouldBeTrue $coordinator.ShutdownRequested
    ShouldBe $state.Cancels 1
    ShouldBe $state.CloseCount 1
    ShouldBe $state.LastResult 'Shutdown'
    ShouldBe $coordinator.OwnedBitmap $null
    ShouldBe $coordinator.ActiveRequest $null
    ShouldBe $rejected $null
}

It 'ignores Failed and UserCancelled completions that arrive after shutdown' {
    foreach ($lateResult in 'Failed','UserCancelled') {
        $posts = [System.Collections.ArrayList]::new()
        $coordinator = New-SnipCaptureCoordinator -Post {
            param($work)
            [void]$posts.Add($work)
        }.GetNewClosure()
        $coordinator.Phase = 'Selecting'
        $coordinator.ActiveRequest = New-SnipCaptureRequest -Mode Smart -Source Shutdown

        Stop-SnipCaptureCoordinator -Coordinator $coordinator
        $postsBefore = $posts.Count
        Complete-SnipSurface -Coordinator $coordinator -Result $lateResult `
            -Operation Selection | Out-Null

        ShouldBeTrue $coordinator.ShutdownRequested
        ShouldBe $coordinator.Phase 'ShuttingDown'
        ShouldBe $posts.Count $postsBefore
        ShouldBeFalse $coordinator.PumpScheduled
        ShouldBe $coordinator.ActiveRequest $null
    }
}

$script:MixedDpiMonitorDescriptors = @(
    [pscustomobject][ordered]@{
        Id = 'left-125'; X = -1600; Y = 0; Width = 1600; Height = 900
        DpiX = 120; DpiY = 120; IsPrimary = $false
    },
    [pscustomobject][ordered]@{
        Id = 'primary-100'; X = 0; Y = 0; Width = 1920; Height = 1080
        DpiX = 96; DpiY = 96; IsPrimary = $true
    }
)

Describe 'Per-monitor Smart overlay geometry contract'
It 'normalizes mixed-DPI descriptors without changing monitor order' {
    $layouts = @(Get-SnipMonitorLayouts -MonitorDescriptors $script:MixedDpiMonitorDescriptors)

    ShouldBe $layouts.Count 2
    ShouldBe (($layouts | ForEach-Object Id) -join ',') 'left-125,primary-100'
    ShouldBe $layouts[0].Index 0
    ShouldBe $layouts[0].PhysicalX -1600
    ShouldBe $layouts[0].PhysicalWidth 1600
    ShouldBe $layouts[0].ScaleX 1.25
    ShouldBe $layouts[0].ScaleY 1.25
    ShouldBe $layouts[0].DipWidth 1280
    ShouldBe $layouts[0].DipHeight 720
    ShouldBe $layouts[1].Index 1
    ShouldBe $layouts[1].ScaleX 1
    ShouldBe $layouts[1].DipWidth 1920
}

It 'round-trips monitor-local DIPs through each layout transform' {
    $layouts = @(Get-SnipMonitorLayouts -MonitorDescriptors $script:MixedDpiMonitorDescriptors)
    foreach ($layout in $layouts) {
        $dip = ConvertTo-SnipDipPoint -PhysicalX ($layout.PhysicalX + 125) `
            -PhysicalY ($layout.PhysicalY + 250) `
            -MonitorPhysicalX $layout.PhysicalX -MonitorPhysicalY $layout.PhysicalY `
            -ScaleX $layout.ScaleX -ScaleY $layout.ScaleY
        $physical = ConvertTo-SnipPhysicalPoint -DipX $dip.X -DipY $dip.Y `
            -MonitorPhysicalX $layout.PhysicalX -MonitorPhysicalY $layout.PhysicalY `
            -ScaleX $layout.ScaleX -ScaleY $layout.ScaleY
        ShouldBe $physical.X ($layout.PhysicalX + 125)
        ShouldBe $physical.Y ($layout.PhysicalY + 250)
    }
}

It 'rejects a malformed monitor descriptor before any layout is emitted' {
    $threw = $false
    try {
        Get-SnipMonitorLayouts -MonitorDescriptors @(
            [pscustomobject]@{ Id='broken'; X=0; Y=0; Width=100; Height=100; DpiX=96 }
        ) | Out-Null
    } catch {
        $threw = $true
        ShouldBeTrue ($_.Exception.Message -match 'DpiY')
    }
    ShouldBeTrue $threw
}

It 'rejects zero-area and non-positive-DPI monitor descriptors' {
    foreach ($case in @(
        @{ Descriptor = [pscustomobject]@{ Id='zero'; X=0; Y=0; Width=0; Height=100; DpiX=96; DpiY=96 }; Pattern = 'Width' },
        @{ Descriptor = [pscustomobject]@{ Id='dpi'; X=0; Y=0; Width=100; Height=100; DpiX=0; DpiY=96 }; Pattern = 'DpiX' }
    )) {
        $threw = $false
        try { Get-SnipMonitorLayouts -MonitorDescriptors @($case.Descriptor) | Out-Null }
        catch {
            $threw = $true
            ShouldBeTrue ($_.Exception.Message -match $case.Pattern)
        }
        ShouldBeTrue $threw
    }
}

It 'normalizes fractional physical bounds once with away-from-zero rounding' {
    $layouts = @(Get-SnipMonitorLayouts -MonitorDescriptors @(
        [pscustomobject]@{
            Id='fractional-left'; X=-1600.5; Y=-0.5
            Width=1600.5; Height=900.5; DpiX=120.0; DpiY=120.0
        },
        [pscustomobject]@{
            Id='fractional-primary'; X=0.0; Y=0.0
            Width=1919.5; Height=1079.5; DpiX=96.0; DpiY=96.0
        }
    ))

    ShouldBe $layouts[0].PhysicalX -1601
    ShouldBe $layouts[0].PhysicalY -1
    ShouldBe $layouts[0].PhysicalWidth 1601
    ShouldBe $layouts[0].PhysicalHeight 901
    ShouldBe $layouts[0].PhysicalRight 0
    ShouldBeTrue ($layouts[0].PhysicalX -is [int])
    ShouldBeTrue ($layouts[0].PhysicalWidth -is [int])
    ShouldBe $layouts[1].PhysicalX 0
    ShouldBe $layouts[1].PhysicalWidth 1920
    ShouldBe $layouts[1].DpiX 96.0
}

It 'rejects a positive fractional monitor size that normalizes to zero pixels' {
    $threw = $false
    try {
        Get-SnipMonitorLayouts -MonitorDescriptors @(
            [pscustomobject]@{
                Id='subpixel'; X=0; Y=0; Width=0.4; Height=100
                DpiX=96; DpiY=96
            }
        ) | Out-Null
    } catch {
        $threw = $true
        ShouldBeTrue ($_.Exception.Message -match 'Width')
    }
    ShouldBeTrue $threw
}

Describe 'Stable annotation record contract'
It 'freezes the canonical Core API parameter surfaces' {
    $expected = [ordered]@{
        'New-SnipAnnotation'    = @('Kind','Geometry','Color','StrokeWidth','Opacity','Properties','Z','Id')
        'Copy-SnipAnnotation'   = @('Annotation')
        'Find-SnipAnnotation'   = @('Annotations','ImageX','ImageY','Tolerance')
        'Select-SnipAnnotation' = @('Annotations','ImageX','ImageY','Tolerance')
        'Move-SnipAnnotation'   = @('Annotation','DeltaX','DeltaY','SourceWidth','SourceHeight')
        'Resize-SnipAnnotation' = @('Annotation','Handle','DeltaX','DeltaY','SourceWidth','SourceHeight')
        'Get-SnipCropRectangle' = @('Candidate','SourceWidth','SourceHeight','Preset')
        'Set-SnipCrop'          = @('Action','Candidate','SourceWidth','SourceHeight','Preset')
        'New-SnipEditorSnapshot'= @('Annotations','CropRectangle')
    }
    foreach ($entry in $expected.GetEnumerator()) {
        $command = Get-Command $entry.Key -CommandType Function -ErrorAction Stop
        foreach ($parameterName in $entry.Value) {
            ShouldBeTrue $command.Parameters.ContainsKey($parameterName)
        }
    }
}
It 'New-SnipAnnotation creates every canonical field and distinct nonempty IDs' {
    $geometry = [pscustomobject]@{ Type='Bounds'; X=10; Y=20; Width=30; Height=40 }
    $first = New-SnipAnnotation -Kind Rectangle -Geometry $geometry -Color '#FF8069' `
        -StrokeWidth 3 -Opacity 0.75 -Properties ([ordered]@{ Fill='#00000000' }) -Z 4
    $second = New-SnipAnnotation -Kind Rectangle -Geometry $geometry -Color '#FF8069' `
        -StrokeWidth 3 -Opacity 0.75 -Properties ([ordered]@{ Fill='#00000000' }) -Z 4

    ShouldBe (($first.PSObject.Properties.Name) -join ',') `
        'Id,Kind,Geometry,Color,StrokeWidth,Opacity,Properties,Z'
    ShouldBeTrue (-not [string]::IsNullOrWhiteSpace([string]$first.Id))
    ShouldBeFalse ($first.Id -eq $second.Id)
    $parsedId = [guid]::Empty
    ShouldBeTrue ([guid]::TryParse([string]$first.Id, [ref]$parsedId))
    ShouldBe $first.Kind 'Rectangle'
    ShouldBe $first.Geometry.Type 'Bounds'
    ShouldBe $first.Z 4
}
It 'New-SnipAnnotation preserves an explicit import ID without aliasing inputs' {
    $id = [guid]::NewGuid().ToString()
    $geometry = [pscustomobject]@{
        Type='Points'
        Points=@([pscustomobject]@{X=1;Y=2}, [pscustomobject]@{X=3;Y=4})
    }
    $properties = [ordered]@{ Metadata=[pscustomobject]@{ Tags=[Collections.ArrayList]@('a','b') } }
    $record = New-SnipAnnotation -Kind Pen -Geometry $geometry -Color '#A8EFD7' `
        -StrokeWidth 2 -Opacity 1 -Properties $properties -Z 2 -Id $id

    ShouldBe $record.Id $id
    $record.Geometry.Points[0].X = 99
    $record.Properties.Metadata.Tags[0] = 'changed'
    ShouldBe $geometry.Points[0].X 1
    ShouldBe $properties.Metadata.Tags[0] 'a'
}
It 'Copy-SnipAnnotation rejects a canonical record without a stable ID' {
    $canonicalWithoutId = [pscustomobject][ordered]@{
        Kind='Rectangle'
        Geometry=[pscustomobject]@{Type='Bounds';X=1;Y=2;Width=3;Height=4}
        Color='red'; StrokeWidth=1; Opacity=1; Properties=@{}; Z=0
    }
    $threw = $false
    try {
        Copy-SnipAnnotation -Annotation $canonicalWithoutId | Out-Null
    } catch {
        $threw = $_.Exception -is [ArgumentException]
    }
    ShouldBeTrue $threw
}
It 'Copy-SnipAnnotation preserves ID and deeply copies nested semantic values' {
    $id = [guid]::NewGuid().ToString()
    $source = New-SnipAnnotation -Kind Pen -Geometry ([pscustomobject]@{
        Type='Points'
        Points=[Collections.ArrayList]@(
            [pscustomobject]@{ X=4; Y=5 },
            [pscustomobject]@{ X=8; Y=9 }
        )
    }) -Color '#FFD36B' -StrokeWidth 5 -Opacity 0.4 -Properties ([ordered]@{
        Labels=[Collections.ArrayList]@('one', [pscustomobject]@{ Value=2 })
        Nested=@{ Values=@(3,4); Unrelated='preserved' }
    }) -Z 7 -Id $id

    $copy = Copy-SnipAnnotation -Annotation $source
    ShouldBe $copy.Id $id
    ShouldBeFalse ([object]::ReferenceEquals($source, $copy))
    ShouldBeFalse ([object]::ReferenceEquals($source.Geometry, $copy.Geometry))
    ShouldBeFalse ([object]::ReferenceEquals($source.Geometry.Points, $copy.Geometry.Points))
    ShouldBeFalse ([object]::ReferenceEquals($source.Properties, $copy.Properties))
    ShouldBeFalse ([object]::ReferenceEquals($source.Properties.Labels, $copy.Properties.Labels))
    ShouldBe $copy.Properties.Nested.Unrelated 'preserved'

    $copy.Geometry.Points[0].X = 40
    $copy.Properties.Labels[1].Value = 20
    $copy.Properties.Nested.Values[0] = 30
    ShouldBe $source.Geometry.Points[0].X 4
    ShouldBe $source.Properties.Labels[1].Value 2
    ShouldBe $source.Properties.Nested.Values[0] 3
}
It 'rejects disposable semantic properties without taking ownership' {
    $cache = [IO.MemoryStream]::new()
    try {
        $threw = $false
        try {
            New-SnipAnnotation -Kind Rectangle -Geometry ([pscustomobject]@{
                Type='Bounds';X=1;Y=2;Width=3;Height=4
            }) -Color red -StrokeWidth 1 -Opacity 1 -Properties ([ordered]@{
                Metadata='preserved'; PrivacyCache=$cache
            }) -Z 0 | Out-Null
        } catch {
            $threw = $_.Exception -is [ArgumentException]
        }
        ShouldBeTrue $threw
        ShouldBeTrue $cache.CanWrite
    } finally {
        $cache.Dispose()
    }
}
It 'rejects unsupported mutable reference properties rather than aliasing them' {
    $builder = [Text.StringBuilder]::new('source')
    $source = [pscustomobject][ordered]@{
        Id=[guid]::NewGuid().ToString(); Kind='Rectangle'
        Geometry=[pscustomobject]@{Type='Bounds';X=1;Y=2;Width=3;Height=4}
        Color='red'; StrokeWidth=1; Opacity=1
        Properties=[ordered]@{Builder=$builder; Metadata='preserved'}; Z=0
    }
    $threw = $false
    try {
        Copy-SnipAnnotation -Annotation $source | Out-Null
    } catch {
        $threw = $_.Exception -is [ArgumentException]
    }
    ShouldBeTrue $threw
    ShouldBe $builder.ToString() 'source'
}
It 'canonical copies isolate supported scalar-key nested maps' {
    $nested = [Collections.Specialized.OrderedDictionary]::new()
    $nested.Add('Labels', [Collections.ArrayList]@(
        'one', [pscustomobject]@{ Value=2; Enabled=$true }
    ))
    $nested.Add([int]7, [ordered]@{ Name='seven'; Values=@(3,4) })
    $annotation = New-SnipAnnotation -Kind Rectangle -Geometry ([pscustomobject]@{
        Type='Bounds';X=1;Y=2;Width=30;Height=40
    }) -Color red -StrokeWidth 1 -Opacity 1 -Properties ([ordered]@{
        Nested=$nested; FontSize=[int]14; Visible=$true; Weight=[decimal]1.5
    }) -Z 0

    $copy = Copy-SnipAnnotation -Annotation $annotation
    $annotationSeven = ($annotation.Properties.Nested.GetEnumerator() |
        Where-Object { $_.Key -eq [int]7 } | Select-Object -First 1).Value
    $copySeven = ($copy.Properties.Nested.GetEnumerator() |
        Where-Object { $_.Key -eq [int]7 } | Select-Object -First 1).Value
    ShouldBeFalse ([object]::ReferenceEquals($annotation.Properties.Nested, $copy.Properties.Nested))
    ShouldBeFalse ([object]::ReferenceEquals($annotation.Properties.Nested['Labels'], $copy.Properties.Nested['Labels']))
    ShouldBeFalse ([object]::ReferenceEquals($annotationSeven, $copySeven))
    $copy.Properties.Nested['Labels'][1].Value = 20
    $copySeven.Values[0] = 30
    ShouldBe $annotation.Properties.Nested['Labels'][1].Value 2
    ShouldBe $annotationSeven.Values[0] 3
    ShouldBe $annotation.Properties.FontSize 14
    ShouldBe $annotation.Properties.Visible $true
    ShouldBe $annotation.Properties.Weight ([decimal]1.5)
}
It 'rejects disposable and mutable dictionary keys without changing their source state' {
    $stream = [IO.MemoryStream]::new()
    $builder = [Text.StringBuilder]::new('source-key')
    try {
        $results = [Collections.ArrayList]::new()
        foreach ($key in @($stream, $builder)) {
            $payload = [pscustomobject]@{ Name='source-value' }
            $properties = [Collections.Specialized.OrderedDictionary]::new()
            $properties.Add($key, $payload)
            $source = [pscustomobject][ordered]@{
                Id=[guid]::NewGuid().ToString();Kind='Rectangle'
                Geometry=[pscustomobject]@{Type='Bounds';X=1;Y=2;Width=3;Height=4}
                Color='red';StrokeWidth=1;Opacity=1;Properties=$properties;Z=0
            }
            $threw = $false
            try {
                Copy-SnipAnnotation -Annotation $source | Out-Null
            } catch {
                $threw = $_.Exception -is [ArgumentException]
            }
            [void]$results.Add($threw)
            ShouldBe $properties.Count 1
            ShouldBeTrue ([object]::ReferenceEquals($properties[$key], $payload))
        }
        ShouldBeTrue $stream.CanWrite
        ShouldBe $builder.ToString() 'source-key'
        ShouldBe ($results -join ',') 'True,True'
    } finally {
        $stream.Dispose()
    }
}
It 'canonical copies reject a value type that carries a disposable reference without taking ownership' {
    $stream = [IO.MemoryStream]::new()
    try {
        $pair = [Collections.Generic.KeyValuePair[string,IO.MemoryStream]]::new('Cache', $stream)
        $source = [pscustomobject][ordered]@{
            Id=[guid]::NewGuid().ToString();Kind='Rectangle'
            Geometry=[pscustomobject]@{Type='Bounds';X=1;Y=2;Width=3;Height=4}
            Color='red';StrokeWidth=1;Opacity=1
            Properties=[ordered]@{ Pair=$pair; Metadata='source' };Z=0
        }
        $threw = $false
        try {
            Copy-SnipAnnotation -Annotation $source | Out-Null
        } catch {
            $threw = $_.Exception -is [ArgumentException]
        }
        ShouldBeTrue $stream.CanWrite
        ShouldBeTrue ([object]::ReferenceEquals($source.Properties.Pair.Value, $stream))
        ShouldBe $source.Properties.Metadata 'source'
        ShouldBeTrue $threw
    } finally {
        $stream.Dispose()
    }
}
It 'editor snapshots share canonical records and own their list' {
    $source = New-SnipAnnotation -Kind Rectangle -Geometry ([pscustomobject]@{
        Type='Bounds';X=1;Y=2;Width=3;Height=4 }) -Color red -StrokeWidth 1 -Opacity 1 `
        -Properties ([ordered]@{ Metadata='source' }) -Z 0
    $live = [Collections.ArrayList]@($source)
    $snapshot = New-SnipEditorSnapshot -Annotations $live
    ShouldBeTrue ([object]::ReferenceEquals($snapshot.Annotations[0], $source))
    ShouldBeFalse ([object]::ReferenceEquals($snapshot.Annotations, $live))
    $live.Clear()
    ShouldBe $snapshot.Annotations.Count 1
}
It 'editor snapshots copy dictionary records into canonical ones and keep the ArrayList shape' {
    # A dictionary is not shared (Test-SnipSharedAnnotation); it is copied
    # into a canonical record that keeps its Id, with the canonical defaults.
    $dictionary = @{
        Id='dictionary-rect'; Kind='Rectangle'; Color='red'
        Geometry=[pscustomobject]@{ Type='Bounds'; X=1; Y=2; Width=10; Height=12 }
    }
    $canonical = New-SnipAnnotation -Kind Text -Geometry ([pscustomobject]@{
        Type='TextBounds'; X=20; Y=30; Width=40; Height=10
    }) -Color='green' -StrokeWidth 1 -Opacity 1 -Properties ([ordered]@{
        Text='hello'; FontSize=14
    }) -Z 5
    $copy = (New-SnipEditorSnapshot -Annotations @($dictionary, $canonical)).Annotations

    ShouldBeTrue ($copy -is [Collections.ArrayList])
    ShouldBe $copy.Count 2
    ShouldBeFalse ($copy[0] -is [Collections.IDictionary])
    ShouldBe $copy[0].Id 'dictionary-rect'
    ShouldBe $copy[0].Kind 'Rectangle'
    ShouldBe $copy[0].Geometry.Type 'Bounds'
    ShouldBe $copy[0].Geometry.Height 12
    ShouldBe $copy[0].StrokeWidth 1
    ShouldBe $copy[0].Opacity 1
    ShouldBeFalse ($null -eq $copy[0].Properties)
    ShouldBe $copy[0].Z 0
    ShouldBe $copy[1].Id $canonical.Id
    ShouldBeTrue ([object]::ReferenceEquals($canonical, $copy[1]))

    $again = (New-SnipEditorSnapshot -Annotations $copy).Annotations
    ShouldBeTrue ([object]::ReferenceEquals($copy[0], $again[0]))
    ShouldBe (Select-SnipAnnotation -Annotations $again -ImageX 5 -ImageY 5 -Tolerance 0) 'dictionary-rect'
}
It 'editor snapshots preserve IDs, share records and isolate the crop record' {
    $annotation = New-SnipAnnotation -Kind Pen -Geometry ([pscustomobject]@{
        Type='Points'; Points=@([pscustomobject]@{X=3;Y=4},[pscustomobject]@{X=20;Y=10})
    }) -Color red -StrokeWidth 2 -Opacity 1 -Properties ([ordered]@{
        Metadata=[pscustomobject]@{Tags=[Collections.ArrayList]@('one','two')}
    }) -Z 0
    $crop = [pscustomobject]@{ X=5; Y=6; Width=70; Height=50 }
    $snapshot = New-SnipEditorSnapshot -Annotations @($annotation) -CropRectangle $crop

    ShouldBe (($snapshot.PSObject.Properties.Name) -join ',') 'Version,Annotations,CropRectangle'
    ShouldBe $snapshot.Version 1
    ShouldBeTrue ($snapshot.Annotations -is [Collections.ArrayList])
    ShouldBe $snapshot.Annotations[0].Id $annotation.Id
    ShouldBeTrue ([object]::ReferenceEquals($snapshot.Annotations[0], $annotation))
    ShouldBeFalse ([object]::ReferenceEquals($snapshot.CropRectangle, $crop))
    $snapshot.CropRectangle.X = 88
    ShouldBe $crop.X 5
}

Describe 'Annotation hit and selection contract'
It 'Find-SnipAnnotation chooses greatest Z and the later list member on a tie' {
    $low = New-SnipAnnotation -Kind Rectangle -Geometry ([pscustomobject]@{
        Type='Bounds'; X=0; Y=0; Width=40; Height=40
    }) -Color low -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 1
    $tieEarlier = New-SnipAnnotation -Kind Rectangle -Geometry ([pscustomobject]@{
        Type='Bounds'; X=5; Y=5; Width=30; Height=30
    }) -Color earlier -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 9
    $tieLater = New-SnipAnnotation -Kind Rectangle -Geometry ([pscustomobject]@{
        Type='Bounds'; X=10; Y=10; Width=20; Height=20
    }) -Color later -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 9

    $hit = Find-SnipAnnotation -Annotations @($low,$tieEarlier,$tieLater) `
        -ImageX 15 -ImageY 15 -Tolerance 0
    ShouldBe $hit.Id $tieLater.Id
    ShouldBe $hit.Color 'later'
}
It 'Find-SnipAnnotation copies semantic properties only for the selected winner' {
    $script:FindCopyProbeCount = 0
    try {
        $expensiveProperties = [pscustomobject]@{}
        $expensiveProperties | Add-Member -MemberType ScriptProperty -Name Probe -Value {
            $script:FindCopyProbeCount++
            'evaluated'
        }
        $loser = [pscustomobject][ordered]@{
            Id=[guid]::NewGuid().ToString(); Kind='Rectangle'
            Geometry=[pscustomobject]@{Type='Bounds';X=100;Y=100;Width=20;Height=20}
            Color='red'; StrokeWidth=1; Opacity=1; Properties=$expensiveProperties; Z=99
        }
        $winner = New-SnipAnnotation -Kind Rectangle -Geometry ([pscustomobject]@{
            Type='Bounds';X=0;Y=0;Width=20;Height=20
        }) -Color green -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 1

        $hit = Find-SnipAnnotation -Annotations @($loser,$winner) -ImageX 5 -ImageY 5 -Tolerance 0
        ShouldBe $hit.Id $winner.Id
        ShouldBe $script:FindCopyProbeCount 0
    } finally {
        Remove-Variable FindCopyProbeCount -Scope Script -ErrorAction SilentlyContinue
    }
}
It 'Find-SnipAnnotation hits bounds line points text and step geometry' {
    $cases = @(
        @{ Kind='Rectangle'; Geometry=[pscustomobject]@{Type='Bounds';X=2;Y=3;Width=10;Height=8}; X=5; Y=6 }
        @{ Kind='Arrow'; Geometry=[pscustomobject]@{Type='Line';Start=[pscustomobject]@{X=20;Y=10};End=[pscustomobject]@{X=30;Y=20}}; X=25; Y=15 }
        @{ Kind='Pen'; Geometry=[pscustomobject]@{Type='Points';Points=@([pscustomobject]@{X=40;Y=5},[pscustomobject]@{X=50;Y=5},[pscustomobject]@{X=55;Y=10})}; X=45; Y=6 }
        @{ Kind='Text'; Geometry=[pscustomobject]@{Type='TextBounds';X=5;Y=30;Width=20;Height=10}; X=12; Y=35 }
        @{ Kind='Steps'; Geometry=[pscustomobject]@{Type='StepBounds';X=35;Y=30;Width=12;Height=12}; X=40; Y=36 }
    )
    foreach ($case in $cases) {
        $annotation = New-SnipAnnotation -Kind $case.Kind -Geometry $case.Geometry `
            -Color white -StrokeWidth 2 -Opacity 1 -Properties @{} -Z 0
        $hit = Find-SnipAnnotation -Annotations @($annotation) `
            -ImageX $case.X -ImageY $case.Y -Tolerance 1
        ShouldBe $hit.Id $annotation.Id
    }
}
It 'Find-SnipAnnotation uses half-open bounds and segment tolerance' {
    $bounds = New-SnipAnnotation -Kind Rectangle -Geometry ([pscustomobject]@{
        Type='Bounds'; X=10; Y=10; Width=10; Height=10
    }) -Color white -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 0
    $line = New-SnipAnnotation -Kind Line -Geometry ([pscustomobject]@{
        Type='Line'; Start=[pscustomobject]@{X=30;Y=10}; End=[pscustomobject]@{X=40;Y=10}
    }) -Color white -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 1

    ShouldBe (Find-SnipAnnotation -Annotations @($bounds) -ImageX 19 -ImageY 19 -Tolerance 0).Id $bounds.Id
    ShouldBe (Find-SnipAnnotation -Annotations @($bounds) -ImageX 20 -ImageY 15 -Tolerance 0) $null
    ShouldBe (Find-SnipAnnotation -Annotations @($line) -ImageX 35 -ImageY 12 -Tolerance 1) $null
    ShouldBe (Find-SnipAnnotation -Annotations @($line) -ImageX 35 -ImageY 12 -Tolerance 2).Id $line.Id
}
It 'Find-SnipAnnotation hits highlight rect arrow and text records' {
    $records = @(
        New-SnipAnnotation -Id 'hit-highlight' -Kind Highlight -Geometry ([pscustomobject]@{
            Type='Bounds'; X=0; Y=0; Width=10; Height=10 }) -Color yellow -StrokeWidth 1 `
            -Opacity 1 -Properties ([ordered]@{}) -Z 0
        New-SnipAnnotation -Id 'hit-rect' -Kind Rectangle -Geometry ([pscustomobject]@{
            Type='Bounds'; X=20; Y=0; Width=10; Height=10 }) -Color red -StrokeWidth 1 `
            -Opacity 1 -Properties ([ordered]@{}) -Z 0
        New-SnipAnnotation -Id 'hit-arrow' -Kind Arrow -Geometry ([pscustomobject]@{
            Type='Line'; Start=[pscustomobject]@{X=40;Y=0}; End=[pscustomobject]@{X=50;Y=10} }) `
            -Color green -StrokeWidth 1 -Opacity 1 -Properties ([ordered]@{}) -Z 0
        New-SnipAnnotation -Id 'hit-text' -Kind Text -Geometry ([pscustomobject]@{
            Type='TextBounds'; X=60; Y=0; Width=20; Height=10 }) -Color white -StrokeWidth 1 `
            -Opacity 1 -Properties ([ordered]@{ Text='hello'; FontSize=14 }) -Z 0
    )
    ForEachCase @(
        @{X=5;Y=5;Id='hit-highlight';Kind='Highlight'}
        @{X=25;Y=5;Id='hit-rect';Kind='Rectangle'}
        @{X=45;Y=5;Id='hit-arrow';Kind='Arrow'}
        @{X=65;Y=5;Id='hit-text';Kind='Text'}
    ) {
        param($probe)
        $hit = Find-SnipAnnotation -Annotations $records -ImageX $probe.X -ImageY $probe.Y -Tolerance 1
        ShouldBe $hit.Id $probe.Id
        ShouldBe $hit.Kind $probe.Kind
    }
}
It 'Find-SnipAnnotation safely misses unsupported degenerate and separated geometry' {
    $unsupported = New-SnipAnnotation -Kind Future -Geometry ([pscustomobject]@{
        Type='FutureGeometry'; Payload=@{X=1;Y=2}
    }) -Color white -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 99
    $degenerate = New-SnipAnnotation -Kind Rectangle -Geometry ([pscustomobject]@{
        Type='Bounds'; X=5; Y=5; Width=0; Height=10
    }) -Color white -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 50
    $emptyPoints = New-SnipAnnotation -Kind Pen -Geometry ([pscustomobject]@{
        Type='Points'; Points=@()
    }) -Color white -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 40
    $zeroLine = New-SnipAnnotation -Kind Line -Geometry ([pscustomobject]@{
        Type='Line';Start=[pscustomobject]@{X=8;Y=8};End=[pscustomobject]@{X=8;Y=8}
    }) -Color white -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 30
    $separated = New-SnipAnnotation -Kind Line -Geometry ([pscustomobject]@{
        Type='Line';Start=[pscustomobject]@{X=50;Y=50};End=[pscustomobject]@{X=60;Y=60}
    }) -Color white -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 0

    ShouldBe (Find-SnipAnnotation -Annotations @($unsupported,$degenerate,$emptyPoints,$zeroLine,$separated) `
        -ImageX 8 -ImageY 8 -Tolerance 0) $null
    ShouldBe (Find-SnipAnnotation -Annotations $null -ImageX 8 -ImageY 8 -Tolerance 0) $null
}
It 'Select-SnipAnnotation returns the topmost stable ID and null on a miss' {
    $annotation = New-SnipAnnotation -Kind Rectangle -Geometry ([pscustomobject]@{
        Type='Bounds'; X=5; Y=5; Width=10; Height=10
    }) -Color white -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 0
    ShouldBe (Select-SnipAnnotation -Annotations @($annotation) -ImageX 7 -ImageY 7 -Tolerance 0) $annotation.Id
    ShouldBe (Select-SnipAnnotation -Annotations @($annotation) -ImageX 50 -ImageY 50 -Tolerance 0) $null
}

Describe 'Annotation movement and resize contract'
It 'Move-SnipAnnotation preserves ID while moving every geometry type' {
    $cases = @(
        @{Type='Bounds'; Geometry=[pscustomobject]@{Type='Bounds';X=10;Y=10;Width=20;Height=10}; X='X'; Before=10; After=11}
        @{Type='TextBounds'; Geometry=[pscustomobject]@{Type='TextBounds';X=10;Y=20;Width=20;Height=10}; X='X'; Before=10; After=11}
        @{Type='StepBounds'; Geometry=[pscustomobject]@{Type='StepBounds';X=20;Y=10;Width=10;Height=10}; X='X'; Before=20; After=21}
        @{Type='Line'; Geometry=[pscustomobject]@{Type='Line';Start=[pscustomobject]@{X=10;Y=10};End=[pscustomobject]@{X=20;Y=20}}; X='Start'; Before=10; After=11}
        @{Type='Points'; Geometry=[pscustomobject]@{Type='Points';Points=@([pscustomobject]@{X=10;Y=10},[pscustomobject]@{X=20;Y=20})}; X='Points'; Before=10; After=11}
    )
    foreach ($case in $cases) {
        $annotation = New-SnipAnnotation -Kind $case.Type -Geometry $case.Geometry `
            -Color white -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 0
        $moved = Move-SnipAnnotation -Annotation $annotation -DeltaX 1 -DeltaY 10 `
            -SourceWidth 100 -SourceHeight 100
        ShouldBe $moved.Id $annotation.Id
        ShouldBeFalse ([object]::ReferenceEquals($moved, $annotation))
        switch ($case.X) {
            'X' { ShouldBe $moved.Geometry.X $case.After; ShouldBe $annotation.Geometry.X $case.Before }
            'Start' { ShouldBe $moved.Geometry.Start.X $case.After; ShouldBe $moved.Geometry.Start.Y 20; ShouldBe $annotation.Geometry.Start.Y 10 }
            'Points' { ShouldBe $moved.Geometry.Points[0].X $case.After; ShouldBe $moved.Geometry.Points[0].Y 20; ShouldBe $annotation.Geometry.Points[0].Y 10 }
        }
    }
}
It 'Move-SnipAnnotation clamps a uniform translation without resizing geometry' {
    $bounds = New-SnipAnnotation -Kind Rectangle -Geometry ([pscustomobject]@{
        Type='Bounds'; X=80; Y=2; Width=20; Height=10
    }) -Color white -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 0
    $line = New-SnipAnnotation -Kind Line -Geometry ([pscustomobject]@{
        Type='Line';Start=[pscustomobject]@{X=2;Y=2};End=[pscustomobject]@{X=8;Y=8}
    }) -Color white -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 0
    $points = New-SnipAnnotation -Kind Pen -Geometry ([pscustomobject]@{
        Type='Points';Points=@([pscustomobject]@{X=90;Y=90},[pscustomobject]@{X=99;Y=99})
    }) -Color white -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 0

    $movedBounds = Move-SnipAnnotation -Annotation $bounds -DeltaX 10 -DeltaY -10 -SourceWidth 100 -SourceHeight 100
    ShouldBe $movedBounds.Geometry.X 80
    ShouldBe $movedBounds.Geometry.Y 0
    ShouldBe $movedBounds.Geometry.Width 20
    ShouldBe $movedBounds.Geometry.Height 10
    $movedLine = Move-SnipAnnotation -Annotation $line -DeltaX -10 -DeltaY -10 -SourceWidth 100 -SourceHeight 100
    ShouldBe $movedLine.Geometry.Start.X 0
    ShouldBe $movedLine.Geometry.Start.Y 0
    ShouldBe $movedLine.Geometry.End.X 6
    ShouldBe $movedLine.Geometry.End.Y 6
    $movedPoints = Move-SnipAnnotation -Annotation $points -DeltaX 10 -DeltaY 10 -SourceWidth 100 -SourceHeight 100
    ShouldBe $movedPoints.Geometry.Points[0].X 90
    ShouldBe $movedPoints.Geometry.Points[1].X 99
}
It 'Move-SnipAnnotation rejects geometry spans larger than the source without mutation' {
    $cases = @(
        (New-SnipAnnotation -Kind Rectangle -Geometry ([pscustomobject]@{
            Type='Bounds';X=0;Y=0;Width=101;Height=10
        }) -Color white -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 0),
        (New-SnipAnnotation -Kind Line -Geometry ([pscustomobject]@{
            Type='Line';Start=[pscustomobject]@{X=0;Y=0};End=[pscustomobject]@{X=100;Y=10}
        }) -Color white -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 0),
        (New-SnipAnnotation -Kind Pen -Geometry ([pscustomobject]@{
            Type='Points';Points=@([pscustomobject]@{X=0;Y=0},[pscustomobject]@{X=100;Y=10})
        }) -Color white -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 0)
    )
    foreach ($annotation in $cases) {
        $before = Copy-SnipAnnotation -Annotation $annotation
        $threw = $false
        try {
            Move-SnipAnnotation -Annotation $annotation -DeltaX 0 -DeltaY 0 `
                -SourceWidth 100 -SourceHeight 100 | Out-Null
        } catch {
            $threw = $_.Exception -is [ArgumentException]
        }
        ShouldBeTrue $threw
        ShouldBe $annotation.Id $before.Id
        ShouldBe $annotation.Geometry.Type $before.Geometry.Type
    }
}
It 'Resize-SnipAnnotation normalizes crossed bound edges and enforces one-pixel minima' {
    $annotation = New-SnipAnnotation -Kind Rectangle -Geometry ([pscustomobject]@{
        Type='Bounds'; X=10; Y=10; Width=20; Height=20
    }) -Color white -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 0
    $crossed = Resize-SnipAnnotation -Annotation $annotation -Handle TopLeft `
        -DeltaX 25 -DeltaY 25 -SourceWidth 100 -SourceHeight 100
    ShouldBe $crossed.Id $annotation.Id
    ShouldBe $crossed.Geometry.X 30
    ShouldBe $crossed.Geometry.Y 30
    ShouldBe $crossed.Geometry.Width 5
    ShouldBe $crossed.Geometry.Height 5
    $minimum = Resize-SnipAnnotation -Annotation $annotation -Handle Left `
        -DeltaX 20 -DeltaY 0 -SourceWidth 100 -SourceHeight 100
    ShouldBe $minimum.Geometry.X 29
    ShouldBe $minimum.Geometry.Width 1
    ShouldBe $annotation.Geometry.X 10
    ShouldBe $annotation.Geometry.Width 20
}
It 'Resize-SnipAnnotation clamps every bounds handle to the half-open source' {
    $annotation = New-SnipAnnotation -Kind Rectangle -Geometry ([pscustomobject]@{
        Type='Bounds'; X=10; Y=10; Width=20; Height=15
    }) -Color white -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 0
    $cases = @(
        @{Handle='TopLeft';DX=-100;DY=-100;X=0;Y=0;W=30;H=25}
        @{Handle='Top';DX=0;DY=-100;X=10;Y=0;W=20;H=25}
        @{Handle='TopRight';DX=100;DY=-100;X=10;Y=0;W=40;H=25}
        @{Handle='Right';DX=100;DY=0;X=10;Y=10;W=40;H=15}
        @{Handle='BottomRight';DX=100;DY=100;X=10;Y=10;W=40;H=30}
        @{Handle='Bottom';DX=0;DY=100;X=10;Y=10;W=20;H=30}
        @{Handle='BottomLeft';DX=-100;DY=100;X=0;Y=10;W=30;H=30}
        @{Handle='Left';DX=-100;DY=0;X=0;Y=10;W=30;H=15}
    )
    foreach ($case in $cases) {
        $resized = Resize-SnipAnnotation -Annotation $annotation -Handle $case.Handle `
            -DeltaX $case.DX -DeltaY $case.DY -SourceWidth 50 -SourceHeight 40
        ShouldBe $resized.Geometry.X $case.X
        ShouldBe $resized.Geometry.Y $case.Y
        ShouldBe $resized.Geometry.Width $case.W
        ShouldBe $resized.Geometry.Height $case.H
        ShouldBeTrue (($resized.Geometry.X + $resized.Geometry.Width) -le 50)
        ShouldBeTrue (($resized.Geometry.Y + $resized.Geometry.Height) -le 40)
    }
}
It 'Resize-SnipAnnotation handles TextBounds and StepBounds as resizable bounds' {
    foreach ($type in 'TextBounds','StepBounds') {
        $annotation = New-SnipAnnotation -Kind $type -Geometry ([pscustomobject]@{
            Type=$type; X=10; Y=10; Width=20; Height=15
        }) -Color white -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 0
        $resized = Resize-SnipAnnotation -Annotation $annotation -Handle BottomRight `
            -DeltaX 5 -DeltaY 7 -SourceWidth 100 -SourceHeight 100
        ShouldBe $resized.Geometry.Type $type
        ShouldBe $resized.Geometry.Width 25
        ShouldBe $resized.Geometry.Height 22
        ShouldBe $resized.Id $annotation.Id
    }
}
It 'Resize-SnipAnnotation moves line endpoints independently and preserves ID' {
    $annotation = New-SnipAnnotation -Kind Arrow -Geometry ([pscustomobject]@{
        Type='Line';Start=[pscustomobject]@{X=10;Y=10};End=[pscustomobject]@{X=20;Y=20}
    }) -Color white -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 0
    $start = Resize-SnipAnnotation -Annotation $annotation -Handle Start `
        -DeltaX -99 -DeltaY 5 -SourceWidth 30 -SourceHeight 25
    ShouldBe $start.Id $annotation.Id
    ShouldBe $start.Geometry.Start.X 0
    ShouldBe $start.Geometry.Start.Y 15
    ShouldBe $start.Geometry.End.X 20
    ShouldBe $start.Geometry.End.Y 20
    $end = Resize-SnipAnnotation -Annotation $annotation -Handle End `
        -DeltaX 99 -DeltaY 99 -SourceWidth 30 -SourceHeight 25
    ShouldBe $end.Geometry.Start.X 10
    ShouldBe $end.Geometry.End.X 29
    ShouldBe $end.Geometry.End.Y 24
}
It 'Resize-SnipAnnotation scales point geometry from the opposite handle without aliasing' {
    $annotation = New-SnipAnnotation -Kind Pen -Geometry ([pscustomobject]@{
        Type='Points';Points=@(
            [pscustomobject]@{X=10;Y=10},
            [pscustomobject]@{X=15;Y=15},
            [pscustomobject]@{X=20;Y=20}
        )
    }) -Color white -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 0
    $resized = Resize-SnipAnnotation -Annotation $annotation -Handle BottomRight `
        -DeltaX 10 -DeltaY 20 -SourceWidth 100 -SourceHeight 100
    ShouldBe $resized.Id $annotation.Id
    ShouldBe $resized.Geometry.Points[0].X 10
    ShouldBe $resized.Geometry.Points[0].Y 10
    ShouldBe $resized.Geometry.Points[1].X 20
    ShouldBe $resized.Geometry.Points[1].Y 25
    ShouldBe $resized.Geometry.Points[2].X 30
    ShouldBe $resized.Geometry.Points[2].Y 40
    ShouldBe $annotation.Geometry.Points[1].X 15
    ShouldBeFalse ([object]::ReferenceEquals($resized.Geometry.Points, $annotation.Geometry.Points))
}
It 'Resize-SnipAnnotation rejects nonpositive and oversized bounds without mutation' {
    $cases = @(
        @{X=10;Y=10;W=0;H=10},
        @{X=10;Y=10;W=10;H=-1},
        @{X=10;Y=10;W=101;H=10},
        @{X=10;Y=10;W=10;H=81}
    )
    $results = [Collections.ArrayList]::new()
    foreach ($case in $cases) {
        $annotation = New-SnipAnnotation -Kind Rectangle -Geometry ([pscustomobject]@{
            Type='Bounds';X=$case.X;Y=$case.Y;Width=$case.W;Height=$case.H
        }) -Color white -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 0
        $threw = $false
        try {
            Resize-SnipAnnotation -Annotation $annotation -Handle Right -DeltaX 0 -DeltaY 0 `
                -SourceWidth 100 -SourceHeight 80 | Out-Null
        } catch {
            $threw = $_.Exception -is [ArgumentException]
        }
        [void]$results.Add($threw)
        ShouldBe $annotation.Geometry.X $case.X
        ShouldBe $annotation.Geometry.Y $case.Y
        ShouldBe $annotation.Geometry.Width $case.W
        ShouldBe $annotation.Geometry.Height $case.H
    }
    ShouldBe ($results -join ',') 'True,True,True,True'
}
It 'Resize-SnipAnnotation shifts stationary bounds axes inside source for every bounds kind' {
    $cases = @(
        @{Type='Bounds';X=-10;Y=10;W=20;H=15;Handle='Bottom';DX=0;DY=5;OutX=0;OutY=10;OutW=20;OutH=20},
        @{Type='TextBounds';X=95;Y=-5;W=20;H=15;Handle='Right';DX=-5;DY=0;OutX=80;OutY=0;OutW=15;OutH=15},
        @{Type='StepBounds';X=90;Y=75;W=20;H=10;Handle='Left';DX=-5;DY=0;OutX=75;OutY=70;OutW=25;OutH=10}
    )
    foreach ($case in $cases) {
        $annotation = New-SnipAnnotation -Kind $case.Type -Geometry ([pscustomobject]@{
            Type=$case.Type;X=$case.X;Y=$case.Y;Width=$case.W;Height=$case.H
        }) -Color white -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 0
        $resized = Resize-SnipAnnotation -Annotation $annotation -Handle $case.Handle `
            -DeltaX $case.DX -DeltaY $case.DY -SourceWidth 100 -SourceHeight 80
        ShouldBe $resized.Id $annotation.Id
        ShouldBe $resized.Geometry.X $case.OutX
        ShouldBe $resized.Geometry.Y $case.OutY
        ShouldBe $resized.Geometry.Width $case.OutW
        ShouldBe $resized.Geometry.Height $case.OutH
        ShouldBeTrue ($resized.Geometry.X -ge 0 -and $resized.Geometry.Y -ge 0)
        ShouldBeTrue (($resized.Geometry.X + $resized.Geometry.Width) -le 100)
        ShouldBeTrue (($resized.Geometry.Y + $resized.Geometry.Height) -le 80)
        ShouldBe $annotation.Geometry.X $case.X
        ShouldBe $annotation.Geometry.Y $case.Y
    }
}
It 'Resize-SnipAnnotation normalizes before a bounds handle crosses its opposite edge' {
    $annotation = New-SnipAnnotation -Kind Rectangle -Geometry ([pscustomobject]@{
        Type='Bounds';X=-10;Y=10;Width=20;Height=15
    }) -Color white -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 0
    $resized = Resize-SnipAnnotation -Annotation $annotation -Handle Left `
        -DeltaX 30 -DeltaY 0 -SourceWidth 100 -SourceHeight 80
    ShouldBe $resized.Id $annotation.Id
    ShouldBe $resized.Geometry.X 20
    ShouldBe $resized.Geometry.Y 10
    ShouldBe $resized.Geometry.Width 10
    ShouldBe $resized.Geometry.Height 15
    ShouldBe $annotation.Geometry.X -10
    ShouldBe $annotation.Geometry.Width 20
}
It 'Resize-SnipAnnotation shifts a whole line inside before moving one endpoint' {
    $annotation = New-SnipAnnotation -Kind Arrow -Geometry ([pscustomobject]@{
        Type='Line';Start=[pscustomobject]@{X=90;Y=-10};End=[pscustomobject]@{X=120;Y=20}
    }) -Color white -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 0
    $resized = Resize-SnipAnnotation -Annotation $annotation -Handle Start `
        -DeltaX -5 -DeltaY 5 -SourceWidth 100 -SourceHeight 50
    ShouldBe $resized.Id $annotation.Id
    ShouldBe $resized.Geometry.Start.X 64
    ShouldBe $resized.Geometry.Start.Y 5
    ShouldBe $resized.Geometry.End.X 99
    ShouldBe $resized.Geometry.End.Y 30
    ShouldBe $annotation.Geometry.Start.X 90
    ShouldBe $annotation.Geometry.End.X 120
}
It 'Resize-SnipAnnotation rejects degenerate and oversized line spans but permits a vertical line' {
    $invalid = @(
        @{Start=[pscustomobject]@{X=10;Y=10};End=[pscustomobject]@{X=10;Y=10}},
        @{Start=[pscustomobject]@{X=0;Y=10};End=[pscustomobject]@{X=100;Y=10}},
        @{Start=[pscustomobject]@{X=10;Y=0};End=[pscustomobject]@{X=10;Y=50}}
    )
    $results = [Collections.ArrayList]::new()
    foreach ($geometry in $invalid) {
        $annotation = New-SnipAnnotation -Kind Arrow -Geometry ([pscustomobject]@{
            Type='Line';Start=$geometry.Start;End=$geometry.End
        }) -Color white -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 0
        $threw = $false
        try {
            Resize-SnipAnnotation -Annotation $annotation -Handle Start -DeltaX 0 -DeltaY 0 `
                -SourceWidth 100 -SourceHeight 50 | Out-Null
        } catch {
            $threw = $_.Exception -is [ArgumentException]
        }
        [void]$results.Add($threw)
        ShouldBe $annotation.Geometry.Start.X $geometry.Start.X
        ShouldBe $annotation.Geometry.Start.Y $geometry.Start.Y
        ShouldBe $annotation.Geometry.End.X $geometry.End.X
        ShouldBe $annotation.Geometry.End.Y $geometry.End.Y
    }
    ShouldBe ($results -join ',') 'True,True,True'

    $vertical = New-SnipAnnotation -Kind Arrow -Geometry ([pscustomobject]@{
        Type='Line';Start=[pscustomobject]@{X=10;Y=-5};End=[pscustomobject]@{X=10;Y=20}
    }) -Color white -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 0
    $resized = Resize-SnipAnnotation -Annotation $vertical -Handle End `
        -DeltaX 0 -DeltaY 5 -SourceWidth 100 -SourceHeight 50
    ShouldBe $resized.Geometry.Start.X 10
    ShouldBe $resized.Geometry.Start.Y 0
    ShouldBe $resized.Geometry.End.X 10
    ShouldBe $resized.Geometry.End.Y 30
}
It 'Resize-SnipAnnotation shifts untouched point axes before scaling from a handle' {
    $verticalOutside = New-SnipAnnotation -Kind Pen -Geometry ([pscustomobject]@{
        Type='Points';Points=@(
            [pscustomobject]@{X=10;Y=-5},[pscustomobject]@{X=15;Y=5},[pscustomobject]@{X=20;Y=15}
        )
    }) -Color white -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 0
    $horizontalResize = Resize-SnipAnnotation -Annotation $verticalOutside -Handle Right `
        -DeltaX 10 -DeltaY 0 -SourceWidth 50 -SourceHeight 30
    ShouldBe $horizontalResize.Id $verticalOutside.Id
    ShouldBe (($horizontalResize.Geometry.Points | ForEach-Object X) -join ',') '10,20,30'
    ShouldBe (($horizontalResize.Geometry.Points | ForEach-Object Y) -join ',') '0,10,20'
    ShouldBe (($verticalOutside.Geometry.Points | ForEach-Object Y) -join ',') '-5,5,15'

    $horizontalOutside = New-SnipAnnotation -Kind Pen -Geometry ([pscustomobject]@{
        Type='Points';Points=@(
            [pscustomobject]@{X=45;Y=5},[pscustomobject]@{X=55;Y=10},[pscustomobject]@{X=65;Y=15}
        )
    }) -Color white -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 0
    $verticalResize = Resize-SnipAnnotation -Annotation $horizontalOutside -Handle Bottom `
        -DeltaX 0 -DeltaY 5 -SourceWidth 50 -SourceHeight 30
    ShouldBe $verticalResize.Id $horizontalOutside.Id
    ShouldBe (($verticalResize.Geometry.Points | ForEach-Object X) -join ',') '29,39,49'
    ShouldBe (($verticalResize.Geometry.Points | ForEach-Object Y) -join ',') '5,13,20'
    ShouldBe (($horizontalOutside.Geometry.Points | ForEach-Object X) -join ',') '45,55,65'
}
It 'Resize-SnipAnnotation rejects empty degenerate and oversized point spans without mutation' {
    $cases = @(
        @(),
        @([pscustomobject]@{X=10;Y=10},[pscustomobject]@{X=10;Y=10}),
        @([pscustomobject]@{X=0;Y=10},[pscustomobject]@{X=50;Y=10}),
        @([pscustomobject]@{X=10;Y=0},[pscustomobject]@{X=10;Y=30})
    )
    $results = [Collections.ArrayList]::new()
    foreach ($points in $cases) {
        $annotation = New-SnipAnnotation -Kind Pen -Geometry ([pscustomobject]@{
            Type='Points';Points=$points
        }) -Color white -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 0
        $before = @(($annotation.Geometry.Points | ForEach-Object { "$($_.X),$($_.Y)" })) -join ';'
        $threw = $false
        try {
            Resize-SnipAnnotation -Annotation $annotation -Handle Right -DeltaX 1 -DeltaY 0 `
                -SourceWidth 50 -SourceHeight 30 | Out-Null
        } catch {
            $threw = $_.Exception -is [ArgumentException]
        }
        [void]$results.Add($threw)
        $after = @(($annotation.Geometry.Points | ForEach-Object { "$($_.X),$($_.Y)" })) -join ';'
        ShouldBe $after $before
    }
    ShouldBe ($results -join ',') 'True,True,True,True'
}
It 'Resize-SnipAnnotation rejects handle deltas that collapse line or point extent' {
    $line = New-SnipAnnotation -Kind Arrow -Geometry ([pscustomobject]@{
        Type='Line';Start=[pscustomobject]@{X=10;Y=10};End=[pscustomobject]@{X=20;Y=20}
    }) -Color white -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 0
    $lineThrew = $false
    try {
        Resize-SnipAnnotation -Annotation $line -Handle Start -DeltaX 10 -DeltaY 10 `
            -SourceWidth 100 -SourceHeight 100 | Out-Null
    } catch {
        $lineThrew = $_.Exception -is [ArgumentException]
    }
    ShouldBe $line.Geometry.Start.X 10
    ShouldBe $line.Geometry.Start.Y 10
    ShouldBe $line.Geometry.End.X 20
    ShouldBe $line.Geometry.End.Y 20

    $points = New-SnipAnnotation -Kind Pen -Geometry ([pscustomobject]@{
        Type='Points';Points=@([pscustomobject]@{X=10;Y=10},[pscustomobject]@{X=20;Y=20})
    }) -Color white -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 0
    $pointsThrew = $false
    try {
        Resize-SnipAnnotation -Annotation $points -Handle BottomRight -DeltaX -10 -DeltaY -10 `
            -SourceWidth 100 -SourceHeight 100 | Out-Null
    } catch {
        $pointsThrew = $_.Exception -is [ArgumentException]
    }
    ShouldBe (($points.Geometry.Points | ForEach-Object { "$($_.X),$($_.Y)" }) -join ';') '10,10;20,20'
    ShouldBe "$lineThrew,$pointsThrew" 'True,True'
}
It 'Resize-SnipAnnotation clamps extreme integer deltas for every geometry family' {
    $bounds = New-SnipAnnotation -Kind Rectangle -Geometry ([pscustomobject]@{
        Type='Bounds';X=10;Y=10;Width=20;Height=20
    }) -Color white -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 0
    $maximumBounds = Resize-SnipAnnotation -Annotation $bounds -Handle BottomRight `
        -DeltaX ([int]::MaxValue) -DeltaY ([int]::MaxValue) -SourceWidth 100 -SourceHeight 100
    ShouldBe "$($maximumBounds.Geometry.X),$($maximumBounds.Geometry.Y),$($maximumBounds.Geometry.Width),$($maximumBounds.Geometry.Height)" '10,10,90,90'
    $minimumBounds = Resize-SnipAnnotation -Annotation $bounds -Handle TopLeft `
        -DeltaX ([int]::MinValue) -DeltaY ([int]::MinValue) -SourceWidth 100 -SourceHeight 100
    ShouldBe "$($minimumBounds.Geometry.X),$($minimumBounds.Geometry.Y),$($minimumBounds.Geometry.Width),$($minimumBounds.Geometry.Height)" '0,0,30,30'

    $line = New-SnipAnnotation -Kind Arrow -Geometry ([pscustomobject]@{
        Type='Line';Start=[pscustomobject]@{X=10;Y=10};End=[pscustomobject]@{X=20;Y=20}
    }) -Color white -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 0
    $maximumLine = Resize-SnipAnnotation -Annotation $line -Handle End `
        -DeltaX ([int]::MaxValue) -DeltaY ([int]::MaxValue) -SourceWidth 100 -SourceHeight 100
    ShouldBe "$($maximumLine.Geometry.Start.X),$($maximumLine.Geometry.Start.Y)" '10,10'
    ShouldBe "$($maximumLine.Geometry.End.X),$($maximumLine.Geometry.End.Y)" '99,99'

    $points = New-SnipAnnotation -Kind Pen -Geometry ([pscustomobject]@{
        Type='Points';Points=@(
            [pscustomobject]@{X=10;Y=10},[pscustomobject]@{X=15;Y=15},[pscustomobject]@{X=20;Y=20}
        )
    }) -Color white -StrokeWidth 1 -Opacity 1 -Properties @{} -Z 0
    $maximumPoints = Resize-SnipAnnotation -Annotation $points -Handle Right `
        -DeltaX ([int]::MaxValue) -DeltaY 0 -SourceWidth 100 -SourceHeight 100
    ShouldBe (($maximumPoints.Geometry.Points | ForEach-Object X) -join ',') '10,55,99'
    ShouldBe (($maximumPoints.Geometry.Points | ForEach-Object Y) -join ',') '10,15,20'
    ShouldBe "$($bounds.Geometry.Width),$($line.Geometry.End.X),$($points.Geometry.Points[2].X)" '20,20,20'
}

Describe 'Non-destructive crop contract'
It 'Get-SnipCropRectangle normalizes and clamps a Free draft at every source edge' {
    $cases = @(
        @{Candidate=[pscustomobject]@{X=-10;Y=-20;Width=50;Height=60};X=0;Y=0;W=40;H=40}
        @{Candidate=[pscustomobject]@{X=90;Y=70;Width=30;Height=20};X=90;Y=70;W=10;H=10}
        @{Candidate=[pscustomobject]@{X=90;Y=70;Width=-100;Height=-90};X=0;Y=0;W=90;H=70}
    )
    foreach ($case in $cases) {
        $rect = Get-SnipCropRectangle -Candidate $case.Candidate -SourceWidth 100 -SourceHeight 80 -Preset Free
        ShouldBe $rect.X $case.X
        ShouldBe $rect.Y $case.Y
        ShouldBe $rect.Width $case.W
        ShouldBe $rect.Height $case.H
    }
    ShouldBe (Get-SnipCropRectangle -Candidate ([pscustomobject]@{X=110;Y=90;Width=5;Height=5}) `
        -SourceWidth 100 -SourceHeight 80 -Preset Free) $null
}
It 'Get-SnipCropRectangle uses the original source aspect in landscape and portrait' {
    $square = [pscustomobject]@{X=0;Y=0;Width=80;Height=80}
    $landscape = Get-SnipCropRectangle -Candidate $square -SourceWidth 160 -SourceHeight 90 -Preset Original
    ShouldBe $landscape.X 0; ShouldBe $landscape.Y 18
    ShouldBe $landscape.Width 80; ShouldBe $landscape.Height 45
    $portrait = Get-SnipCropRectangle -Candidate $square -SourceWidth 90 -SourceHeight 160 -Preset Original
    ShouldBe $portrait.X 18; ShouldBe $portrait.Y 0
    ShouldBe $portrait.Width 45; ShouldBe $portrait.Height 80
}
It 'Get-SnipCropRectangle keeps full-source Original exact in both orientations' {
    $landscape = Get-SnipCropRectangle -Candidate $null -SourceWidth 160 -SourceHeight 90 -Preset Original
    ShouldBe $landscape.X 0; ShouldBe $landscape.Y 0
    ShouldBe $landscape.Width 160; ShouldBe $landscape.Height 90
    $portrait = Get-SnipCropRectangle -Candidate $null -SourceWidth 90 -SourceHeight 160 -Preset Original
    ShouldBe $portrait.X 0; ShouldBe $portrait.Y 0
    ShouldBe $portrait.Width 90; ShouldBe $portrait.Height 160
}
It 'Get-SnipCropRectangle clamps before applying an aspect preset' {
    $candidate = [pscustomobject]@{X=-10;Y=10;Width=100;Height=60}
    $rect = Get-SnipCropRectangle -Candidate $candidate -SourceWidth 100 -SourceHeight 80 -Preset '16:9'
    ShouldBe $rect.X 0; ShouldBe $rect.Y 15
    ShouldBe $rect.Width 90; ShouldBe $rect.Height 51
    ShouldBe $candidate.X -10; ShouldBe $candidate.Width 100
}
It 'Get-SnipCropRectangle centers odd-sized presets with away-from-zero rounding' {
    $candidate = [pscustomobject]@{X=3;Y=5;Width=101;Height=77}
    $rect = Get-SnipCropRectangle -Candidate $candidate -SourceWidth 200 -SourceHeight 150 -Preset '4:3'
    ShouldBe $rect.X 3; ShouldBe $rect.Y 6
    ShouldBe $rect.Width 101; ShouldBe $rect.Height 76
}
It 'Get-SnipCropRectangle rounds fractional candidates once after normalization' {
    $candidate = [pscustomobject]@{X=10.5;Y=20.5;Width=80.5;Height=60.5}
    $rect = Get-SnipCropRectangle -Candidate $candidate -SourceWidth 200 -SourceHeight 150 -Preset Free
    ShouldBe $rect.X 11; ShouldBe $rect.Y 21
    ShouldBe $rect.Width 81; ShouldBe $rect.Height 61
    ShouldBe $candidate.X 10.5; ShouldBe $candidate.Width 80.5
}
It 'Get-SnipCropRectangle inscribes 1 to 1 4 to 3 and 16 to 9 inside a draft' {
    $draft = [pscustomobject]@{X=10;Y=20;Width=80;Height=60}
    $square = Get-SnipCropRectangle -Candidate $draft -SourceWidth 120 -SourceHeight 100 -Preset '1:1'
    ShouldBe $square.X 20; ShouldBe $square.Y 20; ShouldBe $square.Width 60; ShouldBe $square.Height 60
    $fourThree = Get-SnipCropRectangle -Candidate $draft -SourceWidth 120 -SourceHeight 100 -Preset '4:3'
    ShouldBe $fourThree.X 10; ShouldBe $fourThree.Y 20; ShouldBe $fourThree.Width 80; ShouldBe $fourThree.Height 60
    $wide = Get-SnipCropRectangle -Candidate $draft -SourceWidth 120 -SourceHeight 100 -Preset '16:9'
    ShouldBe $wide.X 10; ShouldBe $wide.Y 28; ShouldBe $wide.Width 80; ShouldBe $wide.Height 45
}
It 'Get-SnipCropRectangle follows portrait orientation for ratio presets' {
    $draft = [pscustomobject]@{X=5;Y=10;Width=90;Height=160}
    $fourThree = Get-SnipCropRectangle -Candidate $draft -SourceWidth 100 -SourceHeight 180 -Preset '4:3'
    ShouldBe $fourThree.X 5; ShouldBe $fourThree.Y 30
    ShouldBe $fourThree.Width 90; ShouldBe $fourThree.Height 120
    $sixteenNine = Get-SnipCropRectangle -Candidate $draft -SourceWidth 100 -SourceHeight 180 -Preset '16:9'
    ShouldBe $sixteenNine.X 5; ShouldBe $sixteenNine.Y 10
    ShouldBe $sixteenNine.Width 90; ShouldBe $sixteenNine.Height 160
    $fromSource = Get-SnipCropRectangle -Candidate $null -SourceWidth 90 -SourceHeight 160 -Preset '4:3'
    ShouldBe $fromSource.X 0; ShouldBe $fromSource.Y 20
    ShouldBe $fromSource.Width 90; ShouldBe $fromSource.Height 120
}
It 'Set-SnipCrop returns a fresh applied rectangle and null on Reset' {
    $candidate = [pscustomobject]@{X=10;Y=20;Width=80;Height=60}
    $applied = Set-SnipCrop -Action Apply -Candidate $candidate `
        -SourceWidth 120 -SourceHeight 100 -Preset Free
    ShouldBe (($applied.PSObject.Properties.Name) -join ',') 'X,Y,Width,Height'
    ShouldBeFalse ([object]::ReferenceEquals($applied, $candidate))
    ShouldBe $applied.X 10; ShouldBe $applied.Y 20
    ShouldBe $applied.Width 80; ShouldBe $applied.Height 60
    ShouldBe (Set-SnipCrop -Action Reset -Candidate $candidate `
        -SourceWidth 120 -SourceHeight 100 -Preset '16:9') $null
}
It 'crop math rejects malformed sources and degenerate candidates without mutation' {
    $candidate = [pscustomobject]@{X=10;Y=20;Width=0;Height=60}
    ShouldBe (Get-SnipCropRectangle -Candidate $candidate -SourceWidth 100 -SourceHeight 80 -Preset Free) $null
    ShouldBe $candidate.X 10; ShouldBe $candidate.Width 0

    $sourceThrew = $false
    try {
        Get-SnipCropRectangle -Candidate $null -SourceWidth 0 -SourceHeight 80 -Preset Free | Out-Null
    } catch {
        $sourceThrew = $_.Exception -is [ArgumentOutOfRangeException]
    }
    ShouldBeTrue $sourceThrew
    $shapeThrew = $false
    try {
        Get-SnipCropRectangle -Candidate ([pscustomobject]@{X=0;Y=0;Width=10}) `
            -SourceWidth 100 -SourceHeight 80 -Preset Free | Out-Null
    } catch {
        $shapeThrew = $_.Exception -is [ArgumentException]
    }
    ShouldBeTrue $shapeThrew
}

Describe 'Get-SnipArrowGeometry'
It 'sizes the head from the stroke width with a 10 pixel floor' {
    $thin = Get-SnipArrowGeometry -StartX 0 -StartY 0 -EndX 200 -EndY 0 -StrokeWidth 1
    ShouldBe $thin.HeadLength 10.0
    ShouldBe $thin.HeadHalfWidth 5.0
    $thick = Get-SnipArrowGeometry -StartX 0 -StartY 0 -EndX 200 -EndY 0 -StrokeWidth 6
    ShouldBe $thick.HeadLength 24.0
    ShouldBe $thick.HeadHalfWidth 12.0
}
It 'places the tip at the end and the base square across the direction' {
    $g = Get-SnipArrowGeometry -StartX 100 -StartY 100 -EndX 300 -EndY 100 -StrokeWidth 6
    ShouldBe $g.TipX 300.0
    ShouldBe $g.TipY 100.0
    ShouldBe $g.LeftX 276.0
    ShouldBe $g.LeftY 112.0
    ShouldBe $g.RightX 276.0
    ShouldBe $g.RightY 88.0
    # The shaft stops inside the head so the stroke never pokes through the tip.
    ShouldBe $g.ShaftEndX 282.0
    ShouldBeTrue ($g.ShaftEndX -lt $g.TipX)
}
It 'keeps the head perpendicular on a diagonal arrow' {
    $g = Get-SnipArrowGeometry -StartX 0 -StartY 0 -EndX 300 -EndY 400 -StrokeWidth 5
    ShouldBe ([math]::Round($g.Length,6)) 500.0
    $spanX = $g.LeftX - $g.RightX
    $spanY = $g.LeftY - $g.RightY
    # Base span is perpendicular to the shaft and 2 x half-width long.
    ShouldBe ([math]::Round(($spanX * 0.6 + $spanY * 0.8), 6)) 0.0
    ShouldBe ([math]::Round([math]::Sqrt($spanX*$spanX + $spanY*$spanY),6)) `
        ([math]::Round(2 * $g.HeadHalfWidth, 6))
}
It 'clamps the head to the arrow length and degrades safely at zero length' {
    $short = Get-SnipArrowGeometry -StartX 0 -StartY 0 -EndX 6 -EndY 0 -StrokeWidth 8
    ShouldBe $short.HeadLength 6.0
    ShouldBeTrue ($short.ShaftEndX -ge 0)
    $zero = Get-SnipArrowGeometry -StartX 40 -StartY 40 -EndX 40 -EndY 40 -StrokeWidth 4
    ShouldBe $zero.Length 0.0
    ShouldBe $zero.TipX 40.0
    ShouldBe $zero.ShaftEndY 40.0
}

Describe 'Get-SnipStepBadgeInk'
It 'puts black ink on the default coral, where white is 3.65:1' {
    ShouldBe (Get-SnipStepBadgeInk -Red 0xF2 -Green 0x44 -Blue 0x5A) 'Black'
    ShouldBe (Get-SnipContrastRatio -Foreground '#000000' -Background '#F2445A') 5.75
    ShouldBe (Get-SnipContrastRatio -Foreground '#FFFFFF' -Background '#F2445A') 3.65
    ShouldBe (Get-SnipStepBadgeInk -Red 0xFF -Green 0xD6 -Blue 0x0A) 'Black'
}
It 'puts white ink on a dark fill and black on a light one' {
    ShouldBe (Get-SnipStepBadgeInk -Red 0 -Green 0 -Blue 0) 'White'
    ShouldBe (Get-SnipStepBadgeInk -Red 30 -Green 30 -Blue 120) 'White'
    ShouldBe (Get-SnipStepBadgeInk -Red 255 -Green 255 -Blue 255) 'Black'
}
It 'keeps every annotation swatch at 4.5:1 or better with its ink' {
    foreach ($entry in (Get-SnipMarkSwatches).GetEnumerator()) {
        $channels = Get-SnipColorChannels -Color $entry.Value
        $ink = if ((Get-SnipStepBadgeInk -Red $channels.R -Green $channels.G `
                -Blue $channels.B) -eq 'Black') { '#000000' } else { '#FFFFFF' }
        $ratio = Get-SnipContrastRatio -Foreground $ink -Background $entry.Value
        if ($ratio -lt 4.5) { throw "$($entry.Key) badge ink is only $ratio`:1" }
    }
}
Describe 'Theme contrast and naming'
It 'pins feedback text and the selection highlight to values that read' {
    $palette = Get-SnipDarkroomPalette
    # Error and success text on the dialog panel and the chrome footer, the
    # on-accent ink on the cyan selection highlight.
    foreach ($surface in 'Chrome', 'Panel', 'Raised') {
        ShouldBeTrue ((Get-SnipContrastRatio -Foreground $palette.Error -Background $palette.$surface) -ge 4.5)
        ShouldBeTrue ((Get-SnipContrastRatio -Foreground $palette.Success -Background $palette.$surface) -ge 4.5)
    }
    # Fluent's own critical and success fills already read; the selection is cyan.
    ShouldBeFalse (($script:SnipFluentBrushTokens.Values + $script:SnipFluentColorTokens.Values) -match '\bSystemFillColor(Critical|Success)')
    ShouldBeTrue ((-split $script:SnipFluentBrushTokens.Accent) -contains 'TextControlSelectionHighlightColor')
    ShouldBeTrue ((Get-SnipContrastRatio -Foreground $palette.OnAccent -Background $palette.Accent) -ge 4.5)
}
It 'gives the tray menu the Darkroom panel with readable text and no blue' {
    $palette = Get-SnipTrayMenuPalette
    $darkroom = Get-SnipDarkroomPalette
    ShouldBe $palette.Surface $darkroom.Panel
    ShouldBe $palette.Text $darkroom.Ink
    ShouldBe $palette.Hover $darkroom.Raised
    ShouldBe $palette.Edge $darkroom.Line
    ShouldBeTrue ((Get-SnipContrastRatio -Foreground $palette.Text -Background $palette.Surface) -ge 4.5)
    ShouldBeTrue ((Get-SnipContrastRatio -Foreground $palette.Text -Background $palette.Hover) -ge 4.5)
    ShouldBeTrue ((Get-SnipContrastRatio -Foreground $palette.Edge -Background $palette.Surface) -ge 1.6)
    foreach ($property in $palette.PSObject.Properties) {
        $channels = Get-SnipColorChannels -Color $property.Value
        # Cool greys only (blue leads red by a few levels at most) or the dim
        # cyan check: never the Windows-blue highlight.
        ShouldBeTrue (($channels.B - $channels.R) -le 26)
    }
}
Describe 'Process DPI awareness reporting'
It 'names each awareness level the enum can report' {
    ShouldBe (Get-SnipDpiAwarenessName -Value 0) 'Unaware'
    ShouldBe (Get-SnipDpiAwarenessName -Value 1) 'System'
    ShouldBe (Get-SnipDpiAwarenessName -Value 2) 'PerMonitor'
}
It 'refuses to guess at an unrecognised awareness value' {
    ShouldBe (Get-SnipDpiAwarenessName -Value 7) 'Unknown'
    ShouldBe (Get-SnipDpiAwarenessName -Value -1) 'Unknown'
}
It 'exposes the awareness it resolved at load as script state' {
    foreach ($name in 'SnipProcessDpiAwareness','SnipThreadDpiAwareness',
        'SnipDpiPerMonitorAware','SnipDpiAwarenessGranted') {
        ShouldBeTrue ($null -ne (Get-Variable -Name $name -Scope Script -ErrorAction Ignore))
    }
    # A -CoreOnly load never issues the request, so the fallback path is what a
    # portable run reports.
    ShouldBeFalse $script:SnipDpiPerMonitorAware
}

Describe 'Native code sources'
It 'merges every part into one unit with a single using header' {
    $merged = Get-SnipNativeSource
    $lines = $merged -split "`n"
    $header = @($lines | Select-Object -First ([array]::IndexOf($lines, '')))
    ShouldBeTrue ($header.Count -gt 0)
    foreach ($line in $header) { ShouldBeTrue ($line -match '^using [\w.]+;$') }
    ShouldBe @($header | Select-Object -Unique).Count $header.Count
    # No directive is left behind in a body, where C# would reject it.
    ShouldBe @($lines | Select-Object -Skip $header.Count | Where-Object { $_ -match '^\s*using [\w.]+;\s*$' }).Count 0
    foreach ($type in 'Native', 'SnipForegroundTracker',
        'SnipPixels', 'SnipTrayColorTable', 'HotkeyWindow', 'SnipCaptureNative',
        'SnipOverlayGeometry', 'SnipOverlayVisual', 'SnipFrameGate', 'SnipOverlayWindowEntry',
        'SnipDib', 'SnipOverlayWindow', 'SnipOverlaySession', 'SnipOverlayNative') {
        ShouldBeTrue ($merged -match "\b(class|struct) $type\b")
    }
}
It 'keeps each body intact and in order' {
    $merged = Get-SnipNativeSource -Parts @(
        "using System;`nusing System.Text;`n`npublic static class A { }`n",
        "using System;`n// comment`nusing System.IO;`npublic static class B { }")
    # Ordinal order; a leading comment is dropped with the directives around it.
    ShouldBe $merged ("using System.IO;`nusing System.Text;`nusing System;`n`n" +
        "public static class A { }`n`npublic static class B { }")
}
It 'loads nothing native in a -CoreOnly load' {
    ShouldBe $script:SnipNativeLoadResult $null
}
It 'finds the desktop references outside $PSHOME, as a .NET tool install needs' {
    # $PSHOME-like folder with only the ref\ assemblies; the desktop ones live in a
    # sibling folder known only through the platform assembly list.
    $root = Join-Path ([System.IO.Path]::GetTempPath()) "snip-refs-$([guid]::NewGuid().ToString('N'))"
    $home1 = Join-Path $root 'pshome'; $desktop = Join-Path $root 'desktop'
    try {
        New-Item -ItemType Directory -Path (Join-Path $home1 'ref'), $desktop | Out-Null
        foreach ($name in 'System.Runtime', 'System.Collections', 'System.Runtime.InteropServices',
            'System.Threading', 'System.Threading.Tasks.Parallel') {
            Set-Content -LiteralPath (Join-Path $home1 "ref\$name.dll") -Value 'x'
        }
        $platform = foreach ($name in 'System.Windows.Forms', 'System.Windows.Forms.Primitives',
            'System.ComponentModel.Primitives', 'System.Drawing.Common', 'System.Drawing.Primitives',
            'System.Private.Windows.GdiPlus', 'System.Private.Windows.Core', 'Microsoft.Win32.SystemEvents') {
            $file = Join-Path $desktop "$name.dll"; Set-Content -LiteralPath $file -Value 'x'; $file
        }
        $paths = @(Get-SnipNativeReferencePath -Root $home1 -PlatformAssembly $platform)
        ShouldBe $paths.Count 13
        foreach ($path in $paths) { ShouldBeTrue (Test-Path -LiteralPath $path -PathType Leaf) }
        ShouldBeTrue ($paths -contains (Join-Path $desktop 'System.Drawing.Primitives.dll'))
        # GdiPlus is .NET 10 only; without it the other twelve still resolve.
        $older = @(Get-SnipNativeReferencePath -Root $home1 -PlatformAssembly @($platform -notmatch 'GdiPlus'))
        ShouldBe $older.Count 12
        # A name found nowhere is reported by name.
        $message = try { Get-SnipNativeReferencePath -Root $home1 -PlatformAssembly @($platform[0]); '' } catch { $_.Exception.Message }
        ShouldBeTrue ($message -match 'System\.Drawing\.Common\.dll')
        ShouldBeTrue ($message -match 'System\.Private\.Windows\.Core\.dll')
    } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'Resolve-SnipMonitorDpi'
It 'keeps the true per-monitor DPI when the process is per-monitor aware' {
    $resolved = Resolve-SnipMonitorDpi -RawDpiX 144 -RawDpiY 144 -PerMonitorAware $true
    ShouldBe $resolved.DpiX 144
    ShouldBe $resolved.DpiY 144
    ShouldBeFalse $resolved.Normalized
}
It 'normalises to 96 when the process is not per-monitor aware' {
    $resolved = Resolve-SnipMonitorDpi -RawDpiX 144 -RawDpiY 168 -PerMonitorAware $false
    ShouldBe $resolved.DpiX 96
    ShouldBe $resolved.DpiY 96
    ShouldBeTrue $resolved.Normalized
}
It 'defaults to the non-aware fallback when awareness is not stated' {
    ShouldBe (Resolve-SnipMonitorDpi -RawDpiX 120 -RawDpiY 120).DpiX 96
}
It 'normalises a nonsensical DPI even when per-monitor aware' {
    ShouldBe (Resolve-SnipMonitorDpi -RawDpiX 0 -RawDpiY 96 -PerMonitorAware $true).DpiX 96
    ShouldBe (Resolve-SnipMonitorDpi -RawDpiX -96 -RawDpiY 96 -PerMonitorAware $true).DpiY 96
    ShouldBeTrue (Resolve-SnipMonitorDpi -RawDpiX ([double]::NaN) -RawDpiY 96 `
        -PerMonitorAware $true).Normalized
}

Describe 'System-aware monitor topology fallback'
# The regression this guards: under system awareness Screen.AllScreens reports
# bounds already scaled into the primary's DPI space, while GetDpiForMonitor
# keeps reporting each panel's true DPI. Pairing the two gave the 150% monitor a
# 1.5 scale on bounds that were never physical, so its DIP size came out at two
# thirds of the window WPF actually placed there.
$script:VirtualisedScreenBounds = @(
    # Primary 1920x1080 at 100%, plus a 3840x2160 panel running at 150% that
    # Windows hands back as 2560x1440 because the primary is the reference.
    [pscustomobject]@{ Id='\\.\DISPLAY1'; X=0; Y=0; Width=1920; Height=1080
        TrueDpi=96; IsPrimary=$true },
    [pscustomobject]@{ Id='\\.\DISPLAY2'; X=1920; Y=0; Width=2560; Height=1440
        TrueDpi=144; IsPrimary=$false }
)
function New-VirtualisedDescriptors {
    param([bool]$PerMonitorAware)
    foreach ($screen in $script:VirtualisedScreenBounds) {
        $resolved = Resolve-SnipMonitorDpi -RawDpiX $screen.TrueDpi -RawDpiY $screen.TrueDpi `
            -PerMonitorAware $PerMonitorAware
        [pscustomobject]@{
            Id = $screen.Id; X = $screen.X; Y = $screen.Y
            Width = $screen.Width; Height = $screen.Height
            DpiX = $resolved.DpiX; DpiY = $resolved.DpiY
            IsPrimary = $screen.IsPrimary
        }
    }
}
It 'reports 96 DPI for every monitor when the process is system-aware' {
    $descriptors = @(New-VirtualisedDescriptors -PerMonitorAware $false)
    ShouldBe $descriptors.Count 2
    foreach ($descriptor in $descriptors) {
        ShouldBe $descriptor.DpiX 96
        ShouldBe $descriptor.DpiY 96
    }
}
It 'produces identity-scaled layouts that match the virtualised bounds' {
    $layouts = @(Get-SnipMonitorLayouts -MonitorDescriptors `
        @(New-VirtualisedDescriptors -PerMonitorAware $false))
    ShouldBe $layouts[1].ScaleX 1
    ShouldBe $layouts[1].ScaleY 1
    # The overlay is sized in DIPs and positioned in physical pixels; under the
    # fallback those have to agree, or the overlay covers the wrong region.
    ShouldBe $layouts[1].DipWidth 2560
    ShouldBe $layouts[1].DipHeight 1440
    ShouldBe $layouts[1].DipX 1920
    ShouldBe ($layouts[1].DipX + $layouts[1].DipWidth) $layouts[1].PhysicalRight
}
It 'still mixes the spaces if the true DPI is paired with virtualised bounds' {
    # Documents exactly what the bug looked like, so a regression is obvious.
    $layouts = @(Get-SnipMonitorLayouts -MonitorDescriptors `
        @(New-VirtualisedDescriptors -PerMonitorAware $true))
    ShouldBe $layouts[1].ScaleX 1.5
    ShouldBe $layouts[1].DipWidth (2560 / 1.5)
    ShouldBeFalse ($layouts[1].DipX + $layouts[1].DipWidth -eq $layouts[1].PhysicalRight)
}
It 'keeps true DPI and real bounds together when per-monitor aware' {
    $layouts = @(Get-SnipMonitorLayouts -MonitorDescriptors @(
        [pscustomobject]@{ Id='\\.\DISPLAY1'; X=0; Y=0; Width=1920; Height=1080
            DpiX=96; DpiY=96; IsPrimary=$true },
        [pscustomobject]@{ Id='\\.\DISPLAY2'; X=1920; Y=0; Width=3840; Height=2160
            DpiX=144; DpiY=144; IsPrimary=$false }))
    ShouldBe $layouts[1].ScaleX 1.5
    ShouldBe $layouts[1].DipWidth 2560
}

Describe 'Monitor layouts in awkward arrangements'
It 'handles a monitor mounted below the primary' {
    $layouts = @(Get-SnipMonitorLayouts -MonitorDescriptors @(
        [pscustomobject]@{ Id='primary'; X=0; Y=0; Width=1920; Height=1080
            DpiX=96; DpiY=96; IsPrimary=$true },
        [pscustomobject]@{ Id='below'; X=0; Y=1080; Width=1920; Height=1080
            DpiX=96; DpiY=96; IsPrimary=$false }))
    ShouldBe $layouts[1].PhysicalY 1080
    ShouldBe $layouts[1].PhysicalBottom 2160
    ShouldBe $layouts[1].DipY 1080
}
It 'handles a primary at a negative origin' {
    # Windows puts the origin at the primary's top-left, but a topology captured
    # while a display is being reconfigured can arrive otherwise.
    $layouts = @(Get-SnipMonitorLayouts -MonitorDescriptors @(
        [pscustomobject]@{ Id='primary'; X=-1920; Y=-1080; Width=1920; Height=1080
            DpiX=96; DpiY=96; IsPrimary=$true },
        [pscustomobject]@{ Id='right'; X=0; Y=-1080; Width=1920; Height=1080
            DpiX=96; DpiY=96; IsPrimary=$false }))
    ShouldBe $layouts[0].PhysicalX -1920
    ShouldBe $layouts[0].PhysicalY -1080
    ShouldBe $layouts[0].DipX -1920
    ShouldBe $layouts[0].PhysicalRight 0
}
It 'keeps duplicate monitor ids apart by index' {
    # A cloned / mirrored setup can report the same device name twice. Index is
    # what the overlay set keys on, so duplicates must not collapse.
    $layouts = @(Get-SnipMonitorLayouts -MonitorDescriptors @(
        [pscustomobject]@{ Id='\\.\DISPLAY1'; X=0; Y=0; Width=1920; Height=1080
            DpiX=96; DpiY=96; IsPrimary=$true },
        [pscustomobject]@{ Id='\\.\DISPLAY1'; X=1920; Y=0; Width=1920; Height=1080
            DpiX=96; DpiY=96; IsPrimary=$false }))
    ShouldBe $layouts.Count 2
    ShouldBe $layouts[0].Index 0
    ShouldBe $layouts[1].Index 1
    ShouldBe $layouts[0].Id $layouts[1].Id
}

Describe 'Monitor display names and ordering'
It 'keeps an EDID friendly name as-is' {
    ShouldBe (Get-SnipMonitorDisplayName -FriendlyName 'DELL U2412M' -Index 2) 'DELL U2412M'
}
It 'strips the NUL padding EDID descriptor blocks carry' {
    ShouldBe (Get-SnipMonitorDisplayName -FriendlyName "LG ULTRAWIDE`0`0`0" -Index 0) 'LG ULTRAWIDE'
}
It 'falls back to a one-based positional name' {
    ShouldBe (Get-SnipMonitorDisplayName -FriendlyName '' -Index 0) 'Display 1'
    ShouldBe (Get-SnipMonitorDisplayName -FriendlyName $null -Index 2) 'Display 3'
    ShouldBe (Get-SnipMonitorDisplayName -FriendlyName '   ' -Index 1) 'Display 2'
}
It 'orders the primary first and then left to right' {
    $sorted = @(Sort-SnipMonitorDescriptors -Descriptors @(
        [pscustomobject]@{ Id='right'; X=1920; Y=0; Width=1920; Height=1080; IsPrimary=$false },
        [pscustomobject]@{ Id='far-left'; X=-3840; Y=0; Width=1920; Height=1080; IsPrimary=$false },
        [pscustomobject]@{ Id='primary'; X=0; Y=0; Width=1920; Height=1080; IsPrimary=$true },
        [pscustomobject]@{ Id='left'; X=-1920; Y=0; Width=1920; Height=1080; IsPrimary=$false }))
    ShouldBe (($sorted | ForEach-Object Id) -join ',') 'primary,far-left,left,right'
}
It 'breaks a column tie top to bottom' {
    $sorted = @(Sort-SnipMonitorDescriptors -Descriptors @(
        [pscustomobject]@{ Id='lower'; X=1920; Y=1080; Width=1920; Height=1080; IsPrimary=$false },
        [pscustomobject]@{ Id='upper'; X=1920; Y=0; Width=1920; Height=1080; IsPrimary=$false },
        [pscustomobject]@{ Id='primary'; X=0; Y=0; Width=1920; Height=1080; IsPrimary=$true }))
    ShouldBe (($sorted | ForEach-Object Id) -join ',') 'primary,upper,lower'
}
It 'numbers the positional fallback in menu order, not input order' {
    $sorted = @(Sort-SnipMonitorDescriptors -Descriptors @(
        [pscustomobject]@{ Id='right'; X=1920; Y=0; Width=1920; Height=1080; IsPrimary=$false },
        [pscustomobject]@{ Id='primary'; X=0; Y=0; Width=1920; Height=1080; IsPrimary=$true }))
    ShouldBe $sorted[0].DisplayName 'Display 1'
    ShouldBe $sorted[0].Id 'primary'
    ShouldBe $sorted[1].DisplayName 'Display 2'
}
It 'leaves a real name alone while numbering its neighbours' {
    $sorted = @(Sort-SnipMonitorDescriptors -Descriptors @(
        [pscustomobject]@{ Id='primary'; X=0; Y=0; Width=1920; Height=1080
            IsPrimary=$true; DisplayName='' },
        [pscustomobject]@{ Id='right'; X=1920; Y=0; Width=1920; Height=1080
            IsPrimary=$false; DisplayName='DELL U2412M' }))
    ShouldBe $sorted[0].DisplayName 'Display 1'
    ShouldBe $sorted[1].DisplayName 'DELL U2412M'
}

Describe 'Get-SnipDisplayMenuModel'
It 'builds one row per monitor with the friendly name, size and primary suffix' {
    $rows = @(Get-SnipDisplayMenuModel -Descriptors @(
        [pscustomobject]@{ Id='primary'; Width=1920; Height=1080
            IsPrimary=$true; DisplayName='DELL U2412M' },
        [pscustomobject]@{ Id='right'; Width=2560; Height=1440
            IsPrimary=$false; DisplayName='Display 2' }))
    ShouldBe $rows.Count 3
    ShouldBe $rows[0].Text 'DELL U2412M - 1920 x 1080 (Primary)'
    ShouldBe $rows[0].MonitorId 'primary'
    ShouldBeTrue $rows[0].Enabled
    ShouldBeFalse $rows[0].IsPlaceholder
    ShouldBe $rows[1].Text 'Display 2 - 2560 x 1440'
    ShouldBe $rows[1].MonitorId 'right'
}
It 'adds an All displays row after the monitors only when there are two or more' {
    $one = @(Get-SnipDisplayMenuModel -Descriptors @(
        [pscustomobject]@{ Id='primary'; Width=1920; Height=1080; IsPrimary=$true }))
    ShouldBe $one.Count 1
    ShouldBeFalse ($one.Text -contains 'All displays')
    $two = @(Get-SnipDisplayMenuModel -Descriptors @(
        [pscustomobject]@{ Id='a'; Width=1920; Height=1080; IsPrimary=$true },
        [pscustomobject]@{ Id='b'; Width=1920; Height=1080; IsPrimary=$false }))
    ShouldBe $two.Count 3
    ShouldBe $two[2].Text 'All displays'
    ShouldBe $two[2].Name 'Display_All'
    ShouldBe $two[2].MonitorId $script:SnipAllDisplaysId
    ShouldBeTrue $two[2].Enabled
    ShouldBeFalse $two[2].IsPlaceholder
    # The row's request is a valid Display request.
    ShouldBe (New-SnipCaptureRequest -Mode Display -Source Tray -MonitorId $two[2].MonitorId).MonitorId '*'
}
It 'falls back to the monitor ID when no display name survives enumeration' {
    $rows = @(Get-SnipDisplayMenuModel -Descriptors @(
        [pscustomobject]@{ Id='\\.\DISPLAY1'; Width=1280; Height=720; IsPrimary=$false },
        [pscustomobject]@{ Id='\\.\DISPLAY2'; Width=1280; Height=720
            IsPrimary=$false; DisplayName='   ' }))
    ShouldBe $rows[0].Text '\\.\DISPLAY1 - 1280 x 720'
    ShouldBe $rows[1].Text '\\.\DISPLAY2 - 1280 x 720'
}
It 'names each row from a padding-free base64 of the stable monitor ID' {
    $rows = @(Get-SnipDisplayMenuModel -Descriptors @(
        [pscustomobject]@{ Id='primary'; Width=1920; Height=1080; IsPrimary=$true }))
    ShouldBe $rows[0].Name ('Display_' + [Convert]::ToBase64String(
        [Text.Encoding]::UTF8.GetBytes('primary')).TrimEnd('='))
    ShouldBeFalse ($rows[0].Name -match '=')
}
It 'yields one disabled placeholder when enumeration finds nothing' {
    # WinForms gates the submenu arrow and the whole open path on
    # HasDropDownItems, so the empty case must still produce a row.
    $empty = @(Get-SnipDisplayMenuModel -Descriptors @())
    $nulls = @(Get-SnipDisplayMenuModel -Descriptors @($null, $null))
    foreach ($rows in $empty, $nulls) {
        ShouldBe $rows.Count 1
        ShouldBe $rows[0].Text 'No displays detected'
        ShouldBe $rows[0].Name 'Display_None'
        ShouldBe $rows[0].MonitorId ''
        ShouldBeFalse $rows[0].Enabled
        ShouldBeTrue $rows[0].IsPlaceholder
    }
}

Describe 'Select-SnipPointerLayout'
$pointerTopology = New-SnipDisplayTopology -RequestId pointer -MonitorDescriptors @(
    [pscustomobject]@{ Id='left'; X=-1920; Y=-200; Width=1920; Height=1080; DpiX=96; DpiY=96; IsPrimary=$false },
    [pscustomobject]@{ Id='main'; X=0; Y=0; Width=3840; Height=2160; DpiX=192; DpiY=192; IsPrimary=$true })
It 'selects the monitor holding the pointer, including one at negative coordinates' {
    ForEachCase @(
        @(-1,   -200, 'left'), @(-1920, 879, 'left'), @(-960, 400, 'left'),
        @(0,    0,    'main'), @(3839, 2159, 'main'), @(1000, 1000, 'main')
    ) {
        param($c)
        $layout = Select-SnipPointerLayout -Topology $pointerTopology `
            -PointerPhysicalPosition ([pscustomobject]@{ X=$c[0]; Y=$c[1] })
        ShouldBe $layout.Id $c[2]
    }
    $left = Select-SnipPointerLayout -Topology $pointerTopology `
        -PointerPhysicalPosition ([pscustomobject]@{ X=-5; Y=0 })
    ShouldBe "$($left.PhysicalX),$($left.PhysicalY),$($left.PhysicalWidth),$($left.PhysicalHeight)" `
        '-1920,-200,1920,1080'
}
It 'falls back to the primary monitor when the pointer is unknown' {
    foreach ($unknown in $null, [pscustomobject]@{ Z=1 }) {
        ShouldBe (Select-SnipPointerLayout -Topology $pointerTopology `
            -PointerPhysicalPosition $unknown).Id 'main'
    }
}
It 'falls back to the nearest monitor when the pointer is in no monitor' {
    # (-100, 1500) is below the left monitor (ends y=880) and left of main.
    ShouldBe (Select-SnipPointerLayout -Topology $pointerTopology `
        -PointerPhysicalPosition ([pscustomobject]@{ X=-100; Y=1500 })).Id 'main'
    ShouldBe (Select-SnipPointerLayout -Topology $pointerTopology `
        -PointerPhysicalPosition ([pscustomobject]@{ X=-1500; Y=-5000 })).Id 'left'
    ShouldBe (Select-SnipPointerLayout -Topology $pointerTopology `
        -PointerPhysicalPosition ([pscustomobject]@{ X=99999; Y=99999 })).Id 'main'
}
It 'returns the only monitor whatever the pointer says' {
    $single = New-SnipDisplayTopology -RequestId single -MonitorDescriptors @(
        [pscustomobject]@{ Id='only'; X=0; Y=0; Width=1920; Height=1080; DpiX=96; DpiY=96; IsPrimary=$true })
    foreach ($pointer in $null, [pscustomobject]@{ X=5; Y=5 }, [pscustomobject]@{ X=-9000; Y=9000 }) {
        ShouldBe (Select-SnipPointerLayout -Topology $single -PointerPhysicalPosition $pointer).Id 'only'
    }
}

Describe 'Get-SnipMonitorInstanceKey'
It 'reduces a device-interface path to the instance path' {
    ShouldBe (Get-SnipMonitorInstanceKey `
        -Value '\\?\DISPLAY#DEL4091#5&1a2b&0&UID4353#{e6f07b5f-ee97-4a90-b076-33f57bf4eaa7}') `
        'DISPLAY\DEL4091\5&1A2B&0&UID4353'
}
It 'reduces a WMI instance name to the same key' {
    ShouldBe (Get-SnipMonitorInstanceKey -Value 'DISPLAY\DEL4091\5&1a2b&0&UID4353_0') `
        'DISPLAY\DEL4091\5&1A2B&0&UID4353'
}
It 'returns empty for nothing usable' {
    ShouldBe (Get-SnipMonitorInstanceKey -Value $null) ''
    ShouldBe (Get-SnipMonitorInstanceKey -Value '   ') ''
}

Describe 'Test-SnipOverlayIdleTimeout'
It 'never cancels while an overlay holds the foreground' {
    $now = [datetime]::new(2026, 1, 1, 12, 0, 0, [DateTimeKind]::Utc)
    ShouldBeFalse (Test-SnipOverlayIdleTimeout -LastInputUtc $now.AddMinutes(-10) `
        -NowUtc $now -Timeout ([timespan]::FromSeconds(20)) -OverlayIsForeground $true)
}
It 'cancels once the timeout elapses with the foreground lost' {
    $now = [datetime]::new(2026, 1, 1, 12, 0, 0, [DateTimeKind]::Utc)
    ShouldBeTrue (Test-SnipOverlayIdleTimeout -LastInputUtc $now.AddSeconds(-20) `
        -NowUtc $now -Timeout ([timespan]::FromSeconds(20)) -OverlayIsForeground $false)
}
It 'waits for the full timeout' {
    $now = [datetime]::new(2026, 1, 1, 12, 0, 0, [DateTimeKind]::Utc)
    ShouldBeFalse (Test-SnipOverlayIdleTimeout -LastInputUtc $now.AddSeconds(-19) `
        -NowUtc $now -Timeout ([timespan]::FromSeconds(20)) -OverlayIsForeground $false)
}
It 'treats a non-positive timeout as watchdog disabled' {
    $now = [datetime]::new(2026, 1, 1, 12, 0, 0, [DateTimeKind]::Utc)
    ShouldBeFalse (Test-SnipOverlayIdleTimeout -LastInputUtc $now.AddDays(-1) `
        -NowUtc $now -Timeout ([timespan]::Zero) -OverlayIsForeground $false)
}

Describe 'Test-SnipRemoteSession'
# Every probe answers "local" unless a test says otherwise.
$script:LocalProbes = @{
    SessionName = 'Console'
    Probe = { $false }
    RenderTier = { 2 }
}
It 'honours SNIPIT_REMOTE_SESSION=1 and =0 over every probe' {
    $p = $script:LocalProbes
    ShouldBeTrue (Test-SnipRemoteSession -Override '1' @p)
    ShouldBeTrue (Test-SnipRemoteSession -Override 'true' @p)
    ShouldBeFalse (Test-SnipRemoteSession -Override '0' `
        -SessionName 'ICA-CGP#1' -Probe { $true } -RenderTier { 0 })
    ShouldBeFalse (Test-SnipRemoteSession -Override 'FALSE' `
        -SessionName 'RDP-Tcp#3' -Probe { $true } -RenderTier { 0 })
}
It 'never runs a probe when the override answers' {
    $state = @{ Calls = 0 }
    $count = { $state.Calls++; $true }.GetNewClosure()
    ShouldBeFalse (Test-SnipRemoteSession -Override '0' `
        -SessionName '' -Probe $count -RenderTier $count)
    ShouldBe $state.Calls 0
}
It 'is local when every probe says local' {
    $p = $script:LocalProbes
    ShouldBeFalse (Test-SnipRemoteSession -Override '' @p)
    ShouldBeFalse (Test-SnipRemoteSession -Override 'maybe' @p)
}
It 'reads ICA- and RDP- session names when SM_REMOTESESSION says local' {
    $p = $script:LocalProbes.Clone()
    foreach ($name in 'ICA-CGP#0', 'ica-tcp#2', 'RDP-Tcp#5') {
        $p.SessionName = $name
        ShouldBeTrue (Test-SnipRemoteSession -Override '' @p)
    }
    foreach ($name in 'Console', '', $null, 'Services', 'MyICA-1') {
        $p.SessionName = $name
        ShouldBeFalse (Test-SnipRemoteSession -Override '' @p)
    }
}
It 'falls back to SM_REMOTESESSION, then render tier 0' {
    $p = $script:LocalProbes.Clone()
    $p.Probe = { $true }
    ShouldBeTrue (Test-SnipRemoteSession -Override '' @p)
    $p.Probe = { $false }
    $p.RenderTier = { 0 }
    ShouldBeTrue (Test-SnipRemoteSession -Override '' @p)
    $p.RenderTier = { 1 }
    ShouldBeFalse (Test-SnipRemoteSession -Override '' @p)
}
It 'skips a probe that throws or returns nothing' {
    ShouldBeFalse (Test-SnipRemoteSession -Override '' `
        -SessionName 'Console' -Probe { throw 'no forms' } -RenderTier { })
    ShouldBeFalse (Test-SnipRemoteSession -Override '' `
        -SessionName 'Console' -Probe { $false } -RenderTier { throw 'no WPF' })
    ShouldBeTrue (Test-SnipRemoteSession -Override '' `
        -SessionName 'Console' -Probe { throw 'no forms' } -RenderTier { 0 })
}
It 'reads the environment override and SESSIONNAME by default' {
    $savedOverride = $env:SNIPIT_REMOTE_SESSION
    $savedSession = $env:SESSIONNAME
    try {
        $env:SNIPIT_REMOTE_SESSION = '1'
        ShouldBeTrue (Test-SnipRemoteSession -Probe { $false } -RenderTier { 2 })
        $env:SNIPIT_REMOTE_SESSION = '0'
        ShouldBeFalse (Test-SnipRemoteSession -Probe { $true } -RenderTier { 0 })
        $env:SNIPIT_REMOTE_SESSION = ''
        $env:SESSIONNAME = 'ICA-CGP#7'
        ShouldBeTrue (Test-SnipRemoteSession -Probe { $false } -RenderTier { 2 })
    } finally {
        $env:SNIPIT_REMOTE_SESSION = $savedOverride
        $env:SESSIONNAME = $savedSession
    }
}

Describe 'Write-SnipOverlaySessionMode'
It 'reports a mode once and again only when it changes' {
    $saved = $script:SnipOverlayLoggedMode
    try {
        $script:SnipOverlayLoggedMode = $null
        ShouldBeTrue (Write-SnipOverlaySessionMode -RemoteSession $true)
        ShouldBeFalse (Write-SnipOverlaySessionMode -RemoteSession $true)
        ShouldBeTrue (Write-SnipOverlaySessionMode -RemoteSession $false)
        ShouldBe $script:SnipOverlayLoggedMode 'local'
    } finally {
        $script:SnipOverlayLoggedMode = $saved
    }
}

Describe 'Get-SnipPreviewPlacement across monitors'
$script:PlacementDescriptors = @(
    [pscustomobject]@{ Id='laptop'; X=0; Y=0; Width=1920; Height=1080
        WorkX=0; WorkY=0; WorkWidth=1920; WorkHeight=1040; DpiX=96; DpiY=96; IsPrimary=$true },
    [pscustomobject]@{ Id='uhd'; X=1920; Y=0; Width=3840; Height=2160
        WorkX=1920; WorkY=0; WorkWidth=3840; WorkHeight=2120; DpiX=96; DpiY=96; IsPrimary=$false }
)
function New-PlacementTopology {
    New-SnipDisplayTopology -MonitorDescriptors $script:PlacementDescriptors `
        -RequestId placement-fixture
}
It 'still follows the largest intersection for a single-monitor capture' {
    $placement = Get-SnipPreviewPlacement -Topology (New-PlacementTopology) `
        -CaptureBounds ([pscustomobject]@{ X=2100; Y=200; Width=600; Height=400 })
    ShouldBe $placement.CaptureMonitor.Id 'uhd'
    ShouldBe $placement.PlacementReason 'LargestIntersection'
    ShouldBeFalse $placement.SpansMultipleMonitors
    ShouldBe $placement.Anchor 'CaptureCentre'
}
It 'places a full-desktop capture on the monitor under the pointer' {
    # The old rule handed every full-desktop capture to the biggest panel; the
    # user pressing the hotkey on the laptop got the editor on the 4K screen.
    $placement = Get-SnipPreviewPlacement -Topology (New-PlacementTopology) `
        -CaptureBounds ([pscustomobject]@{ X=0; Y=0; Width=5760; Height=2160 }) `
        -PointerPhysicalPosition ([pscustomobject]@{ X=400; Y=500 })
    ShouldBeTrue $placement.SpansMultipleMonitors
    ShouldBe $placement.PlacementReason 'PointerMonitor'
    ShouldBe $placement.CaptureMonitor.Id 'laptop'
}
It 'follows the pointer onto the larger monitor too' {
    $placement = Get-SnipPreviewPlacement -Topology (New-PlacementTopology) `
        -CaptureBounds ([pscustomobject]@{ X=0; Y=0; Width=5760; Height=2160 }) `
        -PointerPhysicalPosition ([pscustomobject]@{ X=3000; Y=1200 })
    ShouldBe $placement.PlacementReason 'PointerMonitor'
    ShouldBe $placement.CaptureMonitor.Id 'uhd'
}
It 'falls back to the primary when the pointer is unknown or off-desktop' {
    foreach ($pointer in @($null, [pscustomobject]@{ X=99999; Y=99999 })) {
        $placement = Get-SnipPreviewPlacement -Topology (New-PlacementTopology) `
            -CaptureBounds ([pscustomobject]@{ X=0; Y=0; Width=5760; Height=2160 }) `
            -PointerPhysicalPosition $pointer
        ShouldBe $placement.PlacementReason 'PrimaryMonitor'
        ShouldBe $placement.CaptureMonitor.Id 'laptop'
    }
}
It 'does not treat a capture covering one monitor and a sliver of another as spanning' {
    $placement = Get-SnipPreviewPlacement -Topology (New-PlacementTopology) `
        -CaptureBounds ([pscustomobject]@{ X=0; Y=0; Width=2100; Height=1080 }) `
        -PointerPhysicalPosition ([pscustomobject]@{ X=3000; Y=1200 })
    ShouldBeFalse $placement.SpansMultipleMonitors
    ShouldBe $placement.CaptureMonitor.Id 'laptop'
}
It 'centres on the work area when the capture centre is on another monitor' {
    # Clamping used to pin the window against whichever edge was nearest, so a
    # desktop-spanning capture opened flush against the laptop's left edge.
    $placement = Get-SnipPreviewPlacement -Topology (New-PlacementTopology) `
        -CaptureBounds ([pscustomobject]@{ X=0; Y=0; Width=5760; Height=2160 }) `
        -PointerPhysicalPosition ([pscustomobject]@{ X=400; Y=500 })
    ShouldBe $placement.Anchor 'WorkAreaCentre'
    $bounds = $placement.InitialPhysicalBounds
    # Centred on the laptop's 1920-wide work area rather than pinned to x=0.
    ShouldBe ($bounds.X + $bounds.Width / 2) 960
    ShouldBeTrue ($bounds.X -gt 0)
}
It 'keeps capture-centred placement when the centre is on the chosen monitor' {
    $placement = Get-SnipPreviewPlacement -Topology (New-PlacementTopology) `
        -CaptureBounds ([pscustomobject]@{ X=3000; Y=800; Width=600; Height=400 })
    ShouldBe $placement.Anchor 'CaptureCentre'
    $bounds = $placement.InitialPhysicalBounds
    ShouldBe ($bounds.X + $bounds.Width / 2) 3300
    ShouldBe ($bounds.Y + $bounds.Height / 2) 1000
}
It 'reports DIP and physical bounds that describe the same rectangle' {
    $descriptors = @(
        [pscustomobject]@{ Id='hidpi'; X=0; Y=0; Width=3840; Height=2160
            WorkX=0; WorkY=0; WorkWidth=3840; WorkHeight=2120
            DpiX=144; DpiY=144; IsPrimary=$true })
    $topology = New-SnipDisplayTopology -MonitorDescriptors $descriptors -RequestId dip-check
    $placement = Get-SnipPreviewPlacement -Topology $topology `
        -CaptureBounds ([pscustomobject]@{ X=100; Y=100; Width=800; Height=600 })
    ShouldBe $placement.InitialPhysicalBounds.X ([int][math]::Round($placement.InitialBounds.X * 1.5))
    ShouldBe $placement.InitialPhysicalBounds.Y ([int][math]::Round($placement.InitialBounds.Y * 1.5))
}

Describe 'Portable status presentation'
It 'drops the idle line in a narrow window instead of a stand-in glyph' {
    $state = New-SnipPresentationState -ViewportWidth 700 -ViewportHeight 700
    $view = Get-SnipStatusPresentation -State $state -WindowWidth 700
    ShouldBe $view.Text ''
    ShouldBe $view.Width 0
    ShouldBe $view.Trimming 'None'
    ShouldBeFalse $view.IndicatorVisible
}
It 'says Ready in plain words when idle and there is room' {
    $state = New-SnipPresentationState -ViewportWidth 1200 -ViewportHeight 760
    $view = Get-SnipStatusPresentation -State $state -WindowWidth 1200
    ShouldBe $view.Text 'Ready'
    ShouldBeTrue $view.IndicatorVisible
}
It 'projects compact truncation and complete accessible text' {
    $state = New-SnipPresentationState -ViewportWidth 900 -ViewportHeight 700 `
        -StatusKind Busy -StatusText 'Copying the edited capture'
    $view = Get-SnipStatusPresentation -State $state -WindowWidth 900
    ShouldBe $view.Width 150
    ShouldBe $view.Trimming 'CharacterEllipsis'
    ShouldBe $view.ToolTip 'Copying the edited capture'
    ShouldBe $view.HelpText 'Copying the edited capture'
}

Describe 'Portable capabilities and commands'
It 'exposes the full wired tool set as supported and visible' {
    $capabilities = Get-SnipPreviewCapabilities
    ShouldBe ($capabilities.SupportedTools -join ',') `
        'Select,Highlight,RectangleEllipse,ArrowLine,Text,Pen,Steps,BlurPixelate,Crop'
    ShouldBe ($capabilities.ExposedTools -join ',') `
        'Select,Highlight,RectangleEllipse,ArrowLine,Text,Pen,Steps,BlurPixelate,Crop'
}
It 'enables selection, crop, undo, and redo commands from plain state' {
    $state = New-SnipPresentationState -SelectionId 'record-1' -HasCrop $true `
        -CanUndo $true -CanRedo $false
    $commands = Get-SnipCommandPresentation -State $state
    ShouldBe (@($commands | Where-Object Name -eq DeleteSelection)[0].Enabled) $true
    ShouldBe (@($commands | Where-Object Name -eq ApplyCrop)[0].Enabled) $true
    ShouldBe (@($commands | Where-Object Name -eq Undo)[0].Enabled) $true
    ShouldBe (@($commands | Where-Object Name -eq Redo)[0].Enabled) $false
}
It 'maps a real key decision to a semantic command intent' {
    $intent = Resolve-SnipPresentationKeyIntent `
        -FocusedRole Canvas -EditorState @{ PopupOpen=$false; EditingText=$false; EditingProperty=$false; Draft=$null; SelectionId=$null; ActiveTool='Select' } `
        -Key C -Modifiers @('Ctrl','Shift')
    ShouldBe $intent.Type 'InvokeCommand'
    ShouldBe $intent.Command 'CopyKeepOpen'
}
It 'canonicalizes platform commands and preserves router-local commands' {
    $editor = @{ PopupOpen=$false; EditingText=$false; EditingProperty=$false; Draft=$null; SelectionId=$null; ActiveTool='Select' }
    $newIntent = Resolve-SnipPresentationKeyIntent `
        -FocusedRole Canvas -EditorState $editor -Key N -Modifiers @('Ctrl')
    ShouldBe $newIntent.Type 'InvokeCommand'
    ShouldBe $newIntent.Command 'NewSnip'
    ShouldBe $newIntent.SourceCommand 'NewSmartCapture'
    $closeIntent = Resolve-SnipPresentationKeyIntent `
        -FocusedRole Canvas -EditorState $editor -Key Escape -Modifiers @()
    ShouldBe $closeIntent.Type 'InvokeCommand'
    ShouldBe $closeIntent.Command 'Close'
    ShouldBe $closeIntent.SourceCommand 'ClosePreview'
    $localEditor = $editor.Clone(); $localEditor.Draft = [pscustomobject]@{ Kind='Rectangle' }
    $localIntent = Resolve-SnipPresentationKeyIntent `
        -FocusedRole Canvas -EditorState $localEditor -Key Escape -Modifiers @()
    ShouldBe $localIntent.Type 'RouteCommand'
    ShouldBe $localIntent.Command 'CancelDraft'
    ShouldBe $localIntent.SourceCommand 'CancelDraft'
}
It 'emits a copy effect without performing clipboard work' {
    $result = Invoke-SnipPresentationIntent -State (New-SnipPresentationState) `
        -Intent ([pscustomobject]@{ Type='InvokeCommand'; Command='CopyAndClose' })
    ShouldBe $result.Effects[0].Name 'Copy'
    ShouldBe $result.Effects[0].CloseAfter $true
}

Describe 'Portable display topology and preview placement'
$topologyCases = @(
    [pscustomobject]@{
        Name = 'normalizes a single 1920x1080 monitor and copies its descriptor'
        Descriptors = @(
            [pscustomobject]@{ Id='main'; X=0; Y=0; Width=1920; Height=1080; DpiX=96; DpiY=96; IsPrimary=$true }
        )
        Expected = [pscustomobject]@{ X=0; Y=0; Width=1920; Height=1080; WorkX=0; WorkY=0; WorkWidth=1920; WorkHeight=1080 }
    }
    [pscustomobject]@{
        Name = 'preserves a negative monitor origin in the physical union'
        Descriptors = @(
            [pscustomobject]@{ Id='left'; X=-1280; Y=0; Width=1280; Height=1024; DpiX=96; DpiY=96 },
            [pscustomobject]@{ Id='main'; X=0; Y=0; Width=1920; Height=1080; DpiX=96; DpiY=96 }
        )
        Expected = [pscustomobject]@{ X=-1280; Y=0; Width=3200; Height=1080; WorkX=$null; WorkY=$null; WorkWidth=$null; WorkHeight=$null }
    }
    [pscustomobject]@{
        Name = 'keeps independent horizontal and vertical DPI scales'
        Descriptors = @(
            [pscustomobject]@{ Id='mixed'; X=0; Y=0; Width=1800; Height=1250; DpiX=144; DpiY=120 }
        )
        Expected = [pscustomobject]@{ X=0; Y=0; Width=1800; Height=1250; WorkX=$null; WorkY=$null; WorkWidth=$null; WorkHeight=$null }
    }
    [pscustomobject]@{
        Name = 'retains portrait physical dimensions'
        Descriptors = @(
            [pscustomobject]@{ Id='portrait'; X=0; Y=0; Width=1080; Height=1920; DpiX=96; DpiY=96 }
        )
        Expected = [pscustomobject]@{ X=0; Y=0; Width=1080; Height=1920; WorkX=$null; WorkY=$null; WorkWidth=$null; WorkHeight=$null }
    }
    [pscustomobject]@{
        Name = 'uses a physical union that includes an uncovered monitor gap'
        Descriptors = @(
            [pscustomobject]@{ Id='left'; X=0; Y=0; Width=1000; Height=800; DpiX=96; DpiY=96 },
            [pscustomobject]@{ Id='right'; X=2000; Y=0; Width=1000; Height=800; DpiX=96; DpiY=96 }
        )
        Expected = [pscustomobject]@{ X=0; Y=0; Width=3000; Height=800; WorkX=$null; WorkY=$null; WorkWidth=$null; WorkHeight=$null }
    }
)
foreach ($case in $topologyCases) {
    It $case.Name {
        $topology = New-SnipDisplayTopology -MonitorDescriptors $case.Descriptors
        ShouldBe $topology.VirtualPhysicalBounds.X $case.Expected.X
        ShouldBe $topology.VirtualPhysicalBounds.Y $case.Expected.Y
        ShouldBe $topology.VirtualPhysicalBounds.Width $case.Expected.Width
        ShouldBe $topology.VirtualPhysicalBounds.Height $case.Expected.Height
        ShouldBe ($topology.Descriptors.Id -join ',') ($case.Descriptors.Id -join ',')
        ShouldBe ($topology.Layouts.Id -join ',') ($case.Descriptors.Id -join ',')
        if ($null -ne $case.Expected.WorkX) {
            ShouldBe $topology.Descriptors[0].WorkX $case.Expected.WorkX
            ShouldBe $topology.Descriptors[0].WorkY $case.Expected.WorkY
            ShouldBe $topology.Descriptors[0].WorkWidth $case.Expected.WorkWidth
            ShouldBe $topology.Descriptors[0].WorkHeight $case.Expected.WorkHeight
        }
    }
}
It 'copies descriptor input instead of mutating caller records' {
    $descriptor = [pscustomobject]@{ Id='main'; X=0; Y=0; Width=1920; Height=1080; DpiX=96; DpiY=96 }
    $topology = New-SnipDisplayTopology -MonitorDescriptors @($descriptor)
    $topology.Descriptors[0].X = 77
    ShouldBe $descriptor.X 0
    ShouldBe ($null -eq $descriptor.PSObject.Properties['WorkX']) $true
}
It 'records copied immutable topology metadata with a deterministic fingerprint' {
    $descriptors = @(
        [pscustomobject]@{ Id='left'; X=-1280; Y=0; Width=1280; Height=1024; WorkX=-1280; WorkY=0; WorkWidth=1280; WorkHeight=984; DpiX=96; DpiY=96; IsPrimary=$false },
        [pscustomobject]@{ Id='main'; X=0; Y=0; Width=1920; Height=1080; WorkX=0; WorkY=0; WorkWidth=1920; WorkHeight=1040; DpiX=144; DpiY=120; IsPrimary=$true }
    )
    $capturedAt = [datetime]'2026-08-31T12:30:45Z'
    $topology = New-SnipDisplayTopology -MonitorDescriptors $descriptors `
        -RequestId 'display-request-7' -CapturedAtUtc $capturedAt
    $sameLayout = New-SnipDisplayTopology -MonitorDescriptors $descriptors `
        -RequestId 'display-request-8' -CapturedAtUtc ([datetime]'2026-08-31T12:30:46Z')
    $descriptors[0].WorkHeight = 800
    ShouldBe $topology.RequestId 'display-request-7'
    ShouldBe $topology.CapturedAtUtc '2026-08-31T12:30:45.0000000Z'
    ShouldBe $topology.Descriptors[0].WorkHeight 984
    ShouldBe $topology.Layouts[0].Descriptor.WorkHeight 984
    ShouldBe $topology.Fingerprint $sameLayout.Fingerprint
    ShouldBeTrue (-not [string]::IsNullOrWhiteSpace([string]$topology.Fingerprint))
}
It 'changes the topology fingerprint when ordered display geometry changes' {
    $before = New-SnipDisplayTopology -MonitorDescriptors @(
        [pscustomobject]@{ Id='main'; X=0; Y=0; Width=1920; Height=1080; DpiX=96; DpiY=96; IsPrimary=$true }
    )
    $after = New-SnipDisplayTopology -MonitorDescriptors @(
        [pscustomobject]@{ Id='main'; X=0; Y=0; Width=1920; Height=1040; DpiX=96; DpiY=96; IsPrimary=$true }
    )
    ShouldBeTrue ($before.Fingerprint -ne $after.Fingerprint)
}
It 'uses independent DPI scales and clamps mixed-DPI spanning placement' {
    $topology = New-SnipDisplayTopology -MonitorDescriptors @(
        [pscustomobject]@{ Id='left'; X=-1280; Y=0; Width=1280; Height=1024; WorkX=-1280; WorkY=0; WorkWidth=1280; WorkHeight=984; DpiX=96; DpiY=96; IsPrimary=$false },
        [pscustomobject]@{ Id='main'; X=0; Y=0; Width=1920; Height=1080; WorkX=0; WorkY=0; WorkWidth=1920; WorkHeight=1040; DpiX=144; DpiY=120; IsPrimary=$true }
    )
    $placement = Get-SnipPreviewPlacement `
        -CaptureBounds ([pscustomobject]@{ X=-200; Y=100; Width=1200; Height=600 }) `
        -Topology $topology
    ShouldBe $placement.CaptureMonitor.Id 'main'
    ShouldBe $placement.InitialBounds.Width 1180
    ShouldBe $placement.InitialBounds.Height 760
    ShouldBeTrue ($placement.InitialPhysicalBounds.X -ge 0)
    ShouldBeTrue (($placement.InitialPhysicalBounds.X + $placement.InitialPhysicalBounds.Width) -le 1920)
    ShouldBeTrue ($placement.InitialPhysicalBounds.Y -ge 0)
    ShouldBeTrue (($placement.InitialPhysicalBounds.Y + $placement.InitialPhysicalBounds.Height) -le 1040)
}
It 'centers and clamps a portrait preview within its work area' {
    $topology = New-SnipDisplayTopology -MonitorDescriptors @(
        [pscustomobject]@{ Id='portrait'; X=0; Y=0; Width=1080; Height=1920; WorkX=0; WorkY=0; WorkWidth=1080; WorkHeight=1880; DpiX=96; DpiY=96 }
    )
    $placement = Get-SnipPreviewPlacement `
        -CaptureBounds ([pscustomobject]@{ X=900; Y=1600; Width=100; Height=100 }) `
        -Topology $topology
    ShouldBe $placement.CaptureMonitor.Id 'portrait'
    ShouldBe $placement.InitialPhysicalBounds.Width 1080
    ShouldBe $placement.InitialPhysicalBounds.Height 760
    ShouldBe $placement.InitialPhysicalBounds.X 0
    ShouldBe $placement.InitialPhysicalBounds.Y 1120
}
It 'chooses the monitor with the largest physical capture intersection' {
    $topology = New-SnipDisplayTopology -MonitorDescriptors @(
        [pscustomobject]@{ Id='left'; X=0; Y=0; Width=1000; Height=800; DpiX=96; DpiY=96 },
        [pscustomobject]@{ Id='right'; X=1000; Y=0; Width=1000; Height=800; DpiX=96; DpiY=96 }
    )
    $placement = Get-SnipPreviewPlacement `
        -CaptureBounds ([pscustomobject]@{ X=800; Y=100; Width=600; Height=400 }) `
        -Topology $topology
    ShouldBe $placement.CaptureMonitor.Id 'right'
}
It 'uses capture-center containment before primary status for equal physical intersections' {
    $topology = New-SnipDisplayTopology -MonitorDescriptors @(
        [pscustomobject]@{ Id='first'; X=0; Y=0; Width=1000; Height=800; DpiX=96; DpiY=96; IsPrimary=$true },
        [pscustomobject]@{ Id='second'; X=1000; Y=0; Width=1000; Height=800; DpiX=96; DpiY=96; IsPrimary=$false }
    )
    $placement = Get-SnipPreviewPlacement `
        -CaptureBounds ([pscustomobject]@{ X=800; Y=100; Width=400; Height=400 }) `
        -Topology $topology
    ShouldBe $placement.CaptureMonitor.Id 'second'
}
It 'uses the primary monitor before descriptor order when an equal capture center is in a gap' {
    $topology = New-SnipDisplayTopology -MonitorDescriptors @(
        [pscustomobject]@{ Id='first'; X=0; Y=0; Width=800; Height=800; DpiX=96; DpiY=96; IsPrimary=$false },
        [pscustomobject]@{ Id='second'; X=1600; Y=0; Width=800; Height=800; DpiX=96; DpiY=96; IsPrimary=$true }
    )
    $placement = Get-SnipPreviewPlacement `
        -CaptureBounds ([pscustomobject]@{ X=600; Y=100; Width=1200; Height=200 }) `
        -Topology $topology
    ShouldBe $placement.CaptureMonitor.Id 'second'
}
It 'uses descriptor order as the final preview placement tie-breaker' {
    $topology = New-SnipDisplayTopology -MonitorDescriptors @(
        [pscustomobject]@{ Id='first'; X=0; Y=0; Width=800; Height=800; DpiX=96; DpiY=96; IsPrimary=$false },
        [pscustomobject]@{ Id='second'; X=1600; Y=0; Width=800; Height=800; DpiX=96; DpiY=96; IsPrimary=$false }
    )
    $placement = Get-SnipPreviewPlacement `
        -CaptureBounds ([pscustomobject]@{ X=600; Y=100; Width=1200; Height=200 }) `
        -Topology $topology
    ShouldBe $placement.CaptureMonitor.Id 'first'
}
It 'chooses a pointer-containing widget monitor and returns monitor-local DIP work bounds' {
    $topology = New-SnipDisplayTopology -MonitorDescriptors @(
        [pscustomobject]@{ Id='upper-left'; X=-1200; Y=-900; Width=1200; Height=900; WorkX=-1200; WorkY=-860; WorkWidth=1200; WorkHeight=860; DpiX=120; DpiY=144; IsPrimary=$false },
        [pscustomobject]@{ Id='main'; X=0; Y=0; Width=1920; Height=1080; WorkX=0; WorkY=0; WorkWidth=1920; WorkHeight=1040; DpiX=96; DpiY=96; IsPrimary=$true }
    )
    $placement = Get-SnipWidgetPlacement -Topology $topology `
        -PointerPhysicalPosition ([pscustomobject]@{ X=-100; Y=-100 }) `
        -LastValidMonitorId 'main'
    ShouldBe $placement.MonitorId 'upper-left'
    ShouldBe $placement.WorkAreaPhysicalBounds.X -1200
    ShouldBe $placement.WorkAreaPhysicalBounds.Y -860
    ShouldBe $placement.MonitorLocalDipWorkArea.X 0
    ShouldBe $placement.MonitorLocalDipWorkArea.Y (40 / 1.5)
    ShouldBe $placement.MonitorLocalDipWorkArea.Width 960
}
It 'uses the last valid widget monitor only when the pointer is in a topology gap' {
    $topology = New-SnipDisplayTopology -MonitorDescriptors @(
        [pscustomobject]@{ Id='left'; X=-1200; Y=0; Width=1200; Height=900; DpiX=96; DpiY=96; IsPrimary=$false },
        [pscustomobject]@{ Id='primary'; X=400; Y=0; Width=1600; Height=900; DpiX=144; DpiY=144; IsPrimary=$true }
    )
    $placement = Get-SnipWidgetPlacement -Topology $topology `
        -PointerPhysicalPosition ([pscustomobject]@{ X=100; Y=200 }) `
        -LastValidMonitorId 'left'
    ShouldBe $placement.MonitorId 'left'
}
It 'falls back to primary when the widget pointer is outside topology bounds' {
    $topology = New-SnipDisplayTopology -MonitorDescriptors @(
        [pscustomobject]@{ Id='left'; X=-1200; Y=0; Width=1200; Height=900; DpiX=96; DpiY=96; IsPrimary=$false },
        [pscustomobject]@{ Id='primary'; X=400; Y=0; Width=1600; Height=900; DpiX=144; DpiY=144; IsPrimary=$true }
    )
    $placement = Get-SnipWidgetPlacement -Topology $topology `
        -PointerPhysicalPosition ([pscustomobject]@{ X=2200; Y=200 }) `
        -LastValidMonitorId 'left'
    ShouldBe $placement.MonitorId 'primary'
}
It 'falls back from an unavailable widget monitor to the primary then descriptor order' {
    $primaryTopology = New-SnipDisplayTopology -MonitorDescriptors @(
        [pscustomobject]@{ Id='first'; X=0; Y=0; Width=800; Height=800; DpiX=96; DpiY=96; IsPrimary=$false },
        [pscustomobject]@{ Id='primary'; X=1600; Y=0; Width=800; Height=800; DpiX=96; DpiY=96; IsPrimary=$true }
    )
    $primaryPlacement = Get-SnipWidgetPlacement -Topology $primaryTopology `
        -PointerPhysicalPosition ([pscustomobject]@{ X=1000; Y=100 }) `
        -LastValidMonitorId 'removed-monitor'
    ShouldBe $primaryPlacement.MonitorId 'primary'
    $singleTopology = New-SnipDisplayTopology -MonitorDescriptors @(
        [pscustomobject]@{ Id='only'; X=-800; Y=200; Width=800; Height=600; DpiX=96; DpiY=96; IsPrimary=$false }
    )
    $singlePlacement = Get-SnipWidgetPlacement -Topology $singleTopology `
        -PointerPhysicalPosition ([pscustomobject]@{ X=50; Y=50 })
    ShouldBe $singlePlacement.MonitorId 'only'
}
It 'rejects an empty monitor descriptor list with the topology contract message' {
    $message = try {
        New-SnipDisplayTopology -MonitorDescriptors @() | Out-Null
        $null
    } catch {
        $_.Exception.Message
    }
    ShouldBeTrue ($message.StartsWith('At least one monitor descriptor is required.'))
}

Describe 'Portable presentation reducers'
It 'copies nested state inputs instead of mutating caller values' {
    $captureBounds = [ordered]@{ X=10; Y=20; Size=[ordered]@{ Width=30; Height=40 } }
    $topology = @([pscustomobject]@{ Id='display-1'; Bounds=[ordered]@{ X=0; Y=0 } })
    $state = New-SnipPresentationState -CaptureBounds $captureBounds -DisplayTopology $topology
    $state.CaptureBounds.Size.Width = 99
    $state.DisplayTopology[0].Bounds.X = 77
    ShouldBe $captureBounds.Size.Width 30
    ShouldBe $topology[0].Bounds.X 0
}
It 'activates a tool on a copy' {
    $state = New-SnipPresentationState -ActiveTool Highlight
    $result = Invoke-SnipPresentationIntent -State $state `
        -Intent ([pscustomobject]@{ Type='ActivateTool'; Tool='RectangleEllipse' })
    ShouldBe $state.ActiveTool 'Highlight'
    ShouldBe $result.State.ActiveTool 'RectangleEllipse'
    ShouldBe ($result.Effects.Name -join ',') 'CancelDraft,RefreshActiveChrome,RefreshPropertyIsland'
}
It 'does not cancel a draft when the active tool is unchanged' {
    $state = New-SnipPresentationState -ActiveTool Highlight
    $result = Invoke-SnipPresentationIntent -State $state `
        -Intent ([pscustomobject]@{ Type='ActivateTool'; Tool='Highlight' })
    ShouldBeFalse (@($result.Effects.Name) -contains 'CancelDraft')
}
It 'resizes the viewport and emits presentation-only effects' {
    $state = New-SnipPresentationState
    $result = Invoke-SnipPresentationIntent -State $state `
        -Intent ([pscustomobject]@{ Type='ResizeViewport'; Width=800; Height=500 })
    ShouldBe $state.ViewportWidth 1200
    ShouldBe $result.State.ViewportWidth 800
    ShouldBe $result.State.ViewportHeight 500
    ShouldBe ($result.Effects.Name -join ',') 'RefreshStatus'
}
It 'sets and clears status on copied state' {
    $state = New-SnipPresentationState
    $setResult = Invoke-SnipPresentationIntent -State $state `
        -Intent ([pscustomobject]@{ Type='SetStatus'; Kind='Busy'; Text='Saving' })
    ShouldBe $setResult.State.StatusKind 'Busy'
    ShouldBe $setResult.State.StatusText 'Saving'
    ShouldBe $setResult.Effects[0].Name 'RefreshStatus'
    $clearResult = Invoke-SnipPresentationIntent -State $setResult.State `
        -Intent ([pscustomobject]@{ Type='ClearStatus' })
    ShouldBe $clearResult.State.StatusKind 'Idle'
    ShouldBe $clearResult.State.StatusText ''
    ShouldBe $clearResult.Effects[0].Name 'RefreshStatus'
}
It 'synchronizes command state without emitting an effect' {
    $state = New-SnipPresentationState -SelectionId 'old' -CanUndo $false `
        -CanRedo $true -HasCrop $false
    $result = Invoke-SnipPresentationIntent -State $state `
        -Intent ([pscustomobject]@{ Type='SyncCommandState'; SelectionId='new'; CanUndo=$true; CanRedo=$false; HasCrop=$true })
    ShouldBe $state.SelectionId 'old'
    ShouldBe $result.State.SelectionId 'new'
    ShouldBe $result.State.CanUndo $true
    ShouldBe $result.State.CanRedo $false
    ShouldBe $result.State.HasCrop $true
    ShouldBe @($result.Effects).Count 0
}
It 'does not emit a platform effect for a disabled command' {
    $state = New-SnipPresentationState -CanRedo $false
    $result = Invoke-SnipPresentationIntent -State $state `
        -Intent ([pscustomobject]@{ Type='InvokeCommand'; Command='Redo' })
    ShouldBe @($result.Effects).Count 0
}
It 'copies display topology and emits placement policy' {
    $state = New-SnipPresentationState
    $topology = @([pscustomobject]@{ Id='display-1'; Bounds=[ordered]@{ X=-100; Y=0 } })
    $result = Invoke-SnipPresentationIntent -State $state `
        -Intent ([pscustomobject]@{ Type='UpdateDisplayTopology'; DisplayTopology=$topology })
    $result.State.DisplayTopology[0].Bounds.X = 25
    ShouldBe $topology[0].Bounds.X -100
    ShouldBe $result.Effects[0].Name 'ApplyPlacement'
}
It 'copies state on write and shares untouched nested values' {
    $captureBounds = [ordered]@{ X=10; Y=20 }
    $topology = @([pscustomobject]@{ Id='display-1'; Bounds=[ordered]@{ X=0; Y=0 } })
    $state = New-SnipPresentationState -CaptureBounds $captureBounds -DisplayTopology $topology
    $result = Invoke-SnipPresentationIntent -State $state `
        -Intent ([pscustomobject]@{ Type='SetStatus'; Kind='Busy'; Text='Saving' })
    ShouldBeFalse ([object]::ReferenceEquals($result.State, $state))
    ShouldBe $state.StatusKind 'Idle'
    ShouldBeTrue ([object]::ReferenceEquals($result.State.CaptureBounds, $state.CaptureBounds))
    ShouldBeTrue ([object]::ReferenceEquals($result.State.DisplayTopology, $state.DisplayTopology))
}
It 'rejects unknown intent types with the contract message' {
    $message = try {
        Invoke-SnipPresentationIntent -State (New-SnipPresentationState) `
            -Intent ([pscustomobject]@{ Type='LaunchMissiles' }) | Out-Null
        $null
    } catch {
        $_.Exception.Message
    }
    ShouldBe $message "Unknown presentation intent 'LaunchMissiles'."
}

# The launch guard at the top of SnipIT.ps1 runs before any function exists, so it is
# tested as text: the real block is cut out of the script, put in a temp script with
# Start-Process replaced by a stub and a marker line after it, and run in console-only
# child processes (never SnipIT.ps1 itself) under each way of starting a script.
if ($IsWindows) {
    Describe 'Launch guard (relaunch when script functions would not be global)'
    $guardSource = Get-Content -LiteralPath $scriptUnderTest -Raw
    $guardStart = $guardSource.IndexOf('# WPF needs a single-threaded apartment')
    $guardEnd = $guardSource.IndexOf('#region Native code (C#)')
    ShouldBeTrue ($guardStart -ge 0 -and $guardEnd -gt $guardStart)
    $guardText = $guardSource.Substring($guardStart, $guardEnd - $guardStart)
    $guardDir = Join-Path ([IO.Path]::GetTempPath()) ("snipit-guard-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $guardDir
    $guardScript = Join-Path $guardDir 'guard test.ps1'
    # A PowerShell installed as a .NET tool runs inside dotnet.exe; its pwsh.exe is in $PSHOME.
    $guardPwsh = [Environment]::ProcessPath
    if ([IO.Path]::GetFileNameWithoutExtension($guardPwsh) -ne 'pwsh') { $guardPwsh = Join-Path $PSHOME 'pwsh.exe' }
    # Fails with the child's own output, so a CI failure explains itself.
    function GuardCheck { param($Condition, $Out, [string]$What)
        if (-not $Condition) {
            $shown = "$Out".Trim()
            if ($shown.Length -gt 1500) { $shown = $shown.Substring(0, 1500) + '...' }
            throw "$What; child ($guardPwsh) printed: [$shown]"
        }
    }
    try {
        # Stub: records the call and the loop-guard variable it is made under. The
        # depth variable stops the loop test if the guard ever failed to stop it.
        $stub = @'
param([switch]$CoreOnly)
function Start-Process {
    param($FilePath, $WindowStyle, $ArgumentList)
    "RELAUNCH file=$FilePath var=$env:SNIPIT_RELAUNCHED args=$($ArgumentList -join ' ')"
    if ($env:SNIPIT_TEST_CHAIN) {
        $env:SNIPIT_TEST_DEPTH = [int]$env:SNIPIT_TEST_DEPTH + 1
        if ([int]$env:SNIPIT_TEST_DEPTH -gt 3) { throw 'relaunch loop' }
        & $FilePath -NoProfile -Command "& '$PSCommandPath'"
    }
}

'@
        Set-Content -LiteralPath $guardScript -Value ($stub + $guardText + "`n'RAN after=[$env:SNIPIT_RELAUNCHED]'`n")
        $runGuard = {
            param([string[]]$HostArgs, [hashtable]$Env = @{})
            $saved = @{}
            foreach ($name in 'SNIPIT_RELAUNCHED', 'SNIPIT_TEST_MODE', 'SNIPIT_TEST_CHAIN', 'SNIPIT_TEST_DEPTH') {
                $saved[$name] = [Environment]::GetEnvironmentVariable($name)
                [Environment]::SetEnvironmentVariable($name, $Env[$name])
            }
            try { (& $guardPwsh -NoProfile @HostArgs 2>&1 | Out-String) }
            finally { foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) } }
        }
        $q = "'$guardScript'"
        $forms = @(
            @{ Name = '-File';                       Args = @('-File', $guardScript);                    Relaunch = $false }
            @{ Name = 'dot-sourced at global scope'; Args = @('-Command', ". $q");                       Relaunch = $false }
            @{ Name = '& script (own scope)';        Args = @('-Command', "& $q");                       Relaunch = $true }
            @{ Name = 'called from a function';      Args = @('-Command', "function Start-Up { & $q }; Start-Up"); Relaunch = $true }
            @{ Name = 'dot-sourced inside a function'; Args = @('-Command', "function Start-Up { . $q }; Start-Up"); Relaunch = $true }
            @{ Name = '-File with -Mta (apartment)'; Args = @('-Mta', '-File', $guardScript);            Relaunch = $true }
            @{ Name = '-File with -CoreOnly and -Mta'; Args = @('-Mta', '-File', $guardScript, '-CoreOnly'); Relaunch = $false }
            @{ Name = '& script with -CoreOnly';     Args = @('-Command', "& $q -CoreOnly");             Relaunch = $false }
        )
        foreach ($form in $forms) {
            It "relaunch=$($form.Relaunch) for $($form.Name)" {
                $out = & $runGuard $form.Args
                if ($form.Relaunch) {
                    GuardCheck ($out -notmatch 'RAN') $out 'expected a relaunch and no run'
                    GuardCheck ($out -match 'RELAUNCH file=[^\r\n]*?pwsh\.exe var=1 args=-Sta -NoProfile -WindowStyle Hidden -File "[^"]*guard test\.ps1"') $out 'expected a relaunch with pwsh.exe'
                } else {
                    GuardCheck ($out -match 'RAN after=\[\]') $out 'expected the script to run'
                    GuardCheck ($out -notmatch 'RELAUNCH') $out 'expected no relaunch'
                }
            }
        }
        It 'does not relaunch from & when SNIPIT_TEST_MODE is set' {
            $out = & $runGuard @('-Command', "& $q") @{ SNIPIT_TEST_MODE = '1' }
            GuardCheck ($out -match 'RAN' -and $out -notmatch 'RELAUNCH') $out 'expected a plain run'
        }
        It 'does not relaunch from & when the process is already the relaunch' {
            $out = & $runGuard @('-Command', "& $q") @{ SNIPIT_RELAUNCHED = '1' }
            GuardCheck ($out -match 'RAN' -and $out -notmatch 'RELAUNCH') $out 'expected a plain run'
        }
        It 'clears the loop-guard variable in the parent once the relaunch is started' {
            $out = & $runGuard @('-Command', "& $q; `"after=[`$env:SNIPIT_RELAUNCHED]`"")
            GuardCheck ($out -match 'RELAUNCH' -and $out -match 'after=\[\]\s*$') $out 'expected a relaunch and an empty variable after it'
        }
        It 'relaunches once, never in a loop, when the restart itself runs with the wrong scope' {
            # The stub starts the "child" as & again, the very case that triggered the relaunch.
            $out = & $runGuard @('-Command', "& $q") @{ SNIPIT_TEST_CHAIN = '1' }
            GuardCheck ([regex]::Matches($out, 'RELAUNCH').Count -eq 1 -and $out -notmatch 'relaunch loop') $out 'expected exactly one relaunch'
        }
        It 'does not relaunch when there is no script path on disk' {
            $text = [scriptblock]::Create($stub + $guardText + "'RAN'")
            $out = (& $guardPwsh -NoProfile -Command "& { $text }" 2>&1 | Out-String)
            GuardCheck ($out -match 'RAN' -and $out -notmatch 'RELAUNCH') $out 'expected a plain run'
        }
    } finally { Remove-Item -LiteralPath $guardDir -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host ""
$total = $script:Pass + $script:Fail
$color = if ($script:Fail -eq 0) { 'Green' } else { 'Red' }
Write-Host "Total: $total  |  Pass: $script:Pass  |  Fail: $script:Fail" -ForegroundColor $color
if ($script:Fail) {
    Write-Host ''
    Write-Host 'Failures:' -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  - $_" -ForegroundColor DarkRed }
    exit 1
}
