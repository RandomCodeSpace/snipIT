#requires -Version 7.5
# Integration harness for the SnipIT preview window. Dot-sources SnipIT.ps1
# in test mode (skips mutex, tray, hotkeys, main loop), creates a synthetic
# bitmap, launches Show-PreviewWindow in -TestKit mode (returns handles
# instead of blocking on ShowDialog), then drives every feature we can
# exercise without real OS input and asserts results.
#
# Everything runs on the WPF dispatcher thread. The window is hidden
# off-screen; no visible UI.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$scriptUnderTest = Join-Path $PSScriptRoot 'SnipIT.ps1'
if (-not (Test-Path -LiteralPath $scriptUnderTest -PathType Leaf)) {
    throw "SnipIT.ps1 not found next to the test script: $scriptUnderTest"
}

$env:SNIPIT_TEST_MODE = '1'

# STA required by WPF. If we got launched from bash MTA, relaunch self.
if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    $pwsh = (Get-Process -Id $PID).Path
    & $pwsh -NoProfile -Sta -File $PSCommandPath
    exit $LASTEXITCODE
}

# Dot-source SnipIT.ps1 to get Show-PreviewWindow and helpers. The test-mode
# guards inside SnipIT.ps1 short-circuit side-effect sections.
. $scriptUnderTest

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Drawing
if (-not ('SnipTestMouseButtonEventArgs' -as [type])) {
    $positionedMouseReferences = @(
        [System.Windows.Input.MouseButtonEventArgs].Assembly.Location,
        [System.Windows.Point].Assembly.Location,
        [object].Assembly.Location) | Sort-Object -Unique
    Add-Type -ReferencedAssemblies $positionedMouseReferences -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Input;

// Delivers a window message synchronously, as the OS would.
public static class SnipTestNative
{
    [DllImport("user32.dll")] public static extern IntPtr SendMessage(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam);
}

public sealed class SnipTestMouseButtonEventArgs : MouseButtonEventArgs
{
    private readonly Point position;

    public SnipTestMouseButtonEventArgs(
        MouseDevice mouseDevice,
        int timestamp,
        MouseButton changedButton,
        Point position) : base(mouseDevice, timestamp, changedButton)
    {
        this.position = position;
    }

    public new Point GetPosition(IInputElement relativeTo)
    {
        return position;
    }
}

public sealed class SnipTestMouseEventArgs : MouseEventArgs
{
    private readonly Point position;

    public SnipTestMouseEventArgs(
        MouseDevice mouseDevice,
        int timestamp,
        Point position) : base(mouseDevice, timestamp)
    {
        this.position = position;
    }

    public new Point GetPosition(IInputElement relativeTo)
    {
        return position;
    }
}
'@
}

# ---- Test framework ----
$script:Results = [System.Collections.ArrayList]::new()
$script:CurrentGroup = '<root>'
function Describe { param([string]$Name, [scriptblock]$Body)
    if (-not [string]::IsNullOrWhiteSpace($env:SNIPIT_TEST_GROUP) -and
        $Name -notlike $env:SNIPIT_TEST_GROUP) { return }
    $script:CurrentGroup = $Name
    Write-Host "`n$Name" -ForegroundColor Cyan
    & $Body
}
function It { param([string]$Name, [scriptblock]$Body)
    try {
        & $Body
        [void]$script:Results.Add([pscustomobject]@{ Group=$script:CurrentGroup; Name=$Name; Pass=$true; Err=$null })
        Write-Host "  PASS  $Name" -ForegroundColor Green
    } catch {
        [void]$script:Results.Add([pscustomobject]@{ Group=$script:CurrentGroup; Name=$Name; Pass=$false; Err=$_.Exception.Message })
        Write-Host "  FAIL  $Name" -ForegroundColor Red
        Write-Host "        $($_.Exception.Message)" -ForegroundColor DarkRed
        if (-not [string]::IsNullOrWhiteSpace($_.ScriptStackTrace)) {
            Write-Host "        $($_.ScriptStackTrace -replace "`n","`n        ")" `
                -ForegroundColor DarkRed
        }
    }
}
function Should-Be { param($Actual, $Expected, [double]$Tol=0)
    if ($Tol -gt 0) {
        if ([math]::Abs([double]$Actual - [double]$Expected) -gt $Tol) {
            throw "Expected ~$Expected (tol $Tol) but got $Actual"
        }
    } else {
        if ($Actual -ne $Expected) { throw "Expected <$Expected> but got <$Actual>" }
    }
}
function Should-BeTrue  { param($Actual) if (-not $Actual) { throw "Expected truthy, got <$Actual>" } }
function Should-BeFalse { param($Actual) if     ($Actual)  { throw "Expected falsy, got <$Actual>" } }

function Get-SnipTestPresentationSource {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [System.Windows.IInputElement]$Target,
        [int]$TimeoutMilliseconds = 2000
    )

    if ($Target -isnot [System.Windows.Media.Visual]) {
        throw "Cannot create a routed key event for non-visual $($Target.GetType().Name)"
    }

    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        $source = [System.Windows.PresentationSource]::FromVisual($Target)
        if ($null -ne $source) { return $source }
        if ($timer.ElapsedMilliseconds -ge $TimeoutMilliseconds) {
            throw "Timed out waiting for $($Target.GetType().Name)'s actual WPF PresentationSource after $TimeoutMilliseconds ms"
        }
        [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke(
            [Action]{}, [System.Windows.Threading.DispatcherPriority]::Background)
    }
}

function New-RoutedKeyEvent {
    param(
        [Parameter(Mandatory)] [System.Windows.IInputElement]$Target,
        [Parameter(Mandatory)] [System.Windows.Input.Key]$Key,
        [System.Windows.Input.Key]$SystemKey = [System.Windows.Input.Key]::None,
        [System.Windows.RoutedEvent]$RoutedEvent = [System.Windows.Input.Keyboard]::PreviewKeyDownEvent
    )
    $source = Get-SnipTestPresentationSource -Target $Target
    $eventKey = if ($SystemKey -ne [System.Windows.Input.Key]::None) {
        [System.Windows.Input.Key]::System
    } else { $Key }
    $eventArgs = [System.Windows.Input.KeyEventArgs]::new(
        [System.Windows.Input.Keyboard]::PrimaryDevice, $source,
        [Environment]::TickCount, $eventKey)
    if ($SystemKey -ne [System.Windows.Input.Key]::None) {
        $realKeyField = [System.Windows.Input.KeyEventArgs].GetField(
            '_realKey', [System.Reflection.BindingFlags]'Instance,NonPublic')
        $realKeyField.SetValue($eventArgs, $SystemKey)
    }
    $eventArgs.RoutedEvent = $RoutedEvent
    $eventArgs
}

function New-RoutedMouseDoubleClick {
    param([Parameter(Mandatory)] [System.Windows.IInputElement]$Target)
    $eventArgs = [System.Windows.Input.MouseButtonEventArgs]::new(
        [System.Windows.Input.Mouse]::PrimaryDevice,
        [Environment]::TickCount,
        [System.Windows.Input.MouseButton]::Left)
    $eventArgs.RoutedEvent = [System.Windows.UIElement]::MouseLeftButtonDownEvent
    $countField = [System.Windows.Input.MouseButtonEventArgs].GetField(
        '_count', [System.Reflection.BindingFlags]'Instance,NonPublic')
    $countField.SetValue($eventArgs, 2)
    $eventArgs
}
function New-RoutedMouseRightClick {
    param(
        [Parameter(Mandatory)] [System.Windows.IInputElement]$Target,
        [System.Windows.Point]$Position = [System.Windows.Point]::new(40,40)
    )
    $eventArgs = [SnipTestMouseButtonEventArgs]::new(
        [System.Windows.Input.Mouse]::PrimaryDevice,
        [Environment]::TickCount,
        [System.Windows.Input.MouseButton]::Right,
        $Position)
    $eventArgs.RoutedEvent = [System.Windows.UIElement]::MouseRightButtonDownEvent
    $eventArgs
}
function New-RoutedMouseLeftEvent {
    param(
        [Parameter(Mandatory)] [System.Windows.IInputElement]$Target,
        [Parameter(Mandatory)] [System.Windows.Point]$Position,
        [Parameter(Mandatory)] [System.Windows.RoutedEvent]$RoutedEvent
    )
    $eventArgs = [SnipTestMouseButtonEventArgs]::new(
        [System.Windows.Input.Mouse]::PrimaryDevice,
        [Environment]::TickCount,
        [System.Windows.Input.MouseButton]::Left,
        $Position)
    $eventArgs.RoutedEvent = $RoutedEvent
    $eventArgs
}
function New-RoutedMouseMoveEvent {
    param(
        [Parameter(Mandatory)] [System.Windows.IInputElement]$Target,
        [Parameter(Mandatory)] [System.Windows.Point]$Position
    )
    $eventArgs = [SnipTestMouseEventArgs]::new(
        [System.Windows.Input.Mouse]::PrimaryDevice,
        [Environment]::TickCount,
        $Position)
    $eventArgs.RoutedEvent = [System.Windows.UIElement]::MouseMoveEvent
    $eventArgs
}
function Find-VisualDescendant {
    param(
        [Parameter(Mandatory)] [System.Windows.DependencyObject]$Root,
        [Parameter(Mandatory)] [type]$Type
    )
    if ($Root -is $Type) { return $Root }
    $count = [System.Windows.Media.VisualTreeHelper]::GetChildrenCount($Root)
    for ($index = 0; $index -lt $count; $index++) {
        $match = Find-VisualDescendant `
            -Root ([System.Windows.Media.VisualTreeHelper]::GetChild($Root,$index)) `
            -Type $Type
        if ($null -ne $match) { return $match }
    }
    $null
}
function Should-BeGreaterThan { param($Actual, $Min)
    if ([double]$Actual -le [double]$Min) { throw "Expected > $Min, got $Actual" }
}

# SnipIT owns no styles. Initialize-SnipWindowTheme applies the stock WPF Fluent
# ThemeMode and merges one shared Darkroom dictionary after Fluent's: the
# Darkroom tokens as Snip<Token>Brush/Color, Fluent's surfaces on the opaque
# tokens and its accents on the fixed cyan. Every control, template and metric
# is still Microsoft's. The helpers below live at file scope so the nested
# TestAction closures can capture them.

# SnipIT's accent, as the palette derives it. Spelled out here rather than read
# from Get-SnipAccentPalette so a change of palette has to be a deliberate change
# of this list too.
$script:SnipAccent = '#FF4FD1E8'
$script:SnipOnAccent = '#FF0B2A30'
$script:SnipAccentFamily = @(
    '#FF20545D', '#FF2F7D8B', '#FF3FA7BA', '#FF4FD1E8',
    '#FF72DAED', '#FF95E3F1', '#FFB9EDF6')
# The Darkroom tokens as '#RRGGBB', spelled out for the same reason.
$script:DarkroomTokens = [ordered]@{
    Mat = '#16171A'; Chrome = '#1E1F23'; Panel = '#25262B'; Raised = '#303137'
    Hover = '#3A3B42'; Line = '#4A4C55'; Ink = '#ECECEE'; Ink2 = '#A6A7AE'
    Ink3 = '#9799A2'; Disabled = '#62646C'; Accent = '#4FD1E8'; OnAccent = '#0B2A30'
    AccentDim = '#25383F'; Mark = '#F2445A'; Error = '#FF99A4'; Success = '#6CCB5F'
}

# A bare window with nothing but ThemeMode applied: the theme SnipIT starts from,
# and the accent it must no longer be showing.
$script:NewStockFluentWindow = {
    param([ValidateSet('Light','Dark')] [string]$Mode)
    $window = [System.Windows.Window]::new()
    $window.ShowActivated = $false; $window.ShowInTaskbar = $false
    $window.WindowStartupLocation = 'Manual'
    $window.Left = -10000; $window.Top = -10000
    $themeModeType = 'System.Windows.ThemeMode' -as [type]
    if ($null -ne $themeModeType) {
        $window.GetType().GetProperty('ThemeMode').SetValue(
            $window, [Activator]::CreateInstance($themeModeType, @($Mode)))
    }
    $window
}
$script:RetiredThemeKeys = @(
    'SnipMintBrush','SnipCanvasBrush','SnipPageBrush',
    'SnipPrimaryTextBrush','SnipSecondaryTextBrush','SnipMutedTextBrush',
    'SnipHairlineBrush','SnipInnerHighlightBrush','SnipGlassScrimBrush',
    'SnipGlassGradientBrush','SnipCoralBrush','SnipIslandShadow',
    'SnipButtonStyle','SnipPrimaryButtonStyle','SnipTextBoxStyle',
    'SnipComboBoxStyle','SnipCheckBoxStyle','SnipPalettePositiveBrush',
    'SnipPaletteDestructiveBrush','SnipPaletteNeutralBrush',
    'SnipIslandRadius','SnipControlRadius','SnipPopupAnimation')
$script:AssertSnipTheme = {
    param($Window, [string]$Mode)
    # The primary accent fill is the cyan base, and the ink on it is the
    # on-accent teal -- which is the point of anchoring the swap on whichever
    # family member Fluent was filling with.
    $accent = $Window.TryFindResource('AccentFillColorDefaultBrush')
    Should-BeTrue ($accent -is [System.Windows.Media.SolidColorBrush])
    Should-Be $accent.Color.ToString() '#FF4FD1E8'
    $ink = $Window.TryFindResource('TextOnAccentFillColorPrimaryBrush')
    Should-BeTrue ($ink -is [System.Windows.Media.SolidColorBrush])
    Should-Be $ink.Color.ToString() '#FF0B2A30'
    # Every Darkroom token resolves on the window as a frozen brush and a colour.
    foreach ($token in 'Mat','Chrome','Panel','Raised','Line','Ink','Ink2','Ink3',
            'Accent','OnAccent','AccentDim','Mark') {
        $tokenBrush = $Window.TryFindResource("Snip${token}Brush")
        Should-BeTrue ($tokenBrush -is [System.Windows.Media.SolidColorBrush])
        Should-BeTrue $tokenBrush.IsFrozen
        Should-BeTrue ($Window.TryFindResource("Snip${token}Color") -is [System.Windows.Media.Color])
    }
    Should-Be $Window.TryFindResource('SnipAccentBrush').Color.ToString() '#FF4FD1E8'
    Should-Be $Window.TryFindResource('SnipMatBrush').Color.ToString() '#FF16171A'
    # And it is genuinely independent of the machine: unless this host's Windows
    # accent happens to be the same red, stock Fluent resolves something else.
    $stock = & $script:NewStockFluentWindow -Mode $Mode
    try {
        $stockAccent = $stock.TryFindResource('AccentFillColorDefaultBrush')
        if ($null -ne $stockAccent -and
            $stockAccent.Color.ToString() -ne $script:SnipAccent) {
            Should-BeFalse ($accent.Color.ToString() -eq $stockAccent.Color.ToString())
        }
    } finally { $stock.Close() }
    foreach ($key in $script:RetiredThemeKeys) {
        if ($null -ne $Window.TryFindResource($key)) {
            throw "window still resolves a retired theme key '$key'"
        }
    }
}

# Every key a window's dictionaries carry whose effective value -- what a
# control resolving the key gets -- is a Color, SolidColorBrush or gradient
# stop still equal to a member of the Windows accent family. Must be empty: a
# leftover is a Fluent key the Darkroom tables do not cover.
$script:GetSystemAccentLeftovers = {
    param($Window)
    $family = @{}
    foreach ($property in 'AccentColorDark3', 'AccentColorDark2', 'AccentColorDark1',
            'AccentColor', 'AccentColorLight1', 'AccentColorLight2', 'AccentColorLight3') {
        $color = [System.Windows.SystemColors]::$property
        $family['#{0:X2}{1:X2}{2:X2}' -f $color.R, $color.G, $color.B] = $property
    }
    $leftovers = [System.Collections.ArrayList]::new()
    $keys = [System.Collections.Generic.HashSet[object]]::new()
    $pending = [System.Collections.Generic.Queue[System.Windows.ResourceDictionary]]::new()
    $pending.Enqueue($Window.Resources)
    while ($pending.Count -gt 0) {
        $dictionary = $pending.Dequeue()
        foreach ($merged in @($dictionary.MergedDictionaries)) { $pending.Enqueue($merged) }
        foreach ($key in @($dictionary.Keys)) { [void]$keys.Add($key) }
    }
    foreach ($key in $keys) {
        $value = $null
        try { $value = $Window.TryFindResource($key) } catch { continue }
        $colors = if ($value -is [System.Windows.Media.Color]) {
            @($value)
        } elseif ($value -is [System.Windows.Media.SolidColorBrush]) {
            @($value.Color)
        } elseif ($value -is [System.Windows.Media.GradientBrush]) {
            @($value.GradientStops | ForEach-Object { $_.Color })
        } else { @() }
        foreach ($color in $colors) {
            $rgb = '#{0:X2}{1:X2}{2:X2}' -f $color.R, $color.G, $color.B
            if ($family.ContainsKey($rgb)) {
                [void]$leftovers.Add("$key = $color ($($family[$rgb]))")
            }
        }
    }
    $leftovers
}

# Renders one element and reports whether any sampled pixel is a member of the
# cyan family. Used to prove the swap reached the pixels, not just the keys.
$script:ContainsAccentFamilyPixel = {
    param($Element, [int]$Tolerance = 6)
    $Element.UpdateLayout()
    $width = [int][math]::Ceiling($Element.ActualWidth)
    $height = [int][math]::Ceiling($Element.ActualHeight)
    if ($width -le 0 -or $height -le 0) { throw 'element has no size to render' }
    $bitmap = [System.Windows.Media.Imaging.RenderTargetBitmap]::new(
        $width, $height, 96, 96, [System.Windows.Media.PixelFormats]::Pbgra32)
    # Rendering a child visual directly keeps its offset inside the window, so
    # the control can land outside the bitmap. Painting it through a VisualBrush
    # into a DrawingVisual normalises it to (0,0) whatever it is nested in.
    $surface = [System.Windows.Media.DrawingVisual]::new()
    $drawing = $surface.RenderOpen()
    try {
        $drawing.DrawRectangle([System.Windows.Media.VisualBrush]::new($Element), $null,
            [System.Windows.Rect]::new(0, 0, $width, $height))
    } finally { $drawing.Close() }
    $bitmap.Render($surface)
    $stride = $width * 4
    $pixels = [byte[]]::new($stride * $height)
    $bitmap.CopyPixels($pixels, $stride, 0)
    $targets = $script:SnipAccentFamily | ForEach-Object { Get-SnipColorChannels -Color $_ }
    for ($y = 0; $y -lt $height; $y++) {
        for ($x = 0; $x -lt $width; $x++) {
            $index = $y * $stride + $x * 4
            $blue = [int]$pixels[$index]
            $green = [int]$pixels[$index + 1]
            $red = [int]$pixels[$index + 2]
            foreach ($target in $targets) {
                if ([math]::Abs($red - $target.R) -le $Tolerance -and
                    [math]::Abs($green - $target.G) -le $Tolerance -and
                    [math]::Abs($blue - $target.B) -le $Tolerance) { return $true }
            }
        }
    }
    $false
}

# Fluent surface, bar, card, border and text keys the Darkroom pass must land
# on a token, spelled out in full rather than derived from SnipIT.ps1 -- a key
# the value walk quietly stops reaching has to fail over here.
$script:DarkroomSurfaceKeys = @(
    'ApplicationBackgroundBrush', 'ApplicationBackgroundColor'
    'SolidBackgroundFillColorBase', 'SolidBackgroundFillColorBaseBrush'
    'SolidBackgroundFillColorBaseAlt', 'SolidBackgroundFillColorBaseAltBrush'
    'SolidBackgroundFillColorSecondary', 'SolidBackgroundFillColorSecondaryBrush'
    'SolidBackgroundFillColorTertiary', 'SolidBackgroundFillColorTertiaryBrush'
    'SolidBackgroundFillColorQuarternary', 'SolidBackgroundFillColorQuarternaryBrush'
    'LayerFillColorDefault', 'LayerFillColorDefaultBrush'
    'LayerFillColorAlt', 'LayerFillColorAltBrush'
    'LayerOnAcrylicFillColorDefault', 'LayerOnAcrylicFillColorDefaultBrush'
    'CardBackgroundFillColorDefault', 'CardBackgroundFillColorDefaultBrush'
    'CardBackgroundFillColorSecondary', 'CardBackgroundFillColorSecondaryBrush'
    'CardStrokeColorDefault', 'CardStrokeColorDefaultBrush'
    'CardStrokeColorDefaultSolid', 'CardStrokeColorDefaultSolidBrush'
    'ControlFillColorDefault', 'ControlFillColorDefaultBrush'
    'ControlFillColorSecondary', 'ControlFillColorSecondaryBrush'
    'ControlFillColorTertiary', 'ControlFillColorTertiaryBrush'
    'ControlFillColorDisabled', 'ControlFillColorDisabledBrush'
    'ControlFillColorInputActive', 'ControlFillColorInputActiveBrush'
    'ControlAltFillColorTertiary', 'ControlAltFillColorTertiaryBrush'
    'ControlStrokeColorDefault', 'ControlStrokeColorDefaultBrush'
    'ControlStrokeColorSecondary', 'ControlStrokeColorSecondaryBrush'
    'ControlStrongFillColorDefault', 'ControlStrongFillColorDefaultBrush'
    'ControlStrongStrokeColorDefault', 'ControlStrongStrokeColorDefaultBrush'
    'DividerStrokeColorDefault', 'DividerStrokeColorDefaultBrush'
    'SubtleFillColorSecondary', 'SubtleFillColorSecondaryBrush'
    'SubtleFillColorTertiary', 'SubtleFillColorTertiaryBrush'
    'SurfaceStrokeColorDefault', 'SurfaceStrokeColorDefaultBrush'
    'TextFillColorPrimary', 'TextFillColorPrimaryBrush'
    'TextFillColorSecondary', 'TextFillColorSecondaryBrush'
    'TextFillColorTertiary', 'TextFillColorTertiaryBrush'
    'TextFillColorDisabled', 'TextFillColorDisabledBrush')

# Every chrome key is an opaque Darkroom token: no stock Fluent grey and no
# translucent wash survives. The key and token lists arrive as arguments rather
# than through a $script: lookup in the body, because this helper is also
# invoked from inside GetNewClosure() TestActions, whose $script: scope is their
# own dynamic module.
$script:AssertDarkroomSurfaces = {
    param($Window, [string[]]$Keys = $null, $Tokens = $null)
    if ($null -eq $Keys -or $Keys.Count -eq 0) { throw 'no Darkroom surface keys to assert' }
    if ($null -eq $Tokens) { throw 'no Darkroom tokens to assert against' }
    $allowed = @($Tokens.Values | ForEach-Object { "#FF$($_.TrimStart('#'))" })
    foreach ($key in $Keys) {
        $value = $Window.TryFindResource($key)
        if ($null -eq $value) { continue }
        $color = if ($value -is [System.Windows.Media.SolidColorBrush]) {
            $value.Color
        } elseif ($value -is [System.Windows.Media.Color]) {
            $value
        } else {
            throw "'$key' is a $($value.GetType().Name), not a colour"
        }
        if ($allowed -notcontains $color.ToString()) {
            throw "'$key' is $color, not a Darkroom token"
        }
    }
}

# Renders a live window and returns every sampled pixel that carries a hue which
# is not one of the allowed families. A pixel belongs to a family when its chroma
# vector points the same way as the reference's: blending the accent with any
# neutral scales that vector but never turns it. Grid sampling, because the point
# is to catch a tinted surface, not a stray antialiased edge.
$script:GetTintedSamples = {
    param($Window, $Root, $Extra = @(), [int]$Step = 6, [int]$Tolerance = 2)
    $family = {
        param([int]$R, [int]$G, [int]$B, $Reference)
        $pixelFloor = [math]::Min($R, [math]::Min($G, $B))
        $pixelChroma = @(($R - $pixelFloor), ($G - $pixelFloor), ($B - $pixelFloor))
        $pixelPeak = ($pixelChroma | Measure-Object -Maximum).Maximum
        $referenceFloor = [math]::Min($Reference.R, [math]::Min($Reference.G, $Reference.B))
        $referenceChroma = @(
            ([int]$Reference.R - $referenceFloor)
            ([int]$Reference.G - $referenceFloor)
            ([int]$Reference.B - $referenceFloor))
        $referencePeak = ($referenceChroma | Measure-Object -Maximum).Maximum
        if ($pixelPeak -eq 0 -or $referencePeak -eq 0) { return $false }
        for ($channel = 0; $channel -lt 3; $channel++) {
            $delta = [math]::Abs(($pixelChroma[$channel] / $pixelPeak) -
                ($referenceChroma[$channel] / $referencePeak))
            if ($delta -gt 0.2) { return $false }
        }
        $true
    }
    $Window.UpdateLayout()
    $Window.Dispatcher.Invoke([Action] {}, [System.Windows.Threading.DispatcherPriority]::Render)
    if ($null -eq $Root) { $Root = $Window.Content }
    $width = [int][math]::Ceiling($Root.ActualWidth)
    $height = [int][math]::Ceiling($Root.ActualHeight)
    if ($width -le 0 -or $height -le 0) { throw 'render root has no size' }
    $bitmap = [System.Windows.Media.Imaging.RenderTargetBitmap]::new(
        $width, $height, 96, 96, [System.Windows.Media.PixelFormats]::Pbgra32)
    $bitmap.Render($Window)
    $stride = $width * 4
    $pixels = [byte[]]::new($stride * $height)
    $bitmap.CopyPixels($pixels, $stride, 0)

    # The accent, Fluent's semantic fills and the Darkroom cool greys are the
    # colour that is allowed to exist; every other hue on a surface is a
    # regression.
    $allowed = @($Extra)
    foreach ($key in 'SnipChromeBrush', 'SnipLineBrush', 'SnipAccentDimBrush',
        'SnipErrorBrush', 'SnipSuccessBrush', 'AccentFillColorDefaultBrush', 'AccentFillColorSecondaryBrush',
        'AccentFillColorTertiaryBrush', 'AccentTextFillColorPrimaryBrush',
        'AccentTextFillColorSecondaryBrush', 'AccentTextFillColorTertiaryBrush',
        'SystemFillColorCriticalBrush', 'SystemFillColorCautionBrush',
        'SystemFillColorSuccessBrush', 'SystemFillColorAttentionBrush') {
        $brush = $Window.TryFindResource($key)
        if ($brush -is [System.Windows.Media.SolidColorBrush]) { $allowed += $brush.Color }
    }

    $offenders = [System.Collections.ArrayList]::new()
    for ($y = 0; $y -lt $height; $y += $Step) {
        for ($x = 0; $x -lt $width; $x += $Step) {
            $index = $y * $stride + $x * 4
            $blue = [int]$pixels[$index]
            $green = [int]$pixels[$index + 1]
            $red = [int]$pixels[$index + 2]
            if ([math]::Abs($red - $green) -le $Tolerance -and
                [math]::Abs($green - $blue) -le $Tolerance -and
                [math]::Abs($red - $blue) -le $Tolerance) { continue }
            $known = $false
            foreach ($reference in $allowed) {
                if (& $family $red $green $blue $reference) { $known = $true; break }
            }
            if (-not $known) {
                [void]$offenders.Add(
                    ('({0},{1}) #{2:X2}{3:X2}{4:X2}' -f $x, $y, $red, $green, $blue))
            }
        }
    }
    $offenders
}

Describe 'Fluent theme foundation' {
    It 'applies the stock Fluent ThemeMode and reports the mode' {
        foreach ($mode in @('Dark')) {
            $window = [System.Windows.Window]::new()
            $window.ShowActivated = $false; $window.ShowInTaskbar = $false
            $window.WindowStartupLocation = 'Manual'
            $window.Left = -10000; $window.Top = -10000
            try {
                Should-Be (Initialize-SnipWindowTheme -Window $window) $mode
                $modeProperty = $window.GetType().GetProperty('ThemeMode')
                if ($null -ne $modeProperty) {
                    Should-Be "$($modeProperty.GetValue($window))" $mode
                }
                & $script:AssertSnipTheme $window $mode
            } finally { $window.Close() }
        }
    }
    It 'gives every themed window the SnipIT mark as its icon, decoded once' {
        $savedIcon = $script:SnipWindowIconSource
        $savedPng32 = $script:SnipLogoPng32
        $savedPng256 = $script:SnipLogoPng256
        $windows = [System.Collections.Generic.List[System.Windows.Window]]::new()
        try {
            $script:SnipWindowIconSource = $null
            foreach ($highContrast in @($false, $true)) {
                $window = [System.Windows.Window]::new()
                $windows.Add($window)
                [void](Initialize-SnipWindowTheme -Window $window -HighContrast $highContrast)
                Should-BeTrue ($window.Icon -is [System.Windows.Media.Imaging.BitmapSource])
                Should-BeTrue $window.Icon.IsFrozen
                Should-BeTrue ($window.Icon.PixelWidth -ge 16)
            }
            # One shared image, not a decode per window.
            Should-BeTrue ([object]::ReferenceEquals($windows[0].Icon, $windows[1].Icon))

            # A logo that will not decode leaves the default icon, does not
            # throw, and is not retried for the next window.
            $script:SnipWindowIconSource = $null
            $script:SnipLogoPng32 = 'bm90IGEgcG5n'
            $script:SnipLogoPng256 = 'bm90IGEgcG5n'
            $broken = [System.Windows.Window]::new()
            $windows.Add($broken)
            [void](Initialize-SnipWindowTheme -Window $broken)
            Should-Be $broken.Icon $null
            Should-Be $script:SnipWindowIconSource $false
            Should-Be (Get-SnipWindowIconSource) $null
        } finally {
            $script:SnipWindowIconSource = $savedIcon
            $script:SnipLogoPng32 = $savedPng32
            $script:SnipLogoPng256 = $savedPng256
            foreach ($window in $windows) { $window.Close() }
        }
    }
    It 'puts menus on the panel and keeps feedback and selection colours readable' {
        $window = & $script:NewStockFluentWindow 'Dark'
        try {
            [void](Initialize-SnipWindowTheme -Window $window)
            $hex = { param($key)
                $resource = $window.TryFindResource($key)
                $color = if ($resource -is [System.Windows.Media.SolidColorBrush]) {
                    $resource.Color } else { $resource }
                '#{0:X2}{1:X2}{2:X2}' -f $color.R, $color.G, $color.B }
            # Menus and popups leave the stock #2C2C2C for the Darkroom panel.
            foreach ($key in 'ContextMenuBackground', 'FlyoutBackground',
                    'ComboBoxDropDownBackground', 'ToolTipBackground') {
                Should-Be (& $hex $key) '#25262B'
            }
            foreach ($surface in '#1E1F23', '#25262B') {
                Should-BeTrue ((Get-SnipContrastRatio -Foreground (& $hex 'SystemFillColorCriticalBrush') -Background $surface) -ge 4.5)
                Should-BeTrue ((Get-SnipContrastRatio -Foreground (& $hex 'SystemFillColorSuccessBrush') -Background $surface) -ge 4.5)
            }
            Should-Be (& $hex 'TextControlSelectionHighlightColor') '#4FD1E8'
            Should-BeTrue ((Get-SnipContrastRatio -Foreground (& $hex 'TextOnAccentFillColorSelectedTextBrush') -Background (& $hex 'TextControlSelectionHighlightColor')) -ge 4.5)
        } finally { $window.Close() }
    }
    It 'selects text in cyan in every text control, before and after Show() rebuilds Fluent' {
        # .NET 9's Fluent styles never set SelectionBrush, so without the
        # backfill a selection is the Windows highlight blue.
        $window = & $script:NewStockFluentWindow 'Dark'
        try {
            [void](Initialize-SnipWindowTheme -Window $window)
            $panel = [System.Windows.Controls.StackPanel]::new()
            $controls = @([System.Windows.Controls.TextBox]::new(),
                [System.Windows.Controls.PasswordBox]::new(),
                [System.Windows.Controls.RichTextBox]::new())
            foreach ($control in $controls) { [void]$panel.Children.Add($control) }
            $window.Content = $panel
            $assertCyan = {
                foreach ($control in $controls) {
                    $brush = $control.SelectionBrush
                    Should-BeTrue ($brush -is [System.Windows.Media.SolidColorBrush])
                    Should-Be $brush.Color.ToString() $script:SnipAccent
                }
            }
            $panel.UpdateLayout()
            & $assertCyan
            $window.Show(); $window.UpdateLayout()
            $window.Dispatcher.Invoke([Action] {},
                [System.Windows.Threading.DispatcherPriority]::Loaded)
            & $assertCyan
        } finally { $window.Close() }
    }
    It 'backfills a cyan selection only for a text style that sets none' {
        # .NET 9's Fluent styles have no SelectionBrush setter, .NET 10's do.
        # Pin both shapes with stand-in styles rather than the host's runtime.
        $window = [System.Windows.Window]::new()
        try {
            $bare = [System.Windows.Style]::new([System.Windows.Controls.TextBox])
            $bare.Setters.Add([System.Windows.Setter]::new(
                [System.Windows.Controls.Control]::PaddingProperty, [System.Windows.Thickness]::new(4)))
            $window.Resources[[System.Windows.Controls.TextBox]] = $bare
            $withSetter = [System.Windows.Style]::new([System.Windows.Controls.PasswordBox])
            $withSetter.Setters.Add([System.Windows.Setter]::new(
                [System.Windows.Controls.PasswordBox]::SelectionBrushProperty,
                [System.Windows.Media.Brushes]::Red))
            $window.Resources[[System.Windows.Controls.PasswordBox]] =
                [System.Windows.Style]::new([System.Windows.Controls.PasswordBox], $withSetter)
            # A plain window still resolves the system theme's styles; pin the
            # third type too so only the TextBox lacks a setter.
            $rich = [System.Windows.Style]::new([System.Windows.Controls.RichTextBox])
            $rich.Setters.Add([System.Windows.Setter]::new(
                [System.Windows.Controls.Primitives.TextBoxBase]::SelectionBrushProperty,
                [System.Windows.Media.Brushes]::Red))
            $window.Resources[[System.Windows.Controls.RichTextBox]] = $rich
            $dictionary = [System.Windows.ResourceDictionary]::new()
            Should-Be (Add-SnipTextSelectionStyles -Dictionary $dictionary -Window $window) 1
            $wrapped = $dictionary[[System.Windows.Controls.TextBox]]
            Should-BeTrue ([object]::ReferenceEquals($wrapped.BasedOn, $bare))
            Should-BeTrue $wrapped.IsSealed
            $setter = @($wrapped.Setters)[0]
            Should-Be $setter.Property ([System.Windows.Controls.Primitives.TextBoxBase]::SelectionBrushProperty)
            Should-Be $setter.Value.ResourceKey 'TextControlSelectionHighlightColor'
            Should-BeFalse $dictionary.Contains([System.Windows.Controls.PasswordBox])
        } finally { $window.Close() }
    }
    It 'covers every Fluent colour key this runtime ships, or leaves it on purpose' {
        # The Darkroom tables are static, so a Fluent release that adds a
        # surface or accent key must fail here rather than ship a stock grey or
        # the Windows accent. A key the tables do not list is fine only when
        # every colour it holds is one the theme leaves alone by design: fully
        # transparent, a hue of its own (status colours, the #FF00FF system
        # placeholders), a near-black smoke or shadow wash, or a neutral wash on
        # an accent-named key -- and never a member of the Windows accent family.
        $listed = [System.Collections.Generic.HashSet[string]]::new()
        foreach ($table in $script:SnipFluentBrushTokens, $script:SnipFluentColorTokens) {
            foreach ($group in $table.Values) { foreach ($key in -split $group) { [void]$listed.Add($key) } }
        }
        foreach ($key in $script:SnipFluentGradientTokens.Keys) { [void]$listed.Add($key) }
        $accent = [System.Collections.Generic.HashSet[string]]::new()
        foreach ($property in 'AccentColorDark3', 'AccentColorDark2', 'AccentColorDark1',
                'AccentColor', 'AccentColorLight1', 'AccentColorLight2', 'AccentColorLight3') {
            $color = [System.Windows.SystemColors]::$property
            [void]$accent.Add(('#{0:X2}{1:X2}{2:X2}' -f $color.R, $color.G, $color.B))
        }
        $window = & $script:NewStockFluentWindow 'Dark'
        try {
            $fluent = $window.Resources.MergedDictionaries[0]
            Should-BeTrue ($fluent.Count -gt 500)
            $uncovered = [System.Collections.ArrayList]::new()
            foreach ($key in @($fluent.Keys)) {
                $name = [string]$key
                if ($listed.Contains($name)) { continue }
                $value = $null
                try { $value = $fluent[$key] } catch { continue }
                $colors = if ($value -is [System.Windows.Media.Color]) { @($value) }
                    elseif ($value -is [System.Windows.Media.SolidColorBrush]) { @($value.Color) }
                    elseif ($value -is [System.Windows.Media.GradientBrush]) {
                        @($value.GradientStops | ForEach-Object { $_.Color }) }
                    else { @() }
                foreach ($color in $colors) {
                    $rgb = '#{0:X2}{1:X2}{2:X2}' -f $color.R, $color.G, $color.B
                    $neutral = $color.R -eq $color.G -and $color.G -eq $color.B
                    $nearBlack = $neutral -and $color.R -lt 16 -and ($color.A -lt 255 -or $color.R -eq 0)
                    $leftAlone = $color.A -eq 0 -or -not $neutral -or $nearBlack -or $name -like '*Accent*'
                    if ($accent.Contains($rgb) -or -not $leftAlone) {
                        [void]$uncovered.Add("$name = $color")
                        break
                    }
                }
            }
            if ($uncovered.Count) {
                throw "Fluent keys the Darkroom tables do not cover: $(($uncovered | Select-Object -First 10) -join ', ')"
            }
        } finally { $window.Close() }
    }
    It 'warms the theme up front without showing a window' {
        $saved = $script:SnipThemeDictionary
        try {
            $script:SnipThemeDictionary = $null
            Initialize-SnipThemeWarmup
            Should-BeTrue ($script:SnipThemeDictionary -is [System.Windows.ResourceDictionary])
            $built = $script:SnipThemeDictionary
            Initialize-SnipThemeWarmup
            Should-BeTrue ([object]::ReferenceEquals($built, $script:SnipThemeDictionary))
        } finally { $script:SnipThemeDictionary = $saved }
    }
    It 'warms the theme in separate steps and leaves no window behind' {
        $saved = $script:SnipThemeDictionary
        try {
            $script:SnipThemeDictionary = $null
            Initialize-SnipThemeWarmup -Step Icon
            Should-BeTrue ($null -eq $script:SnipThemeDictionary)
            Initialize-SnipThemeWarmup -Step Fluent
            Should-BeTrue ($script:SnipThemeWarmupWindow -is [System.Windows.Window])
            Should-BeFalse $script:SnipThemeWarmupWindow.IsVisible
            Should-BeTrue ($null -eq $script:SnipThemeDictionary)
            Initialize-SnipThemeWarmup -Step Dictionary
            Should-BeTrue ($null -eq $script:SnipThemeWarmupWindow)
            Should-BeTrue ($script:SnipThemeDictionary -is [System.Windows.ResourceDictionary])
            # Once the dictionary exists the Fluent step builds nothing more.
            Initialize-SnipThemeWarmup -Step Fluent
            Should-BeTrue ($null -eq $script:SnipThemeWarmupWindow)
        } finally { $script:SnipThemeDictionary = $saved }
    }
    It 'merges one shared Darkroom dictionary after Fluent and writes into neither' {
        # The retired implementation rewrote ~500 keys inside Fluent's own
        # dictionaries on every window, twice. Now every window merges the same
        # frozen dictionary after Fluent's and nothing else is written.
        $windows = @(
            (& $script:NewStockFluentWindow 'Dark'), (& $script:NewStockFluentWindow 'Dark'))
        try {
            foreach ($window in $windows) {
                [void](Initialize-SnipWindowTheme -Window $window)
                Should-Be $window.Resources.Count 0
                Should-Be $window.Resources.MergedDictionaries.Count 2
            }
            # Theming the same window twice merges nothing new.
            [void](Initialize-SnipWindowTheme -Window $windows[0])
            Should-Be $windows[0].Resources.MergedDictionaries.Count 2
            $shared = $windows[0].Resources.MergedDictionaries[1]
            Should-BeTrue ([object]::ReferenceEquals($shared,
                $windows[1].Resources.MergedDictionaries[1]))
            Should-BeTrue ([object]::ReferenceEquals($shared, (Get-SnipThemeDictionary -Window $windows[0])))
            foreach ($key in @($shared.Keys)) {
                $value = $shared[$key]
                if ($value -is [System.Windows.Freezable]) {
                    if (-not $value.IsFrozen) { throw "theme value '$key' is not frozen" }
                }
            }
            # Fluent's own entry still holds the Windows accent: it was shadowed,
            # not rewritten.
            $fluent = $windows[0].Resources.MergedDictionaries[0]
            $stock = $fluent['AccentFillColorDefaultBrush']
            if ([System.Windows.SystemColors]::AccentColorLight2.ToString() -ne $script:SnipAccent) {
                Should-BeFalse ($stock.Color.ToString() -eq $script:SnipAccent)
            }
            & $script:AssertSnipTheme $windows[0] 'Dark'
        } finally { foreach ($window in $windows) { $window.Close() } }
    }
    It 'copies every listed Fluent gradient frozen, with kept stops as Fluent shows them' {
        # MenuPopupBrush's middle stop is a reference to ControlMediumColor; the
        # copy takes the colour it resolves to, so it freezes and no build of
        # the dictionary logs a gradient it had to leave out.
        $saved = $script:SnipThemeDictionary
        $window = & $script:NewStockFluentWindow 'Dark'
        $log = Join-Path ([IO.Path]::GetTempPath()) 'snipit-test-logs\snipit.log'
        $before = if (Test-Path -LiteralPath $log) { (Get-Item -LiteralPath $log).Length } else { 0 }
        try {
            $script:SnipThemeDictionary = $null
            $dictionary = Get-SnipThemeDictionary -Window $window
            foreach ($key in $script:SnipFluentGradientTokens.Keys) {
                $stock = $window.TryFindResource($key)
                if ($stock -isnot [System.Windows.Media.GradientBrush]) { continue }
                $copy = $dictionary[$key]
                if ($copy -isnot [System.Windows.Media.GradientBrush]) { throw "gradient '$key' is missing" }
                Should-BeTrue $copy.IsFrozen
                $stops = @(-split $script:SnipFluentGradientTokens[$key])
                for ($index = 0; $index -lt $stops.Count; $index++) {
                    if ($stops[$index] -eq '-') {
                        Should-Be $copy.GradientStops[$index].Color $stock.GradientStops[$index].Color
                    }
                }
            }
            $menuPopup = $dictionary['MenuPopupBrush']
            if ($null -ne $menuPopup) {
                $ink = $script:SnipDarkroomTokens['Ink']
                Should-Be $menuPopup.GradientStops[0].Color.ToString() ('#FF' + $ink.TrimStart('#'))
                Should-Be $menuPopup.GradientStops[2].Color.ToString() ('#FF' + $ink.TrimStart('#'))
            }
            $added = if (Test-Path -LiteralPath $log) {
                $stream = [IO.File]::Open($log, 'Open', 'Read', 'ReadWrite')
                try {
                    [void]$stream.Seek($before, 'Begin')
                    [IO.StreamReader]::new($stream).ReadToEnd()
                } finally { $stream.Dispose() }
            } else { '' }
            Should-BeFalse ($added -match 'theme gradient')
        } finally {
            $script:SnipThemeDictionary = $saved
            $window.Close()
        }
    }
    It 'repaints every accent cyan' {
        foreach ($mode in @('Dark')) {
            $window = [System.Windows.Window]::new()
            $window.ShowActivated = $false; $window.ShowInTaskbar = $false
            $window.WindowStartupLocation = 'Manual'
            $window.Left = -10000; $window.Top = -10000
            try {
                [void](Initialize-SnipWindowTheme -Window $window)
                # The keys the chrome actually spends the accent on: the
                # Copy & close button, checked toggles, the checkbox check, the
                # slider thumb, the ComboBox / TextBox focus border.
                foreach ($key in 'AccentFillColorDefaultBrush', 'AccentFillColorSecondaryBrush',
                        'AccentFillColorTertiaryBrush', 'AccentButtonBackground',
                        'AccentButtonBackgroundPointerOver', 'AccentButtonBackgroundPressed',
                        'CheckBoxCheckBackgroundFillChecked', 'SliderThumbBackground',
                        'ComboBoxBorderBrushFocused', 'TextControlFocusedBorderBrush',
                        'ProgressBarForeground') {
                    $brush = $window.TryFindResource($key)
                    if ($null -eq $brush) { continue }
                    Should-Be $brush.Color.ToString() $script:SnipAccent
                }
                # Text keys sit on the ground rather than on the fill, so they
                # take a lighter or darker rung -- but still one of the seven.
                foreach ($key in 'AccentTextFillColorPrimaryBrush', 'HyperlinkForeground',
                        'HyperlinkButtonForeground', 'AccentFillColorSelectedTextBackgroundBrush',
                        'SystemFillColorAttentionBrush') {
                    $brush = $window.TryFindResource($key)
                    if ($null -eq $brush) { continue }
                    Should-BeTrue ($brush.Color.ToString() -in $script:SnipAccentFamily)
                }
                # On-accent ink is the deep teal: cyan is light at every rung
                # the chrome fills with, so white ink would be unreadable on it.
                foreach ($key in 'TextOnAccentFillColorPrimaryBrush',
                        'AccentButtonForeground', 'AccentButtonForegroundPointerOver',
                        'ToggleSwitchKnobFillOn', 'CheckBoxCheckGlyphForeground') {
                    $brush = $window.TryFindResource($key)
                    if ($null -eq $brush) { continue }
                    Should-Be $brush.Color.ToString() $script:SnipOnAccent
                }
                # A checked toggle (the active rail tool, Pin) is the dim cyan
                # plate with cyan ink, not a solid accent block.
                foreach ($key in 'ToggleButtonBackgroundChecked',
                        'ToggleButtonBackgroundCheckedPointerOver') {
                    $brush = $window.TryFindResource($key)
                    if ($null -eq $brush) { continue }
                    Should-Be $brush.Color.ToString() '#FF25383F'
                }
                $checkedInk = $window.TryFindResource('ToggleButtonForegroundChecked')
                if ($null -ne $checkedInk) {
                    Should-Be $checkedInk.Color.ToString() $script:SnipAccent
                }
                # The gradient-valued focus underline carries an accent stop.
                $focus = $window.TryFindResource('TextControlBorderBrushFocused')
                if ($focus -is [System.Windows.Media.GradientBrush]) {
                    Should-BeTrue ($focus.IsFrozen)
                    Should-BeTrue (@($focus.GradientStops | Where-Object {
                        $_.Color.ToString() -eq $script:SnipAccent }).Count -ge 1)
                }
            } finally { $window.Close() }
        }
    }
    It 'leaves no dictionary entry on the Windows accent, before or after Show()' {
        foreach ($mode in @('Dark')) {
            $window = [System.Windows.Window]::new()
            $window.ShowActivated = $false; $window.ShowInTaskbar = $false
            $window.WindowStartupLocation = 'Manual'
            $window.Left = -10000; $window.Top = -10000
            try {
                [void](Initialize-SnipWindowTheme -Window $window)
                $before = @(& $script:GetSystemAccentLeftovers $window)
                if ($before.Count) {
                    throw "system accent survived the swap in ${mode}: $(($before |
                        Select-Object -First 6) -join ' ')"
                }
                # Show() rebuilds the Fluent dictionary, which holds the purple;
                # the Darkroom dictionary merged after it must still win.
                $window.Show(); $window.UpdateLayout()
                $window.Dispatcher.Invoke([Action] {},
                    [System.Windows.Threading.DispatcherPriority]::Loaded)
                $after = @(& $script:GetSystemAccentLeftovers $window)
                if ($after.Count) {
                    throw "system accent returned after Show() in ${mode}: $(($after |
                        Select-Object -First 6) -join ' ')"
                }
                & $script:AssertSnipTheme $window $mode
            } finally { $window.Close() }
        }
    }
    It 'renders a real accent button and a checked toggle in cyan' {
        foreach ($mode in @('Dark')) {
            $window = [System.Windows.Window]::new()
            $window.ShowActivated = $false; $window.ShowInTaskbar = $false
            $window.WindowStartupLocation = 'Manual'
            $window.Left = -10000; $window.Top = -10000
            $panel = [System.Windows.Controls.StackPanel]::new()
            $button = [System.Windows.Controls.Button]::new()
            $button.Content = 'Copy & close'
            $button.Width = 140; $button.Height = 34
            $toggle = [System.Windows.Controls.Primitives.ToggleButton]::new()
            $toggle.Content = 'On'
            $toggle.Width = 140; $toggle.Height = 34
            $toggle.IsChecked = $true
            $check = [System.Windows.Controls.CheckBox]::new()
            $check.Content = 'Checked'
            $check.IsChecked = $true
            [void]$panel.Children.Add($button)
            [void]$panel.Children.Add($toggle)
            [void]$panel.Children.Add($check)
            $window.Content = $panel
            $window.Width = 200; $window.Height = 160
            try {
                [void](Initialize-SnipWindowTheme -Window $window)
                $window.Show(); $window.UpdateLayout()
                $window.Dispatcher.Invoke([Action] {},
                    [System.Windows.Threading.DispatcherPriority]::Loaded)
                $accentStyle = $window.TryFindResource('AccentButtonStyle')
                if ($null -ne $accentStyle) { $button.Style = $accentStyle }
                $window.UpdateLayout()
                $window.Dispatcher.Invoke([Action] {},
                    [System.Windows.Threading.DispatcherPriority]::Render)
                if ($null -ne $accentStyle) {
                    Should-BeTrue (& $script:ContainsAccentFamilyPixel $button)
                }
                Should-BeTrue (& $script:ContainsAccentFamilyPixel $toggle)
                Should-BeTrue (& $script:ContainsAccentFamilyPixel $check)
            } finally { $window.Close() }
        }
    }
    It 'grounds the window on the Darkroom chrome, or the panel for dialogs' {
        # ThemeMode leaves Background transparent for a DWM backdrop, and the
        # Fluent ToolBarTray / StatusBar fills are translucent, so an ungrounded
        # window composites its bars over the wallpaper behind it. The ground is
        # an opaque Darkroom token, not Fluent's near-black grey.
        foreach ($pair in @(@('Chrome','#FF1E1F23'), @('Panel','#FF25262B'))) {
            $surface, $expected = $pair
            $window = [System.Windows.Window]::new()
            $window.ShowActivated = $false; $window.ShowInTaskbar = $false
            $window.WindowStartupLocation = 'Manual'
            $window.Left = -10000; $window.Top = -10000
            try {
                [void](Initialize-SnipWindowTheme -Window $window -Surface $surface)
                Should-BeTrue ($window.Background -is [System.Windows.Media.SolidColorBrush])
                Should-Be $window.Background.Color.ToString() $expected
                Should-BeTrue $window.Background.IsFrozen
                # The application ground key is always the chrome, whichever
                # surface the window itself stands on.
                $ground = $window.TryFindResource('ApplicationBackgroundBrush')
                Should-Be $ground.Color.ToString() '#FF1E1F23'
            } finally { $window.Close() }
        }
    }
    It 'lands every Fluent surface, border and text key on a Darkroom token' {
        foreach ($mode in @('Dark')) {
            $window = [System.Windows.Window]::new()
            $window.ShowActivated = $false; $window.ShowInTaskbar = $false
            $window.WindowStartupLocation = 'Manual'
            $window.Left = -10000; $window.Top = -10000
            try {
                [void](Initialize-SnipWindowTheme -Window $window)
                & $script:AssertDarkroomSurfaces $window $script:DarkroomSurfaceKeys $script:DarkroomTokens
                # Text takes the opaque ink ladder, not Fluent's white washes.
                Should-Be $window.TryFindResource('TextFillColorPrimaryBrush').Color.ToString() '#FFECECEE'
                Should-Be $window.TryFindResource('TextFillColorSecondaryBrush').Color.ToString() '#FFA6A7AE'
                Should-Be $window.TryFindResource('TextFillColorTertiaryBrush').Color.ToString() '#FF9799A2'
                Should-Be $window.TryFindResource('ControlFillColorDefaultBrush').Color.ToString() '#FF303137'
                Should-Be $window.TryFindResource('DividerStrokeColorDefaultBrush').Color.ToString() '#FF4A4C55'
            } finally { $window.Close() }
        }
    }
    It 'survives the dictionary rebuild that Show() performs' {
        # Show() reinstalls the Fluent dictionary (PR #45 / #54 hit the same
        # rebuild). It replaces that one entry in place, so the Darkroom
        # dictionary merged after it keeps winning with no second pass.
        foreach ($pair in ,@('Dark','#FF1E1F23')) {
            $mode, $expected = $pair
            $window = [System.Windows.Window]::new()
            $window.ShowActivated = $false; $window.ShowInTaskbar = $false
            $window.WindowStartupLocation = 'Manual'
            $window.Left = -10000; $window.Top = -10000
            try {
                [void](Initialize-SnipWindowTheme -Window $window)
                $window.Show(); $window.UpdateLayout()
                $window.Dispatcher.Invoke([Action] {},
                    [System.Windows.Threading.DispatcherPriority]::Loaded)
                Should-Be $window.Background.Color.ToString() $expected
                Should-Be $window.TryFindResource('ApplicationBackgroundBrush').Color.ToString() $expected
                Should-Be $window.TryFindResource('SnipMatBrush').Color.ToString() '#FF16171A'
                & $script:AssertDarkroomSurfaces $window $script:DarkroomSurfaceKeys $script:DarkroomTokens
            } finally { $window.Close() }
        }
    }
    It 'leaves a High Contrast palette exactly as Windows built it' {
        # High Contrast palettes are deliberately coloured and the user chose
        # them to be legible; flattening them to grey would be an accessibility
        # regression, so the neutral pass and the literal ground both stand down.
        Should-BeTrue (Test-SnipHighContrast -Reader { $true })
        Should-BeFalse (Test-SnipHighContrast -Reader { $false })
        Should-BeFalse (Test-SnipHighContrast -Reader { throw 'no SystemParameters' })
        $window = [System.Windows.Window]::new()
        $window.ShowActivated = $false; $window.ShowInTaskbar = $false
        $window.WindowStartupLocation = 'Manual'
        $window.Left = -10000; $window.Top = -10000
        try {
            Should-Be (Initialize-SnipWindowTheme -Window $window `
                -HighContrast $true) 'Dark'
            # Grounded by resource reference, not by a literal brush of ours.
            $local = $window.ReadLocalValue(
                [System.Windows.Controls.Control]::BackgroundProperty)
            Should-BeFalse ($local -is [System.Windows.Media.SolidColorBrush])
            Should-BeTrue ($local.GetType().Name -like '*ResourceReference*')
            # The cyan never lands either: High Contrast owns its own accent,
            # and the Snip* keys still resolve, as the matching system colours.
            $accent = $window.TryFindResource('AccentFillColorDefaultBrush')
            if ($null -ne $accent) {
                Should-BeFalse ($accent.Color.ToString() -eq $script:SnipAccent)
            }
            Should-Be $window.TryFindResource('SnipAccentBrush').Color `
                ([System.Windows.SystemColors]::HighlightColor)
            Should-Be $window.TryFindResource('SnipInkBrush').Color `
                ([System.Windows.SystemColors]::WindowTextColor)
        } finally { $window.Close() }
    }
    It 'turns the Mica backdrop off and paints the caption to match the ground' {
        # The caption bar is DWM's surface, not WPF's: ThemeMode opts every
        # window into Mica, which composites the wallpaper through the title bar
        # and puts a tinted band above the grey client area.
        foreach ($mode in @('Dark')) {
            $window = [System.Windows.Window]::new()
            $window.Title = 'chrome probe'
            $window.ShowActivated = $false; $window.ShowInTaskbar = $false
            $window.WindowStartupLocation = 'Manual'
            $window.Left = -10000; $window.Top = -10000
            try {
                [void](Initialize-SnipWindowTheme -Window $window)
                $window.Show(); $window.UpdateLayout()
                $window.Dispatcher.Invoke([Action] {},
                    [System.Windows.Threading.DispatcherPriority]::Loaded)
                $handle = [System.Windows.Interop.WindowInteropHelper]::new($window).Handle
                Should-BeFalse ($handle -eq [IntPtr]::Zero)
                if ([Environment]::OSVersion.Version.Build -lt 22000) { continue }
                # DWM answers reads for the two flag attributes; the three
                # COLORREF ones are set-only and come back E_INVALIDARG, so the
                # return value of the call is what stands for them.
                $backdrop = 0
                Should-Be ([Native]::DwmGetWindowAttribute(
                    $handle, [Native]::DWMWA_SYSTEMBACKDROP_TYPE, [ref]$backdrop, 4)) 0
                Should-Be $backdrop ([Native]::DWMSBT_NONE)
                $immersive = 0
                Should-Be ([Native]::DwmGetWindowAttribute(
                    $handle, [Native]::DWMWA_USE_IMMERSIVE_DARK_MODE, [ref]$immersive, 4)) 0
                Should-Be $immersive 1
                Should-BeTrue (Set-SnipWindowChrome -Hwnd $handle)
            } finally { $window.Close() }
        }
    }
    It 'stands the caption pass down off Windows 11 and without a handle' {
        Should-BeFalse (Set-SnipWindowChrome -Hwnd ([IntPtr]::Zero))
        Should-BeFalse (Set-SnipWindowChrome -Hwnd ([IntPtr]1) `
            -OSVersion ([version]'10.0.19045.0'))
        Should-BeFalse (Set-SnipWindowChrome -Hwnd ([IntPtr]1) `
            -OSVersion ([version]'6.1.7601.0'))
    }
    It 'opts WinForms into the system colour mode for the tray menu' {
        # The tray menu is the one surface WPF cannot reach. The opt-in is what
        # makes WinForms start in its dark mode instead of its light default;
        # the menu's own colours then come from the Darkroom colour table.
        Should-BeTrue (Enable-SnipWinFormsColorMode)
        $applicationType = 'System.Windows.Forms.Application' -as [type]
        Should-BeFalse ($null -eq $applicationType)
        $darkModeProperty = $applicationType.GetProperty('IsDarkModeEnabled')
        if ($null -ne $darkModeProperty) {
            # The default opt-in is Dark, whatever the shell says.
            Should-BeTrue ([bool]$darkModeProperty.GetValue($null))
        }
        # Explicit modes are accepted too, and the call is safely repeatable.
        Should-BeTrue (Enable-SnipWinFormsColorMode -ColorMode System)
    }
    It 'paints the tray menu from the Darkroom colour table, with no blue' {
        $context = [pscustomobject]@{
            Settings = Get-SnipDefaultSettings
            SubmitRequest = { param($mode,$delay,$source,$monitorId) }
            GetDisplayTopology = { $null }
            OpenSettings = { }
            OpenAbout = { }
            Exit = { }
            ActiveShortcut = 'Ctrl+Shift+Q'
        }
        Should-BeTrue (Enable-SnipWinFormsColorMode)
        $menu = New-SnipTrayMenu -Context $context
        try {
            # A ToolStripProfessionalRenderer subclass fed the Darkroom table:
            # the stock dark table's Windows-blue hover and border are gone.
            Should-BeTrue ($menu.Renderer -is [System.Windows.Forms.ToolStripProfessionalRenderer])
            Should-Be $menu.Renderer.ColorTable.GetType().FullName 'SnipTrayColorTable'
            $palette = Get-SnipTrayMenuPalette
            $table = $menu.Renderer.ColorTable
            $hex = { param($c) '#{0:X2}{1:X2}{2:X2}' -f $c.R, $c.G, $c.B }
            Should-Be (& $hex $table.ToolStripDropDownBackground) $palette.Surface
            Should-Be (& $hex $table.MenuItemSelected) $palette.Hover
            Should-Be (& $hex $table.MenuItemBorder) $palette.HoverBorder
            Should-Be (& $hex $table.MenuBorder) $palette.Edge
            Should-Be (& $hex $table.ToolStripDropDownBackground) '#25262B'
            Should-Be (& $hex $menu.ForeColor) '#ECECEE'
            # Cool Darkroom greys lean blue by a few levels; the stock
            # Windows-blue highlight (#2E3F56) leans by 40.
            foreach ($color in @($table.ToolStripDropDownBackground, $table.MenuItemSelected,
                    $table.MenuItemBorder, $table.MenuBorder, $table.SeparatorDark)) {
                Should-BeTrue (($color.B - $color.R) -le 12)
            }
        } finally { $menu.Dispose() }
    }
    It 'draws the tray menu rows, hover, separator, icons and shortcut in Darkroom tokens' {
        $palette = Get-SnipTrayMenuPalette
        $context = [pscustomobject]@{
            Settings = Get-SnipDefaultSettings
            SubmitRequest = { param($mode,$delay,$source,$monitorId) }
            GetDisplayTopology = { $null }
            OpenSettings = { }
            OpenAbout = { }
            Exit = { }
            ActiveShortcut = 'Ctrl+Alt+Shift+Q'
        }
        Should-BeTrue (Enable-SnipWinFormsColorMode)
        $menu = New-SnipTrayMenu -Context $context
        $bitmap = $null
        try {
            Should-Be $menu.Renderer.GetType().FullName 'SnipTrayRenderer'
            # The shortcut is its own column, the label stays clean, and the
            # accessible name still announces both.
            Should-Be $menu.Tag.Items.Smart.Text 'Smart capture'
            Should-Be $menu.Tag.Items.Smart.ShortcutKeyDisplayString 'Ctrl+Alt+Shift+Q'
            Should-Be $menu.Tag.Items.Smart.AccessibleName 'Smart capture (Ctrl+Alt+Shift+Q)'
            # A line icon on every row of the primary groups.
            foreach ($name in 'Smart','Full','Window','Display','Settings','About','Exit') {
                Should-BeFalse ($null -eq $menu.Tag.Items[$name].Image)
            }
            # 28 px rows at 100%, scaling with the system DPI.
            $probe = [System.Drawing.Graphics]::FromHwnd([IntPtr]::Zero)
            try { $scale = [math]::Max(1.0, $probe.DpiX / 96.0) } finally { $probe.Dispose() }
            Should-Be $menu.Tag.Items.Full.Height ([int][math]::Round(28 * $scale)) 1

            $menu.Tag.Items.Full.Select()
            $menu.CreateControl(); $menu.PerformLayout()
            $size = $menu.GetPreferredSize([System.Drawing.Size]::Empty)
            $menu.Size = $size
            $bitmap = [System.Drawing.Bitmap]::new($size.Width, $size.Height)
            $menu.DrawToBitmap($bitmap, [System.Drawing.Rectangle]::new(0, 0, $size.Width, $size.Height))
            $hex = { param($c) '#{0:X2}{1:X2}{2:X2}' -f $c.R, $c.G, $c.B }
            $near = {
                param($c, [string]$target, [int]$tolerance)
                $t = Get-SnipColorChannels -Color $target
                ([math]::Abs($c.R - $t.R) -le $tolerance) -and
                    ([math]::Abs($c.G - $t.G) -le $tolerance) -and
                    ([math]::Abs($c.B - $t.B) -le $tolerance)
            }
            $items = $menu.Tag.Items
            # A resting row is the panel surface; the hovered row is the raised
            # grey; the separator is the Line colour. Sampled right of the text.
            $resting = $items.Window.Bounds
            Should-Be (& $hex $bitmap.GetPixel($bitmap.Width - 16, $resting.Top + [int]($resting.Height / 2))) $palette.Surface
            $hovered = $items.Full.Bounds
            Should-Be (& $hex $bitmap.GetPixel($bitmap.Width - 16, $hovered.Top + [int]($hovered.Height / 2))) $palette.Hover
            $separator = $items.Separator1.Bounds
            Should-Be (& $hex $bitmap.GetPixel($separator.Left + 30, $separator.Top + [int]($separator.Height / 2))) $palette.Separator
            # Icons are drawn in Ink2, the shortcut text in Ink3 (anti-aliasing
            # blends the edges, so look for a pixel at full coverage).
            $smart = $items.Smart.Bounds
            $iconHits = 0; $shortcutHits = 0
            for ($y = $smart.Top; $y -lt $smart.Bottom; $y++) {
                for ($x = $smart.Left; $x -lt $smart.Left + [int](26 * $scale); $x++) {
                    if (& $near $bitmap.GetPixel($x, $y) $palette.Icon 6) { $iconHits++ }
                }
                for ($x = $bitmap.Width - [int](120 * $scale); $x -lt $bitmap.Width; $x++) {
                    if (& $near $bitmap.GetPixel($x, $y) $palette.Shortcut 6) { $shortcutHits++ }
                }
            }
            Should-BeTrue ($iconHits -gt 0)
            Should-BeTrue ($shortcutHits -gt 0)
        } finally {
            if ($null -ne $bitmap) { $bitmap.Dispose() }
            $menu.Dispose()
        }
    }
    It 'renders the Settings window without a single tinted surface pixel' {
        $assertNeutral = $script:AssertDarkroomSurfaces
        $neutralKeys = $script:DarkroomSurfaceKeys
        $darkroomTokens = $script:DarkroomTokens
        $sampleTint = $script:GetTintedSamples
        $observed = [pscustomobject]@{ Offenders = $null; Ground = $null }
        $root = Join-Path ([IO.Path]::GetTempPath()) ('snipit-mono-' + [guid]::NewGuid())
        Show-SettingsWindow -Context ([pscustomobject]@{
            Settings = Get-SnipDefaultSettings -PicturesDir $root
            SettingsPath = (Join-Path $root 'settings.json')
            RegisteredHotkey = [pscustomobject]@{ Modifiers = 0x4007; VirtualKey = 0x51 }
            Hwnd = [IntPtr]123
            RegisterHotkey = { param($hwnd,$id,$mods,$vk) $true }
            UnregisterHotkey = { param($hwnd,$id) $true }
            RegisterWindow = { param($hwnd) }
            UnregisterWindow = { param($hwnd) }
        }) -TestAction {
            param($kit)
            & $assertNeutral $kit.Window $neutralKeys $darkroomTokens
            $observed.Ground = "$($kit.Window.Background)"
            $observed.Offenders = @(& $sampleTint $kit.Window $kit.Window.Content)
            & $kit.Close 'UserCancelled'
        }.GetNewClosure() | Out-Null
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
        Should-Be $observed.Ground '#FF25262B'
        if ($observed.Offenders.Count) {
            throw "tinted pixels in Settings: $(($observed.Offenders | Select-Object -First 8) -join ' ')"
        }
    }
    It 'renders the editor chrome without a single tinted surface pixel' {
        # A greyscale capture keeps the picture out of the verdict: any hue in
        # the render is chrome, the accent, or an annotation swatch.
        $sampleTint = $script:GetTintedSamples
        $bitmap = [System.Drawing.Bitmap]::new(320, 240)
        for ($y = 0; $y -lt $bitmap.Height; $y++) {
            for ($x = 0; $x -lt $bitmap.Width; $x++) {
                $level = [int](($x * 255) / $bitmap.Width)
                $bitmap.SetPixel($x, $y,
                    [System.Drawing.Color]::FromArgb(255, $level, $level, $level))
            }
        }
        # The annotation swatches are the user's ink, not chrome (see $palette
        # in the editor): they are allowed to be as colourful as they like.
        $inks = @((Get-SnipMarkSwatches).Values | ForEach-Object {
            [System.Windows.Media.ColorConverter]::ConvertFromString($_) })
        $observed = [pscustomobject]@{ Offenders = $null; Ground = $null; Mat = $null }
        Show-PreviewWindow -Bitmap $bitmap -TestAction {
            param($kit)
            $observed.Ground = "$($kit.Win.Background)"
            $observed.Mat = "$($kit.Win.FindName('CanvasMat').Background)"
            $observed.Offenders = @(& $sampleTint $kit.Win $kit.StudioRoot $inks)
        }.GetNewClosure() | Out-Null
        $bitmap.Dispose()
        Should-Be $observed.Ground '#FF1E1F23'
        # The mat behind the capture is the Darkroom mat, a step below the chrome.
        Should-Be $observed.Mat '#FF16171A'
        if ($observed.Offenders.Count) {
            throw "tinted pixels in the editor chrome: $(($observed.Offenders | Select-Object -First 8) -join ' ')"
        }
    }
    It 'applies the one fixed theme and never reads the system mode' {
        $window = [System.Windows.Window]::new()
        $window.ShowActivated = $false; $window.ShowInTaskbar = $false
        $applied = Initialize-SnipWindowTheme -Window $window
        Should-Be $applied 'Dark'
        Should-Be (Get-Command Get-SnipSystemThemeMode -ErrorAction SilentlyContinue) $null
        $window.Close()
    }
    It 'leaves a transparent overlay window background untouched' {
        # The Smart overlay is the one chromeless surface; grounding it would
        # paint an opaque plate over the desktop snapshot it must reveal.
        $window = [System.Windows.Window]::new()
        $window.WindowStyle = 'None'
        $window.AllowsTransparency = $true
        $window.Background = [System.Windows.Media.Brushes]::Transparent
        $window.ShowActivated = $false; $window.ShowInTaskbar = $false
        $window.WindowStartupLocation = 'Manual'
        $window.Left = -10000; $window.Top = -10000

        Should-Be (Initialize-SnipWindowTheme -Window $window) 'Dark'
        Should-Be $window.Background.Color.ToString() '#00FFFFFF'
        # It still gets the Fluent dictionaries so its banner keys resolve.
        Should-BeTrue ($null -ne $window.TryFindResource('TextFillColorPrimaryBrush'))
        $window.Close()
    }
    It 'gives every utility window a real title bar and a title' {
        # Nothing is WindowStyle=None + AllowsTransparency any more, so the OS
        # owns the chrome, the caption text and the window controls.
        # GetNewClosure() captures locals only - a $script: read inside a closure
        # resolves against the closure's own dynamic module - so bind it here.
        $assertTheme = $script:AssertSnipTheme
        # Each one shows the SnipIT mark, not pwsh.exe's icon, in its caption.
        $iconSource = Get-SnipWindowIconSource
        Should-BeFalse ($null -eq $iconSource)
        $root = Join-Path ([IO.Path]::GetTempPath()) ('snipit-theme-' + [guid]::NewGuid())
        $settingsContext = [pscustomobject]@{
            Settings = Get-SnipDefaultSettings -PicturesDir $root
            SettingsPath = (Join-Path $root 'settings.json')
            RegisteredHotkey = [pscustomobject]@{ Modifiers = 0x4007; VirtualKey = 0x51 }
            Hwnd = [IntPtr]123
            RegisterHotkey = { param($hwnd,$id,$mods,$vk) $true }
            UnregisterHotkey = { param($hwnd,$id) $true }
            RegisterWindow = { param($hwnd) }
            UnregisterWindow = { param($hwnd) }
        }
        Show-SettingsWindow -Context $settingsContext -TestAction {
            param($kit)
            Should-Be $kit.Window.Title 'SnipIT Settings'
            Should-BeTrue ([object]::ReferenceEquals($kit.Window.Icon, $iconSource))
            Should-BeFalse ($kit.Window.WindowStyle -eq [System.Windows.WindowStyle]::None)
            Should-BeFalse $kit.Window.AllowsTransparency
            & $assertTheme $kit.Window 'Dark'
            & $kit.Close 'UserCancelled'
        }.GetNewClosure() | Out-Null
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue

        Show-AboutWindow -Context ([pscustomobject]@{
            RegisteredHotkey = [pscustomobject]@{ Modifiers = 0x4007; VirtualKey = 0x51 }
            RegisterWindow = { param($hwnd) }
            UnregisterWindow = { param($hwnd) }
        }) -TestAction {
            param($kit)
            Should-Be $kit.Window.Title 'About SnipIT'
            Should-BeTrue ([object]::ReferenceEquals($kit.Window.Icon, $iconSource))
            Should-BeFalse ($kit.Window.WindowStyle -eq [System.Windows.WindowStyle]::None)
            Should-BeFalse $kit.Window.AllowsTransparency
            & $assertTheme $kit.Window 'Dark'
            & $kit.Close 'UserCancelled'
        }.GetNewClosure() | Out-Null

        $widgetSettings = Get-SnipDefaultSettings
        $widgetSettings.WidgetVisible = $true
        Show-FloatingWidget -Context ([pscustomobject]@{
            Settings = $widgetSettings
            SubmitRequest = { param($mode,$delay,$source) }
            OpenSettings = { }
            AnimationsEnabled = $false
            RegisterWindow = { param($hwnd) }
            UnregisterWindow = { param($hwnd) }
        }) -TestAction {
            param($kit)
            Should-Be $kit.Window.Title 'SnipIT capture widget'
            Should-BeTrue ([object]::ReferenceEquals($kit.Window.Icon, $iconSource))
            Should-Be $kit.Window.WindowStyle ([System.Windows.WindowStyle]::ToolWindow)
            Should-BeFalse $kit.Window.AllowsTransparency
            & $assertTheme $kit.Window 'Dark'
            $kit.Window.Close()
        }.GetNewClosure() | Out-Null
    }
    It 'themes the preview window with the fixed cyan accent and ThemeMode' {
        $bitmap = [System.Drawing.Bitmap]::new(16, 16)
        # Observe into an outer holder and assert after the call.
        $observed = [pscustomobject]@{
            Accent = $null; StockAccent = $null; ThemeMode = $null; Ink = $null
            Background = $null; Title = $null; Style = $null; Retired = $null
        }
        $newStockWindow = $script:NewStockFluentWindow
        $retiredKeys = $script:RetiredThemeKeys
        Show-PreviewWindow -Bitmap $bitmap -TestAction {
            param($kit)
            $stock = & $newStockWindow -Mode 'Dark'
            try {
                $stockBrush = $stock.TryFindResource('AccentFillColorDefaultBrush')
                $observed.StockAccent = if ($null -eq $stockBrush) {
                    '<null>'
                } else { $stockBrush.Color.ToString() }
            } finally { $stock.Close() }
            $brush = $kit.Win.TryFindResource('AccentFillColorDefaultBrush')
            $observed.Accent = if ($null -eq $brush) { '<null>' } else { $brush.Color.ToString() }
            $inkBrush = $kit.Win.TryFindResource('TextOnAccentFillColorPrimaryBrush')
            $observed.Ink = if ($null -eq $inkBrush) { '<null>' } else { $inkBrush.Color.ToString() }
            $modeProperty = $kit.Win.GetType().GetProperty('ThemeMode')
            $observed.ThemeMode = if ($null -eq $modeProperty) {
                '<absent>'
            } else { "$($modeProperty.GetValue($kit.Win))" }
            $observed.Background = "$($kit.Win.Background)"
            $observed.Title = [string]$kit.Win.Title
            $observed.Style = "$($kit.Win.WindowStyle)"
            $observed.Retired = @($retiredKeys | Where-Object {
                $null -ne $kit.Win.TryFindResource($_) }) -join ','
        }.GetNewClosure() | Out-Null
        # The editor's accent is SnipIT's cyan, and -- unless this host's Windows
        # accent happens to be the same cyan -- not what stock Fluent resolves.
        Should-Be $observed.Accent $script:SnipAccent
        if ($observed.StockAccent -ne $script:SnipAccent) {
            Should-BeFalse ($observed.Accent -eq $observed.StockAccent)
        }
        Should-Be $observed.Ink '#FF0B2A30'
        Should-BeTrue ($observed.ThemeMode -in @('Light','Dark','<absent>'))
        # Never left ungrounded: ThemeMode leaves Background transparent.
        Should-BeTrue (-not [string]::IsNullOrWhiteSpace($observed.Background))
        Should-BeTrue ($observed.Title -like 'SnipIT Preview*')
        Should-BeFalse ($observed.Style -eq 'None')
        Should-Be $observed.Retired ''
    }
}

Describe 'Settings persistence and diagnostics' {
    $root = Join-Path ([IO.Path]::GetTempPath()) ('snipit-settings-' + [guid]::NewGuid())
    $settingsPath = Join-Path $root 'settings.json'
    $diagPath = Join-Path $root 'logs\snipit.log'
    $pictures = Join-Path $root 'Pictures'
    New-Item -ItemType Directory -Force -Path $root, $pictures | Out-Null

    It 'resolves the settings path below the supplied LocalAppData root' {
        Should-Be (Get-SnipSettingsPath -LocalAppData $root) (Join-Path $root 'SnipIT\settings.json')
    }

    It 'recovers defaults from malformed JSON' {
        Set-Content -LiteralPath $settingsPath -Value '{bad'
        $result = Read-SnipSettings -Path $settingsPath -PicturesDir $pictures
        Should-Be $result.Hotkey.VirtualKey 0x51
        Should-Be $result.Hotkey.Modifiers 0x4007
        Should-BeFalse $result.WidgetVisible
    }

    It 'recovers defaults from a settings file that is just null' {
        foreach ($json in 'null', '[]', '42') {
            Set-Content -LiteralPath $settingsPath -Value $json
            $result = Read-SnipSettings -Path $settingsPath -PicturesDir $pictures
            $defaults = Get-SnipDefaultSettings -PicturesDir $pictures
            Should-Be $result.Hotkey.VirtualKey $defaults.Hotkey.VirtualKey
            Should-Be $result.SaveFolder $defaults.SaveFolder
            Should-BeFalse $result.WidgetVisible
        }
    }

    It 'normalizes every invalid loaded property against defaults' {
        @{
            Version = 'old'
            Hotkey = @{ Modifiers = 0; VirtualKey = 0x1B }
            SaveFolder = ''
            SaveFormat = 'Gif'
            LaunchAtSignIn = 'yes'
            WidgetVisible = $null
        } | ConvertTo-Json | Set-Content -LiteralPath $settingsPath

        $result = Read-SnipSettings -Path $settingsPath -PicturesDir $pictures
        $defaults = Get-SnipDefaultSettings -PicturesDir $pictures
        Should-Be $result.Version $defaults.Version
        Should-Be $result.Hotkey.Modifiers $defaults.Hotkey.Modifiers
        Should-Be $result.Hotkey.VirtualKey $defaults.Hotkey.VirtualKey
        Should-Be $result.SaveFolder $defaults.SaveFolder
        Should-Be $result.SaveFormat $defaults.SaveFormat
        Should-Be $result.LaunchAtSignIn $defaults.LaunchAtSignIn
        Should-Be $result.WidgetVisible $defaults.WidgetVisible
    }

    It 'persists settings through a sibling temporary file' {
        $settings = Get-SnipDefaultSettings -PicturesDir $pictures
        $settings.SaveFolder = Join-Path $pictures 'Custom'
        $settings.LaunchAtSignIn = $false
        Save-SnipSettings -Settings $settings -Path $settingsPath

        $loaded = Read-SnipSettings -Path $settingsPath -PicturesDir $pictures
        Should-Be $loaded.SaveFolder $settings.SaveFolder
        Should-BeFalse $loaded.LaunchAtSignIn
        Should-Be @(Get-ChildItem -LiteralPath $root -Filter '*.tmp').Count 0
    }

    It 'leaves the file untouched when a save would rewrite identical content' {
        # The bootstrap calls Save-SnipSettings on every launch straight after
        # Read-SnipSettings. Rewriting an identical file only bumps the mtime.
        $idempotentPath = Join-Path $root 'idempotent.json'
        $settings = Get-SnipDefaultSettings -PicturesDir $pictures
        Save-SnipSettings -Settings $settings -Path $idempotentPath
        $firstWrite = (Get-Item -LiteralPath $idempotentPath).LastWriteTimeUtc
        $firstBytes = [IO.File]::ReadAllBytes($idempotentPath)

        # Round-trip through Read-SnipSettings exactly like startup does.
        Start-Sleep -Milliseconds 40
        $reloaded = Read-SnipSettings -Path $idempotentPath -PicturesDir $pictures
        Save-SnipSettings -Settings $reloaded -Path $idempotentPath
        Should-Be (Get-Item -LiteralPath $idempotentPath).LastWriteTimeUtc $firstWrite
        Should-Be ([Convert]::ToBase64String([IO.File]::ReadAllBytes($idempotentPath))) `
            ([Convert]::ToBase64String($firstBytes))

        # A real change still goes through the temp-file + move write path.
        Start-Sleep -Milliseconds 40
        $reloaded.SaveFormat = 'Bmp'
        Save-SnipSettings -Settings $reloaded -Path $idempotentPath
        $changedWrite = (Get-Item -LiteralPath $idempotentPath).LastWriteTimeUtc
        Should-BeTrue ($changedWrite -gt $firstWrite)
        Should-Be (Read-SnipSettings -Path $idempotentPath -PicturesDir $pictures).SaveFormat 'Bmp'
        Should-Be @(Get-ChildItem -LiteralPath $root -Force -Filter '*.tmp').Count 0
    }

    It 'writes the first time even though the file does not exist yet' {
        $freshPath = Join-Path $root 'nested\fresh.json'
        Should-BeFalse (Test-Path -LiteralPath $freshPath)
        Save-SnipSettings -Settings (Get-SnipDefaultSettings -PicturesDir $pictures) -Path $freshPath
        Should-BeTrue (Test-Path -LiteralPath $freshPath -PathType Leaf)
    }

    It 'appends diagnostics to the durable log' {
        Write-SnipDiag -Message 'settings test diagnostic' -Path $diagPath
        Should-BeTrue (Test-Path -LiteralPath $diagPath)
        Should-BeTrue ((Get-Content -Raw -LiteralPath $diagPath).Contains('settings test diagnostic'))
    }

    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Hotkey registration and replacement' {
    $root = Join-Path ([IO.Path]::GetTempPath()) ('snipit-hotkey-' + [guid]::NewGuid())
    $settingsPath = Join-Path $root 'settings.json'
    $pictures = Join-Path $root 'Pictures'
    New-Item -ItemType Directory -Force -Path $root, $pictures | Out-Null

    It 'registers only hotkey ID 1 with the requested binding' {
        $calls = [System.Collections.ArrayList]::new()
        $register = {
            param($hwnd, $id, $mods, $vk)
            [void]$calls.Add([pscustomobject]@{ Id = $id; Modifiers = $mods; VirtualKey = $vk })
            $true
        }
        $binding = [pscustomobject]@{ Modifiers = 0x4007; VirtualKey = 0x51 }
        $result = Register-SnipHotkeyBinding -Hwnd ([IntPtr]::Zero) -Binding $binding -Register $register
        Should-BeTrue $result.Success
        Should-Be $calls.Count 1
        Should-Be $calls[0].Id 1
        Should-Be $calls[0].Modifiers 0x4007
        Should-Be $calls[0].VirtualKey 0x51
    }

    It 'persists a successful replacement only after registration' {
        Remove-Item -LiteralPath $settingsPath -Force -ErrorAction SilentlyContinue
        $context = [pscustomobject]@{
            Settings = Get-SnipDefaultSettings -PicturesDir $pictures
            SettingsPath = $settingsPath
            RegisteredHotkey = [pscustomobject]@{ Modifiers = 0x4007; VirtualKey = 0x51 }
        }
        $calls = [System.Collections.ArrayList]::new()
        $register = {
            param($hwnd, $id, $mods, $vk)
            Should-BeFalse (Test-Path -LiteralPath $settingsPath)
            [void]$calls.Add($vk)
            $true
        }
        $result = Set-SnipHotkeyBinding -Context $context -Candidate @{ Modifiers = 0x4007; VirtualKey = 0x52 } -Register $register -Unregister { $true }

        Should-BeTrue $result.Success
        Should-Be $result.ActiveBinding.VirtualKey 0x52
        Should-Be $context.Settings.Hotkey.VirtualKey 0x52
        Should-Be $context.RegisteredHotkey.VirtualKey 0x52
        Should-Be (Read-SnipSettings -Path $settingsPath -PicturesDir $pictures).Hotkey.VirtualKey 0x52
    }

    It 'rolls back when persistence fails under Continue error semantics' {
        $blockedParent = Join-Path $root 'blocked-parent'
        Remove-Item -LiteralPath $blockedParent -Recurse -Force -ErrorAction SilentlyContinue
        Set-Content -LiteralPath $blockedParent -Value 'this file cannot contain settings.json'
        $blockedSettingsPath = Join-Path $blockedParent 'settings.json'
        $context = [pscustomobject]@{
            Settings = Get-SnipDefaultSettings -PicturesDir $pictures
            SettingsPath = $blockedSettingsPath
            RegisteredHotkey = [pscustomobject]@{ Modifiers = 0x4007; VirtualKey = 0x51 }
        }
        $originalSettings = $context.Settings | ConvertTo-Json -Depth 4 -Compress
        $registerCalls = [System.Collections.ArrayList]::new()
        $unregisterCalls = [System.Collections.ArrayList]::new()
        $register = { param($hwnd, $id, $mods, $vk) [void]$registerCalls.Add($vk); $true }
        $unregister = { param($hwnd, $id) [void]$unregisterCalls.Add($id); $true }
        $priorErrorActionPreference = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $operationOutput = @(Set-SnipHotkeyBinding -Context $context `
                -Candidate @{ Modifiers = 0x4007; VirtualKey = 0x54 } `
                -Register $register -Unregister $unregister 2>&1)
        } finally {
            $ErrorActionPreference = $priorErrorActionPreference
        }
        $persistenceErrors = @($operationOutput | Where-Object { $_ -is [Management.Automation.ErrorRecord] })
        $result = @($operationOutput | Where-Object { $_ -isnot [Management.Automation.ErrorRecord] })[-1]

        Should-BeFalse $result.Success
        Should-Be $result.ActiveBinding.VirtualKey 0x51
        Should-BeTrue (-not [string]::IsNullOrWhiteSpace($result.CandidateError))
        Should-Be $result.RollbackError $null
        Should-Be $registerCalls.Count 2
        Should-Be $registerCalls[0] 0x54
        Should-Be $registerCalls[1] 0x51
        Should-Be $unregisterCalls.Count 2
        Should-Be $unregisterCalls[0] 1
        Should-Be $unregisterCalls[1] 1
        Should-Be @($persistenceErrors).Count 0
        Should-Be ($context.Settings | ConvertTo-Json -Depth 4 -Compress) $originalSettings
        Should-Be $context.RegisteredHotkey.VirtualKey 0x51
        Should-BeFalse (Test-Path -LiteralPath $blockedSettingsPath)
    }

    It 'preserves an unsaved candidate when native cleanup cannot confirm it was removed' {
        $lockedSettingsPath = Join-Path $root 'locked-settings.json'
        $settings = Get-SnipDefaultSettings -PicturesDir $pictures
        Save-SnipSettings -Settings $settings -Path $lockedSettingsPath
        $originalFile = Get-Content -Raw -LiteralPath $lockedSettingsPath
        $context = [pscustomobject]@{
            Settings = $settings
            SettingsPath = $lockedSettingsPath
            RegisteredHotkey = [pscustomobject]@{ Modifiers = 0x4007; VirtualKey = 0x51 }
        }
        $state = @{ UnregisterCount = 0 }
        $unregister = {
            param($hwnd,$id)
            $state.UnregisterCount++
            return $state.UnregisterCount -eq 1
        }.GetNewClosure()
        $fileLock = [IO.File]::Open(
            $lockedSettingsPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        try {
            $result = Set-SnipHotkeyBinding -Context $context `
                -Candidate @{ Modifiers = 0x4007; VirtualKey = 0x54 } `
                -Register { param($hwnd,$id,$mods,$vk) $true } -Unregister $unregister

            Should-BeFalse $result.Success
            Should-Be $result.ActiveBinding.VirtualKey 0x54
            Should-Be $context.RegisteredHotkey.VirtualKey 0x54
            Should-Be $context.Settings.Hotkey.VirtualKey 0x51
            Should-BeTrue $result.RollbackError.Contains('may remain active')
            Should-Be $state.UnregisterCount 2
            Should-Be (Get-Content -Raw -LiteralPath $lockedSettingsPath) $originalFile
            Should-Be @(Get-ChildItem -LiteralPath $root -Filter '*.tmp').Count 0
        } finally {
            $fileLock.Dispose()
        }
    }

    It 'unregisters a preserved possibly-active candidate before a later replacement' {
        $followupSettingsPath = Join-Path $root 'followup-settings.json'
        $settings = Get-SnipDefaultSettings -PicturesDir $pictures
        Save-SnipSettings -Settings $settings -Path $followupSettingsPath
        $context = [pscustomobject]@{
            Settings = $settings
            SettingsPath = $followupSettingsPath
            RegisteredHotkey = [pscustomobject]@{ Modifiers = 0x4007; VirtualKey = 0x54 }
        }
        $events = [System.Collections.ArrayList]::new()
        $unregister = {
            param($hwnd,$id)
            [void]$events.Add("Unregister:$id")
            $true
        }.GetNewClosure()
        $register = {
            param($hwnd,$id,$mods,$vk)
            [void]$events.Add("Register:$vk")
            $true
        }.GetNewClosure()

        $result = Set-SnipHotkeyBinding -Context $context `
            -Candidate @{ Modifiers = 0x4007; VirtualKey = 0x55 } `
            -Register $register -Unregister $unregister

        Should-BeTrue $result.Success
        Should-Be ($events -join ',') 'Unregister:1,Register:85'
        Should-Be $context.RegisteredHotkey.VirtualKey 0x55
        Should-Be $context.Settings.Hotkey.VirtualKey 0x55
        Should-Be (Read-SnipSettings -Path $followupSettingsPath -PicturesDir $pictures).Hotkey.VirtualKey 0x55
    }

    It 'restores the previous binding when the candidate is rejected' {
        Remove-Item -LiteralPath $settingsPath -Force -ErrorAction SilentlyContinue
        $context = [pscustomobject]@{
            Settings = Get-SnipDefaultSettings -PicturesDir $pictures
            SettingsPath = $settingsPath
            RegisteredHotkey = [pscustomobject]@{ Modifiers = 0x4007; VirtualKey = 0x51 }
        }
        $calls = [System.Collections.ArrayList]::new()
        $register = { param($hwnd, $id, $mods, $vk) [void]$calls.Add($vk); $vk -ne 0x53 }
        $result = Set-SnipHotkeyBinding -Context $context -Candidate @{ Modifiers = 0x4007; VirtualKey = 0x53 } -Register $register -Unregister { $true }

        Should-BeFalse $result.Success
        Should-Be $calls.Count 2
        Should-Be $calls[0] 0x53
        Should-Be $calls[1] 0x51
        Should-Be $result.ActiveBinding.VirtualKey 0x51
        Should-Be $context.Settings.Hotkey.VirtualKey 0x51
        Should-BeFalse (Test-Path -LiteralPath $settingsPath)
        Should-Be $result.RollbackError $null
    }

    It 'reports rollback failure without claiming an active binding' {
        Remove-Item -LiteralPath $settingsPath -Force -ErrorAction SilentlyContinue
        $context = [pscustomobject]@{
            Settings = Get-SnipDefaultSettings -PicturesDir $pictures
            SettingsPath = $settingsPath
            RegisteredHotkey = [pscustomobject]@{ Modifiers = 0x4007; VirtualKey = 0x51 }
        }
        $register = { param($hwnd, $id, $mods, $vk) $false }
        $result = Set-SnipHotkeyBinding -Context $context -Candidate @{ Modifiers = 0x4007; VirtualKey = 0x53 } -Register $register -Unregister { $true }

        Should-BeFalse $result.Success
        Should-Be $result.ActiveBinding $null
        Should-Be $context.RegisteredHotkey $null
        Should-BeTrue (-not [string]::IsNullOrWhiteSpace($result.CandidateError))
        Should-BeTrue (-not [string]::IsNullOrWhiteSpace($result.RollbackError))
        Should-Be $context.Settings.Hotkey.VirtualKey 0x51
        Should-BeFalse (Test-Path -LiteralPath $settingsPath)
    }

    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Startup shortcut synchronization' {
    $root = Join-Path ([IO.Path]::GetTempPath()) ('snipit-startup-' + [guid]::NewGuid())
    $desktop = Join-Path $root 'Desktop'
    $startup = Join-Path $root 'Startup'
    $pictures = Join-Path $root 'Pictures'
    New-Item -ItemType Directory -Force -Path $root, $desktop, $startup, $pictures | Out-Null
    $paths = Get-InstallPaths -LocalAppData $root -DesktopDir $desktop -StartupDir $startup
    New-Item -ItemType Directory -Force -Path $paths.AppDir | Out-Null
    Set-Content -LiteralPath $paths.ScriptPath -Value '# test launcher'

    It 'creates the Startup shortcut when LaunchAtSignIn is enabled' {
        $settings = Get-SnipDefaultSettings -PicturesDir $pictures
        $priorTestMode = $env:SNIPIT_TEST_MODE
        try {
            Remove-Item Env:SNIPIT_TEST_MODE -ErrorAction SilentlyContinue
            Sync-SnipStartupShortcut -Settings $settings -Paths $paths
            Should-BeTrue (Test-Path -LiteralPath $paths.StartupShortcut)
        } finally {
            $env:SNIPIT_TEST_MODE = $priorTestMode
        }
    }

    It 'removes the Startup shortcut when LaunchAtSignIn is disabled' {
        Set-Content -LiteralPath $paths.StartupShortcut -Value 'legacy shortcut'
        $settings = Get-SnipDefaultSettings -PicturesDir $pictures
        $settings.LaunchAtSignIn = $false
        $priorTestMode = $env:SNIPIT_TEST_MODE
        try {
            Remove-Item Env:SNIPIT_TEST_MODE -ErrorAction SilentlyContinue
            Sync-SnipStartupShortcut -Settings $settings -Paths $paths
            Should-BeFalse (Test-Path -LiteralPath $paths.StartupShortcut)
        } finally {
            $env:SNIPIT_TEST_MODE = $priorTestMode
        }
    }

    It 'makes no shortcut writes in SNIPIT_TEST_MODE' {
        Remove-Item -LiteralPath $paths.StartupShortcut -Force -ErrorAction SilentlyContinue
        $settings = Get-SnipDefaultSettings -PicturesDir $pictures
        Sync-SnipStartupShortcut -Settings $settings -Paths $paths
        Should-BeFalse (Test-Path -LiteralPath $paths.StartupShortcut)
    }

    It 'makes no installation writes in SNIPIT_TEST_MODE' {
        $installRoot = Join-Path $root 'guarded-install'
        $guardedPaths = Get-InstallPaths -LocalAppData $installRoot `
            -DesktopDir (Join-Path $installRoot 'Desktop') `
            -StartupDir (Join-Path $installRoot 'Startup')
        $result = Install-SnipIT -Paths $guardedPaths
        Should-BeFalse $result
        Should-BeFalse (Test-Path -LiteralPath $guardedPaths.AppDir)
        Should-BeFalse (Test-Path -LiteralPath $guardedPaths.DesktopShortcut)
        Should-BeFalse (Test-Path -LiteralPath $guardedPaths.StartupShortcut)
    }

    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Application icon (.ico container)' {
    # System.Drawing is Windows-only, so the ICO writer is exercised here
    # rather than in the portable Test-SnipIT.ps1 suite.
    $root = Join-Path ([IO.Path]::GetTempPath()) ('snipit-icon-' + [guid]::NewGuid())
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    $icoPath = Join-Path $root 'SnipIT.ico'
    $sizes = @(16, 24, 32, 48)
    New-SnipITIcon -Path $icoPath -Sizes $sizes | Out-Null
    $bytes = [IO.File]::ReadAllBytes($icoPath)

    function Get-SnipTestIcoEntry {
        param([byte[]]$Bytes, [int]$Index)
        $o = 6 + (16 * $Index)
        [pscustomobject]@{
            Width    = [int]$Bytes[$o]
            Height   = [int]$Bytes[$o + 1]
            Colors   = [int]$Bytes[$o + 2]
            Reserved = [int]$Bytes[$o + 3]
            Planes   = [int][BitConverter]::ToUInt16($Bytes, $o + 4)
            BitCount = [int][BitConverter]::ToUInt16($Bytes, $o + 6)
            Length   = [int][BitConverter]::ToUInt32($Bytes, $o + 8)
            Offset   = [int][BitConverter]::ToUInt32($Bytes, $o + 12)
        }
    }

    It 'writes an ICONDIR with five entries' {
        Should-Be ([BitConverter]::ToUInt16($bytes, 0)) 0   # idReserved
        Should-Be ([BitConverter]::ToUInt16($bytes, 2)) 1   # idType = icon
        Should-Be ([BitConverter]::ToUInt16($bytes, 4)) 5   # 16/24/32/48 + 256
    }

    It 'declares the expected sizes in ascending order, 256 encoded as 0' {
        $declared = @(0..4 | ForEach-Object { (Get-SnipTestIcoEntry -Bytes $bytes -Index $_).Width })
        Should-Be ($declared -join ',') '16,24,32,48,0'
        $declaredHeights = @(0..4 | ForEach-Object { (Get-SnipTestIcoEntry -Bytes $bytes -Index $_).Height })
        Should-Be ($declaredHeights -join ',') '16,24,32,48,0'
    }

    It 'marks every entry 32-bpp truecolor with one plane' {
        foreach ($i in 0..4) {
            $entry = Get-SnipTestIcoEntry -Bytes $bytes -Index $i
            Should-Be $entry.Planes 1
            Should-Be $entry.BitCount 32
            Should-Be $entry.Colors 0
            Should-Be $entry.Reserved 0
        }
    }

    It 'lays out running offsets that start past the directory and tile exactly' {
        $expected = 6 + (16 * 5)
        foreach ($i in 0..4) {
            $entry = Get-SnipTestIcoEntry -Bytes $bytes -Index $i
            Should-Be $entry.Offset $expected
            Should-BeTrue ($entry.Length -gt 0)
            $expected += $entry.Length
        }
        Should-Be $expected $bytes.Length
    }

    It 'stores 16/24/32/48 as BITMAPINFOHEADER DIBs with doubled height' {
        foreach ($i in 0..3) {
            $entry = Get-SnipTestIcoEntry -Bytes $bytes -Index $i
            $size = $sizes[$i]
            Should-Be ([BitConverter]::ToUInt32($bytes, $entry.Offset)) 40          # biSize
            Should-Be ([BitConverter]::ToInt32($bytes, $entry.Offset + 4)) $size    # biWidth
            Should-Be ([BitConverter]::ToInt32($bytes, $entry.Offset + 8)) ($size * 2)
            Should-Be ([BitConverter]::ToUInt16($bytes, $entry.Offset + 14)) 32     # biBitCount
            Should-Be ([BitConverter]::ToUInt32($bytes, $entry.Offset + 16)) 0      # BI_RGB
            # 40-byte header + XOR bitmap + row-padded (all-zero) AND mask.
            $maskStride = [int]([math]::Floor(($size + 31) / 32) * 4)
            Should-Be $entry.Length (40 + ($size * $size * 4) + ($maskStride * $size))
        }
    }

    It 'stores the 256 master as a PNG entry' {
        $entry = Get-SnipTestIcoEntry -Bytes $bytes -Index 4
        Should-Be $bytes[$entry.Offset] 0x89
        Should-Be $bytes[$entry.Offset + 1] 0x50   # 'P'
        Should-Be $bytes[$entry.Offset + 2] 0x4E   # 'N'
        Should-Be $bytes[$entry.Offset + 3] 0x47   # 'G'
    }

    It 'resolves a 16x16 request to the real 16 px entry, not a squashed 256' {
        $icon = New-Object System.Drawing.Icon ($icoPath, [Drawing.Size]::new(16, 16))
        try {
            Should-Be $icon.Width 16
            Should-Be $icon.Height 16
        } finally { $icon.Dispose() }
    }

    It 'resolves 24, 32, and 48 requests to their own entries' {
        foreach ($size in @(24, 32, 48)) {
            $icon = New-Object System.Drawing.Icon ($icoPath, [Drawing.Size]::new($size, $size))
            try {
                Should-Be $icon.Width $size
                Should-Be $icon.Height $size
            } finally { $icon.Dispose() }
        }
    }

    It 'renders a distinct bitmap per size (a single-entry ICO would repeat)' {
        $rendered = @{}
        foreach ($size in @(16, 32)) {
            $icon = New-Object System.Drawing.Icon ($icoPath, [Drawing.Size]::new($size, $size))
            try {
                $bmp = $icon.ToBitmap()
                try { $rendered[$size] = $bmp.GetPixel([int]($size / 2), 2).ToArgb() }
                finally { $bmp.Dispose() }
            } finally { $icon.Dispose() }
        }
        # Top-centre is inside the rounded background on both entries; the
        # assertion that matters is that each entry decoded at its own size.
        Should-Be $rendered.Count 2
    }

    It 'ConvertTo-SnipIcoBytes honours a custom size list' {
        $source = Get-SnipITLogoSource
        if ($null -ne $source.Small) { $source.Small.Dispose() }
        $master = $source.Master
        try {
            Should-Be $master.Width 256
            Should-Be $master.Height 256
            $custom = ConvertTo-SnipIcoBytes -Bitmap $master -Sizes @(32, 16)
        } finally { $master.Dispose() }
        Should-Be ([BitConverter]::ToUInt16($custom, 4)) 3
        # -Sizes is sorted, so 16 precedes 32 regardless of the input order.
        Should-Be ((Get-SnipTestIcoEntry -Bytes $custom -Index 0).Width) 16
        Should-Be ((Get-SnipTestIcoEntry -Bytes $custom -Index 1).Width) 32
        Should-Be ((Get-SnipTestIcoEntry -Bytes $custom -Index 2).Width) 0
        Should-Be ((Get-SnipTestIcoEntry -Bytes $custom -Index 0).Offset) (6 + (16 * 3))
    }

    It 'writes a sha256 sidecar and skips the rewrite when content is unchanged' {
        Should-BeTrue (Test-Path -LiteralPath "$icoPath.sha256" -PathType Leaf)
        $recorded = (Get-Content -LiteralPath "$icoPath.sha256" -Raw).Trim()
        Should-Be $recorded ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)))

        $before = (Get-Item -LiteralPath $icoPath).LastWriteTimeUtc
        Start-Sleep -Milliseconds 40
        New-SnipITIcon -Path $icoPath -Sizes $sizes | Out-Null
        Should-Be (Get-Item -LiteralPath $icoPath).LastWriteTimeUtc $before
    }

    It 'rewrites when the recorded hash no longer matches' {
        Set-Content -LiteralPath "$icoPath.sha256" -Value 'stale' -NoNewline
        $before = (Get-Item -LiteralPath $icoPath).LastWriteTimeUtc
        Start-Sleep -Milliseconds 40
        New-SnipITIcon -Path $icoPath -Sizes $sizes | Out-Null
        Should-BeTrue ((Get-Item -LiteralPath $icoPath).LastWriteTimeUtc -ne $before)
        Should-Be (Get-Content -LiteralPath "$icoPath.sha256" -Raw).Trim() `
            ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([IO.File]::ReadAllBytes($icoPath))))
    }

    It 'embeds both logo constants as decodable PNGs of the expected size' {
        foreach ($case in @(
                @{ Variant = 'Master'; Size = 256 },
                @{ Variant = 'Small';  Size = 32  })) {
            $png = Get-SnipLogoPngBytes -Variant $case.Variant
            Should-BeTrue ($null -ne $png)
            Should-BeTrue ($png.Length -gt 0)
            # PNG magic number.
            Should-Be $png[0] 0x89
            Should-Be $png[1] 0x50
            Should-Be $png[2] 0x4E
            Should-Be $png[3] 0x47
            $stream = New-Object System.IO.MemoryStream (, $png)
            try {
                $image = [System.Drawing.Image]::FromStream($stream)
                try {
                    Should-Be $image.Width $case.Size
                    Should-Be $image.Height $case.Size
                } finally { $image.Dispose() }
            } finally { $stream.Dispose() }
        }
    }

    It 'exposes the embedded master, its PNG bytes, and the small variant' {
        $source = Get-SnipITLogoSource
        try {
            Should-Be $source.Master.Width 256
            Should-Be $source.Master.Height 256
            Should-Be $source.Small.Width 32
            Should-Be $source.Small.Height 32
            Should-BeTrue ($null -ne $source.MasterPng)
        } finally {
            if ($null -ne $source.Small) { $source.Small.Dispose() }
            $source.Master.Dispose()
        }
    }

    It 'ships the 256 entry as the embedded master PNG byte-for-byte' {
        $entry = Get-SnipTestIcoEntry -Bytes $bytes -Index 4
        $embedded = Get-SnipLogoPngBytes -Variant Master
        Should-Be $entry.Length $embedded.Length
        $carried = New-Object byte[] $entry.Length
        [Array]::Copy($bytes, $entry.Offset, $carried, 0, $entry.Length)
        Should-Be ([Convert]::ToHexString($carried)) ([Convert]::ToHexString($embedded))
    }

    It 'derives 16/24/32 from the simplified variant and 48 from the master' {
        $source = Get-SnipITLogoSource
        try {
            foreach ($case in @(
                    @{ Size = 32; Bitmap = $source.Small },
                    @{ Size = 48; Bitmap = $source.Master })) {
                $expected = ConvertTo-SnipIconDibBytes -Bitmap $case.Bitmap -Size $case.Size
                $index = @(16, 24, 32, 48).IndexOf($case.Size)
                $entry = Get-SnipTestIcoEntry -Bytes $bytes -Index $index
                Should-Be $entry.Length $expected.Length
                $carried = New-Object byte[] $entry.Length
                [Array]::Copy($bytes, $entry.Offset, $carried, 0, $entry.Length)
                Should-Be ([Convert]::ToHexString($carried)) ([Convert]::ToHexString($expected))
            }
            # And the two sources really are different artwork, so the check above
            # is not passing by coincidence.
            $fromMaster = ConvertTo-SnipIconDibBytes -Bitmap $source.Master -Size 32
            $fromSmall = ConvertTo-SnipIconDibBytes -Bitmap $source.Small -Size 32
            Should-BeTrue (([Convert]::ToHexString($fromMaster)) -ne ([Convert]::ToHexString($fromSmall)))
        } finally {
            if ($null -ne $source.Small) { $source.Small.Dispose() }
            $source.Master.Dispose()
        }
    }

    It 'falls back to the procedural mark when the embedded master is unusable' {
        $priorMaster = $script:SnipLogoPng256
        try {
            $script:SnipLogoPng256 = 'bm90LWEtcG5n'   # valid base64, not a PNG
            $source = Get-SnipITLogoSource
            try {
                Should-Be $source.Master.Width 256
                Should-Be $source.Master.Height 256
                # No PNG bytes, so the writer re-encodes instead of pairing the
                # fallback bitmap with unrelated bytes.
                Should-Be $source.MasterPng $null
            } finally {
                if ($null -ne $source.Small) { $source.Small.Dispose() }
                $source.Master.Dispose()
            }
        } finally { $script:SnipLogoPng256 = $priorMaster }
    }

    It 'Get-SnipITIconPath regenerates once per process and no-ops afterwards' {
        $priorHome = $script:AppHomeDir
        $priorEnsured = $script:SnipIconEnsuredPath
        try {
            $script:AppHomeDir = $root
            $script:SnipIconEnsuredPath = $null
            Remove-Item -LiteralPath $icoPath -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath "$icoPath.sha256" -Force -ErrorAction SilentlyContinue

            $first = Get-SnipITIconPath
            Should-Be $first $icoPath
            Should-BeTrue (Test-Path -LiteralPath $icoPath -PathType Leaf)

            # Deleting the file proves the second call does no work at all.
            Remove-Item -LiteralPath $icoPath -Force
            $second = Get-SnipITIconPath
            Should-Be $second $icoPath
            Should-BeFalse (Test-Path -LiteralPath $icoPath)
        } finally {
            $script:AppHomeDir = $priorHome
            $script:SnipIconEnsuredPath = $priorEnsured
        }
    }

    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Desktop shortcut rewrite gating' {
    $root = Join-Path ([IO.Path]::GetTempPath()) ('snipit-lnk-' + [guid]::NewGuid())
    $appDir = Join-Path $root 'App'
    New-Item -ItemType Directory -Force -Path $appDir | Out-Null
    $scriptTarget = Join-Path $appDir 'SnipIT.ps1'
    Set-Content -LiteralPath $scriptTarget -Value '# test launcher'
    $altTarget = Join-Path $appDir 'Other.ps1'
    Set-Content -LiteralPath $altTarget -Value '# other launcher'
    $iconPath = Join-Path $appDir 'SnipIT.ico'
    New-SnipITIcon -Path $iconPath | Out-Null
    $lnk = Join-Path $root 'SnipIT.lnk'

    It 'creates the shortcut when it is missing' {
        Should-BeTrue (Write-SnipITShortcut -Path $lnk -AppDir $appDir `
            -ScriptTarget $scriptTarget -IconPath $iconPath)
        Should-BeTrue (Test-Path -LiteralPath $lnk -PathType Leaf)
    }

    It 'leaves an up-to-date shortcut completely untouched' {
        $before = (Get-Item -LiteralPath $lnk).LastWriteTimeUtc
        Start-Sleep -Milliseconds 40
        Should-BeFalse (Write-SnipITShortcut -Path $lnk -AppDir $appDir `
            -ScriptTarget $scriptTarget -IconPath $iconPath)
        Should-Be (Get-Item -LiteralPath $lnk).LastWriteTimeUtc $before
    }

    It 'repairs the shortcut when its arguments drifted' {
        Should-BeTrue (Write-SnipITShortcut -Path $lnk -AppDir $appDir `
            -ScriptTarget $altTarget -IconPath $iconPath)
        $shell = New-Object -ComObject WScript.Shell
        try {
            $lnkObject = $shell.CreateShortcut($lnk)
            Should-Be $lnkObject.Arguments (Get-ShortcutArguments -ScriptPath $altTarget)
            Should-Be $lnkObject.IconLocation "$iconPath,0"
            Should-Be $lnkObject.WorkingDirectory $appDir
            [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($lnkObject)
        } finally {
            [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($shell)
        }
        Should-BeFalse (Write-SnipITShortcut -Path $lnk -AppDir $appDir `
            -ScriptTarget $altTarget -IconPath $iconPath)
    }

    It 'never deletes the shortcut it is about to compare' {
        # A delete-then-recreate implementation would lose the marker below.
        $marker = (Get-Item -LiteralPath $lnk).CreationTimeUtc
        Write-SnipITShortcut -Path $lnk -AppDir $appDir `
            -ScriptTarget $altTarget -IconPath $iconPath | Out-Null
        Should-Be (Get-Item -LiteralPath $lnk).CreationTimeUtc $marker
    }

    It 'stamps the shortcut description with the icon content hash' {
        $shell = New-Object -ComObject WScript.Shell
        try {
            $lnkObject = $shell.CreateShortcut($lnk)
            Should-Be $lnkObject.Description `
                (Get-SnipShortcutDescription -IconStamp (Get-SnipIconStamp -IconPath $iconPath))
            [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($lnkObject)
        } finally {
            [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($shell)
        }
    }

    It 'rewrites the shortcut when only the icon artwork changed' {
        # Target, arguments, and the .ico path all stay put; the artwork inside
        # the .ico is what moved. Explorer caches the bitmap it already drew, so
        # this has to register as drift or the Desktop keeps the old icon.
        Should-BeFalse (Write-SnipITShortcut -Path $lnk -AppDir $appDir `
            -ScriptTarget $altTarget -IconPath $iconPath)

        $newStamp = 'B' * 64
        Set-Content -LiteralPath "$iconPath.sha256" -Value $newStamp -Encoding ascii -NoNewline
        Should-BeTrue (Write-SnipITShortcut -Path $lnk -AppDir $appDir `
            -ScriptTarget $altTarget -IconPath $iconPath)

        $shell = New-Object -ComObject WScript.Shell
        try {
            $lnkObject = $shell.CreateShortcut($lnk)
            Should-Be $lnkObject.Description (Get-SnipShortcutDescription -IconStamp $newStamp)
            Should-Be $lnkObject.IconLocation "$iconPath,0"
            [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($lnkObject)
        } finally {
            [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($shell)
        }

        # And it settles again rather than rewriting on every launch.
        Should-BeFalse (Write-SnipITShortcut -Path $lnk -AppDir $appDir `
            -ScriptTarget $altTarget -IconPath $iconPath)
    }

    It 'Get-SnipIconStamp prefers the sidecar and falls back to the file hash' {
        Set-Content -LiteralPath "$iconPath.sha256" -Value 'C0FFEE' -Encoding ascii -NoNewline
        Should-Be (Get-SnipIconStamp -IconPath $iconPath) 'C0FFEE'

        Remove-Item -LiteralPath "$iconPath.sha256" -Force
        Should-Be (Get-SnipIconStamp -IconPath $iconPath) `
            (Get-FileHash -LiteralPath $iconPath -Algorithm SHA256).Hash

        Should-Be (Get-SnipIconStamp -IconPath (Join-Path $appDir 'no-such.ico')) ''
        Should-Be (Get-SnipIconStamp -IconPath '') ''
    }

    It 'New-SnipITIcon reports whether it actually rewrote the file' {
        $probe = Join-Path $appDir 'Probe.ico'
        Remove-Item -LiteralPath $probe, "$probe.sha256" -Force -ErrorAction SilentlyContinue
        Should-BeTrue (New-SnipITIcon -Path $probe)
        Should-BeFalse (New-SnipITIcon -Path $probe)
    }

    It 'confirms an untouched shortcut from its stamp, without opening it through COM' {
        # Settle first: the test above changed the icon hash the shortcut carries.
        Write-SnipITShortcut -Path $lnk -AppDir $appDir `
            -ScriptTarget $altTarget -IconPath $iconPath | Out-Null
        Should-Be @(Get-ChildItem -LiteralPath $appDir -Filter 'shortcut-*.stamp').Count 1
        # Dynamic scoping: inside this block the shortcut code would get this
        # New-Object, so any COM use fails the test.
        function New-Object { throw 'WScript.Shell was opened for an untouched shortcut' }
        Should-BeFalse (Write-SnipITShortcut -Path $lnk -AppDir $appDir `
            -ScriptTarget $altTarget -IconPath $iconPath)
    }

    It 'checks the shortcut in full again once the .lnk changed after its stamp' {
        $shell = New-Object -ComObject WScript.Shell
        try {
            $lnkObject = $shell.CreateShortcut($lnk)
            $lnkObject.Arguments = '-NoProfile -File "C:\elsewhere.ps1"'
            $lnkObject.Save()
            [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($lnkObject)
        } finally {
            [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($shell)
        }
        Should-BeTrue (Write-SnipITShortcut -Path $lnk -AppDir $appDir `
            -ScriptTarget $altTarget -IconPath $iconPath)
        Should-BeFalse (Write-SnipITShortcut -Path $lnk -AppDir $appDir `
            -ScriptTarget $altTarget -IconPath $iconPath)
    }

    It 'renders SnipIT.ico only when what it is rendered from changed' {
        $iconHome = Join-Path $root 'IconHome'
        New-Item -ItemType Directory -Force -Path $iconHome | Out-Null
        $priorHome = $script:AppHomeDir
        $priorEnsured = $script:SnipIconEnsuredPath
        $priorChanged = $script:SnipIconContentChanged
        try {
            $script:AppHomeDir = $iconHome
            $script:SnipIconEnsuredPath = $null
            $ico = Get-SnipITIconPath
            Should-BeTrue (Test-Path -LiteralPath $ico)
            $realHash = [IO.File]::ReadAllText("$ico.sha256")
            $stamp = "$(Get-SnipITIconSourceStamp) $realHash"
            Should-Be ([IO.File]::ReadAllText("$ico.source")) $stamp

            # A render rewrites the stamp, so a stamp left untouched by the
            # next launch proves nothing was rendered.
            $old = [datetime]::new(2000, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
            [IO.File]::SetLastWriteTimeUtc("$ico.source", $old)
            $script:SnipIconEnsuredPath = $null
            [void](Get-SnipITIconPath)
            Should-Be ([IO.File]::GetLastWriteTimeUtc("$ico.source")) $old

            # Another build rewrote the .ico and its hash but not the stamp.
            [IO.File]::WriteAllText("$ico.sha256", 'BAD')
            $script:SnipIconEnsuredPath = $null
            [void](Get-SnipITIconPath)
            Should-Be ([IO.File]::ReadAllText("$ico.sha256")) $realHash
            Should-Be ([IO.File]::ReadAllText("$ico.source")) $stamp

            # New artwork or drawing code means a new fingerprint: render again.
            [IO.File]::WriteAllText("$ico.source", 'older build')
            $script:SnipIconEnsuredPath = $null
            [void](Get-SnipITIconPath)
            Should-Be ([IO.File]::ReadAllText("$ico.sha256")) $realHash
            Should-Be ([IO.File]::ReadAllText("$ico.source")) $stamp
        } finally {
            $script:AppHomeDir = $priorHome
            $script:SnipIconEnsuredPath = $priorEnsured
            $script:SnipIconContentChanged = $priorChanged
        }
    }

    It 'Update-SnipShellItem and the icon cache flush are safe to call' {
        # Both are best-effort shell notifications; the contract that matters is
        # that they never throw into the installer.
        Should-BeTrue (Update-SnipShellItem -Path $lnk)
        $priorFlush = $script:SnipShellIconCacheFlushed
        try {
            $script:SnipShellIconCacheFlushed = $false
            Should-BeTrue (Invoke-SnipShellIconCacheFlush)
            # Broadcast to every shell window, so it is sent at most once.
            Should-BeFalse (Invoke-SnipShellIconCacheFlush)
        } finally { $script:SnipShellIconCacheFlushed = $priorFlush }
    }

    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Native code compile' {
    It 'compiles every native type in memory in one pass' {
        Should-Be $script:SnipNativeLoadResult 'InMemory'
        foreach ($type in 'SnipDpiBootstrap', 'ConsoleHider', 'Native', 'SnipForegroundTracker',
            'SnipPixels', 'SnipTrayColorTable', 'SnipTrayRenderer', 'HotkeyWindow') {
            Should-BeTrue ($null -ne ($type -as [type]))
        }
        # All from the one compile.
        $assemblies = @('SnipDpiBootstrap', 'Native', 'SnipPixels', 'HotkeyWindow' |
            ForEach-Object { ($_ -as [type]).Assembly.FullName } | Select-Object -Unique)
        Should-Be $assemblies.Count 1
    }

    It 'does not compile again when the script runs again in the same process' {
        Should-Be (Import-SnipNativeAssembly) 'Present'
    }
}

Describe 'Blur kernel' {
    # The definition BoxBlur must keep: a horizontal then a vertical pass, each
    # writing the integer mean of the clamped window [i - radius, i + radius]
    # of the previous pass, on blue, green and red only.
    $referenceBlur = {
        param([byte[]]$Buffer, [int]$Width, [int]$Height, [int]$Stride, [int]$Radius)
        $passes = @(
            @{ Count = $Width; Lines = $Height; At = { param($i, $line) ($line * $Stride) + ($i * 4) } },
            @{ Count = $Height; Lines = $Width; At = { param($i, $line) ($i * $Stride) + ($line * 4) } })
        foreach ($pass in $passes) {
            $source = [byte[]]$Buffer.Clone()
            for ($line = 0; $line -lt $pass.Lines; $line++) {
                for ($i = 0; $i -lt $pass.Count; $i++) {
                    $from = [math]::Max(0, $i - $Radius); $to = [math]::Min($pass.Count - 1, $i + $Radius)
                    $sums = @(0, 0, 0)
                    for ($k = $from; $k -le $to; $k++) {
                        $offset = & $pass.At $k $line
                        for ($channel = 0; $channel -lt 3; $channel++) { $sums[$channel] += $source[$offset + $channel] }
                    }
                    $write = & $pass.At $i $line
                    for ($channel = 0; $channel -lt 3; $channel++) {
                        $Buffer[$write + $channel] = [byte][math]::Floor($sums[$channel] / ($to - $from + 1))
                    }
                }
            }
        }
    }

    It 'matches the window-mean definition at every size, radius and edge' {
        $random = [Random]::new(7)
        foreach ($shape in @(@(1, 1), @(1, 6), @(6, 1), @(5, 4), @(9, 7))) {
            foreach ($radius in 1, 2, 12) {
                $width = $shape[0]; $height = $shape[1]; $stride = ($width * 4) + 4
                $original = [byte[]]::new($stride * $height)
                $random.NextBytes($original)
                $expected = [byte[]]$original.Clone()
                & $referenceBlur $expected $width $height $stride $radius
                $actual = [byte[]]$original.Clone()
                [SnipPixels]::BoxBlur($actual, $width, $height, $stride, $radius)
                # Alpha and the stride padding are compared too: both stay as they were.
                Should-Be ([Convert]::ToHexString($actual)) ([Convert]::ToHexString($expected))
            }
        }
    }

    It 'leaves the buffer alone for a zero radius' {
        $buffer = [byte[]](1..32)
        [SnipPixels]::BoxBlur($buffer, 2, 4, 8, 0)
        Should-Be ([Convert]::ToHexString($buffer)) ([Convert]::ToHexString([byte[]](1..32)))
    }
}

Describe 'Idle warm-up' {
    # Pumps the dispatcher until everything above SystemIdle has run, which
    # includes every ApplicationIdle step the warm-up keeps re-queuing.
    $drain = {
        $frame = [System.Windows.Threading.DispatcherFrame]::new()
        [void][System.Windows.Threading.Dispatcher]::CurrentDispatcher.BeginInvoke(
            [System.Windows.Threading.DispatcherPriority]::SystemIdle,
            [Action]{ $frame.Continue = $false }.GetNewClosure())
        [System.Windows.Threading.Dispatcher]::PushFrame($frame)
    }

    It 'runs each action once, in order, after the caller returns, and survives a failing one' {
        $ran = [System.Collections.Generic.List[string]]::new()
        Start-SnipIdleWarmup -Actions @(
            { $ran.Add('first') }.GetNewClosure(),
            { throw 'warm-up failure' },
            { $ran.Add('third') }.GetNewClosure())
        # Nothing runs inside the call: the launch path is not held up.
        Should-Be $ran.Count 0
        & $drain
        Should-Be ($ran -join ',') 'first,third'
        & $drain
        Should-Be $ran.Count 2
    }

    It 'yields to queued work between actions' {
        $order = [System.Collections.Generic.List[string]]::new()
        Start-SnipIdleWarmup -Actions @(
            { $order.Add('warm-1') }.GetNewClosure(),
            { $order.Add('warm-2') }.GetNewClosure())
        # Work queued after the warm-up started, at any priority above idle,
        # still runs before the first warm-up action.
        [void][System.Windows.Threading.Dispatcher]::CurrentDispatcher.BeginInvoke(
            [System.Windows.Threading.DispatcherPriority]::Background,
            [Action]{ $order.Add('user') }.GetNewClosure())
        & $drain
        Should-Be ($order -join ',') 'user,warm-1,warm-2'
    }

    It 'starts nothing new once SnipIT is shutting down' {
        $ran = [System.Collections.Generic.List[string]]::new()
        Start-SnipIdleWarmup -Actions @(
            { $ran.Add('first'); Set-SnipShuttingDown }.GetNewClosure(),
            { $ran.Add('second') }.GetNewClosure())
        try { & $drain } finally { Set-SnipShuttingDown -Value $false }
        Should-Be ($ran -join ',') 'first'
    }

    It 'holds off while SnipIT is busy and runs once it is idle again' {
        $ran = [System.Collections.Generic.List[string]]::new()
        $busy = [pscustomobject]@{ Value = $true }
        Start-SnipIdleWarmup -Wait { $busy.Value }.GetNewClosure() `
            -RetryInterval ([timespan]::FromMilliseconds(40)) -Actions @(
                { $ran.Add('first') }.GetNewClosure(),
                { $ran.Add('second') }.GetNewClosure())
        & $drain
        Should-Be $ran.Count 0
        $busy.Value = $false
        # The retry timer has to fire before anything runs again.
        $frame = [System.Windows.Threading.DispatcherFrame]::new()
        $stop = [System.Windows.Threading.DispatcherTimer]::new()
        $stop.Interval = [timespan]::FromMilliseconds(400)
        $stop.add_Tick({ $stop.Stop(); $frame.Continue = $false }.GetNewClosure())
        $stop.Start()
        [System.Windows.Threading.Dispatcher]::PushFrame($frame)
        & $drain
        Should-Be ($ran -join ',') 'first,second'
    }

    It 'defers while the capture coordinator is not idle' {
        $saved = $script:CaptureCoordinator
        try {
            $script:CaptureCoordinator = [pscustomobject]@{ Phase = 'Selecting' }
            Should-BeTrue (Test-SnipWarmupDeferred)
            $script:CaptureCoordinator.Phase = 'Idle'
            Should-BeFalse (Test-SnipWarmupDeferred)
            $script:CaptureCoordinator = $null
            Should-BeFalse (Test-SnipWarmupDeferred)
        } finally { $script:CaptureCoordinator = $saved }
    }

    It 'registers the capture and overlay warm-up ahead of the editor and theme warm-up' {
        $text = @($script:SnipIdleWarmupActions | ForEach-Object { $_.ToString() })
        $steps = foreach ($action in $text) {
            if ($action -match 'Initialize-Snip(\w+)Warmup -Step (\w+)') { "$($Matches[1]).$($Matches[2])" }
            else { '?' }
        }
        Should-Be ($steps -join ',') ('Capture.Native,Capture.Layout,Capture.RemoteSession,' +
            'Overlay.Class,Overlay.Session,Capture.Imaging,' +
            'Theme.Icon,Theme.Fluent,Theme.Dictionary,Capture.Names')
        # A capture that already ran paid for the overlay.
        foreach ($index in 3, 4) { Should-BeTrue ($text[$index] -match 'Test-SnipCaptureHasRun') }
    }

    It 'skips the overlay warm-up once a capture has run' {
        $saved = $script:CaptureCoordinator
        try {
            $script:CaptureCoordinator = $null
            Should-BeFalse (Test-SnipCaptureHasRun)
            $script:CaptureCoordinator = [pscustomobject]@{ Phase = 'Idle'; LastResult = $null }
            Should-BeFalse (Test-SnipCaptureHasRun)
            $script:CaptureCoordinator.LastResult = [pscustomobject]@{ Result = 'UserCancelled' }
            Should-BeTrue (Test-SnipCaptureHasRun)
        } finally { $script:CaptureCoordinator = $saved }
    }

    It 'warms the native overlay in the steps asked for, in the fixed order' {
        $timings = Initialize-SnipOverlayWarmup -Step Session, Class
        Should-Be (@($timings.PSObject.Properties.Name) -join ',') 'Class,Session'
        foreach ($property in $timings.PSObject.Properties) { Should-BeTrue ($property.Value -ge 0) }
    }

    It 'runs every registered action through the idle hook without a failure' {
        $savedTheme = $script:SnipThemeDictionary
        $savedTopology = $script:SnipDisplayTopologyCache
        $log = Join-Path ([IO.Path]::GetTempPath()) 'snipit-test-logs\snipit.log'
        $before = if (Test-Path -LiteralPath $log) { (Get-Item -LiteralPath $log).Length } else { 0 }
        try {
            $script:SnipThemeDictionary = $null
            $script:SnipDisplayTopologyCache = $null
            $ran = [System.Collections.Generic.List[int]]::new()
            $index = 0
            $wrapped = foreach ($action in $script:SnipIdleWarmupActions) {
                $position = $index++
                { & $action; $ran.Add($position) }.GetNewClosure()
            }
            Start-SnipIdleWarmup -Actions $wrapped
            & $drain
            Should-Be ($ran -join ',') '0,1,2,3,4,5,6,7,8,9'
            Should-BeTrue ($script:SnipThemeDictionary -is [System.Windows.ResourceDictionary])
            Should-BeTrue $script:SnipDisplayTopologyCache.NamesResolved
            Should-BeTrue ($null -eq $script:SnipThemeWarmupWindow)
            $added = if (Test-Path -LiteralPath $log) {
                $stream = [IO.File]::Open($log, 'Open', 'Read', 'ReadWrite')
                try {
                    [void]$stream.Seek($before, 'Begin')
                    [IO.StreamReader]::new($stream).ReadToEnd()
                } finally { $stream.Dispose() }
            } else { '' }
            Should-BeFalse ($added -match 'warm-up')
        } finally {
            $script:SnipThemeDictionary = $savedTheme
            $script:SnipDisplayTopologyCache = $savedTopology
        }
    }
}

Describe 'Idle warm-up never reads the screen' {
    # A capture happens only when the user asks for one: a security or
    # data-loss-prevention tool can see an unprompted screen grab, whatever is
    # done with the copy. Warm-up steps swallow their own errors, so the stand-in
    # records the call instead of relying on the throw to surface.
    It 'runs every registered step without calling the screen-grab path' {
        $savedCoordinator = $script:CaptureCoordinator
        $savedTheme = $script:SnipThemeDictionary
        $savedTopology = $script:SnipDisplayTopologyCache
        $grabs = [System.Collections.Generic.List[string]]::new()
        $script:SnipWarmupScreenGrabs = $grabs
        try {
            # No capture has run, so the steps a capture would skip run too.
            $script:CaptureCoordinator = $null
            $script:SnipThemeDictionary = $null
            $script:SnipDisplayTopologyCache = $null
            # Scoped to this It block, so nothing outside sees the stand-in.
            function New-ScreenBitmap {
                param([int]$X, [int]$Y, [int]$Width, [int]$Height)
                $script:SnipWarmupScreenGrabs.Add("${Width}x$Height at $X,$Y")
                throw 'the idle warm-up must never grab the screen'
            }
            $ran = 0
            foreach ($action in $script:SnipIdleWarmupActions) { & $action; $ran++ }
            Should-Be $ran $script:SnipIdleWarmupActions.Count
            Should-Be ($grabs -join '; ') ''
            Should-BeTrue ($script:SnipIdleWarmupActions.Count -ge 10)
        } finally {
            Remove-Variable SnipWarmupScreenGrabs -Scope Script -ErrorAction Ignore
            $script:CaptureCoordinator = $savedCoordinator
            $script:SnipThemeDictionary = $savedTheme
            $script:SnipDisplayTopologyCache = $savedTopology
        }
    }

    It 'keeps every warm-up step free of the screen-read APIs' {
        # Also covers a step the run above cannot reach on this machine.
        foreach ($name in 'Initialize-SnipCaptureWarmup', 'Initialize-SnipOverlayWarmup', 'Initialize-SnipThemeWarmup') {
            $body = (Get-Command $name -CommandType Function).ScriptBlock.ToString()
            Should-BeFalse ($body -match 'New-ScreenBitmap|CopyFromScreen|BitBlt|GetDC|GetWindowDC|PrintWindow')
        }
        $registered = ($script:SnipIdleWarmupActions | ForEach-Object { $_.ToString() }) -join "`n"
        Should-BeFalse ($registered -match 'New-ScreenBitmap|CopyFromScreen|BitBlt|Grab')
    }

    It 'no longer offers a grab step' {
        $names = (Get-Command Initialize-SnipCaptureWarmup).Parameters['Step'].Attributes |
            Where-Object { $_ -is [System.Management.Automation.ValidateSetAttribute] } |
            ForEach-Object { $_.ValidValues }
        Should-Be ($names -join ',') 'Native,Layout,RemoteSession,Imaging,Names'
    }
}

Describe 'Diagnostics log routing under SNIPIT_TEST_MODE' {
    It 'defaults to a temp log instead of the installed app log' {
        $testLog = Join-Path ([IO.Path]::GetTempPath()) 'snipit-test-logs\snipit.log'
        Remove-Item -LiteralPath $testLog -Force -ErrorAction SilentlyContinue
        Should-BeTrue ([bool]$env:SNIPIT_TEST_MODE)

        $token = 'diag-routing-' + [guid]::NewGuid()
        Write-SnipDiag -Message $token
        Should-BeTrue (Test-Path -LiteralPath $testLog -PathType Leaf)
        Should-BeTrue ((Get-Content -LiteralPath $testLog -Raw) -like "*$token*")

        # And nothing landed in the production log path.
        $productionLog = Join-Path (Split-Path (Get-SnipSettingsPath) -Parent) 'logs\snipit.log'
        if (Test-Path -LiteralPath $productionLog -PathType Leaf) {
            Should-BeFalse ((Get-Content -LiteralPath $productionLog -Raw) -like "*$token*")
        }
        Remove-Item -LiteralPath $testLog -Force -ErrorAction SilentlyContinue
    }

    It 'still honours an explicit -Path' {
        $explicit = Join-Path ([IO.Path]::GetTempPath()) ("snipit-diag-" + [guid]::NewGuid() + '\snipit.log')
        $token = 'diag-explicit-' + [guid]::NewGuid()
        Write-SnipDiag -Message $token -Path $explicit
        Should-BeTrue ((Get-Content -LiteralPath $explicit -Raw) -like "*$token*")
        Remove-Item -LiteralPath (Split-Path $explicit -Parent) -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function New-OwnershipProbe {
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

Describe 'Screen bitmap construction ownership' {
    It 'disposes the allocated bitmap when Graphics creation fails' {
        $parameters = (Get-Command New-ScreenBitmap).Parameters
        Should-BeTrue $parameters.ContainsKey('BitmapFactory')
        Should-BeTrue $parameters.ContainsKey('GraphicsFactory')
        Should-BeTrue $parameters.ContainsKey('CopyPixels')
        $bitmap = New-OwnershipProbe -Id graphics-factory-bitmap
        $threw = $false
        $state = @{ GraphicsCalls = 0; CopyCalls = 0; ErrorMessage = $null }
        try {
            New-ScreenBitmap -X 0 -Y 0 -Width 8 -Height 8 `
                -BitmapFactory { param($width,$height,$pixelFormat) $bitmap }.GetNewClosure() `
                -GraphicsFactory {
                    param($ownedBitmap)
                    $state.GraphicsCalls++
                    throw 'graphics creation failed'
                }.GetNewClosure() `
                -CopyPixels {
                    param($graphics,$x,$y,$width,$height)
                    $state.CopyCalls++
                    throw 'copy should not run'
                }.GetNewClosure() |
                Out-Null
        } catch {
            $threw = $true
            $state.ErrorMessage = $_.Exception.Message
        }

        Should-BeTrue $threw
        Should-Be $state.GraphicsCalls 1
        Should-Be $state.CopyCalls 0
        Should-Be $state.ErrorMessage 'graphics creation failed'
        Should-Be $bitmap.DisposeCount 1
    }

    It 'disposes Graphics and the bitmap when screen copy fails' {
        $parameters = (Get-Command New-ScreenBitmap).Parameters
        Should-BeTrue $parameters.ContainsKey('BitmapFactory')
        Should-BeTrue $parameters.ContainsKey('GraphicsFactory')
        Should-BeTrue $parameters.ContainsKey('CopyPixels')
        $bitmap = New-OwnershipProbe -Id copy-failure-bitmap
        $graphics = New-OwnershipProbe -Id copy-failure-graphics
        $threw = $false
        try {
            New-ScreenBitmap -X 0 -Y 0 -Width 8 -Height 8 `
                -BitmapFactory { param($width,$height,$pixelFormat) $bitmap }.GetNewClosure() `
                -GraphicsFactory { param($ownedBitmap) $graphics }.GetNewClosure() `
                -CopyPixels { param($ownedGraphics,$x,$y,$width,$height) throw 'copy failed' } |
                Out-Null
        } catch {
            $threw = $true
        }

        Should-BeTrue $threw
        Should-Be $graphics.DisposeCount 1
        Should-Be $bitmap.DisposeCount 1
    }

    It 'returns the bitmap and disposes only Graphics after a successful copy' {
        $parameters = (Get-Command New-ScreenBitmap).Parameters
        Should-BeTrue $parameters.ContainsKey('BitmapFactory')
        Should-BeTrue $parameters.ContainsKey('GraphicsFactory')
        Should-BeTrue $parameters.ContainsKey('CopyPixels')
        $bitmap = New-OwnershipProbe -Id successful-screen-bitmap
        $graphics = New-OwnershipProbe -Id successful-screen-graphics
        $copyState = @{ Count = 0 }
        $result = New-ScreenBitmap -X -10 -Y 20 -Width 8 -Height 8 `
            -BitmapFactory { param($width,$height,$pixelFormat) $bitmap }.GetNewClosure() `
            -GraphicsFactory { param($ownedBitmap) $graphics }.GetNewClosure() `
            -CopyPixels {
                param($ownedGraphics,$x,$y,$width,$height)
                $copyState.Count++
                Should-Be $x -10
                Should-Be $y 20
                Should-Be $width 8
                Should-Be $height 8
            }.GetNewClosure()

        Should-BeTrue ([object]::ReferenceEquals($result, $bitmap))
        Should-Be $copyState.Count 1
        Should-Be $graphics.DisposeCount 1
        Should-Be $bitmap.DisposeCount 0
        $bitmap.Dispose()
    }

    It 'converts a real desktop grab to a frozen Bgra32 source with identical pixels' {
        $bounds = (Get-SnipDisplayTopology -SkipNameLookup).VirtualPhysicalBounds
        $bitmap = New-ScreenBitmap -X $bounds.X -Y $bounds.Y -Width $bounds.Width -Height $bounds.Height
        try {
            $source = Convert-BitmapToBitmapSource $bitmap
            Should-BeTrue $source.IsFrozen
            Should-Be $source.Format ([System.Windows.Media.PixelFormats]::Bgra32)
            Should-Be $source.PixelWidth $bitmap.Width
            Should-Be $source.PixelHeight $bitmap.Height
            Should-Be $source.DpiX 96
            $stride = $bitmap.Width * 4
            $converted = [byte[]]::new($stride * $bitmap.Height)
            $source.CopyPixels($converted, $stride, 0)
            $data = $bitmap.LockBits([System.Drawing.Rectangle]::new(0, 0, $bitmap.Width, $bitmap.Height),
                [System.Drawing.Imaging.ImageLockMode]::ReadOnly,
                [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
            try {
                Should-Be $data.Stride $stride
                $original = [byte[]]::new($converted.Length)
                [Runtime.InteropServices.Marshal]::Copy($data.Scan0, $original, 0, $original.Length)
            } finally { $bitmap.UnlockBits($data) }
            Should-BeTrue ([System.Linq.Enumerable]::SequenceEqual($original, $converted))
        } finally { $bitmap.Dispose() }
    }
}

Describe 'Own windows hidden for capture' {
    It 'never lets a visible SnipIT window into the grab' {
        $magenta = [System.Windows.Media.Color]::FromRgb(255, 0, 255)
        $window = [System.Windows.Window]::new()
        $window.WindowStyle = 'None'
        $window.ResizeMode = 'NoResize'
        $window.ShowActivated = $false
        $window.ShowInTaskbar = $false
        $window.Topmost = $true
        $window.Left = 240; $window.Top = 240; $window.Width = 160; $window.Height = 80
        $window.Background = [System.Windows.Media.SolidColorBrush]::new($magenta)
        $hwnd = [IntPtr]::Zero
        $countMagenta = {
            param($rect)
            $bitmap = New-ScreenBitmap -X $rect.Left -Y $rect.Top `
                -Width ($rect.Right - $rect.Left) -Height ($rect.Bottom - $rect.Top)
            try {
                $count = 0
                for ($y = 2; $y -lt $bitmap.Height; $y += 6) {
                    for ($x = 2; $x -lt $bitmap.Width; $x += 6) {
                        $pixel = $bitmap.GetPixel($x, $y)
                        if ($pixel.R -eq 255 -and $pixel.G -eq 0 -and $pixel.B -eq 255) { $count++ }
                    }
                }
                $count
            } finally { $bitmap.Dispose() }
        }
        $waitUntilShown = {
            param($rect)
            for ($attempt = 0; $attempt -lt 40; $attempt++) {
                [System.Windows.Forms.Application]::DoEvents()
                [void][SnipCaptureNative]::DwmFlush()
                if ((& $countMagenta $rect) -gt 0) { return $true }
            }
            $false
        }
        try {
            Initialize-SnipCaptureNative
            $window.Show()
            $hwnd = [System.Windows.Interop.WindowInteropHelper]::new($window).Handle
            Register-SelfWindowHandle -Hwnd $hwnd
            $rect = [Native+RECT]::new()
            Should-BeTrue ([Native]::GetWindowRect($hwnd, [ref]$rect))
            for ($trial = 0; $trial -lt 8; $trial++) {
                # Control: the window really is on screen before each hide.
                Should-BeTrue (& $waitUntilShown $rect)
                $hidden = Hide-OwnSnipITWindowsForCapture
                try {
                    Should-BeTrue ($hidden.Contains($hwnd))
                    Should-Be (& $countMagenta $rect) 0
                } finally {
                    Show-OwnSnipITWindowsForCapture -Hidden $hidden
                }
            }
        } finally {
            if ($hwnd -ne [IntPtr]::Zero) { Unregister-SelfWindowHandle -Hwnd $hwnd }
            $window.Close()
        }
    }

    It 'waits for two composed frames in a remote session and one locally' {
        $window = [System.Windows.Window]::new()
        $window.WindowStyle = 'None'
        $window.ShowActivated = $false
        $window.ShowInTaskbar = $false
        $window.Left = 240; $window.Top = 240; $window.Width = 40; $window.Height = 40
        $hwnd = [IntPtr]::Zero
        try {
            $window.Show()
            $hwnd = [System.Windows.Interop.WindowInteropHelper]::new($window).Handle
            Register-SelfWindowHandle -Hwnd $hwnd
            foreach ($case in @(@($true, 2), @($false, 1))) {
                $state = @{ Flushes = 0; Remote = $case[0] }
                $hidden = Hide-OwnSnipITWindowsForCapture -IsRemote { $state.Remote }.GetNewClosure() `
                    -Flush { $state.Flushes++; 0 }.GetNewClosure()
                try {
                    Should-BeTrue ($hidden.Contains($hwnd))
                    Should-Be $state.Flushes $case[1]
                } finally {
                    Show-OwnSnipITWindowsForCapture -Hidden $hidden
                }
            }
        } finally {
            if ($hwnd -ne [IntPtr]::Zero) { Unregister-SelfWindowHandle -Hwnd $hwnd }
            $window.Close()
        }
    }
}

function New-SnipOverlayTestFixture {
    param([object[]]$MonitorDescriptors = @(
        [pscustomobject][ordered]@{
            Id = 'left-125'; X = -1600; Y = 0; Width = 1600; Height = 900
            DpiX = 120; DpiY = 120; IsPrimary = $false
        },
        [pscustomobject][ordered]@{
            Id = 'primary-100'; X = 0; Y = 0; Width = 1920; Height = 1080
            DpiX = 96; DpiY = 96; IsPrimary = $true
        }
    ))

    $snapshot = New-OwnershipProbe -Id overlay-snapshot
    $state = @{
        MonitorDescriptors = $MonitorDescriptors
        Snapshot = $snapshot
        HideCount = 0
        RestoreCount = 0
        SnapshotCount = 0
        RegisterHandles = [System.Collections.ArrayList]::new()
        UnregisterHandles = [System.Collections.ArrayList]::new()
        CursorX = -500
        CursorY = 100
        CursorCount = 0
        WindowSnapshotCount = 0
        OwnHandlesSeen = $null
        HoverWidth = 400
        OwnRegistryHandles = @()
        OwnRegistryReads = 0
        PositionCalls = 0
        # The hover targets, front to back, as the window snapshot reports
        # them. $null means the one default window from HoverWidth.
        WindowEntries = $null
        # Watchdog seams. Zero means "something other than an overlay owns the
        # foreground", which is half of what the watchdog needs; the other half
        # is an idle LastInputUtc, which the session starts at "now" so the
        # default 20 s timeout never trips in the other tests.
        ForegroundHwnd = [IntPtr]::Zero
        Diagnostics = [System.Collections.ArrayList]::new()
    }
    $services = [pscustomobject][ordered]@{
        GetMonitorDescriptors = {
            @($state.MonitorDescriptors)
        }.GetNewClosure()
        GetVirtualBounds = {
            [pscustomobject][ordered]@{ X=-1600; Y=0; Width=3520; Height=1080 }
        }
        HideWindows = {
            $state.HideCount++
            @('utility-window')
        }.GetNewClosure()
        RestoreWindows = {
            param($hidden)
            $state.RestoreCount++
            Should-Be @($hidden)[0] 'utility-window'
        }.GetNewClosure()
        CaptureSnapshot = {
            param($bounds)
            $state.SnapshotCount++
            Should-Be $bounds.X -1600
            Should-Be $bounds.Width 3520
            $state.Snapshot
        }.GetNewClosure()
        GetCursorPosition = {
            $state.CursorCount++
            [pscustomobject][ordered]@{ X=$state.CursorX; Y=$state.CursorY }
        }.GetNewClosure()
        GetWindowSnapshot = {
            param($ownHandles)
            $state.WindowSnapshotCount++
            $state.OwnHandlesSeen = @($ownHandles)
            if ($null -ne $state.WindowEntries) { return @($state.WindowEntries) }
            [pscustomobject][ordered]@{
                Hwnd=[IntPtr]4242; X=-200; Y=40; Width=$state.HoverWidth; Height=300
            }
        }.GetNewClosure()
        GetOwnWindowHandles = {
            $state.OwnRegistryReads++
            @($state.OwnRegistryHandles)
        }.GetNewClosure()
        GetForegroundWindow = {
            [IntPtr]$state.ForegroundHwnd
        }.GetNewClosure()
        WriteDiagnostic = {
            param($message)
            [void]$state.Diagnostics.Add([string]$message)
        }.GetNewClosure()
        PositionWindow = {
            param($hwnd,$layout)
            $state.PositionCalls++
            $true
        }.GetNewClosure()
        RegisterWindow = {
            param($hwnd)
            [void]$state.RegisterHandles.Add([Int64]$hwnd)
        }.GetNewClosure()
        UnregisterWindow = {
            param($hwnd)
            [void]$state.UnregisterHandles.Add([Int64]$hwnd)
        }.GetNewClosure()
        HighContrast = $false
        # Pinned so the suite behaves the same in a console session and over
        # RDP or Citrix; the remote-mode tests flip it.
        RemoteSession = $false
    }

    [pscustomobject][ordered]@{
        State = $state
        Services = $services
    }
}

Describe 'Display topology cache' {
    It 'describes the same monitors as Screen.AllScreens' {
        $descriptors = @(Get-SnipMonitorDescriptors -SkipNameLookup)
        $screens = @([System.Windows.Forms.Screen]::AllScreens)
        Should-Be $descriptors.Count $screens.Count
        foreach ($screen in $screens) {
            $match = @($descriptors | Where-Object { $_.Id -ceq $screen.DeviceName })
            Should-Be $match.Count 1
            Should-Be "$($match[0].X),$($match[0].Y),$($match[0].Width),$($match[0].Height)" `
                "$($screen.Bounds.X),$($screen.Bounds.Y),$($screen.Bounds.Width),$($screen.Bounds.Height)"
            $work = $screen.WorkingArea
            Should-Be "$($match[0].WorkX),$($match[0].WorkY),$($match[0].WorkWidth),$($match[0].WorkHeight)" `
                "$($work.X),$($work.Y),$($work.Width),$($work.Height)"
            Should-Be $match[0].IsPrimary $screen.Primary
        }
    }

    It 'reuses one topology until the live layout differs from the cached one' {
        $script:SnipDisplayTopologyCache = $null
        $first = Get-SnipDisplayTopology -SkipNameLookup
        $second = Get-SnipDisplayTopology -SkipNameLookup
        Should-BeTrue ([object]::ReferenceEquals($first, $second))
        $fresh = New-SnipDisplayTopology -MonitorDescriptors @(Get-SnipMonitorDescriptors -SkipNameLookup)
        Should-Be $first.Fingerprint $fresh.Fingerprint

        # A cache recorded under any other layout is never served.
        $script:SnipDisplayTopologyCache.Key = 'a layout that is gone'
        $rebuilt = Get-SnipDisplayTopology -SkipNameLookup
        Should-BeFalse ([object]::ReferenceEquals($first, $rebuilt))
        Should-Be $rebuilt.Fingerprint $first.Fingerprint
    }

    It 'adds monitor names on the first call that asks for them, and only then' {
        $script:SnipDisplayTopologyCache = $null
        $capture = Get-SnipDisplayTopology -SkipNameLookup
        Should-BeFalse $script:SnipDisplayTopologyCache.NamesResolved
        $named = Get-SnipDisplayTopology
        Should-BeTrue $script:SnipDisplayTopologyCache.NamesResolved
        Should-BeFalse ([object]::ReferenceEquals($capture, $named))
        Should-BeTrue ([object]::ReferenceEquals($named, (Get-SnipDisplayTopology)))
        Should-BeTrue ([object]::ReferenceEquals($named, (Get-SnipDisplayTopology -SkipNameLookup)))
    }

    It 'never queries WMI for monitor names on the capture path' {
        $saved = $script:SnipMonitorNameCache
        $script:SnipDisplayTopologyCache = $null
        $script:SnipMonitorNameCache = $null
        try {
            function global:Get-CimInstance { throw 'WMI must not run on the capture path' }
            $topology = Get-SnipDisplayTopology -SkipNameLookup
            Should-BeTrue (@($topology.Descriptors).Count -ge 1)
            Should-BeTrue ($null -eq $script:SnipMonitorNameCache)
        } finally {
            Remove-Item Function:\global:Get-CimInstance -ErrorAction SilentlyContinue
            $script:SnipMonitorNameCache = $saved
            $script:SnipDisplayTopologyCache = $null
        }
    }

    It 'survives an empty monitor enumeration without caching the stand-in' {
        $saved = $script:SnipDisplayTopologyCache
        try {
            $script:SnipDisplayTopologyCache = $null
            $standIn = Get-SnipDisplayTopology -SkipNameLookup -EnumerateMonitors { @() }
            Should-BeTrue ($null -eq $script:SnipDisplayTopologyCache)
            $primary = [System.Windows.Forms.Screen]::PrimaryScreen
            Should-Be @($standIn.Descriptors).Count 1
            $only = @($standIn.Descriptors)[0]
            Should-Be $only.Id $primary.DeviceName
            Should-BeTrue $only.IsPrimary
            Should-Be "$($only.X),$($only.Y),$($only.Width),$($only.Height)" `
                "$($primary.Bounds.X),$($primary.Bounds.Y),$($primary.Bounds.Width),$($primary.Bounds.Height)"
            Should-Be $only.WorkHeight $primary.WorkingArea.Height
            Should-Be $standIn.VirtualPhysicalBounds.Width $primary.Bounds.Width

            # With a good topology cached, an empty enumeration reuses it as is.
            $good = Get-SnipDisplayTopology -SkipNameLookup
            $cacheEntry = $script:SnipDisplayTopologyCache
            $reused = Get-SnipDisplayTopology -SkipNameLookup -EnumerateMonitors { @() }
            Should-BeTrue ([object]::ReferenceEquals($reused, $good))
            Should-BeTrue ([object]::ReferenceEquals($script:SnipDisplayTopologyCache, $cacheEntry))
        } finally {
            $script:SnipDisplayTopologyCache = $saved
        }
    }

    It 'warms the capture path without throwing and leaves a named topology cached' {
        $script:SnipDisplayTopologyCache = $null
        $timings = Initialize-SnipCaptureWarmup
        Should-Be (@($timings.PSObject.Properties.Name) -join ',') 'Native,Layout,RemoteSession,Imaging,Names'
        foreach ($property in $timings.PSObject.Properties) { Should-BeTrue ($property.Value -ge 0) }
        Should-BeTrue $script:SnipDisplayTopologyCache.NamesResolved
        $cached = $script:SnipDisplayTopologyCache.Topology
        Should-BeTrue ([object]::ReferenceEquals($cached, (Get-SnipDisplayTopology -SkipNameLookup)))
    }

    It 'runs only the warm-up steps asked for, in the fixed order' {
        $script:SnipDisplayTopologyCache = $null
        $timings = Initialize-SnipCaptureWarmup -Step Layout, Native
        Should-Be (@($timings.PSObject.Properties.Name) -join ',') 'Native,Layout'
        # Layout never waits on WMI: the names come with the Names step.
        Should-BeFalse $script:SnipDisplayTopologyCache.NamesResolved
        [void](Initialize-SnipCaptureWarmup -Step Names)
        Should-BeTrue $script:SnipDisplayTopologyCache.NamesResolved
    }

    It 'resolves the Smart capture topology from the cache with one read' {
        $script:SnipDisplayTopologyCache = $null
        $cached = Get-SnipDisplayTopology -SkipNameLookup
        $state = @{ OverlayTopology = $null }
        $services = New-SnipRuntimeCaptureServices `
            -SmartOverlay {
                param($ready,$coordinator,$request,$transactionTopology)
                $state.OverlayTopology = $transactionTopology
                $null
            }.GetNewClosure()
        $request = New-SnipCaptureRequest -Mode Smart -Source CachedTopology
        $coordinator = New-SnipCaptureCoordinator -Services $services
        $coordinator.ActiveRequest = $request
        $coordinator.Phase = 'CaptureStarting'
        $result = & $services.SmartCapture $coordinator $request
        Should-Be $result.Result 'UserCancelled'
        Should-BeTrue ([object]::ReferenceEquals($state.OverlayTopology, $cached))
    }
}

# A snapshot of the fixture's virtual screen in one flat colour, for tests that
# read what the overlay would paint.
function New-SnipOverlayTestSnapshot {
    param([System.Drawing.Color]$Color = [System.Drawing.Color]::FromArgb(255, 200, 100, 50))

    $snapshot = [System.Drawing.Bitmap]::new(3520, 1080,
        [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $paint = [System.Drawing.Graphics]::FromImage($snapshot)
    try { $paint.Clear($Color) } finally { $paint.Dispose() }
    $snapshot
}

function Get-SnipOverlayTestWindow {
    param($Kit, [string]$Id)
    @($Kit.Session.Windows | Where-Object { $_.Id -eq $Id })[0]
}

function Get-SnipTestRgb {
    param([System.Drawing.Bitmap]$Bitmap, [int]$X, [int]$Y)
    $pixel = $Bitmap.GetPixel($X, $Y)
    @([int]$pixel.R, [int]$pixel.G, [int]$pixel.B)
}

function Should-BeRgb {
    param([int[]]$Actual, [int[]]$Expected, [int]$Tol = 0)
    for ($channel = 0; $channel -lt 3; $channel++) {
        if ([math]::Abs($Actual[$channel] - $Expected[$channel]) -gt $Tol) {
            throw "Expected RGB ($($Expected -join ',')) +/-$Tol but got ($($Actual -join ','))"
        }
    }
}

function Test-SnipRectanglesOverlap {
    param($A, $B)
    $width = [math]::Min($A.X + $A.Width, $B.X + $B.Width) - [math]::Max($A.X, $B.X)
    $height = [math]::Min($A.Y + $A.Height, $B.Y + $B.Height) - [math]::Max($A.Y, $B.Y)
    $width -gt 0 -and $height -gt 0
}

# Show-SmartOverlaySet turns anything a TestAction throws into Result='Failed'
# with the record attached, which would otherwise hide an assertion failure
# behind an unhelpful 'expected UserCancelled'.
function Assert-SnipOverlayCancelled {
    param($Result)

    if ($Result.Result -ne 'UserCancelled' -and $null -ne $Result.ErrorRecord) {
        throw $Result.ErrorRecord.Exception
    }
    Should-Be $Result.Result 'UserCancelled'
}

# Drives a drag from (-500,100) on the 125% left monitor to (200,400) on the
# 100% primary, so the selection crosses the seam at x=0 and both overlays
# own a piece of it. Hands the kit and both windows to -Assert.
function Invoke-SnipSeamDrag {
    param($Fixture, [scriptblock]$Assert)

    $Fixture.State.CursorX = -500
    $Fixture.State.CursorY = 100
    $result = Show-SmartOverlay -Services $Fixture.Services -TestAction {
        param($kit)
        $left = Get-SnipOverlayTestWindow $kit 'left-125'
        $primary = Get-SnipOverlayTestWindow $kit 'primary-100'
        & $kit.QueuePointer
        & $kit.RenderTick
        & $kit.BeginDrag
        $Fixture.State.CursorX = 200
        $Fixture.State.CursorY = 400
        & $kit.QueuePointer
        & $kit.RenderTick
        & $Assert $kit $left $primary
        & $kit.Cancel
    }.GetNewClosure()
    Assert-SnipOverlayCancelled -Result $result
}

Describe 'Smart overlay snapshot ownership' {
    It 'restores hidden windows when snapshot allocation fails' {
        $state = @{ Hidden = 0; Restored = 0 }
        $result = Show-SmartOverlay `
            -HideWindows { $state.Hidden++; @('own-window') }.GetNewClosure() `
            -RestoreWindows { param($hidden) $state.Restored++; Should-Be @($hidden)[0] 'own-window' }.GetNewClosure() `
            -CaptureFactory { param($bounds) throw 'snapshot failed' }

        Should-Be $result.Result 'Failed'
        Should-Be $state.Hidden 1
        Should-Be $state.Restored 1
    }

    It 'disposes the virtual snapshot once when reading the hover targets fails' {
        $fixture = New-SnipOverlayTestFixture
        $fixture.Services.GetWindowSnapshot = { param($ownHandles) throw 'window enumeration failed' }
        $result = Show-SmartOverlay -Services $fixture.Services -TestAction {
            throw 'test action must not run'
        }

        Should-Be $result.Result 'Failed'
        Should-BeTrue ($result.ErrorRecord.Exception.Message -match 'window enumeration failed')
        Should-Be $fixture.State.RestoreCount 1
        Should-Be $fixture.State.Snapshot.DisposeCount 1
        Should-Be $fixture.State.RegisterHandles.Count 0
    }

    It 'releases the snapshot as soon as the native session holds its pixels' {
        $fixture = New-SnipOverlayTestFixture
        $observed = @{ DisposedDuringSession = $null }
        $result = Show-SmartOverlay -Services $fixture.Services -TestAction {
            param($kit)
            $observed.DisposedDuringSession = $fixture.State.Snapshot.DisposeCount
            & $kit.Cancel
        }.GetNewClosure()

        Should-Be $result.Result 'UserCancelled'
        Should-Be $observed.DisposedDuringSession 1
        Should-Be $fixture.State.Snapshot.DisposeCount 1
    }

    It 'skips the modal overlay when surface readiness declines it' {
        $snapshot = New-OwnershipProbe -Id declined-smart-surface
        $state = @{ ReadyCount = 0 }
        $result = Show-SmartOverlay `
            -HideWindows { @() } `
            -RestoreWindows { param($hidden) } `
            -CaptureFactory { param($bounds) $snapshot }.GetNewClosure() `
            -OnSurfaceReady {
                param($surface)
                $state.ReadyCount++
                $close = $surface.Close
                & $close 'Preempted'
                $false
            }.GetNewClosure()

        Should-Be $state.ReadyCount 1
        Should-Be $result.Result 'Preempted'
        Should-Be $snapshot.DisposeCount 1
    }
}

Describe 'Smart overlay native logic' {
    Initialize-SnipOverlayNative
    $geometry = [SnipOverlayGeometry]

    It 'centres the loupe patch on the pointer and clamps it inside the snapshot' {
        $screen = [System.Drawing.Rectangle]::new(0, 0, 1920, 1080)
        $centre = $geometry::LoupeSourceOrigin([System.Drawing.Point]::new(1000, 500), $screen, 15)
        Should-Be $centre.X 993
        Should-Be $centre.Y 493
        Should-Be ($geometry::LoupeSource % 2) 1
        Should-Be ($centre.X + [math]::Floor($geometry::LoupeSource / 2)) 1000
        Should-Be ($geometry::LoupeSourceOrigin([System.Drawing.Point]::new(0, 500), $screen, 15)).X 0
        Should-Be ($geometry::LoupeSourceOrigin([System.Drawing.Point]::new(500, 0), $screen, 15)).Y 0
        Should-Be ($geometry::LoupeSourceOrigin([System.Drawing.Point]::new(1920, 500), $screen, 15)).X (1920 - 15)
        Should-Be ($geometry::LoupeSourceOrigin([System.Drawing.Point]::new(500, 1080), $screen, 15)).Y (1080 - 15)
        # A left monitor gives the virtual screen a negative origin.
        $wide = [System.Drawing.Rectangle]::new(-1920, 0, 3840, 1080)
        Should-Be ($geometry::LoupeSourceOrigin([System.Drawing.Point]::new(-500, 200), $wide, 15)).X 1413
    }

    It 'magnifies the loupe by a whole-number 8x over an odd patch' {
        Should-Be $geometry::LoupeSource 15
        Should-Be $geometry::LoupeZoomDip 8
        $session = [SnipOverlaySession]::new($null, [System.Drawing.Rectangle]::new(0, 0, 100, 100),
            [string[]]@('a'), [System.Drawing.Rectangle[]]@([System.Drawing.Rectangle]::new(0, 0, 100, 100)),
            [double[]]@(1.0), $false, $false, (Get-SnipOverlayPalette))
        try {
            $size = $session.LoupeSize(1.0)
            # 120 px viewport, 1 px border each side, 22 px readout strip.
            Should-Be $size.Width 122
            Should-Be $size.Height 144
            Should-Be ($session.LoupeSize(1.25)).Width (15 * 10 + 2 * 1)
        } finally { $session.Dispose() }
    }

    It 'places the loupe below right of the pointer and flips it on the axis that spills' {
        $monitor = [System.Drawing.Size]::new(1920, 1080)
        $loupe = [System.Drawing.Size]::new(170, 190)
        $default = $geometry::LoupeDefault([System.Drawing.Point]::new(100, 100), $monitor, $loupe)
        Should-Be $default.X 124
        Should-Be $default.Y 124
        $right = $geometry::LoupeDefault([System.Drawing.Point]::new(1900, 100), $monitor, $loupe)
        Should-Be $right.X (1900 - 170 - $geometry::LoupeFlipX)
        Should-Be $right.Y 124
        $bottom = $geometry::LoupeDefault([System.Drawing.Point]::new(100, 1070), $monitor, $loupe)
        Should-Be $bottom.Y (1070 - 190 - $geometry::LoupeFlipY)
        Should-Be $geometry::LoupeOffset 24
        Should-Be $geometry::LoupeFlipX 14
        Should-Be $geometry::LoupeFlipY 10
    }

    It 'keeps the placed loupe on its monitor and off whatever it must avoid' {
        $monitor = [System.Drawing.Size]::new(1920, 1080)
        $loupe = [System.Drawing.Size]::new(122, 144)
        $none = [System.Drawing.Rectangle[]]::new(4)
        foreach ($corner in @(@(0, 0), @(1919, 0), @(0, 1079), @(1919, 1079))) {
            $placed = $geometry::PlaceLoupe([System.Drawing.Point]::new($corner[0], $corner[1]),
                $monitor, $loupe, $none, 0)
            Should-BeTrue ($placed.X -ge 0 -and $placed.Y -ge 0)
            Should-BeTrue ($placed.Right -le 1920 -and $placed.Bottom -le 1080)
        }
        $avoid = [System.Drawing.Rectangle[]]::new(4)
        $avoid[0] = [System.Drawing.Rectangle]::new(500, 500, 600, 400)
        $placed = $geometry::PlaceLoupe([System.Drawing.Point]::new(500, 500), $monitor, $loupe, $avoid, 1)
        Should-BeFalse (Test-SnipRectanglesOverlap $placed $avoid[0])
    }

    It 'places the size chip below, then above, then inside the selection' {
        $monitor = [System.Drawing.Size]::new(1920, 1080)
        $chip = [System.Drawing.Size]::new(90, 26)
        $edge = 0
        $below = $geometry::PlaceChip([System.Drawing.Rectangle]::new(100, 100, 400, 300), $chip, $monitor, 8, [ref]$edge)
        Should-Be $below.X 410
        Should-Be $below.Y 408
        Should-Be $edge 0
        $above = $geometry::PlaceChip([System.Drawing.Rectangle]::new(100, 700, 400, 370), $chip, $monitor, 8, [ref]$edge)
        Should-Be $edge 1
        Should-Be $above.Y 666
        $inside = $geometry::PlaceChip([System.Drawing.Rectangle]::new(0, 0, 1920, 1080), $chip, $monitor, 8, [ref]$edge)
        Should-Be $edge 2
        Should-Be $inside.Y 1046
        Should-Be $inside.X 1830
        Should-Be ($geometry::PlaceChip([System.Drawing.Rectangle]::new(-50, 0, 60, 40), $chip, $monitor, 8, [ref]$edge)).X 0
        Should-Be ($geometry::PlaceChip([System.Drawing.Rectangle]::new(1900, 0, 200, 40), $chip, $monitor, 8, [ref]$edge)).X 1830
    }

    It 'labels the chip with bare whole pixels and the loupe with upper-case hex' {
        Should-Be ($geometry::ChipText(572, 224)) "572 $([char]0x00D7) 224"
        Should-Be ($geometry::ChipText(1, 1)) "1 $([char]0x00D7) 1"
        Should-Be ($geometry::Hex(0x3B, 0x42, 0x52)) '#3B4252'
        Should-Be ($geometry::Hex(0, 0, 0)) '#000000'
        Should-Be ($geometry::Hex(255, 255, 255)) '#FFFFFF'
    }

    It 'rounds DIPs to whole physical pixels and keeps hairlines visible' {
        Should-Be ($geometry::Px(2, 1.0)) 2
        Should-Be ($geometry::Px(2, 1.25)) 3
        Should-Be ($geometry::Px(1, 1.25)) 1
        Should-Be ($geometry::Px(1, 0.5)) 1
        Should-Be ($geometry::Px(8, 1.5)) 12
        $drag = $geometry::DragRectangle([System.Drawing.Point]::new(500, 600), [System.Drawing.Point]::new(-500, 100))
        Should-Be $drag ([System.Drawing.Rectangle]::new(-500, 100, 1000, 500))
    }

    It 'invalidates nothing when nothing visible changed' {
        $visual = [SnipOverlayVisual]::new()
        $visual.Marquee = [System.Drawing.Rectangle]::new(100, 100, 400, 300)
        $visual.Cutout = $visual.Marquee
        $visual.GuideH = [System.Drawing.Rectangle]::new(0, 250, 1920, 1)
        $visual.Loupe = [System.Drawing.Rectangle]::new(524, 524, 122, 144)
        $buffer = [System.Drawing.Rectangle[]]::new(64)
        Should-Be ($geometry::Dirty($visual, $visual, 1, 2, $buffer)) 0
    }

    It 'invalidates only the old and new marquee bands when the selection grows' {
        $old = [SnipOverlayVisual]::new()
        $old.Marquee = [System.Drawing.Rectangle]::new(100, 100, 400, 300)
        $new = [SnipOverlayVisual]::new()
        $new.Marquee = [System.Drawing.Rectangle]::new(100, 100, 410, 300)
        $buffer = [System.Drawing.Rectangle[]]::new(64)
        $count = $geometry::Dirty($old, $new, 1, 2, $buffer)
        $area = 0
        for ($i = 0; $i -lt $count; $i++) { $area += $buffer[$i].Width * $buffer[$i].Height }
        # Each band is the 3 px ring (1 outside, 2 inside) round one rectangle.
        $ring = { param($w, $h) ($w + 2) * ($h + 2) - ($w - 4) * ($h - 4) }
        Should-Be $area ((& $ring 400 300) + (& $ring 410 300))
        # Under 8 % of the 120,000 px a whole-rectangle repaint would cost.
        Should-BeTrue ($area -lt 120000 * 0.08)
        foreach ($point in @(@(100, 100), @(509, 399), @(499, 250), @(99, 99))) {
            $covered = $false
            for ($i = 0; $i -lt $count; $i++) {
                if ($buffer[$i].Contains($point[0], $point[1])) { $covered = $true }
            }
            Should-BeTrue $covered
        }
    }

    It 'invalidates only the strip a cut-out gained or lost' {
        $old = [SnipOverlayVisual]::new()
        $old.Cutout = [System.Drawing.Rectangle]::new(0, 0, 100, 100)
        $new = [SnipOverlayVisual]::new()
        $new.Cutout = [System.Drawing.Rectangle]::new(0, 0, 110, 100)
        $buffer = [System.Drawing.Rectangle[]]::new(64)
        $count = $geometry::Dirty($old, $new, 1, 2, $buffer)
        Should-Be $count 1
        Should-Be $buffer[0] ([System.Drawing.Rectangle]::new(100, 0, 10, 100))
    }

    It 'invalidates a moved guide, loupe or chip at both its old and new place' {
        $old = [SnipOverlayVisual]::new()
        $old.GuideH = [System.Drawing.Rectangle]::new(0, 400, 1920, 1)
        $old.GuideV = [System.Drawing.Rectangle]::new(200, 0, 1, 1080)
        $old.Loupe = [System.Drawing.Rectangle]::new(224, 424, 122, 144)
        $old.LoupeVersion = 1
        $new = $old
        $new.GuideH = [System.Drawing.Rectangle]::new(0, 401, 1920, 1)
        $new.GuideV = [System.Drawing.Rectangle]::new(201, 0, 1, 1080)
        $new.Loupe = [System.Drawing.Rectangle]::new(225, 425, 122, 144)
        $new.LoupeVersion = 2
        $buffer = [System.Drawing.Rectangle[]]::new(64)
        $count = $geometry::Dirty($old, $new, 1, 2, $buffer)
        Should-Be $count 6
        $area = 0
        for ($i = 0; $i -lt $count; $i++) { $area += $buffer[$i].Width * $buffer[$i].Height }
        Should-Be $area (2 * 1920 + 2 * 1080 + 2 * 122 * 144)
        # A hover move repaints about 2 % of a 1080p monitor, not all of it.
        Should-BeTrue ($area / (1920 * 1080) -lt 0.03)
        # A new loupe picture in the same place is still repainted.
        $redrawn = $old
        $redrawn.LoupeVersion = 3
        Should-Be ($geometry::Dirty($old, $redrawn, 1, 2, $buffer)) 2
    }

    It 'coalesces pointer input to one frame per 30 Hz slot' {
        $gate = [SnipFrameGate]::new()
        Should-Be ([math]::Round($gate.IntervalMs, 3)) ([math]::Round(1000 / 30, 3))
        Should-Be $gate.Due(0) -1
        Should-Be $gate.Input(0) 0
        $gate.Rendered(0)
        Should-BeFalse $gate.Pending
        # Three events inside the first slot make one pending frame, due when
        # the slot comes round.
        Should-Be ([math]::Round($gate.Input(5), 3)) ([math]::Round(1000 / 30 - 5, 3))
        [void]$gate.Input(10)
        [void]$gate.Input(20)
        Should-BeTrue $gate.Pending
        Should-Be $gate.Due(34) 0
    }

    It 'renders really 30 frames a second under continuous input, not one interval late each' {
        # Pointer events every 8 ms (a 125 Hz mouse) for one second, and a
        # timer that only fires on the 15.6 ms system tick. A gate that waits a
        # full interval after the last frame lands near 22-25 frames here.
        foreach ($inputMs in 8, 1, 16) {
            $gate = [SnipFrameGate]::new()
            $frames = 0
            $timerAt = $null
            $tick = 1000.0 / 64
            for ($now = 0.0; $now -lt 1000.0; $now += 1.0) {
                if ($null -ne $timerAt -and $now -ge $timerAt) {
                    $timerAt = $null
                    if ($gate.Due($now) -eq 0) { $gate.Rendered($now); $frames++ }
                }
                if (($now % $inputMs) -eq 0) {
                    $due = $gate.Input($now)
                    if ($due -eq 0) { $gate.Rendered($now); $frames++ }
                    elseif ($due -gt 0 -and $null -eq $timerAt) {
                        $timerAt = [math]::Ceiling(($now + $due) / $tick) * $tick
                    }
                }
            }
            if ($frames -lt 29 -or $frames -gt 31) {
                throw "Input every $inputMs ms gave $frames frames in one second"
            }
        }
    }

    It 'splits a selection between monitors at a half-open seam, keyed by index' {
        $session = [SnipOverlaySession]::new($null, [System.Drawing.Rectangle]::new(-1600, 0, 3520, 1080),
            [string[]]@('left-125', 'primary-100'),
            [System.Drawing.Rectangle[]]@(
                [System.Drawing.Rectangle]::new(-1600, 0, 1600, 900),
                [System.Drawing.Rectangle]::new(0, 0, 1920, 1080)),
            [double[]]@(1.25, 1.0), $false, $false, (Get-SnipOverlayPalette))
        try {
            $state = @{ X = -1; Y = 10 }
            $session.PointerSource = [Func[System.Drawing.Point]]{ [System.Drawing.Point]::new($state.X, $state.Y) }.GetNewClosure()
            $parts = {
                param($fromX, $toX)
                $state.X = $fromX
                [void]$session.BeginDrag([System.Drawing.Point]::new($fromX, 10))
                $state.X = $toX; $state.Y = 30
                $session.QueueInput()
                [void]$session.Flush()
                $result = @($session.Windows | ForEach-Object { $_.SelectionPart.Width })
                $session.EndDrag()
                $state.Y = 10
                , $result
            }.GetNewClosure()
            Should-Be ((& $parts -1 0) -join ',') '1,0'
            Should-Be ((& $parts 0 1) -join ',') '0,1'
            Should-Be ((& $parts -1 1) -join ',') '1,1'
            Should-Be ((& $parts -500 500) -join ',') '500,500'
            # Zero-area selection owns nothing anywhere.
            Should-Be ((& $parts 5 5) -join ',') '0,0'
        } finally { $session.Dispose() }

        # A cloned display reports one device name twice; the parts stay apart.
        $twins = [SnipOverlaySession]::new($null, [System.Drawing.Rectangle]::new(0, 0, 3840, 1080),
            [string[]]@('\\.\DISPLAY1', '\\.\DISPLAY1'),
            [System.Drawing.Rectangle[]]@(
                [System.Drawing.Rectangle]::new(0, 0, 1920, 1080),
                [System.Drawing.Rectangle]::new(1920, 0, 1920, 1080)),
            [double[]]@(1.0, 1.0), $false, $false, (Get-SnipOverlayPalette))
        try {
            $twinState = @{ X = 1800; Y = 100 }
            $twins.PointerSource = [Func[System.Drawing.Point]]{ [System.Drawing.Point]::new($twinState.X, $twinState.Y) }.GetNewClosure()
            [void]$twins.BeginDrag([System.Drawing.Point]::new(1800, 100))
            $twinState.X = 2100; $twinState.Y = 300
            $twins.QueueInput()
            [void]$twins.Flush()
            Should-Be $twins.Windows[0].SelectionPart.Width 120
            Should-Be $twins.Windows[1].SelectionPart.Width 180
        } finally { $twins.Dispose() }
    }

    It 'samples single pixels from any snapshot pixel format' {
        foreach ($format in 'Format24bppRgb', 'Format32bppPArgb', 'Format32bppRgb', 'Format16bppRgb565') {
            $bitmap = [System.Drawing.Bitmap]::new(4, 4, [System.Drawing.Imaging.PixelFormat]::$format)
            try {
                $bitmap.SetPixel(1, 2, [System.Drawing.Color]::FromArgb(255, 0x30, 0x20, 0x10))
                $expected = $bitmap.GetPixel(1, 2)
                $session = [SnipOverlaySession]::new($bitmap, [System.Drawing.Rectangle]::new(10, 20, 4, 4),
                    [string[]]@('a'), [System.Drawing.Rectangle[]]@([System.Drawing.Rectangle]::new(10, 20, 4, 4)),
                    [double[]]@(1.0), $false, $false, (Get-SnipOverlayPalette))
                try {
                    $pixel = [System.Drawing.Color]::Empty
                    Should-BeTrue $session.TryGetPixel([System.Drawing.Point]::new(11, 22), [ref]$pixel)
                    Should-Be ($geometry::Hex($pixel.R, $pixel.G, $pixel.B)) ($geometry::Hex($expected.R, $expected.G, $expected.B))
                    Should-BeFalse $session.TryGetPixel([System.Drawing.Point]::new(14, 20), [ref]$pixel)
                    Should-BeFalse $session.TryGetPixel([System.Drawing.Point]::new(10, 19), [ref]$pixel)
                } finally { $session.Dispose() }
            } finally { $bitmap.Dispose() }
        }
    }

    It 'keeps the loupe coordinates clear of the swatch and the caption inside the loupe' {
        $session = [SnipOverlaySession]::new($null, [System.Drawing.Rectangle]::new(0, 0, 100, 100),
            [string[]]@('a'), [System.Drawing.Rectangle[]]@([System.Drawing.Rectangle]::new(0, 0, 100, 100)),
            [double[]]@(1.0), $false, $false, (Get-SnipOverlayPalette))
        try {
            $width = $session.LoupeSize(1.0).Width
            $layouts = foreach ($case in @(@('900, 600', '#FFFFFF'), @('-3440, 1440', '#FFFFFF'),
                    @('-3440, -1440', '#DDDDDD'))) {
                $font = $null
                $parts = $session.ReadoutLayout($case[0], $case[1], 1.0, [ref]$font)
                [pscustomobject]@{
                    Case = $case -join ' / '
                    CoordsGap = $parts[1].Left - $parts[0].Right
                    HexGap = $parts[2].Left - $parts[1].Right
                    Left = $parts[0].Left
                    Right = $parts[2].Right
                }
            }
        } finally { $session.Dispose() }

        Should-Be @($layouts).Count 3
        foreach ($layout in $layouts) {
            # Never run together, and never tighter than swatch-to-hex.
            if ($layout.CoordsGap -lt ($layout.HexGap - 0.01)) {
                throw "Loupe '$($layout.Case)': coordinates gap $($layout.CoordsGap) < hex gap $($layout.HexGap)"
            }
            Should-BeGreaterThan $layout.HexGap 4.5
            # The whole caption stays on the strip.
            Should-BeTrue ($layout.Left -ge 0)
            Should-BeTrue ($layout.Right -le $width)
        }
        # At its natural size the gap is a full 6 DIP.
        Should-BeTrue (@($layouts)[0].CoordsGap -ge 6)
        Should-Be @($layouts)[0].HexGap 6 -Tol 0.01
    }

    It 'takes every overlay colour from the Darkroom tokens' {
        $palette = Get-SnipOverlayPalette
        $tokens = Get-SnipDarkroomPalette
        $order = 'Accent', 'OnAccent', 'Chrome', 'Line', 'Ink', 'Ink2', 'Ink3', 'Raised', 'Mat'
        for ($index = 0; $index -lt $order.Count; $index++) {
            $channels = Get-SnipColorChannels -Color $tokens.($order[$index])
            Should-Be $palette[$index] ([System.Drawing.Color]::FromArgb(255, $channels.R,
                $channels.G, $channels.B).ToArgb())
        }
        Should-Be $palette.Count 11
        # No literal accent in the native code: colour arrives by token.
        Should-BeFalse ($script:SnipOverlayNativeSource -match '(?i)4FD1E8|#?(?:00)?78D4')
        $highContrast = Get-SnipOverlayPalette -HighContrast $true
        Should-Be $highContrast[0] ([System.Drawing.SystemColors]::Highlight.ToArgb())
        Should-Be $highContrast[2] ([System.Drawing.SystemColors]::Window.ToArgb())
        Should-Be $highContrast[4] ([System.Drawing.SystemColors]::WindowText.ToArgb())
    }

    It 'excludes the windows it is told to from the hover snapshot' {
        $all = @([SnipOverlaySession]::SnapshotWindows([IntPtr[]]@()))
        Should-BeGreaterThan $all.Count 0
        foreach ($entry in $all) {
            Should-BeTrue ($entry.Bounds.Width -gt 0 -and $entry.Bounds.Height -gt 0)
        }
        $skipped = $all[0].Hwnd
        $rest = @([SnipOverlaySession]::SnapshotWindows([IntPtr[]]@($skipped)))
        Should-BeFalse (@($rest | ForEach-Object Hwnd) -contains $skipped)
    }
}

Describe 'Per-monitor Smart overlay set' {
    It 'uses one accepted topology object for Smart overlays and the resulting crop' {
        $descriptors = @(
            [pscustomobject]@{ Id='left'; X=-1200; Y=-200; Width=1200; Height=1600; WorkX=-1200; WorkY=-160; WorkWidth=1200; WorkHeight=1560; DpiX=144; DpiY=144; IsPrimary=$false },
            [pscustomobject]@{ Id='primary'; X=0; Y=0; Width=1920; Height=1080; WorkX=0; WorkY=0; WorkWidth=1920; WorkHeight=1040; DpiX=96; DpiY=96; IsPrimary=$true }
        )
        $topology = New-SnipDisplayTopology -MonitorDescriptors $descriptors -RequestId smart-stable
        $state = @{ Reads=0; OverlayTopology=$null; CaptureBounds=$null }
        $services = New-SnipRuntimeCaptureServices `
            -GetTopology { $state.Reads++; $topology }.GetNewClosure() `
            -SmartOverlay {
                param($ready,$coordinator,$request,$transactionTopology)
                $state.OverlayTopology = $transactionTopology
                & $ready ([pscustomobject]@{ Close={ param($result) } }) | Out-Null
                [pscustomobject]@{
                    Result='Completed'
                    Selection=[pscustomobject]@{ X=-100; Y=25; Width=300; Height=450 }
                    Bitmap=$null
                    ErrorRecord=$null
                }
            }.GetNewClosure() `
            -HideWindows { @() } `
            -RestoreWindows { param($hidden) } `
            -CaptureRectangle {
                param($bounds)
                $state.CaptureBounds = $bounds
                New-OwnershipProbe -Id smart-topology-crop
            }.GetNewClosure()
        $request = New-SnipCaptureRequest -Mode Smart -Source StableTopology
        $coordinator = New-SnipCaptureCoordinator -Services $services
        $coordinator.ActiveRequest = $request
        $coordinator.Phase = 'CaptureStarting'

        $result = & $services.SmartCapture $coordinator $request

        Should-Be $state.Reads 1
        Should-BeTrue ([object]::ReferenceEquals($state.OverlayTopology, $topology))
        Should-Be $state.CaptureBounds.X -100
        Should-Be $state.CaptureBounds.Height 450
        $result.Dispose()
    }

    It 'exposes the required overlay interfaces and test seams' {
        foreach ($name in 'Get-SnipMonitorLayouts','New-SnipOverlayContext',
            'Initialize-SnipOverlayNative','Initialize-SnipOverlayWarmup',
            'Invoke-SnipOverlayWatchdog','Get-SnipOverlayPalette') {
            Should-BeTrue ($null -ne (Get-Command $name -ErrorAction SilentlyContinue))
        }
        $parameters = (Get-Command Show-SmartOverlay).Parameters
        Should-BeTrue $parameters.ContainsKey('Services')
        Should-BeTrue $parameters.ContainsKey('TestAction')
        foreach ($name in 'OnSurfaceReady','Services','TestAction','HideWindows','RestoreWindows',
            'CaptureFactory','DisplayTopology','IdleTimeout') {
            Should-BeTrue (Get-Command Show-SmartOverlaySet).Parameters.ContainsKey($name)
        }
        # The native overlay reads the snapshot Bitmap; no WPF BitmapSource.
        Should-BeFalse (Get-Command Show-SmartOverlaySet).Parameters.ContainsKey('BitmapSourceFactory')
    }

    It 'warms up the native overlay without showing anything, any number of times' {
        Initialize-SnipOverlayWarmup
        Initialize-SnipOverlayWarmup
        Should-BeTrue ($null -ne ('SnipOverlaySession' -as [type]))
        # Compiled with every other native type, not by a second Add-Type.
        Should-BeTrue ([object]::ReferenceEquals([SnipOverlaySession].Assembly,
            [SnipDpiBootstrap].Assembly))
    }

    It 'creates one registered HWND per monitor around one shared frozen session' {
        $fixture = New-SnipOverlayTestFixture
        $observed = @{ Session=$null; Hwnds=$null; Rects=$null; Visible=$null }
        $result = Show-SmartOverlay -Services $fixture.Services -TestAction {
            param($kit)
            $observed.Session = $kit.Session
            Should-Be $kit.Session.Windows.Length 2
            $observed.Hwnds = @($kit.Session.Windows | ForEach-Object { $_.Hwnd.ToInt64() })
            $observed.Rects = foreach ($window in $kit.Session.Windows) {
                $rect = [SnipOverlayNative+RECT]::new()
                [void][SnipOverlayNative]::GetWindowRect($window.Hwnd, [ref]$rect)
                "$($rect.Left),$($rect.Top),$($rect.Right),$($rect.Bottom)"
            }
            # Under the test seam the windows exist but are never shown.
            $observed.Visible = @($kit.Session.Windows | Where-Object {
                [SnipOverlayNative]::IsWindowVisible($_.Hwnd) })
            & $kit.Cancel
        }.GetNewClosure()

        Should-Be $result.Result 'UserCancelled'
        Should-Be $result.Selection $null
        Should-Be $result.Bitmap $null
        Should-Be $fixture.State.SnapshotCount 1
        Should-Be $fixture.State.WindowSnapshotCount 1
        Should-Be $fixture.State.Snapshot.DisposeCount 1
        Should-Be (($fixture.State.RegisterHandles | Sort-Object) -join ',') (($observed.Hwnds | Sort-Object) -join ',')
        Should-Be $fixture.State.UnregisterHandles.Count 2
        Should-Be $fixture.State.PositionCalls 2
        Should-Be ($observed.Rects -join ';') '-1600,0,0,900;0,0,1920,1080'
        Should-Be $observed.Visible.Count 0
        foreach ($window in $observed.Session.Windows) { Should-BeTrue $window.Closed }
    }

    It 'coalesces raw pointer events to one frame and freezes hover targets with the screen' {
        $fixture = New-SnipOverlayTestFixture
        $fixture.State.CursorX = 100
        $observed = @{}
        $result = Show-SmartOverlay -Services $fixture.Services -TestAction {
            param($kit)
            $session = $kit.Session
            $primary = Get-SnipOverlayTestWindow $kit 'primary-100'
            $start = $session.FrameCount
            & $kit.QueuePointer
            & $kit.QueuePointer
            & $kit.QueuePointer
            Should-Be $session.FrameCount $start
            $fixture.State.CursorX = 101
            & $kit.RenderTick
            $observed.AfterOne = $session.FrameCount - $start
            # Nothing queued: the tick draws nothing.
            & $kit.RenderTick
            $observed.AfterIdle = $session.FrameCount - $start
            # Queued, but on the same physical pixel: dropped.
            & $kit.QueuePointer
            & $kit.RenderTick
            $observed.AfterSame = $session.FrameCount - $start
            $observed.FirstWidth = $primary.HoverPart.Width
            # A window that resizes after the snapshot does not move the
            # highlight off the frozen picture.
            $fixture.State.HoverWidth = 650
            $fixture.State.CursorX = 102
            & $kit.QueuePointer
            & $kit.RenderTick
            $observed.SecondWidth = $primary.HoverPart.Width
            $observed.Hover = $session.HoverHwnd
            & $kit.Cancel
        }.GetNewClosure()

        Should-Be $result.Result 'UserCancelled'
        Should-Be $observed.AfterOne 1
        Should-Be $observed.AfterIdle 1
        Should-Be $observed.AfterSame 1
        # The hovered window starts on the 125% monitor, so this overlay owns
        # only the half-open primary-monitor intersection of it.
        Should-Be $observed.FirstWidth 200
        Should-Be $observed.SecondWidth 200
        Should-Be $observed.Hover ([IntPtr]4242)
        Should-Be $fixture.State.WindowSnapshotCount 1
    }

    It 'hands the live own-window registry to the hover snapshot once, at capture time' {
        $fixture = New-SnipOverlayTestFixture
        $fixture.State.OwnRegistryHandles = @([IntPtr]777, [IntPtr]888)
        $result = Show-SmartOverlay -Services $fixture.Services -TestAction {
            param($kit)
            & $kit.Cancel
        }.GetNewClosure()

        Should-Be $result.Result 'UserCancelled'
        Should-Be $fixture.State.OwnRegistryReads 1
        Should-Be $fixture.State.WindowSnapshotCount 1
        Should-Be (@($fixture.State.OwnHandlesSeen | ForEach-Object { ([IntPtr]$_).ToInt64() }) -join ',') '777,888'
    }

    It 'commits the last refreshed hovered window on a physical click' {
        $fixture = New-SnipOverlayTestFixture
        $fixture.State.CursorX = 100
        $fixture.State.CursorY = 100
        $result = Show-SmartOverlay -Services $fixture.Services -TestAction {
            param($kit)
            & $kit.QueuePointer
            & $kit.RenderTick
            & $kit.BeginDrag
            & $kit.CompleteDrag
        }.GetNewClosure()

        Should-Be $result.Result 'Completed'
        Should-Be $result.Selection.X -200
        Should-Be $result.Selection.Y 40
        Should-Be $result.Selection.Width 400
        Should-Be $result.Selection.Height 300
    }

    It 'settles a queued hover change at the press before a fast click commits' {
        $fixture = New-SnipOverlayTestFixture
        $fixture.State.CursorX = -100
        $fixture.State.CursorY = 100
        # Front to back: a small window over part of a larger one.
        $fixture.State.WindowEntries = @(
            [pscustomobject]@{ Hwnd=[IntPtr]4200; X=40; Y=60; Width=640; Height=360 },
            [pscustomobject]@{ Hwnd=[IntPtr]4100; X=-200; Y=40; Width=400; Height=300 }
        )
        $result = Show-SmartOverlay -Services $fixture.Services -TestAction {
            param($kit)
            & $kit.QueuePointer
            & $kit.RenderTick
            Should-Be $kit.Session.HoverHwnd ([IntPtr]4100)

            # The pointer moves onto the front window, and the press lands
            # before any frame has drawn the move.
            $fixture.State.CursorX = 100
            & $kit.QueuePointer
            & $kit.BeginDrag
            & $kit.CompleteDrag
        }.GetNewClosure()

        Should-Be $result.Result 'Completed'
        Should-Be $result.Selection.X 40
        Should-Be $result.Selection.Y 60
        Should-Be $result.Selection.Width 640
        Should-Be $result.Selection.Height 360
    }

    It 'shares one physical drag across windows and uses cursor position while captured' {
        $fixture = New-SnipOverlayTestFixture
        $observed = @{ Parts=$null; Selection=$null }
        $result = Show-SmartOverlay -Services $fixture.Services -TestAction {
            param($kit)
            $fixture.State.CursorX = -500
            $fixture.State.CursorY = 100
            & $kit.BeginDrag
            $fixture.State.CursorX = 500
            $fixture.State.CursorY = 600
            & $kit.QueuePointer
            & $kit.QueuePointer
            & $kit.RenderTick
            $observed.Selection = $kit.Session.Selection
            $observed.Parts = @($kit.Session.Windows | ForEach-Object SelectionPart |
                Where-Object { -not $_.IsEmpty })
            & $kit.CompleteDrag
        }.GetNewClosure()

        Should-Be $result.Result 'Completed'
        Should-Be $result.Bitmap $null
        Should-Be $result.Selection.X -500
        Should-Be $result.Selection.Y 100
        Should-Be $result.Selection.Width 1000
        Should-Be $result.Selection.Height 500
        Should-Be $observed.Selection.Width 1000
        Should-Be $observed.Parts.Count 2
        Should-Be (($observed.Parts | Measure-Object Width -Sum).Sum) 1000
        Should-BeTrue ($fixture.State.CursorCount -ge 3)
    }

    It 'crops the Smart result from the frozen snapshot after releasing it' {
        $fixture = New-SnipOverlayTestFixture
        # Real pixels this time: the selection must come out of the snapshot the
        # user selected on, not a fresh screen grab after the overlays close.
        $snapshot = New-SnipOverlayTestSnapshot -Color ([System.Drawing.Color]::FromArgb(255, 20, 40, 60))
        # Virtual origin is -1600, so physical (-500,100) is snapshot (1100,100).
        $snapshot.SetPixel(1100, 100, [System.Drawing.Color]::FromArgb(255, 250, 0, 0))
        $snapshot.SetPixel(2099, 599, [System.Drawing.Color]::FromArgb(255, 0, 0, 250))
        $snapshot.SetPixel(1099, 100, [System.Drawing.Color]::FromArgb(255, 0, 250, 0))
        $fixture.State.Snapshot = $snapshot
        $result = Show-SmartOverlay -Services $fixture.Services -TestAction {
            param($kit)
            $fixture.State.CursorX = -500
            $fixture.State.CursorY = 100
            & $kit.BeginDrag
            $fixture.State.CursorX = 500
            $fixture.State.CursorY = 600
            & $kit.QueuePointer
            & $kit.RenderTick
            & $kit.CompleteDrag
        }.GetNewClosure()

        try {
            Should-Be $result.Result 'Completed'
            Should-BeTrue ($result.Bitmap -is [System.Drawing.Bitmap])
            Should-Be $result.Bitmap.Width 1000
            Should-Be $result.Bitmap.Height 500
            Should-Be $result.Selection.X -500
            Should-Be $result.Selection.Y 100
            Should-Be $result.Bitmap.GetPixel(0, 0).ToArgb() `
                ([System.Drawing.Color]::FromArgb(255, 250, 0, 0).ToArgb())
            Should-Be $result.Bitmap.GetPixel(999, 499).ToArgb() `
                ([System.Drawing.Color]::FromArgb(255, 0, 0, 250).ToArgb())
            Should-Be $result.Bitmap.GetPixel(500, 250).ToArgb() `
                ([System.Drawing.Color]::FromArgb(255, 20, 40, 60).ToArgb())
            # The snapshot is gone; the crop is an independent copy.
            $snapshotDisposed = $false
            try { $snapshot.GetPixel(0, 0) | Out-Null } catch { $snapshotDisposed = $true }
            Should-BeTrue $snapshotDisposed
        } finally {
            if ($result.Bitmap -is [System.Drawing.Bitmap]) { $result.Bitmap.Dispose() }
        }
    }

    It 'cancels the whole capture when any one overlay closes (Alt+F4 on a secondary)' {
        $fixture = New-SnipOverlayTestFixture
        $observed = @{ Closing=$null; Closed=$null }
        $result = Show-SmartOverlay -Services $fixture.Services -TestAction {
            param($kit)
            $secondary = Get-SnipOverlayTestWindow $kit 'left-125'
            [void][SnipTestNative]::SendMessage($secondary.Hwnd, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero)
            $observed.Closing = $kit.Context.Closing
            $observed.Closed = @($kit.Session.Windows | ForEach-Object Closed)
        }.GetNewClosure()

        Should-Be $result.Result 'UserCancelled'
        Should-Be $result.Selection $null
        Should-BeTrue $observed.Closing
        Should-Be ($observed.Closed -join ',') 'True,True'
        Should-Be $fixture.State.Snapshot.DisposeCount 1
    }

    It 'hands the overlay snapshot crop on instead of re-grabbing the live screen' {
        $topology = New-SnipDisplayTopology -RequestId snapshot-crop -MonitorDescriptors @(
            [pscustomobject]@{ Id='only'; X=0; Y=0; Width=1920; Height=1080; WorkX=0; WorkY=0; WorkWidth=1920; WorkHeight=1040; DpiX=96; DpiY=96; IsPrimary=$true }
        )
        $crop = [System.Drawing.Bitmap]::new(40, 30)
        $state = @{ Hide=0; Recaptured=0 }
        $overlay = {
            param($ready,$coordinator,$request)
            & $ready ([pscustomobject]@{ Close={ param($result) } }) | Out-Null
            [pscustomobject][ordered]@{
                Result='Completed'
                Selection=[pscustomobject]@{ X=10; Y=20; Width=40; Height=30 }
                Bitmap=$crop
                ErrorRecord=$null
            }
        }.GetNewClosure()
        $services = New-SnipRuntimeCaptureServices -SmartOverlay $overlay `
            -GetTopology { $topology }.GetNewClosure() `
            -HideWindows { $state.Hide++; @() }.GetNewClosure() `
            -RestoreWindows { param($hidden) } `
            -CaptureRectangle { param($bounds) $state.Recaptured++; throw 'must not re-grab' }.GetNewClosure()
        $request = New-SnipCaptureRequest -Mode Smart -Source SnapshotCrop
        $coordinator = New-SnipCaptureCoordinator -Services $services
        $coordinator.ActiveRequest = $request
        $coordinator.Phase = 'CaptureStarting'

        $result = & $services.SmartCapture $coordinator $request

        try {
            Should-BeTrue ([object]::ReferenceEquals($result, $crop))
            Should-Be $state.Recaptured 0
            Should-Be $state.Hide 0
            Should-Be $result.Tag.X 10
            Should-Be $result.Tag.Height 30
            Should-BeTrue ([object]::ReferenceEquals($result.Tag.DisplayTopology, $topology))
        } finally {
            $crop.Dispose()
        }
    }

    It 'disposes an overlay crop the coordinator will not use' {
        $topology = New-SnipDisplayTopology -RequestId snapshot-crop-cancel -MonitorDescriptors @(
            [pscustomobject]@{ Id='only'; X=0; Y=0; Width=1920; Height=1080; WorkX=0; WorkY=0; WorkWidth=1920; WorkHeight=1040; DpiX=96; DpiY=96; IsPrimary=$true }
        )
        foreach ($case in @(
            [pscustomobject]@{ Result='UserCancelled'; Selection=$null },
            [pscustomobject]@{ Result='Completed'; Selection=[pscustomobject]@{ X=0; Y=0; Width=0; Height=5 } })) {
            $crop = [System.Drawing.Bitmap]::new(4, 4)
            $overlay = {
                param($ready,$coordinator,$request)
                & $ready ([pscustomobject]@{ Close={ param($result) } }) | Out-Null
                [pscustomobject][ordered]@{
                    Result=$case.Result; Selection=$case.Selection; Bitmap=$crop; ErrorRecord=$null
                }
            }.GetNewClosure()
            $services = New-SnipRuntimeCaptureServices -SmartOverlay $overlay `
                -GetTopology { $topology }.GetNewClosure() `
                -CaptureRectangle { param($bounds) throw 'must not capture' }
            $request = New-SnipCaptureRequest -Mode Smart -Source SnapshotCropCancel
            $coordinator = New-SnipCaptureCoordinator -Services $services
            $coordinator.ActiveRequest = $request
            $coordinator.Phase = 'CaptureStarting'

            $result = & $services.SmartCapture $coordinator $request

            Should-Be $result.Result 'UserCancelled'
            Should-Be $result.Bitmap $null
            $disposed = $false
            try { $crop.GetPixel(0, 0) | Out-Null } catch { $disposed = $true }
            Should-BeTrue $disposed
        }
    }

    It 'clamps the loupe inside every monitor at all four physical edges' {
        $fixture = New-SnipOverlayTestFixture
        $checks = [System.Collections.ArrayList]::new()
        $result = Show-SmartOverlay -Services $fixture.Services -TestAction {
            param($kit)
            foreach ($window in $kit.Session.Windows) {
                $bounds = $window.Bounds
                foreach ($point in @(
                    @($bounds.Left, $bounds.Top),
                    @(($bounds.Right - 1), $bounds.Top),
                    @($bounds.Left, ($bounds.Bottom - 1)),
                    @(($bounds.Right - 1), ($bounds.Bottom - 1))
                )) {
                    $fixture.State.CursorX = $point[0]
                    $fixture.State.CursorY = $point[1]
                    & $kit.QueuePointer
                    & $kit.RenderTick
                    $loupe = $window.Visual.Loupe
                    [void]$checks.Add([pscustomobject]@{
                        Shown = -not $loupe.IsEmpty
                        Inside = $loupe.X -ge 0 -and $loupe.Y -ge 0 -and
                            $loupe.Right -le $bounds.Width -and $loupe.Bottom -le $bounds.Height
                    })
                }
            }
            & $kit.Cancel
        }.GetNewClosure()

        Should-Be $result.Result 'UserCancelled'
        Should-Be $checks.Count 8
        foreach ($check in $checks) {
            Should-BeTrue $check.Shown
            Should-BeTrue $check.Inside
        }
    }

    It 'moves the loupe away from the active physical selection when space exists' {
        $fixture = New-SnipOverlayTestFixture
        $observed = @{ Selection=$null; Loupe=$null }
        $result = Show-SmartOverlay -Services $fixture.Services -TestAction {
            param($kit)
            $primary = Get-SnipOverlayTestWindow $kit 'primary-100'
            $fixture.State.CursorX = 1000
            $fixture.State.CursorY = 800
            & $kit.BeginDrag
            $fixture.State.CursorX = 500
            $fixture.State.CursorY = 500
            & $kit.QueuePointer
            & $kit.RenderTick
            $observed.Selection = $primary.SelectionPart
            $observed.Loupe = $primary.Visual.Loupe
            & $kit.Cancel
        }.GetNewClosure()

        Should-Be $result.Result 'UserCancelled'
        Should-BeFalse $observed.Loupe.IsEmpty
        Should-BeFalse (Test-SnipRectanglesOverlap $observed.Selection $observed.Loupe)
    }

    It 'magnifies the loupe patch with crisp nearest-neighbour pixels and a ringed centre' {
        $fixture = New-SnipOverlayTestFixture
        $snapshot = New-SnipOverlayTestSnapshot
        # A distinct colour for every pixel of the patch round physical
        # (900,600), which is snapshot column 2500.
        for ($j = 0; $j -lt 15; $j++) {
            for ($i = 0; $i -lt 15; $i++) {
                $snapshot.SetPixel(2493 + $i, 593 + $j,
                    [System.Drawing.Color]::FromArgb(255, $i * 16, $j * 16, 128))
            }
        }
        $fixture.State.Snapshot = $snapshot
        $observed = @{ Bitmap=$null; Loupe=$null }
        $result = Show-SmartOverlay -Services $fixture.Services -TestAction {
            param($kit)
            $primary = Get-SnipOverlayTestWindow $kit 'primary-100'
            $fixture.State.CursorX = 900
            $fixture.State.CursorY = 600
            & $kit.QueuePointer
            & $kit.RenderTick
            $observed.Loupe = $primary.Visual.Loupe
            $observed.Bitmap = $kit.Session.Render($primary.Index)
            & $kit.Cancel
        }.GetNewClosure()

        try {
            Assert-SnipOverlayCancelled -Result $result
            $loupe = $observed.Loupe
            Should-Be $loupe.Width 122
            # Every magnified pixel is one flat 8 x 8 block of its source pixel.
            for ($j = 0; $j -lt 15; $j++) {
                for ($i = 0; $i -lt 15; $i++) {
                    foreach ($offset in @(@(3, 3), @(4, 4))) {
                        $rgb = Get-SnipTestRgb $observed.Bitmap ($loupe.X + 1 + 8 * $i + $offset[0]) `
                            ($loupe.Y + 1 + 8 * $j + $offset[1])
                        Should-BeRgb $rgb @(($i * 16), ($j * 16), 128)
                    }
                }
            }
            # The centre pixel is ringed in accent, with a dark keyline outside
            # the ring and the pixel itself left clear inside it.
            $accent = [System.Drawing.Color]::FromArgb((Get-SnipOverlayPalette)[0])
            $ringX = $loupe.X + 1 + 8 * 7 - 2
            Should-BeRgb (Get-SnipTestRgb $observed.Bitmap $ringX ($loupe.Y + 1 + 8 * 7 + 4)) `
                @($accent.R, $accent.G, $accent.B)
            Should-BeRgb (Get-SnipTestRgb $observed.Bitmap ($ringX - 1) ($loupe.Y + 1 + 8 * 7 + 4)) `
                @([int](96 * 51 / 255), [int](112 * 51 / 255), [int](128 * 51 / 255)) -Tol 2
            Should-BeTrue ((Get-SnipContrastRatio -Foreground '#CC000000' -Background '#FFFFFF') -ge 3.0)
            Should-BeTrue ((Get-SnipContrastRatio -Foreground (Get-SnipDarkroomPalette).Accent `
                -Background '#000000') -ge 3.0)
        } finally {
            if ($null -ne $observed.Bitmap) { $observed.Bitmap.Dispose() }
        }
    }

    It 'dims to forty percent and draws its chrome from the Darkroom tokens' {
        $fixture = New-SnipOverlayTestFixture
        $fixture.State.Snapshot = New-SnipOverlayTestSnapshot
        $fixture.State.CursorX = 100
        $fixture.State.CursorY = 100
        $observed = @{}
        $result = Show-SmartOverlay -Services $fixture.Services -TestAction {
            param($kit)
            $primary = Get-SnipOverlayTestWindow $kit 'primary-100'
            $left = Get-SnipOverlayTestWindow $kit 'left-125'
            $observed.Primary = $kit.Session.Render($primary.Index)
            $observed.Left = $kit.Session.Render($left.Index)
            $observed.Hover = $primary.HoverPart
            $observed.Loupe = $primary.Visual.Loupe
            $observed.Hint = $primary.Visual.Hint
            & $kit.Cancel
        }.GetNewClosure()

        try {
            Assert-SnipOverlayCancelled -Result $result
            $palette = Get-SnipOverlayPalette
            $accent = [System.Drawing.Color]::FromArgb($palette[0])
            $chrome = [System.Drawing.Color]::FromArgb($palette[2])
            $line = [System.Drawing.Color]::FromArgb($palette[3])
            # The pointer's monitor under a 40 % scrim (#66000000), the others
            # under 50 % (#80000000), from snapshot colour (200,100,50).
            Should-BeRgb (Get-SnipTestRgb $observed.Primary 1500 700) @(120, 60, 30)
            Should-BeRgb (Get-SnipTestRgb $observed.Left 100 800) @(100, 50, 25)
            # The hovered window: undimmed inside a 2 px accent marquee with a
            # 1 px #CC000000 keyline just outside it.
            Should-Be $observed.Hover ([System.Drawing.Rectangle]::new(0, 40, 200, 300))
            Should-BeRgb (Get-SnipTestRgb $observed.Primary 150 40) @($accent.R, $accent.G, $accent.B)
            Should-BeRgb (Get-SnipTestRgb $observed.Primary 150 41) @($accent.R, $accent.G, $accent.B)
            Should-BeRgb (Get-SnipTestRgb $observed.Primary 150 60) @(200, 100, 50)
            Should-BeRgb (Get-SnipTestRgb $observed.Primary 150 39) @(24, 12, 6) -Tol 1
            Should-BeRgb (Get-SnipTestRgb $observed.Primary 150 38) @(120, 60, 30)
            # Loupe and hint pill: a Line border round opaque chrome.
            foreach ($box in @($observed.Loupe, $observed.Hint)) {
                Should-BeFalse $box.IsEmpty
                Should-BeRgb (Get-SnipTestRgb $observed.Primary ($box.X + 12) $box.Y) @($line.R, $line.G, $line.B)
                Should-BeRgb (Get-SnipTestRgb $observed.Primary ($box.X + 3) ($box.Bottom - 8)) `
                    @($chrome.R, $chrome.G, $chrome.B)
            }
        } finally {
            foreach ($bitmap in $observed.Primary, $observed.Left) { if ($null -ne $bitmap) { $bitmap.Dispose() } }
        }
    }

    It 'shows the live size chip on the overlay under the pointer and nowhere else' {
        $fixture = New-SnipOverlayTestFixture
        Invoke-SnipSeamDrag -Fixture $fixture -Assert {
            param($kit, $left, $primary)
            # The drag rectangle straddles the seam, so both overlays draw a
            # piece of it...
            Should-BeFalse $left.Visual.Marquee.IsEmpty
            Should-BeFalse $primary.Visual.Marquee.IsEmpty
            # ...but only the overlay holding the corner the pointer is dragging
            # gets the readout, and it reports the whole selection rather than
            # the part on that monitor.
            Should-Be $kit.Session.ChipIndex $primary.Index
            Should-BeFalse $primary.Visual.Chip.IsEmpty
            Should-BeTrue $left.Visual.Chip.IsEmpty
            Should-Be $primary.ChipText "700 $([char]0x00D7) 300"
            Should-Be $left.ChipText ''
            # The static instruction pill is gone for the duration of the drag.
            Should-BeTrue $left.Visual.Hint.IsEmpty
            Should-BeTrue $primary.Visual.Hint.IsEmpty
        }
    }

    It 'anchors the size chip to the drag rectangle inside the owning monitor' {
        $fixture = New-SnipOverlayTestFixture
        Invoke-SnipSeamDrag -Fixture $fixture -Assert {
            param($kit, $left, $primary)
            $part = $primary.SelectionPart
            $chip = $primary.Visual.Chip
            Should-BeTrue ($chip.Width -gt 0)
            Should-Be $chip.Height 22
            # Right-aligned to the rectangle, 8 px below it, and fully on-screen.
            Should-Be $primary.ChipEdge 0
            Should-Be $chip.X ([math]::Max(0, $part.Right - $chip.Width))
            Should-Be $chip.Y ($part.Bottom + 8)
            Should-BeTrue ($chip.X -ge 0)
            Should-BeTrue ($chip.Right -le $primary.Bounds.Width)
            Should-BeTrue ($chip.Bottom -le $primary.Bounds.Height)
        }
    }

    It 'cuts the selection out of the dimmer on every overlay it crosses' {
        $fixture = New-SnipOverlayTestFixture
        Invoke-SnipSeamDrag -Fixture $fixture -Assert {
            param($kit, $left, $primary)
            foreach ($window in @($left, $primary)) {
                Should-BeFalse $window.SelectionPart.IsEmpty
                Should-Be $window.Visual.Cutout $window.SelectionPart
            }
            # The seam is genuinely crossed: the left monitor's hole runs to its
            # right edge and the primary's starts at its left edge.
            Should-Be $left.Visual.Cutout.Right $left.Bounds.Width
            Should-Be $primary.Visual.Cutout.X 0
            # And the monitor the pointer is on stays lighter than the others.
            Should-BeTrue $primary.Visual.Focused
            Should-BeFalse $left.Visual.Focused
            Should-Be $kit.Session.FocusIndex $primary.Index
        }
    }

    It 'clears the dimmer cut-out on an overlay the selection has left' {
        $fixture = New-SnipOverlayTestFixture
        $fixture.State.CursorX = 100
        $fixture.State.CursorY = 100
        $result = Show-SmartOverlay -Services $fixture.Services -TestAction {
            param($kit)
            $left = Get-SnipOverlayTestWindow $kit 'left-125'
            $primary = Get-SnipOverlayTestWindow $kit 'primary-100'
            & $kit.BeginDrag
            $fixture.State.CursorX = -300
            $fixture.State.CursorY = 500
            & $kit.QueuePointer
            & $kit.RenderTick
            Should-BeFalse $left.Visual.Cutout.IsEmpty
            $fixture.State.CursorX = 600
            & $kit.QueuePointer
            & $kit.RenderTick
            Should-BeFalse $primary.Visual.Cutout.IsEmpty
            Should-BeTrue $left.Visual.Cutout.IsEmpty
            Should-BeTrue $left.Visual.Chip.IsEmpty
            Should-BeFalse $primary.Visual.Chip.IsEmpty
            & $kit.Cancel
        }.GetNewClosure()

        Assert-SnipOverlayCancelled -Result $result
    }

    It 'keeps the instruction pill on the pointer monitor only before a drag' {
        $fixture = New-SnipOverlayTestFixture
        $fixture.State.CursorX = 100
        $fixture.State.CursorY = 100
        $result = Show-SmartOverlay -Services $fixture.Services -TestAction {
            param($kit)
            $left = Get-SnipOverlayTestWindow $kit 'left-125'
            $primary = Get-SnipOverlayTestWindow $kit 'primary-100'
            & $kit.QueuePointer
            & $kit.RenderTick
            Should-BeFalse $primary.Visual.Hint.IsEmpty
            Should-BeTrue $left.Visual.Hint.IsEmpty
            Should-BeTrue $primary.Visual.Chip.IsEmpty

            $fixture.State.CursorX = -800
            & $kit.QueuePointer
            & $kit.RenderTick
            Should-BeFalse $left.Visual.Hint.IsEmpty
            Should-BeTrue $primary.Visual.Hint.IsEmpty
            & $kit.Cancel
        }.GetNewClosure()

        Assert-SnipOverlayCancelled -Result $result
    }

    It 'reads out the pointer position and the colour of the pixel under it' {
        $fixture = New-SnipOverlayTestFixture
        $snapshot = New-SnipOverlayTestSnapshot
        # Physical (900,600) is snapshot column 2500: virtual origin is -1600.
        $snapshot.SetPixel(2500, 600, [System.Drawing.Color]::FromArgb(255, 0x3B, 0x42, 0x52))
        $fixture.State.Snapshot = $snapshot
        $observed = @{}
        $result = Show-SmartOverlay -Services $fixture.Services -TestAction {
            param($kit)
            $primary = Get-SnipOverlayTestWindow $kit 'primary-100'
            $fixture.State.CursorX = 900
            $fixture.State.CursorY = 600
            & $kit.QueuePointer
            & $kit.RenderTick
            $observed.Coords = $kit.Session.LoupeCoordinates
            $observed.Hex = $kit.Session.LoupeHex
            $observed.Pixel = $kit.Session.LoupePixel
            $observed.Loupe = $primary.Visual.Loupe
            $font = $null
            $observed.Layout = $kit.Session.ReadoutLayout($observed.Coords, $observed.Hex, 1.0, [ref]$font)
            $observed.Bitmap = $kit.Session.Render($primary.Index)
            & $kit.Cancel
        }.GetNewClosure()

        try {
            Assert-SnipOverlayCancelled -Result $result
            Should-Be $observed.Coords '900, 600'
            Should-Be $observed.Hex '#3B4252'
            Should-Be $observed.Pixel.R 0x3B
            # The swatch shows the sampled colour on the chrome strip.
            $palette = Get-SnipOverlayPalette
            $chrome = [System.Drawing.Color]::FromArgb($palette[2])
            $swatch = $observed.Layout[1]
            $stripTop = $observed.Loupe.Y + 1 + 120
            Should-BeRgb (Get-SnipTestRgb $observed.Bitmap ([int]($observed.Loupe.X + $swatch.X + $swatch.Width / 2)) `
                ([int]($stripTop + $swatch.Y + $swatch.Height / 2))) @(0x3B, 0x42, 0x52)
            Should-BeRgb (Get-SnipTestRgb $observed.Bitmap ($observed.Loupe.X + 3) ($stripTop + 2)) `
                @($chrome.R, $chrome.G, $chrome.B)
        } finally {
            if ($null -ne $observed.Bitmap) { $observed.Bitmap.Dispose() }
        }
    }

    It 'shows a hint pill at the bottom centre naming only keys that work' {
        $fixture = New-SnipOverlayTestFixture
        $fixture.State.CursorX = 100
        $fixture.State.CursorY = 100
        $observed = @{}
        $result = Show-SmartOverlay -Services $fixture.Services -TestAction {
            param($kit)
            $primary = Get-SnipOverlayTestWindow $kit 'primary-100'
            & $kit.QueuePointer
            & $kit.RenderTick
            $observed.Hint = $primary.Visual.Hint
            $observed.Width = $primary.Bounds.Width
            $observed.Height = $primary.Bounds.Height
            # The one key the pill advertises really cancels the capture.
            [void][SnipTestNative]::SendMessage($primary.Hwnd, 0x0100, [IntPtr]0x1B, [IntPtr]::Zero)
            $observed.Closing = $kit.Context.Closing
        }.GetNewClosure()

        Assert-SnipOverlayCancelled -Result $result
        $hint = $observed.Hint
        Should-Be $hint.Height 32
        Should-Be ([math]::Abs(($hint.X + $hint.Width / 2) - $observed.Width / 2) -le 1) $true
        Should-Be $hint.Bottom ($observed.Height - 24)
        Should-Be ([SnipOverlaySession]::HintMessage) 'Drag a region or click a window'
        Should-Be ([SnipOverlaySession]::HintKey) 'Esc'
        Should-Be ([SnipOverlaySession]::HintAction) 'cancel'
        Should-BeTrue $observed.Closing
    }

    It 'keeps the loupe off the hint pill near the bottom centre' {
        $fixture = New-SnipOverlayTestFixture
        $observed = @{ Loupe=$null; Hint=$null }
        $result = Show-SmartOverlay -Services $fixture.Services -TestAction {
            param($kit)
            $primary = Get-SnipOverlayTestWindow $kit 'primary-100'
            # Just left of the pill and low: the loupe's first choice (right
            # of and above the pointer) would clip the pill's left end.
            $fixture.State.CursorX = 700
            $fixture.State.CursorY = 1040
            & $kit.QueuePointer
            & $kit.RenderTick
            $observed.Hint = $primary.Visual.Hint
            $observed.Loupe = $primary.Visual.Loupe
            & $kit.Cancel
        }.GetNewClosure()

        Assert-SnipOverlayCancelled -Result $result
        Should-BeTrue ($observed.Hint.Width -gt 0)
        Should-BeFalse (Test-SnipRectanglesOverlap $observed.Hint $observed.Loupe)
    }

    It 'draws cyan guides through the pointer, across the seam it crosses' {
        $fixture = New-SnipOverlayTestFixture
        $fixture.State.Snapshot = New-SnipOverlayTestSnapshot
        $observed = @{}
        $result = Show-SmartOverlay -Services $fixture.Services -TestAction {
            param($kit)
            $left = Get-SnipOverlayTestWindow $kit 'left-125'
            $primary = Get-SnipOverlayTestWindow $kit 'primary-100'
            $fixture.State.CursorX = 1200
            $fixture.State.CursorY = 400
            & $kit.QueuePointer
            & $kit.RenderTick
            $observed.PrimaryH = $primary.Visual.GuideH
            $observed.PrimaryV = $primary.Visual.GuideV
            $observed.LeftH = $left.Visual.GuideH
            $observed.LeftV = $left.Visual.GuideV
            $observed.Bitmap = $kit.Session.Render($primary.Index)
            & $kit.Cancel
        }.GetNewClosure()

        try {
            Assert-SnipOverlayCancelled -Result $result
            Should-Be $observed.PrimaryH ([System.Drawing.Rectangle]::new(0, 400, 1920, 1))
            Should-Be $observed.PrimaryV ([System.Drawing.Rectangle]::new(1200, 0, 1, 1080))
            # y=400 is inside the left monitor too, so the row carries on there
            # (physical pixels, one each); x=1200 is not, so no column.
            Should-Be $observed.LeftH ([System.Drawing.Rectangle]::new(0, 400, 1600, 1))
            Should-BeTrue $observed.LeftV.IsEmpty
            # Accent at 55 %, over the 40 % scrim: subtle, not full-strength.
            $accent = [System.Drawing.Color]::FromArgb((Get-SnipOverlayPalette)[0])
            $mix = { param($top, $under) [int][math]::Round($top * 140 / 255 + $under * 115 / 255) }
            Should-BeRgb (Get-SnipTestRgb $observed.Bitmap 1700 400) `
                @((& $mix $accent.R 120), (& $mix $accent.G 60), (& $mix $accent.B 30)) -Tol 2
            Should-BeRgb (Get-SnipTestRgb $observed.Bitmap 1700 402) @(120, 60, 30)
        } finally {
            if ($null -ne $observed.Bitmap) { $observed.Bitmap.Dispose() }
        }
    }

    It 'keeps guides and a live drag cut-out in a local session' {
        $fixture = New-SnipOverlayTestFixture
        $fixture.State.CursorX = 100
        $fixture.State.CursorY = 100
        $observed = @{}
        $result = Show-SmartOverlay -Services $fixture.Services -TestAction {
            param($kit)
            $primary = Get-SnipOverlayTestWindow $kit 'primary-100'
            $observed.Remote = $kit.Context.RemoteSession
            & $kit.BeginDrag
            $fixture.State.CursorX = 500
            $fixture.State.CursorY = 400
            & $kit.QueuePointer
            & $kit.RenderTick
            $observed.Cutout = $primary.Visual.Cutout
            $observed.Selection = $primary.SelectionPart
            $observed.Guide = $primary.Visual.GuideH
            $observed.Loupe = $primary.Visual.Loupe
            & $kit.Cancel
        }.GetNewClosure()

        Assert-SnipOverlayCancelled -Result $result
        Should-BeFalse $observed.Remote
        Should-Be $observed.Cutout $observed.Selection
        Should-BeFalse $observed.Guide.IsEmpty
        Should-BeFalse $observed.Loupe.IsEmpty
    }

    It 'runs lean in a remote session: no guides, loupe on pause, whole scrim' {
        $fixture = New-SnipOverlayTestFixture
        $fixture.Services.RemoteSession = $true
        $fixture.State.CursorX = 100
        $fixture.State.CursorY = 100
        $observed = @{}
        $result = Show-SmartOverlay -Services $fixture.Services -TestAction {
            param($kit)
            $session = $kit.Session
            $primary = Get-SnipOverlayTestWindow $kit 'primary-100'
            $observed.Remote = $kit.Context.RemoteSession
            $observed.SessionRemote = $session.Remote
            $observed.GuideH = $primary.Visual.GuideH
            $observed.GuideV = $primary.Visual.GuideV
            $observed.HoverCutout = $primary.Visual.Cutout
            $observed.FirstLoupe = $primary.Visual.Loupe
            $frames = $session.FrameCount

            # Same physical pixel: the queued work is dropped, nothing redraws.
            & $kit.QueuePointer
            & $kit.RenderTick
            $observed.SameFrames = $session.FrameCount - $frames

            # A move hides the loupe until the pointer rests...
            $fixture.State.CursorX = 101
            & $kit.QueuePointer
            & $kit.RenderTick
            $observed.MovingLoupe = $primary.Visual.Loupe
            # ...and the pause timer brings it back where the pointer stopped.
            $timerWindow = $session.Windows[0].Hwnd
            [void][SnipTestNative]::SendMessage($timerWindow, 0x0113,
                [IntPtr][SnipOverlaySession]::LoupeTimer, [IntPtr]::Zero)
            $observed.RestingLoupe = $primary.Visual.Loupe
            $observed.Coords = $session.LoupeCoordinates

            # A drag keeps the scrim whole and outlines the selection.
            & $kit.BeginDrag
            $fixture.State.CursorX = 600
            $fixture.State.CursorY = 500
            & $kit.QueuePointer
            & $kit.RenderTick
            $observed.DragCutout = $primary.Visual.Cutout
            $observed.DragMarquee = $primary.Visual.Marquee
            $observed.Chip = $primary.ChipText
            $observed.DragGuide = $primary.Visual.GuideH
            & $kit.Cancel
        }.GetNewClosure()

        Assert-SnipOverlayCancelled -Result $result
        Should-BeTrue $observed.Remote
        Should-BeTrue $observed.SessionRemote
        Should-BeTrue $observed.GuideH.IsEmpty
        Should-BeTrue $observed.GuideV.IsEmpty
        # The hover cut-out is kept: it changes only when the window does.
        Should-BeFalse $observed.HoverCutout.IsEmpty
        Should-BeFalse $observed.FirstLoupe.IsEmpty
        Should-Be $observed.SameFrames 0
        Should-BeTrue $observed.MovingLoupe.IsEmpty
        Should-BeFalse $observed.RestingLoupe.IsEmpty
        Should-Be $observed.Coords '101, 100'
        Should-BeTrue $observed.DragCutout.IsEmpty
        Should-BeFalse $observed.DragMarquee.IsEmpty
        # The anchor is where the pointer was at the press, x=101.
        Should-Be $observed.Chip "499 $([char]0x00D7) 400"
        Should-BeTrue $observed.DragGuide.IsEmpty
    }

    It 'commits the hovered window on a remote click without waiting for a frame' {
        $fixture = New-SnipOverlayTestFixture
        $fixture.Services.RemoteSession = $true
        $fixture.State.CursorX = -700
        $fixture.State.CursorY = 600
        $result = Show-SmartOverlay -Services $fixture.Services -TestAction {
            param($kit)
            # The overlay opened off the window; the pointer then moves onto
            # it and presses with no frame in between.
            $fixture.State.CursorX = 100
            $fixture.State.CursorY = 100
            & $kit.BeginDrag
            & $kit.CompleteDrag
        }.GetNewClosure()

        if ($result.Result -ne 'Completed' -and $null -ne $result.ErrorRecord) {
            throw $result.ErrorRecord.Exception
        }
        Should-Be $result.Result 'Completed'
        Should-Be $result.Selection.X -200
        Should-Be $result.Selection.Y 40
        Should-Be $result.Selection.Width 400
        Should-Be $result.Selection.Height 300
    }

    It 'self-cancels an idle overlay set that has lost the foreground' {
        $fixture = New-SnipOverlayTestFixture
        $observed = @{ Context=$null }
        $result = Show-SmartOverlay -Services $fixture.Services `
            -IdleTimeout ([timespan]::FromMilliseconds(50)) -TestAction {
                param($kit)
                $observed.Context = $kit.Context
                # Nothing has touched the overlay for longer than the timeout,
                # and $state.ForegroundHwnd is zero, so no overlay owns focus.
                $kit.Session.LastInputUtc = [datetime]::UtcNow.AddSeconds(-5)
                & $kit.RenderTick
            }.GetNewClosure()

        Assert-SnipOverlayCancelled -Result $result
        Should-BeTrue $observed.Context.IdleCancelled
        Should-BeTrue $observed.Context.Closing
        Should-Be $fixture.State.Diagnostics.Count 1
        Should-BeTrue ($fixture.State.Diagnostics[0] -match 'self-cancelled')
        Should-Be $fixture.State.Snapshot.DisposeCount 1
        Should-Be $fixture.State.UnregisterHandles.Count 2
    }

    It 'leaves an idle overlay alone while one of its windows holds the foreground' {
        $fixture = New-SnipOverlayTestFixture
        $observed = @{ Context=$null }
        $result = Show-SmartOverlay -Services $fixture.Services `
            -IdleTimeout ([timespan]::FromMilliseconds(50)) -TestAction {
                param($kit)
                $observed.Context = $kit.Context
                $fixture.State.ForegroundHwnd = $kit.Session.Windows[0].Hwnd
                $kit.Session.LastInputUtc = [datetime]::UtcNow.AddSeconds(-5)
                & $kit.RenderTick
                Should-BeFalse $kit.Context.Closing
                & $kit.Cancel
            }.GetNewClosure()

        Assert-SnipOverlayCancelled -Result $result
        Should-BeFalse $observed.Context.IdleCancelled
        Should-Be $fixture.State.Diagnostics.Count 0
    }

    It 'does not abandon a drag that is under way but momentarily still' {
        $fixture = New-SnipOverlayTestFixture
        $fixture.State.CursorX = 100
        $fixture.State.CursorY = 100
        $observed = @{ Context=$null }
        $result = Show-SmartOverlay -Services $fixture.Services `
            -IdleTimeout ([timespan]::FromMilliseconds(50)) -TestAction {
                param($kit)
                $observed.Context = $kit.Context
                & $kit.BeginDrag
                $kit.Session.LastInputUtc = [datetime]::UtcNow.AddSeconds(-5)
                & $kit.RenderTick
                Should-BeFalse $kit.Context.Closing
                & $kit.Cancel
            }.GetNewClosure()

        Assert-SnipOverlayCancelled -Result $result
        Should-BeFalse $observed.Context.IdleCancelled
        Should-Be $fixture.State.Diagnostics.Count 0
    }

    It 'refreshes the idle clock on pointer, key and drag input' {
        $fixture = New-SnipOverlayTestFixture
        $observed = @{}
        $result = Show-SmartOverlay -Services $fixture.Services -TestAction {
            param($kit)
            $session = $kit.Session
            $stale = [datetime]::UtcNow.AddHours(-1)
            $session.LastInputUtc = $stale
            & $kit.QueuePointer
            $observed.Queue = $session.LastInputUtc -gt $stale
            $session.LastInputUtc = $stale
            [void][SnipTestNative]::SendMessage($session.Windows[0].Hwnd, 0x0200, [IntPtr]::Zero, [IntPtr]::Zero)
            $observed.Move = $session.LastInputUtc -gt $stale
            $session.LastInputUtc = $stale
            [void][SnipTestNative]::SendMessage($session.Windows[0].Hwnd, 0x0100, [IntPtr]0x10, [IntPtr]::Zero)
            $observed.Key = $session.LastInputUtc -gt $stale
            $session.LastInputUtc = $stale
            & $kit.BeginDrag
            $observed.Drag = $session.LastInputUtc -gt $stale
            & $kit.Cancel
        }.GetNewClosure()

        Assert-SnipOverlayCancelled -Result $result
        Should-BeTrue $observed.Queue
        Should-BeTrue $observed.Move
        Should-BeTrue $observed.Key
        Should-BeTrue $observed.Drag
    }

    It 'uses system overlay fills in High Contrast' {
        $fixture = New-SnipOverlayTestFixture
        $fixture.Services.HighContrast = $true
        $fixture.State.Snapshot = New-SnipOverlayTestSnapshot
        $fixture.State.CursorX = 300
        $fixture.State.CursorY = 300
        $observed = @{}
        $result = Show-SmartOverlay -Services $fixture.Services -TestAction {
            param($kit)
            $primary = Get-SnipOverlayTestWindow $kit 'primary-100'
            & $kit.BeginDrag
            $fixture.State.CursorX = 900
            $fixture.State.CursorY = 800
            & $kit.QueuePointer
            & $kit.RenderTick
            $observed.Bitmap = $kit.Session.Render($primary.Index)
            & $kit.Cancel
        }.GetNewClosure()

        try {
            Assert-SnipOverlayCancelled -Result $result
            $window = [System.Drawing.SystemColors]::Window
            $highlight = [System.Drawing.SystemColors]::Highlight
            Should-BeRgb (Get-SnipTestRgb $observed.Bitmap 1500 200) @($window.R, $window.G, $window.B)
            Should-BeRgb (Get-SnipTestRgb $observed.Bitmap 500 500) @($highlight.R, $highlight.G, $highlight.B)
        } finally {
            if ($null -ne $observed.Bitmap) { $observed.Bitmap.Dispose() }
        }
    }

    It 'closes windows, unregisters them and frees the snapshot for every surface result' {
        foreach ($surfaceResult in 'Completed','UserCancelled','Preempted','Failed','Shutdown') {
            $fixture = New-SnipOverlayTestFixture
            $observed = @{ Session=$null }
            $result = Show-SmartOverlay -Services $fixture.Services -TestAction {
                param($kit)
                $observed.Session = $kit.Session
                if ($surfaceResult -eq 'Completed') {
                    $kit.Context.Selection = [pscustomobject][ordered]@{
                        X=-20; Y=10; Width=40; Height=30
                    }
                }
                & $kit.Close $surfaceResult
            }.GetNewClosure()

            Should-Be $result.Result $surfaceResult
            Should-Be $fixture.State.RegisterHandles.Count 2
            Should-Be $fixture.State.UnregisterHandles.Count 2
            Should-Be $fixture.State.Snapshot.DisposeCount 1
            Should-BeTrue $observed.Session.Closing
            foreach ($window in $observed.Session.Windows) {
                Should-BeTrue $window.Closed
                Should-BeFalse ([SnipOverlayNative]::IsWindowVisible($window.Hwnd))
            }
        }
    }

    It 'closes a readiness-declined overlay set before any HWND exists' {
        $fixture = New-SnipOverlayTestFixture
        $observed = @{ Session=$null }
        $result = Show-SmartOverlay -Services $fixture.Services -OnSurfaceReady {
            param($surface)
            $observed.Session = $surface.Session
            & $surface.Close 'Preempted'
            $false
        }.GetNewClosure()

        Should-Be $result.Result 'Preempted'
        Should-Be $fixture.State.RegisterHandles.Count 0
        Should-Be $fixture.State.UnregisterHandles.Count 0
        Should-Be $fixture.State.PositionCalls 0
        Should-Be $fixture.State.Snapshot.DisposeCount 1
        foreach ($window in $observed.Session.Windows) {
            Should-BeFalse $window.Created
        }
    }

    It 'fails and cleans the complete overlay set when registering an HWND fails' {
        $fixture = New-SnipOverlayTestFixture
        $fixture.Services.RegisterWindow = {
            param($hwnd)
            [void]$fixture.State.RegisterHandles.Add([Int64]$hwnd)
            throw 'registry rejected the overlay'
        }.GetNewClosure()
        $observed = @{ Session=$null }
        $result = Show-SmartOverlay -Services $fixture.Services `
            -OnSurfaceReady { param($surface) $observed.Session = $surface.Session; $true }.GetNewClosure() `
            -TestAction { throw 'test action must not run' }

        Should-Be $result.Result 'Failed'
        Should-BeTrue ($result.ErrorRecord.Exception.Message -match 'registry rejected')
        Should-Be $fixture.State.RegisterHandles.Count 1
        Should-Be $fixture.State.UnregisterHandles.Count 1
        Should-Be $fixture.State.Snapshot.DisposeCount 1
        foreach ($window in $observed.Session.Windows) { Should-BeTrue $window.Closed }
    }

    It 'fails and cleans the complete overlay set when physical HWND positioning fails' {
        foreach ($failureMode in 'False','Throw') {
            $fixture = New-SnipOverlayTestFixture
            $fixture.State.TestActionRuns = 0
            $observed = @{ Session=$null }
            $fixture.Services.PositionWindow = {
                param($hwnd,$layout)
                $fixture.State.PositionCalls++
                if ($failureMode -eq 'Throw') { throw "SetWindowPos failed for monitor '$($layout.Id)'." }
                $false
            }.GetNewClosure()
            $result = Show-SmartOverlay -Services $fixture.Services `
                -OnSurfaceReady {
                    param($surface)
                    $observed.Session = $surface.Session
                    $true
                }.GetNewClosure() `
                -TestAction {
                    param($kit)
                    $fixture.State.TestActionRuns++
                    & $kit.Cancel
                }.GetNewClosure()

            Should-Be $result.Result 'Failed'
            Should-Be $fixture.State.PositionCalls 1
            Should-Be $fixture.State.TestActionRuns 0
            Should-BeTrue ($result.ErrorRecord.Exception.Message -match
                'SetWindowPos.*left-125')
            Should-Be $fixture.State.Snapshot.DisposeCount 1
            Should-BeGreaterThan $fixture.State.RegisterHandles.Count 0
            Should-Be $fixture.State.UnregisterHandles.Count `
                $fixture.State.RegisterHandles.Count
            foreach ($window in $observed.Session.Windows) { Should-BeTrue $window.Closed }
        }
    }

    It 'fails the capture with the fault when a native overlay callback throws' {
        $fixture = New-SnipOverlayTestFixture
        $result = Show-SmartOverlay -Services $fixture.Services -TestAction {
            param($kit)
            $kit.Session.PointerSource = [Func[System.Drawing.Point]]{ throw 'pointer probe exploded' }
            # The window procedure catches it and fails the whole set.
            [void][SnipTestNative]::SendMessage($kit.Session.Windows[0].Hwnd, 0x0201, [IntPtr]::Zero, [IntPtr]::Zero)
        }.GetNewClosure()

        Should-Be $result.Result 'Failed'
        Should-BeTrue ($null -ne $result.ErrorRecord)
        Should-BeTrue ($result.ErrorRecord.Exception.ToString() -match 'pointer probe exploded')
        Should-Be $fixture.State.UnregisterHandles.Count 2
        Should-Be $fixture.State.Snapshot.DisposeCount 1
    }

    It 'lets the runtime coordinator create the Smart crop from returned geometry' {
        $selection = [pscustomobject][ordered]@{ X=-500; Y=100; Width=1000; Height=500 }
        $state = @{ Seen=$null; Hide=0; Restore=0; Crop=$null }
        $overlay = {
            param($ready,$coordinator,$request)
            & $ready ([pscustomobject]@{ Close={ param($result) } }) | Out-Null
            [pscustomobject][ordered]@{
                Result='Completed'; Selection=$selection; Bitmap=$null; ErrorRecord=$null
            }
        }.GetNewClosure()
        $services = New-SnipRuntimeCaptureServices -SmartOverlay $overlay `
            -HideWindows { $state.Hide++; @() }.GetNewClosure() `
            -RestoreWindows { param($hidden) $state.Restore++ }.GetNewClosure() `
            -CaptureRectangle {
                param($bounds)
                $state.Seen = $bounds
                $state.Crop = New-OwnershipProbe -Id smart-crop
                $state.Crop
            }.GetNewClosure()
        $request = New-SnipCaptureRequest -Mode Smart -Source GeometryOnly
        $coordinator = New-SnipCaptureCoordinator -Services $services
        $coordinator.ActiveRequest = $request
        $coordinator.Phase = 'CaptureStarting'

        $result = & $services.SmartCapture $coordinator $request

        Should-BeTrue ([object]::ReferenceEquals($result, $state.Crop))
        Should-Be $state.Seen.X -500
        Should-Be $state.Seen.Y 100
        Should-Be $state.Seen.Width 1000
        Should-Be $state.Seen.Height 500
        Should-Be $state.Hide 1
        Should-Be $state.Restore 1
        $state.Crop.Dispose()
    }

    It 'rejects malformed or zero-area Smart geometry without creating a crop' {
        foreach ($selection in @(
            [pscustomobject]@{ X=0; Y=0; Width=0; Height=20 },
            [pscustomobject]@{ X=0; Y=0; Width=20 }
        )) {
            $state = @{ Crop=0 }
            $overlay = {
                param($ready,$coordinator,$request)
                & $ready ([pscustomobject]@{ Close={ param($result) } }) | Out-Null
                [pscustomobject]@{ Result='Completed'; Selection=$selection; Bitmap=$null }
            }.GetNewClosure()
            $services = New-SnipRuntimeCaptureServices -SmartOverlay $overlay `
                -CaptureRectangle { param($bounds) $state.Crop++; throw 'must not crop' }.GetNewClosure()
            $request = New-SnipCaptureRequest -Mode Smart -Source InvalidGeometry
            $coordinator = New-SnipCaptureCoordinator -Services $services
            $coordinator.ActiveRequest = $request
            $coordinator.Phase = 'CaptureStarting'

            $result = & $services.SmartCapture $coordinator $request

            Should-Be $result.Result 'UserCancelled'
            Should-Be $state.Crop 0
        }
    }
}

Describe 'Preview ownership transfer' {
    It 'transfers only after Preview accepts and leaves disposal to Preview' {
        $capture = New-OwnershipProbe -Id accepted
        $result = Invoke-SnipPreviewTransfer -Bitmap $capture -Preview {
            param($bitmap,$accept)
            $bitmap.Touch()
            & $accept
            $bitmap.Touch()
            'Completed'
        }

        Should-BeTrue $result.OwnershipTransferred
        Should-Be $result.Result 'Completed'
        Should-Be $capture.DisposeCount 0
        Should-Be $capture.TouchCount 2
    }

    It 'disposes once when Preview fails before acceptance' {
        $capture = New-OwnershipProbe -Id before-accept
        $result = Invoke-SnipPreviewTransfer -Bitmap $capture -Preview {
            param($bitmap,$accept)
            $bitmap.Touch()
            throw 'construction failed'
        }

        Should-BeFalse $result.OwnershipTransferred
        Should-Be $result.Result 'Failed'
        Should-Be $capture.DisposeCount 1
    }

    It 'does not coordinator-dispose when Preview fails after acceptance' {
        $capture = New-OwnershipProbe -Id after-accept
        $result = Invoke-SnipPreviewTransfer -Bitmap $capture -Preview {
            param($bitmap,$accept)
            & $accept
            try {
                $bitmap.Touch()
                throw 'opening failed'
            } finally {
                $bitmap.Dispose()
            }
        }

        Should-BeTrue $result.OwnershipTransferred
        Should-Be $result.Result 'Failed'
        Should-Be $capture.DisposeCount 1
        Should-Be $capture.TouchCount 1
    }

    It 'disposes every unaccepted taxonomy result exactly once' {
        foreach ($surfaceResult in 'Completed','UserCancelled','Preempted','Failed','Shutdown') {
            $capture = New-OwnershipProbe -Id $surfaceResult
            $result = Invoke-SnipPreviewTransfer -Bitmap $capture -Preview {
                param($bitmap,$accept)
                $bitmap.Touch()
                $surfaceResult
            }.GetNewClosure()
            Should-Be $result.Result $surfaceResult
            Should-BeFalse $result.OwnershipTransferred
            Should-Be $capture.DisposeCount 1
        }
    }

    It 'survives 100 accepted real bitmaps and strict probes without reuse or double disposal' {
        $realBitmaps = [System.Collections.ArrayList]::new()
        $probes = [System.Collections.ArrayList]::new()
        for ($iteration = 1; $iteration -le 100; $iteration++) {
            $bitmap = [System.Drawing.Bitmap]::new(8, 8)
            foreach ($prior in $realBitmaps) {
                Should-BeFalse ([object]::ReferenceEquals($bitmap, $prior))
            }
            [void]$realBitmaps.Add($bitmap)
            $realResult = Invoke-SnipPreviewTransfer -Bitmap $bitmap -Preview {
                param($owned,$accept)
                & $accept
                try {
                    $owned.SetPixel(0, 0, [System.Drawing.Color]::FromArgb(255, 1, 2, 3))
                    $pixel = $owned.GetPixel(0, 0)
                    Should-Be $pixel.R 1
                } finally {
                    $owned.Dispose()
                }
                'UserCancelled'
            }
            Should-BeTrue $realResult.OwnershipTransferred
            Should-Be $realResult.Result 'UserCancelled'

            $probe = New-OwnershipProbe -Id "iteration-$iteration"
            [void]$probes.Add($probe)
            $probeResult = Invoke-SnipPreviewTransfer -Bitmap $probe -Preview {
                param($owned,$accept)
                & $accept
                try { $owned.Touch() } finally { $owned.Dispose() }
                'Completed'
            }
            Should-BeTrue $probeResult.OwnershipTransferred
            Should-Be $probe.DisposeCount 1
        }
        Should-Be $realBitmaps.Count 100
        Should-Be $probes.Count 100
        Should-Be (@($probes | Where-Object DisposeCount -ne 1).Count) 0
    }

    It 'calls ownership acceptance only after Preview installs Closed cleanup' {
        $bitmap = [System.Drawing.Bitmap]::new(16, 16)
        $acceptance = @{ Accepted = $false }
        $result = Show-PreviewWindow -Bitmap $bitmap -OnOwnershipAccepted {
            param($ownershipState)
            Should-BeTrue $ownershipState.CleanupInstalled
            $acceptance.Accepted = $true
        }.GetNewClosure() -TestAction {
            param($kit)
            Should-BeTrue $acceptance.Accepted
        }.GetNewClosure()

        Should-BeTrue $acceptance.Accepted
        Should-Be $result 'UserCancelled'
    }
}

Describe 'Injected coordinator surface integration' {
    It 'relinquishes coordinator ownership before Stop can race accepted Preview cleanup' {
        $state = @{
            Capture = $null
            TouchAfterStop = $false
            Error = $null
            OwnedAfterAccept = $null
        }
        $services = [pscustomobject]@{
            FullCapture = {
                param($coordinator,$request)
                $state.Capture = New-OwnershipProbe -Id shutdown-race
                $state.Capture
            }.GetNewClosure()
            Preview = {
                param($bitmap,$accept,$coordinator,$request)
                & $accept
                $state.OwnedAfterAccept = $coordinator.OwnedBitmap
                Stop-SnipCaptureCoordinator -Coordinator $coordinator
                try {
                    $bitmap.Touch()
                    $state.TouchAfterStop = $true
                } catch {
                    $state.Error = $_
                } finally {
                    if (-not $bitmap.Disposed) { $bitmap.Dispose() }
                }
                'Shutdown'
            }.GetNewClosure()
        }
        $coordinator = New-SnipCaptureCoordinator -Services $services -Post { param($work) & $work }

        Request-SnipCapture -Coordinator $coordinator -Mode Full -Source ShutdownRace | Out-Null

        if (-not $state.TouchAfterStop) {
            throw "Touch after Stop failed; ownedAfterAcceptNull=$($null -eq $state.OwnedAfterAccept); dispose=$($state.Capture.DisposeCount); error=$($state.Error.Exception.Message); phase=$($coordinator.Phase); ownedNull=$($null -eq $coordinator.OwnedBitmap)"
        }
        Should-Be $state.Error $null
        Should-Be $state.OwnedAfterAccept $null
        Should-Be $state.Capture.DisposeCount 1
        Should-Be $coordinator.OwnedBitmap $null
        Should-Be $coordinator.Phase 'ShuttingDown'
    }

    It 'runs 100 captures through coordinator acceptance and real Preview Closed cleanup' {
        $state = @{
            Captures = [System.Collections.ArrayList]::new()
            PreviewCount = 0
        }
        $services = [pscustomobject]@{
            FullCapture = {
                param($coordinator,$request)
                $capture = [System.Drawing.Bitmap]::new(8, 8)
                foreach ($prior in $state.Captures) {
                    Should-BeFalse ([object]::ReferenceEquals($capture, $prior))
                }
                [void]$state.Captures.Add($capture)
                $capture
            }.GetNewClosure()
            Preview = {
                param($bitmap,$accept,$coordinator,$request)
                $previewContext = [pscustomobject]@{
                    Bitmap = $bitmap
                    State = $state
                }
                $testAction = {
                    param($kit)
                    $previewContext.Bitmap.SetPixel(
                        0, 0, [System.Drawing.Color]::FromArgb(255, 7, 8, 9))
                    $pixel = $previewContext.Bitmap.GetPixel(0, 0)
                    Should-Be $pixel.R 7
                    $previewContext.State.PreviewCount++
                }.GetNewClosure()
                Show-PreviewWindow -Bitmap $bitmap -OnOwnershipAccepted $accept `
                    -TestAction $testAction
            }.GetNewClosure()
        }
        $coordinator = New-SnipCaptureCoordinator -Services $services -Post { param($work) & $work }

        for ($iteration = 1; $iteration -le 100; $iteration++) {
            Request-SnipCapture -Coordinator $coordinator -Mode Full `
                -Source "coordinator-$iteration" | Out-Null
        }

        Should-Be $state.Captures.Count 100
        Should-Be $state.PreviewCount 100
        foreach ($capture in $state.Captures) {
            $disposed = $false
            try { $capture.GetPixel(0, 0) | Out-Null } catch { $disposed = $true }
            Should-BeTrue $disposed
        }
        Should-Be $coordinator.OwnedBitmap $null
        Should-Be $coordinator.MaxPumpDepth 1
        Should-Be $coordinator.Phase 'Idle'
    }

    It 'keeps CaptureStarting until the Smart service publishes a closable surface' {
        $observed = @{ CaptureStarting = $false; Installed = $false }
        $services = [pscustomobject]@{
            SmartCapture = {
                param($coordinator,$request)
                $observed.CaptureStarting = ($coordinator.Phase -eq 'CaptureStarting')
                $coordinator.ActiveSurface = [pscustomobject]@{ Close = { param($result) } }
                $coordinator.Phase = 'Selecting'
                $observed.Installed = ($null -ne $coordinator.ActiveSurface)
                [pscustomobject]@{ Result = 'UserCancelled'; Bitmap = $null }
            }.GetNewClosure()
        }
        $coordinator = New-SnipCaptureCoordinator -Services $services -Post { param($work) & $work }

        Request-SnipCapture -Coordinator $coordinator -Mode Smart -Source Hotkey | Out-Null
        Should-BeTrue $observed.CaptureStarting
        Should-BeTrue $observed.Installed
        Should-Be $coordinator.Phase 'Idle'
    }

    It 'publishes the normal Smart surface through the production readiness callback' {
        $state = @{
            PhaseBefore = $null
            PhaseAfter = $null
            Accepted = $null
            Installed = $false
            Surface = [pscustomobject]@{
                Id = [guid]::NewGuid()
                Close = { param($result) }
            }
        }
        $overlay = {
            param($ready,$coordinator,$request)
            $state.PhaseBefore = $coordinator.Phase
            $state.Accepted = & $ready $state.Surface
            $state.Installed = ($coordinator.ActiveSurface.Id -eq $state.Surface.Id)
            $state.PhaseAfter = $coordinator.Phase
            [pscustomobject]@{ Result = 'UserCancelled'; Bitmap = $null }
        }.GetNewClosure()
        $services = New-SnipRuntimeCaptureServices -SmartOverlay $overlay
        $coordinator = New-SnipCaptureCoordinator -Services $services `
            -Post { param($work) & $work }

        Request-SnipCapture -Coordinator $coordinator -Mode Smart -Source NormalReady | Out-Null

        Should-Be $state.PhaseBefore 'CaptureStarting'
        Should-BeTrue $state.Accepted
        Should-BeTrue $state.Installed
        Should-Be $state.PhaseAfter 'Selecting'
        Should-Be $coordinator.Phase 'Idle'
    }

    It 'preempts Smart overlays reentrantly at hide, snapshot, and readiness boundaries' {
        Should-BeTrue (Get-Command New-SnipRuntimeCaptureServices).Parameters.ContainsKey('SmartOverlay')

        foreach ($boundary in 'Hide','Snapshot','Readiness') {
            $state = @{
                Boundary = $boundary
                ObservedPhases = [System.Collections.ArrayList]::new()
                PhaseAfterReadiness = $null
                OverlayResult = $null
                Snapshot = New-OwnershipProbe -Id "preempt-$boundary"
                FullCount = 0
                PreviewCount = 0
            }
            $overlay = {
                param($ready,$coordinator,$request)
                $context = [pscustomobject]@{
                    Ready = $ready
                    Coordinator = $coordinator
                    State = $state
                }
                $hide = {
                    if ($context.State.Boundary -eq 'Hide') {
                        [void]$context.State.ObservedPhases.Add($context.Coordinator.Phase)
                        Request-SnipCapture -Coordinator $context.Coordinator `
                            -Mode Full -Source "pending-$($context.State.Boundary)" | Out-Null
                    }
                    @()
                }.GetNewClosure()
                $capture = {
                    param($bounds)
                    if ($context.State.Boundary -eq 'Snapshot') {
                        [void]$context.State.ObservedPhases.Add($context.Coordinator.Phase)
                        Request-SnipCapture -Coordinator $context.Coordinator `
                            -Mode Full -Source "pending-$($context.State.Boundary)" | Out-Null
                    }
                    $context.State.Snapshot
                }.GetNewClosure()
                $readiness = {
                    param($surface)
                    if ($context.State.Boundary -eq 'Readiness') {
                        [void]$context.State.ObservedPhases.Add($context.Coordinator.Phase)
                        Request-SnipCapture -Coordinator $context.Coordinator `
                            -Mode Full -Source "pending-$($context.State.Boundary)" | Out-Null
                    }
                    $accepted = & ([scriptblock]$context.Ready) $surface
                    $context.State.PhaseAfterReadiness = $context.Coordinator.Phase
                    $accepted
                }.GetNewClosure()
                $overlayResult = Show-SmartOverlay -OnSurfaceReady $readiness `
                    -HideWindows $hide -RestoreWindows { param($hidden) } `
                    -CaptureFactory $capture
                $context.State.OverlayResult = $overlayResult.Result
                $overlayResult
            }.GetNewClosure()
            $services = New-SnipRuntimeCaptureServices -SmartOverlay $overlay
            $services.FullCapture = {
                param($coordinator,$request)
                $state.FullCount++
                New-OwnershipProbe -Id "full-$boundary"
            }.GetNewClosure()
            $services.Preview = {
                param($bitmap,$accept,$coordinator,$request)
                & $accept
                try { $state.PreviewCount++ } finally { $bitmap.Dispose() }
                'UserCancelled'
            }.GetNewClosure()
            $coordinator = New-SnipCaptureCoordinator -Services $services `
                -Post { param($work) & $work }

            Request-SnipCapture -Coordinator $coordinator -Mode Smart `
                -Source "smart-$boundary" | Out-Null

            Should-Be @($state.ObservedPhases).Count 1
            Should-Be @($state.ObservedPhases)[0] 'CaptureStarting'
            Should-Be $state.PhaseAfterReadiness 'CaptureStarting'
            Should-Be $state.OverlayResult 'Preempted'
            Should-Be $state.Snapshot.DisposeCount 1
            Should-Be $state.FullCount 1
            Should-Be $state.PreviewCount 1
            Should-Be $coordinator.Phase 'Idle'
        }
    }

    It 'shuts down Smart overlays reentrantly at hide, snapshot, and readiness boundaries' {
        Should-BeTrue (Get-Command New-SnipRuntimeCaptureServices).Parameters.ContainsKey('SmartOverlay')

        foreach ($boundary in 'Hide','Snapshot','Readiness') {
            $state = @{
                Boundary = $boundary
                ObservedPhases = [System.Collections.ArrayList]::new()
                OverlayResult = $null
                Snapshot = New-OwnershipProbe -Id "shutdown-$boundary"
            }
            $overlay = {
                param($ready,$coordinator,$request)
                $context = [pscustomobject]@{
                    Ready = $ready
                    Coordinator = $coordinator
                    State = $state
                }
                $stop = {
                    [void]$context.State.ObservedPhases.Add($context.Coordinator.Phase)
                    Stop-SnipCaptureCoordinator -Coordinator $context.Coordinator
                }.GetNewClosure()
                $hide = {
                    if ($context.State.Boundary -eq 'Hide') { & $stop }
                    @()
                }.GetNewClosure()
                $capture = {
                    param($bounds)
                    if ($context.State.Boundary -eq 'Snapshot') { & $stop }
                    $context.State.Snapshot
                }.GetNewClosure()
                $readiness = {
                    param($surface)
                    if ($context.State.Boundary -eq 'Readiness') { & $stop }
                    & ([scriptblock]$context.Ready) $surface
                }.GetNewClosure()
                $overlayResult = Show-SmartOverlay -OnSurfaceReady $readiness `
                    -HideWindows $hide -RestoreWindows { param($hidden) } `
                    -CaptureFactory $capture
                $context.State.OverlayResult = $overlayResult.Result
                $overlayResult
            }.GetNewClosure()
            $services = New-SnipRuntimeCaptureServices -SmartOverlay $overlay
            $coordinator = New-SnipCaptureCoordinator -Services $services `
                -Post { param($work) & $work }

            Request-SnipCapture -Coordinator $coordinator -Mode Smart `
                -Source "smart-$boundary" | Out-Null

            Should-Be @($state.ObservedPhases).Count 1
            Should-Be @($state.ObservedPhases)[0] 'CaptureStarting'
            Should-Be $state.OverlayResult 'Shutdown'
            Should-Be $state.Snapshot.DisposeCount 1
            Should-BeTrue $coordinator.ShutdownRequested
            Should-Be $coordinator.Phase 'ShuttingDown'
            Should-Be $coordinator.ActiveSurface $null
        }
    }

    It 'maps every Preview surface result deterministically' {
        foreach ($surfaceResult in 'Completed','UserCancelled','Preempted','Failed','Shutdown') {
            $state = @{ Capture = $null }
            $services = [pscustomobject]@{
                FullCapture = {
                    param($coordinator,$request)
                    $state.Capture = New-OwnershipProbe -Id $surfaceResult
                    $state.Capture
                }.GetNewClosure()
                Preview = {
                    param($bitmap,$accept,$coordinator,$request)
                    & $accept
                    try { $bitmap.Touch() } finally { $bitmap.Dispose() }
                    $surfaceResult
                }.GetNewClosure()
            }
            $coordinator = New-SnipCaptureCoordinator -Services $services -Post { param($work) & $work }
            Request-SnipCapture -Coordinator $coordinator -Mode Full -Source Tray | Out-Null

            Should-Be $coordinator.LastResult $surfaceResult
            Should-Be $state.Capture.DisposeCount 1
            if ($surfaceResult -eq 'Shutdown') {
                Should-Be $coordinator.Phase 'ShuttingDown'
            } else {
                Should-Be $coordinator.Phase 'Idle'
            }
        }
    }
}

Describe 'Runtime Window capture services' {
    It 'uses transaction topology for Full and exact Display physical bounds' {
        $descriptors = @(
            [pscustomobject]@{ Id='portrait-left'; X=-1200; Y=-300; Width=1200; Height=1920; WorkX=-1200; WorkY=-260; WorkWidth=1200; WorkHeight=1880; DpiX=144; DpiY=192; IsPrimary=$false },
            [pscustomobject]@{ Id='primary'; X=0; Y=0; Width=1920; Height=1080; WorkX=0; WorkY=0; WorkWidth=1920; WorkHeight=1040; DpiX=96; DpiY=96; IsPrimary=$true }
        )
        $topology = New-SnipDisplayTopology -MonitorDescriptors $descriptors -RequestId runtime-targets
        $state = @{ Reads=0; Seen=[System.Collections.ArrayList]::new() }
        $services = New-SnipRuntimeCaptureServices `
            -GetTopology { $state.Reads++; $topology }.GetNewClosure() `
            -GetVirtualBounds { throw 'separate virtual-bounds seam must not run' } `
            -HideWindows { @() } `
            -RestoreWindows { param($hidden) } `
            -CaptureRectangle {
                param($bounds)
                [void]$state.Seen.Add("$($bounds.X),$($bounds.Y),$($bounds.Width),$($bounds.Height)")
                [System.Drawing.Bitmap]::new(2, 2)
            }.GetNewClosure()

        $full = & $services.FullCapture $null `
            (New-SnipCaptureRequest -Mode Full -Source FullTopology)
        $display = & $services.DisplayCapture $null `
            (New-SnipCaptureRequest -Mode Display -MonitorId portrait-left -Source DisplayTopology)

        Should-Be $state.Reads 2
        Should-Be ($state.Seen -join ';') '-1200,-300,3120,1920;-1200,-300,1200,1920'
        Should-BeTrue ([object]::ReferenceEquals($full.Tag.DisplayTopology, $topology))
        Should-BeTrue ([object]::ReferenceEquals($display.Tag.DisplayTopology, $topology))
        Should-Be $display.Tag.X -1200
        Should-Be $display.Tag.Height 1920
        $full.Dispose()
        $display.Dispose()
    }

    It 'resolves fresh HWND bounds for every Window transaction' {
        $parameters = (Get-Command New-SnipRuntimeCaptureServices).Parameters
        foreach ($name in 'GetTopology','ResolveWindow','HideWindows','RestoreWindows','CaptureRectangle') {
            Should-BeTrue $parameters.ContainsKey($name)
        }
        $topology = New-SnipDisplayTopology -RequestId fresh-window -MonitorDescriptors @(
            [pscustomobject]@{ Id='only'; X=-1000; Y=-200; Width=3000; Height=1400; WorkX=-1000; WorkY=-160; WorkWidth=3000; WorkHeight=1360; DpiX=96; DpiY=96; IsPrimary=$true }
        )
        $state = @{
            ResolveCount = 0
            HideCount = 0
            RestoreCount = 0
            Seen = [System.Collections.ArrayList]::new()
            Descriptors = @(
                [pscustomobject]@{ Hwnd=[IntPtr]11; X=-500; Y=20; Width=300; Height=200 },
                [pscustomobject]@{ Hwnd=[IntPtr]22; X=100; Y=-40; Width=800; Height=600 }
            )
        }
        $services = New-SnipRuntimeCaptureServices `
            -GetTopology { $topology }.GetNewClosure() `
            -GetVirtualBounds { throw 'full fallback must not run' } `
            -ResolveWindow {
                $descriptor = $state.Descriptors[$state.ResolveCount]
                $state.ResolveCount++
                $descriptor
            }.GetNewClosure() `
            -HideWindows {
                $state.HideCount++
                [pscustomobject]@{ Token = $state.HideCount }
            }.GetNewClosure() `
            -RestoreWindows {
                param($hidden)
                $state.RestoreCount++
            }.GetNewClosure() `
            -CaptureRectangle {
                param($bounds)
                [void]$state.Seen.Add(
                    "$($bounds.Hwnd):$($bounds.X),$($bounds.Y),$($bounds.Width),$($bounds.Height)")
                New-OwnershipProbe -Id "window-$($bounds.Hwnd)"
            }.GetNewClosure()

        $first = & $services.WindowCapture $null `
            (New-SnipCaptureRequest -Mode Window -Source First)
        $second = & $services.WindowCapture $null `
            (New-SnipCaptureRequest -Mode Window -Source Second)

        Should-Be $state.ResolveCount 2
        Should-Be ($state.Seen -join ';') '11:-500,20,300,200;22:100,-40,800,600'
        Should-Be $state.HideCount 2
        Should-Be $state.RestoreCount 2
        $first.Dispose()
        $second.Dispose()
    }

    It 'fails visibly for invalid Window targets and never invokes Full capture' {
        $parameters = (Get-Command New-SnipRuntimeCaptureServices).Parameters
        foreach ($name in 'GetVirtualBounds','ResolveWindow','HideWindows','RestoreWindows','CaptureRectangle') {
            Should-BeTrue $parameters.ContainsKey($name)
        }
        $state = @{
            ResolveCount = 0
            TopologyCount = 0
            Seen = 0
            Notices = [System.Collections.ArrayList]::new()
        }
        $services = New-SnipRuntimeCaptureServices `
            -ResolveWindow {
                $state.ResolveCount++
                if ($state.ResolveCount -eq 1) { return $null }
                if ($state.ResolveCount -eq 2) {
                    return [pscustomobject]@{ Hwnd=[IntPtr]33; X=1; Y=2; Width=0; Height=20 }
                }
                [pscustomobject]@{ Hwnd=[IntPtr]44; X='invalid'; Y=2; Width=20; Height=20 }
            }.GetNewClosure() `
            -GetTopology {
                $state.TopologyCount++
                New-SnipDisplayTopology -RequestId "invalid-$($state.TopologyCount)" -MonitorDescriptors @(
                    [pscustomobject]@{ Id='only'; X=-1920; Y=-100; Width=3840; Height=1200; WorkX=-1920; WorkY=-100; WorkWidth=3840; WorkHeight=1160; DpiX=96; DpiY=96; IsPrimary=$true }
                )
            }.GetNewClosure() `
            -GetVirtualBounds { throw 'Full fallback must not run' } `
            -HideWindows { @() } `
            -RestoreWindows { param($hidden) } `
            -CaptureRectangle {
                param($bounds)
                $state.Seen++
                throw 'capture must not run'
            }.GetNewClosure() `
            -NotifyFailure {
                param($message)
                [void]$state.Notices.Add($message)
            }.GetNewClosure()

        $first = & $services.WindowCapture $null `
            (New-SnipCaptureRequest -Mode Window -Source NullTarget)
        $second = & $services.WindowCapture $null `
            (New-SnipCaptureRequest -Mode Window -Source InvalidTarget)
        $third = & $services.WindowCapture $null `
            (New-SnipCaptureRequest -Mode Window -Source MalformedTarget)

        Should-Be $state.ResolveCount 3
        Should-Be $state.TopologyCount 3
        Should-Be $state.Seen 0
        Should-Be $state.Notices.Count 3
        Should-Be $first.Result 'Failed'
        Should-Be $second.Result 'Failed'
        Should-Be $third.Result 'Failed'
        foreach ($message in $state.Notices) {
            Should-Be $message 'No capturable active window'
        }
    }

    It 'fails Display when its stable monitor ID disappears without capturing another monitor' {
        $topology = New-SnipDisplayTopology -RequestId display-missing -MonitorDescriptors @(
            [pscustomobject]@{ Id='remaining'; X=0; Y=0; Width=1600; Height=900; WorkX=0; WorkY=0; WorkWidth=1600; WorkHeight=860; DpiX=96; DpiY=96; IsPrimary=$true }
        )
        $state = @{ Captures=0; Notices=[System.Collections.ArrayList]::new() }
        $services = New-SnipRuntimeCaptureServices `
            -GetTopology { $topology }.GetNewClosure() `
            -CaptureRectangle { param($bounds) $state.Captures++; throw 'must not capture' }.GetNewClosure() `
            -NotifyFailure { param($message) [void]$state.Notices.Add($message) }.GetNewClosure()

        $result = & $services.DisplayCapture $null `
            (New-SnipCaptureRequest -Mode Display -MonitorId removed -Source DelayedDisplay)

        Should-Be $result.Result 'Failed'
        Should-Be $state.Captures 0
        Should-Be $state.Notices.Count 1
        Should-BeTrue ($state.Notices[0] -match "Display 'removed' is no longer available")
    }
}

Describe 'Utility window capture-exclusion lifecycle' {
    It 'registers a real HWND on SourceInitialized and unregisters it on Closed' {
        $registered = [System.Collections.ArrayList]::new()
        $unregistered = [System.Collections.ArrayList]::new()
        $window = [System.Windows.Window]::new()
        $window.ShowActivated = $false
        $window.ShowInTaskbar = $false
        $window.WindowStartupLocation = 'Manual'
        $window.Left = -10000
        $window.Top = -10000

        $lifecycle = Connect-SnipWindowLifecycle -Window $window `
            -Register { param($hwnd) [void]$registered.Add($hwnd) }.GetNewClosure() `
            -Unregister { param($hwnd) [void]$unregistered.Add($hwnd) }.GetNewClosure()
        $window.Show()
        $window.Close()

        Should-Be $registered.Count 1
        Should-BeTrue ($registered[0] -ne [IntPtr]::Zero)
        Should-Be $unregistered.Count 1
        Should-Be $unregistered[0] $registered[0]
        Should-BeFalse $lifecycle.Connected
    }

    It 'registers and unregisters the real Settings HWND exactly once' {
        $root = Join-Path ([IO.Path]::GetTempPath()) ('snipit-settings-lifecycle-' + [guid]::NewGuid())
        $registered = [System.Collections.ArrayList]::new()
        $unregistered = [System.Collections.ArrayList]::new()
        $context = [pscustomobject]@{
            Settings = Get-SnipDefaultSettings -PicturesDir $root
            SettingsPath = (Join-Path $root 'settings.json')
            RegisteredHotkey = [pscustomobject]@{ Modifiers = 0x4007; VirtualKey = 0x51 }
            Hwnd = [IntPtr]123
            RegisterHotkey = { param($hwnd,$id,$mods,$vk) $true }
            UnregisterHotkey = { param($hwnd,$id) $true }
            RegisterWindow = { param($hwnd) [void]$registered.Add($hwnd) }.GetNewClosure()
            UnregisterWindow = { param($hwnd) [void]$unregistered.Add($hwnd) }.GetNewClosure()
        }

        Show-SettingsWindow -Context $context -TestAction {
            param($kit)
            & $kit.Close 'UserCancelled'
        } | Out-Null

        Should-Be $registered.Count 1
        Should-BeTrue ($registered[0] -ne [IntPtr]::Zero)
        Should-Be $unregistered.Count 1
        Should-Be $unregistered[0] $registered[0]
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'shows the Press new keys hint only while the shortcut recorder has focus' {
        $root = Join-Path ([IO.Path]::GetTempPath()) ('snipit-settings-hint-' + [guid]::NewGuid())
        $observed = [pscustomobject]@{ Initial = $null; Focused = $null; Blurred = $null; Label = $null
            HintText = $null; HintKey = $null }
        Show-SettingsWindow -Context ([pscustomobject]@{
            Settings = Get-SnipDefaultSettings -PicturesDir $root
            SettingsPath = (Join-Path $root 'settings.json')
            RegisteredHotkey = [pscustomobject]@{ Modifiers = 0x4007; VirtualKey = 0x51 }
            Hwnd = [IntPtr]123
            RegisterHotkey = { param($hwnd,$id,$mods,$vk) $true }
            UnregisterHotkey = { param($hwnd,$id) $true }
            RegisterWindow = { param($hwnd) }
            UnregisterWindow = { param($hwnd) }
        }) -TestAction {
            param($kit)
            $observed.Initial = "$($kit.RecorderHint.Visibility)"
            $observed.HintText = $kit.RecorderHint.Text
            $accent = $kit.RecorderHint.TryFindResource('SnipAccentBrush')
            $observed.HintKey = if ($null -ne $accent -and
                $kit.RecorderHint.Foreground.Color -eq $accent.Color) { 'SnipAccentBrush' } else { 'other' }
            $observed.Label = [System.Windows.Automation.AutomationProperties]::GetName($kit.ShortcutRecorder)
            if ([System.Windows.Input.Keyboard]::Focus($kit.ShortcutRecorder) -ne $null -and
                $kit.ShortcutRecorder.IsKeyboardFocused) {
                $observed.Focused = "$($kit.RecorderHint.Visibility)"
                [System.Windows.Input.Keyboard]::ClearFocus()
                $observed.Blurred = "$($kit.RecorderHint.Visibility)"
            }
            & $kit.Close 'UserCancelled'
        }.GetNewClosure() | Out-Null
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
        Should-Be $observed.Initial 'Collapsed'
        Should-Be $observed.Label 'Record Smart capture shortcut'
        Should-Be $observed.HintText 'Press new keys'
        Should-Be $observed.HintKey 'SnipAccentBrush'
        # Keyboard focus is not available to a hidden off-screen test window on
        # every host; when it was granted the hint must have followed it.
        if ($null -ne $observed.Focused) {
            Should-Be $observed.Focused 'Visible'
            Should-Be $observed.Blurred 'Collapsed'
        }
    }

    It 'registers and unregisters the real About HWND exactly once' {
        $registered = [System.Collections.ArrayList]::new()
        $unregistered = [System.Collections.ArrayList]::new()
        $context = [pscustomobject]@{
            RegisteredHotkey = [pscustomobject]@{ Modifiers = 0x4007; VirtualKey = 0x51 }
            RegisterWindow = { param($hwnd) [void]$registered.Add($hwnd) }.GetNewClosure()
            UnregisterWindow = { param($hwnd) [void]$unregistered.Add($hwnd) }.GetNewClosure()
        }

        Show-AboutWindow -Context $context -TestAction {
            param($kit)
            & $kit.Close 'UserCancelled'
        } | Out-Null

        Should-Be $registered.Count 1
        Should-BeTrue ($registered[0] -ne [IntPtr]::Zero)
        Should-Be $unregistered.Count 1
        Should-Be $unregistered[0] $registered[0]
    }

    It 'closes the real widget lifecycle without residual window state' {
        $registered = [System.Collections.ArrayList]::new()
        $unregistered = [System.Collections.ArrayList]::new()
        $settings = Get-SnipDefaultSettings
        $settings.WidgetVisible = $true
        $observed = @{ State = $null; Lifecycle = $null }
        $context = [pscustomobject]@{
            Settings = $settings
            SubmitRequest = { param($mode,$delay,$source) }
            OpenSettings = { }
            AnimationsEnabled = $false
            RegisterWindow = { param($hwnd) [void]$registered.Add($hwnd) }.GetNewClosure()
            UnregisterWindow = { param($hwnd) [void]$unregistered.Add($hwnd) }.GetNewClosure()
        }

        Show-FloatingWidget -Context $context -TestAction {
            param($kit)
            $observed.State = $kit.State
            $observed.Lifecycle = $kit.Lifecycle
            $kit.Window.Close()
        }.GetNewClosure() | Out-Null

        Should-Be $registered.Count 1
        Should-BeTrue ($registered[0] -ne [IntPtr]::Zero)
        Should-Be $unregistered.Count 1
        Should-Be $unregistered[0] $registered[0]
        Should-BeTrue $observed.State.Closed
        Should-BeFalse $observed.Lifecycle.Connected
        Should-Be $script:WidgetWindow $null
    }
}

Describe 'Auxiliary surface coordinator identity' {
    It 'rejects a racing utility window without completing an unrelated active surface' {
        $closedAs = [System.Collections.ArrayList]::new()
        $unrelated = [pscustomobject]@{ Name = 'Preview'; Close = { param($result) } }
        $candidate = [pscustomobject]@{
            Name = 'Settings'
            Close = { param($result) [void]$closedAs.Add($result) }.GetNewClosure()
        }
        $coordinator = New-SnipCaptureCoordinator
        $coordinator.Phase = 'Previewing'
        $coordinator.ActiveSurface = $unrelated

        Should-BeFalse (Set-SnipAuxiliarySurface -Coordinator $coordinator -Surface $candidate)
        Should-Be ($closedAs -join ',') 'Preempted'
        Should-BeFalse (Complete-SnipAuxiliarySurface -Coordinator $coordinator `
            -Surface $candidate -Result Preempted)
        Should-Be $coordinator.Phase 'Previewing'
        Should-BeTrue ([object]::ReferenceEquals($coordinator.ActiveSurface, $unrelated))
    }
}

Describe 'Settings utility surface' {
    It 'records one allowed key chord and displays its canonical active shortcut' {
        $root = Join-Path ([IO.Path]::GetTempPath()) ('snipit-settings-ui-' + [guid]::NewGuid())
        $settingsPath = Join-Path $root 'settings.json'
        $context = [pscustomobject]@{
            Settings = Get-SnipDefaultSettings -PicturesDir $root
            SettingsPath = $settingsPath
            RegisteredHotkey = [pscustomobject]@{ Modifiers = 0x4007; VirtualKey = 0x51 }
            Hwnd = [IntPtr]123
            RegisterHotkey = { param($hwnd,$id,$mods,$vk) $true }
            UnregisterHotkey = { param($hwnd,$id) $true }
        }

        $null = Show-SettingsWindow -Context $context -TestAction {
            param($kit)
            $result = & $kit.RecordShortcut 0x4007 0x52
            Should-BeTrue $result.Success
            Should-Be $kit.ShortcutText.Text 'Ctrl+Alt+Shift+R'
            Should-Be $kit.ErrorText.Text ''
            Should-BeFalse ([string]::IsNullOrWhiteSpace([string]$kit.ShortcutRecorder.ToolTip))
            Should-BeFalse ([string]::IsNullOrWhiteSpace([string]$kit.Window.FindName('SaveBtn').ToolTip))
            # No glass shell; the recorder is a Button (so it takes focus and
            # keys like one) wearing the Darkroom recorder style, with no brushes
            # of its own -- every colour is a Snip token inside that style.
            foreach ($retired in 'GlassOuter','GlassSurface','HeaderCloseBtn','DragHeader') {
                Should-Be ($kit.Window.FindName($retired)) $null
            }
            Should-BeTrue ($kit.ShortcutRecorder -is [System.Windows.Controls.Button])
            Should-BeTrue ($kit.ShortcutRecorder.Focusable)
            Should-BeFalse ($kit.ShortcutRecorder.Style -eq $null)
            Should-Be ($kit.ShortcutRecorder.ReadLocalValue(
                [System.Windows.Controls.Control]::BackgroundProperty)) `
                ([System.Windows.DependencyProperty]::UnsetValue)
            # The combo is shown as one keycap per key; ShortcutText keeps the
            # canonical text.
            $caps = @($kit.KeycapPanel.Children | ForEach-Object { $_.Child.Text })
            Should-Be ($caps -join ',') 'Ctrl,Alt,Shift,R'
            # Text selection is the Darkroom cyan on every runtime, not the
            # system blue a .NET 9 Fluent TextBox otherwise falls back to.
            Should-BeTrue ($kit.SaveFolderBox.SelectionBrush -is [System.Windows.Media.SolidColorBrush])
            Should-Be $kit.SaveFolderBox.SelectionBrush.Color.ToString() $script:SnipAccent
            # Save changes is the one accent action on the window.
            $accentStyle = $kit.Window.TryFindResource('AccentButtonStyle')
            if ($null -ne $accentStyle) {
                Should-BeTrue ([object]::ReferenceEquals(
                    $kit.Window.FindName('SaveBtn').Style, $accentStyle))
                Should-BeFalse ([object]::ReferenceEquals(
                    $kit.Window.FindName('CancelBtn').Style, $accentStyle))
            }
        }

        Should-Be $context.RegisteredHotkey.VirtualKey 0x52
        Should-Be (Read-SnipSettings -Path $settingsPath -PicturesDir $root).Hotkey.VirtualKey 0x52
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'ignores modifier-only input resolves Alt system keys and owns Escape while recording' {
        $root = Join-Path ([IO.Path]::GetTempPath()) ('snipit-settings-keyboard-' + [guid]::NewGuid())
        $context = [pscustomobject]@{
            Settings = Get-SnipDefaultSettings -PicturesDir $root
            SettingsPath = (Join-Path $root 'settings.json')
            RegisteredHotkey = [pscustomobject]@{ Modifiers = 0x4007; VirtualKey = 0x51 }
            Hwnd = [IntPtr]123
            RegisterHotkey = { param($hwnd,$id,$mods,$vk) $true }
            UnregisterHotkey = { param($hwnd,$id) $true }
        }
        $allModifiers = [System.Windows.Input.ModifierKeys]::Control -bor
            [System.Windows.Input.ModifierKeys]::Alt -bor
            [System.Windows.Input.ModifierKeys]::Shift
        $windowsModifiers = [System.Windows.Input.ModifierKeys]::Control -bor
            [System.Windows.Input.ModifierKeys]::Alt -bor
            [System.Windows.Input.ModifierKeys]::Windows

        $null = Show-SettingsWindow -Context $context -TestAction {
            param($kit)
            $tab = & $kit.RecordKey ([System.Windows.Input.Key]::Tab) `
                ([System.Windows.Input.Key]::None) ([System.Windows.Input.ModifierKeys]::None)
            Should-Be $null $tab
            Should-BeFalse $kit.RecorderState.LastHandled
            Should-Be $kit.ShortcutText.Text 'Ctrl+Alt+Shift+Q'

            $shiftTab = & $kit.RecordKey ([System.Windows.Input.Key]::Tab) `
                ([System.Windows.Input.Key]::None) ([System.Windows.Input.ModifierKeys]::Shift)
            Should-Be $null $shiftTab
            Should-BeFalse $kit.RecorderState.LastHandled

            $modifierOnly = & $kit.RecordKey ([System.Windows.Input.Key]::LeftCtrl) `
                ([System.Windows.Input.Key]::None) ([System.Windows.Input.ModifierKeys]::Control)
            Should-Be $null $modifierOnly
            Should-Be $kit.ShortcutText.Text 'Ctrl+Alt+Shift+Q'
            Should-BeTrue $kit.RecorderState.LastHandled

            $escape = & $kit.RecordKey ([System.Windows.Input.Key]::Escape) `
                ([System.Windows.Input.Key]::None) ([System.Windows.Input.ModifierKeys]::None)
            Should-BeFalse $escape.Success
            Should-BeTrue $kit.Window.IsVisible
            Should-BeTrue $kit.RecorderState.LastHandled

            $windowsResult = & $kit.RecordKey ([System.Windows.Input.Key]::R) `
                ([System.Windows.Input.Key]::None) $windowsModifiers
            Should-BeFalse $windowsResult.Success
            Should-Be $kit.ShortcutText.Text 'Ctrl+Alt+Shift+Q'
            Should-BeTrue $kit.ErrorText.Text.Contains('not supported')

            $result = & $kit.RecordKey ([System.Windows.Input.Key]::System) `
                ([System.Windows.Input.Key]::R) $allModifiers
            Should-BeTrue $result.Success
            Should-Be $kit.ShortcutText.Text 'Ctrl+Alt+Shift+R'
            Should-BeTrue $kit.RecorderState.LastHandled
        }

        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'keeps the previous shortcut active and presents the candidate error inline' {
        $root = Join-Path ([IO.Path]::GetTempPath()) ('snipit-settings-error-' + [guid]::NewGuid())
        $calls = [System.Collections.ArrayList]::new()
        $context = [pscustomobject]@{
            Settings = Get-SnipDefaultSettings -PicturesDir $root
            SettingsPath = (Join-Path $root 'settings.json')
            RegisteredHotkey = [pscustomobject]@{ Modifiers = 0x4007; VirtualKey = 0x51 }
            Hwnd = [IntPtr]123
            RegisterHotkey = {
                param($hwnd,$id,$mods,$vk)
                [void]$calls.Add($vk)
                return $vk -eq 0x51
            }.GetNewClosure()
            UnregisterHotkey = { param($hwnd,$id) $true }
        }

        $null = Show-SettingsWindow -Context $context -TestAction {
            param($kit)
            $result = & $kit.RecordShortcut 0x4007 0x52
            Should-BeFalse $result.Success
            Should-Be $kit.ShortcutText.Text 'Ctrl+Alt+Shift+Q'
            Should-BeTrue $kit.ErrorText.Text.Contains('RegisterHotKey rejected Ctrl+Alt+Shift+R')
            Should-BeTrue $kit.ErrorText.Text.Contains('previous shortcut remains active')
        }

        Should-Be ($calls -join ',') '82,81'
        Should-Be $context.RegisteredHotkey.VirtualKey 0x51
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'reports candidate and rollback failures without claiming a shortcut is active' {
        $root = Join-Path ([IO.Path]::GetTempPath()) ('snipit-settings-rollback-' + [guid]::NewGuid())
        $context = [pscustomobject]@{
            Settings = Get-SnipDefaultSettings -PicturesDir $root
            SettingsPath = (Join-Path $root 'settings.json')
            RegisteredHotkey = [pscustomobject]@{ Modifiers = 0x4007; VirtualKey = 0x51 }
            Hwnd = [IntPtr]123
            RegisterHotkey = { param($hwnd,$id,$mods,$vk) $false }
            UnregisterHotkey = { param($hwnd,$id) $true }
        }

        $null = Show-SettingsWindow -Context $context -TestAction {
            param($kit)
            $result = & $kit.RecordShortcut 0x4007 0x52
            Should-BeFalse $result.Success
            Should-Be $kit.ShortcutText.Text 'Unavailable'
            Should-BeTrue $kit.ErrorText.Text.Contains('Could not restore the previous hotkey')
            Should-BeTrue $kit.ErrorText.Text.Contains('capture remains available from the tray')
        }

        Should-Be $null $context.RegisteredHotkey
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'warns that an unsaved candidate may remain active when native cleanup fails' {
        $root = Join-Path ([IO.Path]::GetTempPath()) ('snipit-settings-uncertain-hotkey-' + [guid]::NewGuid())
        $settingsPath = Join-Path $root 'settings.json'
        $settings = Get-SnipDefaultSettings -PicturesDir $root
        Save-SnipSettings -Settings $settings -Path $settingsPath
        $state = @{ UnregisterCount = 0 }
        $context = [pscustomobject]@{
            Settings = $settings
            SettingsPath = $settingsPath
            RegisteredHotkey = [pscustomobject]@{ Modifiers = 0x4007; VirtualKey = 0x51 }
            Hwnd = [IntPtr]123
            RegisterHotkey = { param($hwnd,$id,$mods,$vk) $true }
            UnregisterHotkey = {
                param($hwnd,$id)
                $state.UnregisterCount++
                return $state.UnregisterCount -eq 1
            }.GetNewClosure()
        }
        $fileLock = [IO.File]::Open(
            $settingsPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        try {
            Show-SettingsWindow -Context $context -TestAction {
                param($kit)
                $result = & $kit.RecordShortcut 0x4007 0x52
                Should-BeFalse $result.Success
                Should-Be $kit.ShortcutText.Text 'Ctrl+Alt+Shift+R'
                Should-BeTrue $kit.ErrorText.Text.Contains('may remain active')
                Should-BeFalse $kit.ErrorText.Text.Contains('No global shortcut is active')
            } | Out-Null
        } finally {
            $fileLock.Dispose()
        }
        Should-Be $context.RegisteredHotkey.VirtualKey 0x52
        Should-Be $context.Settings.Hotkey.VirtualKey 0x51
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'persists save folder launch-at-sign-in and widget visibility together' {
        $root = Join-Path ([IO.Path]::GetTempPath()) ('snipit-settings-fields-' + [guid]::NewGuid())
        $settingsPath = Join-Path $root 'settings.json'
        $syncCalls = [System.Collections.ArrayList]::new()
        $widgetCalls = [System.Collections.ArrayList]::new()
        $context = [pscustomobject]@{
            Settings = Get-SnipDefaultSettings -PicturesDir $root
            SettingsPath = $settingsPath
            RegisteredHotkey = [pscustomobject]@{ Modifiers = 0x4007; VirtualKey = 0x51 }
            Hwnd = [IntPtr]123
            RegisterHotkey = { param($hwnd,$id,$mods,$vk) $true }
            UnregisterHotkey = { param($hwnd,$id) $true }
            SyncStartup = { param($settings) [void]$syncCalls.Add($settings.LaunchAtSignIn) }.GetNewClosure()
            SetWidgetVisible = { param($visible) [void]$widgetCalls.Add($visible) }.GetNewClosure()
        }
        $customFolder = Join-Path $root 'Bench captures'

        $null = Show-SettingsWindow -Context $context -TestAction {
            param($kit)
            $kit.SaveFolderBox.Text = $customFolder
            $kit.LaunchCheck.IsChecked = $false
            $kit.WidgetCheck.IsChecked = $true
            Should-BeTrue (& $kit.SaveChanges)
            Should-Be $kit.ErrorText.Text 'Settings saved.'
        }

        $saved = Read-SnipSettings -Path $settingsPath -PicturesDir $root
        Should-Be $saved.SaveFolder $customFolder
        Should-BeFalse $saved.LaunchAtSignIn
        Should-BeTrue $saved.WidgetVisible
        Should-Be ($syncCalls -join ',') 'False'
        Should-Be ($widgetCalls -join ',') 'True'
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'round-trips the default save format through save and reload' {
        $root = Join-Path ([IO.Path]::GetTempPath()) ('snipit-settings-format-' + [guid]::NewGuid())
        $settingsPath = Join-Path $root 'settings.json'
        $context = [pscustomobject]@{
            Settings = Get-SnipDefaultSettings -PicturesDir $root
            SettingsPath = $settingsPath
            RegisteredHotkey = [pscustomobject]@{ Modifiers = 0x4007; VirtualKey = 0x51 }
            Hwnd = [IntPtr]123
            RegisterHotkey = { param($hwnd,$id,$mods,$vk) $true }
            UnregisterHotkey = { param($hwnd,$id) $true }
        }

        $null = Show-SettingsWindow -Context $context -TestAction {
            param($kit)
            # A segmented control, not a ComboBox: one RadioButton per format,
            # exactly one chosen at a time, the persisted token on each Tag.
            Should-BeFalse ($kit.SaveFormatBox -is [System.Windows.Controls.ComboBox])
            $options = @($kit.SaveFormatOptions.Values)
            Should-Be $options.Count 3
            Should-Be (@($options | ForEach-Object { [string]$_.Tag }) -join ',') 'Png,Jpeg,Bmp'
            Should-Be (@($options | ForEach-Object { [string]$_.Content }) -join ',') 'PNG,JPEG,BMP'
            Should-Be (@($options | Where-Object { $_.IsChecked }).Count) 1
            Should-BeTrue ([bool]$kit.SaveFormatOptions['Png'].IsChecked)
            Should-Be (& $kit.ReadSaveFormat) 'Png'
            $kit.SaveFormatOptions['Jpeg'].IsChecked = $true
            Should-BeFalse ([bool]$kit.SaveFormatOptions['Png'].IsChecked)
            Should-Be (& $kit.ReadSaveFormat) 'Jpeg'
            Should-BeTrue (& $kit.SaveChanges)
            Should-Be $kit.ErrorText.Text 'Settings saved.'
        }

        Should-Be $context.Settings.SaveFormat 'Jpeg'
        $saved = Read-SnipSettings -Path $settingsPath -PicturesDir $root
        Should-Be $saved.SaveFormat 'Jpeg'
        $dialogDefaults = Get-SnipSaveDialogDefaults -Settings $saved -Now ([datetime]'2026-04-15T02:46:12')
        Should-Be $dialogDefaults.FileName 'snip-20260415-024612.jpg'
        Should-Be $dialogDefaults.FilterIndex 2

        $reloadedContext = [pscustomobject]@{
            Settings = $saved
            SettingsPath = $settingsPath
            RegisteredHotkey = [pscustomobject]@{ Modifiers = 0x4007; VirtualKey = 0x51 }
            Hwnd = [IntPtr]123
            RegisterHotkey = { param($hwnd,$id,$mods,$vk) $true }
            UnregisterHotkey = { param($hwnd,$id) $true }
        }
        $null = Show-SettingsWindow -Context $reloadedContext -TestAction {
            param($kit)
            Should-BeTrue ([bool]$kit.SaveFormatOptions['Jpeg'].IsChecked)
            Should-BeFalse ([bool]$kit.SaveFormatOptions['Png'].IsChecked)
            Should-Be (& $kit.ReadSaveFormat) 'Jpeg'
        }
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'chooses one save format at a time on the segmented control and persists each' {
        foreach ($format in 'Png','Jpeg','Bmp') {
            $root = Join-Path ([IO.Path]::GetTempPath()) ('snipit-settings-seg-' + [guid]::NewGuid())
            $settingsPath = Join-Path $root 'settings.json'
            $context = [pscustomobject]@{
                Settings = Get-SnipDefaultSettings -PicturesDir $root
                SettingsPath = $settingsPath
                RegisteredHotkey = [pscustomobject]@{ Modifiers = 0x4007; VirtualKey = 0x51 }
                Hwnd = [IntPtr]123
                RegisterHotkey = { param($hwnd,$id,$mods,$vk) $true }
                UnregisterHotkey = { param($hwnd,$id) $true }
            }
            $chosen = $format
            $null = Show-SettingsWindow -Context $context -TestAction {
                param($kit)
                $kit.SaveFormatOptions[$chosen].IsChecked = $true
                $checked = @($kit.SaveFormatOptions.Values | Where-Object { $_.IsChecked })
                Should-Be $checked.Count 1
                Should-Be $checked[0].Tag $chosen
                Should-BeTrue (& $kit.SaveChanges)
            }.GetNewClosure()
            Should-Be (Read-SnipSettings -Path $settingsPath -PicturesDir $root).SaveFormat $format
            Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
        }

        # A token the control does not know seeds PNG rather than nothing.
        $root = Join-Path ([IO.Path]::GetTempPath()) ('snipit-settings-seg-' + [guid]::NewGuid())
        $odd = Get-SnipDefaultSettings -PicturesDir $root
        $odd.SaveFormat = 'Tiff'
        $null = Show-SettingsWindow -Context ([pscustomobject]@{
            Settings = $odd
            SettingsPath = (Join-Path $root 'settings.json')
            RegisteredHotkey = [pscustomobject]@{ Modifiers = 0x4007; VirtualKey = 0x51 }
            Hwnd = [IntPtr]123
            RegisterHotkey = { param($hwnd,$id,$mods,$vk) $true }
            UnregisterHotkey = { param($hwnd,$id) $true }
        }) -TestAction {
            param($kit)
            Should-BeTrue ([bool]$kit.SaveFormatOptions['Png'].IsChecked)
            Should-Be (& $kit.ReadSaveFormat) 'Png'
        }
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'fills the save folder from the browse button and ignores a cancelled picker' {
        $root = Join-Path ([IO.Path]::GetTempPath()) ('snipit-settings-browse-' + [guid]::NewGuid())
        $picked = [pscustomobject]@{ Answer = 'D:\Captures\snipIT'; Seen = $null }
        $null = Show-SettingsWindow -Context ([pscustomobject]@{
            Settings = Get-SnipDefaultSettings -PicturesDir $root
            SettingsPath = (Join-Path $root 'settings.json')
            RegisteredHotkey = [pscustomobject]@{ Modifiers = 0x4007; VirtualKey = 0x51 }
            Hwnd = [IntPtr]123
            RegisterHotkey = { param($hwnd,$id,$mods,$vk) $true }
            UnregisterHotkey = { param($hwnd,$id) $true }
            BrowseFolder = { param($initial, $owner) $picked.Seen = $initial; $picked.Answer }.GetNewClosure()
        }) -TestAction {
            param($kit)
            $before = $kit.SaveFolderBox.Text
            $kit.BrowseButton.RaiseEvent([System.Windows.RoutedEventArgs]::new(
                [System.Windows.Controls.Button]::ClickEvent))
            Should-Be $picked.Seen $before
            Should-Be $kit.SaveFolderBox.Text 'D:\Captures\snipIT'
            $picked.Answer = $null
            $kit.BrowseButton.RaiseEvent([System.Windows.RoutedEventArgs]::new(
                [System.Windows.Controls.Button]::ClickEvent))
            Should-Be $kit.SaveFolderBox.Text 'D:\Captures\snipIT'
        }.GetNewClosure()
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'restores persisted and in-memory settings when a runtime side effect fails' {
        $root = Join-Path ([IO.Path]::GetTempPath()) ('snipit-settings-rollback-fields-' + [guid]::NewGuid())
        $settingsPath = Join-Path $root 'settings.json'
        $settings = Get-SnipDefaultSettings -PicturesDir $root
        Save-SnipSettings -Settings $settings -Path $settingsPath
        $context = [pscustomobject]@{
            Settings = $settings
            SettingsPath = $settingsPath
            RegisteredHotkey = [pscustomobject]@{ Modifiers = 0x4007; VirtualKey = 0x51 }
            Hwnd = [IntPtr]123
            RegisterHotkey = { param($hwnd,$id,$mods,$vk) $true }
            UnregisterHotkey = { param($hwnd,$id) $true }
            SyncStartup = {
                param($candidate)
                if (-not $candidate.LaunchAtSignIn) { throw 'startup shortcut denied' }
            }
            SetWidgetVisible = { param($visible) }
        }
        $originalFolder = $settings.SaveFolder

        $null = Show-SettingsWindow -Context $context -TestAction {
            param($kit)
            $kit.SaveFolderBox.Text = (Join-Path $root 'Changed')
            $kit.SaveFormatOptions['Bmp'].IsChecked = $true
            $kit.LaunchCheck.IsChecked = $false
            $kit.WidgetCheck.IsChecked = $true
            Should-BeFalse (& $kit.SaveChanges)
            Should-BeTrue $kit.ErrorText.Text.Contains('Previous settings were restored')
        }

        $saved = Read-SnipSettings -Path $settingsPath -PicturesDir $root
        Should-Be $context.Settings.SaveFolder $originalFolder
        Should-Be $context.Settings.SaveFormat 'Png'
        Should-BeTrue $context.Settings.LaunchAtSignIn
        Should-BeFalse $context.Settings.WidgetVisible
        Should-Be $saved.SaveFolder $originalFolder
        Should-Be $saved.SaveFormat 'Png'
        Should-BeTrue $saved.LaunchAtSignIn
        Should-BeFalse $saved.WidgetVisible
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Describe 'Utility window UI Automation exposure' {
    # The utility surfaces are ordinary stock windows now, but the subtree is
    # still easy to break for assistive tech: an IsHitTestVisible=False root, a
    # peer-swallowing Border, or a capture-exclusion style would leave
    # AutomationElement.FromHandle returning a root with an empty subtree while
    # the window still looks correct on screen. Pin the whole control set.
    Add-Type -AssemblyName UIAutomationClient
    Add-Type -AssemblyName UIAutomationTypes

    function Get-SnipUiaDescendantMap {
        param([Parameter(Mandatory)] $Window, [Parameter(Mandatory)] [string]$ExpectedName)
        $hwnd = [System.Windows.Interop.WindowInteropHelper]::new($Window).Handle
        if ($hwnd -eq [IntPtr]::Zero) { throw 'window has no HWND yet' }
        $element = [System.Windows.Automation.AutomationElement]::FromHandle($hwnd)
        if ($null -eq $element) { throw "AutomationElement.FromHandle returned null for $hwnd" }
        Should-Be $element.Current.Name $ExpectedName
        $descendants = $element.FindAll(
            [System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.Condition]::TrueCondition)
        if ($descendants.Count -eq 0) {
            throw "glass window '$ExpectedName' exposed no UI Automation subtree"
        }
        $map = @{}
        foreach ($descendant in $descendants) {
            $automationId = [string]$descendant.Current.AutomationId
            if (-not [string]::IsNullOrEmpty($automationId)) { $map[$automationId] = $descendant }
        }
        $map
    }

    It 'publishes every Settings control through AutomationElement.FromHandle' {
        $root = Join-Path ([IO.Path]::GetTempPath()) ('snipit-uia-settings-' + [guid]::NewGuid())
        $context = [pscustomobject]@{
            Settings = Get-SnipDefaultSettings -PicturesDir $root
            SettingsPath = (Join-Path $root 'settings.json')
            RegisteredHotkey = [pscustomobject]@{ Modifiers = 0x4007; VirtualKey = 0x51 }
            Hwnd = [IntPtr]123
            RegisterHotkey = { param($hwnd,$id,$mods,$vk) $true }
            UnregisterHotkey = { param($hwnd,$id) $true }
            RegisterWindow = { param($hwnd) }
            UnregisterWindow = { param($hwnd) }
        }
        $null = Show-SettingsWindow -Context $context -TestAction {
            param($kit)
            $map = Get-SnipUiaDescendantMap -Window $kit.Window -ExpectedName 'SnipIT Settings'
            $expected = [ordered]@{
                ShortcutRecorder = 'ControlType.Button'
                SaveFolderBox    = 'ControlType.Edit'
                SaveFormatPng    = 'ControlType.RadioButton'
                SaveFormatJpeg   = 'ControlType.RadioButton'
                SaveFormatBmp    = 'ControlType.RadioButton'
                BrowseBtn        = 'ControlType.Button'
                LaunchCheck      = 'ControlType.CheckBox'
                WidgetCheck      = 'ControlType.CheckBox'
                SaveBtn          = 'ControlType.Button'
                CancelBtn        = 'ControlType.Button'
            }
            foreach ($entry in $expected.GetEnumerator()) {
                if (-not $map.ContainsKey($entry.Key)) {
                    throw "Settings UIA subtree is missing '$($entry.Key)'"
                }
                $found = $map[$entry.Key]
                Should-Be $found.Current.ControlType.ProgrammaticName $entry.Value
                # Screen readers announce Current.Name, so it must never be blank.
                Should-BeTrue (-not [string]::IsNullOrWhiteSpace($found.Current.Name))
            }
            & $kit.Close 'UserCancelled'
        }
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'publishes the floating widget capture buttons through UI Automation' {
        $settings = Get-SnipDefaultSettings
        $settings.WidgetVisible = $true
        $context = [pscustomobject]@{
            Settings = $settings
            SubmitRequest = { param($mode,$delay,$source) }
            OpenSettings = { }
            RegisterWindow = { param($hwnd) }
            UnregisterWindow = { param($hwnd) }
        }
        $null = Show-FloatingWidget -Context $context -TestAction {
            param($kit)
            $map = Get-SnipUiaDescendantMap -Window $kit.Window -ExpectedName 'SnipIT capture widget'
            foreach ($name in 'Smart capture','Full desktop capture','Active window capture',
                'Open SnipIT Settings') {
                $matched = @($map.Values | Where-Object { $_.Current.Name -eq $name })
                if ($matched.Count -eq 0) {
                    throw "widget UIA subtree is missing '$name'"
                }
            }
            if ($kit.Window.IsVisible) { $kit.Window.Close() }
        }
    }
}

Describe 'Save destination settings threading' {
    It 'accepts settings on the save dialog preview and context seams' {
        $saveParameters = (Get-Command Save-CaptureToFile -CommandType Function).Parameters
        Should-BeTrue $saveParameters.ContainsKey('Settings')
        $previewParameters = (Get-Command Show-PreviewWindow -CommandType Function).Parameters
        Should-BeTrue $previewParameters.ContainsKey('Settings')
        $contextParameters = (Get-Command New-SnipPreviewContext -CommandType Function).Parameters
        Should-BeTrue $contextParameters.ContainsKey('Settings')
    }

    It 'stores the supplied settings on the preview context and its save closure' {
        $bitmap = [System.Drawing.Bitmap]::new(32, 32)
        try {
            $settings = Get-SnipDefaultSettings -PicturesDir 'C:\SnipITTestPictures'
            $settings.SaveFormat = 'Bmp'
            $context = New-SnipPreviewContext -Bitmap $bitmap -Settings $settings
            Should-Be $context.Settings.SaveFormat 'Bmp'
            Should-Be $context.Settings.SaveFolder $settings.SaveFolder
            Should-BeTrue ($context.SaveBitmap -is [scriptblock])
            $captured = $context.SaveBitmap.Module.SessionState.PSVariable.GetValue('Settings')
            Should-Be $captured.SaveFormat 'Bmp'
            Should-Be $captured.SaveFolder $settings.SaveFolder
            $dialogDefaults = Get-SnipSaveDialogDefaults -Settings $captured `
                -Now ([datetime]'2026-04-15T02:46:12')
            Should-Be $dialogDefaults.InitialDirectory (Join-Path 'C:\SnipITTestPictures' 'Snips')
            Should-Be $dialogDefaults.FileName 'snip-20260415-024612.bmp'
            Should-Be $dialogDefaults.FilterIndex 3
        } finally { $bitmap.Dispose() }
    }
}

Describe 'About utility surface' {
    It 'exposes product version runtimes repository MIT license and active shortcut' {
        $parameters = (Get-Command Show-AboutWindow -CommandType Function).Parameters
        Should-BeTrue $parameters.ContainsKey('Context')
        Should-BeTrue $parameters.ContainsKey('TestAction')
        $context = [pscustomobject]@{
            AppVersion = '0.2.0'
            Repository = 'https://github.com/RandomCodeSpace/snipIT'
            License = 'MIT License'
            RegisteredHotkey = [pscustomobject]@{ Modifiers = 0x4007; VirtualKey = 0x51 }
        }

        $null = Show-AboutWindow -Context $context -TestAction {
            param($kit)
            Should-Be $kit.Metadata.Version '0.2.0'
            Should-Be $kit.Metadata.PowerShell $PSVersionTable.PSVersion.ToString()
            Should-Be $kit.Metadata.DotNet ([Environment]::Version.ToString())
            Should-Be $kit.Metadata.Repository 'https://github.com/RandomCodeSpace/snipIT'
            Should-Be $kit.Metadata.License 'MIT License'
            Should-Be $kit.Metadata.ActiveShortcut 'Ctrl+Alt+Shift+Q'
            Should-Be $kit.Window.Title 'About SnipIT'
            Should-BeFalse ([string]::IsNullOrWhiteSpace([string]$kit.Window.FindName('CloseBtn').ToolTip))
            foreach ($retired in 'GlassOuter','GlassSurface','HeaderCloseBtn','DragHeader') {
                Should-Be ($kit.Window.FindName($retired)) $null
            }
            # Close is the single primary action, so it carries the accent style.
            $accentStyle = $kit.Window.TryFindResource('AccentButtonStyle')
            if ($null -ne $accentStyle) {
                Should-BeTrue ([object]::ReferenceEquals(
                    $kit.Window.FindName('CloseBtn').Style, $accentStyle))
            }
            # The app mark is the embedded logo, and the copy is ink on the panel.
            Should-BeFalse ($null -eq $kit.Window.FindName('AppMark').Source)
            Should-Be $kit.Window.Background.Color.ToString() '#FF25262B'
            # The repository row is a live Hyperlink over the metadata URL.
            $link = $kit.Window.FindName('RepositoryLink')
            Should-BeTrue ($link -is [System.Windows.Documents.Hyperlink])
            Should-Be "$($link.NavigateUri)" $kit.Metadata.Repository
            Should-Be $kit.Window.FindName('RepositoryText').Text $kit.Metadata.Repository
        }
    }
}

Describe 'Optional floating capture widget' {
    It 'does not create a window while WidgetVisible is false' {
        $parameters = (Get-Command Show-FloatingWidget -CommandType Function).Parameters
        Should-BeTrue $parameters.ContainsKey('Context')
        Should-BeTrue $parameters.ContainsKey('TestAction')
        $testActionRan = $false
        $context = [pscustomobject]@{
            Settings = Get-SnipDefaultSettings
            SubmitRequest = { param($mode) }
            OpenSettings = { }
        }

        $result = Show-FloatingWidget -Context $context -TestAction {
            param($kit)
            $testActionRan = $true
        }.GetNewClosure()

        Should-Be $null $result
        Should-BeFalse $testActionRan
        Should-Be $null $script:WidgetWindow
    }

    It 'turns WidgetVisible off when the user closes the widget with its X' {
        $settings = Get-SnipDefaultSettings
        $settings.WidgetVisible = $true
        $calls = [System.Collections.ArrayList]::new()
        $context = [pscustomobject]@{
            Settings = $settings
            SubmitRequest = { param($mode) }
            OpenSettings = { }
            SetWidgetVisible = {
                param([bool]$Visible)
                [void]$calls.Add($Visible)
                $settings.WidgetVisible = $Visible
            }.GetNewClosure()
        }

        Show-FloatingWidget -Context $context -TestAction {
            param($kit)
            $kit.Window.Close()
        } | Out-Null

        Should-Be ($calls -join ',') 'False'
        Should-BeFalse $settings.WidgetVisible
        Should-Be $null $script:WidgetWindow
    }

    It 'leaves WidgetVisible alone when SnipIT closes the widget itself' {
        $settings = Get-SnipDefaultSettings
        $settings.WidgetVisible = $true
        $calls = [System.Collections.ArrayList]::new()
        $context = [pscustomobject]@{
            Settings = $settings
            SubmitRequest = { param($mode) }
            OpenSettings = { }
            SetWidgetVisible = { param([bool]$Visible) [void]$calls.Add($Visible) }.GetNewClosure()
        }

        # Shutdown closes the widget during teardown.
        Set-SnipShuttingDown
        try {
            Show-FloatingWidget -Context $context -TestAction {
                param($kit)
                $kit.Window.Close()
            } | Out-Null
        } finally {
            Set-SnipShuttingDown -Value $false
        }
        # A harness (or any internal caller) closing it after the test body.
        Show-FloatingWidget -Context $context -TestAction { param($kit) } | Out-Null

        Should-Be $calls.Count 0
        Should-BeTrue $settings.WidgetVisible
    }

    It 'orders Smart Full Window Settings and routes only through supplied services' {
        $parameters = (Get-Command Show-FloatingWidget -CommandType Function).Parameters
        Should-BeTrue $parameters.ContainsKey('Context')
        Should-BeTrue $parameters.ContainsKey('TestAction')
        $requests = [System.Collections.ArrayList]::new()
        $settingsOpens = [System.Collections.ArrayList]::new()
        $settings = Get-SnipDefaultSettings
        $settings.WidgetVisible = $true
        $context = [pscustomobject]@{
            Settings = $settings
            SubmitRequest = { param($mode) [void]$requests.Add($mode) }.GetNewClosure()
            OpenSettings = { [void]$settingsOpens.Add('Settings') }.GetNewClosure()
            AnimationsEnabled = $false
        }

        Show-FloatingWidget -Context $context -TestAction {
            param($kit)
            Should-Be ($kit.Order -join ',') 'Smart,Full,Window,Settings'
            # A small stock tool window, not a glass slab.
            Should-Be $kit.Window.WindowStyle ([System.Windows.WindowStyle]::ToolWindow)
            Should-BeFalse $kit.Window.AllowsTransparency
            foreach ($retired in 'GlassOuter','GlassSurface','WidgetInnerHighlight') {
                Should-Be ($kit.Window.FindName($retired)) $null
            }
            # Smart is the primary capture, so it is the one cyan tile with
            # on-accent ink; the other three rest on the chrome surface.
            $accent = $kit.Window.TryFindResource('SnipAccentBrush')
            $onAccent = $kit.Window.TryFindResource('SnipOnAccentBrush')
            Should-BeFalse ($null -eq $accent)
            Should-Be $kit.Buttons['SmartBtn'].Background.Color $accent.Color
            Should-Be $kit.Buttons['SmartBtn'].Foreground.Color $onAccent.Color
            foreach ($secondary in 'FullBtn','WindowBtn','SettingsBtn') {
                Should-BeFalse ($kit.Buttons[$secondary].Background.Color -eq $accent.Color)
                Should-BeFalse ($kit.Buttons[$secondary].Foreground.Color -eq $onAccent.Color)
            }
            foreach ($button in $kit.Buttons.Values) {
                Should-BeFalse ([string]::IsNullOrWhiteSpace([string]$button.ToolTip))
                Should-BeFalse ([string]::IsNullOrWhiteSpace(
                    [System.Windows.Automation.AutomationProperties]::GetName($button)))
            }
            & $kit.Click 'SmartBtn'
            & $kit.Click 'FullBtn'
            & $kit.Click 'WindowBtn'
            & $kit.Click 'SettingsBtn'
        }

        Should-Be ($requests -join ',') 'Smart,Full,Window'
        Should-Be $settingsOpens.Count 1
    }

    It 'places the widget on the current pointer monitor and keeps the gap fallback in runtime state' {
        $settings = Get-SnipDefaultSettings
        $settings.WidgetVisible = $true
        $topology = New-SnipDisplayTopology -RequestId widget-placement -MonitorDescriptors @(
            [pscustomobject]@{ Id='Left portrait'; X=-1200; Y=-300; Width=1200; Height=1600; WorkX=-1200; WorkY=-260; WorkWidth=1200; WorkHeight=1520; DpiX=144; DpiY=144; IsPrimary=$false },
            [pscustomobject]@{ Id='Primary'; X=0; Y=0; Width=1920; Height=1080; WorkX=0; WorkY=0; WorkWidth=1920; WorkHeight=1040; DpiX=96; DpiY=96; IsPrimary=$true }
        )
        $pointer = [pscustomobject]@{ X=-600; Y=100 }
        $positionCalls = [System.Collections.ArrayList]::new()
        $context = [pscustomobject]@{
            Settings = $settings
            SubmitRequest = { param($mode,$delay,$source,$monitorId) }
            OpenSettings = { }
            AnimationsEnabled = $false
            GetDisplayTopology = { $topology }.GetNewClosure()
            GetPointerPhysicalPosition = { $pointer }.GetNewClosure()
            SetWidgetPosition = {
                param($hwnd,$bounds)
                [void]$positionCalls.Add([pscustomobject]@{ Hwnd=$hwnd; Bounds=$bounds })
                $true
            }.GetNewClosure()
        }

        Show-FloatingWidget -Context $context -TestAction {
            param($kit)
            Should-Be $kit.State.Placement.MonitorId 'Left portrait'
            Should-Be $kit.State.LastValidMonitorId 'Left portrait'
            # 304 x 108 DIP at 150%: 456 px wide, centred in a 1200 px work area.
            Should-Be $kit.State.ShownPhysicalBounds.X -828
            Should-Be $kit.State.ShownPhysicalBounds.Y -245
            # Concealed sits a whole widget height above the shown strip, leaving
            # a ~1 px peek. Both tops round independently, so allow one pixel.
            Should-Be $kit.State.HiddenPhysicalBounds.Y `
                ($kit.State.ShownPhysicalBounds.Y - $kit.State.PhysicalBounds.Height - 2) 1

            $pointer.X = -100
            $pointer.Y = -280
            & $kit.Reveal
            Should-Be $kit.State.Placement.MonitorId 'Left portrait'
            Should-Be $kit.State.LastValidMonitorId 'Left portrait'
        }.GetNewClosure() | Out-Null

        Should-BeTrue ($positionCalls.Count -ge 1)
        Should-BeTrue ($positionCalls[0].Hwnd -ne [IntPtr]::Zero)
    }

    It 'keeps native physical placement authoritative through creation timer reveal and conceal' {
        $settings = Get-SnipDefaultSettings
        $settings.WidgetVisible = $true
        $topology = New-SnipDisplayTopology -RequestId widget-native-authority -MonitorDescriptors @(
            [pscustomobject]@{ Id='Scaled left'; X=-2560; Y=-200; Width=2560; Height=1600; WorkX=-2560; WorkY=-160; WorkWidth=2560; WorkHeight=1520; DpiX=192; DpiY=192; IsPrimary=$false },
            [pscustomobject]@{ Id='Primary'; X=0; Y=0; Width=1920; Height=1080; WorkX=0; WorkY=0; WorkWidth=1920; WorkHeight=1040; DpiX=96; DpiY=96; IsPrimary=$true }
        )
        # Inside the 608 px wide widget centred at x -1584..-976.
        $pointer = [pscustomobject]@{ X=-1400; Y=300 }
        $positionCalls = [System.Collections.ArrayList]::new()
        $context = [pscustomobject]@{
            Settings = $settings
            SubmitRequest = { param($mode,$delay,$source,$monitorId) }
            OpenSettings = { }
            AnimationsEnabled = $true
            GetDisplayTopology = { $topology }.GetNewClosure()
            GetPointerPhysicalPosition = { $pointer }.GetNewClosure()
            SetWidgetPosition = {
                param($hwnd,$bounds)
                [void]$positionCalls.Add([pscustomobject]@{
                    Hwnd=$hwnd; X=$bounds.X; Y=$bounds.Y; Width=$bounds.Width; Height=$bounds.Height
                })
                $true
            }.GetNewClosure()
        }

        Show-FloatingWidget -Context $context -TestAction {
            param($kit)
            $initialLeft = $kit.Window.Left
            $initialTop = $kit.Window.Top
            # 304 x 108 DIP at 200%: 608 x 216 px, centred in a 2560 px work area.
            Should-Be $kit.State.CurrentPhysicalBounds.X -1584
            Should-Be $kit.State.CurrentPhysicalBounds.Y -358

            & $kit.Reveal
            Should-Be $kit.Window.Left $initialLeft
            Should-Be $kit.Window.Top $initialTop
            Should-BeFalse $kit.Window.HasAnimatedProperties
            Should-Be $kit.State.CurrentPhysicalBounds.Y -140

            $pointer.Y = -160
            & $kit.TimerTick
            Should-Be $kit.Window.Left $initialLeft
            Should-Be $kit.Window.Top $initialTop
            Should-BeFalse $kit.Window.HasAnimatedProperties
            Should-Be $kit.State.CurrentPhysicalBounds.Y -140

            $pointer.Y = 500
            & $kit.TimerTick
            Should-Be $kit.Window.Left $initialLeft
            Should-Be $kit.Window.Top $initialTop
            Should-BeFalse $kit.Window.HasAnimatedProperties
            Should-Be $kit.State.CurrentPhysicalBounds.Y -358

            & $kit.Conceal
            Should-Be $kit.Window.Left $initialLeft
            Should-Be $kit.Window.Top $initialTop
            Should-BeFalse $kit.Window.HasAnimatedProperties
            Should-Be $kit.State.CurrentPhysicalBounds.Y -358
        }.GetNewClosure() | Out-Null

        # Creation, Reveal, the conceal tick and Conceal move the window; the
        # tick that found it already revealed does not.
        Should-Be (@($positionCalls | ForEach-Object Y) -join ',') '-358,-140,-358,-358'
        Should-Be $positionCalls[0].X -1584
    }

    It 'reads neither the topology nor SetWindowPos on a timer tick that changes nothing' {
        $settings = Get-SnipDefaultSettings
        $settings.WidgetVisible = $true
        $topology = New-SnipDisplayTopology -RequestId widget-quiet-tick -MonitorDescriptors @(
            [pscustomobject]@{ Id='Left'; X=-1920; Y=0; Width=1920; Height=1080; WorkX=-1920; WorkY=0; WorkWidth=1920; WorkHeight=1040; DpiX=96; DpiY=96; IsPrimary=$false },
            [pscustomobject]@{ Id='Primary'; X=0; Y=0; Width=1920; Height=1080; WorkX=0; WorkY=0; WorkWidth=1920; WorkHeight=1040; DpiX=96; DpiY=96; IsPrimary=$true }
        )
        $pointer = [pscustomobject]@{ X=900; Y=600 }
        $counts = @{ Topology = 0; Position = 0 }
        $context = [pscustomobject]@{
            Settings = $settings
            SubmitRequest = { param($mode,$delay,$source,$monitorId) }
            OpenSettings = { }
            GetDisplayTopology = { $counts.Topology++; $topology }.GetNewClosure()
            GetPointerPhysicalPosition = { $pointer }.GetNewClosure()
            SetWidgetPosition = { param($hwnd,$bounds) $counts.Position++; $true }.GetNewClosure()
        }

        Show-FloatingWidget -Context $context -TestAction {
            param($kit)
            $topologyReads = $counts.Topology
            $moves = $counts.Position
            for ($tick = 0; $tick -lt 20; $tick++) { & $kit.TimerTick }
            Should-Be $counts.Topology $topologyReads
            Should-Be $counts.Position $moves
            Should-Be $kit.State.Placement.MonitorId 'Primary'

            # Moving to the other monitor re-places the widget there, once.
            $pointer.X = -900
            & $kit.TimerTick
            & $kit.TimerTick
            Should-Be $kit.State.Placement.MonitorId 'Left'
            Should-Be $kit.State.CurrentPhysicalBounds.X ($kit.State.HiddenPhysicalBounds.X)
            Should-Be $counts.Position ($moves + 1)
            Should-Be $counts.Topology $topologyReads

            # An explicit reveal rereads the topology.
            & $kit.Reveal
            Should-Be $counts.Topology ($topologyReads + 1)
        }.GetNewClosure() | Out-Null
    }
}

Describe 'Stock tray menu presentation' {
    It 'rebuilds Display from one current topology snapshot and submits its stable monitor ID' {
        $requests = [System.Collections.ArrayList]::new()
        $topologyCalls = @{ Count = 0 }
        $topology = New-SnipDisplayTopology -RequestId tray-first -MonitorDescriptors @(
            [pscustomobject]@{ Id='Left display'; X=-1200; Y=0; Width=1200; Height=1600; WorkX=-1200; WorkY=0; WorkWidth=1200; WorkHeight=1560; DpiX=144; DpiY=144; IsPrimary=$false },
            [pscustomobject]@{ Id='Primary display'; X=0; Y=0; Width=1920; Height=1080; WorkX=0; WorkY=0; WorkWidth=1920; WorkHeight=1040; DpiX=96; DpiY=96; IsPrimary=$true }
        )
        $nextTopology = New-SnipDisplayTopology -RequestId tray-second -MonitorDescriptors @(
            [pscustomobject]@{ Id='Above display'; X=0; Y=-1200; Width=1600; Height=1200; WorkX=0; WorkY=-1200; WorkWidth=1600; WorkHeight=1160; DpiX=192; DpiY=192; IsPrimary=$false }
        )
        $topologyState = [pscustomobject]@{ Value=$topology }
        $context = [pscustomobject]@{
            Settings = Get-SnipDefaultSettings
            ActiveShortcut = 'Ctrl+Alt+Shift+Q'
            SubmitRequest = {
                param($mode,$delay,$source,$monitorId)
                [void]$requests.Add([pscustomobject]@{ Mode=$mode; Delay=$delay; Source=$source; MonitorId=$monitorId })
            }.GetNewClosure()
            GetDisplayTopology = {
                $topologyCalls.Count++
                $topologyState.Value
            }.GetNewClosure()
            OpenSettings = { }
            OpenAbout = { }
            Exit = { }
        }
        $menu = New-SnipTrayMenu -Context $context
        try {
            # No snapshot at construction; one per open, to pick up hot-plugged
            # monitors.
            Should-Be $topologyCalls.Count 0
            $menu.Show([System.Drawing.Point]::new(-10000, -10000))
            [System.Windows.Forms.Application]::DoEvents()
            $menu.Tag.DisplayOpeningHandler.Invoke(
                $menu.Tag.Items.Display, [EventArgs]::Empty)
            Should-Be $topologyCalls.Count 1
            Should-Be ($menu.Tag.Items.Display.DropDownItems.Count) 2
            $primary = $menu.Tag.Items.Display.DropDownItems[1]
            Should-Be $primary.Text 'Primary display - 1920 x 1080 (Primary)'
            Should-Be $primary.Tag.MonitorId 'Primary display'
            $primary.PerformClick()
            Should-Be $requests.Count 1
            Should-Be $requests[0].Mode 'Display'
            Should-Be $requests[0].MonitorId 'Primary display'
            Should-Be $requests[0].Source 'Tray'

            $topologyState.Value = $nextTopology
            $menu.Close()
            $menu.Show([System.Drawing.Point]::new(-10000, -10000))
            [System.Windows.Forms.Application]::DoEvents()
            $menu.Tag.DisplayOpeningHandler.Invoke(
                $menu.Tag.Items.Display, [EventArgs]::Empty)
            Should-Be $topologyCalls.Count 2
            Should-Be $menu.Tag.Items.Display.DropDownItems.Count 1
            Should-Be $menu.Tag.Items.Display.DropDownItems[0].Tag.MonitorId 'Above display'
        } finally {
            $menu.Dispose()
        }
    }

    It 'seeds the Display submenu without enumerating displays and fills it on open' {
        # Regression: Display used to be added with an empty DropDownItems
        # collection and filled only from DropDownOpening. WinForms gates both
        # the submenu arrow and the open path on HasDropDownItems, so the event
        # never fired and the submenu could never be opened. A disabled
        # stand-in row keeps it openable; the topology (a slow WMI query in
        # the real provider) is only read when the submenu opens.
        $topologyCalls = @{ Count = 0 }
        $topology = New-SnipDisplayTopology -RequestId tray-seed -MonitorDescriptors @(
            [pscustomobject]@{ Id='left'; X=-1200; Y=0; Width=1200; Height=1600; WorkX=-1200; WorkY=0; WorkWidth=1200; WorkHeight=1560; DpiX=144; DpiY=144; IsPrimary=$false; DisplayName='DELL U2412M' },
            [pscustomobject]@{ Id='primary'; X=0; Y=0; Width=1920; Height=1080; WorkX=0; WorkY=0; WorkWidth=1920; WorkHeight=1040; DpiX=96; DpiY=96; IsPrimary=$true; DisplayName='Display 1' }
        )
        $requests = [System.Collections.ArrayList]::new()
        $context = [pscustomobject]@{
            Settings = Get-SnipDefaultSettings
            ActiveShortcut = 'Ctrl+Alt+Shift+Q'
            SubmitRequest = {
                param($mode,$delay,$source,$monitorId)
                [void]$requests.Add([pscustomobject]@{ Mode=$mode; Source=$source; MonitorId=$monitorId })
            }.GetNewClosure()
            GetDisplayTopology = { $topologyCalls.Count++; $topology }.GetNewClosure()
            OpenSettings = { }
            OpenAbout = { }
            Exit = { }
        }
        $onDropDownShow = [System.Windows.Forms.ToolStripDropDownItem].GetMethod(
            'OnDropDownShow', [System.Reflection.BindingFlags]'NonPublic,Instance')
        $menu = New-SnipTrayMenu -Context $context
        try {
            $display = $menu.Tag.Items.Display
            Should-BeTrue $display.HasDropDownItems
            Should-Be $topologyCalls.Count 0
            Should-Be $display.DropDownItems.Count 1
            $pending = $display.DropDownItems[0]
            Should-Be $pending.Name 'Display_Pending'
            Should-BeFalse $pending.Enabled
            Should-BeTrue $pending.Tag.IsPlaceholder
            Should-Be $pending.Tag.ClickHandler $null
            Should-Be $menu.Tag.DisplayChildHandlers.Count 0

            $onDropDownShow.Invoke($display, @([EventArgs]::Empty))
            Should-Be $topologyCalls.Count 1
            Should-Be $display.DropDownItems.Count (@($topology.Descriptors).Count)
            $expected = @($topology.Descriptors | ForEach-Object {
                '{0} - {1} x {2}{3}' -f $_.DisplayName, [int]$_.Width, [int]$_.Height,
                    $(if ([bool]$_.IsPrimary) { ' (Primary)' } else { '' })
            })
            Should-Be ((@($display.DropDownItems) | ForEach-Object Text) -join '|') ($expected -join '|')
            Should-Be ((@($display.DropDownItems) | ForEach-Object { $_.Tag.MonitorId }) -join ',') 'left,primary'
            foreach ($child in $display.DropDownItems) {
                Should-BeTrue $child.Enabled
                Should-BeTrue ($child.Tag.ClickHandler -is [EventHandler])
                Should-BeFalse $child.Tag.IsPlaceholder
            }

            $display.DropDownItems[1].PerformClick()
            Should-Be $requests.Count 1
            Should-Be $requests[0].Mode 'Display'
            Should-Be $requests[0].Source 'Tray'
            Should-Be $requests[0].MonitorId 'primary'
        } finally {
            $menu.Dispose()
        }
    }

    It 'rebuilds the seeded Display submenu on DropDownOpening without duplicating items' {
        $topologyState = [pscustomobject]@{ Value = $null }
        $topologyState.Value = New-SnipDisplayTopology -RequestId tray-rebuild-first -MonitorDescriptors @(
            [pscustomobject]@{ Id='primary'; X=0; Y=0; Width=1920; Height=1080; WorkX=0; WorkY=0; WorkWidth=1920; WorkHeight=1040; DpiX=96; DpiY=96; IsPrimary=$true; DisplayName='Display 1' }
        )
        $context = [pscustomobject]@{
            Settings = Get-SnipDefaultSettings
            ActiveShortcut = 'Ctrl+Alt+Shift+Q'
            SubmitRequest = { param($mode,$delay,$source,$monitorId) }
            GetDisplayTopology = { $topologyState.Value }.GetNewClosure()
            OpenSettings = { }
            OpenAbout = { }
            Exit = { }
        }
        # DropDownOpening has no protected raiser of its own; ToolStripDropDownItem
        # raises it from OnDropDownShow, which is what ShowDropDown and the mouse
        # both end up calling.
        $onDropDownShow = [System.Windows.Forms.ToolStripDropDownItem].GetMethod(
            'OnDropDownShow', [System.Reflection.BindingFlags]'NonPublic,Instance')
        Should-BeTrue ($null -ne $onDropDownShow)
        $menu = New-SnipTrayMenu -Context $context
        try {
            $display = $menu.Tag.Items.Display
            Should-Be $display.DropDownItems.Count 1
            Should-Be $display.DropDownItems[0].Name 'Display_Pending'

            $onDropDownShow.Invoke($display, @([EventArgs]::Empty))
            Should-Be $display.DropDownItems.Count 1
            Should-Be $display.DropDownItems[0].Tag.MonitorId 'primary'

            $onDropDownShow.Invoke($display, @([EventArgs]::Empty))
            Should-Be $display.DropDownItems.Count 1
            Should-Be $menu.Tag.DisplayChildHandlers.Count 1

            # A hot-plugged monitor appears on the next open.
            $topologyState.Value = New-SnipDisplayTopology -RequestId tray-rebuild-second -MonitorDescriptors @(
                [pscustomobject]@{ Id='primary'; X=0; Y=0; Width=1920; Height=1080; WorkX=0; WorkY=0; WorkWidth=1920; WorkHeight=1040; DpiX=96; DpiY=96; IsPrimary=$true; DisplayName='Display 1' },
                [pscustomobject]@{ Id='hotplug'; X=1920; Y=0; Width=2560; Height=1440; WorkX=1920; WorkY=0; WorkWidth=2560; WorkHeight=1400; DpiX=96; DpiY=96; IsPrimary=$false; DisplayName='LG ULTRAWIDE' }
            )
            $onDropDownShow.Invoke($display, @([EventArgs]::Empty))
            Should-Be $display.DropDownItems.Count 2
            Should-BeTrue $display.HasDropDownItems
            $ids = @($display.DropDownItems | ForEach-Object { $_.Tag.MonitorId })
            Should-Be ($ids -join ',') 'primary,hotplug'
            Should-Be $ids.Count (@($ids | Sort-Object -Unique).Count)
            $names = @($display.DropDownItems | ForEach-Object Name)
            Should-Be $names.Count (@($names | Sort-Object -Unique).Count)
        } finally {
            $menu.Dispose()
        }
    }

    It 'shows one disabled placeholder when no display is enumerated' {
        $onDropDownShow = [System.Windows.Forms.ToolStripDropDownItem].GetMethod(
            'OnDropDownShow', [System.Reflection.BindingFlags]'NonPublic,Instance')
        $emptyTopology = [pscustomobject]@{ Descriptors = @() }
        $providers = [ordered]@{
            'empty topology' = { $emptyTopology }.GetNewClosure()
            'failing enumeration' = { throw 'monitor enumeration failed' }
        }
        foreach ($entry in $providers.GetEnumerator()) {
            $context = [pscustomobject]@{
                Settings = Get-SnipDefaultSettings
                ActiveShortcut = 'Ctrl+Alt+Shift+Q'
                SubmitRequest = { param($mode,$delay,$source,$monitorId) throw 'a placeholder must not submit a capture' }
                GetDisplayTopology = $entry.Value
                OpenSettings = { }
                OpenAbout = { }
                Exit = { }
            }
            $menu = New-SnipTrayMenu -Context $context
            try {
                $display = $menu.Tag.Items.Display
                $onDropDownShow.Invoke($display, @([EventArgs]::Empty))
                # HasDropDownItems is the whole point: without a row WinForms
                # shows no arrow and never raises DropDownOpening again.
                Should-BeTrue $display.HasDropDownItems
                Should-Be $display.DropDownItems.Count 1
                $placeholder = $display.DropDownItems[0]
                Should-Be $placeholder.Text 'No displays detected'
                Should-Be $placeholder.Name 'Display_None'
                Should-BeFalse $placeholder.Enabled
                Should-BeTrue $placeholder.Tag.IsPlaceholder
                Should-Be $placeholder.Tag.ClickHandler $null
                Should-Be $menu.Tag.DisplayChildHandlers.Count 0

                $onDropDownShow.Invoke($display, @([EventArgs]::Empty))
                Should-Be $display.DropDownItems.Count 1
                Should-Be $display.DropDownItems[0].Text 'No displays detected'
            } finally {
                $menu.Dispose()
            }
        }
    }

    It 'uses the Darkroom professional renderer and the exact primary action order' {
        $context = [pscustomobject]@{
            Settings = Get-SnipDefaultSettings
            ActiveShortcut = 'Ctrl+Alt+Shift+Q'
            SubmitRequest = { param($mode,$delay) }
            OpenSettings = { }
            OpenAbout = { }
            Exit = { }
        }
        $menu = New-SnipTrayMenu -Context $context
        try {
            Should-BeTrue ($menu -is [System.Windows.Forms.ContextMenuStrip])
            # The tray is the one surface WPF's Fluent theme cannot reach, so it
            # uses the professional renderer with the Darkroom colour table.
            # Owner drawing is retired outright.
            Should-BeTrue ($menu.Renderer -is [System.Windows.Forms.ToolStripProfessionalRenderer])
            Should-BeFalse $menu.Tag.OwnerDrawn
            Should-Be ($menu.Tag.PSObject.Properties['Palette']) $null
            Should-Be ($menu.Tag.PSObject.Properties['CheckPalette']) $null
            Should-Be ($menu.Tag.PSObject.Properties['RenderHandlers']) $null
            Should-Be ($menu.Tag.PrimaryOrder -join ',') 'Smart,Full,Window,Display,Settings,About,Exit'
            Should-Be ($menu.Tag.Order -join ',') 'Smart,Full,Window,Display,Separator1,Delay,Settings,Widget,OpenFolder,Separator2,About,Uninstall,Exit'
        } finally {
            $menu.Dispose()
        }
    }

    It 'paints the menu and every drop-down from the Darkroom palette' {
        $settings = Get-SnipDefaultSettings
        $settings.WidgetVisible = $true
        $context = [pscustomobject]@{
            Settings = $settings
            ActiveShortcut = 'Ctrl+Alt+Shift+Q'
            SubmitRequest = { param($mode,$delay) }
            OpenSettings = { }
            OpenAbout = { }
            Exit = { }
        }

        # One fixed theme: the menu takes the Darkroom panel and ink.
        $palette = Get-SnipTrayMenuPalette
        $hex = { param($c) '#{0:X2}{1:X2}{2:X2}' -f $c.R, $c.G, $c.B }
        $menu = New-SnipTrayMenu -Context $context
        try {
            Should-Be (& $hex $menu.BackColor) $palette.Surface
            Should-Be (& $hex $menu.ForeColor) $palette.Text
            Should-BeTrue ($menu.Renderer -is `
                [System.Windows.Forms.ToolStripProfessionalRenderer])
            foreach ($lifecycle in $menu.Tag.DropDownLifecycles) {
                Should-Be $lifecycle.DropDown.BackColor.ToArgb() $menu.BackColor.ToArgb()
                Should-Be $lifecycle.DropDown.ForeColor.ToArgb() $menu.ForeColor.ToArgb()
            }
        } finally { $menu.Dispose() }
    }

    It 'installs no custom render handler on the tray renderer' {
        # The retired implementation owner-drew the background, border, item
        # fill, text, separators and the check glyph. None of that may return.
        $body = (Get-Command New-SnipTrayMenu -CommandType Function).ScriptBlock.ToString()
        foreach ($retired in 'add_RenderToolStripBackground','add_RenderToolStripBorder',
                'add_RenderMenuItemBackground','add_RenderItemText',
                'add_RenderSeparator','add_RenderItemCheck') {
            Should-BeFalse ($body -match [regex]::Escape($retired))
        }
        Should-BeFalse ($body -match 'ColorTranslator')
        Should-BeFalse ($body -match 'Get-SnipThemeTokens|Get-SnipFluentPalette')
    }

    It 'applies the root visual policy to every nested tray dropdown' {
        $context = [pscustomobject]@{
            Settings = Get-SnipDefaultSettings
            ActiveShortcut = 'Ctrl+Alt+Shift+Q'
            SubmitRequest = { param($mode,$delay) }
            OpenSettings = { }
            OpenAbout = { }
            Exit = { }
        }
        $menu = New-SnipTrayMenu -Context $context
        try {
            Should-Be $menu.Tag.DropDownLifecycles.Count 3
            foreach ($lifecycle in $menu.Tag.DropDownLifecycles) {
                $dropDown = $lifecycle.DropDown
                Should-BeTrue ([object]::ReferenceEquals($dropDown.Renderer, $menu.Renderer))
                Should-Be $dropDown.BackColor.ToArgb() $menu.BackColor.ToArgb()
                Should-Be $dropDown.ForeColor.ToArgb() $menu.ForeColor.ToArgb()
                Should-Be $dropDown.Font.Name $menu.Font.Name
                Should-Be $dropDown.Font.Size $menu.Font.Size
                Should-Be $dropDown.Font.Style $menu.Font.Style
                Should-Be $dropDown.Margin $menu.Margin
                Should-Be $dropDown.Padding $menu.Padding
                if ($dropDown -is [System.Windows.Forms.ToolStripDropDownMenu]) {
                    Should-Be $dropDown.ShowImageMargin $menu.ShowImageMargin
                    Should-Be $dropDown.ShowCheckMargin $menu.ShowCheckMargin
                }
            }
        } finally {
            $menu.Dispose()
        }
    }


    It 'routes capture settings about and exit actions to the supplied services' {
        $requests = [System.Collections.ArrayList]::new()
        $actions = [System.Collections.ArrayList]::new()
        $context = [pscustomobject]@{
            Settings = Get-SnipDefaultSettings
            ActiveShortcut = 'Ctrl+Alt+Shift+Q'
            SubmitRequest = { param($mode,$delay) [void]$requests.Add($mode) }.GetNewClosure()
            OpenSettings = { [void]$actions.Add('Settings') }.GetNewClosure()
            OpenAbout = { [void]$actions.Add('About') }.GetNewClosure()
            Exit = { [void]$actions.Add('Exit') }.GetNewClosure()
        }
        $menu = New-SnipTrayMenu -Context $context
        try {
            foreach ($name in 'Smart','Full','Window','Settings','About','Exit') {
                $menu.Tag.Items[$name].PerformClick()
            }
            Should-Be ($requests -join ',') 'Smart,Full,Window'
            Should-Be ($actions -join ',') 'Settings,About,Exit'
        } finally {
            $menu.Dispose()
        }
    }

    It 'registers every open tray dropdown HWND and unregisters each exactly once on close' {
        $registered = [System.Collections.ArrayList]::new()
        $unregistered = [System.Collections.ArrayList]::new()
        $context = [pscustomobject]@{
            Settings = Get-SnipDefaultSettings
            ActiveShortcut = 'Ctrl+Alt+Shift+Q'
            SubmitRequest = { param($mode,$delay) }
            OpenSettings = { }
            OpenAbout = { }
            Exit = { }
            RegisterWindow = { param($hwnd) [void]$registered.Add($hwnd) }.GetNewClosure()
            UnregisterWindow = { param($hwnd) [void]$unregistered.Add($hwnd) }.GetNewClosure()
        }
        $menu = New-SnipTrayMenu -Context $context
        try {
            $menu.Show([System.Drawing.Point]::new(-10000, -10000))
            [System.Windows.Forms.Application]::DoEvents()
            $menu.Tag.Items.Delay.ShowDropDown()
            [System.Windows.Forms.Application]::DoEvents()
            $menu.Tag.Items.Display.ShowDropDown()
            [System.Windows.Forms.Application]::DoEvents()
            Should-Be $registered.Count 3
            Should-BeTrue ($registered[0] -ne [IntPtr]::Zero)
            Should-BeTrue ($registered[1] -ne [IntPtr]::Zero)
            Should-BeTrue ($registered[2] -ne [IntPtr]::Zero)
            Should-Be $registered.Count (@($registered | Sort-Object -Unique).Count)
            $menu.Close()
            [System.Windows.Forms.Application]::DoEvents()
            Should-Be $unregistered.Count 3
            Should-Be (@($unregistered | Sort-Object) -join ',') `
                (@($registered | Sort-Object) -join ',')
        } finally {
            $menu.Dispose()
        }
        Should-Be $unregistered.Count 3
    }

    It 'uses disposal fallback for every still-open tray dropdown without double unregistering' {
        $registered = [System.Collections.ArrayList]::new()
        $unregistered = [System.Collections.ArrayList]::new()
        $context = [pscustomobject]@{
            Settings = Get-SnipDefaultSettings
            ActiveShortcut = 'Ctrl+Alt+Shift+Q'
            SubmitRequest = { param($mode,$delay) }
            OpenSettings = { }
            OpenAbout = { }
            Exit = { }
            RegisterWindow = { param($hwnd) [void]$registered.Add($hwnd) }.GetNewClosure()
            UnregisterWindow = { param($hwnd) [void]$unregistered.Add($hwnd) }.GetNewClosure()
        }
        $menu = New-SnipTrayMenu -Context $context
        $menu.Show([System.Drawing.Point]::new(-10000, -10000))
        [System.Windows.Forms.Application]::DoEvents()
        $menu.Tag.Items.Delay.ShowDropDown()
        [System.Windows.Forms.Application]::DoEvents()
        $menu.Tag.Items.Display.ShowDropDown()
        [System.Windows.Forms.Application]::DoEvents()
        Should-Be $registered.Count 3

        $menu.Dispose()
        [System.Windows.Forms.Application]::DoEvents()

        Should-Be $unregistered.Count 3
        Should-Be (@($unregistered | Sort-Object) -join ',') `
            (@($registered | Sort-Object) -join ',')
    }

    It 'keeps utility surfaces free of direct capture calls' {
        $forbidden = @(
            'Invoke-SmartCapture','Invoke-FullScreenCapture','Invoke-WindowCapture',
            'Show-SmartOverlay','Show-PreviewWindow','New-ScreenBitmap','Request-SnipCapture'
        )
        foreach ($functionName in 'Show-SettingsWindow','Show-AboutWindow','Show-FloatingWidget','New-SnipTrayMenu') {
            $ast = (Get-Command $functionName -CommandType Function).ScriptBlock.Ast
            $commands = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) |
                ForEach-Object { $_.GetCommandName() })
            foreach ($commandName in $forbidden) {
                Should-BeFalse ($commands -contains $commandName)
            }
        }
    }
}

Describe 'Floating Studio monitor placement review fixes' {
    It 'uses supplied capture topology in Preview without monitor re-enumeration' {
        $topology = New-SnipDisplayTopology -RequestId preview-supplied -MonitorDescriptors @(
            [pscustomobject]@{ Id='above-200'; X=200; Y=-1800; Width=1200; Height=1800; WorkX=200; WorkY=-1760; WorkWidth=1200; WorkHeight=1760; DpiX=192; DpiY=192; IsPrimary=$false },
            [pscustomobject]@{ Id='primary'; X=0; Y=0; Width=1920; Height=1080; WorkX=0; WorkY=0; WorkWidth=1920; WorkHeight=1040; DpiX=96; DpiY=96; IsPrimary=$true }
        )
        $originalEnumerator = (Get-Command Get-SnipMonitorDescriptors -CommandType Function).ScriptBlock
        Set-Item Function:\Get-SnipMonitorDescriptors -Value { throw 'monitor enumeration must not run' }
        $bitmap = [System.Drawing.Bitmap]::new(20, 20)
        $bitmap.Tag = [pscustomobject]@{
            X=300; Y=-1700; Width=600; Height=900; DisplayTopology=$topology
        }
        try {
            $result = Show-PreviewWindow -Bitmap $bitmap -DisplayTopology $topology -TestAction {
                param($kit)
                Should-Be $kit.Context.PresentationState.DisplayTopology.Fingerprint `
                    $topology.Fingerprint
                Should-Be $kit.Context.CaptureMonitor.Id 'above-200'
            }.GetNewClosure()
            Should-Be $result 'UserCancelled'
        } finally {
            Set-Item Function:\Get-SnipMonitorDescriptors -Value $originalEnumerator
            if ($null -ne $bitmap) {
                try { $bitmap.Dispose() } catch {}
            }
        }
    }

    It 'publishes each monitor physical working area' {
        $descriptors = @(Get-SnipMonitorDescriptors)
        Should-BeTrue ($descriptors.Count -gt 0)
        foreach ($descriptor in $descriptors) {
            foreach ($propertyName in 'WorkX','WorkY','WorkWidth','WorkHeight') {
                Should-BeTrue ($null -ne $descriptor.PSObject.Properties[$propertyName])
            }
            Should-BeTrue ($descriptor.WorkWidth -gt 0)
            Should-BeTrue ($descriptor.WorkHeight -gt 0)
            Should-BeTrue ($descriptor.WorkX -ge $descriptor.X)
            Should-BeTrue ($descriptor.WorkY -ge $descriptor.Y)
            Should-BeTrue (($descriptor.WorkX + $descriptor.WorkWidth) -le
                ($descriptor.X + $descriptor.Width))
            Should-BeTrue (($descriptor.WorkY + $descriptor.WorkHeight) -le
                ($descriptor.Y + $descriptor.Height))
        }
    }

    It 'chooses the largest cross-monitor capture intersection' {
        $bitmap = [System.Drawing.Bitmap]::new(32, 32)
        try {
            $monitors = @(
                [pscustomobject]@{ Id='Left'; X=-1000; Y=0; Width=1000; Height=1000; WorkX=-1000; WorkY=0; WorkWidth=1000; WorkHeight=960; DpiX=96; DpiY=96; IsPrimary=$true },
                [pscustomobject]@{ Id='Right'; X=0; Y=650; Width=1000; Height=100; WorkX=0; WorkY=650; WorkWidth=1000; WorkHeight=100; DpiX=96; DpiY=96; IsPrimary=$false }
            )
            # The capture center is on Right, but Left owns twice the captured area.
            $context = New-SnipPreviewContext -Bitmap $bitmap `
                -CaptureBounds ([pscustomobject]@{ X=-200; Y=500; Width=600; Height=400 }) `
                -MonitorDescriptors $monitors
            Should-Be $context.CaptureMonitor.Id 'Left'
        } finally { $bitmap.Dispose() }
    }

    It 'converts 150-percent negative-origin placement and applies exact physical work-area bounds' {
        $bitmap = [System.Drawing.Bitmap]::new(32, 32)
        $calls = [System.Collections.ArrayList]::new()
        $setWindowPosition = {
            param($hwnd,$bounds)
            $calls.Add([pscustomobject]@{ Hwnd=$hwnd; Bounds=$bounds }) | Out-Null
            $true
        }.GetNewClosure()
        $context = $null
        $shell = $null
        try {
            $monitor = [pscustomobject]@{
                Id='ScaledLeft'; X=-2560; Y=-200; Width=2560; Height=1600
                WorkX=-2560; WorkY=-160; WorkWidth=2560; WorkHeight=1520
                DpiX=144; DpiY=144; IsPrimary=$false
            }
            $context = New-SnipPreviewContext -Bitmap $bitmap `
                -CaptureBounds ([pscustomobject]@{ X=-2400; Y=-100; Width=800; Height=600 }) `
                -MonitorDescriptors @($monitor) -SetWindowPosition $setWindowPosition
            Should-Be $context.PlacementState.Effect.Name 'ApplyPlacement'
            Should-Be $context.PresentationState.DisplayTopology.Descriptors[0].Id 'ScaledLeft'
            Should-Be $context.InitialBounds.Width 1180
            Should-Be $context.InitialBounds.Height 760
            Should-Be $context.InitialPhysicalBounds.X -2560
            Should-Be $context.InitialPhysicalBounds.Y -160
            Should-Be $context.InitialPhysicalBounds.Width 1770
            Should-Be $context.InitialPhysicalBounds.Height 1140

            $shell = New-SnipPreviewWindow -Context $context
            $shell.Window.Show()
            [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke(
                [Action]{}, [System.Windows.Threading.DispatcherPriority]::Background)
            Should-Be $calls.Count 1
            Should-BeTrue ($calls[0].Hwnd -ne [IntPtr]::Zero)
            Should-Be $calls[0].Bounds.X -2560
            Should-Be $calls[0].Bounds.Y -160
            Should-Be $calls[0].Bounds.Width 1770
            Should-Be $calls[0].Bounds.Height 1140
            Should-BeTrue $context.PlacementState.HandlersAttached
            $shell.Window.Close()
            Should-BeFalse $context.PlacementState.HandlersAttached
            foreach ($split in $context.SplitControls.Values) {
                Should-BeFalse $split.State.HandlersAttached
            }
        } finally {
            if ($null -ne $shell -and $shell.Window.IsVisible) { $shell.Window.Close() }
            $bitmap.Dispose()
        }
    }
}

Describe 'Floating Studio routed chrome review fixes' {
    It 'routes actual Alt Space through the single command router' {
        $bitmap = [System.Drawing.Bitmap]::new(16,16)
        $systemMenuCalls = @{ Count=0; ResolveCount=0 }
        $result = Show-PreviewWindow -Bitmap $bitmap -TestAction {
            param($kit)
            # A nested GetNewClosure() captures only this block's locals, so
            # bind the outer counter here for the closures below.
            $calls = $systemMenuCalls
            $originalResolver = $kit.CommandRouter.Resolve
            $kit.CommandRouter.Resolve = {
                param($focusedRole,$editorState,$key,$modifiers)
                $calls.ResolveCount++
                & $originalResolver $focusedRole $editorState $key $modifiers
            }.GetNewClosure()
            $kit.Context.GetKeyboardModifiers = {
                [System.Windows.Input.ModifierKeys]::Alt
            }
            $kit.CommandRouter.SystemMenuAction = {
                $calls.Count++
            }.GetNewClosure()
            Should-BeFalse ($kit.CommandRouter.PSObject.Properties.Name -contains
                'RouteWindowChord')
            $eventArgs = New-RoutedKeyEvent -Target $kit.Win -Key Space -SystemKey Space
            $kit.Win.RaiseEvent($eventArgs)
            Should-BeTrue $eventArgs.Handled
            Should-Be $systemMenuCalls.Count 1
            Should-Be $systemMenuCalls.ResolveCount 1
            Should-Be $kit.CommandRouter.LastCommand 'ShowSystemMenu'
        }.GetNewClosure()
        Should-Be $result 'UserCancelled'
    }

    It 'routes actual Alt F4 unconditionally while an editor and popup claim focus' {
        $bitmap = [System.Drawing.Bitmap]::new(16,16)
        $closedByRoute = @{
            Context=$null; Event=$null; Key=$null; SystemKey=$null
        }
        $result = Show-PreviewWindow -Bitmap $bitmap -TestAction {
            param($kit)
            $kit.State.EditingText = $true
            $kit.Context.GetKeyboardModifiers = {
                [System.Windows.Input.ModifierKeys]::Alt
            }
            Should-BeFalse ($kit.CommandRouter.PSObject.Properties.Name -contains
                'RouteWindowChord')
            # WPF's Window class handler consumes a synthetic F4 raised through
            # RaiseEvent before instance handlers run. Drive the exact published
            # PreviewKeyDown handler with a real SystemKey-shaped KeyEventArgs.
            $eventArgs = New-RoutedKeyEvent -Target $kit.Win -Key F4 -SystemKey F4
            $closedByRoute.Event = $eventArgs
            $closedByRoute.Context = $kit.Context
            $closedByRoute.Key = $eventArgs.Key
            $closedByRoute.SystemKey = $eventArgs.SystemKey
            $kit.HandlePreviewKeyDown.Invoke($eventArgs) | Out-Null
        }.GetNewClosure()
        Should-Be $closedByRoute.Key ([System.Windows.Input.Key]::System)
        Should-Be $closedByRoute.SystemKey ([System.Windows.Input.Key]::F4)
        Should-Be $closedByRoute.Context.CommandRouter.ResolveCount 1
        Should-Be $closedByRoute.Context.CommandRouter.LastCommand 'ClosePreview'
        Should-BeTrue $closedByRoute.Event.Handled
        Should-Be $result 'UserCancelled'
    }
}

Describe 'Floating Studio copy completion contract' {
    It 'retries a busy clipboard after 50 100 and 200 milliseconds then closes on success' {
        $bitmap = [System.Drawing.Bitmap]::new(16, 16)
        $events = [System.Collections.ArrayList]::new()
        $delays = [System.Collections.ArrayList]::new()
        $attempts = @{ Count = 0 }
        $clipboardSetter = {
            param($image)
            $attempts.Count++
            if ($attempts.Count -lt 4) { throw 'clipboard busy' }
        }.GetNewClosure()
        $retryDelay = {
            param($milliseconds)
            $delays.Add($milliseconds) | Out-Null
        }.GetNewClosure()
        $result = Show-PreviewWindow -Bitmap $bitmap `
            -OnOutputStarting { param($kind) $events.Add("start:$kind") | Out-Null }.GetNewClosure() `
            -OnOutputCompleted { param($kind,$success) $events.Add("done:${kind}:$success") | Out-Null }.GetNewClosure() `
            -TestAction {
                param($kit)
                $kit.Context.ClipboardSetter = $clipboardSetter
                $kit.Context.RetryDelay = $retryDelay
                $kit.SplitControls.Copy.PrimaryButton.RaiseEvent(
                    [System.Windows.RoutedEventArgs]::new(
                        [System.Windows.Controls.Primitives.ButtonBase]::ClickEvent))
            }.GetNewClosure()
        Should-Be $result 'Completed'
        Should-Be $attempts.Count 4
        Should-Be (($delays) -join ',') '50,100,200'
        Should-Be (($events) -join ',') 'start:CopyAndClose,done:CopyAndClose:True'
        $disposed = $false
        try { $bitmap.GetPixel(0,0) | Out-Null } catch { $disposed = $true }
        Should-BeTrue $disposed
    }

    It 'copies and keeps Preview open from the split option' {
        $bitmap = [System.Drawing.Bitmap]::new(16, 16)
        $events = [System.Collections.ArrayList]::new()
        $wasOpenAfterCopy = @{ Value = $false }
        $result = Show-PreviewWindow -Bitmap $bitmap `
            -OnOutputStarting { param($kind) $events.Add("start:$kind") | Out-Null }.GetNewClosure() `
            -OnOutputCompleted { param($kind,$success) $events.Add("done:${kind}:$success") | Out-Null }.GetNewClosure() `
            -TestAction {
                param($kit)
                $kit.Context.ClipboardSetter = { param($image) }.GetNewClosure()
                $kit.Context.RetryDelay = { param($milliseconds) }.GetNewClosure()
                $kit.SplitControls.Copy.MenuItems.CopyKeepOpen.RaiseEvent(
                    [System.Windows.RoutedEventArgs]::new(
                        [System.Windows.Controls.MenuItem]::ClickEvent))
                $wasOpenAfterCopy.Value = $kit.Win.IsVisible
            }.GetNewClosure()
        Should-BeTrue $wasOpenAfterCopy.Value
        Should-Be $result 'UserCancelled'
        Should-Be (($events) -join ',') 'start:CopyKeepOpen,done:CopyKeepOpen:True'
    }

    It 'keeps Preview open with recoverable status after clipboard retries are exhausted' {
        $bitmap = [System.Drawing.Bitmap]::new(16, 16)
        $events = [System.Collections.ArrayList]::new()
        $delays = [System.Collections.ArrayList]::new()
        $attempts = @{ Count = 0 }
        $wasOpen = @{ Value=$false; Status=$null }
        $clipboardSetter = {
            param($image)
            $attempts.Count++
            throw 'clipboard remains busy'
        }.GetNewClosure()
        $retryDelay = {
            param($milliseconds)
            $delays.Add($milliseconds) | Out-Null
        }.GetNewClosure()
        $result = Show-PreviewWindow -Bitmap $bitmap `
            -OnOutputStarting { param($kind) $events.Add("start:$kind") | Out-Null }.GetNewClosure() `
            -OnOutputCompleted { param($kind,$success) $events.Add("done:${kind}:$success") | Out-Null }.GetNewClosure() `
            -TestAction {
                param($kit)
                $kit.Context.ClipboardSetter = $clipboardSetter
                $kit.Context.RetryDelay = $retryDelay
                $kit.SplitControls.Copy.PrimaryButton.RaiseEvent(
                    [System.Windows.RoutedEventArgs]::new(
                        [System.Windows.Controls.Primitives.ButtonBase]::ClickEvent))
                $wasOpen.Value = $kit.Win.IsVisible
                $wasOpen.Status = $kit.Win.FindName('StatusText').Text
            }.GetNewClosure()
        Should-Be $result 'UserCancelled'
        Should-BeTrue $wasOpen.Value
        Should-Be $attempts.Count 4
        Should-Be (($delays) -join ',') '50,100,200'
        Should-Be $wasOpen.Status 'Clipboard is unavailable'
        Should-Be (($events) -join ',') 'start:CopyAndClose,done:CopyAndClose:False'
    }
}

Describe 'Floating Studio popup policy edge cases' {
    It 'keeps the stock Close button and retires the custom More popup path' {
        $bitmap = [System.Drawing.Bitmap]::new(24,24)
        $shell = $null
        try {
            $context = New-SnipPreviewContext -Bitmap $bitmap `
                -SetWindowPosition { param($hwnd,$bounds) $true }
            $shell = New-SnipPreviewWindow -Context $context
            $close = $shell.Window.FindName('CloseBtn')
            Should-BeTrue ($close -is [System.Windows.Controls.Button])
            Should-Be $close.ReadLocalValue(
                [System.Windows.FrameworkElement]::StyleProperty) `
                ([System.Windows.DependencyProperty]::UnsetValue)
            Should-Be ($shell.Window.FindName('MoreBtn')) $null
        } finally {
            if ($null -ne $shell) { $shell.Window.Close() }
            $bitmap.Dispose()
        }
    }
}
Describe 'Task 7 routed Preview close and crop ownership' {
    It 'the final real Escape closes Preview through the single resolver level' {
        $bitmap = [System.Drawing.Bitmap]::new(32,24)
        $observed = @{ Command=$null; Handled=$false; Closed=$false }
        $result = Show-PreviewWindow -Bitmap $bitmap -TestAction {
            param($kit)
            $kit.Context.GetKeyboardModifiers = {
                [System.Windows.Input.ModifierKeys]::None
            }
            $kit.HighlightLayer.Focus() | Out-Null
            $escape = New-RoutedKeyEvent -Target $kit.HighlightLayer -Key Escape
            $kit.HighlightLayer.RaiseEvent($escape)
            $observed.Command = $kit.CommandRouter.LastCommand
            $observed.Handled = $escape.Handled
            $observed.Closed = -not $kit.Win.IsVisible
        }.GetNewClosure()
        Should-Be $result 'UserCancelled'
        Should-Be $observed.Command 'ClosePreview'
        Should-BeTrue $observed.Handled
        Should-BeTrue $observed.Closed
    }

    It 'real crop UI preserves sources and Preview close disposes the Bitmap exactly once' {
        $bitmap = [System.Drawing.Bitmap]::new(64,48)
        $bitmap.SetPixel(0,0,[System.Drawing.Color]::Fuchsia)
        $observed = @{ Ownership=$null; Source=$null; Pixel=$null }
        $result = Show-PreviewWindow -Bitmap $bitmap -TestAction {
            param($kit)
            $kit.Context.ToolControls.Crop.RaiseEvent(
                [System.Windows.RoutedEventArgs]::new(
                    [System.Windows.Controls.Primitives.ButtonBase]::ClickEvent))
            $start=[System.Windows.Point]::new(5,5)
            $finish=[System.Windows.Point]::new(50,35)
            $kit.HighlightLayer.RaiseEvent((New-RoutedMouseLeftEvent `
                -Target $kit.HighlightLayer -Position $start `
                -RoutedEvent ([System.Windows.UIElement]::MouseLeftButtonDownEvent)))
            $kit.HighlightLayer.RaiseEvent((New-RoutedMouseMoveEvent `
                -Target $kit.HighlightLayer -Position $finish))
            $kit.HighlightLayer.RaiseEvent((New-RoutedMouseLeftEvent `
                -Target $kit.HighlightLayer -Position $finish `
                -RoutedEvent ([System.Windows.UIElement]::MouseLeftButtonUpEvent)))
            $applyElement=$kit.Context.PropertyControls.Apply.Element
            $applyEvent=if($applyElement -is [System.Windows.Controls.MenuItem]){
                [System.Windows.Controls.MenuItem]::ClickEvent
            }else{[System.Windows.Controls.Primitives.ButtonBase]::ClickEvent}
            $applyElement.RaiseEvent([System.Windows.RoutedEventArgs]::new($applyEvent))
            Should-BeTrue ([object]::ReferenceEquals($kit.Context.Bitmap,$bitmap))
            Should-BeTrue ([object]::ReferenceEquals(
                $kit.Context.BitmapSource,$kit.PreviewImage.Source))
            Should-BeTrue $kit.Context.BitmapSource.IsFrozen
            Should-Be $kit.Context.Bitmap.GetPixel(0,0).ToArgb() `
                ([System.Drawing.Color]::Fuchsia.ToArgb())
            $observed.Ownership=$kit.OwnershipState
            $observed.Source=$kit.Context.BitmapSource
            $observed.Pixel=$kit.Context.Bitmap.GetPixel(0,0).ToArgb()
        }.GetNewClosure()
        Should-Be $result 'UserCancelled'
        Should-BeTrue ($null -ne $observed.Ownership)
        Should-BeTrue ($null -ne $observed.Ownership.PSObject.Properties['BitmapDisposed'])
        Should-BeTrue $observed.Ownership.BitmapDisposed
        Should-BeTrue $observed.Source.IsFrozen
        Should-Be $observed.Pixel ([System.Drawing.Color]::Fuchsia.ToArgb())
        $disposed=$false
        try { $bitmap.GetPixel(0,0) | Out-Null } catch { $disposed=$true }
        Should-BeTrue $disposed
        Should-BeTrue $observed.Ownership.BitmapDisposed
    }
}

Describe 'Task 7 authoritative annotation draft close cleanup' {
    It 'window close clears one live annotation draft exactly once' {
        $bitmap = [System.Drawing.Bitmap]::new(64,48)
        $observed = @{ Before=$null; After=$null; Context=$null }
        $result = Show-PreviewWindow -Bitmap $bitmap -TestAction {
            param($kit)
            & $kit.BeginDraw 'rect' ([System.Windows.Point]::new(4,5))
            & $kit.UpdateDraw ([System.Windows.Point]::new(30,28))
            Should-BeTrue ($null -ne $kit.Context.Draft)
            $observed.Before = $kit.Context.AnnotationDraftClearCount
            $observed.Context = $kit.Context
            $kit.Win.Close()
            $observed.After = $kit.Context.AnnotationDraftClearCount
        }.GetNewClosure()
        Should-Be $result 'UserCancelled'
        Should-Be $observed.After ($observed.Before + 1)
        Should-Be $observed.Context.Draft $null
        Should-Be $observed.Context.Interaction $null
        Should-BeFalse $observed.Context.EditorState.Drawing
    }
}

# Popup/ContextMenu tests need a fresh top-level Preview. Native WPF popups own
# separate HWND, focus, and dispatcher state that is not fully reset while a
# long-lived Preview fixture remains open.
function Wait-SnipTestDispatcherCondition {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [scriptblock]$Condition,
        [Parameter(Mandatory)] [string]$Description,
        [int]$TimeoutMilliseconds = 2000,
        [System.Windows.Threading.DispatcherPriority]$Priority =
            [System.Windows.Threading.DispatcherPriority]::Background
    )

    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke(
            [Action]{}, $Priority)
        if (& $Condition) { return }
        if ($timer.ElapsedMilliseconds -ge $TimeoutMilliseconds) {
            throw "Timed out waiting for $Description after $TimeoutMilliseconds ms"
        }
    }
}

function New-SnipPreviewTestDrivers {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Kit)

    $raiseClick = {
        param([System.Windows.Controls.Primitives.ButtonBase]$Button)
        $Button.RaiseEvent([System.Windows.RoutedEventArgs]::new(
            [System.Windows.Controls.Primitives.ButtonBase]::ClickEvent))
    }.GetNewClosure()
    $raiseMenuClick = {
        param([System.Windows.Controls.MenuItem]$Item)
        $Item.RaiseEvent([System.Windows.RoutedEventArgs]::new(
            [System.Windows.Controls.MenuItem]::ClickEvent))
    }.GetNewClosure()
    $raiseCanvasDown = {
        param([System.Windows.Point]$Point)
        $Kit.HighlightLayer.RaiseEvent((New-RoutedMouseLeftEvent `
            -Target $Kit.HighlightLayer -Position $Point `
            -RoutedEvent ([System.Windows.UIElement]::MouseLeftButtonDownEvent)))
    }.GetNewClosure()
    $raiseCanvasMove = {
        param([System.Windows.Point]$Point)
        $Kit.HighlightLayer.RaiseEvent((New-RoutedMouseMoveEvent `
            -Target $Kit.HighlightLayer -Position $Point))
    }.GetNewClosure()
    $raiseCanvasUp = {
        param([System.Windows.Point]$Point)
        $Kit.HighlightLayer.RaiseEvent((New-RoutedMouseLeftEvent `
            -Target $Kit.HighlightLayer -Position $Point `
            -RoutedEvent ([System.Windows.UIElement]::MouseLeftButtonUpEvent)))
    }.GetNewClosure()
    $raiseCanvasClick = {
        param([System.Windows.Point]$Point)
        & $raiseCanvasDown $Point
        & $raiseCanvasUp $Point
    }.GetNewClosure()
    $raiseCanvasDrag = {
        param(
            [System.Windows.Point]$Start,
            [System.Windows.Point[]]$Moves,
            [System.Windows.Point]$End
        )
        & $raiseCanvasDown $Start
        foreach ($point in @($Moves)) { & $raiseCanvasMove $point }
        & $raiseCanvasUp $End
    }.GetNewClosure()
    $raiseCanvasKey = {
        param([System.Windows.Input.Key]$Key)
        $Kit.HighlightLayer.Focus() | Out-Null
        $eventArgs = New-RoutedKeyEvent -Target $Kit.HighlightLayer -Key $Key
        $Kit.HighlightLayer.RaiseEvent($eventArgs)
        $eventArgs
    }.GetNewClosure()
    $raiseControlKey = {
        param(
            [System.Windows.IInputElement]$Target,
            [System.Windows.Input.Key]$Key
        )
        $preview = New-RoutedKeyEvent -Target $Target -Key $Key
        $Target.RaiseEvent($preview)
        if ($preview.Handled) { return $preview }
        $bubble = New-RoutedKeyEvent -Target $Target -Key $Key `
            -RoutedEvent ([System.Windows.Input.Keyboard]::KeyDownEvent)
        $Target.RaiseEvent($bubble)
        $bubble
    }.GetNewClosure()
    $invokeAutomation = {
        param([System.Windows.UIElement]$Element)
        $peer = if ($Element -is [System.Windows.Controls.MenuItem]) {
            [System.Windows.Automation.Peers.MenuItemAutomationPeer]::new($Element)
        } else {
            [System.Windows.Automation.Peers.ButtonAutomationPeer]::new($Element)
        }
        $provider = $peer.GetPattern(
            [System.Windows.Automation.Peers.PatternInterface]::Invoke)
        if ($provider -isnot [System.Windows.Automation.Provider.IInvokeProvider]) {
            throw "$($Element.GetType().Name) does not expose InvokeProvider"
        }
        ([System.Windows.Automation.Provider.IInvokeProvider]$provider).Invoke()
    }.GetNewClosure()
    $expandMenuItem = {
        param([System.Windows.Controls.MenuItem]$Item)
        $peer = [System.Windows.Automation.Peers.MenuItemAutomationPeer]::new($Item)
        $provider = $peer.GetPattern(
            [System.Windows.Automation.Peers.PatternInterface]::ExpandCollapse)
        if ($provider -isnot [System.Windows.Automation.Provider.IExpandCollapseProvider]) {
            throw 'MenuItem does not expose ExpandCollapseProvider'
        }
        ([System.Windows.Automation.Provider.IExpandCollapseProvider]$provider).Expand()
    }.GetNewClosure()
    $activateTool = {
        param([string]$Tool)
        switch ($Tool) {
            'RectangleEllipse' {
                & $raiseClick $Kit.SplitControls.RectangleEllipse.PrimaryButton
            }
            'ArrowLine' {
                & $raiseClick $Kit.SplitControls.ArrowLine.PrimaryButton
            }
            default {
                $control = $Kit.Context.ToolControls[$Tool]
                if ($control -is [System.Windows.Controls.Primitives.ToggleButton]) {
                    $peer = [System.Windows.Automation.Peers.ToggleButtonAutomationPeer]::new(
                        $control)
                    $provider = $peer.GetPattern(
                        [System.Windows.Automation.Peers.PatternInterface]::Toggle)
                    ([System.Windows.Automation.Provider.IToggleProvider]$provider).Toggle()
                } else {
                    & $raiseClick $control
                }
            }
        }
    }.GetNewClosure()
    $drawRectangle = {
        param([System.Windows.Point]$Start,[System.Windows.Point]$End)
        & $activateTool 'RectangleEllipse'
        & $raiseCanvasDrag $Start @($End) $End
    }.GetNewClosure()
    $clearCanvasContent = {
        & $Kit.SetZoom 1.0
        $Kit.Scroller.ScrollToHorizontalOffset(0)
        $Kit.Scroller.ScrollToVerticalOffset(0)
        if ($Kit.State.Annotations.Count -gt 0) {
            & $Kit.Snapshot
            $Kit.State.Annotations.Clear()
            & $Kit.SetSelectedAnnotation $null | Out-Null
            & $Kit.Render
        }
        & $activateTool 'Select'
        & $raiseCanvasClick ([System.Windows.Point]::new(1100,740))
    }.GetNewClosure()
    $invokePropertyEntry = {
        param($Entry)
        if ($Entry.Element -is [System.Windows.Controls.MenuItem]) {
            & $raiseMenuClick $Entry.Element
        } else {
            & $raiseClick $Entry.Element
        }
    }.GetNewClosure()
    # Crop aspect presets are inspector toggles: one click picks one.
    $selectAspect = {
        param([System.Windows.Controls.Primitives.ButtonBase]$Item,[string]$Description)
        & $raiseClick $Item
        if (-not $Item.IsChecked) { throw "$Description did not check its preset" }
    }.GetNewClosure()
    [pscustomobject]@{
        RaiseClick = $raiseClick
        RaiseMenuClick = $raiseMenuClick
        RaiseCanvasDown = $raiseCanvasDown
        RaiseCanvasMove = $raiseCanvasMove
        RaiseCanvasUp = $raiseCanvasUp
        RaiseCanvasClick = $raiseCanvasClick
        RaiseCanvasDrag = $raiseCanvasDrag
        RaiseCanvasKey = $raiseCanvasKey
        RaiseControlKey = $raiseControlKey
        InvokeAutomation = $invokeAutomation
        ExpandMenuItem = $expandMenuItem
        ActivateTool = $activateTool
        DrawRectangle = $drawRectangle
        ClearCanvasContent = $clearCanvasContent
        InvokePropertyEntry = $invokePropertyEntry
        SelectAspect = $selectAspect
    }
}

function Invoke-SnipFreshPreviewFixture {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [scriptblock]$TestAction)

    $bitmap = [System.Drawing.Bitmap]::new(1200,800)
    $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
    try {
        $graphics.Clear([System.Drawing.Color]::SlateBlue)
        $graphics.FillRectangle([System.Drawing.Brushes]::Orange,100,100,400,300)
        $graphics.FillRectangle([System.Drawing.Brushes]::Lime,700,500,300,200)
    } finally {
        $graphics.Dispose()
    }

    $invoked = @{ Value=$false }
    $ownershipAccepted = @{ Value=$false }
    try {
        $result = Show-PreviewWindow -Bitmap $bitmap -OnOwnershipAccepted {
            $ownershipAccepted.Value = $true
        }.GetNewClosure() -TestAction {
            param($kit)
            $invoked.Value = $true
            $drivers = New-SnipPreviewTestDrivers -Kit $kit
            & $TestAction $kit $drivers
        }.GetNewClosure()
    } finally {
        if (-not $ownershipAccepted.Value) { $bitmap.Dispose() }
    }

    Should-BeTrue $invoked.Value
    Should-BeTrue $ownershipAccepted.Value
    Should-Be $result 'UserCancelled'
}

Describe 'Floating Studio isolated popup fixtures' {
    It 'tracks and capture-closes the actual annotation right-click popup idempotently' {
        Invoke-SnipFreshPreviewFixture -TestAction {
            param($kit,$drivers)
            $hidden = $null
            # GetNewClosure() conditions cannot see $script: variables.
            $selfWindowHandles = $script:SelfWindowHandles
            try {
                $kit.State.Annotations.Clear()
                $kit.State.Annotations.Add((New-SnipAnnotation -Kind Highlight `
                    -Geometry ([pscustomobject]@{
                        Type='Bounds'; X=0; Y=0
                        Width=$kit.Bitmap.Width; Height=$kit.Bitmap.Height
                    }) -Color Yellow -StrokeWidth 4 -Opacity 0.45 `
                    -Properties ([ordered]@{}) -Z 0)) | Out-Null
                & $kit.Render
                $rightClick = New-RoutedMouseRightClick -Target $kit.HighlightLayer `
                    -Position ([System.Windows.Point]::new(40,40))
                $kit.HighlightLayer.RaiseEvent($rightClick)
                Wait-SnipTestDispatcherCondition -Description 'annotation right-click popup registration' `
                    -Condition {
                        if ($null -eq $kit.Context.PSObject.Properties[
                            'AnnotationMenuControl']) { return $false }
                        $control = $kit.Context.AnnotationMenuControl
                        $null -ne $control -and $control.Menu.IsOpen -and
                        $kit.Context.TransientMenus.Contains($control) -and
                        $control.State.MenuHandle -ne [IntPtr]::Zero -and
                        $selfWindowHandles.Contains($control.State.MenuHandle)
                    }.GetNewClosure()
                Should-BeTrue $rightClick.Handled
                $control = $kit.Context.AnnotationMenuControl
                $annotationHandle = $control.State.MenuHandle
                $hidden = Hide-OwnSnipITWindowsForCapture
                Wait-SnipTestDispatcherCondition -Description 'annotation popup capture cleanup' `
                    -Condition {
                        -not $control.Menu.IsOpen -and
                        -not $control.State.IsMenuWindowRegistered -and
                        -not $selfWindowHandles.Contains($annotationHandle)
                    }.GetNewClosure()
                & $kit.CommandRouter.CloseTransientMenus
                Should-BeFalse $control.Menu.IsOpen
                Should-BeFalse $control.State.IsMenuWindowRegistered
            } finally {
                if ($null -ne $hidden) {
                    Show-OwnSnipITWindowsForCapture -Handles $hidden
                }
                $kit.State.Annotations.Clear()
                & $kit.Render
            }
        }
    }

    # Width, opacity, fill, colour and the paired-tool segment are covered
    # against the live editor in 'Darkroom inspector controls'.

    It 'rebuilds the inspector without leaking menus or handlers across tools and sizes' {
        Invoke-SnipFreshPreviewFixture -TestAction {
            param($kit,$drivers)
            try {
                & $kit.SetResponsiveMode 1200 700
                & $kit.Context.ApplyPropertyPresentation 'Select'
                $baselineMenus = $kit.Context.TransientMenus.Count
                $bindingCounts = @{}
                foreach ($pass in 1..2) {
                    foreach ($case in @(
                        [pscustomobject]@{ Width=1000; Height=600; Tool='ArrowLine' },
                        [pscustomobject]@{ Width=1180; Height=760; Tool='RectangleEllipse' },
                        [pscustomobject]@{ Width=1200; Height=700; Tool='Steps' },
                        [pscustomobject]@{ Width=1000; Height=600; Tool='BlurPixelate' },
                        [pscustomobject]@{ Width=1180; Height=760; Tool='Text' },
                        [pscustomobject]@{ Width=1200; Height=700; Tool='Crop' },
                        [pscustomobject]@{ Width=1200; Height=700; Tool='Highlight' })) {
                        & $kit.SetResponsiveMode $case.Width $case.Height
                        & $kit.Context.ApplyPropertyPresentation $case.Tool
                        Should-Be $kit.Context.TransientMenus.Count $baselineMenus
                        $count = $kit.Context.PropertyBindings.Count
                        if ($pass -eq 1) {
                            $bindingCounts[$case.Tool] = $count
                        } else {
                            # A rebuild replaces the section's handlers; it never adds to them.
                            Should-Be $count $bindingCounts[$case.Tool]
                        }
                    }
                }
            } finally {
                & $kit.SetResponsiveMode 1200 700
                & $kit.Context.ApplyPropertyPresentation 'Select'
            }
        }
    }

    It 'keeps Crop Aspect Reset and Apply on actual property routes at every window size' {
        Invoke-SnipFreshPreviewFixture -TestAction {
            param($kit,$drivers)
            $raiseClick = {
                param([System.Windows.Controls.Primitives.ButtonBase]$Button)
                $Button.RaiseEvent([System.Windows.RoutedEventArgs]::new(
                    [System.Windows.Controls.Primitives.ButtonBase]::ClickEvent))
            }.GetNewClosure()
            $raiseMenuClick = {
                param([System.Windows.Controls.MenuItem]$Item)
                $Item.RaiseEvent([System.Windows.RoutedEventArgs]::new(
                    [System.Windows.Controls.MenuItem]::ClickEvent))
            }.GetNewClosure()
            $raiseCanvasDrag = {
                param(
                    [System.Windows.Point]$Start,
                    [System.Windows.Point[]]$Moves,
                    [System.Windows.Point]$End
                )
                $kit.HighlightLayer.RaiseEvent((New-RoutedMouseLeftEvent `
                    -Target $kit.HighlightLayer -Position $Start `
                    -RoutedEvent ([System.Windows.UIElement]::MouseLeftButtonDownEvent)))
                foreach ($point in @($Moves)) {
                    $kit.HighlightLayer.RaiseEvent((New-RoutedMouseMoveEvent `
                        -Target $kit.HighlightLayer -Position $point))
                }
                $kit.HighlightLayer.RaiseEvent((New-RoutedMouseLeftEvent `
                    -Target $kit.HighlightLayer -Position $End `
                    -RoutedEvent ([System.Windows.UIElement]::MouseLeftButtonUpEvent)))
            }.GetNewClosure()
            $activateTool = {
                param([string]$Tool)
                $control = $kit.Context.ToolControls[$Tool]
                if ($control -is [System.Windows.Controls.Primitives.ToggleButton]) {
                    $peer = [System.Windows.Automation.Peers.ToggleButtonAutomationPeer]::new(
                        $control)
                    $provider = $peer.GetPattern(
                        [System.Windows.Automation.Peers.PatternInterface]::Toggle)
                    ([System.Windows.Automation.Provider.IToggleProvider]$provider).Toggle()
                } else {
                    & $raiseClick $control
                }
            }.GetNewClosure()
            $invokePropertyEntry = {
                param($Entry)
                if ($Entry.Element -is [System.Windows.Controls.MenuItem]) {
                    & $raiseMenuClick $Entry.Element
                } else {
                    & $raiseClick $Entry.Element
                }
            }.GetNewClosure()
            try {
                foreach ($case in @(
                    [pscustomobject]@{ Width=1200; Height=700 },
                    [pscustomobject]@{ Width=900; Height=600 },
                    [pscustomobject]@{ Width=760; Height=540 })) {
                    $kit.Win.Width=$case.Width; $kit.Win.Height=$case.Height
                    $kit.Win.UpdateLayout()
                    & $activateTool 'Select'
                    Should-Be $kit.Context.ActiveTool 'Select'
                    & $activateTool 'Crop'
                    & $kit.SetResponsiveMode $case.Width $case.Height
                    Should-Be $kit.Context.ActiveTool 'Crop'
                    Should-BeTrue ($null -ne $kit.Context.PropertyControls.Aspect)
                    Should-BeTrue ($null -ne $kit.Context.PropertyControls.Reset)
                    Should-BeTrue ($null -ne $kit.Context.PropertyControls.Apply)
                    # Presets are inspector toggles, so no popup opens.
                    $menusBefore = $kit.Context.TransientMenus.Count
                    & $raiseClick $kit.Context.PropertyControls.Aspect.MenuItems.Free
                    Should-BeTrue $kit.Context.PropertyControls.Aspect.MenuItems.Free.IsChecked
                    Should-Be $kit.Context.TransientMenus.Count $menusBefore

                    & $raiseCanvasDrag ([System.Windows.Point]::new(120,100)) `
                        @([System.Windows.Point]::new(220,180)) `
                        ([System.Windows.Point]::new(320,260))
                    # Apply and Reset are always in the inspector, at every size.
                    Should-BeTrue ($kit.Context.PropertyControls.Apply.Element -is
                        [System.Windows.Controls.Button])
                    & $invokePropertyEntry $kit.Context.PropertyControls.Apply
                    Should-BeTrue ($null -ne $kit.Context.CropRectangle)
                    & $invokePropertyEntry $kit.Context.PropertyControls.Reset
                    Should-Be $kit.Context.CropRectangle $null

                    Set-SnipPropertyIsland -Context $kit.Context -Tool Crop | Out-Null
                    Should-Be $kit.Context.TransientMenus.Count $menusBefore
                }
            } finally {
                & $kit.SetResponsiveMode 1200 700
                & $kit.CommandRouter.CloseTransientMenus
            }
        }
    }

    It 'annotation popup actions resolve their stable target when list membership changes' {
        Invoke-SnipFreshPreviewFixture -TestAction {
            param($kit, $drivers)
            $raiseClick = $drivers.RaiseClick
            $raiseMenuClick = $drivers.RaiseMenuClick
            $raiseCanvasDown = $drivers.RaiseCanvasDown
            $raiseCanvasMove = $drivers.RaiseCanvasMove
            $raiseCanvasUp = $drivers.RaiseCanvasUp
            $raiseCanvasClick = $drivers.RaiseCanvasClick
            $raiseCanvasDrag = $drivers.RaiseCanvasDrag
            $raiseCanvasKey = $drivers.RaiseCanvasKey
            $raiseControlKey = $drivers.RaiseControlKey
            $invokeAutomation = $drivers.InvokeAutomation
            $activateTool = $drivers.ActivateTool
            $drawRectangle = $drivers.DrawRectangle
            $clearCanvasContent = $drivers.ClearCanvasContent
            $invokePropertyEntry = $drivers.InvokePropertyEntry

            try {
                & $clearCanvasContent
                & $kit.PickColor 'Cyan'
                Should-Be $kit.State.ActiveColor 'Cyan'
                & $drawRectangle ([System.Windows.Point]::new(40, 40)) `
                ([System.Windows.Point]::new(160, 130))
                & $drawRectangle ([System.Windows.Point]::new(300, 40)) `
                ([System.Windows.Point]::new(420, 130))
                $targetId = $kit.Context.Annotations[1].Id
                $rightClick = New-RoutedMouseRightClick -Target $kit.HighlightLayer `
                    -Position ([System.Windows.Point]::new(350, 80))
                $kit.HighlightLayer.RaiseEvent($rightClick)
                Wait-SnipTestDispatcherCondition `
                    -Description 'stable-target annotation popup opening' `
                    -Condition {
                    $null -ne $kit.Context.AnnotationMenuControl -and
                    $kit.Context.AnnotationMenuControl.Menu.IsOpen -and
                    $kit.Context.AnnotationMenuControl.State.IsMenuWindowRegistered
                }.GetNewClosure()
                Should-BeTrue $rightClick.Handled
                $capturedRedAction = @($kit.Context.AnnotationMenuControl.Menu.Items |
                        Where-Object {
                            $_ -is [System.Windows.Controls.MenuItem] -and $_.Header -eq 'Coral'
                        })[0]
                Wait-SnipTestDispatcherCondition `
                    -Description 'stable-target annotation popup item source' `
                    -Condition {
                    $null -ne [System.Windows.PresentationSource]::FromVisual(
                        $capturedRedAction)
                }.GetNewClosure()
                $annotationMenu = $kit.Context.AnnotationMenuControl
                & $kit.Context.AnnotationMenuControl.CloseOptions
                Wait-SnipTestDispatcherCondition `
                    -Description 'stable-target annotation popup closure' `
                    -Condition {
                    -not $annotationMenu.Menu.IsOpen -and
                    -not $annotationMenu.State.IsMenuWindowRegistered
                }.GetNewClosure()

                & $activateTool 'Select'
                & $raiseCanvasClick ([System.Windows.Point]::new(80, 80))
                $kit.Context.GetKeyboardModifiers = {
                    [System.Windows.Input.ModifierKeys]::None
                }
                & $raiseCanvasKey ([System.Windows.Input.Key]::Delete) | Out-Null
                Should-Be $kit.Context.Annotations.Count 1
                Should-Be $kit.Context.Annotations[0].Id $targetId
                $historyAfterShift = $kit.Context.UndoStack.Count
                & $raiseMenuClick $capturedRedAction
                Should-Be $kit.Context.Annotations.Count 1
                Should-Be $kit.Context.Annotations[0].Id $targetId
                Should-Be $kit.Context.Annotations[0].Color 'Coral'
                Should-Be $kit.Context.UndoStack.Count ($historyAfterShift + 1)
            }
            finally {
                if ($null -ne $kit.Context.AnnotationMenuControl) {
                    try { & $kit.Context.AnnotationMenuControl.CloseOptions } catch {}
                }
                & $kit.PickColor 'Yellow'
                & $clearCanvasContent
            }
        }
    }

    It 'rebuilt annotation popup trees detach the old route and attach one fresh route' {
        Invoke-SnipFreshPreviewFixture -TestAction {
            param($kit, $drivers)
            $raiseClick = $drivers.RaiseClick
            $raiseMenuClick = $drivers.RaiseMenuClick
            $raiseCanvasDown = $drivers.RaiseCanvasDown
            $raiseCanvasMove = $drivers.RaiseCanvasMove
            $raiseCanvasUp = $drivers.RaiseCanvasUp
            $raiseCanvasClick = $drivers.RaiseCanvasClick
            $raiseCanvasDrag = $drivers.RaiseCanvasDrag
            $raiseCanvasKey = $drivers.RaiseCanvasKey
            $raiseControlKey = $drivers.RaiseControlKey
            $invokeAutomation = $drivers.InvokeAutomation
            $activateTool = $drivers.ActivateTool
            $drawRectangle = $drivers.DrawRectangle
            $clearCanvasContent = $drivers.ClearCanvasContent
            $invokePropertyEntry = $drivers.InvokePropertyEntry

            $newPopupKeyEvent = {
                param(
                    [System.Windows.IInputElement]$Target,
                    [System.Windows.Input.Key]$Key
                )
                New-RoutedKeyEvent -Target $Target -Key $Key
            }.GetNewClosure()
            $assertNativePopupRoute = {
                param($Control, $Context, $KeyEventFactory)
                & $Control.OpenOptions
                $menu = $Control.Menu
                $lifecycle = $menu.Tag
                Wait-SnipTestDispatcherCondition `
                    -Description 'rebuilt native popup opening and route source' `
                    -Condition {
                    $item = @($menu.Items | Where-Object {
                            $_ -is [System.Windows.Controls.MenuItem]
                        })[0]
                    $Control.State.IsExpanded -and
                    $Control.State.IsMenuWindowRegistered -and
                    $null -ne [System.Windows.PresentationSource]::FromVisual($item)
                }.GetNewClosure()
                Should-BeTrue $lifecycle.PopupKeyRouteAttached
                Should-Be $lifecycle.PopupKeyRouteAttachCount 1
                $item = @($menu.Items | Where-Object {
                        $_ -is [System.Windows.Controls.MenuItem]
                    })[0]
                $item.Focus() | Out-Null
                $before = $Context.CommandRouter.ResolveCount
                $down = & $KeyEventFactory $item Down
                $item.RaiseEvent($down)
                Should-Be $Context.CommandRouter.ResolveCount ($before + 1)
                Should-Be $Context.CommandRouter.LastCommand 'PopupNavigation'
                Should-BeFalse $lifecycle.LastPopupRouteHandled
                & $Control.CloseOptions
                Wait-SnipTestDispatcherCondition `
                    -Description 'rebuilt native popup closure' `
                    -Condition {
                    -not $Control.State.IsExpanded -and
                    -not $Control.State.IsMenuWindowRegistered
                }.GetNewClosure()
                $lifecycle
            }.GetNewClosure()
            try {
                & $clearCanvasContent
                & $drawRectangle ([System.Windows.Point]::new(100, 100)) `
                ([System.Windows.Point]::new(220, 180))
                & $activateTool 'Select'
                & $raiseCanvasClick ([System.Windows.Point]::new(150, 140))
                $rightClick = New-RoutedMouseRightClick -Target $kit.HighlightLayer `
                    -Position ([System.Windows.Point]::new(150, 140))
                $kit.HighlightLayer.RaiseEvent($rightClick)
                Wait-SnipTestDispatcherCondition `
                    -Description 'first rebuilt annotation popup opening' `
                    -Condition {
                    $null -ne $kit.Context.AnnotationMenuControl -and
                    $kit.Context.AnnotationMenuControl.Menu.IsOpen -and
                    $kit.Context.AnnotationMenuControl.State.IsMenuWindowRegistered
                }.GetNewClosure()
                $firstAnnotation = $kit.Context.AnnotationMenuControl
                $firstAnnotationLifecycle = & $assertNativePopupRoute $firstAnnotation `
                    $kit.Context $newPopupKeyEvent

                $kit.HighlightLayer.RaiseEvent((New-RoutedMouseRightClick `
                            -Target $kit.HighlightLayer `
                            -Position ([System.Windows.Point]::new(150, 140))))
                Wait-SnipTestDispatcherCondition `
                    -Description 'second rebuilt annotation popup replacement' `
                    -Condition {
                    -not $firstAnnotationLifecycle.PopupKeyRouteAttached -and
                    $null -ne $kit.Context.AnnotationMenuControl -and
                    -not [object]::ReferenceEquals(
                        $firstAnnotation, $kit.Context.AnnotationMenuControl)
                }.GetNewClosure()
                Should-BeFalse $firstAnnotationLifecycle.PopupKeyRouteAttached
                $secondAnnotation = $kit.Context.AnnotationMenuControl
                $secondAnnotationLifecycle = & $assertNativePopupRoute $secondAnnotation `
                    $kit.Context $newPopupKeyEvent
                Should-BeFalse ([object]::ReferenceEquals(
                        $firstAnnotationLifecycle.PopupKeyRouteHandler,
                        $secondAnnotationLifecycle.PopupKeyRouteHandler))
            }
            finally {
                if ($null -ne $kit.Context.AnnotationMenuControl) {
                    try { & $kit.Context.AnnotationMenuControl.CloseOptions } catch {}
                }
                & $kit.CommandRouter.CloseTransientMenus
                & $kit.SetResponsiveMode 1200 700
                & $clearCanvasContent
            }
        }
    }

    It 'real Aspect menu applies every preset only through the Apply control' {
        Invoke-SnipFreshPreviewFixture -TestAction {
            param($kit, $drivers)
            $raiseClick = $drivers.RaiseClick
            $raiseMenuClick = $drivers.RaiseMenuClick
            $raiseCanvasDown = $drivers.RaiseCanvasDown
            $raiseCanvasMove = $drivers.RaiseCanvasMove
            $raiseCanvasUp = $drivers.RaiseCanvasUp
            $raiseCanvasClick = $drivers.RaiseCanvasClick
            $raiseCanvasDrag = $drivers.RaiseCanvasDrag
            $raiseCanvasKey = $drivers.RaiseCanvasKey
            $raiseControlKey = $drivers.RaiseControlKey
            $invokeAutomation = $drivers.InvokeAutomation
            $activateTool = $drivers.ActivateTool
            $drawRectangle = $drivers.DrawRectangle
            $clearCanvasContent = $drivers.ClearCanvasContent
            $invokePropertyEntry = $drivers.InvokePropertyEntry

            $selectAspect = $drivers.SelectAspect
            try {
                & $clearCanvasContent
                foreach ($case in @(
                        [pscustomobject]@{ Name = 'Free'; X = 100; Y = 80; Width = 400; Height = 220 },
                        [pscustomobject]@{ Name = 'Original'; X = 135; Y = 80; Width = 330; Height = 220 },
                        [pscustomobject]@{ Name = '1:1'; X = 190; Y = 80; Width = 220; Height = 220 },
                        [pscustomobject]@{ Name = '4:3'; X = 154; Y = 80; Width = 293; Height = 220 },
                        [pscustomobject]@{ Name = '16:9'; X = 105; Y = 80; Width = 391; Height = 220 })) {
                    & $activateTool 'Crop'
                    & $raiseCanvasDrag ([System.Windows.Point]::new(100, 80)) `
                    @([System.Windows.Point]::new(300, 190)) `
                    ([System.Windows.Point]::new(500, 300))
                    $committedBefore = $kit.Context.CropRectangle
                    $historyBefore = $kit.Context.UndoStack.Count

                    & $selectAspect `
                        $kit.Context.PropertyControls.Aspect.MenuItems[$case.Name] `
                        "landscape $($case.Name) Aspect popup"
                    Should-Be $kit.Context.CropRectangle $committedBefore
                    Should-Be $kit.Context.UndoStack.Count $historyBefore
                    & $invokePropertyEntry $kit.Context.PropertyControls.Apply

                    $crop = $kit.Context.CropRectangle
                    Should-BeTrue ($null -ne $crop)
                    Should-Be $kit.Context.UndoStack.Count ($historyBefore + 1)
                    Should-Be $crop.X $case.X
                    Should-Be $crop.Y $case.Y
                    Should-Be $crop.Width $case.Width
                    Should-Be $crop.Height $case.Height
                    $historyAfterApply = $kit.Context.UndoStack.Count
                    & $invokePropertyEntry $kit.Context.PropertyControls.Apply
                    Should-Be $kit.Context.UndoStack.Count $historyAfterApply
                    & $invokePropertyEntry $kit.Context.PropertyControls.Reset
                    Should-Be $kit.Context.CropRectangle $null
                    $historyAfterReset = $kit.Context.UndoStack.Count
                    & $invokePropertyEntry $kit.Context.PropertyControls.Reset
                    Should-Be $kit.Context.UndoStack.Count $historyAfterReset
                }

                foreach ($portraitCase in @(
                        [pscustomobject]@{ Name = '4:3'; X = 5; Y = 30; Width = 90; Height = 120 },
                        [pscustomobject]@{ Name = '16:9'; X = 5; Y = 10; Width = 90; Height = 160 })) {
                    & $activateTool 'Crop'
                    & $raiseCanvasDrag ([System.Windows.Point]::new(5, 10)) `
                    @([System.Windows.Point]::new(50, 90)) `
                    ([System.Windows.Point]::new(95, 170))
                    & $selectAspect `
                        $kit.Context.PropertyControls.Aspect.MenuItems[$portraitCase.Name] `
                        "portrait $($portraitCase.Name) Aspect popup"
                    & $invokePropertyEntry $kit.Context.PropertyControls.Apply
                    Should-Be $kit.Context.CropRectangle.X $portraitCase.X
                    Should-Be $kit.Context.CropRectangle.Y $portraitCase.Y
                    Should-Be $kit.Context.CropRectangle.Width $portraitCase.Width
                    Should-Be $kit.Context.CropRectangle.Height $portraitCase.Height
                    & $invokePropertyEntry $kit.Context.PropertyControls.Reset
                }
            }
            finally {
                if ($null -ne $kit.Context.CropRectangle) {
                    & $invokePropertyEntry $kit.Context.PropertyControls.Reset
                }
                & $clearCanvasContent
            }
        }
    }

    It 'a new routed crop edit clears redo and semantic snapshots copy the crop and share records' {
        Invoke-SnipFreshPreviewFixture -TestAction {
            param($kit, $drivers)
            $raiseClick = $drivers.RaiseClick
            $raiseMenuClick = $drivers.RaiseMenuClick
            $raiseCanvasDown = $drivers.RaiseCanvasDown
            $raiseCanvasMove = $drivers.RaiseCanvasMove
            $raiseCanvasUp = $drivers.RaiseCanvasUp
            $raiseCanvasClick = $drivers.RaiseCanvasClick
            $raiseCanvasDrag = $drivers.RaiseCanvasDrag
            $raiseCanvasKey = $drivers.RaiseCanvasKey
            $raiseControlKey = $drivers.RaiseControlKey
            $invokeAutomation = $drivers.InvokeAutomation
            $activateTool = $drivers.ActivateTool
            $drawRectangle = $drivers.DrawRectangle
            $clearCanvasContent = $drivers.ClearCanvasContent
            $invokePropertyEntry = $drivers.InvokePropertyEntry

            try {
                & $clearCanvasContent
                $pointRecord = New-SnipAnnotation -Kind Pen -Geometry ([pscustomobject]@{
                        Type='Points'; Points=@(
                            [pscustomobject]@{ X = 10; Y = 10 },
                            [pscustomobject]@{ X = 40; Y = 50 })
                    }) -Color Green -StrokeWidth 4 -Opacity 0.8 `
                    -Properties ([ordered]@{
                        Style  =[pscustomobject]@{ Smoothing = 0.5 }
                        Labels =[System.Collections.ArrayList]@('one', 'two')
                    }) -Z 4
                $kit.Context.Annotations.Add($pointRecord) | Out-Null
                & $kit.Render
                & $activateTool 'Crop'
                & $drivers.SelectAspect `
                    $kit.Context.PropertyControls.Aspect.MenuItems.Free `
                    'semantic snapshot Aspect popup'
                & $raiseCanvasDrag ([System.Windows.Point]::new(100, 100)) `
                @([System.Windows.Point]::new(200, 180)) `
                ([System.Windows.Point]::new(300, 260))
                & $invokePropertyEntry $kit.Context.PropertyControls.Apply
                $appliedReference = $kit.Context.CropRectangle
                & $invokePropertyEntry $kit.Context.PropertyControls.Reset
                $snapshot = $kit.Context.UndoStack.Peek()
                Should-BeTrue ($null -ne $snapshot.CropRectangle)
                Should-BeFalse ([object]::ReferenceEquals(
                        $snapshot.Annotations, $kit.Context.Annotations))
                # Committed records are immutable values: history shares them
                # and owns only its list and its copy of the crop.
                Should-BeTrue ([object]::ReferenceEquals(
                        $snapshot.Annotations[0], $kit.Context.Annotations[0]))
                Should-Be @($snapshot.Annotations[0].Geometry.Points).Count 2
                Should-Be ($snapshot.Annotations[0].Properties.Labels -join ',') 'one,two'
                Should-BeFalse ([object]::ReferenceEquals(
                        $snapshot.CropRectangle, $appliedReference))

                & $raiseClick ($kit.Win.FindName('UndoBtn'))
                Should-Be $kit.Context.RedoStack.Count 1
                Should-Be $kit.Context.ActiveTool 'Crop'
                Should-Be $kit.Context.CropRectangle.X 100
                Should-Be $kit.Context.CropRectangle.Y 100
                Should-Be $kit.Context.CropRectangle.Width 200
                Should-Be $kit.Context.CropRectangle.Height 160
                & $raiseCanvasDown ([System.Windows.Point]::new(220, 180))
                Should-Be $kit.Context.Draft.Kind 'Crop'
                Should-Be ($null -eq
                    $kit.Context.Draft.PSObject.Properties['ResizeHandle']) $true
                & $raiseCanvasMove ([System.Windows.Point]::new(320, 260))
                & $raiseCanvasUp ([System.Windows.Point]::new(420, 340))
                Should-Be $kit.Context.Draft.Candidate.X 220
                Should-Be $kit.Context.Draft.Candidate.Y 180
                Should-Be $kit.Context.Draft.Candidate.Width 200
                Should-Be $kit.Context.Draft.Candidate.Height 160
                & $invokePropertyEntry $kit.Context.PropertyControls.Apply
                Should-Be $kit.Context.RedoStack.Count 0
            }
            finally {
                if ($null -ne $kit.Context.CropRectangle) {
                    & $invokePropertyEntry $kit.Context.PropertyControls.Reset
                }
                & $clearCanvasContent
            }
        }
    }

    It 'crop overlay maps in source space under zoom and pan with constant-DIP handles' {
        Invoke-SnipFreshPreviewFixture -TestAction {
            param($kit, $drivers)
            $raiseClick = $drivers.RaiseClick
            $raiseMenuClick = $drivers.RaiseMenuClick
            $raiseCanvasDown = $drivers.RaiseCanvasDown
            $raiseCanvasMove = $drivers.RaiseCanvasMove
            $raiseCanvasUp = $drivers.RaiseCanvasUp
            $raiseCanvasClick = $drivers.RaiseCanvasClick
            $raiseCanvasDrag = $drivers.RaiseCanvasDrag
            $raiseCanvasKey = $drivers.RaiseCanvasKey
            $raiseControlKey = $drivers.RaiseControlKey
            $invokeAutomation = $drivers.InvokeAutomation
            $activateTool = $drivers.ActivateTool
            $drawRectangle = $drivers.DrawRectangle
            $clearCanvasContent = $drivers.ClearCanvasContent
            $invokePropertyEntry = $drivers.InvokePropertyEntry

            try {
                & $clearCanvasContent
                & $activateTool 'Crop'
                & $drivers.SelectAspect `
                    $kit.Context.PropertyControls.Aspect.MenuItems.Free `
                    'crop overlay Aspect popup'
                & $raiseCanvasDrag ([System.Windows.Point]::new(100, 120)) `
                @([System.Windows.Point]::new(250, 220)) `
                ([System.Windows.Point]::new(400, 320))
                & $invokePropertyEntry $kit.Context.PropertyControls.Apply
                foreach ($zoom in @(0.5, 1.0, 2.0)) {
                    & $kit.SetZoom $zoom
                    $kit.Scroller.ScrollToHorizontalOffset(80)
                    $kit.Scroller.ScrollToVerticalOffset(60)
                    $kit.Win.UpdateLayout()

                    $overlay = @($kit.InteractionLayer.Children | Where-Object {
                            $null -ne $_.Tag -and $_.Tag.Role -eq 'CropOverlay'
                        }) | Select-Object -First 1
                    Should-BeTrue ($null -ne $overlay)
                    Should-Be ([System.Windows.Controls.Canvas]::GetLeft($overlay)) 100
                    Should-Be ([System.Windows.Controls.Canvas]::GetTop($overlay)) 120
                    Should-Be $overlay.Width 300
                    Should-Be $overlay.Height 200
                    Should-Be ($overlay.Width * $zoom) (300 * $zoom) 0.01
                    # The capture is centred on the mat, so measure from the
                    # image's own viewport origin rather than the scroller's.
                    $imageOrigin = $kit.PreviewImage.TranslatePoint(
                        [System.Windows.Point]::new(0, 0), $kit.Scroller)
                    $viewportOrigin = $overlay.TranslatePoint(
                        [System.Windows.Point]::new(0, 0), $kit.Scroller)
                    Should-Be $viewportOrigin.X ($imageOrigin.X + 100 * $zoom) 1.0
                    Should-Be $viewportOrigin.Y ($imageOrigin.Y + 120 * $zoom) 1.0
                    $handles = @($kit.InteractionLayer.Children | Where-Object {
                            $null -ne $_.Tag -and $_.Tag.Role -eq 'CropHandle'
                        })
                    Should-Be $handles.Count 8
                    foreach ($handle in $handles) {
                        Should-Be ($handle.Width * $zoom) 10 0.01
                    }
                }

                & $kit.SetZoom 2.0
                Should-Be $kit.Context.Draft $null
                Should-Be $kit.Context.CropRectangle.X 100
                Should-Be $kit.Context.CropRectangle.Y 120
                Should-Be $kit.Context.CropRectangle.Width 300
                Should-Be $kit.Context.CropRectangle.Height 200
                $bottomRight = @($kit.InteractionLayer.Children | Where-Object {
                        $null -ne $_.Tag -and $_.Tag.Role -eq 'CropHandle' -and
                        $_.Tag.Handle -eq 'BottomRight'
                    })[0]
                Should-Be ([System.Windows.Controls.Canvas]::GetLeft($bottomRight)) 397.5 0.01
                Should-Be ([System.Windows.Controls.Canvas]::GetTop($bottomRight)) 317.5 0.01
                $handleCenterX = [System.Windows.Controls.Canvas]::GetLeft($bottomRight) +
                ($bottomRight.Width / 2.0)
                $handleCenterY = [System.Windows.Controls.Canvas]::GetTop($bottomRight) +
                ($bottomRight.Height / 2.0)
                $handleStart = [System.Windows.Point]::new($handleCenterX, $handleCenterY)
                Should-Be $handleStart.X 400 0.01
                Should-Be $handleStart.Y 320 0.01
                Should-Be (& $kit.GetCropHandleAt $handleStart) 'BottomRight'
                & $raiseCanvasDown $handleStart
                Should-Be $kit.Context.Draft.Anchor.X 400 0.01
                Should-Be $kit.Context.Draft.Anchor.Y 320 0.01
                Should-Be $kit.Context.Draft.ResizeHandle 'BottomRight'
                & $raiseCanvasMove ([System.Windows.Point]::new(450, 360))
                & $raiseCanvasUp ([System.Windows.Point]::new(450, 360))
                Should-Be $kit.Context.CropRectangle.Width 300
                Should-Be $kit.Context.CropRectangle.Height 200
                Should-Be $kit.Context.Draft.Candidate.Width 350
                Should-Be $kit.Context.Draft.Candidate.Height 240
                & $invokePropertyEntry $kit.Context.PropertyControls.Apply
                Should-Be $kit.Context.CropRectangle.Width 350
                Should-Be $kit.Context.CropRectangle.Height 240
            }
            finally {
                & $kit.SetZoom 1.0
                if ($null -ne $kit.Context.CropRectangle) {
                    & $invokePropertyEntry $kit.Context.PropertyControls.Reset
                }
                & $clearCanvasContent
            }
        }
    }
}

Describe 'Session-wide dispatcher crash handler' {
    It 'registers once per dispatcher no matter how many editors open' {
        $dispatcher = [System.Windows.Threading.Dispatcher]::CurrentDispatcher
        [void](Register-SnipDispatcherCrashHandler -Dispatcher $dispatcher)
        Should-BeFalse (Register-SnipDispatcherCrashHandler -Dispatcher $dispatcher)
        Should-BeFalse (Register-SnipDispatcherCrashHandler -Dispatcher $dispatcher)
        Should-BeTrue ([object]::ReferenceEquals(
            $script:SnipDispatcherCrashRegistration.Dispatcher, $dispatcher))
    }

    It 'lets a fault inside a Smart overlay frame unwind instead of swallowing it' {
        $dispatcher = [System.Windows.Threading.Dispatcher]::CurrentDispatcher
        [void](Register-SnipDispatcherCrashHandler -Dispatcher $dispatcher)
        $priorDepth = $script:SnipOverlaySessionDepth
        $priorHome = $script:AppHomeDir
        # Keep the crash report out of the real %LOCALAPPDATA%\SnipIT.
        $scratch = Join-Path ([IO.Path]::GetTempPath()) ('snipit-crash-' + [guid]::NewGuid())
        New-Item -ItemType Directory -Force -Path $scratch | Out-Null
        $escaped = $null
        $frame = [System.Windows.Threading.DispatcherFrame]::new()
        $frameState = [pscustomobject]@{ Frame = $frame }
        try {
            $script:AppHomeDir = $scratch
            $script:SnipOverlaySessionDepth = 1
            [void]$dispatcher.BeginInvoke([Action]{
                throw [InvalidOperationException]::new('overlay fault')
            })
            [void]$dispatcher.BeginInvoke(
                [System.Windows.Threading.DispatcherPriority]::Background,
                [Action]{ $frameState.Frame.Continue = $false }.GetNewClosure())
            [System.Windows.Threading.Dispatcher]::PushFrame($frame)
        } catch {
            $escaped = $_
        } finally {
            $script:SnipOverlaySessionDepth = $priorDepth
            $script:AppHomeDir = $priorHome
            $frame.Continue = $false
            Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
        }
        Should-BeTrue ($null -ne $escaped)
        Should-BeTrue ($escaped.Exception.ToString() -match 'overlay fault')
    }
}

Describe 'Foreground tracker for active-window capture' {
    It 'never remembers a window SnipIT owns or shell chrome' {
        $window = [System.Windows.Window]::new()
        $window.Left = -10000
        $window.Top = -10000
        $window.Width = 40
        $window.Height = 40
        $window.ShowActivated = $false
        $window.ShowInTaskbar = $false
        $window.Show()
        try {
            $hwnd = [System.Windows.Interop.WindowInteropHelper]::new($window).Handle
            Should-BeTrue ([SnipForegroundTracker]::IsOwnProcessWindow($hwnd))
            Should-BeFalse ([SnipForegroundTracker]::IsCandidate($hwnd))
            Should-BeFalse ([SnipForegroundTracker]::IsCandidate([IntPtr]::Zero))
            [SnipForegroundTracker]::Reset()
            [SnipForegroundTracker]::Record($hwnd)
            Should-Be ([SnipForegroundTracker]::GetLastExternalWindow()) ([IntPtr]::Zero)
        } finally {
            $window.Close()
        }
    }
}

# ---- Build synthetic bitmap ----
$bmp = New-Object System.Drawing.Bitmap 1200, 800
$g = [System.Drawing.Graphics]::FromImage($bmp)
$g.Clear([System.Drawing.Color]::SlateBlue)
$g.FillRectangle([System.Drawing.Brushes]::Orange, 100, 100, 400, 300)
$g.FillRectangle([System.Drawing.Brushes]::Lime,   700, 500, 300, 200)
$g.Dispose()

# --- Kick off tests via -TestAction ----
# The test body runs inside Show-PreviewWindow's scope (during Loaded,
# while ShowDialog is blocking) so the event handlers can find all the
# function-local variables they reference.
$null = Show-PreviewWindow -Bitmap $bmp -TestAction {
    param($kit)

    $raiseClick = {
        param([System.Windows.Controls.Primitives.ButtonBase]$Button)
        $Button.RaiseEvent([System.Windows.RoutedEventArgs]::new(
            [System.Windows.Controls.Primitives.ButtonBase]::ClickEvent))
    }.GetNewClosure()
    $raiseMenuClick = {
        param([System.Windows.Controls.MenuItem]$Item)
        $Item.RaiseEvent([System.Windows.RoutedEventArgs]::new(
            [System.Windows.Controls.MenuItem]::ClickEvent))
    }.GetNewClosure()
    $raiseCanvasDown = {
        param([System.Windows.Point]$Point)
        $kit.HighlightLayer.RaiseEvent((New-RoutedMouseLeftEvent `
            -Target $kit.HighlightLayer -Position $Point `
            -RoutedEvent ([System.Windows.UIElement]::MouseLeftButtonDownEvent)))
    }.GetNewClosure()
    $raiseCanvasMove = {
        param([System.Windows.Point]$Point)
        $kit.HighlightLayer.RaiseEvent((New-RoutedMouseMoveEvent `
            -Target $kit.HighlightLayer -Position $Point))
    }.GetNewClosure()
    $raiseCanvasUp = {
        param([System.Windows.Point]$Point)
        $kit.HighlightLayer.RaiseEvent((New-RoutedMouseLeftEvent `
            -Target $kit.HighlightLayer -Position $Point `
            -RoutedEvent ([System.Windows.UIElement]::MouseLeftButtonUpEvent)))
    }.GetNewClosure()
    $raiseCanvasClick = {
        param([System.Windows.Point]$Point)
        & $raiseCanvasDown $Point
        & $raiseCanvasUp $Point
    }.GetNewClosure()
    $raiseCanvasDrag = {
        param(
            [System.Windows.Point]$Start,
            [System.Windows.Point[]]$Moves,
            [System.Windows.Point]$End
        )
        & $raiseCanvasDown $Start
        foreach ($point in @($Moves)) { & $raiseCanvasMove $point }
        & $raiseCanvasUp $End
    }.GetNewClosure()
    $raiseCanvasKey = {
        param([System.Windows.Input.Key]$Key)
        $kit.HighlightLayer.Focus() | Out-Null
        $eventArgs = New-RoutedKeyEvent -Target $kit.HighlightLayer -Key $Key
        $kit.HighlightLayer.RaiseEvent($eventArgs)
        $eventArgs
    }.GetNewClosure()
    $raiseControlKey = {
        param(
            [System.Windows.IInputElement]$Target,
            [System.Windows.Input.Key]$Key
        )
        $preview = New-RoutedKeyEvent -Target $Target -Key $Key
        $Target.RaiseEvent($preview)
        if ($preview.Handled) { return $preview }
        $bubble = New-RoutedKeyEvent -Target $Target -Key $Key `
            -RoutedEvent ([System.Windows.Input.Keyboard]::KeyDownEvent)
        $Target.RaiseEvent($bubble)
        $bubble
    }.GetNewClosure()
    $activateTool = {
        param([string]$Tool)
        switch ($Tool) {
            'RectangleEllipse' { & $raiseClick $kit.SplitControls.RectangleEllipse.PrimaryButton }
            'ArrowLine' { & $raiseClick $kit.SplitControls.ArrowLine.PrimaryButton }
            default {
                $control = $kit.Context.ToolControls[$Tool]
                if ($control -is [System.Windows.Controls.Primitives.ToggleButton]) {
                    $peer = [System.Windows.Automation.Peers.ToggleButtonAutomationPeer]::new(
                        $control)
                    $provider = $peer.GetPattern(
                        [System.Windows.Automation.Peers.PatternInterface]::Toggle)
                    ([System.Windows.Automation.Provider.IToggleProvider]$provider).Toggle()
                } else {
                    & $raiseClick $control
                }
            }
        }
    }.GetNewClosure()
    $drawRectangle = {
        param([System.Windows.Point]$Start,[System.Windows.Point]$End)
        & $activateTool 'RectangleEllipse'
        & $raiseCanvasDrag $Start @($End) $End
    }.GetNewClosure()
    $clearCanvasContent = {
        & $kit.SetZoom 1.0
        $kit.Scroller.ScrollToHorizontalOffset(0)
        $kit.Scroller.ScrollToVerticalOffset(0)
        if ($kit.State.Annotations.Count -gt 0) {
            & $kit.Snapshot
            $kit.State.Annotations.Clear()
            & $kit.SetSelectedAnnotation $null | Out-Null
            & $kit.Render
        }
        & $activateTool 'Select'
        & $raiseCanvasClick ([System.Windows.Point]::new(1100,740))
    }.GetNewClosure()
    $invokePropertyEntry = {
        param($Entry)
        if ($Entry.Element -is [System.Windows.Controls.MenuItem]) {
            & $raiseMenuClick $Entry.Element
        } else {
            & $raiseClick $Entry.Element
        }
    }.GetNewClosure()
    $invokeAutomation = {
        param([System.Windows.UIElement]$Element)
        $peer = if ($Element -is [System.Windows.Controls.MenuItem]) {
            [System.Windows.Automation.Peers.MenuItemAutomationPeer]::new($Element)
        } else {
            [System.Windows.Automation.Peers.ButtonAutomationPeer]::new($Element)
        }
        $provider = $peer.GetPattern(
            [System.Windows.Automation.Peers.PatternInterface]::Invoke)
        if ($provider -isnot [System.Windows.Automation.Provider.IInvokeProvider]) {
            throw "$(($Element.GetType()).Name) does not expose InvokeProvider"
        }
        ([System.Windows.Automation.Provider.IInvokeProvider]$provider).Invoke()
        [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke(
            [Action]{}, [System.Windows.Threading.DispatcherPriority]::Background)
    }.GetNewClosure()

    Describe 'Native WPF preview layout' {
        $getAncestor = {
            param(
                [System.Windows.DependencyObject]$Element,
                [type]$AncestorType
            )
            $current = $Element
            while ($null -ne $current) {
                if ($AncestorType.IsInstanceOfType($current)) { return $current }
                $current = [System.Windows.Media.VisualTreeHelper]::GetParent($current)
            }
            $null
        }.GetNewClosure()
        $getBounds = {
            param(
                [System.Windows.FrameworkElement]$Element,
                [System.Windows.FrameworkElement]$RelativeTo
            )
            $origin = $Element.TranslatePoint(
                [System.Windows.Point]::new(0,0), $RelativeTo)
            [System.Windows.Rect]::new(
                $origin.X, $origin.Y, $Element.ActualWidth, $Element.ActualHeight)
        }.GetNewClosure()
        $allTools = @('Select','Crop','Pen','Highlight','ArrowLine',
            'RectangleEllipse','Text','Steps','BlurPixelate')

        It 'uses native window chrome without a custom WindowChrome attachment' {
            Should-BeFalse ($kit.Win.WindowStyle -eq [System.Windows.WindowStyle]::None)
            Should-Be ([System.Windows.Shell.WindowChrome]::GetWindowChrome($kit.Win)) $null
            Should-Be $kit.Win.ResizeMode ([System.Windows.ResizeMode]::CanResize)
            Should-BeFalse $kit.Win.AllowsTransparency
        }

        It 'lays out a 44 px top bar, 52 px rail, 248 px inspector and 28 px status bar' {
            $kit.Win.Width = 1180
            $kit.Win.Height = 760
            $kit.Win.UpdateLayout()
            Should-Be $kit.Win.FindName('PreviewTopBar').ActualHeight 44.0
            Should-Be $kit.Win.FindName('PreviewToolRail').ActualWidth 52.0
            Should-Be $kit.Win.FindName('PreviewInspector').ActualWidth 248.0
            Should-Be $kit.Win.FindName('PreviewFooter').ActualHeight 28.0
            # One 1 px Line between regions, on the side facing the canvas.
            foreach ($case in @(
                [pscustomobject]@{ Name='PreviewTopBar'; Edge='0,0,0,1' },
                [pscustomobject]@{ Name='PreviewToolRail'; Edge='0,0,1,0' },
                [pscustomobject]@{ Name='PreviewInspector'; Edge='1,0,0,0' },
                [pscustomobject]@{ Name='PreviewFooter'; Edge='0,1,0,0' })) {
                $region = $kit.Win.FindName($case.Name)
                Should-Be ([string]$region.BorderThickness) $case.Edge
                Should-Be ([string]$region.BorderBrush) `
                    ([string]$kit.Win.TryFindResource('SnipLineBrush'))
            }
            $actionTray = $kit.Win.FindName('PreviewActionTray')
            Should-BeTrue ($actionTray -is [System.Windows.Controls.ToolBarTray])
            Should-Be $actionTray.ToolBars.Count 1
            Should-BeTrue ([object]::ReferenceEquals(
                $actionTray.ToolBars[0], $kit.Win.FindName('PreviewActionToolBar')))
            Should-BeTrue ($kit.Win.FindName('ToolRailPanel') -is
                [System.Windows.Controls.StackPanel])
            # The retired bands are gone.
            foreach ($retired in @('PreviewToolBarTray','PreviewEditorToolBar',
                    'PreviewPropertyBar','StatusIndicator','FooterDivider')) {
                Should-Be ($kit.Win.FindName($retired)) $null
            }
        }

        It 'places the actions in the top bar and the tools on the rail' {
            $actionBar = $kit.Win.FindName('PreviewActionToolBar')
            Should-Be (($actionBar.Items | ForEach-Object Name |
                Where-Object { $_ }) -join ',') `
                'PinBtn,SaveBtn,CopyBtn,CloseBtn,NewBtn,DuplicateBtn,DeleteBtn'
            Should-Be (($kit.Win.FindName('ToolRailPanel').Children | ForEach-Object Name) -join ',') `
                ('SelectToolBtn,HighlightBtn,RectangleToolBtn,ArrowToolBtn,TextBtn,' +
                 'PenToolBtn,StepsToolBtn,BlurPixelateToolBtn,ToolRailRule,CropToolBtn')
            Should-Be (($kit.Win.FindName('HistoryPanel').Children | ForEach-Object Name) -join ',') `
                'UndoBtn,RedoBtn'
            foreach ($name in @('CloseBtn','NewBtn','DuplicateBtn','DeleteBtn')) {
                Should-Be ([System.Windows.Controls.ToolBar]::GetOverflowMode(
                    $kit.Win.FindName($name))) `
                    ([System.Windows.Controls.OverflowMode]::Always)
            }
            # Rail tools are 40 x 38 plates behind a 6 px active-bar strip;
            # the label stays in the tree, collapsed, so split relabelling works.
            foreach ($name in @('SelectToolBtn','HighlightBtn','RectangleToolBtn',
                    'ArrowToolBtn','TextBtn','PenToolBtn','StepsToolBtn',
                    'BlurPixelateToolBtn','CropToolBtn')) {
                $control = $kit.Win.FindName($name)
                Should-Be $control.Width 46.0
                Should-Be $control.Height 38.0
                Should-Be $control.Content.Children[1].Visibility `
                    ([System.Windows.Visibility]::Collapsed)
                $plate = $control.Template.FindName('Plate', $control)
                Should-Be $plate.ActualWidth 40.0
            }
            foreach ($name in @('UndoBtn','RedoBtn','PinBtn')) {
                $control = $kit.Win.FindName($name)
                Should-Be $control.Width 30.0
                Should-Be $control.Height 30.0
            }
        }

        It 'shows every wired tool and keeps only routing shims out of the band' {
            foreach ($name in @(
                'CropToolBtn','PenToolBtn','StepsToolBtn','BlurPixelateToolBtn')) {
                $control = $kit.Win.FindName($name)
                Should-BeTrue ($null -ne $control)
                Should-Be $control.Visibility ([System.Windows.Visibility]::Visible)
            }
            # Line, Ellipse and Pixelate are inspector segments, not rail
            # buttons, and the paired tools carry no chevrons any more.
            foreach ($name in @('LineToolBtn','EllipseToolBtn','PixelateToolBtn',
                    'RectangleSplit','ArrowSplit','BlurSplit','RectangleEllipseOptions',
                    'ArrowLineOptions','BlurPixelateOptions','ColorToolBtn','MoreBtn')) {
                Should-Be ($kit.Win.FindName($name)) $null
            }
        }

        It 'keeps the ScrollViewer canvas, its 1 px frame and the layer order intact' {
            Should-BeTrue ($kit.Scroller -is [System.Windows.Controls.ScrollViewer])
            $frame = $kit.Win.FindName('CaptureFrame')
            Should-Be $kit.Scroller.Content $frame
            Should-Be $frame.Child $kit.ImageHost
            Should-Be ([string]$frame.BorderThickness) '1,1,1,1'
            Should-Be ([string]$frame.BorderBrush) ([string]$kit.Win.TryFindResource('SnipLineBrush'))
            Should-Be $frame.Effect $null
            Should-Be ([string]$kit.Scroller.Background) `
                ([string]$kit.Win.TryFindResource('SnipMatBrush'))
            Should-Be $kit.PreviewImage.Parent $kit.ImageHost
            Should-Be ($kit.ImageHost.Children.IndexOf($kit.PreviewImage)) 0
            Should-Be ($kit.ImageHost.Children.IndexOf($kit.Win.FindName('AnnotationLayer'))) 1
            Should-Be ($kit.ImageHost.Children.IndexOf($kit.Win.FindName('InteractionLayer'))) 2
            Should-Be ($kit.ImageHost.Children.IndexOf($kit.Win.FindName('SelectionLayer'))) 3
            Should-Be ($kit.ImageHost.Children.IndexOf($kit.HighlightLayer)) 4
        }

        It 'fits the capture inside the mat without scrollbars' {
            $kit.Win.Width = 1180
            $kit.Win.Height = 760
            $kit.Win.UpdateLayout()
            & $kit.FitToViewport
            $kit.Win.UpdateLayout()
            Should-BeTrue ($kit.Scroller.ExtentWidth -le $kit.Scroller.ViewportWidth + 0.5)
            Should-BeTrue ($kit.Scroller.ExtentHeight -le $kit.Scroller.ViewportHeight + 0.5)
            & $kit.SetZoom 3.0
            & $raiseClick $kit.Win.FindName('ActualSizeBtn')
            Should-Be $kit.LayoutScale.ScaleX 1.0
            Should-Be $kit.ZoomText.Text ('{0:P0}' -f 1.0)
            & $kit.FitToViewport
        }

        It 'uses a fixed inspector column for the tool properties' {
            $inspector = $kit.Win.FindName('PreviewInspector')
            Should-BeTrue ([object]::ReferenceEquals(
                $kit.Context.Shell.PropertyPanel.Parent, $kit.Context.Shell.PropertyIsland))
            $current = $kit.Context.Shell.PropertyPanel
            $insideInspector = $false
            while ($null -ne $current) {
                if ([object]::ReferenceEquals($current, $inspector)) { $insideInspector = $true; break }
                $current = [System.Windows.Media.VisualTreeHelper]::GetParent($current)
            }
            Should-BeTrue $insideInspector
            Should-Be $inspector.Effect $null
            Should-Be ([string]$inspector.Background) `
                ([string]$kit.Win.TryFindResource('SnipPanelBrush'))
        }

        It 'names every interactive element in the editor for assistive tech' {
            # A screen reader announces AutomationProperties.Name, falling back
            # to the content. A glyph-only button whose content is a private-use
            # codepoint therefore announces as garbage unless it is named here.
            # Every tool's inspector is checked, not just the one showing.
            $unnamed = [System.Collections.Generic.List[string]]::new()
            foreach ($tool in $allTools) {
                & $kit.SetStudioTool $tool
                $kit.Win.UpdateLayout()
                $pending = [System.Collections.Generic.Queue[System.Windows.DependencyObject]]::new()
                $pending.Enqueue($kit.StudioRoot)
                while ($pending.Count -gt 0) {
                    $node = $pending.Dequeue()
                    $element = $node -as [System.Windows.FrameworkElement]
                    # IsVisible, not Visibility: the retired compatibility controls
                    # live under a Collapsed grid but are themselves Visible.
                    if ($null -ne $element -and $element.IsVisible) {
                        $isInteractive =
                            $element -is [System.Windows.Controls.Primitives.ButtonBase] -or
                            $element -is [System.Windows.Controls.TextBox] -or
                            $element -is [System.Windows.Controls.ComboBox] -or
                            $element -is [System.Windows.Controls.Slider]
                        $isTemplatePart = $null -ne $element.TemplatedParent -and
                            $element.TemplatedParent -isnot [System.Windows.Controls.ToolBar]
                        if ($isInteractive -and -not $isTemplatePart) {
                            $name = [System.Windows.Automation.AutomationProperties]::GetName($element)
                            $describe = if ([string]::IsNullOrEmpty($element.Name)) {
                                "$tool/$($element.GetType().Name)"
                            } else { "$tool/$($element.Name)" }
                            if ([string]::IsNullOrWhiteSpace($name)) { $unnamed.Add($describe) }
                            # Every actionable control also states its shortcut or
                            # purpose on hover.
                            if ([string]::IsNullOrWhiteSpace([string]$element.ToolTip) -and
                                $element -isnot [System.Windows.Controls.Primitives.RepeatButton]) {
                                $unnamed.Add("$describe (no tooltip)")
                            }
                        }
                    }
                    $childCount = [System.Windows.Media.VisualTreeHelper]::GetChildrenCount($node)
                    for ($index = 0; $index -lt $childCount; $index++) {
                        $pending.Enqueue(
                            [System.Windows.Media.VisualTreeHelper]::GetChild($node, $index))
                    }
                }
            }
            & $kit.SetStudioTool 'Select'
            if ($unnamed.Count -gt 0) {
                throw "editor controls without an accessible name or tooltip: $(($unnamed | Select-Object -Unique) -join ', ')"
            }
        }

        It 'uses a StatusBar for status, the pointer readout and the zoom group' {
            $statusBar = $kit.Win.FindName('PreviewStatusBar')
            Should-BeTrue ($statusBar -is [System.Windows.Controls.Primitives.StatusBar])
            foreach ($elementName in @(
                'StatusText','CoordinateText',
                'ZoomOutBtn','ZoomText','ZoomInBtn','FitBtn','ActualSizeBtn')) {
                $element = $kit.Win.FindName($elementName)
                Should-BeTrue ($null -ne $element)
                Should-BeTrue ([object]::ReferenceEquals(
                    (& $getAncestor $element ([System.Windows.Controls.Primitives.StatusBar])),
                    $statusBar))
            }
            # Status reads in plain words, with no indicator dot.
            & $kit.ClearStatus
            Should-Be $kit.Win.FindName('StatusText').Text 'Ready'
            Should-Be ($kit.Win.FindName('StatusIndicator')) $null
        }

        It 'has no preview-local island style, custom shell template, or material effect' {
            Should-BeFalse $kit.Win.Resources.Contains('StudioIslandStyle')
            Should-BeFalse $kit.Win.Resources.Contains('StudioToolButtonStyle')
            Should-BeFalse $kit.Win.Resources.Contains('StudioToolToggleStyle')
            Should-Be $kit.StudioRoot.Effect $null
            Should-Be $kit.StudioRoot.Clip $null
            foreach ($name in @(
                'PropertyIsland','ViewportIsland','StatusIsland','PreviewTopBar',
                'PreviewToolRail','PreviewInspector','PreviewFooter')) {
                $element = $kit.Win.FindName($name)
                Should-BeTrue ($null -ne $element)
                Should-Be $element.Effect $null
            }
        }

        It 'lays out every region at the 1000 by 600 minimum with nothing clipped' {
            Should-Be $kit.Win.MinWidth 1000
            Should-Be $kit.Win.MinHeight 600
            $kit.Win.Width = 1000
            $kit.Win.Height = 600
            & $kit.SetResponsiveMode 1000 600 | Out-Null
            $kit.Win.UpdateLayout()
            $root = $kit.StudioRoot
            $regions = [ordered]@{
                Top = & $getBounds $kit.Win.FindName('PreviewTopBar') $root
                Rail = & $getBounds $kit.Win.FindName('PreviewToolRail') $root
                Scroller = & $getBounds $kit.Scroller $root
                Inspector = & $getBounds $kit.Win.FindName('PreviewInspector') $root
                Footer = & $getBounds $kit.Win.FindName('PreviewFooter') $root
            }
            foreach ($entry in $regions.GetEnumerator()) {
                Should-BeTrue ($entry.Value.Width -gt 0)
                Should-BeTrue ($entry.Value.Height -gt 0)
            }
            foreach ($name in @('Rail','Scroller','Inspector')) {
                Should-BeTrue ($regions.Top.Bottom -le ($regions[$name].Top + 0.5))
                Should-BeTrue ($regions[$name].Bottom -le ($regions.Footer.Top + 0.5))
            }
            Should-BeTrue ($regions.Rail.Right -le ($regions.Scroller.Left + 0.5))
            Should-BeTrue ($regions.Scroller.Right -le ($regions.Inspector.Left + 0.5))
            Should-BeTrue ($regions.Inspector.Right -le ($root.ActualWidth + 0.5))
            # A usable canvas is left between the rail and the inspector.
            Should-BeTrue ($regions.Scroller.Width -ge 600)

            # Top bar: the title block and the action band never meet, and
            # every action sits inside the window.
            $title = & $getBounds $kit.Win.FindName('TitleBlock') $root
            $actions = & $getBounds $kit.Win.FindName('PreviewActionTray') $root
            Should-BeTrue ($title.Right -le ($actions.Left + 0.5))
            foreach ($name in @('PinBtn','SaveBtn','CopyBtn','UndoBtn','RedoBtn')) {
                $bounds = & $getBounds $kit.Win.FindName($name) $root
                Should-BeTrue ($bounds.Left -ge 0)
                Should-BeTrue ($bounds.Right -le ($root.ActualWidth + 0.5))
                Should-BeTrue ($bounds.Top -ge ($regions.Top.Top - 0.5))
                Should-BeTrue ($bounds.Bottom -le ($regions.Top.Bottom + 0.5))
            }
            # The Copy label and its shortcut are fully drawn.
            $copyContent = $kit.Win.FindName('CopyBtn').Content
            Should-BeTrue ($copyContent.ActualWidth -le
                ($kit.Win.FindName('CopyBtn').ActualWidth + 0.5))

            # The rail holds every tool without overflow.
            $crop = & $getBounds $kit.Win.FindName('CropToolBtn') $root
            Should-BeTrue ($crop.Bottom -le ($regions.Rail.Bottom + 0.5))

            # Every tool's section fits the inspector: nothing past its right
            # edge, nothing below the fold.
            $inspectorScroller = $kit.Win.FindName('InspectorScroller')
            foreach ($tool in $allTools) {
                & $kit.SetStudioTool $tool
                $kit.Win.UpdateLayout()
                Should-BeTrue ($inspectorScroller.ExtentHeight -le
                    ($inspectorScroller.ViewportHeight + 0.5))
                foreach ($child in @($kit.Context.Shell.PropertyPanel.Children)) {
                    $bounds = & $getBounds $child $root
                    if ($bounds.Right -gt ($regions.Inspector.Right - 11.5)) {
                        throw "$tool inspector row $($child.GetType().Name) runs to $($bounds.Right)"
                    }
                }
            }
            & $kit.SetStudioTool 'Select'

            # Nothing in the status bar is clipped under a long status line.
            & $kit.SetStatus 'Saved to C:\Users\someone\Pictures\Snips\a-long-file-name.png' 'Info'
            try {
                $kit.Win.UpdateLayout()
                $footer = $regions.Footer
                foreach ($name in @('ZoomOutBtn','ZoomInBtn','FitBtn','ActualSizeBtn')) {
                    $bounds = & $getBounds $kit.Win.FindName($name) $root
                    Should-BeTrue ($bounds.Width -gt 0)
                    Should-BeTrue ($bounds.Right -le ($footer.Right + 0.5))
                }
                $status = & $getBounds $kit.Win.FindName('StatusIsland') $root
                $zoomOut = & $getBounds $kit.Win.FindName('ZoomOutBtn') $root
                Should-BeTrue ($status.Right -le ($zoomOut.Left + 0.5))
            } finally { & $kit.ClearStatus }
            $kit.Win.Width = 1180
            $kit.Win.Height = 760
            & $kit.SetResponsiveMode 1180 760 | Out-Null
        }

        It 'keeps the top bar overflow toggle inside the window at every width' {
            $actionBar = $kit.Win.FindName('PreviewActionToolBar')
            foreach ($size in @(
                [pscustomobject]@{ Width=1000; Height=600 },
                [pscustomobject]@{ Width=1180; Height=760 })) {
                $kit.Win.Width = $size.Width
                $kit.Win.Height = $size.Height
                & $kit.SetResponsiveMode $size.Width $size.Height | Out-Null
                $kit.Win.UpdateLayout()
                $toggle = Find-VisualDescendant -Root $actionBar `
                    -Type ([System.Windows.Controls.Primitives.ToggleButton])
                Should-BeTrue ($null -ne $toggle)
                Should-Be ([System.Windows.Automation.AutomationProperties]::GetName($toggle)) `
                    'More preview actions'
                Should-BeTrue ($toggle.ActualWidth -ge 24)
                # It reads as "...", not a chevron.
                $glyph = Find-VisualDescendant -Root $toggle `
                    -Type ([System.Windows.Controls.TextBlock])
                Should-Be $glyph.Text ([string][char]0xE712)
                $toggleBounds = & $getBounds $toggle $kit.StudioRoot
                $barBounds = & $getBounds $actionBar $kit.StudioRoot
                Should-BeTrue ($toggleBounds.Right -le ($barBounds.Right + 0.5))
                Should-BeTrue ($toggleBounds.Right -le ($kit.StudioRoot.ActualWidth + 0.5))
                Should-BeTrue ($toggleBounds.Left -ge 0)
            }
        }

        It 'opens the top bar overflow as one column that names each shortcut' {
            $actionBar = $kit.Win.FindName('PreviewActionToolBar')
            $actionBar.IsOverflowOpen = $true
            try {
                $kit.Win.UpdateLayout()
                $panel = $actionBar.Template.FindName('PART_ToolBarOverflowPanel', $actionBar)
                $panel.UpdateLayout()
                $expected = [ordered]@{
                    CloseBtn='Esc'; NewBtn='Ctrl+N'; DuplicateBtn=''; DeleteBtn='Del'
                }
                $previousTop = -1.0
                $lefts = @()
                foreach ($entry in $expected.GetEnumerator()) {
                    $item = $kit.Win.FindName($entry.Key)
                    $origin = $item.TranslatePoint([System.Windows.Point]::new(0,0), $panel)
                    Should-BeTrue ($origin.Y -gt $previousTop)
                    $previousTop = $origin.Y
                    $lefts += $origin.X
                    $shortcut = $item.Content.Children[2]
                    Should-BeTrue ($shortcut -is [System.Windows.Controls.TextBlock])
                    Should-Be $shortcut.Text $entry.Value
                    if ($entry.Value) {
                        Should-Be ([System.Windows.Automation.AutomationProperties]::GetAcceleratorKey(
                            $item)) $entry.Value
                        Should-BeTrue (([string]$item.ToolTip) -like "*($($entry.Value))*")
                    }
                }
                Should-Be (@($lefts | Select-Object -Unique)).Count 1
            } finally { $actionBar.IsOverflowOpen = $false }
        }

        It 'closes only the overflow when Esc is pressed while it is open' {
            $actionBar = $kit.Win.FindName('PreviewActionToolBar')
            $closeCalls = @{ Count = 0 }
            $savedClose = $kit.CommandRouter.CloseAction
            $kit.CommandRouter.CloseAction = { $closeCalls.Count++ }.GetNewClosure()
            try {
                & $kit.SetStudioTool 'Select'
                $actionBar.IsOverflowOpen = $true
                $kit.Win.UpdateLayout()
                $eventArgs = New-RoutedKeyEvent -Target $kit.Win -Key Escape
                $kit.HandlePreviewKeyDown.Invoke($eventArgs) | Out-Null
                Should-Be $kit.CommandRouter.LastCommand 'ClosePopup'
                Should-BeTrue $eventArgs.Handled
                Should-BeFalse $actionBar.IsOverflowOpen
                Should-Be $closeCalls.Count 0
                Should-BeTrue $kit.Win.IsVisible
            } finally {
                $actionBar.IsOverflowOpen = $false
                $kit.CommandRouter.CloseAction = $savedClose
            }
        }

        It 'keeps the canvas and the inspector in place for every tool' {
            $kit.Win.Width = 1180
            $kit.Win.Height = 760
            & $kit.SetResponsiveMode 1180 760 | Out-Null
            $inspector = $kit.Win.FindName('PreviewInspector')
            $scrollerBounds = @()
            $inspectorBounds = @()
            foreach ($tool in $allTools) {
                & $kit.SetStudioTool $tool
                $kit.Win.UpdateLayout()
                $scrollerBounds += [string](& $getBounds $kit.Scroller $kit.StudioRoot)
                $inspectorBounds += [string](& $getBounds $inspector $kit.StudioRoot)
            }
            Should-Be (@($scrollerBounds | Select-Object -Unique)).Count 1
            Should-Be (@($inspectorBounds | Select-Object -Unique)).Count 1
            & $kit.SetStudioTool 'Select'
        }

        It 'heads each inspector section with the tool and the keys that reach it' {
            foreach ($case in @(
                [pscustomobject]@{ Tool='Select'; Title='Select'; Keys='V' },
                [pscustomobject]@{ Tool='Highlight'; Title='Highlight'; Keys='H' },
                [pscustomobject]@{ Tool='RectangleEllipse'; Title='Rectangle'; Keys='R, E' },
                [pscustomobject]@{ Tool='ArrowLine'; Title='Arrow'; Keys='A, L' },
                [pscustomobject]@{ Tool='Text'; Title='Text'; Keys='T' },
                [pscustomobject]@{ Tool='Pen'; Title='Pen'; Keys='P' },
                [pscustomobject]@{ Tool='Steps'; Title='Steps'; Keys='N' },
                [pscustomobject]@{ Tool='BlurPixelate'; Title='Blur'; Keys='B, X' },
                [pscustomobject]@{ Tool='Crop'; Title='Crop'; Keys='C' })) {
                & $kit.SetStudioTool $case.Tool
                $header = $kit.Context.PropertyControls.Header
                Should-BeTrue ([object]::ReferenceEquals(
                    $kit.Context.Shell.PropertyPanel.Children[0], $header.Element))
                Should-Be $header.Title.Text $case.Title
                Should-Be $header.Keys.Text $case.Keys
            }
            & $kit.SetStudioTool 'Select'
        }

        It 'shows a short empty state for Select with nothing selected' {
            & $kit.SetSelectedAnnotation $null | Out-Null
            & $kit.SetStudioTool 'Select'
            Should-Be $kit.PropertyIsland.Visibility ([System.Windows.Visibility]::Visible)
            $empty = $kit.Context.PropertyControls.EmptyState.Element
            Should-BeTrue ($empty -is [System.Windows.Controls.TextBlock])
            Should-BeTrue ($empty.Text -like 'Click an annotation*')
            Should-BeFalse $kit.Context.PropertyControls.Contains('Position')
        }

        It 'reads the pointer position in image pixels and clears it on leave' {
            $readout = $kit.Win.FindName('CoordinateText')
            $move = New-RoutedMouseMoveEvent -Target $kit.HighlightLayer `
                -Position ([System.Windows.Point]::new(12.7, 9.2))
            $kit.HighlightLayer.RaiseEvent($move)
            Should-Be $readout.Text 'x 12  y 9'
            $leave = [System.Windows.Input.MouseEventArgs]::new(
                [System.Windows.Input.Mouse]::PrimaryDevice, [Environment]::TickCount)
            $leave.RoutedEvent = [System.Windows.Input.Mouse]::MouseLeaveEvent
            $kit.HighlightLayer.RaiseEvent($leave)
            Should-Be $readout.Text ''
        }

        It 'keeps the image pixel under the cursor fixed while wheel zooming' {
            $kit.Win.Width = 1180
            $kit.Win.Height = 760
            $kit.Win.UpdateLayout()
            & $kit.SetZoom 2.0
            $kit.Scroller.UpdateLayout()
            $imagePoint = [System.Windows.Point]::new(
                $kit.Bitmap.Width * 0.6, $kit.Bitmap.Height * 0.55)
            $kit.Scroller.ScrollToHorizontalOffset(
                $kit.Bitmap.Width * 2.0 * 0.6 - $kit.Scroller.ViewportWidth / 2)
            $kit.Scroller.ScrollToVerticalOffset(
                $kit.Bitmap.Height * 2.0 * 0.55 - $kit.Scroller.ViewportHeight / 2)
            $kit.Scroller.UpdateLayout()
            $cursor = $kit.ImageHost.TranslatePoint($imagePoint, $kit.Scroller)
            foreach ($factor in @(1.25, 1.25, (1 / 1.25))) {
                & $kit.ZoomAtPoint $imagePoint $cursor $factor
                $kit.Scroller.UpdateLayout()
                $landed = $kit.ImageHost.TranslatePoint($imagePoint, $kit.Scroller)
                Should-BeTrue ([math]::Abs($landed.X - $cursor.X) -le 1.0)
                Should-BeTrue ([math]::Abs($landed.Y - $cursor.Y) -le 1.0)
            }
            # Scrollbars appear once the image runs past the viewport.
            Should-Be $kit.Scroller.HorizontalScrollBarVisibility `
                ([System.Windows.Controls.ScrollBarVisibility]::Auto)
            Should-Be $kit.Scroller.VerticalScrollBarVisibility `
                ([System.Windows.Controls.ScrollBarVisibility]::Auto)
            & $kit.FitToViewport
        }

        It 'tabs from the rail to the canvas, the inspector, then the top bar actions' {
            & $kit.SetStudioTool 'Pen'
            $kit.Win.UpdateLayout()
            $kit.Win.FindName('CropToolBtn').Focus() | Out-Null
            $order = [System.Collections.Generic.List[object]]::new()
            for ($step = 0; $step -lt 30; $step++) {
                $focused = [System.Windows.Input.Keyboard]::FocusedElement
                $order.Add($focused)
                $focused.MoveFocus([System.Windows.Input.TraversalRequest]::new(
                    [System.Windows.Input.FocusNavigationDirection]::Next)) | Out-Null
            }
            $indexOf = {
                param($Element)
                for ($i = 0; $i -lt $order.Count; $i++) {
                    if ([object]::ReferenceEquals($order[$i], $Element)) { return $i }
                }
                -1
            }.GetNewClosure()
            $canvas = & $indexOf $kit.HighlightLayer
            $swatch = & $indexOf @($kit.Context.PropertyControls.Color.Swatches.Values)[0]
            $width = & $indexOf $kit.Context.PropertyControls.Width.Element
            $pin = & $indexOf $kit.Win.FindName('PinBtn')
            $save = & $indexOf $kit.Win.FindName('SaveBtn')
            $copy = & $indexOf $kit.Win.FindName('CopyBtn')
            $more = & $indexOf (Find-VisualDescendant `
                -Root $kit.Win.FindName('PreviewActionToolBar') `
                -Type ([System.Windows.Controls.Primitives.ToggleButton]))
            foreach ($index in @($canvas,$swatch,$width,$pin,$save,$copy,$more)) {
                Should-BeTrue ($index -ge 0)
            }
            Should-BeTrue (0 -lt $canvas)
            Should-BeTrue ($canvas -lt $swatch)
            Should-BeTrue ($swatch -lt $width)
            Should-BeTrue ($width -lt $pin)
            Should-BeTrue ($pin -lt $save)
            Should-BeTrue ($save -lt $copy)
            Should-BeTrue ($copy -lt $more)
            & $kit.SetStudioTool 'Select'
        }
    }

    Describe 'Darkroom inspector controls' {
        It 'edits width, opacity and fill through the inspector and remembers them per tool' {
            & $kit.SetStudioTool 'RectangleEllipse'
            $controls = $kit.Context.PropertyControls
            $state = $kit.Context.ToolProperties.RectangleEllipse
            foreach ($name in @('Mode','StrokeColor','Width','Opacity','Fill')) {
                Should-BeTrue $controls.Contains($name)
            }
            Should-BeTrue ($controls.Width.Element -is [System.Windows.Controls.TextBox])
            Should-BeTrue ($controls.Width.Slider -is [System.Windows.Controls.Slider])
            Should-Be $controls.Width.Element.Text ('{0:0.##}' -f [double]$state.Width)
            $savedWidth = $state.Width; $savedOpacity = $state.Opacity
            try {
                # The slider drives the stored width and the field follows.
                $controls.Width.Slider.Value = 9
                Should-Be $state.Width 9.0
                Should-Be $controls.Width.Element.Text '9'
                # The field commits on Enter, clamped, and the slider follows.
                $controls.Width.Element.Text = '200'
                $controls.Width.Element.RaiseEvent((New-RoutedKeyEvent `
                    -Target $controls.Width.Element -Key Enter `
                    -RoutedEvent ([System.Windows.Input.Keyboard]::KeyDownEvent)))
                Should-Be $state.Width 48.0
                Should-Be $controls.Width.Element.Text '48'
                Should-Be $controls.Width.Slider.Value 48.0
                # Junk reverts to the stored value.
                $controls.Width.Element.Text = 'wide'
                $controls.Width.Element.RaiseEvent((New-RoutedKeyEvent `
                    -Target $controls.Width.Element -Key Enter `
                    -RoutedEvent ([System.Windows.Input.Keyboard]::KeyDownEvent)))
                Should-Be $controls.Width.Element.Text '48'
                # Opacity: a 0-100 slider with its own % field.
                Should-BeTrue ($controls.Opacity.Element -is [System.Windows.Controls.Slider])
                Should-Be $controls.Opacity.Element.Minimum 0.0
                Should-Be $controls.Opacity.Element.Maximum 100.0
                $controls.Opacity.Element.Value = 60
                Should-Be ([math]::Round($state.Opacity, 2)) 0.6
                Should-Be $controls.Opacity.Box.Text '60'
                # Fill states which way it is set and stores it.
                Should-BeTrue ($controls.Fill.Element -is [System.Windows.Controls.CheckBox])
                Should-BeFalse ([bool]$controls.Fill.Element.IsChecked)
                $controls.Fill.Element.IsChecked = $true
                & $raiseClick $controls.Fill.Element
                Should-BeTrue $state.Fill
                # Values survive a rebuild and do not leak into another tool.
                & $kit.SetStudioTool 'Pen'
                Should-BeFalse ($kit.Context.ToolProperties.Pen.Width -eq 48.0)
                & $kit.SetStudioTool 'RectangleEllipse'
                Should-Be $kit.Context.PropertyControls.Width.Element.Text '48'
                Should-Be $kit.Context.PropertyControls.Opacity.Element.Value 60.0
                Should-BeTrue ([bool]$kit.Context.PropertyControls.Fill.Element.IsChecked)
                # And they reach the next mark drawn.
                $props = & $kit.GetToolProperties 'rect'
                Should-Be $props.Width 48.0
                Should-Be ([math]::Round($props.Opacity, 2)) 0.6
                Should-BeTrue $props.Fill
            } finally {
                $state.Width = $savedWidth; $state.Opacity = $savedOpacity; $state.Fill = $false
                & $kit.SetStudioTool 'Select'
            }
        }

        It 'picks the annotation colour from an eight-swatch grid with one selected' {
            $savedColor = $kit.State.ActiveColor
            $savedPicked = $kit.State.ColorPicked
            try {
                & $kit.SetStudioTool 'Pen'
                $entry = $kit.Context.PropertyControls.Color
                Should-Be $entry.Swatches.Count 8
                Should-Be (($entry.Swatches.Keys) -join ',') `
                    ((@((Get-SnipMarkSwatches).Keys)) -join ',')
                & $raiseClick $entry.Swatches['Cyan']
                Should-Be $kit.State.ActiveColor 'Cyan'
                Should-Be $kit.Context.ActiveColor 'Cyan'
                Should-Be (@($entry.Swatches.Values | Where-Object IsChecked).Count) 1
                Should-BeTrue $entry.Swatches['Cyan'].IsChecked
                Should-Be $entry.ValueText.Text ((Get-SnipMarkSwatches)['Cyan']).ToUpperInvariant()
                # The picker updates the grid in place from any route.
                & $kit.PickColor 'Coral'
                Should-BeTrue $entry.Swatches['Coral'].IsChecked
                Should-BeFalse $entry.Swatches['Cyan'].IsChecked
                Should-Be $entry.ValueText.Text '#F2445A'
            } finally {
                & $kit.PickColor $savedColor
                # The highlighter's own default only holds until a colour is
                # picked; put that state back for the suites that follow.
                $kit.State.ColorPicked = $savedPicked
                & $kit.SetStudioTool 'Select'
            }
        }

        It 'picks the paired tool subtype from a segmented control instead of a chevron' {
            try {
                foreach ($case in @(
                    [pscustomobject]@{ Tool='RectangleEllipse'; Options='Rectangle,Ellipse'
                        Alternate='Ellipse'; Glyph=0xEA3A; Kind='Ellipse'; Default='Rectangle' },
                    [pscustomobject]@{ Tool='ArrowLine'; Options='Arrow,Line'
                        Alternate='Line'; Glyph=0xE738; Kind='Line'; Default='Arrow' },
                    [pscustomobject]@{ Tool='BlurPixelate'; Options='Blur,Pixelate'
                        Alternate='Pixelate'; Glyph=0xECA5; Kind='Pixelate'; Default='Blur' })) {
                    $split = $kit.SplitControls[$case.Tool]
                    Should-Be $split.OptionsButton $null
                    Should-Be $split.Menu $null
                    Should-Be (($split.MenuItems.Keys) -join ',') $case.Options
                    foreach ($item in @($split.MenuItems.Values)) {
                        Should-BeTrue ($item -is [System.Windows.Controls.Primitives.ToggleButton])
                    }
                    & $kit.SetStudioTool 'Select'
                    Should-Be $split.Segment.Parent $null
                    & $activateTool $case.Tool
                    # The segment is the first thing under the section header.
                    Should-BeTrue ([object]::ReferenceEquals(
                        $kit.Context.Shell.PropertyPanel.Children[1], $split.Segment))
                    Should-BeTrue $split.MenuItems[$case.Default].IsChecked
                    & $raiseClick $split.MenuItems[$case.Alternate]
                    Should-Be $split.DefaultCommand $case.Alternate
                    Should-Be $kit.Context.ActiveTool $case.Tool
                    Should-BeTrue $split.MenuItems[$case.Alternate].IsChecked
                    Should-BeFalse $split.MenuItems[$case.Default].IsChecked
                    Should-Be $split.Glyph.Text ([string][char]$case.Glyph)
                    Should-Be $kit.Context.PropertyControls.Header.Title.Text $case.Alternate
                    # The rebuilt section still carries the same segment.
                    Should-BeTrue ([object]::ReferenceEquals(
                        $kit.Context.Shell.PropertyPanel.Children[1], $split.Segment))
                    & $raiseClick $split.MenuItems[$case.Default]
                    Should-Be $split.DefaultCommand $case.Default
                }
            } finally {
                & $kit.SetStudioTool 'Select'
            }
        }

        It 'inks the chosen segment in primary text and the others in secondary' {
            # The settings window's PNG/JPEG/BMP switch is the reference: the
            # chosen option reads in SnipInkBrush, the rest in SnipInk2Brush.
            $ink = $kit.Win.TryFindResource('SnipInkBrush').Color.ToString()
            $ink2 = $kit.Win.TryFindResource('SnipInk2Brush').Color.ToString()
            Should-BeFalse ($ink -eq $ink2)
            try {
                # Twice round, so the tool segments are checked after a
                # re-parent as well as on first show.
                foreach ($tool in @('RectangleEllipse','ArrowLine','BlurPixelate','Crop',
                        'Select','RectangleEllipse','BlurPixelate','Crop')) {
                    if ($tool -eq 'Select') { & $kit.SetStudioTool 'Select'; continue }
                    & $kit.SetStudioTool $tool
                    # Loaded is queued, not raised inline; let it run.
                    [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke(
                        [Action]{}, [System.Windows.Threading.DispatcherPriority]::Background)
                    $items = if ($tool -eq 'Crop') {
                        $kit.Context.PropertyControls.Aspect.MenuItems
                    } else { $kit.SplitControls[$tool].MenuItems }
                    Should-BeTrue ($items.Count -ge 2)
                    Should-Be (@($items.Values | Where-Object IsChecked).Count) 1
                    foreach ($entry in $items.GetEnumerator()) {
                        $expected = if ($entry.Value.IsChecked) { $ink } else { $ink2 }
                        # Every TextBlock in the content -- glyph and label.
                        foreach ($part in @($entry.Value.Content.Children)) {
                            Should-Be $part.Foreground.Color.ToString() $expected
                        }
                        # Automation names survive the rebinding.
                        Should-BeFalse ([string]::IsNullOrEmpty(
                            [System.Windows.Automation.AutomationProperties]::GetName(
                                $entry.Value)))
                    }
                }
            } finally {
                & $kit.SetStudioTool 'Select'
            }
        }

        It 'draws text at the inspector size, weight and background plate' {
            $textState = $kit.Context.ToolProperties.Text
            $saved = [pscustomobject]@{
                FontSize=$textState.FontSize; Weight=$textState.Weight
                Background=$textState.Background
            }
            try {
                & $clearCanvasContent
                & $kit.SetStudioTool 'Text'
                $controls = $kit.Context.PropertyControls
                foreach ($name in @('Color','FontSize','Weight','Background')) {
                    Should-BeTrue $controls.Contains($name)
                }
                # Defaults draw as text always did: 18 px Semibold, no plate.
                Should-Be $controls.FontSize.Element.Text '18'
                Should-BeTrue $controls.Weight.MenuItems.Semibold.IsChecked
                Should-BeFalse ([bool]$controls.Background.Element.IsChecked)
                $tb = & $kit.OpenText ([System.Windows.Point]::new(40, 40))
                Should-Be $tb.FontSize 18.0
                Should-Be $tb.FontWeight ([System.Windows.FontWeights]::SemiBold)
                $tb.Text = 'plain'
                & $tb.Tag
                $plain = $kit.Context.Annotations[$kit.Context.Annotations.Count - 1]
                Should-Be $plain.Properties.FontSize 18
                Should-BeFalse (@($plain.Properties.Keys) -contains 'FontWeight')
                Should-BeFalse (@($plain.Properties.Keys) -contains 'Background')

                # Size through the field, Bold through the segment, plate on.
                & $kit.SetStudioTool 'Text'
                $controls = $kit.Context.PropertyControls
                $controls.FontSize.Element.Text = '32'
                $controls.FontSize.Element.RaiseEvent((New-RoutedKeyEvent `
                    -Target $controls.FontSize.Element -Key Enter `
                    -RoutedEvent ([System.Windows.Input.Keyboard]::KeyDownEvent)))
                Should-Be $textState.FontSize 32.0
                & $raiseClick $controls.Weight.MenuItems.Bold
                Should-Be $textState.Weight 'Bold'
                Should-BeTrue $controls.Weight.MenuItems.Bold.IsChecked
                Should-BeFalse $controls.Weight.MenuItems.Semibold.IsChecked
                $controls.Background.Element.IsChecked = $true
                & $raiseClick $controls.Background.Element
                Should-BeTrue $textState.Background

                $tb = & $kit.OpenText ([System.Windows.Point]::new(60, 200))
                Should-Be $tb.FontSize 32.0
                Should-Be $tb.FontWeight ([System.Windows.FontWeights]::Bold)
                $tb.Text = 'plated'
                & $tb.Tag
                $plated = $kit.Context.Annotations[$kit.Context.Annotations.Count - 1]
                Should-Be $plated.Properties.FontSize 32
                Should-Be $plated.Properties.FontWeight 'Bold'
                Should-BeTrue $plated.Properties.Background
                # The plate is the record's bounds, wide enough for the text.
                Should-BeTrue ($plated.Geometry.Width -gt 6 * 32 * 0.4)
                Should-BeTrue ($plated.Geometry.Height -ge 32)

                # The canvas draws a plate around a bold 32 px label...
                $visual = @($kit.AnnotationLayer.Children | Where-Object {
                    $null -ne $_.Tag -and $_.Tag.Id -eq $plated.Id })[0]
                Should-BeTrue ($visual -is [System.Windows.Controls.Border])
                Should-Be $visual.Width ([double]$plated.Geometry.Width)
                Should-Be $visual.Child.FontSize 32.0
                Should-Be $visual.Child.FontWeight ([System.Windows.FontWeights]::Bold)
                $style = Get-SnipTextStyle -Properties $plated.Properties -Color $plated.Color
                Should-Be ([string]$visual.Background) `
                    ([string]$(if ($style.Plate -eq 'White') {
                        [System.Windows.Media.Brushes]::White
                    } else { [System.Windows.Media.Brushes]::Black }))
                # ...and so does the export.
                $flat = & $kit.Flatten
                try {
                    $plateRgb = if ($style.Plate -eq 'White') { 255 } else { 0 }
                    $corner = $flat.GetPixel([int]$plated.Geometry.X + 1,
                        [int]$plated.Geometry.Y + [int]($plated.Geometry.Height / 2))
                    Should-Be ([int]$corner.R) $plateRgb
                    Should-Be ([int]$corner.G) $plateRgb
                    Should-Be ([int]$corner.B) $plateRgb
                } finally {
                    if (-not [object]::ReferenceEquals($flat, $kit.Bitmap)) { $flat.Dispose() }
                }
                # The section remembers the choice.
                & $kit.SetStudioTool 'Select'
                & $kit.SetStudioTool 'Text'
                Should-Be $kit.Context.PropertyControls.FontSize.Element.Text '32'
                Should-BeTrue $kit.Context.PropertyControls.Weight.MenuItems.Bold.IsChecked
                Should-BeTrue ([bool]$kit.Context.PropertyControls.Background.Element.IsChecked)
            } finally {
                $textState.FontSize = $saved.FontSize
                $textState.Weight = $saved.Weight
                $textState.Background = $saved.Background
                & $clearCanvasContent
                & $kit.SetStudioTool 'Select'
            }
        }

        It 'shows the next step number and the blur strength' {
            try {
                & $clearCanvasContent
                & $kit.SetStudioTool 'Steps'
                $next = $kit.Context.PropertyControls.NextNumber.Element
                Should-Be $next.Text '1'
                & $kit.PlaceStep ([System.Windows.Point]::new(100, 100)) | Out-Null
                Should-Be $next.Text '2'
                & $kit.PlaceStep ([System.Windows.Point]::new(160, 100)) | Out-Null
                Should-Be $next.Text '3'
                & $kit.Undo
                Should-Be $next.Text '2'
                Should-BeTrue ($kit.Context.PropertyControls.Size.Element -is
                    [System.Windows.Controls.TextBox])
                & $kit.SetStudioTool 'BlurPixelate'
                $strength = $kit.Context.PropertyControls.Strength
                $strength.Slider.Value = 12
                Should-Be $kit.Context.ToolProperties.BlurPixelate.Width 12.0
            } finally {
                $kit.Context.ToolProperties.BlurPixelate.Width = 3.0
                & $clearCanvasContent
                & $kit.SetStudioTool 'Select'
            }
        }

        It 'chooses a crop aspect from presets and applies or resets the crop' {
            try {
                & $kit.SetStudioTool 'Crop'
                $aspect = $kit.Context.PropertyControls.Aspect
                Should-Be (($aspect.MenuItems.Keys) -join ',') 'Free,Original,1:1,4:3,16:9'
                Should-BeTrue $aspect.MenuItems.Free.IsChecked
                & $raiseClick $aspect.MenuItems['16:9']
                Should-Be $kit.Context.ToolProperties.Crop.Preset '16:9'
                Should-Be (@($aspect.MenuItems.Values | Where-Object IsChecked).Count) 1
                Should-BeTrue $aspect.MenuItems['16:9'].IsChecked
                Should-BeTrue ($kit.Context.PropertyControls.Apply.Element -is
                    [System.Windows.Controls.Button])
                Should-BeTrue ($kit.Context.PropertyControls.Reset.Element -is
                    [System.Windows.Controls.Button])
                $applyStyle = $kit.Win.TryFindResource('AccentButtonStyle')
                if ($null -ne $applyStyle) {
                    Should-BeTrue ([object]::ReferenceEquals(
                        $kit.Context.PropertyControls.Apply.Element.Style, $applyStyle))
                }
                & $raiseClick $aspect.MenuItems.Free
                Should-Be $kit.Context.ToolProperties.Crop.Preset 'Free'
            } finally {
                & $kit.SetStudioTool 'Select'
            }
        }

        It 'shows the selected annotation position and size under Select' {
            try {
                & $clearCanvasContent
                & $drawRectangle ([System.Windows.Point]::new(120,120)) `
                    ([System.Windows.Point]::new(260,220))
                & $activateTool 'Select'
                & $kit.SetSelectedAnnotation $kit.Context.Annotations[0].Id | Out-Null
                $position = $kit.Context.PropertyControls.Position.Element
                $size = $kit.Context.PropertyControls.Size.Element
                Should-Be $position.Text '120, 120'
                Should-Be $size.Text "140 $([char]0x00D7) 100"
                Should-Be $position.Tag.Role 'PropertyEditor'
                Should-BeFalse $kit.Context.PropertyControls.Contains('EmptyState')
            } finally {
                & $kit.SetSelectedAnnotation $null | Out-Null
                & $clearCanvasContent
            }
        }
    }

    Describe 'Floating Studio preview shell' {
        It 'keeps the normal stock window and authoritative editor layer hosts' {
            Should-Be $kit.Win.WindowStyle ([System.Windows.WindowStyle]::SingleBorderWindow)
            Should-Be $kit.Win.ResizeMode ([System.Windows.ResizeMode]::CanResize)
            Should-BeFalse $kit.Win.AllowsTransparency
            Should-Be ([System.Windows.Shell.WindowChrome]::GetWindowChrome($kit.Win)) $null
            # The caption and taskbar carry the SnipIT mark, not pwsh.exe's icon.
            Should-BeTrue ([object]::ReferenceEquals($kit.Win.Icon, (Get-SnipWindowIconSource)))
            Should-BeFalse ($null -eq $kit.Win.Icon)
            Should-Be (($kit.ImageHost.Children | ForEach-Object Name) -join ',') `
                'PreviewImage,AnnotationLayer,InteractionLayer,SelectionLayer,HighlightLayer'
        }

        It 'keeps retained actions in direct native order with access keys' {
            $actionBar = $kit.Win.FindName('PreviewActionToolBar')
            Should-Be (($actionBar.Items | ForEach-Object Name |
                Where-Object { $_ }) -join ',') `
                'PinBtn,SaveBtn,CopyBtn,CloseBtn,NewBtn,DuplicateBtn,DeleteBtn'
            # Glyph + AccessText, never a bare string: a string content would render
            # the mnemonic underscore literally under AccentButtonStyle.
            foreach ($case in @(
                [pscustomobject]@{ Name='CopyBtn'; Label='_Copy and close'; Glyph=0xE8C8 },
                [pscustomobject]@{ Name='SaveBtn'; Label='_Save'; Glyph=0xE74E },
                [pscustomobject]@{ Name='PinBtn'; Label='Pin'; Glyph=0xE718 },
                [pscustomobject]@{ Name='CloseBtn'; Label='C_lose'; Glyph=0xE711 },
                [pscustomobject]@{ Name='NewBtn'; Label='_New snip'; Glyph=0xE710 },
                [pscustomobject]@{ Name='DuplicateBtn'; Label='_Duplicate'; Glyph=0xE7C4 },
                [pscustomobject]@{ Name='DeleteBtn'; Label='De_lete'; Glyph=0xE74D })) {
                $content = $kit.Win.FindName($case.Name).Content
                Should-BeTrue ($content -is [System.Windows.Controls.StackPanel])
                $glyph = $content.Children[0]
                Should-BeTrue ($glyph -is [System.Windows.Controls.TextBlock])
                Should-Be $glyph.FontFamily.Source 'Segoe Fluent Icons'
                Should-Be $glyph.Text ([string][char]$case.Glyph)
                $label = $content.Children[1]
                Should-BeTrue ($label -is [System.Windows.Controls.AccessText])
                Should-Be $label.Text $case.Label
            }
            # Pin is icon-only; Alt+P is registered on the button itself.
            Should-Be $kit.Win.FindName('PinBtn').Content.Children[1].Visibility `
                ([System.Windows.Visibility]::Collapsed)
            Should-BeTrue ([System.Windows.Input.AccessKeyManager]::IsKeyRegistered(
                [System.Windows.PresentationSource]::FromVisual($kit.Win), 'P'))
        }

        It 'gives Copy and close the accent style and its real shortcut' {
            $copy = $kit.Win.FindName('CopyBtn')
            $expected = $kit.Win.TryFindResource('AccentButtonStyle')
            if ($null -ne $expected) {
                Should-BeTrue ([object]::ReferenceEquals($copy.Style, $expected))
            }
            # The label shows the shortcut the command router really binds.
            Should-Be $copy.Content.Children[2].Text 'Ctrl+Enter'
            $intent = Resolve-SnipPresentationKeyIntent `
                -FocusedRole Canvas -Key Enter -Modifiers @('Ctrl') -EditorState @{
                    PopupOpen=$false; EditingText=$false; EditingProperty=$false
                    Draft=$null; SelectionId=$null; ActiveTool='Select'
                }
            Should-Be $intent.Command 'CopyAndClose'
        }

        It 'titles the capture with its time, output size and save state' {
            $title = $kit.Win.FindName('CaptureTitleText')
            Should-Be $title.Text ('Capture {0:HH:mm}' -f $kit.Context.CapturedAt)
            $readout = $kit.Win.FindName('DimText')
            Should-BeTrue ($readout -is [System.Windows.Controls.TextBlock])
            Should-BeFalse $readout.IsHitTestVisible
            $savedSave = $kit.Context.SaveBitmap
            try {
                & $clearCanvasContent
                $kit.Context.SavedRevision = -1
                & $kit.Context.RefreshTitleBlock
                Should-Be $readout.Text `
                    "$($kit.Bitmap.Width) $([char]0x00D7) $($kit.Bitmap.Height) px, not saved"
                $kit.Context.SaveBitmap = { param($image) 'C:\snips\test.png' }
                & $raiseClick $kit.Win.FindName('SaveBtn')
                Should-Be $readout.Text `
                    "$($kit.Bitmap.Width) $([char]0x00D7) $($kit.Bitmap.Height) px, saved"
                # Any edit after the save makes it unsaved again.
                & $drawRectangle ([System.Windows.Point]::new(40,40)) `
                    ([System.Windows.Point]::new(120,100))
                Should-BeTrue ($readout.Text -like '*, not saved')
            } finally {
                $kit.Context.SaveBitmap = $savedSave
                & $clearCanvasContent
                & $activateTool 'Select'
            }
            # The size readout lives in the title block, not a parked legacy slot.
            $legacy = $kit.Win.FindName('HiddenLegacyControls')
            Should-Be ($legacy.Children.Contains($readout)) $false
            $actionBar = $kit.Win.FindName('PreviewActionToolBar')
            Should-BeFalse ($actionBar.Items.Contains($readout))
        }

        It 'projects the approved tool order onto the rail' {
            Should-Be (($kit.Context.Shell.ToolRailPanel.Children | ForEach-Object Name) -join ',') `
                ('SelectToolBtn,HighlightBtn,RectangleToolBtn,ArrowToolBtn,TextBtn,PenToolBtn,' +
                 'StepsToolBtn,BlurPixelateToolBtn,ToolRailRule,CropToolBtn')
            foreach ($case in @(
                [pscustomobject]@{ Name='SelectToolBtn'; Label='Select'; Glyph=0xE8B3 },
                [pscustomobject]@{ Name='HighlightBtn'; Label='Highlight'; Glyph=0xE7E6 },
                [pscustomobject]@{ Name='RectangleToolBtn'; Label='Rectangle'; Glyph=0xE739 },
                [pscustomobject]@{ Name='ArrowToolBtn'; Label='Arrow'; Glyph=0xE72A },
                [pscustomobject]@{ Name='TextBtn'; Label='Text'; Glyph=0xE8D2 },
                [pscustomobject]@{ Name='PenToolBtn'; Label='Pen'; Glyph=0xE70F },
                [pscustomobject]@{ Name='StepsToolBtn'; Label='Steps'; Glyph=0xE8FD },
                [pscustomobject]@{ Name='BlurPixelateToolBtn'; Label='Blur'; Glyph=0xEB42 },
                [pscustomobject]@{ Name='CropToolBtn'; Label='Crop'; Glyph=0xE7A8 },
                [pscustomobject]@{ Name='UndoBtn'; Label='Undo'; Glyph=0xE7A7 },
                [pscustomobject]@{ Name='RedoBtn'; Label='Redo'; Glyph=0xE7A6 })) {
                $content = $kit.Win.FindName($case.Name).Content
                Should-BeTrue ($content -is [System.Windows.Controls.StackPanel])
                Should-Be $content.Children[0].Text ([string][char]$case.Glyph)
                Should-Be $content.Children[0].FontFamily.Source 'Segoe Fluent Icons'
                Should-Be $content.Children[1].Text $case.Label
            }
        }

        It 'carries each one-key shortcut in the rail corner and the tooltip' {
            Should-Be ($kit.Win.FindName('StatusHintItem')) $null
            Should-Be ($kit.Win.FindName('StatusHintText')) $null
            $kit.Win.UpdateLayout()
            foreach ($case in @(
                [pscustomobject]@{ Name='SelectToolBtn'; Key='V' },
                [pscustomobject]@{ Name='HighlightBtn'; Key='H' },
                [pscustomobject]@{ Name='RectangleToolBtn'; Key='R' },
                [pscustomobject]@{ Name='ArrowToolBtn'; Key='A' },
                [pscustomobject]@{ Name='TextBtn'; Key='T' },
                [pscustomobject]@{ Name='PenToolBtn'; Key='P' },
                [pscustomobject]@{ Name='StepsToolBtn'; Key='N' },
                [pscustomobject]@{ Name='BlurPixelateToolBtn'; Key='B' },
                [pscustomobject]@{ Name='CropToolBtn'; Key='C' })) {
                $tool = $kit.Win.FindName($case.Name)
                Should-BeTrue (([string]$tool.ToolTip) -like "*($($case.Key))*")
                Should-Be ([System.Windows.Automation.AutomationProperties]::GetAcceleratorKey(
                    $tool)) $case.Key
                $letter = $tool.Template.FindName('Shortcut', $tool)
                Should-Be $letter.Text $case.Key
                Should-BeTrue ($letter.FontSize -ge 11)
                # Bottom-right of the 40 x 38 plate.
                $plate = $tool.Template.FindName('Plate', $tool)
                $origin = $letter.TranslatePoint([System.Windows.Point]::new(0,0), $plate)
                Should-BeTrue ($origin.X -ge ($plate.ActualWidth / 2))
                Should-BeTrue (($origin.Y + $letter.ActualHeight) -le ($plate.ActualHeight + 0.5))
            }
        }

        It 'keeps New Duplicate and Delete reachable through native overflow' {
            foreach ($name in @('CloseBtn','NewBtn','DuplicateBtn','DeleteBtn')) {
                $control = $kit.Win.FindName($name)
                Should-Be ([System.Windows.Controls.ToolBar]::GetOverflowMode($control)) `
                    ([System.Windows.Controls.OverflowMode]::Always)
            }
            Should-BeTrue $kit.Win.FindName('NewBtn').IsEnabled
            Should-BeFalse $kit.Win.FindName('DuplicateBtn').IsEnabled
            Should-BeFalse $kit.Win.FindName('DeleteBtn').IsEnabled
        }

        It 'preserves retained shortcuts and routes direct tools into the editor engine' {
            Should-Be $kit.Win.FindName('CopyBtn').ToolTip 'Copy and close (Ctrl+Enter)'
            Should-Be $kit.Win.FindName('SaveBtn').ToolTip 'Save (Ctrl+S)'
            Should-Be $kit.Win.FindName('CloseBtn').ToolTip 'Close preview (Esc)'
            Should-Be $kit.Win.FindName('UndoBtn').ToolTip 'Undo (Ctrl+Z)'
            Should-Be $kit.Win.FindName('RedoBtn').ToolTip 'Redo (Ctrl+Shift+Z)'
            & $activateTool 'ArrowLine'
            Should-Be $kit.State.ActiveStudioTool 'ArrowLine'
            & $activateTool 'RectangleEllipse'
            Should-Be $kit.State.ActiveStudioTool 'RectangleEllipse'
            & $activateTool 'Select'
        }

        It 'keeps every region sized at all approved window sizes' {
            foreach ($size in @(
                [pscustomobject]@{ Width=1000; Height=600 },
                [pscustomobject]@{ Width=1180; Height=760 },
                [pscustomobject]@{ Width=1400; Height=900 })) {
                $kit.Win.Width = $size.Width
                $kit.Win.Height = $size.Height
                & $kit.SetResponsiveMode $size.Width $size.Height
                $kit.Win.UpdateLayout()
                foreach ($name in @('PreviewTopBar','PreviewToolRail','PreviewInspector',
                        'PreviewStatusBar')) {
                    Should-BeTrue ($kit.Win.FindName($name).ActualHeight -gt 0)
                }
                Should-BeTrue ($kit.Scroller.ActualHeight -gt 0)
            }
            $kit.Win.Width = 1180
            $kit.Win.Height = 760
        }

        It 'keeps Preview placement inside the selected monitor work area' {
            Should-BeTrue ($kit.Context.InitialPhysicalBounds.Width -gt 0)
            Should-BeTrue ($kit.Context.InitialPhysicalBounds.Height -gt 0)
            Should-BeTrue ($kit.Context.PlacementState.Effect.Name -eq 'ApplyPlacement')
        }

    }
    Describe 'Tool rail state' {
        $railToolNames = @('SelectToolBtn','HighlightBtn','RectangleToolBtn',
            'ArrowToolBtn','TextBtn','PenToolBtn','StepsToolBtn',
            'BlurPixelateToolBtn','CropToolBtn')
        $checkedRailTools = {
            @($railToolNames | Where-Object { $kit.Win.FindName($_).IsChecked -eq $true })
        }

        It 'gives every rail glyph its full 18 px and every history glyph 16 px' {
            $kit.Win.UpdateLayout()
            foreach ($name in @($railToolNames + @('UndoBtn','RedoBtn'))) {
                $glyph = $kit.Win.FindName($name).Content.Children[0]
                $expected = if ($name -in @('UndoBtn','RedoBtn')) { 16 } else { 18 }
                Should-Be $glyph.FontSize ([double]$expected)
                if ($glyph.ActualWidth -lt 16) { throw "$name glyph is $($glyph.ActualWidth) px wide" }
            }
        }

        It 'checks exactly the active rail tool, with the accent plate and bar on it alone' {
            $originalModifiers = $kit.Context.GetKeyboardModifiers
            try {
                & $clearCanvasContent
                & $kit.SetSelectedAnnotation $null | Out-Null
                $kit.Context.GetKeyboardModifiers = {
                    [System.Windows.Input.ModifierKeys]::None
                }
                $accentDim = [string]$kit.Win.TryFindResource('SnipAccentDimBrush')
                $accent = [string]$kit.Win.TryFindResource('SnipAccentBrush')
                # Ellipse/Line/Pixelate first so R, A and B put the default
                # shapes back before the suite moves on.
                foreach ($case in @(
                    [pscustomobject]@{ Key='E'; Button='RectangleToolBtn' },
                    [pscustomobject]@{ Key='L'; Button='ArrowToolBtn' },
                    [pscustomobject]@{ Key='X'; Button='BlurPixelateToolBtn' },
                    [pscustomobject]@{ Key='H'; Button='HighlightBtn' },
                    [pscustomobject]@{ Key='T'; Button='TextBtn' },
                    [pscustomobject]@{ Key='P'; Button='PenToolBtn' },
                    [pscustomobject]@{ Key='N'; Button='StepsToolBtn' },
                    [pscustomobject]@{ Key='C'; Button='CropToolBtn' },
                    [pscustomobject]@{ Key='R'; Button='RectangleToolBtn' },
                    [pscustomobject]@{ Key='A'; Button='ArrowToolBtn' },
                    [pscustomobject]@{ Key='B'; Button='BlurPixelateToolBtn' },
                    [pscustomobject]@{ Key='Escape'; Button='SelectToolBtn' },
                    [pscustomobject]@{ Key='P'; Button='PenToolBtn' },
                    [pscustomobject]@{ Key='V'; Button='SelectToolBtn' })) {
                    & $raiseCanvasKey ([System.Windows.Input.Key]$case.Key) | Out-Null
                    $checkedNow = (& $checkedRailTools) -join ','
                    if ($checkedNow -ne $case.Button) {
                        throw "After $($case.Key) expected <$($case.Button)> checked, got <$checkedNow>"
                    }
                    $kit.Win.UpdateLayout()
                    foreach ($name in $railToolNames) {
                        $tool = $kit.Win.FindName($name)
                        $plate = $tool.Template.FindName('Plate', $tool)
                        $bar = $tool.Template.FindName('Bar', $tool)
                        $presenter = $tool.Template.FindName('ContentPresenter', $tool)
                        if ($name -eq $case.Button) {
                            Should-Be ([string]$plate.Background) $accentDim
                            Should-Be $bar.Visibility ([System.Windows.Visibility]::Visible)
                            Should-Be ([string]$bar.Background) $accent
                            Should-Be ([string]$presenter.GetValue(
                                [System.Windows.Documents.TextElement]::ForegroundProperty)) $accent
                            # The glyph follows the presenter's state ink.
                            Should-Be ([string]$tool.Content.GetValue(
                                [System.Windows.Documents.TextElement]::ForegroundProperty)) $accent
                        } else {
                            if ($plate.Background.Color.A -ne 0) { throw "$name shows a plate after $($case.Key)" }
                            if ($bar.Visibility -eq [System.Windows.Visibility]::Visible) {
                                throw "$name shows the active bar after $($case.Key)"
                            }
                        }
                    }
                }
                Should-Be $kit.SplitControls.RectangleEllipse.DefaultCommand 'Rectangle'
                Should-Be $kit.SplitControls.ArrowLine.DefaultCommand 'Arrow'
                Should-Be $kit.SplitControls.BlurPixelate.DefaultCommand 'Blur'
                # E, L and X still pick the alternate shape, and the inspector
                # segment follows the key.
                & $raiseCanvasKey ([System.Windows.Input.Key]::E) | Out-Null
                Should-Be $kit.SplitControls.RectangleEllipse.DefaultCommand 'Ellipse'
                Should-BeTrue $kit.SplitControls.RectangleEllipse.MenuItems.Ellipse.IsChecked
                & $raiseCanvasKey ([System.Windows.Input.Key]::R) | Out-Null
                Should-BeTrue $kit.SplitControls.RectangleEllipse.MenuItems.Rectangle.IsChecked

                # Mouse paths land in the same place.
                & $raiseClick $kit.Context.ToolControls.Steps
                Should-Be ((& $checkedRailTools) -join ',') 'StepsToolBtn'
                & $raiseClick $kit.SplitControls.ArrowLine.PrimaryButton
                Should-Be ((& $checkedRailTools) -join ',') 'ArrowToolBtn'
                & $activateTool 'Crop'
                Should-Be ((& $checkedRailTools) -join ',') 'CropToolBtn'
                Should-Be $kit.Context.ActiveTool 'Crop'
                & $activateTool 'Select'
                Should-Be ((& $checkedRailTools) -join ',') 'SelectToolBtn'
                Should-Be $kit.Context.ActiveTool 'Select'
            } finally {
                $kit.Context.GetKeyboardModifiers = $originalModifiers
                & $activateTool 'Select'
            }
        }

        It 'keeps rail labels free of Alt mnemonics' {
            foreach ($name in @($railToolNames + @('UndoBtn','RedoBtn','PinBtn'))) {
                if (([string]$kit.Win.FindName($name).Content.Children[1].Text).Contains('_')) {
                    throw "$name label carries a mnemonic"
                }
            }
            Should-Be $kit.Win.FindName('SaveBtn').Content.Children[1].Text '_Save'
        }

        It 'tracks the undo stacks on Undo and Redo and drops a selection Undo removed' {
            $originalModifiers = $kit.Context.GetKeyboardModifiers
            $undoButton = $kit.Win.FindName('UndoBtn')
            $redoButton = $kit.Win.FindName('RedoBtn')
            try {
                & $clearCanvasContent
                $kit.Context.UndoStack.Clear()
                $kit.Context.RedoStack.Clear()
                & $kit.SyncPresentationCommandState | Out-Null
                Should-BeFalse $undoButton.IsEnabled
                Should-BeFalse $redoButton.IsEnabled
                # A disabled history button greys its glyph.
                $kit.Win.UpdateLayout()
                Should-Be ([string]$redoButton.Content.GetValue(
                    [System.Windows.Documents.TextElement]::ForegroundProperty)) `
                    ([string]$kit.Win.TryFindResource('SnipDisabledBrush'))

                & $drawRectangle ([System.Windows.Point]::new(120,120)) `
                    ([System.Windows.Point]::new(260,220))
                Should-Be $kit.Context.Annotations.Count 1
                Should-BeTrue $undoButton.IsEnabled
                Should-BeFalse $redoButton.IsEnabled

                & $kit.SetSelectedAnnotation $kit.Context.Annotations[0].Id | Out-Null
                Should-BeTrue $kit.Win.FindName('DuplicateBtn').IsEnabled
                Should-BeTrue $kit.Win.FindName('DeleteBtn').IsEnabled

                & $raiseClick $undoButton
                Should-Be $kit.Context.Annotations.Count 0
                Should-BeFalse $undoButton.IsEnabled
                Should-BeTrue $redoButton.IsEnabled
                Should-Be $kit.Context.SelectedAnnotationId $null
                Should-BeFalse $kit.Win.FindName('DuplicateBtn').IsEnabled
                Should-BeFalse $kit.Win.FindName('DeleteBtn').IsEnabled

                & $kit.Redo
                Should-Be $kit.Context.Annotations.Count 1
                Should-BeTrue $undoButton.IsEnabled
                Should-BeFalse $redoButton.IsEnabled

                # Ctrl+Z goes through the keyboard router, not the button.
                $kit.Context.GetKeyboardModifiers = {
                    [System.Windows.Input.ModifierKeys]::Control
                }
                & $raiseCanvasKey ([System.Windows.Input.Key]::Z) | Out-Null
                Should-Be $kit.Context.Annotations.Count 0
                Should-BeFalse $undoButton.IsEnabled
                Should-BeTrue $redoButton.IsEnabled
            } finally {
                $kit.Context.GetKeyboardModifiers = $originalModifiers
                & $clearCanvasContent
            }
        }
    }
    Describe 'Task 7 routed Select contract' {
        It 'publishes authoritative context aliases and the complete ordered layer stack' {
            Should-BeTrue ([object]::ReferenceEquals(
                $kit.Context.Annotations,$kit.State.Annotations))
            Should-BeTrue ([object]::ReferenceEquals(
                $kit.Context.UndoStack,$kit.State.UndoStack))
            Should-BeTrue ([object]::ReferenceEquals(
                $kit.Context.RedoStack,$kit.State.RedoStack))
            Should-BeTrue ([object]::ReferenceEquals(
                $kit.Context.BitmapSource,$kit.PreviewImage.Source))
            Should-BeTrue $kit.Context.BitmapSource.IsFrozen
            Should-Be (($kit.ImageHost.Children | ForEach-Object Name) -join ',') `
                'PreviewImage,AnnotationLayer,InteractionLayer,SelectionLayer,HighlightLayer'
            & $activateTool 'Crop'
            Should-Be $kit.Context.ActiveTool 'Crop'
            Should-Be $kit.State.ActiveStudioTool 'Crop'
            & $activateTool 'Select'
            Should-Be $kit.Context.ActiveTool 'Select'
            Should-Be $kit.State.ActiveStudioTool 'Select'
        }

        It 'render and zoom preserve canonical record identity while legacy normalization runs once' {
            try {
                & $clearCanvasContent
                $record = New-SnipAnnotation -Kind Rectangle -Geometry ([pscustomobject]@{
                    Type='Bounds'; X=75; Y=60; Width=125; Height=90
                }) -Color Blue -StrokeWidth 3 -Opacity 0.75 `
                    -Properties ([ordered]@{ Fill=$false }) -Z 7
                $kit.Context.Annotations.Add($record) | Out-Null
                $semanticBefore = $record | ConvertTo-Json -Depth 20 -Compress

                & $kit.Render
                Should-BeTrue ([object]::ReferenceEquals(
                    $record,$kit.Context.Annotations[0]))
                & $kit.SetZoom 1.25
                [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke(
                    [Action]{}, [System.Windows.Threading.DispatcherPriority]::Render)
                Should-BeTrue ([object]::ReferenceEquals(
                    $record,$kit.Context.Annotations[0]))
                Should-Be ($kit.Context.Annotations[0] |
                    ConvertTo-Json -Depth 20 -Compress) $semanticBefore

                $kit.Context.Annotations.Clear()
                $legacyRecord = [pscustomobject]@{
                    Type='highlight'; Color='Yellow'; X=4; Y=6; W=30; H=20
                    Text=$null; FontSize=0
                }
                $kit.Context.Annotations.Add($legacyRecord) | Out-Null
                & $kit.Render
                $normalized = $kit.Context.Annotations[0]
                Should-BeFalse ([string]::IsNullOrWhiteSpace([string]$normalized.Id))
                Should-BeFalse ([object]::ReferenceEquals($legacyRecord,$normalized))
                & $kit.Render
                Should-BeTrue ([object]::ReferenceEquals(
                    $normalized,$kit.Context.Annotations[0]))
                Should-Be $kit.Context.Annotations[0].Id $normalized.Id
            } finally {
                & $clearCanvasContent
            }
        }

        It 'actual selection and render routes honor Z ahead of conflicting list order' {
            try {
                & $clearCanvasContent
                $high = New-SnipAnnotation -Kind Rectangle -Geometry ([pscustomobject]@{
                    Type='Bounds'; X=80; Y=80; Width=140; Height=100
                }) -Color Red -StrokeWidth 3 -Opacity 1 -Properties ([ordered]@{}) -Z 9
                $low = New-SnipAnnotation -Kind Rectangle -Geometry ([pscustomobject]@{
                    Type='Bounds'; X=80; Y=80; Width=140; Height=100
                }) -Color Blue -StrokeWidth 3 -Opacity 1 -Properties ([ordered]@{}) -Z 1
                $kit.Context.Annotations.Add($high) | Out-Null
                $kit.Context.Annotations.Add($low) | Out-Null
                & $kit.Render
                $renderedIds = @($kit.AnnotationLayer.Children | ForEach-Object Tag |
                    Where-Object Role -eq 'Annotation' | ForEach-Object Id)
                Should-Be ($renderedIds -join ',') "$($low.Id),$($high.Id)"

                & $activateTool 'Select'
                & $raiseCanvasClick ([System.Windows.Point]::new(120,120))
                Should-Be $kit.Context.SelectedAnnotationId $high.Id
            } finally {
                & $clearCanvasContent
            }
        }

        It 'draws an arrow as a shortened shaft plus a filled triangular head' {
            try {
                & $clearCanvasContent
                $arrow = New-SnipAnnotation -Kind Arrow -Geometry ([pscustomobject]@{
                    Type='Line'
                    Start=[pscustomobject]@{ X=100.0; Y=100.0 }
                    End=[pscustomobject]@{ X=300.0; Y=100.0 }
                }) -Color Red -StrokeWidth 6 -Opacity 1 -Properties ([ordered]@{}) -Z 1
                $kit.Context.Annotations.Add($arrow) | Out-Null
                & $kit.Render

                $head = @($kit.AnnotationLayer.Children |
                    Where-Object { $_ -is [System.Windows.Shapes.Polygon] -and
                        $_.Tag.Role -eq 'ArrowHead' -and $_.Tag.Id -eq $arrow.Id })
                Should-Be $head.Count 1
                Should-Be $head[0].Points.Count 3
                Should-BeTrue ($null -ne $head[0].Fill)
                # length 4 x width, half-width 2 x width, minimum 10px.
                Should-Be $head[0].Points[0].X 300.0
                Should-Be $head[0].Points[1].X 276.0
                Should-Be ([math]::Abs($head[0].Points[1].Y - $head[0].Points[2].Y)) 24.0

                # The shaft stops short of the tip so the stroke never pokes through.
                $shaft = @($kit.AnnotationLayer.Children |
                    Where-Object { $_ -is [System.Windows.Shapes.Line] -and
                        $_.Tag.Id -eq $arrow.Id })
                Should-Be $shaft.Count 1
                Should-Be $shaft[0].X2 282.0
                Should-Be $shaft[0].StrokeEndLineCap `
                    ([System.Windows.Media.PenLineCap]::Round)

                # Only one visual per record carries Role='Annotation'.
                Should-Be @($kit.AnnotationLayer.Children | ForEach-Object Tag |
                    Where-Object Role -eq 'Annotation').Count 1

                # Hit-testing still finds the arrow along its shaft.
                Should-BeTrue ((& $kit.FindAt 200.0 100.0) -ge 0)

                # The exported bitmap paints the same filled head.
                $flat = & $kit.Flatten
                try {
                    $inside = $flat.GetPixel(292, 100)
                    Should-BeTrue ($inside.R -gt 200 -and $inside.G -lt 110 -and
                        $inside.B -lt 110)
                } finally {
                    if (-not [object]::ReferenceEquals($flat,$kit.Bitmap)) {
                        $flat.Dispose()
                    }
                }
            } finally {
                & $clearCanvasContent
            }
        }

        It 'gives the arrow draft the same head it commits' {
            try {
                & $clearCanvasContent
                & $activateTool 'ArrowLine'
                & $kit.BeginDraw 'arrow' ([System.Windows.Point]::new(120.0,400.0))
                & $kit.UpdateDraw ([System.Windows.Point]::new(320.0,400.0))
                $draftHeads = @($kit.InteractionLayer.Children |
                    Where-Object { $_ -is [System.Windows.Shapes.Polygon] })
                Should-Be $draftHeads.Count 1
                Should-Be $draftHeads[0].Points.Count 3
                Should-Be $draftHeads[0].Points[0].X 320.0
                & $kit.FinishDraw
                Should-Be @($kit.InteractionLayer.Children |
                    Where-Object { $_ -is [System.Windows.Shapes.Polygon] }).Count 0
            } finally {
                & $clearCanvasContent
            }
        }

        It 'WPF and flattened output share ascending Z projection without mutating sources or records' {
            $flat = $null
            try {
                & $clearCanvasContent
                $high = New-SnipAnnotation -Kind Highlight -Geometry ([pscustomobject]@{
                    Type='Bounds'; X=90; Y=90; Width=150; Height=120
                }) -Color Cyan -StrokeWidth 1.5 -Opacity 1 `
                    -Properties ([ordered]@{}) -Z 20
                $low = New-SnipAnnotation -Kind Highlight -Geometry ([pscustomobject]@{
                    Type='Bounds'; X=90; Y=90; Width=150; Height=120
                }) -Color Coral -StrokeWidth 1.5 -Opacity 1 `
                    -Properties ([ordered]@{}) -Z 2
                $kit.Context.Annotations.Add($high) | Out-Null
                $kit.Context.Annotations.Add($low) | Out-Null
                $highBefore = $high | ConvertTo-Json -Depth 20 -Compress
                $lowBefore = $low | ConvertTo-Json -Depth 20 -Compress
                $sourcePixel = $kit.Bitmap.GetPixel(150,150).ToArgb()

                & $kit.Render
                $wpfIds = @($kit.AnnotationLayer.Children | ForEach-Object Tag |
                    Where-Object Role -eq 'Annotation' | ForEach-Object Id)
                Should-Be ($wpfIds -join ',') "$($low.Id),$($high.Id)"

                $flat = & $kit.Flatten
                Should-BeFalse ([object]::ReferenceEquals($flat,$kit.Bitmap))
                $flattenedPixel = $flat.GetPixel(150,150)
                Should-Be $flattenedPixel.ToArgb() `
                    ([System.Drawing.Color]::FromArgb(255,0x4F,0xD1,0xE8).ToArgb())
                Should-Be $kit.Bitmap.GetPixel(150,150).ToArgb() $sourcePixel
                Should-BeTrue ([object]::ReferenceEquals(
                    $high,$kit.Context.Annotations[0]))
                Should-BeTrue ([object]::ReferenceEquals(
                    $low,$kit.Context.Annotations[1]))
                Should-Be ($high | ConvertTo-Json -Depth 20 -Compress) $highBefore
                Should-Be ($low | ConvertTo-Json -Depth 20 -Compress) $lowBefore
            } finally {
                if ($null -ne $flat -and
                    -not [object]::ReferenceEquals($flat,$kit.Bitmap)) {
                    $flat.Dispose()
                    $disposed = $false
                    try { $flat.GetPixel(0,0) | Out-Null } catch { $disposed = $true }
                    Should-BeTrue $disposed
                }
                & $clearCanvasContent
            }
        }

        It 'native overflow Duplicate creates one selected top copy and preserves undo redo identity' {
            try {
                & $clearCanvasContent
                $kit.Win.Width=1240; $kit.Win.Height=760
                [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke(
                    [Action]{}, [System.Windows.Threading.DispatcherPriority]::Render)
                & $kit.SetResponsiveMode 1240 760
                & $drawRectangle ([System.Windows.Point]::new(100,100)) `
                    ([System.Windows.Point]::new(220,180))
                & $activateTool 'Select'
                & $raiseCanvasClick ([System.Windows.Point]::new(150,140))
                $source = @($kit.Context.Annotations)[0]
                $sourceBefore = $source | ConvertTo-Json -Depth 20 -Compress
                $kit.Context.RedoStack.Push((New-SnipEditorSnapshot `
                    -Annotations $kit.Context.Annotations `
                    -CropRectangle $kit.Context.CropRectangle))
                $historyBefore = $kit.Context.UndoStack.Count

                $duplicateButton = $kit.Win.FindName('DuplicateBtn')
                Should-BeTrue ($duplicateButton -is [System.Windows.Controls.Button])
                & $invokeAutomation $duplicateButton

                Should-Be $kit.Context.Annotations.Count 2
                Should-Be $kit.Context.UndoStack.Count ($historyBefore + 1)
                Should-Be $kit.Context.RedoStack.Count 0
                Should-BeTrue ([object]::ReferenceEquals(
                    $source,$kit.Context.Annotations[0]))
                Should-Be ($source | ConvertTo-Json -Depth 20 -Compress) $sourceBefore
                $duplicate = $kit.Context.Annotations[1]
                Should-BeFalse ($duplicate.Id -eq $source.Id)
                Should-Be $kit.Context.SelectedAnnotationId $duplicate.Id
                Should-Be $duplicate.Kind $source.Kind
                Should-Be $duplicate.Color $source.Color
                Should-Be $duplicate.StrokeWidth $source.StrokeWidth
                Should-Be $duplicate.Opacity $source.Opacity
                Should-Be ($duplicate.Properties | ConvertTo-Json -Depth 20 -Compress) `
                    ($source.Properties | ConvertTo-Json -Depth 20 -Compress)
                $expected = Move-SnipAnnotation -Annotation $source `
                    -DeltaX 12 -DeltaY 12 -SourceWidth $kit.Bitmap.Width `
                    -SourceHeight $kit.Bitmap.Height
                Should-Be ($duplicate.Geometry | ConvertTo-Json -Depth 20 -Compress) `
                    ($expected.Geometry | ConvertTo-Json -Depth 20 -Compress)
                Should-Be $duplicate.Z ([double]$source.Z + 1.0)
                $renderedIds = @($kit.AnnotationLayer.Children | ForEach-Object Tag |
                    Where-Object Role -eq 'Annotation' | ForEach-Object Id)
                Should-Be $renderedIds[-1] $duplicate.Id

                $duplicateId = $duplicate.Id
                & $raiseClick ($kit.Win.FindName('UndoBtn'))
                Should-Be (@($kit.Context.Annotations | Where-Object Id -eq $duplicateId)).Count 0
                Should-Be (@($kit.Context.Annotations | Where-Object Id -eq $source.Id)).Count 1
                & $raiseClick ($kit.Win.FindName('RedoBtn'))
                Should-Be (@($kit.Context.Annotations | Where-Object Id -eq $duplicateId)).Count 1
                Should-Be (@($kit.Context.Annotations | Where-Object Id -eq $source.Id)).Count 1
            } finally {
                $kit.Win.Width=1180; $kit.Win.Height=760
                & $kit.SetResponsiveMode 1200 700
                & $clearCanvasContent
            }
        }


        It 'actual canvas click selects the topmost overlapping record and empty click clears without history' {
            try {
                & $clearCanvasContent
                & $kit.SetZoom 1.0
                & $drawRectangle ([System.Windows.Point]::new(40,40)) `
                    ([System.Windows.Point]::new(180,150))
                & $drawRectangle ([System.Windows.Point]::new(70,70)) `
                    ([System.Windows.Point]::new(210,175))
                Should-Be $kit.State.Annotations.Count 2

                & $activateTool 'Select'
                $historyBeforeSelection = $kit.State.UndoStack.Count
                & $raiseCanvasClick ([System.Windows.Point]::new(100,100))

                $expectedTopId = $kit.State.Annotations[1].Id
                Should-Be $kit.Context.SelectedAnnotationId $expectedTopId
                Should-Be $kit.State.SelectionId $expectedTopId
                Should-Be $kit.State.UndoStack.Count $historyBeforeSelection
                Should-Be $kit.PropertyIsland.Visibility ([System.Windows.Visibility]::Visible)

                & $raiseCanvasClick ([System.Windows.Point]::new(500,400))
                Should-Be $kit.Context.SelectedAnnotationId $null
                Should-Be $kit.State.SelectionId $null
                Should-Be $kit.State.UndoStack.Count $historyBeforeSelection
            } finally {
                & $clearCanvasContent
            }
        }

        It 'mint selection handles render above content at a constant DIP size across zoom' {
            try {
                & $clearCanvasContent
                & $drawRectangle ([System.Windows.Point]::new(100,100)) `
                    ([System.Windows.Point]::new(220,180))
                & $activateTool 'Select'
                & $raiseCanvasClick ([System.Windows.Point]::new(150,140))

                Should-BeTrue ($kit.AnnotationLayer -is [System.Windows.Controls.Canvas])
                Should-BeTrue ($kit.InteractionLayer -is [System.Windows.Controls.Canvas])
                Should-BeTrue ($kit.SelectionLayer -is [System.Windows.Controls.Canvas])
                Should-BeTrue ($kit.ImageHost.Children.IndexOf($kit.SelectionLayer) -gt
                    $kit.ImageHost.Children.IndexOf($kit.AnnotationLayer))
                Should-BeTrue $kit.HighlightLayer.Focusable

                # Selection chrome takes the Windows accent off the stock Fluent
                # key rather than a brush this repo owns.
                $accent = $kit.Win.TryFindResource('AccentFillColorDefaultBrush')
                foreach ($zoom in @(0.5,1.0,2.0)) {
                    & $kit.SetZoom $zoom
                    $handles = @($kit.SelectionLayer.Children | Where-Object {
                        $null -ne $_.Tag -and $_.Tag.Role -eq 'SelectionHandle'
                    })
                    Should-Be $handles.Count 8
                    foreach ($handle in $handles) {
                        Should-Be ($handle.Width * $zoom) 10 0.01
                        Should-Be ($handle.Height * $zoom) 10 0.01
                        if ($null -ne $accent) {
                            Should-Be $handle.Fill.Color.ToString() $accent.Color.ToString()
                        }
                    }
                    $outline = @($kit.SelectionLayer.Children | Where-Object {
                        $null -ne $_.Tag -and $_.Tag.Role -eq 'SelectionOutline'
                    }) | Select-Object -First 1
                    Should-BeTrue ($null -ne $outline)
                    Should-Be ($outline.StrokeThickness * $zoom) 2 0.01
                    if ($null -ne $accent) {
                        Should-Be $outline.Stroke.Color.ToString() $accent.Color.ToString()
                    }
                }
            } finally {
                & $kit.SetZoom 1.0
                & $clearCanvasContent
            }
        }

        It 'routed move commits exactly one semantic history entry on release' {
            try {
                & $clearCanvasContent
                & $drawRectangle ([System.Windows.Point]::new(100,100)) `
                    ([System.Windows.Point]::new(220,180))
                & $activateTool 'Select'
                & $raiseCanvasClick ([System.Windows.Point]::new(150,140))
                $selectedId = $kit.Context.SelectedAnnotationId
                $original = @($kit.Context.Annotations | Where-Object Id -eq $selectedId)[0]
                $originalX = $original.Geometry.X
                $originalY = $original.Geometry.Y
                $historyBefore = $kit.Context.UndoStack.Count

                & $raiseCanvasDown ([System.Windows.Point]::new(150,140))
                & $raiseCanvasMove ([System.Windows.Point]::new(160,150))
                & $raiseCanvasMove ([System.Windows.Point]::new(180,160))
                $stillCommitted = @($kit.Context.Annotations |
                    Where-Object Id -eq $selectedId)[0]
                Should-Be $stillCommitted.Geometry.X $originalX
                Should-Be $stillCommitted.Geometry.Y $originalY
                Should-Be $kit.Context.Interaction.Candidate.Geometry.X ($originalX + 30)
                Should-Be $kit.Context.Interaction.Candidate.Geometry.Y ($originalY + 20)
                Should-Be $kit.Context.UndoStack.Count $historyBefore
                & $raiseCanvasUp ([System.Windows.Point]::new(180,160))

                $moved = @($kit.Context.Annotations | Where-Object Id -eq $selectedId)[0]
                Should-Be $moved.Id $original.Id
                Should-Be $moved.Geometry.X ($originalX + 30)
                Should-Be $moved.Geometry.Y ($originalY + 20)
                Should-Be $kit.Context.UndoStack.Count ($historyBefore + 1)
                Should-Be $kit.Context.Interaction $null
            } finally {
                & $clearCanvasContent
            }
        }

        It 'routed resize crosses an edge safely and commits one history entry' {
            try {
                & $clearCanvasContent
                & $drawRectangle ([System.Windows.Point]::new(100,100)) `
                    ([System.Windows.Point]::new(180,160))
                & $activateTool 'Select'
                & $raiseCanvasClick ([System.Windows.Point]::new(140,130))
                $selectedId = $kit.Context.SelectedAnnotationId
                $historyBefore = $kit.Context.UndoStack.Count
                $topLeftHandle = @($kit.SelectionLayer.Children | Where-Object {
                    $null -ne $_.Tag -and $_.Tag.Role -eq 'SelectionHandle' -and
                    $_.Tag.Handle -eq 'TopLeft'
                })[0]
                $handleStart = [System.Windows.Point]::new(
                    [System.Windows.Controls.Canvas]::GetLeft($topLeftHandle) +
                        $topLeftHandle.Width/2,
                    [System.Windows.Controls.Canvas]::GetTop($topLeftHandle) +
                        $topLeftHandle.Height/2)
                $original = @($kit.Context.Annotations | Where-Object Id -eq $selectedId)[0]
                $originalRight = $original.Geometry.X + $original.Geometry.Width
                $originalBottom = $original.Geometry.Y + $original.Geometry.Height
                $crossedEnd = [System.Windows.Point]::new(
                    $originalRight + 30,$originalBottom + 30)

                & $raiseCanvasDown $handleStart
                & $raiseCanvasMove ([System.Windows.Point]::new(
                    $originalRight + 10,$originalBottom + 10))
                & $raiseCanvasMove $crossedEnd
                $stillCommitted = @($kit.Context.Annotations |
                    Where-Object Id -eq $selectedId)[0]
                Should-Be $stillCommitted.Geometry.X $original.Geometry.X
                Should-Be $stillCommitted.Geometry.Y $original.Geometry.Y
                Should-Be $kit.Context.UndoStack.Count $historyBefore
                & $raiseCanvasUp $crossedEnd

                $resized = @($kit.Context.Annotations | Where-Object Id -eq $selectedId)[0]
                Should-Be $resized.Id $selectedId
                Should-Be $resized.Geometry.X $originalRight
                Should-Be $resized.Geometry.Y $originalBottom
                Should-Be $resized.Geometry.Width 30
                Should-Be $resized.Geometry.Height 30
                Should-Be $kit.Context.UndoStack.Count ($historyBefore + 1)
            } finally {
                & $clearCanvasContent
            }
        }

        It 'a routed line-endpoint collapse is rejected as a no-op without history' {
            try {
                & $clearCanvasContent
                $line = New-SnipAnnotation -Kind Line -Geometry ([pscustomobject]@{
                    Type='Line'
                    Start=[pscustomobject]@{ X=100; Y=100 }
                    End=[pscustomobject]@{ X=220; Y=100 }
                }) -Color Green -StrokeWidth 4 -Opacity 1 `
                    -Properties ([ordered]@{}) -Z 2
                $kit.Context.Annotations.Add($line) | Out-Null
                & $kit.Render
                & $activateTool 'Select'
                & $raiseCanvasClick ([System.Windows.Point]::new(160,100))
                $historyBefore = $kit.Context.UndoStack.Count

                & $raiseCanvasDown ([System.Windows.Point]::new(220,100))
                Should-Be $kit.Context.Interaction.Handle 'End'
                & $raiseCanvasMove ([System.Windows.Point]::new(100,100))
                Should-Be $kit.Context.Interaction.Candidate.Geometry.End.X 220
                Should-Be $kit.Context.Interaction.Candidate.Geometry.End.Y 100
                & $raiseCanvasUp ([System.Windows.Point]::new(100,100))

                Should-Be $kit.Context.UndoStack.Count $historyBefore
                Should-Be $kit.Context.Annotations[0].Geometry.End.X 220
                Should-Be $kit.Context.Annotations[0].Geometry.End.Y 100
            } finally {
                & $clearCanvasContent
            }
        }

        It 'no-op and Escape-cancelled gestures create no history or committed mutation' {
            try {
                & $clearCanvasContent
                & $drawRectangle ([System.Windows.Point]::new(100,100)) `
                    ([System.Windows.Point]::new(220,180))
                & $activateTool 'Select'
                & $raiseCanvasClick ([System.Windows.Point]::new(150,140))
                $selectedId = $kit.Context.SelectedAnnotationId
                $original = Copy-SnipAnnotation -Annotation `
                    (@($kit.Context.Annotations | Where-Object Id -eq $selectedId)[0])
                $historyBefore = $kit.Context.UndoStack.Count

                & $raiseCanvasClick ([System.Windows.Point]::new(150,140))
                Should-Be $kit.Context.UndoStack.Count $historyBefore

                & $raiseCanvasDown ([System.Windows.Point]::new(150,140))
                & $raiseCanvasMove ([System.Windows.Point]::new(190,175))
                $kit.Context.GetKeyboardModifiers = {
                    [System.Windows.Input.ModifierKeys]::None
                }
                $escape = & $raiseCanvasKey ([System.Windows.Input.Key]::Escape)
                Should-BeTrue $escape.Handled
                $after = @($kit.Context.Annotations | Where-Object Id -eq $selectedId)[0]
                Should-Be $after.Geometry.X $original.Geometry.X
                Should-Be $after.Geometry.Y $original.Geometry.Y
                Should-Be $kit.Context.UndoStack.Count $historyBefore
                Should-Be $kit.Context.Interaction $null
            } finally {
                & $clearCanvasContent
            }
        }

        It 'tool switch and real capture loss cancel drafts and a replacement edit clears redo' {
            try {
                & $clearCanvasContent
                & $drawRectangle ([System.Windows.Point]::new(100,100)) `
                    ([System.Windows.Point]::new(220,180))
                & $activateTool 'Select'
                & $raiseCanvasClick ([System.Windows.Point]::new(150,140))
                $selectedId = $kit.Context.SelectedAnnotationId
                $historyBefore = $kit.Context.UndoStack.Count
                $originalX = $kit.Context.Annotations[0].Geometry.X

                & $raiseCanvasDown ([System.Windows.Point]::new(150,140))
                & $raiseCanvasMove ([System.Windows.Point]::new(190,170))
                & $activateTool 'Crop'
                Should-Be $kit.Context.Interaction $null
                Should-Be $kit.Context.Annotations[0].Geometry.X $originalX
                Should-Be $kit.Context.UndoStack.Count $historyBefore

                & $activateTool 'Select'
                & $raiseCanvasDown ([System.Windows.Point]::new(150,140))
                & $raiseCanvasMove ([System.Windows.Point]::new(180,160))
                $lostCapture = [SnipTestMouseEventArgs]::new(
                    [System.Windows.Input.Mouse]::PrimaryDevice,
                    [Environment]::TickCount,
                    [System.Windows.Point]::new(180,160))
                $lostCapture.RoutedEvent = [System.Windows.Input.Mouse]::LostMouseCaptureEvent
                $kit.HighlightLayer.RaiseEvent($lostCapture)
                Should-Be $kit.Context.Interaction $null
                Should-Be $kit.Context.Annotations[0].Geometry.X $originalX
                Should-Be $kit.Context.UndoStack.Count $historyBefore

                & $raiseCanvasDown ([System.Windows.Point]::new(150,140))
                & $raiseCanvasMove ([System.Windows.Point]::new(180,160))
                & $raiseCanvasUp ([System.Windows.Point]::new(180,160))
                Should-Be $kit.Context.Annotations[0].Id $selectedId
                & $raiseClick ($kit.Win.FindName('UndoBtn'))
                Should-Be $kit.Context.RedoStack.Count 1
                & $raiseCanvasClick ([System.Windows.Point]::new(150,140))
                & $raiseCanvasDown ([System.Windows.Point]::new(150,140))
                & $raiseCanvasMove ([System.Windows.Point]::new(165,150))
                & $raiseCanvasUp ([System.Windows.Point]::new(165,150))
                Should-Be $kit.Context.RedoStack.Count 0
            } finally {
                & $kit.SetZoom 1.0
                $kit.Scroller.ScrollToHorizontalOffset(0)
                $kit.Scroller.ScrollToVerticalOffset(0)
                & $clearCanvasContent
            }
        }

        It 'zoomed and panned routed move clamps at source edges and inward handle drag stays normalized' {
            try {
                & $clearCanvasContent
                & $drawRectangle ([System.Windows.Point]::new(10,10)) `
                    ([System.Windows.Point]::new(100,80))
                & $activateTool 'Select'
                & $raiseCanvasClick ([System.Windows.Point]::new(50,40))
                $selectedId = $kit.Context.SelectedAnnotationId
                & $kit.SetZoom 2.0
                $kit.Scroller.ScrollToHorizontalOffset(70)
                $kit.Scroller.ScrollToVerticalOffset(50)
                $kit.Win.UpdateLayout()

                & $raiseCanvasDown ([System.Windows.Point]::new(50,40))
                & $raiseCanvasMove ([System.Windows.Point]::new(-500,-500))
                $candidate = $kit.Context.Interaction.Candidate
                Should-Be $kit.Context.Annotations[0].Geometry.X 10
                Should-Be $kit.Context.Annotations[0].Geometry.Y 10
                Should-Be $candidate.Geometry.X 0
                Should-Be $candidate.Geometry.Y 0
                & $raiseCanvasUp ([System.Windows.Point]::new(-500,-500))
                $clamped = @($kit.Context.Annotations | Where-Object Id -eq $selectedId)[0]
                Should-Be $clamped.Geometry.X 0
                Should-Be $clamped.Geometry.Y 0

                $rightHandle = @($kit.SelectionLayer.Children | Where-Object {
                    $null -ne $_.Tag -and $_.Tag.Role -eq 'SelectionHandle' -and
                    $_.Tag.Handle -eq 'Right'
                })[0]
                $rightStart = [System.Windows.Point]::new(
                    [System.Windows.Controls.Canvas]::GetLeft($rightHandle)+$rightHandle.Width/2,
                    [System.Windows.Controls.Canvas]::GetTop($rightHandle)+$rightHandle.Height/2)
                & $raiseCanvasDown $rightStart
                & $raiseCanvasMove ([System.Windows.Point]::new(-30,$rightStart.Y))
                & $raiseCanvasUp ([System.Windows.Point]::new(-30,$rightStart.Y))
                $inward = @($kit.Context.Annotations | Where-Object Id -eq $selectedId)[0]
                Should-BeTrue ($inward.Geometry.X -ge 0)
                Should-BeTrue ($inward.Geometry.Width -ge 1)
                Should-BeTrue (($inward.Geometry.X+$inward.Geometry.Width) -le $kit.Bitmap.Width)
            } finally {
                & $kit.SetZoom 1.0
                $kit.Scroller.ScrollToHorizontalOffset(0)
                $kit.Scroller.ScrollToVerticalOffset(0)
                & $clearCanvasContent
            }
        }

    }

    Describe 'Task 7 authoritative annotation draft contract' {
        foreach ($case in @(
            @{ Tool='RectangleEllipse'; SemanticTool='rect' },
            @{ Tool='Highlight'; SemanticTool='highlight' },
            @{ Tool='ArrowLine'; SemanticTool='arrow' }
        )) {
            It "publishes and cancels the $($case.Tool) draft before changing tools" {
                try {
                    & $clearCanvasContent
                    & $activateTool $case.Tool
                    $annotationCount = $kit.Context.Annotations.Count
                    $historyCount = $kit.Context.UndoStack.Count

                    & $raiseCanvasDown ([System.Windows.Point]::new(140,120))
                    & $raiseCanvasMove ([System.Windows.Point]::new(260,210))

                    Should-BeTrue ($null -ne $kit.Context.Draft)
                    Should-Be $kit.Context.Draft.Kind 'Annotation'
                    Should-Be $kit.Context.Draft.Tool $case.SemanticTool
                    Should-BeTrue ([object]::ReferenceEquals(
                        $kit.Context.Draft,$kit.State.Draft))
                    Should-BeTrue ($null -ne $kit.Context.Interaction)
                    Should-Be $kit.Context.Interaction.Kind 'Annotation'
                    Should-Be $kit.Context.Interaction.Mode 'Create'
                    Should-BeTrue ([object]::ReferenceEquals(
                        $kit.Context.Draft,$kit.Context.Interaction.Draft))
                    Should-BeTrue $kit.State.Drawing
                    Should-BeTrue ([object]::ReferenceEquals(
                        $kit.Context.Draft.Visual,$kit.State.DraftRect))

                    $firstEscape = & $raiseCanvasKey ([System.Windows.Input.Key]::Escape)
                    Should-BeTrue $firstEscape.Handled
                    Should-Be $kit.Context.CommandRouter.LastCommand 'CancelDraft'
                    Should-Be $kit.Context.Draft $null
                    Should-Be $kit.Context.Interaction $null
                    Should-Be $kit.State.Draft $null
                    Should-BeFalse $kit.State.Drawing
                    Should-Be $kit.State.DraftRect $null
                    Should-Be $kit.Context.Annotations.Count $annotationCount
                    Should-Be $kit.Context.UndoStack.Count $historyCount
                    Should-Be $kit.Context.ActiveTool $case.Tool

                    $secondEscape = & $raiseCanvasKey ([System.Windows.Input.Key]::Escape)
                    Should-BeTrue $secondEscape.Handled
                    Should-Be $kit.Context.CommandRouter.LastCommand 'ActivateSelect'
                    Should-Be $kit.Context.ActiveTool 'Select'
                    Should-Be $kit.Context.Annotations.Count $annotationCount
                    Should-Be $kit.Context.UndoStack.Count $historyCount
                } finally {
                    try { & $kit.Context.CancelDraft } catch {}
                    & $activateTool 'Select'
                    & $clearCanvasContent
                }
            }
        }

        It 'tool switch and capture loss each clear one annotation draft exactly once' {
            try {
                & $clearCanvasContent
                & $activateTool 'RectangleEllipse'
                & $raiseCanvasDown ([System.Windows.Point]::new(140,120))
                & $raiseCanvasMove ([System.Windows.Point]::new(260,210))
                $beforeSwitch = $kit.Context.AnnotationDraftClearCount
                & $activateTool 'Crop'
                Should-Be $kit.Context.AnnotationDraftClearCount ($beforeSwitch + 1)
                Should-Be $kit.Context.Draft $null
                Should-Be $kit.Context.Interaction $null
                & $activateTool 'Select'
                Should-Be $kit.Context.AnnotationDraftClearCount ($beforeSwitch + 1)

                & $activateTool 'Highlight'
                & $raiseCanvasDown ([System.Windows.Point]::new(180,150))
                & $raiseCanvasMove ([System.Windows.Point]::new(280,230))
                $beforeLoss = $kit.Context.AnnotationDraftClearCount
                $lostCapture = [SnipTestMouseEventArgs]::new(
                    [System.Windows.Input.Mouse]::PrimaryDevice,
                    [Environment]::TickCount,
                    [System.Windows.Point]::new(280,230))
                $lostCapture.RoutedEvent =
                    [System.Windows.Input.Mouse]::LostMouseCaptureEvent
                $kit.HighlightLayer.RaiseEvent($lostCapture)
                Should-Be $kit.Context.AnnotationDraftClearCount ($beforeLoss + 1)
                Should-Be $kit.Context.Draft $null
                Should-Be $kit.Context.Interaction $null
                $kit.HighlightLayer.RaiseEvent($lostCapture)
                Should-Be $kit.Context.AnnotationDraftClearCount ($beforeLoss + 1)
            } finally {
                try { & $kit.Context.CancelDraft } catch {}
                & $activateTool 'Select'
                & $clearCanvasContent
            }
        }
    }

    Describe 'Task 7 routed keyboard and stable history contract' {
        $newPopupKeyEvent = {
            param(
                [System.Windows.IInputElement]$Target,
                [System.Windows.Input.Key]$Key
            )
            New-RoutedKeyEvent -Target $Target -Key $Key
        }

        It 'each real key traverses the single resolver once and focused Button keeps native input' {
            $originalResolver = $kit.Context.CommandRouter.Resolve
            $calls = [System.Collections.ArrayList]::new()
            $kit.Context.CommandRouter.Resolve = {
                param($focusedRole,$editorState,$key,$modifiers)
                $calls.Add([pscustomobject]@{
                    Role=$focusedRole; Key=$key; Modifiers=@($modifiers)
                }) | Out-Null
                & $originalResolver $focusedRole $editorState $key $modifiers
            }.GetNewClosure()
            try {
                & $clearCanvasContent
                & $drawRectangle ([System.Windows.Point]::new(100,100)) `
                    ([System.Windows.Point]::new(180,160))
                & $activateTool 'Select'
                & $raiseCanvasClick ([System.Windows.Point]::new(140,130))
                $kit.Context.GetKeyboardModifiers = {
                    [System.Windows.Input.ModifierKeys]::None
                }
                $before = $calls.Count
                & $raiseCanvasKey ([System.Windows.Input.Key]::Right) | Out-Null
                Should-Be $calls.Count ($before + 1)
                Should-Be $calls[-1].Role 'Canvas'
                Should-Be $kit.Context.CommandRouter.LastCommand 'MoveSelectionRight1'

                $button = $kit.Context.ToolControls.Select
                $button.Focus() | Out-Null
                $space = New-RoutedKeyEvent -Target $button -Key Space
                $before = $calls.Count
                $button.RaiseEvent($space)
                Should-Be $calls.Count ($before + 1)
                Should-Be $calls[-1].Role 'Button'
                Should-Be $kit.Context.CommandRouter.LastCommand 'ActivateFocusedButton'
                Should-BeFalse $space.Handled
            } finally {
                $kit.Context.CommandRouter.Resolve = $originalResolver
                & $clearCanvasContent
            }
        }

        It 'canvas Space starts temporary pan through the resolver and key-up or capture loss ends it' {
            $originalResolver = $kit.Context.CommandRouter.Resolve
            $calls = @{ Count=0 }
            $kit.Context.CommandRouter.Resolve = {
                param($focusedRole,$editorState,$key,$modifiers)
                $calls.Count++
                & $originalResolver $focusedRole $editorState $key $modifiers
            }.GetNewClosure()
            try {
                & $clearCanvasContent
                $kit.Context.GetKeyboardModifiers = {
                    [System.Windows.Input.ModifierKeys]::None
                }
                $kit.HighlightLayer.Focus() | Out-Null

                $spaceDown = New-RoutedKeyEvent -Target $kit.HighlightLayer -Key Space
                $kit.HighlightLayer.RaiseEvent($spaceDown)
                Should-BeTrue $spaceDown.Handled
                Should-Be $calls.Count 1
                Should-Be $kit.Context.CommandRouter.LastCommand 'TemporaryPan'
                Should-BeTrue $kit.State.Panning
                Should-BeTrue $kit.State.TemporaryPan

                $spaceUp = New-RoutedKeyEvent -Target $kit.HighlightLayer -Key Space `
                    -RoutedEvent ([System.Windows.Input.Keyboard]::PreviewKeyUpEvent)
                $kit.HighlightLayer.RaiseEvent($spaceUp)
                Should-BeTrue $spaceUp.Handled
                Should-BeFalse $kit.State.Panning
                Should-BeFalse $kit.State.TemporaryPan
                Should-Be $calls.Count 1

                $kit.HighlightLayer.RaiseEvent((New-RoutedKeyEvent `
                    -Target $kit.HighlightLayer -Key Space))
                Should-BeTrue $kit.State.Panning
                $lostCapture = [System.Windows.Input.MouseEventArgs]::new(
                    [System.Windows.Input.Mouse]::PrimaryDevice,
                    [Environment]::TickCount)
                $lostCapture.RoutedEvent = [System.Windows.Input.Mouse]::LostMouseCaptureEvent
                $kit.HighlightLayer.RaiseEvent($lostCapture)
                Should-BeFalse $kit.State.Panning
                Should-BeFalse $kit.State.TemporaryPan
            } finally {
                if ($kit.State.Panning -or $kit.State.TemporaryPan) {
                    & $kit.EndPan
                }
                $kit.Context.CommandRouter.Resolve = $originalResolver
                $kit.Context.GetKeyboardModifiers = {
                    [System.Windows.Input.ModifierKeys]::None
                }
                & $clearCanvasContent
            }
        }

        It 'real Escape unwinds editor crop draft selection and active tool one level per press' {
            try {
                & $clearCanvasContent
                & $drawRectangle ([System.Windows.Point]::new(100,100)) `
                    ([System.Windows.Point]::new(180,160))
                & $activateTool 'Select'
                & $raiseCanvasClick ([System.Windows.Point]::new(140,130))
                $selectedId = $kit.Context.SelectedAnnotationId

                & $activateTool 'Text'
                & $raiseCanvasClick ([System.Windows.Point]::new(300,260))
                $editor = @($kit.HighlightLayer.Children |
                    Where-Object { $_ -is [System.Windows.Controls.TextBox] }) |
                    Select-Object -Last 1
                $editor.Text='draft text'
                $editor.Focus() | Out-Null
                $editorEscape = & $raiseControlKey $editor `
                    ([System.Windows.Input.Key]::Escape)
                Should-Be $kit.Context.CommandRouter.LastCommand 'CancelTextEdit'
                Should-BeFalse $kit.State.EditingText
                Should-Be $kit.Context.SelectedAnnotationId $selectedId

                & $activateTool 'Crop'
                & $raiseCanvasDrag ([System.Windows.Point]::new(220,180)) `
                    @([System.Windows.Point]::new(360,280)) `
                    ([System.Windows.Point]::new(500,380))
                $draftEscape = & $raiseCanvasKey ([System.Windows.Input.Key]::Escape)
                Should-BeTrue $draftEscape.Handled
                Should-Be $kit.Context.CommandRouter.LastCommand 'CancelDraft'
                Should-Be $kit.Context.Draft $null
                Should-Be $kit.Context.SelectedAnnotationId $selectedId

                & $activateTool 'Select'
                $selectionEscape = & $raiseCanvasKey ([System.Windows.Input.Key]::Escape)
                Should-BeTrue $selectionEscape.Handled
                Should-Be $kit.Context.CommandRouter.LastCommand 'ClearSelection'
                Should-Be $kit.Context.SelectedAnnotationId $null
                Should-Be $kit.Context.ActiveTool 'Select'

                & $activateTool 'Crop'
                $toolEscape = & $raiseCanvasKey ([System.Windows.Input.Key]::Escape)
                Should-BeTrue $toolEscape.Handled
                Should-Be $kit.Context.CommandRouter.LastCommand 'ActivateSelect'
                Should-Be $kit.Context.ActiveTool 'Select'
            } finally {
                & $kit.CommandRouter.CloseTransientMenus
                & $kit.SetResponsiveMode 1200 700
                & $clearCanvasContent
            }
        }


        It 'Undo of a selected creation clears the ID and Redo restores identity without selection' {
            try {
                & $clearCanvasContent
                & $drawRectangle ([System.Windows.Point]::new(100,100)) `
                    ([System.Windows.Point]::new(180,160))
                $createdId = $kit.Context.Annotations[0].Id
                & $activateTool 'Select'
                & $raiseCanvasClick ([System.Windows.Point]::new(140,130))
                Should-Be $kit.Context.SelectedAnnotationId $createdId

                & $raiseClick ($kit.Win.FindName('UndoBtn'))
                Should-Be $kit.Context.Annotations.Count 0
                Should-Be $kit.Context.SelectedAnnotationId $null
                & $raiseClick ($kit.Win.FindName('RedoBtn'))
                Should-Be $kit.Context.Annotations.Count 1
                Should-Be $kit.Context.Annotations[0].Id $createdId
                Should-Be $kit.Context.SelectedAnnotationId $null
            } finally {
                & $clearCanvasContent
            }
        }

        It 'canvas Arrow and Shift Arrow move one and ten pixels while real controls retain keys' {
            try {
                & $clearCanvasContent
                & $drawRectangle ([System.Windows.Point]::new(100,100)) `
                    ([System.Windows.Point]::new(180,160))
                & $activateTool 'Select'
                & $raiseCanvasClick ([System.Windows.Point]::new(140,130))
                $selectedId = $kit.Context.SelectedAnnotationId

                $kit.Context.GetKeyboardModifiers = {
                    [System.Windows.Input.ModifierKeys]::None
                }
                $right = & $raiseCanvasKey ([System.Windows.Input.Key]::Right)
                Should-BeTrue $right.Handled
                $afterOne = @($kit.Context.Annotations | Where-Object Id -eq $selectedId)[0]
                Should-Be $afterOne.Geometry.X 101

                $kit.Context.GetKeyboardModifiers = {
                    [System.Windows.Input.ModifierKeys]::Shift
                }
                $down = & $raiseCanvasKey ([System.Windows.Input.Key]::Down)
                Should-BeTrue $down.Handled
                $afterTen = @($kit.Context.Annotations | Where-Object Id -eq $selectedId)[0]
                Should-Be $afterTen.Geometry.Y 110

                $kit.Context.GetKeyboardModifiers = {
                    [System.Windows.Input.ModifierKeys]::None
                }
                $save = $kit.Win.FindName('SaveBtn')
                $save.Focus() | Out-Null
                $buttonDelete = New-RoutedKeyEvent -Target $save -Key Delete
                $save.RaiseEvent($buttonDelete)
                Should-BeFalse $buttonDelete.Handled
                Should-Be (@($kit.Context.Annotations | Where-Object Id -eq $selectedId)).Count 1

            } finally {
                $kit.Context.GetKeyboardModifiers = {
                    [System.Windows.Input.ModifierKeys]::None
                }
                & $kit.SetResponsiveMode 1200 700
                & $clearCanvasContent
            }
        }

        It 'canvas Delete Undo and Redo preserve the stable record identity without stale selection' {
            try {
                & $clearCanvasContent
                & $drawRectangle ([System.Windows.Point]::new(100,100)) `
                    ([System.Windows.Point]::new(180,160))
                & $activateTool 'Select'
                & $raiseCanvasClick ([System.Windows.Point]::new(140,130))
                $selectedId = $kit.Context.SelectedAnnotationId
                $historyBefore = $kit.Context.UndoStack.Count
                $kit.Context.GetKeyboardModifiers = {
                    [System.Windows.Input.ModifierKeys]::None
                }

                $delete = & $raiseCanvasKey ([System.Windows.Input.Key]::Delete)
                Should-BeTrue $delete.Handled
                Should-Be $kit.Context.Annotations.Count 0
                Should-Be $kit.Context.SelectedAnnotationId $null
                Should-Be $kit.Context.UndoStack.Count ($historyBefore + 1)

                & $raiseClick ($kit.Win.FindName('UndoBtn'))
                Should-Be $kit.Context.Annotations.Count 1
                Should-Be $kit.Context.Annotations[0].Id $selectedId
                Should-Be $kit.Context.SelectedAnnotationId $null

                & $raiseClick ($kit.Win.FindName('RedoBtn'))
                Should-Be $kit.Context.Annotations.Count 0
                Should-Be $kit.Context.SelectedAnnotationId $null
            } finally {
                & $clearCanvasContent
            }
        }

        It 'a real inline editor retains arrows and Delete ahead of the selected canvas record' {
            try {
                & $clearCanvasContent
                & $drawRectangle ([System.Windows.Point]::new(100,100)) `
                    ([System.Windows.Point]::new(180,160))
                & $activateTool 'Select'
                & $raiseCanvasClick ([System.Windows.Point]::new(140,130))
                $selectedId = $kit.Context.SelectedAnnotationId
                $selected = @($kit.Context.Annotations | Where-Object Id -eq $selectedId)[0]
                $originalX = $selected.Geometry.X
                $originalY = $selected.Geometry.Y

                & $activateTool 'Text'
                & $raiseCanvasClick ([System.Windows.Point]::new(300,260))
                $editor = @($kit.HighlightLayer.Children |
                    Where-Object { $_ -is [System.Windows.Controls.TextBox] }) |
                    Select-Object -Last 1
                Should-BeTrue ($null -ne $editor)
                $editor.Text = 'editing'
                $editor.CaretIndex = $editor.Text.Length
                $editor.Focus() | Out-Null
                $kit.Context.GetKeyboardModifiers = {
                    [System.Windows.Input.ModifierKeys]::None
                }
                foreach ($key in @([System.Windows.Input.Key]::Left,[System.Windows.Input.Key]::Delete)) {
                    & $raiseControlKey $editor $key | Out-Null
                }
                $unchanged = @($kit.Context.Annotations |
                    Where-Object Id -eq $selectedId)[0]
                Should-Be $unchanged.Geometry.X $originalX
                Should-Be $unchanged.Geometry.Y $originalY
                Should-Be $kit.Context.Annotations.Count 1

                $escape = & $raiseControlKey $editor ([System.Windows.Input.Key]::Escape)
                Should-BeTrue $escape.Handled
            } finally {
                & $clearCanvasContent
            }
        }

        It 'a real editable Select property retains arrows Delete and Escape ahead of canvas commands' {
            try {
                & $clearCanvasContent
                & $drawRectangle ([System.Windows.Point]::new(100,100)) `
                    ([System.Windows.Point]::new(180,160))
                & $activateTool 'Select'
                & $raiseCanvasClick ([System.Windows.Point]::new(140,130))
                $selectedId=$kit.Context.SelectedAnnotationId
                $positionEditor=$kit.Context.PropertyControls.Position.Element
                Should-BeTrue ($positionEditor -is [System.Windows.Controls.TextBox])
                $originalText=$positionEditor.Text
                [System.Windows.Input.Keyboard]::Focus($positionEditor) | Out-Null
                [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke(
                    [Action]{}, [System.Windows.Threading.DispatcherPriority]::Input)
                if (-not $kit.Context.EditingProperty) {
                    # The off-screen modal window cannot always acquire OS
                    # keyboard activation. Route the equivalent WPF focus event
                    # through the real editor when native Focus() is denied.
                    $focusEvent = [System.Windows.Input.KeyboardFocusChangedEventArgs]::new(
                        [System.Windows.Input.Keyboard]::PrimaryDevice,
                        [Environment]::TickCount,
                        [System.Windows.Input.Keyboard]::FocusedElement,
                        $positionEditor)
                    $focusEvent.RoutedEvent =
                        [System.Windows.Input.Keyboard]::GotKeyboardFocusEvent
                    $positionEditor.RaiseEvent($focusEvent)
                }
                Should-BeTrue $kit.Context.EditingProperty
                foreach($key in @([System.Windows.Input.Key]::Left,
                    [System.Windows.Input.Key]::Delete)){
                    $eventArgs=& $raiseControlKey $positionEditor $key
                    Should-Be $kit.Context.CommandRouter.LastCommand 'PropertyInput'
                    Should-Be $kit.Context.SelectedAnnotationId $selectedId
                    Should-Be $kit.Context.Annotations.Count 1
                }
                $escape=& $raiseControlKey $positionEditor `
                    ([System.Windows.Input.Key]::Escape)
                Should-Be $kit.Context.CommandRouter.LastCommand 'CancelPropertyEdit'
                Should-BeTrue $escape.Handled
                Should-Be $positionEditor.Text $originalText
                Should-BeFalse $kit.Context.EditingProperty
                Should-Be $kit.Context.SelectedAnnotationId $selectedId
            }finally{
                & $clearCanvasContent
            }
        }
    }

    Describe 'Task 7 real Crop routes' {

        It 'Apply Escape Reset Undo and Redo use deep non-destructive snapshots' {
            try {
                & $clearCanvasContent
                & $drawRectangle ([System.Windows.Point]::new(60,60)) `
                    ([System.Windows.Point]::new(140,120))
                $annotationId = $kit.Context.Annotations[0].Id
                & $activateTool 'Crop'
                & $raiseCanvasDrag ([System.Windows.Point]::new(100,100)) `
                    @([System.Windows.Point]::new(250,200)) `
                    ([System.Windows.Point]::new(400,300))
                if (-not $kit.Context.PropertyControls.Contains('Apply')) {
                    throw "Crop properties missing Apply: active=$($kit.Context.ActiveTool), property=$($kit.Context.ActivePropertyTool), controls=$($kit.Context.PropertyControls.Keys -join ',')"
                }
                & $invokePropertyEntry $kit.Context.PropertyControls.Apply
                $applied = $kit.Context.CropRectangle
                $historyAfterApply = $kit.Context.UndoStack.Count
                & $raiseClick ($kit.Win.FindName('UndoBtn'))
                Should-Be $kit.Context.CropRectangle $null
                & $raiseClick ($kit.Win.FindName('RedoBtn'))
                Should-Be $kit.Context.CropRectangle.X $applied.X
                Should-Be $kit.Context.CropRectangle.Y $applied.Y
                Should-Be $kit.Context.CropRectangle.Width $applied.Width
                Should-Be $kit.Context.CropRectangle.Height $applied.Height
                Should-Be $kit.Context.Annotations[0].Id $annotationId

                & $raiseCanvasDrag ([System.Windows.Point]::new(200,160)) `
                    @([System.Windows.Point]::new(300,240)) `
                    ([System.Windows.Point]::new(500,360))
                $kit.Context.GetKeyboardModifiers = {
                    [System.Windows.Input.ModifierKeys]::None
                }
                $escape = & $raiseCanvasKey ([System.Windows.Input.Key]::Escape)
                Should-BeTrue $escape.Handled
                Should-Be $kit.Context.CropRectangle.X $applied.X
                Should-Be $kit.Context.CropRectangle.Y $applied.Y
                Should-Be $kit.Context.CropRectangle.Width $applied.Width
                Should-Be $kit.Context.CropRectangle.Height $applied.Height
                Should-Be $kit.Context.UndoStack.Count $historyAfterApply
                Should-Be $kit.Context.Draft $null

                & $invokePropertyEntry $kit.Context.PropertyControls.Reset
                Should-Be $kit.Context.CropRectangle $null
                & $raiseClick ($kit.Win.FindName('UndoBtn'))
                Should-Be $kit.Context.CropRectangle.X $applied.X
                Should-Be $kit.Context.Annotations[0].Id $annotationId
                & $raiseClick ($kit.Win.FindName('RedoBtn'))
                Should-Be $kit.Context.CropRectangle $null
                Should-Be $kit.Context.Annotations[0].Id $annotationId
            } finally {
                if ($null -ne $kit.Context.CropRectangle) {
                    & $invokePropertyEntry $kit.Context.PropertyControls.Reset
                }
                & $clearCanvasContent
            }
        }



        It 'crop routes export the crop size and preserve the frozen source' {
            $originalClipboardSetter = $kit.Context.ClipboardSetter
            $originalSaveBitmap = $kit.Context.SaveBitmap
            try {
                & $clearCanvasContent
                $bitmapReference = $kit.Context.Bitmap
                $sourceReference = $kit.Context.BitmapSource
                $sentinel = $kit.Context.Bitmap.GetPixel(0,0).ToArgb()
                & $activateTool 'Crop'
                & $raiseCanvasDrag ([System.Windows.Point]::new(120,90)) `
                    @([System.Windows.Point]::new(300,220)) `
                    ([System.Windows.Point]::new(520,360))
                & $invokePropertyEntry $kit.Context.PropertyControls.Apply
                $applied = $kit.Context.CropRectangle
                Should-BeTrue ($null -ne $applied)
                Should-Be $applied.X 120
                Should-Be $applied.Y 90
                Should-Be $applied.Width 400
                Should-Be $applied.Height 270
                $outputs = [System.Collections.ArrayList]::new()
                $kit.Context.ClipboardSetter = {
                    param($image)
                    $outputs.Add([pscustomobject]@{
                        Kind='Copy'; Width=$image.PixelWidth; Height=$image.PixelHeight
                    }) | Out-Null
                }.GetNewClosure()
                $kit.Context.SaveBitmap = {
                    param($image)
                    $outputs.Add([pscustomobject]@{
                        Kind='Save'; Width=$image.Width; Height=$image.Height
                    }) | Out-Null
                    'synthetic-export.png'
                }.GetNewClosure()
                & $raiseMenuClick $kit.SplitControls.Copy.MenuItems.CopyKeepOpen
                Should-BeTrue ($kit.Context.PresentationState.StatusText -match
                    ('^Copied {0} . {1} px$' -f $applied.Width, $applied.Height))
                & $raiseClick ($kit.Win.FindName('SaveBtn'))
                Should-BeTrue ($kit.Context.PresentationState.StatusText -match
                    ('^Saved {0} . {1} px$' -f $applied.Width, $applied.Height))
                Should-Be $outputs.Count 2
                Should-Be $outputs[0].Kind 'Copy'
                Should-Be $outputs[0].Width $applied.Width
                Should-Be $outputs[0].Height $applied.Height
                Should-Be $outputs[1].Kind 'Save'
                Should-Be $outputs[1].Width $applied.Width
                Should-Be $outputs[1].Height $applied.Height
                & $invokePropertyEntry $kit.Context.PropertyControls.Reset
                $outputs.Clear()
                & $raiseMenuClick $kit.SplitControls.Copy.MenuItems.CopyKeepOpen
                Should-Be $kit.Context.PresentationState.StatusText 'Copied to clipboard'
                & $raiseClick ($kit.Win.FindName('SaveBtn'))
                Should-Be $outputs.Count 2
                Should-Be $outputs[0].Width 1200
                Should-Be $outputs[0].Height 800
                Should-Be $outputs[1].Width 1200
                Should-Be $outputs[1].Height 800
                & $raiseClick ($kit.Win.FindName('UndoBtn'))
                & $raiseClick ($kit.Win.FindName('RedoBtn'))

                Should-BeTrue ([object]::ReferenceEquals($kit.Context.Bitmap,$bitmapReference))
                Should-BeTrue ([object]::ReferenceEquals($kit.Context.BitmapSource,$sourceReference))
                Should-BeTrue $kit.Context.BitmapSource.IsFrozen
                Should-Be $kit.Context.Bitmap.Width 1200
                Should-Be $kit.Context.Bitmap.Height 800
                Should-Be $kit.Context.Bitmap.GetPixel(0,0).ToArgb() $sentinel
            } finally {
                $kit.Context.ClipboardSetter = $originalClipboardSetter
                $kit.Context.SaveBitmap = $originalSaveBitmap
                if ($null -ne $kit.Context.CropRectangle) {
                    & $invokePropertyEntry $kit.Context.PropertyControls.Reset
                }
                & $clearCanvasContent
            }
        }

        It 'a failed save reports why in the status bar' {
            $originalSaveBitmap = $kit.Context.SaveBitmap
            try {
                & $clearCanvasContent
                $kit.Context.SaveBitmap = {
                    param($image)
                    throw [System.IO.IOException]::new('There is not enough space on the disk.')
                }
                & $raiseClick ($kit.Win.FindName('SaveBtn'))
                Should-Be $kit.Context.PresentationState.StatusKind 'Error'
                Should-Be $kit.Context.PresentationState.StatusText `
                    'Save failed: There is not enough space on the disk.'
            } finally {
                $kit.Context.SaveBitmap = $originalSaveBitmap
                & $kit.ClearStatus
                & $clearCanvasContent
            }
        }
    }

    Describe 'Zoom' {
        It 'starts at fit-to-viewport scale (<=1)' {
            Should-BeTrue ($kit.LayoutScale.ScaleX -le 1.0)
            Should-BeTrue ($kit.LayoutScale.ScaleX -gt 0)
        }
        It 'SetZoom to 1.0 works' {
            & $kit.SetZoom 1.0
            Should-Be $kit.LayoutScale.ScaleX 1.0
            Should-Be $kit.LayoutScale.ScaleY 1.0
        }
        It 'ZoomBy 1.25 advances correctly' {
            & $kit.SetZoom 1.0
            & $kit.ZoomBy 1.25
            Should-Be $kit.LayoutScale.ScaleX 1.25 -Tol 1e-9
        }
        It 'ZoomBy compounds' {
            & $kit.SetZoom 1.0
            & $kit.ZoomBy 1.25
            & $kit.ZoomBy 1.25
            Should-Be $kit.LayoutScale.ScaleX 1.5625 -Tol 1e-9
        }
        It 'ZoomBy zoom-out reverses' {
            & $kit.SetZoom 2.0
            & $kit.ZoomBy (1/1.25)
            Should-Be $kit.LayoutScale.ScaleX 1.6 -Tol 1e-9
        }
        It 'SetZoom clamps to 10 (upper)' {
            & $kit.SetZoom 100.0
            Should-Be $kit.LayoutScale.ScaleX 10.0
        }
        It 'SetZoom clamps to 0.05 (lower)' {
            & $kit.SetZoom 0.001
            Should-Be $kit.LayoutScale.ScaleX 0.05
        }
        It 'ZoomText updates on SetZoom' {
            & $kit.SetZoom 1.5
            Should-Be $kit.ZoomText.Text '150%'
        }
        It 'FitToViewport recomputes' {
            & $kit.SetZoom 5.0
            & $kit.FitToViewport
            Should-BeTrue ($kit.LayoutScale.ScaleX -le 1.0)
        }
    }

    Describe 'Pan (Hand) mode' {
        It 'is default: no tool checked on startup' {
            Should-BeFalse $kit.HighlightBtn.IsChecked
            Should-BeFalse $kit.RectBtn.IsChecked
            Should-BeFalse $kit.ArrowBtn.IsChecked
            Should-BeFalse $kit.TextBtn.IsChecked
        }
        It 'cursor is Hand when no tool is active' {
            Should-Be $kit.HighlightLayer.Cursor ([System.Windows.Input.Cursors]::Hand)
        }
        It 'zoomed-in drag updates Scroller offsets by mouse delta' {
            $kit.State.Panning = $false
            & $kit.SetZoom 3.0
            $kit.ImageHost.UpdateLayout()
            $kit.Scroller.UpdateLayout()
            $kit.Scroller.ScrollToHorizontalOffset(200)
            $kit.Scroller.ScrollToVerticalOffset(200)
            $kit.Scroller.UpdateLayout()
            $origX = [double]$kit.Scroller.HorizontalOffset
            $origY = [double]$kit.Scroller.VerticalOffset

            & $kit.BeginPan ([System.Windows.Point]::new(500, 400))
            Should-BeTrue $kit.State.Panning
            & $kit.UpdatePan ([System.Windows.Point]::new(450, 380))   # drag 50 right, 20 down
            $kit.Scroller.UpdateLayout()
            Should-Be $kit.Scroller.HorizontalOffset ($origX + 50) -Tol 1.0
            Should-Be $kit.Scroller.VerticalOffset   ($origY + 20) -Tol 1.0
            & $kit.EndPan
            Should-BeFalse $kit.State.Panning
        }
        It 'EndPan restores Hand cursor' {
            Should-Be $kit.HighlightLayer.Cursor ([System.Windows.Input.Cursors]::Hand)
        }
        It 'UpdatePan is a no-op when Panning is false' {
            $kit.Scroller.ScrollToHorizontalOffset(100)
            $kit.Scroller.UpdateLayout()
            $orig = $kit.Scroller.HorizontalOffset
            & $kit.UpdatePan ([System.Windows.Point]::new(0, 0))
            Should-Be $kit.Scroller.HorizontalOffset $orig -Tol 0.5
        }
    }

    Describe 'Tool selection + cursor' {
        It 'checking Highlight switches cursor to Cross' {
            $kit.HighlightBtn.IsChecked = $true
            Should-Be $kit.HighlightLayer.Cursor ([System.Windows.Input.Cursors]::Cross)
        }
        It 'checking Rect unchecks Highlight (interlock)' {
            $kit.HighlightBtn.IsChecked = $true
            $kit.RectBtn.IsChecked      = $true
            Should-BeFalse $kit.HighlightBtn.IsChecked
            Should-BeTrue  $kit.RectBtn.IsChecked
        }
        It 'checking Text unchecks others' {
            $kit.RectBtn.IsChecked = $true
            $kit.TextBtn.IsChecked = $true
            Should-BeFalse $kit.RectBtn.IsChecked
            Should-BeTrue  $kit.TextBtn.IsChecked
            Should-Be $kit.HighlightLayer.Cursor ([System.Windows.Input.Cursors]::Cross)
            $kit.TextBtn.IsChecked = $false
        }
        It 'unchecking the only active tool returns cursor to Hand' {
            $kit.RectBtn.IsChecked = $true
            $kit.RectBtn.IsChecked = $false
            Should-Be $kit.HighlightLayer.Cursor ([System.Windows.Input.Cursors]::Hand)
        }
    }

    Describe 'Drawing: highlight' {
        It 'produces an annotation with correct image-pixel coords at 1x zoom' {
            $kit.State.Annotations.Clear()
            & $kit.SetZoom 1.0
            $kit.HighlightBtn.IsChecked = $true
            $kit.State.ActiveColor = 'Yellow'

            & $kit.BeginDraw 'highlight' ([System.Windows.Point]::new(100, 150))
            & $kit.UpdateDraw              ([System.Windows.Point]::new(300, 350))
            & $kit.FinishDraw

            Should-Be $kit.State.Annotations.Count 1
            $a = $kit.State.Annotations[0]
            Should-Be $a.Kind  'Highlight'
            Should-Be $a.Color 'Yellow'
            Should-Be $a.Geometry.X 100
            Should-Be $a.Geometry.Y 150
            Should-Be $a.Geometry.Width 200
            Should-Be $a.Geometry.Height 200
            $kit.HighlightBtn.IsChecked = $false
        }
    }

    Describe 'Drawing: rect' {
        It 'produces a rect annotation' {
            $kit.State.Annotations.Clear()
            & $kit.SetZoom 1.0
            $kit.RectBtn.IsChecked = $true
            $kit.State.ActiveColor = 'Coral'

            & $kit.BeginDraw 'rect' ([System.Windows.Point]::new(50, 60))
            & $kit.UpdateDraw         ([System.Windows.Point]::new(200, 260))
            & $kit.FinishDraw

            Should-Be $kit.State.Annotations.Count 1
            $a = $kit.State.Annotations[0]
            Should-Be $a.Kind 'Rectangle'
            Should-Be $a.Color 'Coral'
            Should-Be $a.Geometry.Width 150
            Should-Be $a.Geometry.Height 200
            $kit.RectBtn.IsChecked = $false
        }
    }

    Describe 'Drawing: arrow' {
        It 'produces an arrow annotation with start+delta' {
            $kit.State.Annotations.Clear()
            & $kit.SetZoom 1.0
            $kit.ArrowBtn.IsChecked = $true
            $kit.State.ActiveColor = 'Blue'

            & $kit.BeginDraw 'arrow' ([System.Windows.Point]::new(100, 100))
            & $kit.UpdateDraw          ([System.Windows.Point]::new(400, 300))
            & $kit.FinishDraw

            Should-Be $kit.State.Annotations.Count 1
            $a = $kit.State.Annotations[0]
            Should-Be $a.Kind 'Arrow'
            Should-Be $a.Geometry.Start.X 100; Should-Be $a.Geometry.Start.Y 100
            Should-Be $a.Geometry.End.X 400; Should-Be $a.Geometry.End.Y 300
            $kit.ArrowBtn.IsChecked = $false
        }
        It 'discards arrows shorter than 6 canvas units' {
            $kit.State.Annotations.Clear()
            $kit.ArrowBtn.IsChecked = $true
            & $kit.BeginDraw 'arrow' ([System.Windows.Point]::new(100, 100))
            & $kit.UpdateDraw          ([System.Windows.Point]::new(102, 101))
            & $kit.FinishDraw
            Should-Be $kit.State.Annotations.Count 0
            $kit.ArrowBtn.IsChecked = $false
        }
    }

    Describe 'Drawing at zoom != 1 maps to image-pixel coords' {
        It 'at 2x zoom, canvas-pixel drag 100px=> 100 image pixels (Canvas is in natural coords)' {
            # The HighlightLayer is in image-pixel coords regardless of zoom
            # (LayoutTransform only affects rendering). So BeginDraw/UpdateDraw
            # positions in canvas space equal image pixels 1:1.
            $kit.State.Annotations.Clear()
            & $kit.SetZoom 2.0
            $kit.HighlightBtn.IsChecked = $true
            & $kit.BeginDraw 'highlight' ([System.Windows.Point]::new(10, 20))
            & $kit.UpdateDraw              ([System.Windows.Point]::new(110, 120))
            & $kit.FinishDraw
            $a = $kit.State.Annotations[0]
            Should-Be $a.Geometry.X 10
            Should-Be $a.Geometry.Y 20
            Should-Be $a.Geometry.Width 100
            Should-Be $a.Geometry.Height 100
            $kit.HighlightBtn.IsChecked = $false
        }
    }

    Describe 'Color palette' {
        It 'State.ActiveColor switching affects new annotations' {
            $kit.State.Annotations.Clear()
            & $kit.SetZoom 1.0
            $kit.RectBtn.IsChecked = $true
            foreach ($c in 'Yellow','Green','Violet','Cyan','Orange','Coral') {
                $kit.State.ActiveColor = $c
                & $kit.BeginDraw 'rect' ([System.Windows.Point]::new(10, 10))
                & $kit.UpdateDraw         ([System.Windows.Point]::new(100, 100))
                & $kit.FinishDraw
            }
            Should-Be $kit.State.Annotations.Count 6
            $colors = $kit.State.Annotations | ForEach-Object { $_.Color }
            $expected = @('Yellow','Green','Violet','Cyan','Orange','Coral')
            for ($i=0;$i -lt 6;$i++) { Should-Be $colors[$i] $expected[$i] }
            $kit.RectBtn.IsChecked = $false
        }
    }

    Describe 'Undo/Redo' {
        It 'undo removes most recent annotation' {
            $kit.State.Annotations.Clear()
            $kit.State.UndoStack.Clear()
            $kit.State.RedoStack.Clear()
            & $kit.SetZoom 1.0
            $kit.HighlightBtn.IsChecked = $true
            & $kit.BeginDraw 'highlight' ([System.Windows.Point]::new(10, 10))
            & $kit.UpdateDraw              ([System.Windows.Point]::new(100, 100))
            & $kit.FinishDraw
            & $kit.BeginDraw 'highlight' ([System.Windows.Point]::new(200, 200))
            & $kit.UpdateDraw              ([System.Windows.Point]::new(300, 300))
            & $kit.FinishDraw
            Should-Be $kit.State.Annotations.Count 2
            & $kit.Undo
            Should-Be $kit.State.Annotations.Count 1
            & $kit.Undo
            Should-Be $kit.State.Annotations.Count 0
            $kit.HighlightBtn.IsChecked = $false
        }
        It 'redo restores undone annotation' {
            & $kit.Redo
            Should-Be $kit.State.Annotations.Count 1
            & $kit.Redo
            Should-Be $kit.State.Annotations.Count 2
        }
    }

    Describe 'Extended annotation tools' {
        $resetTools = {
            $kit.State.Annotations.Clear()
            $kit.Context.UndoStack.Clear()
            $kit.Context.RedoStack.Clear()
            & $kit.SetSelectedAnnotation $null | Out-Null
            & $kit.SetZoom 1.0
            & $activateTool 'Select'
        }

        It 'the Rectangle split menu swaps the primary to Ellipse and draws one' {
            & $resetTools
            & $raiseClick $kit.SplitControls.RectangleEllipse.MenuItems['Ellipse']
            Should-Be $kit.SplitControls.RectangleEllipse.DefaultCommand 'Ellipse'
            Should-Be $kit.Context.ActiveTool 'RectangleEllipse'
            # The band reports the choice: glyph, label and check state.
            Should-Be $kit.SplitControls.RectangleEllipse.Label.Text 'Ellipse'
            Should-Be $kit.SplitControls.RectangleEllipse.Glyph.Text ([string][char]0xEA3A)
            Should-BeTrue $kit.SplitControls.RectangleEllipse.MenuItems['Ellipse'].IsChecked
            Should-BeFalse $kit.SplitControls.RectangleEllipse.MenuItems['Rectangle'].IsChecked

            & $kit.HandleMouseDown ([System.Windows.Point]::new(120,130)) `
                ([System.Windows.Point]::new(120,130))
            Should-Be $kit.State.DrawingTool 'ellipse'
            & $kit.UpdateDraw ([System.Windows.Point]::new(260,240))
            & $kit.FinishDraw
            Should-Be $kit.State.Annotations.Count 1
            $record = $kit.State.Annotations[0]
            Should-Be $record.Kind 'Ellipse'
            Should-Be $record.Geometry.Type 'Bounds'
            Should-Be $record.Geometry.X 120
            Should-Be $record.Geometry.Y 130
            Should-Be $record.Geometry.Width 140
            Should-Be $record.Geometry.Height 110
            # The ellipse reaches the canvas as an Ellipse, not a Rectangle.
            Should-Be (@($kit.AnnotationLayer.Children |
                Where-Object { $_ -is [System.Windows.Shapes.Ellipse] }).Count) 1

            & $raiseClick $kit.SplitControls.RectangleEllipse.MenuItems['Rectangle']
            Should-Be $kit.SplitControls.RectangleEllipse.DefaultCommand 'Rectangle'
            Should-Be $kit.SplitControls.RectangleEllipse.Label.Text 'Rectangle'
            & $resetTools
        }

        It 'the Arrow split menu swaps the primary to Line and draws a headless one' {
            & $resetTools
            & $raiseClick $kit.SplitControls.ArrowLine.MenuItems['Line']
            Should-Be $kit.SplitControls.ArrowLine.DefaultCommand 'Line'
            Should-Be $kit.SplitControls.ArrowLine.Label.Text 'Line'
            Should-Be $kit.SplitControls.ArrowLine.Glyph.Text ([string][char]0xE738)

            & $kit.HandleMouseDown ([System.Windows.Point]::new(300,300)) `
                ([System.Windows.Point]::new(300,300))
            Should-Be $kit.State.DrawingTool 'line'
            & $kit.UpdateDraw ([System.Windows.Point]::new(500,420))
            & $kit.FinishDraw
            Should-Be $kit.State.Annotations.Count 1
            $record = $kit.State.Annotations[0]
            Should-Be $record.Kind 'Line'
            Should-Be $record.Geometry.Type 'Line'
            Should-Be $record.Geometry.Start.X 300
            Should-Be $record.Geometry.End.Y 420
            # No arrowhead visual: only Arrow gets the Role='ArrowHead' polygon.
            Should-Be (@($kit.AnnotationLayer.Children | Where-Object {
                $null -ne $_.Tag -and $_.Tag.Role -eq 'ArrowHead' }).Count) 0

            & $raiseClick $kit.SplitControls.ArrowLine.MenuItems['Arrow']
            Should-Be $kit.SplitControls.ArrowLine.DefaultCommand 'Arrow'
            & $resetTools
        }

        It 'Pen collects a min-distance-filtered path and moves as a whole' {
            & $resetTools
            & $activateTool 'Pen'
            Should-Be $kit.Context.ActiveTool 'Pen'
            & $kit.HandleMouseDown ([System.Windows.Point]::new(200,200)) `
                ([System.Windows.Point]::new(200,200))
            Should-Be $kit.State.DrawingTool 'pen'
            # The middle sample is one pixel from the previous one, so the
            # min-distance filter must drop it.
            foreach ($sample in @(@(210,200), @(210,201), @(230,220), @(250,200))) {
                & $kit.UpdateDraw ([System.Windows.Point]::new($sample[0],$sample[1]))
            }
            & $kit.FinishDraw
            Should-Be $kit.State.Annotations.Count 1
            $record = $kit.State.Annotations[0]
            Should-Be $record.Kind 'Pen'
            Should-Be $record.Geometry.Type 'Points'
            Should-Be (@($record.Geometry.Points).Count) 4
            Should-Be (($record.Geometry.Points | ForEach-Object { "$($_.X),$($_.Y)" }) -join ' ') `
                '200,200 210,200 230,220 250,200'
            Should-Be (@($kit.AnnotationLayer.Children |
                Where-Object { $_ -is [System.Windows.Shapes.Polyline] }).Count) 1
            # Hit-testing runs against the segments, so a point on the stroke
            # between vertices still selects it.
            Should-Be (& $kit.FindAt 220 210) 0

            & $activateTool 'Select'
            & $kit.BeginSelectGesture ([System.Windows.Point]::new(220,210))
            & $kit.UpdateSelectGesture ([System.Windows.Point]::new(250,230))
            & $kit.CompleteSelectGesture
            $moved = $kit.State.Annotations[0]
            Should-Be (($moved.Geometry.Points | ForEach-Object { "$($_.X),$($_.Y)" }) -join ' ') `
                '230,220 240,220 260,240 280,220'
            & $resetTools
        }

        It 'Steps places auto-numbered badges and renumbers after delete and undo' {
            & $resetTools
            & $activateTool 'Steps'
            Should-Be $kit.Context.ActiveTool 'Steps'
            & $kit.HandleMouseDown ([System.Windows.Point]::new(200,200)) `
                ([System.Windows.Point]::new(200,200))
            Should-BeFalse $kit.State.Drawing
            Should-Be $kit.State.Annotations.Count 1
            $first = $kit.State.Annotations[0]
            Should-Be $first.Kind 'Step'
            Should-Be $first.Geometry.Type 'StepBounds'
            # Default stroke width 3 lands on the 28 px floor, centred on the click.
            Should-Be $first.Geometry.Width 28
            Should-Be $first.Geometry.Height 28
            Should-Be $first.Geometry.X 186
            Should-Be $first.Geometry.Y 186

            & $kit.PlaceStep ([System.Windows.Point]::new(300,200)) | Out-Null
            & $kit.PlaceStep ([System.Windows.Point]::new(400,200)) | Out-Null
            Should-Be $kit.State.Annotations.Count 3
            $numbers = { (@(Get-SnipStepNumbering -Annotations $kit.State.Annotations) |
                ForEach-Object Number) -join ',' }
            Should-Be (& $numbers) '1,2,3'
            $badges = @($kit.AnnotationLayer.Children |
                Where-Object { $_ -is [System.Windows.Controls.Border] })
            Should-Be $badges.Count 3
            Should-Be (($badges | ForEach-Object { $_.Child.Text }) -join ',') '1,2,3'

            $secondId = [string]$kit.State.Annotations[1].Id
            & $kit.SetSelectedAnnotation $secondId | Out-Null
            & $kit.Context.DeleteSelection
            Should-Be $kit.State.Annotations.Count 2
            # The survivor that used to be 3 becomes 2 without being rewritten.
            Should-Be (& $numbers) '1,2'
            Should-Be (($kit.AnnotationLayer.Children |
                Where-Object { $_ -is [System.Windows.Controls.Border] } |
                ForEach-Object { $_.Child.Text }) -join ',') '1,2'

            & $kit.Undo
            Should-Be $kit.State.Annotations.Count 3
            Should-Be (& $numbers) '1,2,3'
            Should-Be (($kit.AnnotationLayer.Children |
                Where-Object { $_ -is [System.Windows.Controls.Border] } |
                ForEach-Object { $_.Child.Text }) -join ',') '1,2,3'

            # A badge moves like any other bounded annotation.
            & $activateTool 'Select'
            & $kit.SetSelectedAnnotation ([string]$kit.State.Annotations[0].Id) | Out-Null
            & $kit.BeginSelectGesture ([System.Windows.Point]::new(200,200))
            & $kit.UpdateSelectGesture ([System.Windows.Point]::new(240,230))
            & $kit.CompleteSelectGesture
            Should-Be $kit.State.Annotations[0].Geometry.X 226
            Should-Be $kit.State.Annotations[0].Geometry.Y 216
            & $resetTools
        }

        It 'Blur and Pixelate obscure the source pixels they cover on export' {
            foreach ($case in @(
                [pscustomobject]@{ Option='Blur'; Tool='blur'; Kind='Blur' },
                [pscustomobject]@{ Option='Pixelate'; Tool='pixelate'; Kind='Pixelate' })) {
                & $resetTools
                & $raiseClick $kit.SplitControls.BlurPixelate.MenuItems[$case.Option]
                Should-Be $kit.SplitControls.BlurPixelate.DefaultCommand $case.Option
                Should-Be $kit.Context.ActiveTool 'BlurPixelate'

                # The region straddles the orange/slate edge at x=500, so any
                # honest obscuring changes pixels near it.
                & $kit.HandleMouseDown ([System.Windows.Point]::new(460,150)) `
                    ([System.Windows.Point]::new(460,150))
                Should-Be $kit.State.DrawingTool $case.Tool
                & $kit.UpdateDraw ([System.Windows.Point]::new(560,250))
                & $kit.FinishDraw
                Should-Be $kit.State.Annotations.Count 1
                $record = $kit.State.Annotations[0]
                Should-Be $record.Kind $case.Kind
                Should-Be $record.Geometry.Type 'Bounds'
                Should-Be $record.Geometry.X 460
                Should-Be $record.Geometry.Width 100

                # The preview shows the capture's own pixels, effect applied.
                $visual = @($kit.AnnotationLayer.Children | Where-Object {
                    $null -ne $_.Tag -and $_.Tag.Id -eq $record.Id })[0]
                Should-BeTrue ($visual -is [System.Windows.Controls.Canvas])
                Should-BeTrue $visual.ClipToBounds
                $image = $visual.Children[0]
                Should-BeTrue ($image -is [System.Windows.Controls.Image])
                # Both modes reduce then re-enlarge the cropped source; only
                # the scaling mode on the way back up differs.
                Should-BeTrue ($image.Source -is
                    [System.Windows.Media.Imaging.TransformedBitmap])
                Should-BeTrue ($image.Source.Source -is
                    [System.Windows.Media.Imaging.CroppedBitmap])
                Should-Be ([System.Windows.Media.RenderOptions]::GetBitmapScalingMode($image)) `
                    $(if ($case.Kind -eq 'Pixelate') {
                        [System.Windows.Media.BitmapScalingMode]::NearestNeighbor
                    } else {
                        [System.Windows.Media.BitmapScalingMode]::Fant
                    })
                # No Effect: RenderTargetBitmap ignores those, and a blur effect
                # would smear outside the region it is meant to cover.
                Should-Be $image.Effect $null

                $flat = & $kit.Flatten
                try {
                    # Both modes must rewrite the pixels straddling the edge.
                    # Pixelate only disturbs the block the edge falls in, so the
                    # assertion counts a run rather than naming exact pixels.
                    $changed = 0
                    for ($x = 460; $x -lt 560; $x++) {
                        if ($flat.GetPixel($x,200).ToArgb() -ne
                            $kit.Bitmap.GetPixel($x,200).ToArgb()) { $changed++ }
                    }
                    Should-BeTrue ($changed -ge 5)
                    Should-BeTrue ($flat.GetPixel(499,200).ToArgb() -ne
                        $kit.Bitmap.GetPixel(499,200).ToArgb())
                    # Nothing outside the region may move.
                    foreach ($probe in @(@(300,200), @(700,600), @(459,149))) {
                        Should-Be ($flat.GetPixel($probe[0],$probe[1]).ToArgb()) `
                            ($kit.Bitmap.GetPixel($probe[0],$probe[1]).ToArgb())
                    }
                } finally {
                    if ($flat -ne $kit.Bitmap) { $flat.Dispose() }
                }
            }
            & $raiseClick $kit.SplitControls.BlurPixelate.MenuItems['Blur']
            & $resetTools
        }

        It 'Crop is reachable from the band and lists Aspect, Apply and Reset' {
            & $resetTools
            & $activateTool 'Crop'
            Should-Be $kit.Context.ActiveTool 'Crop'
            Should-Be (($kit.PropertyState.Visible) -join ',') 'Aspect,Apply,Reset'
            Should-Be $kit.PropertyState.Tool 'Crop'
            foreach ($name in @('Aspect','Apply','Reset')) {
                Should-BeTrue ($null -ne $kit.Context.PropertyControls[$name])
            }
            foreach ($preset in @($kit.Context.PropertyControls.Aspect.MenuItems.Values)) {
                Should-BeTrue ($preset -is [System.Windows.Controls.Primitives.ToggleButton])
            }
            Should-Be (($kit.Context.PropertyControls.Aspect.MenuItems.Keys) -join ',') `
                'Free,Original,1:1,4:3,16:9'
            # The band's Crop button drives the same draft mode the editor already had.
            & $kit.BeginCropDraft ([System.Windows.Point]::new(120,120))
            & $kit.UpdateCropDraft ([System.Windows.Point]::new(400,320))
            & $kit.ApplyCropDraft
            Should-BeTrue ($null -ne $kit.Context.CropRectangle)
            & $kit.ResetCrop
            Should-Be $kit.Context.CropRectangle $null
            & $resetTools
        }

        It 'the property row, not a constant, sets a new annotation width and opacity' {
            & $resetTools
            $toolState = $kit.Context.ToolProperties.RectangleEllipse
            $originalWidth = $toolState.Width
            $originalOpacity = $toolState.Opacity
            $originalFill = $toolState.Fill
            try {
                $toolState.Width = 9.0
                $toolState.Opacity = 0.5
                $toolState.Fill = $true
                & $activateTool 'RectangleEllipse'
                & $kit.HandleMouseDown ([System.Windows.Point]::new(600,120)) `
                    ([System.Windows.Point]::new(600,120))
                & $kit.UpdateDraw ([System.Windows.Point]::new(700,220))
                & $kit.FinishDraw
                $record = $kit.State.Annotations[0]
                Should-Be $record.StrokeWidth 9.0
                Should-Be $record.Opacity 0.5
                Should-BeTrue ([bool]$record.Properties.Fill)
                $shape = @($kit.AnnotationLayer.Children | Where-Object {
                    $null -ne $_.Tag -and $_.Tag.Id -eq $record.Id })[0]
                Should-Be $shape.StrokeThickness 9.0
                Should-BeTrue ($null -ne $shape.Fill)
            } finally {
                $toolState.Width = $originalWidth
                $toolState.Opacity = $originalOpacity
                $toolState.Fill = $originalFill
            }
            # Restored defaults produce the Darkroom highlight record: yellow at 50 %.
            & $resetTools
            $kit.HighlightBtn.IsChecked = $true
            & $kit.BeginDraw 'highlight' ([System.Windows.Point]::new(20,20))
            & $kit.UpdateDraw ([System.Windows.Point]::new(120,120))
            & $kit.FinishDraw
            $highlight = $kit.State.Annotations[0]
            Should-Be $highlight.StrokeWidth 1.5
            Should-Be ([int][math]::Round(255.0 * $highlight.Opacity)) 128
            Should-Be $highlight.Color 'Yellow'
            $kit.HighlightBtn.IsChecked = $false
            & $resetTools
        }
    }

    Describe 'Find-AnnotationAt hit test' {
        It 'returns the topmost annotation under a canvas point' {
            $kit.State.Annotations.Clear()
            & $kit.SetZoom 1.0
            # Draw two rects: one at (10,10)-(100,100), one at (200,200)-(300,300).
            $kit.RectBtn.IsChecked = $true
            & $kit.BeginDraw 'rect' ([System.Windows.Point]::new(10,10))
            & $kit.UpdateDraw         ([System.Windows.Point]::new(100,100))
            & $kit.FinishDraw
            & $kit.BeginDraw 'rect' ([System.Windows.Point]::new(200,200))
            & $kit.UpdateDraw         ([System.Windows.Point]::new(300,300))
            & $kit.FinishDraw
            $kit.RectBtn.IsChecked = $false

            # Coords in canvas space == image space at 1x zoom
            $idx = & $kit.FindAt 50 50
            Should-Be $idx 0
            $idx = & $kit.FindAt 250 250
            Should-Be $idx 1
            $idx = & $kit.FindAt 500 500
            Should-Be $idx -1
        }
    }

    Describe 'Get-FlattenedBitmap' {
        It 'returns a System.Drawing.Bitmap of the full source size with no crop' {
            $kit.State.Annotations.Clear()
            & $kit.SetZoom 1.0
            Should-Be $kit.Context.CropRectangle $null
            $kit.HighlightBtn.IsChecked = $true
            & $kit.BeginDraw 'highlight' ([System.Windows.Point]::new(10,10))
            & $kit.UpdateDraw              ([System.Windows.Point]::new(100,100))
            & $kit.FinishDraw
            $kit.HighlightBtn.IsChecked = $false

            $flat = & $kit.Flatten
            Should-BeTrue ($flat -is [System.Drawing.Bitmap])
            Should-Be $flat.Width  1200
            Should-Be $flat.Height 800
            if ($flat -ne $kit.Bitmap) { $flat.Dispose() }
        }
        It 'returns the crop size with a crop applied and the full size after Reset' {
            $flat = $null
            try {
                & $clearCanvasContent
                & $activateTool 'Crop'
                & $raiseCanvasDrag ([System.Windows.Point]::new(200,150)) `
                    @([System.Windows.Point]::new(500,400)) `
                    ([System.Windows.Point]::new(840,630))
                & $invokePropertyEntry $kit.Context.PropertyControls.Apply
                $applied = $kit.Context.CropRectangle
                Should-Be $applied.Width 640
                Should-Be $applied.Height 480

                # No annotations plus a crop must still allocate a fresh bitmap,
                # never hand back the shared source.
                Should-Be $kit.Context.Annotations.Count 0
                $flat = & $kit.Flatten
                Should-BeFalse ([object]::ReferenceEquals($flat,$kit.Bitmap))
                Should-Be $flat.Width 640
                Should-Be $flat.Height 480
                # (200,150) in source coords is inside the orange rectangle at
                # (100,100,400,300); it lands at the crop-local origin.
                Should-Be $flat.GetPixel(0,0).ToArgb() `
                    $kit.Bitmap.GetPixel(200,150).ToArgb()
                Should-Be $flat.GetPixel(639,479).ToArgb() `
                    $kit.Bitmap.GetPixel(839,629).ToArgb()
                $flat.Dispose(); $flat = $null

                & $invokePropertyEntry $kit.Context.PropertyControls.Reset
                Should-Be $kit.Context.CropRectangle $null
                $flat = & $kit.Flatten
                Should-BeTrue ([object]::ReferenceEquals($flat,$kit.Bitmap))
                Should-Be $flat.Width 1200
                Should-Be $flat.Height 800
            } finally {
                if ($null -ne $flat -and
                    -not [object]::ReferenceEquals($flat,$kit.Bitmap)) {
                    $flat.Dispose()
                }
                if ($null -ne $kit.Context.CropRectangle) {
                    & $invokePropertyEntry $kit.Context.PropertyControls.Reset
                }
                & $clearCanvasContent
            }
        }
        It 'rebases an annotation drawn inside the crop to the crop-local offset' {
            $full = $null
            $cropped = $null
            try {
                & $clearCanvasContent
                $kit.HighlightBtn.IsChecked = $true
                & $kit.BeginDraw 'highlight' ([System.Windows.Point]::new(300,250))
                & $kit.UpdateDraw ([System.Windows.Point]::new(400,350))
                & $kit.FinishDraw
                $kit.HighlightBtn.IsChecked = $false
                Should-Be $kit.Context.Annotations.Count 1

                # Uncropped reference: the annotation is painted at (350,300)
                # in source coordinates and differs from the raw capture there.
                $full = & $kit.Flatten
                Should-Be $full.Width 1200
                $paintedArgb = $full.GetPixel(350,300).ToArgb()
                $backgroundArgb = $full.GetPixel(290,240).ToArgb()
                Should-BeFalse ($paintedArgb -eq
                    $kit.Bitmap.GetPixel(350,300).ToArgb())

                & $activateTool 'Crop'
                & $raiseCanvasDrag ([System.Windows.Point]::new(200,150)) `
                    @([System.Windows.Point]::new(500,400)) `
                    ([System.Windows.Point]::new(840,630))
                & $invokePropertyEntry $kit.Context.PropertyControls.Apply
                Should-Be $kit.Context.CropRectangle.X 200
                Should-Be $kit.Context.CropRectangle.Y 150

                $cropped = & $kit.Flatten
                Should-Be $cropped.Width 640
                Should-Be $cropped.Height 480
                # Source (350,300) is crop-local (150,150); the annotation
                # pixel must survive the crop unchanged at that offset.
                Should-Be $cropped.GetPixel(150,150).ToArgb() $paintedArgb
                # Just outside the annotation, source (290,240) -> local (90,90).
                Should-Be $cropped.GetPixel(90,90).ToArgb() $backgroundArgb
            } finally {
                foreach ($bitmap in @($full,$cropped)) {
                    if ($null -ne $bitmap -and
                        -not [object]::ReferenceEquals($bitmap,$kit.Bitmap)) {
                        $bitmap.Dispose()
                    }
                }
                if ($null -ne $kit.Context.CropRectangle) {
                    & $invokePropertyEntry $kit.Context.PropertyControls.Reset
                }
                & $clearCanvasContent
            }
        }
    }

    Describe 'Export matches the editor' {
        It 'strokes rectangles and ellipses inside their bounds like WPF does' {
            $flat = $null
            try {
                & $clearCanvasContent
                # A 10 px red outline on the slate background at (600,420,80,60).
                $record = New-SnipAnnotation -Kind Rectangle -Geometry ([pscustomobject]@{
                    Type='Bounds'; X=600; Y=420; Width=80; Height=60
                }) -Color Red -StrokeWidth 10 -Opacity 1 -Properties ([ordered]@{}) -Z 1
                $kit.Context.Annotations.Add($record) | Out-Null
                & $kit.Render
                $flat = & $kit.Flatten
                $slate = $kit.Bitmap.GetPixel(590,450).ToArgb()
                # Outside the bounds stays untouched: GDI+ used to centre the pen
                # on the bounds and paint half the stroke out here.
                Should-Be $flat.GetPixel(598,450).ToArgb() $slate
                Should-Be $flat.GetPixel(599,450).ToArgb() $slate
                Should-Be $flat.GetPixel(640,418).ToArgb() $slate
                Should-Be $flat.GetPixel(681,450).ToArgb() $slate
                # The stroke itself sits inside the bounds...
                $inside = $flat.GetPixel(604,450)
                Should-BeTrue ($inside.R -gt 200 -and $inside.G -lt 120 -and $inside.B -lt 120)
                # ...and stops a full stroke width in.
                Should-Be $flat.GetPixel(615,450).ToArgb() $slate
            } finally {
                if ($null -ne $flat -and -not [object]::ReferenceEquals($flat,$kit.Bitmap)) {
                    $flat.Dispose()
                }
                & $clearCanvasContent
            }
        }

        It 'obscures the capture under Blur on export exactly as the editor shows it' {
            $flat = $null
            try {
                & $clearCanvasContent
                # An opaque highlight beneath a blur on uniform slate. The editor
                # crops the original capture for the blur visual, so the region
                # shows slate; export used to blur the composed blue instead.
                $under = New-SnipAnnotation -Kind Highlight -Geometry ([pscustomobject]@{
                    Type='Bounds'; X=560; Y=420; Width=100; Height=60
                }) -Color Blue -StrokeWidth 1 -Opacity 1 -Properties ([ordered]@{}) -Z 1
                $blur = New-SnipAnnotation -Kind Blur -Geometry ([pscustomobject]@{
                    Type='Bounds'; X=560; Y=420; Width=100; Height=60
                }) -Color Yellow -StrokeWidth 3 -Opacity 1 -Properties ([ordered]@{}) -Z 2
                $kit.Context.Annotations.Add($under) | Out-Null
                $kit.Context.Annotations.Add($blur) | Out-Null
                & $kit.Render
                $visual = @($kit.AnnotationLayer.Children | Where-Object {
                    $null -ne $_.Tag -and $_.Tag.Id -eq $blur.Id })[0]
                Should-BeTrue ($visual.Children[0].Source.Source -is
                    [System.Windows.Media.Imaging.CroppedBitmap])
                Should-BeTrue ([object]::ReferenceEquals(
                    $visual.Children[0].Source.Source.Source, $kit.Context.BitmapSource))

                $flat = & $kit.Flatten
                $slate = $kit.Bitmap.GetPixel(610,450).ToArgb()
                Should-Be $flat.GetPixel(610,450).ToArgb() $slate
                Should-Be $flat.GetPixel(600,440).ToArgb() $slate
                # Nothing outside the shared bounds moves.
                Should-Be $flat.GetPixel(555,450).ToArgb() $kit.Bitmap.GetPixel(555,450).ToArgb()
            } finally {
                if ($null -ne $flat -and -not [object]::ReferenceEquals($flat,$kit.Bitmap)) {
                    $flat.Dispose()
                }
                & $clearCanvasContent
            }
        }
    }

    Describe 'Tool interlock after drawing' {
        It 'drawing with highlight then switching to rect preserves existing annotation' {
            $kit.State.Annotations.Clear()
            $kit.HighlightBtn.IsChecked = $true
            & $kit.BeginDraw 'highlight' ([System.Windows.Point]::new(10,10))
            & $kit.UpdateDraw              ([System.Windows.Point]::new(60,60))
            & $kit.FinishDraw
            $kit.RectBtn.IsChecked = $true
            Should-Be $kit.State.Annotations.Count 1
            Should-Be $kit.State.Annotations[0].Kind 'Highlight'
            $kit.RectBtn.IsChecked = $false
        }
    }

    Describe 'Text tool' {
        It 'OpenText creates a TextBox and adds it to HighlightLayer' {
            $kit.State.Annotations.Clear()
            $kit.TextBtn.IsChecked = $true
            & $kit.SetZoom 1.0
            $before = $kit.HighlightLayer.Children.Count
            $tb = & $kit.OpenText ([System.Windows.Point]::new(150, 200))
            Should-BeTrue ($tb -is [System.Windows.Controls.TextBox])
            Should-Be $kit.HighlightLayer.Children.Count ($before + 1)
            Should-BeTrue $kit.State.EditingText
        }
        It 'committing empty text removes the box without adding an annotation' {
            $tb = $kit.HighlightLayer.Children | Where-Object { $_ -is [System.Windows.Controls.TextBox] } | Select-Object -First 1
            Should-BeTrue ($tb -ne $null)
            $tb.Text = ''
            & $tb.Tag
            Should-BeFalse $kit.State.EditingText
            Should-Be $kit.State.Annotations.Count 0
        }
        It 'committing typed text appends a text annotation at image-pixel coords' {
            $kit.State.Annotations.Clear()
            $kit.TextBtn.IsChecked = $true
            & $kit.SetZoom 1.0
            $tb = & $kit.OpenText ([System.Windows.Point]::new(120, 340))
            $tb.Text = 'hello'
            & $tb.Tag
            Should-BeFalse $kit.State.EditingText
            Should-Be $kit.State.Annotations.Count 1
            $a = $kit.State.Annotations[0]
            Should-Be $a.Kind 'Text'
            Should-Be $a.Properties.Text 'hello'
            Should-Be $a.Geometry.X 120
            Should-Be $a.Geometry.Y 340
            Should-Be $a.Properties.FontSize 18
            $kit.TextBtn.IsChecked = $false
        }
        It 'PickColor while editing text updates TextBox foreground live and commit uses new color' {
            $kit.State.Annotations.Clear()
            & $kit.PickColor 'Yellow'
            $kit.TextBtn.IsChecked = $true
            & $kit.SetZoom 1.0
            $tb = & $kit.OpenText ([System.Windows.Point]::new(200, 200))
            # Now simulate user picking Red from the palette mid-typing
            & $kit.PickColor 'Coral'
            $expectedRed = $kit.Palette['Coral']
            $actual = $tb.Foreground.Color
            if ($actual.R -ne $expectedRed.R -or $actual.G -ne $expectedRed.G -or $actual.B -ne $expectedRed.B) {
                throw "TextBox foreground after PickColor Red: RGB($($actual.R),$($actual.G),$($actual.B))"
            }
            # State ActiveColor should be Red
            Should-Be $kit.State.ActiveColor 'Coral'
            # Commit with typed text; annotation should be Red
            $tb.Text = 'live-color'
            & $tb.Tag
            Should-Be $kit.State.Annotations[0].Color 'Coral'
            $kit.TextBtn.IsChecked = $false
        }
        It 'Render-Annotations applies annotation.Color to the TextBlock foreground (right-click color change)' {
            $kit.State.Annotations.Clear()
            $kit.State.ActiveColor = 'Yellow'
            $kit.TextBtn.IsChecked = $true
            & $kit.SetZoom 1.0
            $tb = & $kit.OpenText ([System.Windows.Point]::new(100, 100))
            $tb.Text = 'initial'
            & $tb.Tag
            Should-Be $kit.State.Annotations.Count 1
            # Simulate right-click → pick Red from context menu → mutate + re-render
            $kit.State.Annotations[0].Color = 'Coral'
            & $kit.Render
            $rendered = $kit.AnnotationLayer.Children | Where-Object { $_ -is [System.Windows.Controls.TextBlock] } | Select-Object -First 1
            Should-BeTrue ($rendered -ne $null)
            $expected = $kit.Palette['Coral']
            $actual = $rendered.Foreground.Color
            if ($actual.R -ne $expected.R -or $actual.G -ne $expected.G -or $actual.B -ne $expected.B) {
                throw "Rendered text foreground RGB($($actual.R),$($actual.G),$($actual.B)) != expected RGB($($expected.R),$($expected.G),$($expected.B))"
            }
            $kit.TextBtn.IsChecked = $false
        }
        It 'uses the current ActiveColor at click time (not a frozen default)' {
            foreach ($c in 'Yellow','Green','Violet','Cyan','Orange','Coral') {
                $kit.State.Annotations.Clear()
                $kit.State.EditingText = $false
                $kit.State.ActiveColor = $c
                $kit.TextBtn.IsChecked = $true
                & $kit.SetZoom 1.0
                $tb = & $kit.OpenText ([System.Windows.Point]::new(50, 50))
                # Verify TextBox foreground matches palette color
                $expected = $kit.Palette[$c]
                $actual = $tb.Foreground.Color
                if ($actual.R -ne $expected.R -or $actual.G -ne $expected.G -or $actual.B -ne $expected.B) {
                    throw "TextBox Foreground for $c expected RGB($($expected.R),$($expected.G),$($expected.B)) got RGB($($actual.R),$($actual.G),$($actual.B))"
                }
                $tb.Text = "text-$c"
                & $tb.Tag
                Should-Be $kit.State.Annotations[0].Color $c
                Should-Be $kit.State.Annotations[0].Properties.Text "text-$c"
            }
            $kit.TextBtn.IsChecked = $false
        }
        It 'text annotation at 2x zoom maps to image pixel coords correctly' {
            $kit.State.Annotations.Clear()
            $kit.TextBtn.IsChecked = $true
            & $kit.SetZoom 2.0
            $tb = & $kit.OpenText ([System.Windows.Point]::new(50, 100))
            $tb.Text = 'zoomed'
            & $tb.Tag
            $a = $kit.State.Annotations[0]
            # Canvas coords == image pixels (LayoutTransform only affects render).
            # Bounds.Scale is always 1.0 in this design, so FontSize stays 18.
            Should-Be $a.Geometry.X 50
            Should-Be $a.Geometry.Y 100
            Should-Be $a.Properties.FontSize 18
            $kit.TextBtn.IsChecked = $false
        }
    }

    Describe 'Full click dispatch via HandleMouseDown' {
        It 'click with no tool active starts pan' {
            $kit.State.Panning = $false
            & $activateTool 'Highlight'
            $peer = [System.Windows.Automation.Peers.ToggleButtonAutomationPeer]::new(
                $kit.HighlightBtn)
            $provider = $peer.GetPattern(
                [System.Windows.Automation.Peers.PatternInterface]::Toggle)
            ([System.Windows.Automation.Provider.IToggleProvider]$provider).Toggle()
            Should-Be $kit.Context.ActiveTool $null
            $sv = [System.Windows.Point]::new(100, 100)
            $hl = [System.Windows.Point]::new(100, 100)
            & $kit.HandleMouseDown $hl $sv
            Should-BeTrue $kit.State.Panning
            & $kit.EndPan
        }
        It 'click with Highlight active begins a draft rectangle' {
            $kit.State.Annotations.Clear()
            $kit.HighlightBtn.IsChecked = $true
            $countBefore = $kit.HighlightLayer.Children.Count
            & $kit.HandleMouseDown ([System.Windows.Point]::new(100, 100)) ([System.Windows.Point]::new(100, 100))
            Should-BeTrue $kit.State.Drawing
            Should-Be $kit.State.DrawingTool 'highlight'
            & $kit.FinishDraw
            $kit.HighlightBtn.IsChecked = $false
        }
        It 'click with Text active opens a TextBox (real dispatch path)' {
            $kit.State.Annotations.Clear()
            $kit.State.EditingText = $false
            $kit.TextBtn.IsChecked = $true
            $countBefore = @($kit.HighlightLayer.Children | Where-Object { $_ -is [System.Windows.Controls.TextBox] }).Count
            & $kit.HandleMouseDown ([System.Windows.Point]::new(300, 300)) ([System.Windows.Point]::new(300, 300))
            Should-BeTrue $kit.State.EditingText
            $countAfter = @($kit.HighlightLayer.Children | Where-Object { $_ -is [System.Windows.Controls.TextBox] }).Count
            Should-Be $countAfter ($countBefore + 1)
            # Commit the new text box so state is clean
            $tb = $kit.HighlightLayer.Children | Where-Object { $_ -is [System.Windows.Controls.TextBox] } | Select-Object -Last 1
            $tb.Text = 'click-text'
            & $tb.Tag
            Should-Be $kit.State.Annotations.Count 1
            Should-Be $kit.State.Annotations[0].Kind 'Text'
            Should-Be $kit.State.Annotations[0].Properties.Text 'click-text'
            $kit.TextBtn.IsChecked = $false
        }
        It 'click outside image bounds is ignored' {
            $kit.State.Annotations.Clear()
            $kit.HighlightBtn.IsChecked = $true
            # Bitmap is 1200x800, so (-50,-50) is out of bounds
            & $kit.HandleMouseDown ([System.Windows.Point]::new(-50, -50)) ([System.Windows.Point]::new(-50, -50))
            Should-BeFalse $kit.State.Drawing
            $kit.HighlightBtn.IsChecked = $false
        }
        It 'click while EditingText is ignored (no tool dispatch)' {
            $kit.State.EditingText = $true
            $kit.HighlightBtn.IsChecked = $true
            & $kit.HandleMouseDown ([System.Windows.Point]::new(10, 10)) ([System.Windows.Point]::new(10, 10))
            Should-BeFalse $kit.State.Drawing
            $kit.State.EditingText = $false
            $kit.HighlightBtn.IsChecked = $false
        }
    }

    Describe 'Pan does not fire when a tool is active (integration logic)' {
        It 'BeginDraw while tool active, no pan state set' {
            $kit.State.Annotations.Clear()
            $kit.RectBtn.IsChecked = $true
            Should-BeFalse $kit.State.Panning
            & $kit.BeginDraw 'rect' ([System.Windows.Point]::new(10,10))
            & $kit.UpdateDraw         ([System.Windows.Point]::new(50,50))
            & $kit.FinishDraw
            Should-BeFalse $kit.State.Panning
            Should-Be $kit.State.Annotations.Count 1
            $kit.RectBtn.IsChecked = $false
        }
    }

}

# Summary
$pass = @($script:Results | Where-Object Pass).Count
$fail = @($script:Results | Where-Object { -not $_.Pass }).Count
Write-Host ''
$color = if ($fail -eq 0) { 'Green' } else { 'Red' }
Write-Host "Total: $($script:Results.Count)  |  Pass: $pass  |  Fail: $fail" -ForegroundColor $color

if ($fail -gt 0) { exit 1 } else { exit 0 }
