#requires -Version 7.5
<#
    SnipIT — professional snipping tool for Windows 11
    Pure PowerShell 7.5+ on .NET 9. No admin. No external dependencies.

    Capture modes:
      Smart    Hover-highlight a window or drag a region, with a magnifier loupe
      Full     The whole virtual desktop across every display
      Window   The active (foreground) window
      Display  A single monitor, picked from the live display list
      Delayed  Smart after 3 / 5 / 10 seconds, or Full / Window after 3 seconds

    Hotkey:
      Ctrl+Alt+Shift+Q  Smart capture (default binding; rebindable in Settings)

    Tray menu: Smart capture / Full desktop / Active window / Display >
      Delay capture > / Settings / Edge-reveal widget / Open snips folder /
      About SnipIT / Uninstall / Exit

    Only one instance runs per Windows session; a second launch reports that and exits.

    Run with -CoreOnly to dot-source cross-platform logic/contracts (used by tests).
#>
param([switch]$CoreOnly)

# WPF needs a single-threaded apartment. A launch without -Sta starts the script
# again with it before doing anything else, since all of it would be thrown away.
if (-not $CoreOnly -and $IsWindows -and
    [System.Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    $entryPath = Get-Variable -Name SnipEntryPath -Scope Script -ValueOnly -ErrorAction Ignore
    if (-not $entryPath) { $entryPath = $PSCommandPath }
    # Quoted: Start-Process joins the arguments with spaces as they are.
    Start-Process -FilePath ([Environment]::ProcessPath) -WindowStyle Hidden -ArgumentList @(
        '-Sta', '-NoProfile', '-WindowStyle', 'Hidden', '-File', "`"$entryPath`"")
    return
}

#region Native code (C#) =======================================================
# Every C# type SnipIT uses, compiled in memory by one Add-Type. Each compile
# pays a fixed cost on top of its source, and the first one in a process also
# loads the Roslyn compiler, so one merged compile is less than half the price
# of one per type. Nothing is written to disk.
# Each part keeps its own using directives; Get-SnipNativeSource hoists them
# into one header. To add C#, put its here-string in this region and add its
# variable to $script:SnipNativeSources at the end of the region.

# Deliberately minimal: this type exists only so the awareness request in the
# DPI region below can run before any real UI assembly is loaded.
$script:SnipDpiBootstrapSource = @'
using System;
using System.Runtime.InteropServices;

// Deliberately minimal: this type exists only so the awareness request can run
// before any real UI assembly is loaded. Everything else lives in [Native].
public static class SnipDpiBootstrap {
    [DllImport("user32.dll")]
    public static extern bool SetProcessDpiAwarenessContext(IntPtr value);
    [DllImport("user32.dll")]
    public static extern IntPtr GetThreadDpiAwarenessContext();
    [DllImport("user32.dll")]
    public static extern int GetAwarenessFromDpiAwarenessContext(IntPtr value);
    [DllImport("shcore.dll")]
    public static extern int GetProcessDpiAwareness(IntPtr process, out int awareness);
    public static readonly IntPtr PerMonitorAwareV2 = new IntPtr(-4);
}
'@

$script:SnipConsoleHiderSource = @'
using System;
using System.Runtime.InteropServices;
public static class ConsoleHider {
    [DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
    [DllImport("user32.dll")]   public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
}
'@

$script:SnipNativeMethodsSource = @'
using System;
using System.Runtime.InteropServices;
using System.Drawing;

public static class Native {
    // DPI awareness
    [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr value);
    public static readonly IntPtr DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 = new IntPtr(-4);

    // Hotkey
    [DllImport("user32.dll")] public static extern bool RegisterHotKey(IntPtr hWnd, int id, uint fsModifiers, uint vk);
    [DllImport("user32.dll")] public static extern bool UnregisterHotKey(IntPtr hWnd, int id);

    // Window discovery
    [StructLayout(LayoutKind.Sequential)]
    public struct POINT { public int X; public int Y; }
    [StructLayout(LayoutKind.Sequential)]
    public struct RECT { public int Left, Top, Right, Bottom; }

    [DllImport("user32.dll")] public static extern IntPtr WindowFromPoint(POINT p);
    [DllImport("user32.dll")] public static extern IntPtr GetAncestor(IntPtr hWnd, uint flags);
    [DllImport("user32.dll")] public static extern IntPtr GetWindow(IntPtr hWnd, uint command);
    [DllImport("user32.dll")] public static extern IntPtr MonitorFromPoint(POINT point, uint flags);
    public const uint GA_ROOT = 2;
    public const uint GW_HWNDNEXT = 2;
    public const uint MONITOR_DEFAULTTONEAREST = 2;

    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);

    // Visibility + show/hide for SnipIT-owned windows. We hide our chrome
    // around CopyFromScreen so widget / preview UI doesn't get baked into
    // captures, then SW_SHOWNA back without stealing focus.
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool SetWindowPos(IntPtr hWnd, IntPtr insertAfter,
        int x, int y, int width, int height, uint flags);
    public const int SW_HIDE   = 0;
    public const int SW_SHOWNA = 8;   // show without activating (don't steal focus)
    public static readonly IntPtr HWND_TOPMOST = new IntPtr(-1);
    public const uint SWP_NOZORDER = 0x0004;
    public const uint SWP_NOACTIVATE = 0x0010;
    public const uint SWP_SHOWWINDOW = 0x0040;

    [DllImport("shcore.dll")]
    public static extern int GetDpiForMonitor(IntPtr monitor, int dpiType,
        out uint dpiX, out uint dpiY);
    public const int MDT_EFFECTIVE_DPI = 0;

    // Monitor identity. EDD_GET_DEVICE_INTERFACE_NAME swaps DeviceID from a
    // MONITOR\... key to the \\?\DISPLAY#... interface path, which is the form
    // that lines up with WmiMonitorID's InstanceName.
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct DISPLAY_DEVICE {
        public int cb;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)]  public string DeviceName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceString;
        public int StateFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceID;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceKey;
    }
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern bool EnumDisplayDevices(string device, uint deviceIndex,
        ref DISPLAY_DEVICE displayDevice, uint flags);
    public const uint EDD_GET_DEVICE_INTERFACE_NAME = 0x00000001;

    // DWM extended frame bounds (no drop shadow)
    [DllImport("dwmapi.dll")]
    public static extern int DwmGetWindowAttribute(IntPtr hWnd, int attr, out RECT rect, int size);
    public const int DWMWA_EXTENDED_FRAME_BOUNDS = 9;

    // Window chrome the app does not draw: the caption bar, its text, the
    // window border and the system backdrop behind them all. Win11 21H2+.
    [DllImport("dwmapi.dll")]
    public static extern int DwmSetWindowAttribute(IntPtr hWnd, int attr, ref int value, int size);
    [DllImport("dwmapi.dll")]
    public static extern int DwmGetWindowAttribute(IntPtr hWnd, int attr, out int value, int size);
    public const int DWMWA_SYSTEMBACKDROP_TYPE = 38;
    public const int DWMSBT_NONE = 1;           // no backdrop: the caption is opaque
    public const int DWMWA_USE_IMMERSIVE_DARK_MODE = 20;
    public const int DWMWA_BORDER_COLOR = 34;
    public const int DWMWA_CAPTION_COLOR = 35;
    public const int DWMWA_TEXT_COLOR = 36;

    // Cursor pos in screen pixels
    [DllImport("user32.dll")] public static extern bool GetCursorPos(out POINT p);

    // Shell change notification. Explorer caches the bitmap it drew for a
    // shortcut and does not re-read the icon source just because that file's
    // bytes changed under an unchanged path, so a regenerated SnipIT.ico stays
    // invisible on the Desktop until the shell is told about it.
    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    public static extern void SHChangeNotify(int wEventId, uint uFlags, IntPtr dwItem1, IntPtr dwItem2);
    public const int SHCNE_UPDATEITEM = 0x00002000;
    public const int SHCNE_ASSOCCHANGED = 0x08000000;
    public const uint SHCNF_IDLIST = 0x0000;
    public const uint SHCNF_PATHW = 0x0005;
}
'@

# Active-window capture needs the window the user was on *before* SnipIT took
# the foreground: clicking the widget's Window button activates the widget, and
# the tray menu activates the shell and then SnipIT's own notify-icon window.
# An out-of-context foreground WinEvent hook (delivered on this thread's message
# loop) remembers the last top-level window owned by another process that is
# not shell chrome. The crash dialog lives here too because it needs
# MB_TOPMOST, which the managed MessageBox wrappers do not expose: without it
# the report opens behind the topmost capture overlays.
$script:SnipForegroundTrackerSource = @'
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class SnipForegroundTracker {
    private delegate void WinEventProc(IntPtr hook, uint eventType, IntPtr hwnd,
        int idObject, int idChild, uint eventThread, uint eventTime);

    [DllImport("user32.dll")]
    private static extern IntPtr SetWinEventHook(uint eventMin, uint eventMax,
        IntPtr module, WinEventProc callback, uint processId, uint threadId, uint flags);
    [DllImport("user32.dll")] private static extern bool UnhookWinEvent(IntPtr hook);
    [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] private static extern IntPtr GetAncestor(IntPtr hwnd, uint flags);
    [DllImport("user32.dll")] private static extern bool IsWindow(IntPtr hwnd);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr hwnd);
    [DllImport("user32.dll")] private static extern bool IsIconic(IntPtr hwnd);
    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint processId);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetClassName(IntPtr hwnd, StringBuilder name, int capacity);

    private const uint EVENT_SYSTEM_FOREGROUND = 0x0003;
    private const uint WINEVENT_OUTOFCONTEXT = 0x0000;
    private const uint WINEVENT_SKIPOWNPROCESS = 0x0002;
    private const uint GA_ROOT = 2;
    private static readonly uint SelfProcessId = (uint)Environment.ProcessId;
    private static readonly string[] ShellClasses = new string[] {
        "Shell_TrayWnd", "Shell_SecondaryTrayWnd", "NotifyIconOverflowWindow",
        "TopLevelWindowForOverflowXamlIsland", "XamlExplorerHostIslandWindow",
        "Windows.UI.Core.CoreWindow", "Progman", "WorkerW"
    };

    // Rooted for the hook's lifetime so the GC never collects the callback.
    private static WinEventProc callback;
    private static IntPtr hook = IntPtr.Zero;
    private static IntPtr lastExternal = IntPtr.Zero;

    public static bool IsRunning { get { return hook != IntPtr.Zero; } }

    public static bool Start() {
        if (hook != IntPtr.Zero) { return true; }
        callback = OnForegroundChanged;
        hook = SetWinEventHook(EVENT_SYSTEM_FOREGROUND, EVENT_SYSTEM_FOREGROUND,
            IntPtr.Zero, callback, 0, 0, WINEVENT_OUTOFCONTEXT | WINEVENT_SKIPOWNPROCESS);
        Record(GetForegroundWindow());
        return hook != IntPtr.Zero;
    }

    public static void Stop() {
        if (hook != IntPtr.Zero) {
            UnhookWinEvent(hook);
            hook = IntPtr.Zero;
        }
        callback = null;
    }

    private static void OnForegroundChanged(IntPtr hookHandle, uint eventType, IntPtr hwnd,
        int idObject, int idChild, uint eventThread, uint eventTime) {
        if (idObject != 0) { return; }
        Record(hwnd);
    }

    public static bool IsOwnProcessWindow(IntPtr hwnd) {
        if (hwnd == IntPtr.Zero) { return false; }
        uint processId;
        GetWindowThreadProcessId(hwnd, out processId);
        return processId == SelfProcessId;
    }

    public static bool IsCandidate(IntPtr hwnd) {
        if (hwnd == IntPtr.Zero || !IsWindow(hwnd)) { return false; }
        if (IsOwnProcessWindow(hwnd)) { return false; }
        StringBuilder name = new StringBuilder(256);
        GetClassName(hwnd, name, name.Capacity);
        return Array.IndexOf(ShellClasses, name.ToString()) < 0;
    }

    public static void Record(IntPtr hwnd) {
        if (hwnd == IntPtr.Zero) { return; }
        IntPtr root = GetAncestor(hwnd, GA_ROOT);
        if (root == IntPtr.Zero) { root = hwnd; }
        if (IsCandidate(root)) { lastExternal = root; }
    }

    public static IntPtr GetLastExternalWindow() {
        IntPtr hwnd = lastExternal;
        if (hwnd == IntPtr.Zero || !IsWindow(hwnd) || !IsWindowVisible(hwnd) ||
            IsIconic(hwnd) || IsOwnProcessWindow(hwnd)) {
            return IntPtr.Zero;
        }
        return hwnd;
    }

    public static void Reset() { lastExternal = IntPtr.Zero; }
}

public static class SnipTopmostMessage {
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int MessageBoxW(IntPtr owner, string text, string caption, uint type);
    private const uint MB_OK = 0x0;
    private const uint MB_ICONERROR = 0x10;
    private const uint MB_SETFOREGROUND = 0x10000;
    private const uint MB_TOPMOST = 0x40000;

    public static int ShowError(string text, string caption) {
        return MessageBoxW(IntPtr.Zero, text, caption,
            MB_OK | MB_ICONERROR | MB_SETFOREGROUND | MB_TOPMOST);
    }
}
'@

# Blur and Pixelate rewrite every pixel under their region. A PowerShell loop
# over a 600x400 selection is seconds of dead UI, so the two kernels live in
# compiled code and operate on the raw BGRA buffer LockBits hands back.
$script:SnipPixelKernelsSource = @'
using System;

public static class SnipPixels {
    // Separable box blur. Two passes over a clamped window give an O(pixels)
    // approximation of a gaussian that is visually indistinguishable from WPF's
    // BlurEffect at the radii the editor offers. Each pass keeps running sums
    // and slides the window one sample at a time instead of re-adding it, and
    // the vertical pass walks rows, not columns, so it reads memory in order.
    // The output is byte-for-byte what summing every window afresh produced.
    public static void BoxBlur(byte[] buffer, int width, int height, int stride, int radius) {
        if (buffer == null || width <= 0 || height <= 0 || radius <= 0) { return; }
        byte[] scratch = new byte[buffer.Length];
        Array.Copy(buffer, scratch, buffer.Length);
        BlurHorizontal(scratch, buffer, width, height, stride, radius);
        Array.Copy(buffer, scratch, buffer.Length);
        BlurVertical(scratch, buffer, width, height, stride, radius);
    }

    private static void BlurHorizontal(byte[] source, byte[] target,
        int width, int height, int stride, int radius) {
        int last = width - 1;
        for (int y = 0; y < height; y++) {
            int row = y * stride;
            // The window for x = 0 is [0, min(radius, last)].
            int blue = 0, green = 0, red = 0;
            int seed = radius < last ? radius : last;
            for (int sample = 0; sample <= seed; sample++) {
                int offset = row + (sample * 4);
                blue += source[offset];
                green += source[offset + 1];
                red += source[offset + 2];
            }
            for (int x = 0; x < width; x++) {
                int from = x - radius; if (from < 0) { from = 0; }
                int to = x + radius; if (to > last) { to = last; }
                int count = to - from + 1;
                int write = row + (x * 4);
                target[write] = (byte)(blue / count);
                target[write + 1] = (byte)(green / count);
                target[write + 2] = (byte)(red / count);
                // Slide to x + 1: drop x - radius, take in x + radius + 1.
                int leaving = x - radius;
                if (leaving >= 0) {
                    int offset = row + (leaving * 4);
                    blue -= source[offset];
                    green -= source[offset + 1];
                    red -= source[offset + 2];
                }
                int entering = x + radius + 1;
                if (entering <= last) {
                    int offset = row + (entering * 4);
                    blue += source[offset];
                    green += source[offset + 1];
                    red += source[offset + 2];
                }
            }
        }
    }

    private static void BlurVertical(byte[] source, byte[] target,
        int width, int height, int stride, int radius) {
        int last = height - 1;
        // One running sum per column, all advanced together a row at a time.
        int[] blue = new int[width], green = new int[width], red = new int[width];
        int seed = radius < last ? radius : last;
        for (int sample = 0; sample <= seed; sample++) {
            AddRow(source, sample * stride, width, blue, green, red, 1);
        }
        for (int y = 0; y < height; y++) {
            int from = y - radius; if (from < 0) { from = 0; }
            int to = y + radius; if (to > last) { to = last; }
            int count = to - from + 1;
            int row = y * stride;
            for (int x = 0; x < width; x++) {
                int write = row + (x * 4);
                target[write] = (byte)(blue[x] / count);
                target[write + 1] = (byte)(green[x] / count);
                target[write + 2] = (byte)(red[x] / count);
            }
            int leaving = y - radius;
            if (leaving >= 0) { AddRow(source, leaving * stride, width, blue, green, red, -1); }
            int entering = y + radius + 1;
            if (entering <= last) { AddRow(source, entering * stride, width, blue, green, red, 1); }
        }
    }

    private static void AddRow(byte[] source, int row, int width,
        int[] blue, int[] green, int[] red, int sign) {
        for (int x = 0; x < width; x++) {
            int offset = row + (x * 4);
            blue[x] += sign * source[offset];
            green[x] += sign * source[offset + 1];
            red[x] += sign * source[offset + 2];
        }
    }

    // Mosaic: every block takes the mean colour of the source pixels it covers.
    public static void Pixelate(byte[] buffer, int width, int height, int stride, int block) {
        if (buffer == null || width <= 0 || height <= 0 || block <= 1) { return; }
        for (int blockTop = 0; blockTop < height; blockTop += block) {
            int blockBottom = blockTop + block; if (blockBottom > height) { blockBottom = height; }
            for (int blockLeft = 0; blockLeft < width; blockLeft += block) {
                int blockRight = blockLeft + block; if (blockRight > width) { blockRight = width; }
                int blue = 0, green = 0, red = 0, count = 0;
                for (int y = blockTop; y < blockBottom; y++) {
                    int row = y * stride;
                    for (int x = blockLeft; x < blockRight; x++) {
                        int offset = row + (x * 4);
                        blue += buffer[offset];
                        green += buffer[offset + 1];
                        red += buffer[offset + 2];
                        count++;
                    }
                }
                if (count == 0) { continue; }
                byte averageBlue = (byte)((blue + (count / 2)) / count);
                byte averageGreen = (byte)((green + (count / 2)) / count);
                byte averageRed = (byte)((red + (count / 2)) / count);
                for (int y = blockTop; y < blockBottom; y++) {
                    int row = y * stride;
                    for (int x = blockLeft; x < blockRight; x++) {
                        int offset = row + (x * 4);
                        buffer[offset] = averageBlue;
                        buffer[offset + 1] = averageGreen;
                        buffer[offset + 2] = averageRed;
                    }
                }
            }
        }
    }
}
'@

# The tray menu's colour table, renderer and line icons. Their base classes are
# WinForms, which a PowerShell class could only name with the assembly loaded
# at parse time.
$script:SnipTrayPaintingSource = @'
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Windows.Forms;

public class SnipTrayColorTable : ProfessionalColorTable
{
    private readonly Color surface, hover, hoverBorder, edge, separator, check;

    public SnipTrayColorTable(Color surface, Color hover, Color hoverBorder,
        Color edge, Color separator, Color check)
    {
        this.surface = surface; this.hover = hover; this.hoverBorder = hoverBorder;
        this.edge = edge; this.separator = separator; this.check = check;
        UseSystemColors = false;
    }

    public override Color ToolStripDropDownBackground { get { return surface; } }
    public override Color MenuBorder { get { return edge; } }
    public override Color MenuItemBorder { get { return hoverBorder; } }
    public override Color MenuItemSelected { get { return hover; } }
    public override Color MenuItemSelectedGradientBegin { get { return hover; } }
    public override Color MenuItemSelectedGradientEnd { get { return hover; } }
    public override Color MenuItemPressedGradientBegin { get { return hover; } }
    public override Color MenuItemPressedGradientMiddle { get { return hover; } }
    public override Color MenuItemPressedGradientEnd { get { return hover; } }
    public override Color ImageMarginGradientBegin { get { return surface; } }
    public override Color ImageMarginGradientMiddle { get { return surface; } }
    public override Color ImageMarginGradientEnd { get { return surface; } }
    public override Color SeparatorDark { get { return separator; } }
    public override Color SeparatorLight { get { return separator; } }
    public override Color CheckBackground { get { return check; } }
    public override Color CheckSelectedBackground { get { return check; } }
    public override Color CheckPressedBackground { get { return check; } }
    public override Color ToolStripBorder { get { return edge; } }
}

// The menu's own painting, on top of the stock professional renderer: a
// rounded hover row, one hairline separator, the shortcut in tertiary ink, no
// image-margin gutter line. On .NET 9 the stock renderer takes the dark system
// highlight (a Windows-blue #2E3F56) for the hovered row whatever the colour
// table says, so the row is drawn here from the table's own two colours.
public class SnipTrayRenderer : ToolStripProfessionalRenderer
{
    private readonly Color iconInk, shortcutInk, accent;

    public SnipTrayRenderer(ProfessionalColorTable table, Color iconInk,
        Color shortcutInk, Color accent) : base(table)
    {
        this.iconInk = iconInk; this.shortcutInk = shortcutInk; this.accent = accent;
    }

    private static float ScaleOf(Graphics g) { return g.DpiX / 96f; }

    private static GraphicsPath Round(Rectangle r, float radius)
    {
        float d = radius * 2f;
        GraphicsPath path = new GraphicsPath();
        path.AddArc(r.X, r.Y, d, d, 180, 90);
        path.AddArc(r.Right - d, r.Y, d, d, 270, 90);
        path.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
        path.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
        path.CloseFigure();
        return path;
    }

    // The surface is the margin: nothing of the classic gutter line.
    protected override void OnRenderImageMargin(ToolStripRenderEventArgs e) { }

    protected override void OnRenderMenuItemBackground(ToolStripItemRenderEventArgs e)
    {
        ToolStripItem item = e.Item;
        if (!item.IsOnDropDown || !item.Enabled || !(item.Selected || item.Pressed))
        {
            base.OnRenderMenuItemBackground(e);
            return;
        }
        float scale = ScaleOf(e.Graphics);
        int inset = (int)Math.Round(2 * scale);
        Rectangle row = new Rectangle(inset, 0, item.Width - 2 * inset - 1, item.Height - 1);
        SmoothingMode previous = e.Graphics.SmoothingMode;
        e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
        using (GraphicsPath path = Round(row, 5 * scale))
        using (SolidBrush fill = new SolidBrush(ColorTable.MenuItemSelected))
        using (Pen border = new Pen(ColorTable.MenuItemBorder))
        {
            e.Graphics.FillPath(fill, path);
            e.Graphics.DrawPath(border, path);
        }
        e.Graphics.SmoothingMode = previous;
    }

    protected override void OnRenderSeparator(ToolStripSeparatorRenderEventArgs e)
    {
        if (!e.Item.IsOnDropDown) { base.OnRenderSeparator(e); return; }
        float scale = ScaleOf(e.Graphics);
        int inset = (int)Math.Round(8 * scale);
        int y = e.Item.Height / 2;
        using (Pen line = new Pen(ColorTable.SeparatorDark))
            e.Graphics.DrawLine(line, inset, y, e.Item.Width - inset, y);
    }

    // A ticked item keeps its icon and gains a dim-cyan plate with a cyan edge.
    protected override void OnRenderItemCheck(ToolStripItemImageRenderEventArgs e)
    {
        if (e.Item.Image == null) { base.OnRenderItemCheck(e); return; }
        Rectangle plate = e.ImageRectangle;
        plate.Inflate(2, 2);
        SmoothingMode previous = e.Graphics.SmoothingMode;
        e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
        using (GraphicsPath path = Round(plate, 4 * ScaleOf(e.Graphics)))
        using (SolidBrush fill = new SolidBrush(ColorTable.CheckBackground))
        using (Pen edge = new Pen(accent))
        {
            e.Graphics.FillPath(fill, path);
            e.Graphics.DrawPath(edge, path);
        }
        e.Graphics.SmoothingMode = previous;
    }

    protected override void OnRenderItemText(ToolStripItemTextRenderEventArgs e)
    {
        ToolStripMenuItem item = e.Item as ToolStripMenuItem;
        if (item != null && item.IsOnDropDown && item.Enabled &&
            !string.IsNullOrEmpty(item.ShortcutKeyDisplayString) &&
            e.Text == item.ShortcutKeyDisplayString)
        {
            e.TextColor = shortcutInk;
        }
        base.OnRenderItemText(e);
    }

    protected override void OnRenderArrow(ToolStripArrowRenderEventArgs e)
    {
        e.ArrowColor = iconInk;
        base.OnRenderArrow(e);
    }
}

// The menu's line icons: 16-unit grid, 1.5 stroke, round caps and joins, the
// same drawing style as the editor's rail. Drawn at the menu's scale so they
// stay crisp, never stretched from a smaller bitmap.
public static class SnipTrayIcons
{
    private static GraphicsPath RoundRect(float x, float y, float w, float h, float r)
    {
        float d = r * 2f;
        GraphicsPath p = new GraphicsPath();
        p.AddArc(x, y, d, d, 180, 90);
        p.AddArc(x + w - d, y, d, d, 270, 90);
        p.AddArc(x + w - d, y + h - d, d, d, 0, 90);
        p.AddArc(x, y + h - d, d, d, 90, 90);
        p.CloseFigure();
        return p;
    }

    public static Bitmap Draw(string name, int size, Color ink)
    {
        Bitmap bitmap = new Bitmap(size, size, PixelFormat.Format32bppArgb);
        using (Graphics g = Graphics.FromImage(bitmap))
        using (Pen pen = new Pen(ink, 1.5f))
        using (SolidBrush dot = new SolidBrush(ink))
        {
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.PixelOffsetMode = PixelOffsetMode.HighQuality;
            g.ScaleTransform(size / 16f, size / 16f);
            pen.StartCap = LineCap.Round; pen.EndCap = LineCap.Round;
            pen.LineJoin = LineJoin.Round;
            switch (name)
            {
                case "smart":
                    g.DrawLines(pen, new PointF[] { new PointF(2.5f, 6f), new PointF(2.5f, 2.5f), new PointF(6f, 2.5f) });
                    g.DrawLines(pen, new PointF[] { new PointF(10f, 2.5f), new PointF(13.5f, 2.5f), new PointF(13.5f, 6f) });
                    g.DrawLines(pen, new PointF[] { new PointF(13.5f, 10f), new PointF(13.5f, 13.5f), new PointF(10f, 13.5f) });
                    g.DrawLines(pen, new PointF[] { new PointF(6f, 13.5f), new PointF(2.5f, 13.5f), new PointF(2.5f, 10f) });
                    g.FillEllipse(dot, 6.6f, 6.6f, 2.8f, 2.8f);
                    break;
                case "full":
                case "display":
                    using (GraphicsPath screen = RoundRect(1.75f, 2.5f, 12.5f, 8.75f, 1.5f)) g.DrawPath(pen, screen);
                    g.DrawLine(pen, 8f, 11.25f, 8f, 13.5f);
                    g.DrawLine(pen, 5f, 13.5f, 11f, 13.5f);
                    if (name == "display") g.DrawLine(pen, 8f, 2.5f, 8f, 11.25f);
                    break;
                case "window":
                    using (GraphicsPath frame = RoundRect(2f, 2.75f, 12f, 10.5f, 1.5f)) g.DrawPath(pen, frame);
                    g.DrawLine(pen, 2f, 6.25f, 14f, 6.25f);
                    break;
                case "delay":
                    g.DrawEllipse(pen, 2f, 2f, 12f, 12f);
                    g.DrawLines(pen, new PointF[] { new PointF(8f, 4.75f), new PointF(8f, 8f), new PointF(10.25f, 9.5f) });
                    break;
                case "settings":
                    PointF[] gear = new PointF[32];
                    for (int i = 0; i < 8; i++)
                    {
                        double centre = i * Math.PI / 4.0;
                        double[] offset = { -0.30, -0.17, 0.17, 0.30 };
                        float[] radius = { 5.0f, 7.0f, 7.0f, 5.0f };
                        for (int k = 0; k < 4; k++)
                            gear[i * 4 + k] = new PointF(
                                8f + radius[k] * (float)Math.Cos(centre + offset[k]),
                                8f + radius[k] * (float)Math.Sin(centre + offset[k]));
                    }
                    g.DrawPolygon(pen, gear);
                    g.DrawEllipse(pen, 6.25f, 6.25f, 3.5f, 3.5f);
                    break;
                case "widget":
                    using (GraphicsPath bar = RoundRect(2f, 2.5f, 12f, 4.5f, 1.25f)) g.DrawPath(pen, bar);
                    g.DrawLines(pen, new PointF[] { new PointF(5.5f, 10f), new PointF(8f, 12.5f), new PointF(10.5f, 10f) });
                    break;
                case "folder":
                    g.DrawPolygon(pen, new PointF[] {
                        new PointF(2f, 3.5f), new PointF(6f, 3.5f), new PointF(7.5f, 5.25f),
                        new PointF(14f, 5.25f), new PointF(14f, 12.5f), new PointF(2f, 12.5f) });
                    break;
                case "about":
                    g.DrawEllipse(pen, 2f, 2f, 12f, 12f);
                    g.DrawLine(pen, 8f, 7.25f, 8f, 11f);
                    g.FillEllipse(dot, 7.1f, 4.4f, 1.8f, 1.8f);
                    break;
                case "uninstall":
                    g.DrawLine(pen, 2.5f, 4.5f, 13.5f, 4.5f);
                    g.DrawLines(pen, new PointF[] { new PointF(6f, 4.5f), new PointF(6f, 2.5f), new PointF(10f, 2.5f), new PointF(10f, 4.5f) });
                    g.DrawLines(pen, new PointF[] { new PointF(4f, 6.5f), new PointF(4.6f, 13.5f), new PointF(11.4f, 13.5f), new PointF(12f, 6.5f) });
                    break;
                case "exit":
                    g.DrawLine(pen, 4f, 4f, 12f, 12f);
                    g.DrawLine(pen, 12f, 4f, 4f, 12f);
                    break;
                default:
                    bitmap.Dispose();
                    return null;
            }
        }
        return bitmap;
    }
}
'@

$script:SnipHotkeyWindowSource = @'
using System;
using System.Windows.Forms;
public class HotkeyWindow : NativeWindow {
    public Action<int> Callback;
    private Control sync;
    public HotkeyWindow(Form host) {
        sync = host;
        AssignHandle(host.Handle);
    }
    protected override void WndProc(ref Message m) {
        if (m.Msg == 0x0312 && Callback != null && sync != null && sync.IsHandleCreated) {
            int id = (int)m.WParam;
            Action<int> cb = Callback;
            sync.BeginInvoke(new Action(delegate { cb(id); }));
        }
        base.WndProc(ref m);
    }
}
'@

# Monitor enumeration for the display-topology cache, the DWM wait the capture
# path uses, and a display-change counter the widget polls.
$script:SnipCaptureNativeSource = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using Microsoft.Win32;

public static class SnipCaptureNative {
    public sealed class Monitor {
        public string DeviceName;
        public int X, Y, Width, Height, WorkX, WorkY, WorkWidth, WorkHeight;
        public uint DpiX, DpiY;
        public bool IsPrimary;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct RECT { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct MONITORINFOEX {
        public int cbSize; public RECT rcMonitor; public RECT rcWork; public uint dwFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string szDevice;
    }
    delegate bool MonitorEnumProc(IntPtr monitor, IntPtr hdc, IntPtr clip, IntPtr data);
    [DllImport("user32.dll")]
    static extern bool EnumDisplayMonitors(IntPtr hdc, IntPtr clip, MonitorEnumProc proc, IntPtr data);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern bool GetMonitorInfo(IntPtr monitor, ref MONITORINFOEX info);
    [DllImport("shcore.dll")]
    static extern int GetDpiForMonitor(IntPtr monitor, int dpiType, out uint dpiX, out uint dpiY);

    // What Screen.AllScreens reports (same calls), without its cache, which is
    // only invalidated when this thread pumps a WM_DISPLAYCHANGE. DPI is the
    // effective DPI, 96 when the call fails.
    public static Monitor[] GetMonitors() {
        var list = new List<Monitor>(4);
        MonitorEnumProc proc = (handle, hdc, clip, data) => {
            var info = new MONITORINFOEX();
            info.cbSize = Marshal.SizeOf(typeof(MONITORINFOEX));
            if (!GetMonitorInfo(handle, ref info)) { return true; }
            uint dpiX, dpiY;
            try {
                if (GetDpiForMonitor(handle, 0, out dpiX, out dpiY) != 0) { dpiX = 96; dpiY = 96; }
            } catch (Exception) { dpiX = 96; dpiY = 96; }
            list.Add(new Monitor {
                DeviceName = info.szDevice,
                X = info.rcMonitor.Left, Y = info.rcMonitor.Top,
                Width = info.rcMonitor.Right - info.rcMonitor.Left,
                Height = info.rcMonitor.Bottom - info.rcMonitor.Top,
                WorkX = info.rcWork.Left, WorkY = info.rcWork.Top,
                WorkWidth = info.rcWork.Right - info.rcWork.Left,
                WorkHeight = info.rcWork.Bottom - info.rcWork.Top,
                DpiX = dpiX, DpiY = dpiY,
                IsPrimary = (info.dwFlags & 1) != 0
            });
            return true;
        };
        EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, proc, IntPtr.Zero);
        GC.KeepAlive(proc);
        return list.ToArray();
    }

    // Everything a topology is built from, as one comparable string.
    public static string GetLayoutKey(Monitor[] monitors) {
        var key = new StringBuilder(96 * monitors.Length);
        foreach (var m in monitors) {
            key.Append(m.DeviceName).Append('|').Append(m.X).Append(',').Append(m.Y).Append(',')
               .Append(m.Width).Append(',').Append(m.Height).Append('|').Append(m.WorkX).Append(',')
               .Append(m.WorkY).Append(',').Append(m.WorkWidth).Append(',').Append(m.WorkHeight)
               .Append('|').Append(m.DpiX).Append(',').Append(m.DpiY).Append('|')
               .Append(m.IsPrimary ? '1' : '0').Append(';');
        }
        return key.ToString();
    }

    // Blocks until DWM presents its next frame: after own windows are hidden,
    // the composed desktop the grab reads no longer contains them.
    [DllImport("dwmapi.dll")]
    public static extern int DwmFlush();

    // Bumped on every display or work-area change, so a poller (the widget)
    // can tell "nothing changed" from one integer read. Handlers are compiled:
    // SystemEvents may raise them where no PowerShell runspace exists.
    static long displayGeneration;
    static int watching;
    public static long DisplayGeneration { get { return Interlocked.Read(ref displayGeneration); } }
    public static void WatchDisplayChanges() {
        if (Interlocked.Exchange(ref watching, 1) == 1) { return; }
        SystemEvents.DisplaySettingsChanged += (sender, e) => Interlocked.Increment(ref displayGeneration);
        SystemEvents.UserPreferenceChanged += (sender, e) => Interlocked.Increment(ref displayGeneration);
    }
}
'@

# The Smart capture overlay's native half: window, input coalescing, hover,
# dirty-region painting. Compiled with the rest of this region; the warm-up
# and every capture reach it through Initialize-SnipOverlayNative.
$script:SnipOverlayNativeSource = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Drawing.Text;
using System.Runtime.InteropServices;
using System.Threading.Tasks;

// The Smart capture overlay, drawn with GDI. One opaque, borderless, topmost
// window per monitor paints from two copies of the frozen snapshot -- one
// darkened once per capture, one bright -- and repaints only what a move
// changed. Everything here works in physical pixels.

// Pure geometry: no window, no GDI. The suite drives these directly.
public static class SnipOverlayGeometry
{
    // The loupe magnifies an odd-sized patch so one pixel sits dead centre,
    // at a whole-number zoom so every magnified pixel is the same size.
    public const int LoupeSource = 15;
    public const int LoupeZoomDip = 8;
    public const int LoupeBorderDip = 1;
    public const int LoupeStripDip = 22;
    public const int LoupeOffset = 24;
    public const int LoupeFlipX = 14;
    public const int LoupeFlipY = 10;
    public const int ChipGapDip = 8;

    // DIPs to whole physical pixels; anything visible keeps at least one pixel.
    public static int Px(double dip, double scale)
    {
        int value = (int)Math.Round(dip * scale, MidpointRounding.AwayFromZero);
        return (value < 1 && dip > 0) ? 1 : value;
    }

    public static Rectangle DragRectangle(Point anchor, Point current)
    {
        return Rectangle.FromLTRB(Math.Min(anchor.X, current.X), Math.Min(anchor.Y, current.Y),
            Math.Max(anchor.X, current.X), Math.Max(anchor.Y, current.Y));
    }

    // Top-left of the magnified patch in snapshot pixels: centred on the
    // pointer, clamped inside the snapshot.
    public static Point LoupeSourceOrigin(Point pointer, Rectangle snapshot, int size)
    {
        int half = size / 2;
        int x = Math.Max(0, Math.Min(snapshot.Width - size, pointer.X - snapshot.X - half));
        int y = Math.Max(0, Math.Min(snapshot.Height - size, pointer.Y - snapshot.Y - half));
        return new Point(x, y);
    }

    // The loupe's first choice, monitor-local: below right of the pointer,
    // flipped to the other side of it on whichever axis would spill.
    public static Point LoupeDefault(Point local, Size monitor, Size loupe)
    {
        int x = local.X + LoupeOffset;
        int y = local.Y + LoupeOffset;
        if (x + loupe.Width > monitor.Width) x = local.X - loupe.Width - LoupeFlipX;
        if (y + loupe.Height > monitor.Height) y = local.Y - loupe.Height - LoupeFlipY;
        return new Point(x, y);
    }

    // Places the loupe on its monitor (monitor-local pixels): the first of five
    // spots around the pointer that overlaps nothing in -avoid, else the one
    // that overlaps least, always clamped fully on the monitor.
    public static Rectangle PlaceLoupe(Point local, Size monitor, Size loupe, Rectangle[] avoid, int avoidCount)
    {
        Point first = LoupeDefault(local, monitor, loupe);
        Rectangle best = Rectangle.Empty;
        long bestOverlap = long.MaxValue;
        for (int i = 0; i < 5; i++)
        {
            int x, y;
            switch (i)
            {
                case 0: x = first.X; y = first.Y; break;
                case 1: x = local.X - loupe.Width - LoupeFlipX; y = local.Y - loupe.Height - LoupeFlipY; break;
                case 2: x = local.X + LoupeOffset; y = local.Y - loupe.Height - LoupeFlipY; break;
                case 3: x = local.X - loupe.Width - LoupeFlipX; y = local.Y + LoupeOffset; break;
                default: x = local.X + LoupeOffset; y = local.Y + LoupeOffset; break;
            }
            x = Math.Max(0, Math.Min(monitor.Width - loupe.Width, x));
            y = Math.Max(0, Math.Min(monitor.Height - loupe.Height, y));
            var candidate = new Rectangle(x, y, loupe.Width, loupe.Height);
            long overlap = 0;
            for (int j = 0; j < avoidCount; j++)
            {
                Rectangle hit = Rectangle.Intersect(candidate, avoid[j]);
                if (hit.Width > 0 && hit.Height > 0) overlap += (long)hit.Width * hit.Height;
            }
            if (overlap < bestOverlap)
            {
                bestOverlap = overlap;
                best = candidate;
                if (overlap == 0) break;
            }
        }
        return best;
    }

    // The live size chip against the bottom-right corner of the selection on
    // its monitor: below it, else above it, else tucked inside its bottom
    // edge, right-aligned and always fully on the monitor. Edge: 0 below,
    // 1 above, 2 inside.
    public static Rectangle PlaceChip(Rectangle part, Size chip, Size monitor, int gap, out int edge)
    {
        int bottom = part.Bottom;
        int below = bottom + gap;
        int above = part.Y - chip.Height - gap;
        int y = below;
        edge = 0;
        if (below + chip.Height > monitor.Height)
        {
            if (above >= 0) { y = above; edge = 1; }
            else { y = bottom - chip.Height - gap; edge = 2; }
        }
        int x = part.Right - chip.Width;
        int maxX = Math.Max(0, monitor.Width - chip.Width);
        int maxY = Math.Max(0, monitor.Height - chip.Height);
        return new Rectangle(Math.Max(0, Math.Min(maxX, x)), Math.Max(0, Math.Min(maxY, y)), chip.Width, chip.Height);
    }

    public static string ChipText(int width, int height)
    {
        return width.ToString(System.Globalization.CultureInfo.InvariantCulture) + " \u00D7 " +
            height.ToString(System.Globalization.CultureInfo.InvariantCulture);
    }

    public static string Hex(int r, int g, int b)
    {
        return "#" + (r & 0xFF).ToString("X2") + (g & 0xFF).ToString("X2") + (b & 0xFF).ToString("X2");
    }

    // Appends the parts of a not covered by b (at most four) to buffer.
    public static int Subtract(Rectangle a, Rectangle b, Rectangle[] buffer, int count)
    {
        if (a.Width <= 0 || a.Height <= 0) return count;
        Rectangle hit = Rectangle.Intersect(a, b);
        if (hit.Width <= 0 || hit.Height <= 0) { buffer[count++] = a; return count; }
        if (hit.Top > a.Top) buffer[count++] = Rectangle.FromLTRB(a.Left, a.Top, a.Right, hit.Top);
        if (hit.Bottom < a.Bottom) buffer[count++] = Rectangle.FromLTRB(a.Left, hit.Bottom, a.Right, a.Bottom);
        if (hit.Left > a.Left) buffer[count++] = Rectangle.FromLTRB(a.Left, hit.Top, hit.Left, hit.Bottom);
        if (hit.Right < a.Right) buffer[count++] = Rectangle.FromLTRB(hit.Right, hit.Top, a.Right, hit.Bottom);
        return count;
    }

    // Appends the four strips of the band from -outside pixels outside r to
    // -inside pixels inside it: what a marquee on r paints.
    public static int Ring(Rectangle r, int outside, int inside, Rectangle[] buffer, int count)
    {
        if (r.Width <= 0 || r.Height <= 0) return count;
        Rectangle o = Rectangle.Inflate(r, outside, outside);
        int top = Math.Min(o.Bottom, r.Top + inside);
        int bottom = Math.Max(top, r.Bottom - inside);
        buffer[count++] = Rectangle.FromLTRB(o.Left, o.Top, o.Right, top);
        if (bottom < o.Bottom) buffer[count++] = Rectangle.FromLTRB(o.Left, bottom, o.Right, o.Bottom);
        if (bottom > top)
        {
            int left = Math.Min(o.Right, r.Left + inside);
            int right = Math.Max(left, r.Right - inside);
            buffer[count++] = Rectangle.FromLTRB(o.Left, top, left, bottom);
            if (right < o.Right) buffer[count++] = Rectangle.FromLTRB(right, top, o.Right, bottom);
        }
        return count;
    }

    // What one move invalidates on one monitor, monitor-local pixels: the old
    // and new marquee bands, the cut-out that appeared or vanished, the old
    // and new guides, chip, loupe and hint wherever each changed.
    public static int Dirty(SnipOverlayVisual old, SnipOverlayVisual now, int outside, int inside, Rectangle[] buffer)
    {
        int count = 0;
        if (old.Marquee != now.Marquee)
        {
            count = Ring(old.Marquee, outside, inside, buffer, count);
            count = Ring(now.Marquee, outside, inside, buffer, count);
        }
        if (old.Cutout != now.Cutout || old.Fill != now.Fill)
        {
            count = Subtract(old.Cutout, now.Cutout, buffer, count);
            count = Subtract(now.Cutout, old.Cutout, buffer, count);
            if (old.Fill != now.Fill) { if (!old.Marquee.IsEmpty) buffer[count++] = old.Marquee; if (!now.Marquee.IsEmpty) buffer[count++] = now.Marquee; }
        }
        if (old.GuideH != now.GuideH) { count = Add(old.GuideH, buffer, count); count = Add(now.GuideH, buffer, count); }
        if (old.GuideV != now.GuideV) { count = Add(old.GuideV, buffer, count); count = Add(now.GuideV, buffer, count); }
        if (old.Chip != now.Chip || old.ChipVersion != now.ChipVersion) { count = Add(old.Chip, buffer, count); count = Add(now.Chip, buffer, count); }
        if (old.Loupe != now.Loupe || old.LoupeVersion != now.LoupeVersion) { count = Add(old.Loupe, buffer, count); count = Add(now.Loupe, buffer, count); }
        if (old.Hint != now.Hint) { count = Add(old.Hint, buffer, count); count = Add(now.Hint, buffer, count); }
        return count;
    }

    static int Add(Rectangle r, Rectangle[] buffer, int count)
    {
        if (r.Width > 0 && r.Height > 0) buffer[count++] = r;
        return count;
    }
}

// What one monitor shows, monitor-local pixels. Empty means not shown.
public struct SnipOverlayVisual
{
    public bool Focused;
    public bool Fill;          // High Contrast: the selection is a solid highlight
    public Rectangle Marquee;  // the outlined region (hovered window or selection)
    public Rectangle Cutout;   // undimmed region
    public Rectangle GuideH, GuideV;
    public Rectangle Chip, Loupe, Hint;
    public int ChipVersion, LoupeVersion;
}

// Coalesces pointer input onto a fixed 30 Hz grid. A frame is due once the
// next slot has come; each frame moves the slot one interval on, so steady
// input renders exactly every interval rather than interval-plus-latency, and
// a pause restarts the grid at the next input.
public sealed class SnipFrameGate
{
    public double IntervalMs = 1000.0 / 30.0;
    public bool Pending;
    double nextSlot = double.NegativeInfinity;

    // Milliseconds until the pending frame is due: 0 now, -1 nothing pending.
    public double Due(double nowMs)
    {
        if (!Pending) return -1;
        return nowMs >= nextSlot ? 0 : nextSlot - nowMs;
    }

    public double Input(double nowMs)
    {
        Pending = true;
        return Due(nowMs);
    }

    public void Rendered(double nowMs)
    {
        Pending = false;
        nextSlot = (double.IsNegativeInfinity(nextSlot) || nowMs - nextSlot >= IntervalMs)
            ? nowMs + IntervalMs : nextSlot + IntervalMs;
    }
}

public sealed class SnipOverlayWindowEntry
{
    public IntPtr Hwnd;
    public Rectangle Bounds;
}

// One 32 bpp top-down DIB section with a memory DC and a GDI+ view of the
// same memory, so GDI blits and GDI+ text share one buffer with no copy.
sealed class SnipDib : IDisposable
{
    public int Width, Height;
    public IntPtr Bits, Hbitmap, Dc, Old;
    public Bitmap View;
    public Graphics Graphics;

    public SnipDib(int width, int height, bool premultiplied)
    {
        Width = Math.Max(1, width);
        Height = Math.Max(1, height);
        var info = new SnipOverlayNative.BITMAPINFOHEADER();
        info.biSize = Marshal.SizeOf(typeof(SnipOverlayNative.BITMAPINFOHEADER));
        info.biWidth = Width;
        info.biHeight = -Height;
        info.biPlanes = 1;
        info.biBitCount = 32;
        Hbitmap = SnipOverlayNative.CreateDIBSection(IntPtr.Zero, ref info, 0, out Bits, IntPtr.Zero, 0);
        if (Hbitmap == IntPtr.Zero) throw SnipOverlayNative.Failure(Marshal.GetLastWin32Error(), "CreateDIBSection failed");
        Dc = SnipOverlayNative.CreateCompatibleDC(IntPtr.Zero);
        Old = SnipOverlayNative.SelectObject(Dc, Hbitmap);
        View = new Bitmap(Width, Height, Width * 4,
            premultiplied ? PixelFormat.Format32bppPArgb : PixelFormat.Format32bppRgb, Bits);
    }

    public Graphics Draw()
    {
        if (Graphics == null) Graphics = Graphics.FromImage(View);
        return Graphics;
    }

    public void Dispose()
    {
        if (Graphics != null) { Graphics.Dispose(); Graphics = null; }
        if (View != null) { View.Dispose(); View = null; }
        if (Dc != IntPtr.Zero) { SnipOverlayNative.SelectObject(Dc, Old); SnipOverlayNative.DeleteDC(Dc); Dc = IntPtr.Zero; }
        if (Hbitmap != IntPtr.Zero) { SnipOverlayNative.DeleteObject(Hbitmap); Hbitmap = IntPtr.Zero; }
    }
}

// One monitor's overlay window and what it currently shows.
public sealed class SnipOverlayWindow
{
    public int Index;
    public string Id;
    public Rectangle Bounds;   // global physical pixels
    public double Scale;
    public IntPtr Hwnd;
    public bool Created, Closed, Painted;
    public SnipOverlayVisual Visual;
    public Rectangle SelectionPart, HoverPart;  // monitor-local
    public string ChipText = "";
    public int ChipEdge = -1;
    public int PaintCount;
    public long PaintedPixels;
    internal SnipDib HintDib;
    internal int Keyline, Stroke, Guide;
}

public sealed class SnipOverlaySession : IDisposable
{
    public const int FocusedLevel = 154;    // x 0.6: the #66000000 scrim
    public const int UnfocusedLevel = 128;  // x 0.5: the #80000000 scrim
    const int GuideAlpha = 140;             // 0.55
    const int KeylineAlpha = 204;           // #CC000000
    const int GridAlpha = 56;               // 0.22
    public const int FrameTimer = 1, LoupeTimer = 2;  // WM_TIMER ids on the first window
    public const string HintMessage = "Drag a region or click a window", HintKey = "Esc", HintAction = "cancel";

    public readonly Rectangle Virtual;
    public readonly bool Remote, HighContrast, HasPixels;
    public readonly SnipOverlayWindow[] Windows;
    public int LoupePauseMs = 150;

    // Darkroom colours as ARGB: Accent, OnAccent, Chrome, Line, Ink, Ink2,
    // Ink3, Raised, Mat; High Contrast window and highlight fills.
    readonly Color accent, onAccent, chrome, line, ink, ink2, ink3, raised, mat, hcWindow, hcHighlight;

    SnipDib bright, dark, chipDib, loupeDib, black1, accent1;
    IntPtr accentBrush, windowBrush, highlightBrush;
    IntPtr[] hitHandles = new IntPtr[0];
    Rectangle[] hitRects = new Rectangle[0];
    readonly Stopwatch clock = Stopwatch.StartNew();
    readonly Rectangle[] dirty = new Rectangle[64];
    readonly Rectangle[] avoid = new Rectangle[4];
    byte[] regionBuffer = new byte[4096];
    double loupeScale, chipScale;
    int chipVersion, loupeVersion;
    bool loupeHeld, frameTimerArmed;
    IntPtr timerHwnd;
    Point lastFramePointer = new Point(int.MinValue, int.MinValue);
    bool lastFrameDragging;
    bool darkened;
    int painted;

    // Pointer and selection state, global physical pixels.
    public Point Pointer;
    public bool Dragging;
    public Point Anchor;
    public Rectangle Selection;
    public IntPtr HoverHwnd;
    public Rectangle Hover;
    public int FocusIndex = -1;
    public int ChipIndex = -1;
    public string LoupeCoordinates = "";
    public string LoupeHex = "";
    public Color LoupePixel = Color.Empty;
    public bool Closing;
    public DateTime LastInputUtc = DateTime.UtcNow;
    public readonly SnipFrameGate Gate = new SnipFrameGate();

    // Measurements for the suite and the benchmarks.
    public int FrameCount;
    public long FrameTicks, PaintTicks;
    public long ScanPixels;

    // Seams. PointerSource replaces GetCursorPos; the actions run the
    // PowerShell side of a click, a cancel and a window close.
    public Func<Point> PointerSource;
    public Action<int> MouseDown;
    public Action MouseUp;
    public Action Cancel;
    public Action CloseRequested;
    public Action<Exception> Faulted;
    public event Action FirstPaintCompleted;
    public Exception Fault;

    public SnipOverlaySession(Bitmap snapshot, Rectangle virtualBounds, string[] ids, Rectangle[] bounds,
        double[] scales, bool remote, bool highContrast, int[] palette)
    {
        Virtual = virtualBounds;
        Remote = remote;
        HighContrast = highContrast;
        accent = Color.FromArgb(palette[0]); onAccent = Color.FromArgb(palette[1]);
        chrome = Color.FromArgb(palette[2]); line = Color.FromArgb(palette[3]);
        ink = Color.FromArgb(palette[4]); ink2 = Color.FromArgb(palette[5]);
        ink3 = Color.FromArgb(palette[6]); raised = Color.FromArgb(palette[7]);
        mat = Color.FromArgb(palette[8]); hcWindow = Color.FromArgb(palette[9]);
        hcHighlight = Color.FromArgb(palette[10]);
        Windows = new SnipOverlayWindow[bounds.Length];
        for (int i = 0; i < bounds.Length; i++)
        {
            double scale = scales[i] > 0 ? scales[i] : 1.0;
            Windows[i] = new SnipOverlayWindow
            {
                Index = i, Id = ids[i], Bounds = bounds[i], Scale = scale,
                Keyline = SnipOverlayGeometry.Px(1, scale),
                Stroke = SnipOverlayGeometry.Px(2, scale),
                Guide = SnipOverlayGeometry.Px(1, scale)
            };
        }
        try
        {
            bright = new SnipDib(virtualBounds.Width, virtualBounds.Height, false);
            dark = new SnipDib(virtualBounds.Width, virtualBounds.Height, false);
            if (snapshot != null) { CopySnapshot(snapshot); HasPixels = true; }
            black1 = Solid(Color.Black);
            accent1 = Solid(accent);
            accentBrush = SnipOverlayNative.CreateSolidBrush(ColorRef(accent));
            windowBrush = SnipOverlayNative.CreateSolidBrush(ColorRef(hcWindow));
            highlightBrush = SnipOverlayNative.CreateSolidBrush(ColorRef(hcHighlight));
        }
        catch { Dispose(); throw; }
    }

    static int ColorRef(Color c) { return c.R | (c.G << 8) | (c.B << 16); }

    static SnipDib Solid(Color c)
    {
        var dib = new SnipDib(1, 1, false);
        Marshal.WriteInt32(dib.Bits, c.ToArgb());
        return dib;
    }

    public double NowMs { get { return clock.Elapsed.TotalMilliseconds; } }

    // ---- snapshot -----------------------------------------------------------

    unsafe void CopySnapshot(Bitmap snapshot)
    {
        int width = Math.Min(snapshot.Width, Virtual.Width);
        int height = Math.Min(snapshot.Height, Virtual.Height);
        BitmapData data = snapshot.LockBits(new Rectangle(0, 0, width, height),
            ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        try
        {
            byte* source = (byte*)data.Scan0;
            int sourceStride = data.Stride;
            uint* target = (uint*)bright.Bits;
            int stride = Virtual.Width;
            Parallel.For(0, height, y =>
            {
                uint* from = (uint*)(source + (long)y * sourceStride);
                uint* to = target + (long)y * stride;
                for (int x = 0; x < width; x++) to[x] = from[x] | 0xFF000000u;
            });
        }
        finally { snapshot.UnlockBits(data); }
    }

    // Writes the dimmed copy of one monitor's part of the snapshot.
    unsafe void Darken(SnipOverlayWindow window, int level)
    {
        if (!HasPixels || HighContrast) return;
        Rectangle area = Rectangle.Intersect(new Rectangle(window.Bounds.X - Virtual.X,
            window.Bounds.Y - Virtual.Y, window.Bounds.Width, window.Bounds.Height),
            new Rectangle(0, 0, Virtual.Width, Virtual.Height));
        if (area.Width <= 0 || area.Height <= 0) return;
        uint* source = (uint*)bright.Bits;
        uint* target = (uint*)dark.Bits;
        int stride = Virtual.Width;
        uint factor = (uint)level;
        SnipOverlayNative.GdiFlush();
        Parallel.For(area.Top, area.Bottom, y =>
        {
            uint* from = source + (long)y * stride;
            uint* to = target + (long)y * stride;
            for (int x = area.Left; x < area.Right; x++)
            {
                uint p = from[x];
                to[x] = 0xFF000000u | ((((p & 0x00FF00FFu) * factor) >> 8) & 0x00FF00FFu) |
                    ((((p & 0x0000FF00u) * factor) >> 8) & 0x0000FF00u);
            }
        });
    }

    public unsafe bool TryGetPixel(Point point, out Color color)
    {
        int x = point.X - Virtual.X, y = point.Y - Virtual.Y;
        if (!HasPixels || x < 0 || y < 0 || x >= Virtual.Width || y >= Virtual.Height)
        {
            color = Color.Empty;
            return false;
        }
        uint p = ((uint*)bright.Bits)[(long)y * Virtual.Width + x];
        color = Color.FromArgb(255, (int)((p >> 16) & 0xFF), (int)((p >> 8) & 0xFF), (int)(p & 0xFF));
        return true;
    }

    // A copy of one rectangle of the frozen snapshot (snapshot-local pixels).
    public unsafe Bitmap Crop(Rectangle area)
    {
        area = Rectangle.Intersect(area, new Rectangle(0, 0, Virtual.Width, Virtual.Height));
        if (area.Width <= 0 || area.Height <= 0) throw new ArgumentException("Crop is outside the snapshot.");
        var crop = new Bitmap(area.Width, area.Height, PixelFormat.Format32bppArgb);
        BitmapData data = crop.LockBits(new Rectangle(0, 0, area.Width, area.Height),
            ImageLockMode.WriteOnly, PixelFormat.Format32bppArgb);
        try
        {
            uint* source = (uint*)bright.Bits;
            for (int y = 0; y < area.Height; y++)
            {
                Buffer.MemoryCopy(source + (long)(area.Y + y) * Virtual.Width + area.X,
                    (byte*)data.Scan0 + (long)y * data.Stride, data.Stride, area.Width * 4L);
            }
        }
        finally { crop.UnlockBits(data); }
        return crop;
    }

    // ---- hit-testing ----------------------------------------------------------

    // The top-level windows under the overlay, front to back, as they stood
    // when the snapshot was taken: the hover highlight then matches the frozen
    // picture, and each lookup is a scan of a short array.
    public void SetWindowSnapshot(SnipOverlayWindowEntry[] entries)
    {
        int count = entries == null ? 0 : entries.Length;
        hitHandles = new IntPtr[count];
        hitRects = new Rectangle[count];
        for (int i = 0; i < count; i++) { hitHandles[i] = entries[i].Hwnd; hitRects[i] = entries[i].Bounds; }
    }

    public int WindowSnapshotCount { get { return hitHandles.Length; } }

    public int HitTest(Point point)
    {
        for (int i = 0; i < hitRects.Length; i++)
            if (hitRects[i].Contains(point)) return i;
        return -1;
    }

    // Top-level windows front to back, found the way the WPF overlay's hit
    // test found them: WindowFromPoint, GetAncestor and a GetWindow walk.
    public static SnipOverlayWindowEntry[] SnapshotWindows(IntPtr[] exclude)
    {
        var excluded = new HashSet<IntPtr>(exclude ?? new IntPtr[0]);
        var list = new List<SnipOverlayWindowEntry>();
        IntPtr hwnd = SnipOverlayNative.WindowFromPoint(new SnipOverlayNative.POINT());
        if (hwnd != IntPtr.Zero) hwnd = SnipOverlayNative.GetAncestor(hwnd, 2);  // GA_ROOT
        if (hwnd != IntPtr.Zero) hwnd = SnipOverlayNative.GetWindow(hwnd, 0);    // GW_HWNDFIRST
        for (int guard = 0; hwnd != IntPtr.Zero && guard < 8192; guard++, hwnd = SnipOverlayNative.GetWindow(hwnd, 2))  // GW_HWNDNEXT
        {
            if (excluded.Contains(hwnd) || !SnipOverlayNative.IsWindowVisible(hwnd) || SnipOverlayNative.IsIconic(hwnd)) continue;
            int cloaked = 0;
            if (SnipOverlayNative.DwmGetWindowAttribute(hwnd, 14, out cloaked, 4) == 0 && cloaked != 0) continue;
            SnipOverlayNative.RECT r;
            if (SnipOverlayNative.DwmGetWindowAttribute(hwnd, 9, out r, 16) != 0 && !SnipOverlayNative.GetWindowRect(hwnd, out r)) continue;
            if (r.Right <= r.Left || r.Bottom <= r.Top) continue;
            list.Add(new SnipOverlayWindowEntry { Hwnd = hwnd, Bounds = Rectangle.FromLTRB(r.Left, r.Top, r.Right, r.Bottom) });
        }
        return list.ToArray();
    }

    // ---- windows --------------------------------------------------------------

    public void CreateWindows()
    {
        SnipOverlayNative.EnsureClass();
        foreach (var w in Windows)
        {
            if (w.Created) continue;
            w.Hwnd = SnipOverlayNative.CreateWindowEx(0x00000008 | 0x00000080,  // TOPMOST | TOOLWINDOW
                SnipOverlayNative.ClassName, "Smart capture overlay on " + w.Id,
                unchecked((int)0x80000000),  // WS_POPUP
                w.Bounds.X, w.Bounds.Y, w.Bounds.Width, w.Bounds.Height,
                IntPtr.Zero, IntPtr.Zero, SnipOverlayNative.Instance, IntPtr.Zero);
            if (w.Hwnd == IntPtr.Zero)
                throw SnipOverlayNative.Failure(Marshal.GetLastWin32Error(), "CreateWindowEx failed for monitor '" + w.Id + "'.");
            w.Created = true;
            SnipOverlayNative.Register(w.Hwnd, this, w);
            if (timerHwnd == IntPtr.Zero) timerHwnd = w.Hwnd;
            if (w.HintDib == null) RenderHint(w);
        }
    }

    // Shows every window without activating it, then activates one so Esc
    // reaches the overlay, and paints each one synchronously.
    public void Show(int activate)
    {
        foreach (var w in Windows)
            if (w.Created && !w.Closed && w.Index != activate) SnipOverlayNative.ShowWindow(w.Hwnd, 8);  // SW_SHOWNA
        if (activate >= 0 && activate < Windows.Length && Windows[activate].Created)
        {
            SnipOverlayNative.ShowWindow(Windows[activate].Hwnd, 5);  // SW_SHOW
            SnipOverlayNative.SetForegroundWindow(Windows[activate].Hwnd);
        }
        foreach (var w in Windows)
            if (w.Created && !w.Closed) SnipOverlayNative.UpdateWindow(w.Hwnd);
    }

    public void Close()
    {
        Closing = true;
        if (timerHwnd != IntPtr.Zero)
        {
            SnipOverlayNative.KillTimer(timerHwnd, (IntPtr)FrameTimer);
            SnipOverlayNative.KillTimer(timerHwnd, (IntPtr)LoupeTimer);
        }
        ReleasePointer();
        foreach (var w in Windows)
            if (w.Created && !w.Closed) SnipOverlayNative.DestroyWindow(w.Hwnd);
    }

    internal void Destroyed(SnipOverlayWindow w)
    {
        w.Closed = true;
        SnipOverlayNative.Unregister(w.Hwnd);
        // A window destroyed by anyone but Close still ends the whole set.
        if (!Closing && CloseRequested != null) CloseRequested();
    }

    public void Dispose()
    {
        if (!Closing) Close();
        foreach (var w in Windows) if (w.HintDib != null) { w.HintDib.Dispose(); w.HintDib = null; }
        foreach (var d in new[] { bright, dark, chipDib, loupeDib, black1, accent1 }) if (d != null) d.Dispose();
        bright = dark = chipDib = loupeDib = black1 = accent1 = null;
        foreach (var b in new[] { accentBrush, windowBrush, highlightBrush }) if (b != IntPtr.Zero) SnipOverlayNative.DeleteObject(b);
        accentBrush = windowBrush = highlightBrush = IntPtr.Zero;
        foreach (var f in fonts.Values) f.Dispose();
        fonts.Clear();
        foreach (var b in brushes.Values) b.Dispose();
        brushes.Clear();
        if (measure != null) { measure.Dispose(); measureBitmap.Dispose(); measure = null; }
        typographic.Dispose();
    }

    // ---- input ----------------------------------------------------------------

    public Point ReadPointer()
    {
        if (PointerSource != null) return PointerSource();
        SnipOverlayNative.POINT p;
        if (!SnipOverlayNative.GetCursorPos(out p)) throw SnipOverlayNative.Failure(Marshal.GetLastWin32Error(), "GetCursorPos failed.");
        return new Point(p.X, p.Y);
    }

    // Records pointer input. Nothing is drawn here: a frame is due at most
    // once per gate interval, now or from a one-shot timer.
    public void QueueInput()
    {
        LastInputUtc = DateTime.UtcNow;
        Gate.Pending = true;
    }

    public void PointerMoved()
    {
        LastInputUtc = DateTime.UtcNow;
        double due = Gate.Input(NowMs);
        if (due == 0) Frame();
        else if (due > 0) ArmFrameTimer(due);
    }

    void ArmFrameTimer(double due)
    {
        if (frameTimerArmed || timerHwnd == IntPtr.Zero) return;
        frameTimerArmed = true;
        SnipOverlayNative.SetTimer(timerHwnd, (IntPtr)FrameTimer, (uint)Math.Max(1, Math.Ceiling(due)), IntPtr.Zero);
    }

    internal void Timer(int id)
    {
        SnipOverlayNative.KillTimer(timerHwnd, (IntPtr)id);
        if (Closing) return;
        if (id == FrameTimer)
        {
            frameTimerArmed = false;
            double due = Gate.Due(NowMs);
            if (due == 0) Frame();
            else if (due > 0) ArmFrameTimer(due);
        }
        else if (id == LoupeTimer && loupeHeld)
        {
            loupeHeld = false;
            Apply(true);
        }
    }

    // Renders a pending frame now, whatever the gate says (the suite's tick).
    public bool Flush()
    {
        if (!Gate.Pending) return false;
        Frame();
        return true;
    }

    // One frame: read the pointer, work out what every monitor shows, and
    // invalidate only what changed. A frame on the same pixel and in the same
    // drag state changes nothing and is dropped.
    public void Frame()
    {
        long start = Stopwatch.GetTimestamp();
        Gate.Rendered(NowMs);
        if (Closing) return;
        Point point = ReadPointer();
        if (point == lastFramePointer && Dragging == lastFrameDragging) return;
        bool moved = point != lastFramePointer;
        lastFramePointer = point;
        lastFrameDragging = Dragging;
        Pointer = point;
        if (Remote && moved)
        {
            // Remote sessions send every changed pixel: the loupe waits until
            // the pointer rests instead of following it across the screen.
            loupeHeld = true;
            if (timerHwnd != IntPtr.Zero)
                SnipOverlayNative.SetTimer(timerHwnd, (IntPtr)LoupeTimer, (uint)LoupePauseMs, IntPtr.Zero);
        }
        Apply(moved);
        FrameCount++;
        FrameTicks += Stopwatch.GetTimestamp() - start;
    }

    // Starts a drag at -point: settles the hover there first so a fast press
    // commits the window actually under the pointer, and returns that window's
    // bounds as the click candidate (empty when there is none).
    public Rectangle BeginDrag(Point point)
    {
        LastInputUtc = DateTime.UtcNow;
        Pointer = point;
        int hit = HitTest(point);
        Rectangle candidate = hit >= 0 ? hitRects[hit] : Rectangle.Empty;
        Anchor = point;
        Selection = new Rectangle(point, Size.Empty);
        Dragging = true;
        lastFramePointer = point;
        lastFrameDragging = true;
        Gate.Pending = false;
        Apply(true);
        FrameCount++;
        return candidate;
    }

    public void EndDrag()
    {
        Dragging = false;
        lastFrameDragging = false;
        ReleasePointer();
    }

    // Gives up mouse capture only when one of this session's windows holds it.
    void ReleasePointer()
    {
        IntPtr holder = SnipOverlayNative.GetCapture();
        if (holder == IntPtr.Zero) return;
        foreach (var w in Windows)
            if (w.Created && w.Hwnd == holder) { SnipOverlayNative.ReleaseCapture(); return; }
    }

    // The first frame, before the windows are shown.
    public void Start(Point point)
    {
        foreach (var w in Windows) if (w.HintDib == null) RenderHint(w);
        Pointer = point;
        lastFramePointer = point;
        Apply(true);
    }

    int MonitorAt(Point point)
    {
        for (int i = 0; i < Windows.Length; i++) if (Windows[i].Bounds.Contains(point)) return i;
        return -1;
    }

    // ---- state ------------------------------------------------------------------

    void Apply(bool pointerChanged)
    {
        Point p = Pointer;
        if (Dragging)
        {
            Selection = SnipOverlayGeometry.DragRectangle(Anchor, p);
            HoverHwnd = IntPtr.Zero;
            Hover = Rectangle.Empty;
        }
        else
        {
            int hit = HitTest(p);
            HoverHwnd = hit >= 0 ? hitHandles[hit] : IntPtr.Zero;
            Hover = hit >= 0 ? hitRects[hit] : Rectangle.Empty;
        }

        int focus = MonitorAt(p);
        if (!darkened)
        {
            foreach (var w in Windows) Darken(w, w.Index == focus ? FocusedLevel : UnfocusedLevel);
            darkened = true;
            FocusIndex = focus;
        }
        else if (focus != FocusIndex)
        {
            if (FocusIndex >= 0) Darken(Windows[FocusIndex], UnfocusedLevel);
            if (focus >= 0) Darken(Windows[focus], FocusedLevel);
            FocusIndex = focus;
        }

        // The chip belongs to the monitor under the pointer while that monitor
        // holds part of the selection, else to the one holding the most of it.
        ChipIndex = -1;
        if (Dragging && Selection.Width > 0 && Selection.Height > 0)
        {
            long largest = 0;
            foreach (var w in Windows)
            {
                Rectangle part = Rectangle.Intersect(Selection, w.Bounds);
                if (part.Width <= 0 || part.Height <= 0) continue;
                if (w.Index == focus) { ChipIndex = w.Index; break; }
                long area = (long)part.Width * part.Height;
                if (area > largest) { largest = area; ChipIndex = w.Index; }
            }
        }

        foreach (var w in Windows)
        {
            var now = new SnipOverlayVisual();
            Point origin = w.Bounds.Location;
            now.Focused = w.Index == focus;
            Rectangle sel = Dragging ? Local(Rectangle.Intersect(Selection, w.Bounds), origin) : Rectangle.Empty;
            Rectangle hov = !Dragging && !Hover.IsEmpty ? Local(Rectangle.Intersect(Hover, w.Bounds), origin) : Rectangle.Empty;
            w.SelectionPart = sel;
            w.HoverPart = hov;
            now.Marquee = Dragging ? sel : hov;
            now.Cutout = Dragging ? (Remote ? Rectangle.Empty : sel) : hov;
            now.Fill = HighContrast && Dragging && !sel.IsEmpty;
            if (!Remote)
            {
                if (p.Y >= w.Bounds.Top && p.Y < w.Bounds.Bottom)
                    now.GuideH = new Rectangle(0, p.Y - origin.Y, w.Bounds.Width, w.Guide);
                if (p.X >= w.Bounds.Left && p.X < w.Bounds.Right)
                    now.GuideV = new Rectangle(p.X - origin.X, 0, w.Guide, w.Bounds.Height);
            }
            if (!Dragging && now.Focused && w.HintDib != null)
                now.Hint = new Rectangle((w.Bounds.Width - w.HintDib.Width) / 2,
                    w.Bounds.Height - SnipOverlayGeometry.Px(24, w.Scale) - w.HintDib.Height,
                    w.HintDib.Width, w.HintDib.Height);

            if (w.Index == ChipIndex)
            {
                string text = SnipOverlayGeometry.ChipText(Selection.Width, Selection.Height);
                if (text != w.ChipText || chipScale != w.Scale || chipDib == null)
                {
                    RenderChip(w, text);
                    w.ChipText = text;
                    chipVersion++;
                }
                int edge;
                now.Chip = SnipOverlayGeometry.PlaceChip(sel, chipSize, w.Bounds.Size,
                    SnipOverlayGeometry.Px(SnipOverlayGeometry.ChipGapDip, w.Scale), out edge);
                now.ChipVersion = chipVersion;
                w.ChipEdge = edge;
            }
            else { w.ChipText = ""; w.ChipEdge = -1; }

            if (now.Focused && !(Remote && loupeHeld))
            {
                int avoidCount = 0;
                if (Dragging && Selection.Width > 0 && Selection.Height > 0) avoid[avoidCount++] = Local(Selection, origin);
                if (!now.Chip.IsEmpty) avoid[avoidCount++] = now.Chip;
                if (!now.Hint.IsEmpty) avoid[avoidCount++] = now.Hint;
                Size size = LoupeSize(w.Scale);
                now.Loupe = SnipOverlayGeometry.PlaceLoupe(new Point(p.X - origin.X, p.Y - origin.Y),
                    w.Bounds.Size, size, avoid, avoidCount);
                if (pointerChanged || loupeScale != w.Scale || w.Visual.Loupe.IsEmpty)
                {
                    RenderLoupe(w);
                    loupeVersion++;
                }
                now.LoupeVersion = loupeVersion;
            }

            Invalidate(w, now);
            w.Visual = now;
        }
    }

    static Rectangle Local(Rectangle r, Point origin)
    {
        if (r.Width <= 0 || r.Height <= 0) return Rectangle.Empty;
        r.Offset(-origin.X, -origin.Y);
        return r;
    }

    void Invalidate(SnipOverlayWindow w, SnipOverlayVisual now)
    {
        if (!w.Created || w.Closed) return;
        if (w.Visual.Focused != now.Focused && !HighContrast)
        {
            SnipOverlayNative.InvalidateRect(w.Hwnd, IntPtr.Zero, false);
            return;
        }
        int count = SnipOverlayGeometry.Dirty(w.Visual, now, w.Keyline, w.Stroke, dirty);
        for (int i = 0; i < count; i++)
        {
            var r = new SnipOverlayNative.RECT { Left = dirty[i].Left, Top = dirty[i].Top, Right = dirty[i].Right, Bottom = dirty[i].Bottom };
            SnipOverlayNative.InvalidateRect(w.Hwnd, ref r, false);
        }
    }

    // ---- painting ---------------------------------------------------------------

    internal void Paint(SnipOverlayWindow w)
    {
        long start = Stopwatch.GetTimestamp();
        IntPtr region = SnipOverlayNative.CreateRectRgn(0, 0, 0, 0);
        try
        {
            SnipOverlayNative.GetUpdateRgn(w.Hwnd, region, false);
            SnipOverlayNative.PAINTSTRUCT ps;
            IntPtr hdc = SnipOverlayNative.BeginPaint(w.Hwnd, out ps);
            try
            {
                int size = SnipOverlayNative.GetRegionData(region, 0, null);
                if (size > regionBuffer.Length) regionBuffer = new byte[size];
                int count = 0;
                if (size > 32 && SnipOverlayNative.GetRegionData(region, size, regionBuffer) != 0)
                    count = BitConverter.ToInt32(regionBuffer, 8);
                if (count == 0)
                {
                    PaintArea(w, hdc, Rectangle.FromLTRB(ps.rcPaint.Left, ps.rcPaint.Top, ps.rcPaint.Right, ps.rcPaint.Bottom));
                }
                for (int i = 0; i < count; i++)
                {
                    int at = 32 + i * 16;
                    PaintArea(w, hdc, Rectangle.FromLTRB(BitConverter.ToInt32(regionBuffer, at),
                        BitConverter.ToInt32(regionBuffer, at + 4), BitConverter.ToInt32(regionBuffer, at + 8),
                        BitConverter.ToInt32(regionBuffer, at + 12)));
                }
            }
            finally { SnipOverlayNative.EndPaint(w.Hwnd, ref ps); }
        }
        finally { SnipOverlayNative.DeleteObject(region); }
        w.PaintCount++;
        PaintTicks += Stopwatch.GetTimestamp() - start;
        if (!w.Painted)
        {
            w.Painted = true;
            if (++painted == Windows.Length)
            {
                var handler = FirstPaintCompleted;
                if (handler != null) handler();
            }
        }
    }

    // Draws one monitor whole into a bitmap, exactly as its window paints.
    public Bitmap Render(int index)
    {
        var w = Windows[index];
        using (var target = new SnipDib(w.Bounds.Width, w.Bounds.Height, false))
        {
            PaintArea(w, target.Dc, new Rectangle(0, 0, w.Bounds.Width, w.Bounds.Height));
            SnipOverlayNative.GdiFlush();
            var copy = new Bitmap(w.Bounds.Width, w.Bounds.Height, PixelFormat.Format32bppArgb);
            using (var g = Graphics.FromImage(copy))
            {
                g.CompositingMode = CompositingMode.SourceCopy;
                g.DrawImageUnscaled(target.View, 0, 0);
            }
            return copy;
        }
    }

    void PaintArea(SnipOverlayWindow w, IntPtr hdc, Rectangle r)
    {
        if (r.Width <= 0 || r.Height <= 0) return;
        w.PaintedPixels += (long)r.Width * r.Height;
        int ox = w.Bounds.X - Virtual.X, oy = w.Bounds.Y - Virtual.Y;
        var v = w.Visual;
        if (HighContrast) Fill(hdc, r, windowBrush);
        else SnipOverlayNative.BitBlt(hdc, r.X, r.Y, r.Width, r.Height, dark.Dc, r.X + ox, r.Y + oy, 0x00CC0020);
        Rectangle cut = Rectangle.Intersect(r, v.Cutout);
        if (cut.Width > 0 && cut.Height > 0)
            SnipOverlayNative.BitBlt(hdc, cut.X, cut.Y, cut.Width, cut.Height, bright.Dc, cut.X + ox, cut.Y + oy, 0x00CC0020);
        if (v.Fill) Fill(hdc, Rectangle.Intersect(r, v.Marquee), highlightBrush);
        Blend(hdc, r, v.GuideH, accent1, GuideAlpha);
        Blend(hdc, r, v.GuideV, accent1, GuideAlpha);
        if (!v.Marquee.IsEmpty)
        {
            int count = SnipOverlayGeometry.Ring(v.Marquee, w.Keyline, 0, dirty, 0);
            for (int i = 0; i < count; i++) Blend(hdc, r, dirty[i], black1, KeylineAlpha);
            count = SnipOverlayGeometry.Ring(v.Marquee, 0, w.Stroke, dirty, 0);
            for (int i = 0; i < count; i++) Fill(hdc, Rectangle.Intersect(r, dirty[i]), accentBrush);
        }
        Overlay(hdc, r, v.Chip, chipDib);
        Overlay(hdc, r, v.Loupe, loupeDib);
        Overlay(hdc, r, v.Hint, w.HintDib);
    }

    static void Fill(IntPtr hdc, Rectangle r, IntPtr brush)
    {
        if (r.Width <= 0 || r.Height <= 0) return;
        var rect = new SnipOverlayNative.RECT { Left = r.Left, Top = r.Top, Right = r.Right, Bottom = r.Bottom };
        SnipOverlayNative.FillRect(hdc, ref rect, brush);
    }

    static void Blend(IntPtr hdc, Rectangle clip, Rectangle area, SnipDib colour, int alpha)
    {
        Rectangle r = Rectangle.Intersect(clip, area);
        if (r.Width <= 0 || r.Height <= 0) return;
        SnipOverlayNative.GdiAlphaBlend(hdc, r.X, r.Y, r.Width, r.Height, colour.Dc, 0, 0, 1, 1, alpha << 16);
    }

    static void Overlay(IntPtr hdc, Rectangle clip, Rectangle area, SnipDib image)
    {
        if (image == null) return;
        Rectangle r = Rectangle.Intersect(clip, area);
        if (r.Width <= 0 || r.Height <= 0) return;
        SnipOverlayNative.GdiAlphaBlend(hdc, r.X, r.Y, r.Width, r.Height, image.Dc, r.X - area.X, r.Y - area.Y,
            r.Width, r.Height, (255 << 16) | (1 << 24));
    }

    // ---- chrome: chip, loupe, hint ----------------------------------------------

    Size chipSize;
    readonly Dictionary<string, Font> fonts = new Dictionary<string, Font>();
    readonly Dictionary<int, SolidBrush> brushes = new Dictionary<int, SolidBrush>();
    readonly StringFormat typographic = MakeFormat();
    Graphics measure;
    Bitmap measureBitmap;

    static StringFormat MakeFormat()
    {
        var format = (StringFormat)StringFormat.GenericTypographic.Clone();
        format.FormatFlags |= StringFormatFlags.MeasureTrailingSpaces | StringFormatFlags.NoWrap;
        return format;
    }

    Font FontFor(string family, double pixels, FontStyle style)
    {
        string key = family + "|" + pixels.ToString("0.###") + "|" + (int)style;
        Font font;
        if (!fonts.TryGetValue(key, out font))
        {
            font = new Font(family, (float)pixels, style, GraphicsUnit.Pixel);
            fonts[key] = font;
        }
        return font;
    }

    SolidBrush BrushFor(Color c)
    {
        SolidBrush brush;
        if (!brushes.TryGetValue(c.ToArgb(), out brush)) { brush = new SolidBrush(c); brushes[c.ToArgb()] = brush; }
        return brush;
    }

    float TextWidth(string text, Font font)
    {
        if (measure == null) { measureBitmap = new Bitmap(1, 1); measure = Graphics.FromImage(measureBitmap); }
        measure.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;
        return measure.MeasureString(text, font, PointF.Empty, typographic).Width;
    }

    static GraphicsPath Rounded(float x, float y, float w, float h, float radius)
    {
        var path = new GraphicsPath();
        float d = Math.Min(radius * 2, Math.Min(w, h));
        if (d <= 0) { path.AddRectangle(new RectangleF(x, y, w, h)); return path; }
        path.AddArc(x, y, d, d, 180, 90);
        path.AddArc(x + w - d, y, d, d, 270, 90);
        path.AddArc(x + w - d, y + h - d, d, d, 0, 90);
        path.AddArc(x, y + h - d, d, d, 90, 90);
        path.CloseFigure();
        return path;
    }

    void FillRounded(Graphics g, Color c, float x, float y, float w, float h, float radius)
    {
        using (var path = Rounded(x, y, w, h, radius)) g.FillPath(BrushFor(c), path);
    }

    void Text(Graphics g, string text, Font font, Color c, float x, float top, float height)
    {
        float y = top + (height - font.GetHeight(g)) / 2f;
        g.DrawString(text, font, BrushFor(c), x, y, typographic);
    }

    static SnipDib Ensure(SnipDib dib, int width, int height)
    {
        if (dib != null && dib.Width >= width && dib.Height >= height) return dib;
        if (dib != null) dib.Dispose();
        return new SnipDib(width, height, true);
    }

    static void Prepare(Graphics g, int width, int height)
    {
        g.ResetClip();
        g.CompositingMode = CompositingMode.SourceCopy;
        g.FillRectangle(Brushes.Transparent, 0, 0, width, height);
        g.CompositingMode = CompositingMode.SourceOver;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;
        g.PixelOffsetMode = PixelOffsetMode.Half;
    }

    // "572 x 224" in bold on a solid accent chip, 22 DIP tall, 7 DIP padding.
    void RenderChip(SnipOverlayWindow w, string text)
    {
        double s = w.Scale;
        Font font = FontFor("Segoe UI", 12 * s, FontStyle.Bold);
        int height = SnipOverlayGeometry.Px(22, s);
        int pad = SnipOverlayGeometry.Px(7, s);
        int width = (int)Math.Ceiling(TextWidth(text, font)) + 2 * pad;
        chipDib = Ensure(chipDib, Math.Max(width, SnipOverlayGeometry.Px(160, s)), height);
        chipSize = new Size(width, height);
        chipScale = s;
        Graphics g = chipDib.Draw();
        Prepare(g, chipDib.Width, chipDib.Height);
        FillRounded(g, accent, 0, 0, width, height, (float)(4 * s));
        Text(g, text, font, onAccent, pad, 0, height);
        g.Flush(FlushIntention.Sync);
    }

    public Size LoupeSize(double s)
    {
        int border = SnipOverlayGeometry.Px(SnipOverlayGeometry.LoupeBorderDip, s);
        int viewport = SnipOverlayGeometry.LoupeSource * SnipOverlayGeometry.Px(SnipOverlayGeometry.LoupeZoomDip, s);
        return new Size(viewport + 2 * border, viewport + SnipOverlayGeometry.Px(SnipOverlayGeometry.LoupeStripDip, s) + 2 * border);
    }

    // The pixel loupe: 15 source pixels at 8x, nearest neighbour, a faint grid,
    // the centre pixel ringed in accent over a dark keyline, and a readout
    // strip with the coordinates, a swatch and the hex colour.
    void RenderLoupe(SnipOverlayWindow w)
    {
        double s = w.Scale;
        Size size = LoupeSize(s);
        int border = SnipOverlayGeometry.Px(1, s);
        int zoom = SnipOverlayGeometry.Px(SnipOverlayGeometry.LoupeZoomDip, s);
        int viewport = SnipOverlayGeometry.LoupeSource * zoom;
        int strip = SnipOverlayGeometry.Px(SnipOverlayGeometry.LoupeStripDip, s);
        int t1 = SnipOverlayGeometry.Px(1, s), t2 = SnipOverlayGeometry.Px(2, s);
        if (loupeScale != s && loupeDib != null) { loupeDib.Dispose(); loupeDib = null; }
        loupeDib = Ensure(loupeDib, size.Width, size.Height);
        loupeScale = s;
        Graphics g = loupeDib.Draw();
        Prepare(g, loupeDib.Width, loupeDib.Height);
        FillRounded(g, line, 0, 0, size.Width, size.Height, (float)(6 * s));
        FillRounded(g, chrome, border, border, size.Width - 2 * border, size.Height - 2 * border, (float)(5 * s));
        using (var inner = Rounded(border, border, size.Width - 2 * border, size.Height - 2 * border, (float)(5 * s)))
        {
            g.SetClip(inner);
            g.SmoothingMode = SmoothingMode.None;
            Point source = SnipOverlayGeometry.LoupeSourceOrigin(Pointer,
                new Rectangle(Virtual.X, Virtual.Y, Virtual.Width, Virtual.Height), SnipOverlayGeometry.LoupeSource);
            g.InterpolationMode = InterpolationMode.NearestNeighbor;
            g.CompositingMode = CompositingMode.SourceCopy;
            g.DrawImage(bright.View, new Rectangle(border, border, viewport, viewport),
                source.X, source.Y, SnipOverlayGeometry.LoupeSource, SnipOverlayGeometry.LoupeSource, GraphicsUnit.Pixel);
            g.CompositingMode = CompositingMode.SourceOver;
            g.PixelOffsetMode = PixelOffsetMode.None;
            SolidBrush grid = BrushFor(Color.FromArgb(GridAlpha, mat));
            for (int i = 1; i < SnipOverlayGeometry.LoupeSource; i++)
            {
                g.FillRectangle(grid, border + i * zoom, border, t1, viewport);
                g.FillRectangle(grid, border, border + i * zoom, viewport, t1);
            }
            int centre = border + (SnipOverlayGeometry.LoupeSource / 2) * zoom;
            var cell = new Rectangle(centre - t2, centre - t2, zoom + 2 * t2, zoom + 2 * t2);
            FillRing(g, Rectangle.Inflate(cell, t1, t1), t1, Color.FromArgb(KeylineAlpha, 0, 0, 0));
            FillRing(g, cell, t2, accent);

            // Readout: coordinates left; swatch and hex right.
            LoupeCoordinates = Pointer.X.ToString(System.Globalization.CultureInfo.InvariantCulture) + ", " +
                Pointer.Y.ToString(System.Globalization.CultureInfo.InvariantCulture);
            Color pixel;
            bool hasPixel = TryGetPixel(Pointer, out pixel);
            LoupePixel = hasPixel ? pixel : Color.Empty;
            LoupeHex = hasPixel ? SnipOverlayGeometry.Hex(pixel.R, pixel.G, pixel.B) : "";
            Font font;
            RectangleF[] layout = ReadoutLayout(LoupeCoordinates, LoupeHex, s, out font);
            float top = border + viewport;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            Text(g, LoupeCoordinates, font, ink, layout[0].X, top, strip);
            if (hasPixel)
            {
                RectangleF sw = layout[1];
                float radius = (float)(2 * s * sw.Width / (10 * s));
                FillRounded(g, ink3, sw.X, top + sw.Y, sw.Width, sw.Height, radius);
                FillRounded(g, pixel, sw.X + t1, top + sw.Y + t1, sw.Width - 2 * t1, sw.Height - 2 * t1, Math.Max(0, radius - t1));
                Text(g, LoupeHex, font, ink, layout[2].X, top, strip);
            }
            g.ResetClip();
        }
        g.Flush(FlushIntention.Sync);
    }

    // Where the readout strip puts its three parts, loupe-local X and
    // strip-local Y: the coordinates 6 DIP in from the left, the hex 6 DIP in
    // from the right, the 10 DIP swatch 6 DIP before the hex. A line too wide
    // for the strip is scaled down whole, gaps included, as a Viewbox would.
    // [0] coordinates, [1] swatch, [2] hex (the last two empty without -hex).
    public RectangleF[] ReadoutLayout(string coordinates, string hex, double s, out Font font)
    {
        Size size = LoupeSize(s);
        int border = SnipOverlayGeometry.Px(1, s);
        float strip = SnipOverlayGeometry.Px(SnipOverlayGeometry.LoupeStripDip, s);
        bool hasHex = !string.IsNullOrEmpty(hex);
        double margin = 6 * s, gap = 6 * s, swatch = 10 * s;
        double available = size.Width - 2 * border - 2 * margin;
        double fontPx = 11 * s;
        font = FontFor("Segoe UI Semibold", fontPx, FontStyle.Regular);
        double coordsWidth = TextWidth(coordinates, font);
        double hexWidth = hasHex ? TextWidth(hex, font) : 0;
        double need = coordsWidth + (hasHex ? gap + swatch + gap + hexWidth : 0);
        if (need > available)
        {
            double k = available / need;
            font = FontFor("Segoe UI Semibold", fontPx * k, FontStyle.Regular);
            coordsWidth = TextWidth(coordinates, font);
            hexWidth = hasHex ? TextWidth(hex, font) : 0;
            gap *= k; swatch *= k;
        }
        float textHeight = font.GetHeight();
        var result = new RectangleF[3];
        result[0] = new RectangleF((float)(border + margin), (strip - textHeight) / 2f, (float)coordsWidth, textHeight);
        if (hasHex)
        {
            float right = (float)(size.Width - border - margin);
            float hexX = right - (float)hexWidth;
            float swatchX = hexX - (float)gap - (float)swatch;
            result[1] = new RectangleF(swatchX, (strip - (float)swatch) / 2f, (float)swatch, (float)swatch);
            result[2] = new RectangleF(hexX, (strip - textHeight) / 2f, (float)hexWidth, textHeight);
        }
        return result;
    }

    void FillRing(Graphics g, Rectangle r, int thickness, Color c)
    {
        SolidBrush brush = BrushFor(c);
        g.FillRectangle(brush, r.X, r.Y, r.Width, thickness);
        g.FillRectangle(brush, r.X, r.Bottom - thickness, r.Width, thickness);
        g.FillRectangle(brush, r.X, r.Y + thickness, thickness, r.Height - 2 * thickness);
        g.FillRectangle(brush, r.Right - thickness, r.Y + thickness, thickness, r.Height - 2 * thickness);
    }

    // The instruction pill: "Drag a region or click a window  [Esc] cancel",
    // 32 DIP tall on the chrome with a line border, drawn once per window.
    void RenderHint(SnipOverlayWindow w)
    {
        double s = w.Scale;
        Font text = FontFor("Segoe UI", 12 * s, FontStyle.Regular);
        Font key = FontFor("Segoe UI Semibold", 11 * s, FontStyle.Regular);
        const string message = HintMessage, keyText = HintKey, cancel = HintAction;
        int border = SnipOverlayGeometry.Px(1, s);
        int height = SnipOverlayGeometry.Px(32, s);
        double pad = 12 * s;
        double messageWidth = TextWidth(message, text), keyWidth = TextWidth(keyText, key), cancelWidth = TextWidth(cancel, text);
        double keyPadX = 5 * s;
        double keyBoxWidth = keyWidth + 2 * keyPadX + 2 * border;
        double keyBoxHeight = key.GetHeight() + 1 * s + 2 * border;
        double width = 2 * border + pad + messageWidth + 12 * s + keyBoxWidth + 6 * s + cancelWidth + pad;
        int pixelWidth = (int)Math.Ceiling(width);
        var dib = new SnipDib(pixelWidth, height, true);
        Graphics g = dib.Draw();
        Prepare(g, dib.Width, dib.Height);
        FillRounded(g, line, 0, 0, pixelWidth, height, (float)(6 * s));
        FillRounded(g, chrome, border, border, pixelWidth - 2 * border, height - 2 * border, (float)(5 * s));
        float x = (float)(border + pad);
        Text(g, message, text, ink, x, 0, height);
        x += (float)(messageWidth + 12 * s);
        float keyTop = (float)((height - keyBoxHeight) / 2);
        FillRounded(g, line, x, keyTop, (float)keyBoxWidth, (float)keyBoxHeight, (float)(3 * s));
        FillRounded(g, raised, x + border, keyTop + border, (float)keyBoxWidth - 2 * border, (float)keyBoxHeight - 2 * border, (float)(2 * s));
        Text(g, keyText, key, ink, x + border + (float)keyPadX, keyTop, (float)(keyBoxHeight - 1 * s));
        x += (float)(keyBoxWidth + 6 * s);
        Text(g, cancel, text, ink2, x, 0, height);
        g.Flush(FlushIntention.Sync);
        if (w.HintDib != null) w.HintDib.Dispose();
        w.HintDib = dib;
    }
}

public static class SnipOverlayNative
{
    public const string ClassName = "SnipIT.SmartOverlay";
    public static readonly IntPtr Instance = GetModuleHandle(null);
    static WndProcDelegate wndProc;
    static bool registered;
    static readonly Dictionary<IntPtr, KeyValuePair<SnipOverlaySession, SnipOverlayWindow>> map =
        new Dictionary<IntPtr, KeyValuePair<SnipOverlaySession, SnipOverlayWindow>>();

    internal static Exception Failure(int error, string message)
    {
        return new InvalidOperationException(message + " (Win32 error " + error + ")");
    }

    public static void EnsureClass()
    {
        if (registered) return;
        wndProc = WndProc;
        var wc = new WNDCLASSEX
        {
            cbSize = Marshal.SizeOf(typeof(WNDCLASSEX)),
            lpfnWndProc = Marshal.GetFunctionPointerForDelegate(wndProc),
            hInstance = Instance,
            hCursor = LoadCursor(IntPtr.Zero, (IntPtr)32515),  // IDC_CROSS
            lpszClassName = ClassName
        };
        if (RegisterClassEx(ref wc) == 0)
        {
            int error = Marshal.GetLastWin32Error();
            if (error != 1410) throw SnipOverlayNative.Failure(error, "RegisterClassEx failed.");  // already registered
        }
        registered = true;
    }

    internal static void Register(IntPtr hwnd, SnipOverlaySession session, SnipOverlayWindow window)
    {
        map[hwnd] = new KeyValuePair<SnipOverlaySession, SnipOverlayWindow>(session, window);
    }

    internal static void Unregister(IntPtr hwnd) { map.Remove(hwnd); }

    static IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam)
    {
        KeyValuePair<SnipOverlaySession, SnipOverlayWindow> entry;
        if (!map.TryGetValue(hwnd, out entry)) return DefWindowProc(hwnd, msg, wParam, lParam);
        SnipOverlaySession session = entry.Key;
        SnipOverlayWindow window = entry.Value;
        try
        {
            switch (msg)
            {
                case 0x0014: return (IntPtr)1;  // WM_ERASEBKGND: every pixel is painted
                case 0x000F: session.Paint(window); return IntPtr.Zero;  // WM_PAINT
                case 0x0200: session.PointerMoved(); return IntPtr.Zero;  // WM_MOUSEMOVE
                case 0x0201:  // WM_LBUTTONDOWN
                    SetCapture(hwnd);
                    if (session.MouseDown != null && !session.Closing) session.MouseDown(window.Index);
                    return IntPtr.Zero;
                case 0x0202:  // WM_LBUTTONUP
                    try { if (session.MouseUp != null && !session.Closing) session.MouseUp(); }
                    finally { if (GetCapture() == hwnd) ReleaseCapture(); }
                    return IntPtr.Zero;
                case 0x0204:  // WM_RBUTTONDOWN
                    if (session.Cancel != null && !session.Closing) session.Cancel();
                    return IntPtr.Zero;
                case 0x0100:  // WM_KEYDOWN
                    session.LastInputUtc = DateTime.UtcNow;
                    if (wParam.ToInt64() == 0x1B && session.Cancel != null && !session.Closing) session.Cancel();
                    return IntPtr.Zero;
                case 0x0113: session.Timer((int)wParam.ToInt64()); return IntPtr.Zero;  // WM_TIMER
                case 0x0010:  // WM_CLOSE: any one overlay closing cancels them all
                    if (session.Closing) return DefWindowProc(hwnd, msg, wParam, lParam);
                    if (session.CloseRequested != null) session.CloseRequested(); else session.Close();
                    return IntPtr.Zero;
                case 0x02E0: return IntPtr.Zero;  // WM_DPICHANGED: the window keeps its physical bounds
                case 0x0002: session.Destroyed(window); break;  // WM_DESTROY
            }
        }
        catch (Exception ex)
        {
            if (session.Fault == null) session.Fault = ex;
            try { if (session.Faulted != null) session.Faulted(ex); else session.Close(); } catch { }
            return IntPtr.Zero;
        }
        return DefWindowProc(hwnd, msg, wParam, lParam);
    }

    delegate IntPtr WndProcDelegate(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct WNDCLASSEX
    {
        public int cbSize, style;
        public IntPtr lpfnWndProc;
        public int cbClsExtra, cbWndExtra;
        public IntPtr hInstance, hIcon, hCursor, hbrBackground;
        public string lpszMenuName, lpszClassName;
        public IntPtr hIconSm;
    }

    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; }

    [StructLayout(LayoutKind.Sequential)]
    public struct PAINTSTRUCT
    {
        public IntPtr hdc;
        public bool fErase;
        public RECT rcPaint;
        public bool fRestore, fIncUpdate;
        [MarshalAs(UnmanagedType.ByValArray, SizeConst = 32)] public byte[] rgbReserved;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct BITMAPINFOHEADER
    {
        public int biSize, biWidth, biHeight;
        public short biPlanes, biBitCount;
        public int biCompression, biSizeImage, biXPelsPerMeter, biYPelsPerMeter, biClrUsed, biClrImportant;
    }

    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern ushort RegisterClassEx(ref WNDCLASSEX wc);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern IntPtr CreateWindowEx(int exStyle, string className, string title, int style,
        int x, int y, int width, int height, IntPtr parent, IntPtr menu, IntPtr instance, IntPtr param);
    [DllImport("user32.dll")] static extern IntPtr DefWindowProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool DestroyWindow(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hwnd, int command);
    [DllImport("user32.dll")] public static extern bool UpdateWindow(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern bool InvalidateRect(IntPtr hwnd, ref RECT rect, bool erase);
    [DllImport("user32.dll")] public static extern bool InvalidateRect(IntPtr hwnd, IntPtr rect, bool erase);
    [DllImport("user32.dll")] public static extern int GetUpdateRgn(IntPtr hwnd, IntPtr region, bool erase);
    [DllImport("user32.dll")] public static extern IntPtr BeginPaint(IntPtr hwnd, out PAINTSTRUCT ps);
    [DllImport("user32.dll")] public static extern bool EndPaint(IntPtr hwnd, ref PAINTSTRUCT ps);
    [DllImport("user32.dll")] public static extern int FillRect(IntPtr hdc, ref RECT rect, IntPtr brush);
    [DllImport("user32.dll")] public static extern IntPtr SetTimer(IntPtr hwnd, IntPtr id, uint ms, IntPtr callback);
    [DllImport("user32.dll")] public static extern bool KillTimer(IntPtr hwnd, IntPtr id);
    [DllImport("user32.dll")] public static extern IntPtr SetCapture(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern IntPtr GetCapture();
    [DllImport("user32.dll")] public static extern bool ReleaseCapture();
    [DllImport("user32.dll", SetLastError = true)] public static extern bool GetCursorPos(out POINT point);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hwnd, out RECT rect);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern IntPtr WindowFromPoint(POINT point);
    [DllImport("user32.dll")] public static extern IntPtr GetAncestor(IntPtr hwnd, uint flags);
    [DllImport("user32.dll")] public static extern IntPtr GetWindow(IntPtr hwnd, uint command);
    [DllImport("user32.dll")] public static extern IntPtr SendMessage(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")] static extern IntPtr LoadCursor(IntPtr instance, IntPtr name);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr GetModuleHandle(string name);
    [DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(IntPtr hwnd, int attribute, out RECT value, int size);
    [DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(IntPtr hwnd, int attribute, out int value, int size);
    [DllImport("gdi32.dll", SetLastError = true)]
    public static extern IntPtr CreateDIBSection(IntPtr hdc, ref BITMAPINFOHEADER info, int usage, out IntPtr bits, IntPtr section, int offset);
    [DllImport("gdi32.dll")] public static extern IntPtr CreateCompatibleDC(IntPtr hdc);
    [DllImport("gdi32.dll")] public static extern IntPtr SelectObject(IntPtr hdc, IntPtr obj);
    [DllImport("gdi32.dll")] public static extern bool DeleteDC(IntPtr hdc);
    [DllImport("gdi32.dll")] public static extern bool DeleteObject(IntPtr obj);
    [DllImport("gdi32.dll")] public static extern IntPtr CreateSolidBrush(int colorRef);
    [DllImport("gdi32.dll")] public static extern IntPtr CreateRectRgn(int left, int top, int right, int bottom);
    [DllImport("gdi32.dll")] public static extern int GetRegionData(IntPtr region, int size, byte[] data);
    [DllImport("gdi32.dll")] public static extern bool BitBlt(IntPtr hdc, int x, int y, int w, int h, IntPtr src, int sx, int sy, int rop);
    [DllImport("gdi32.dll")] public static extern bool GdiFlush();
    [DllImport("gdi32.dll")]
    public static extern bool GdiAlphaBlend(IntPtr hdc, int x, int y, int w, int h, IntPtr src, int sx, int sy, int sw, int sh, int blend);
}
'@

$script:SnipNativeSources = @(
    $script:SnipDpiBootstrapSource
    $script:SnipConsoleHiderSource
    $script:SnipNativeMethodsSource
    $script:SnipForegroundTrackerSource
    $script:SnipPixelKernelsSource
    $script:SnipTrayPaintingSource
    $script:SnipHotkeyWindowSource
    $script:SnipCaptureNativeSource
    $script:SnipOverlayNativeSource
)

# 'InMemory', 'Present' (already compiled in this process) or 'Failed', with the
# compiler's message in $script:SnipNativeCompileError.
$script:SnipNativeLoadResult = $null
$script:SnipNativeCompileError = $null

# One compilation unit from the parts: every leading using directive is lifted
# into a single header (ordinal order, no duplicates), the bodies follow in order.
function Get-SnipNativeSource {
    [CmdletBinding()]
    [OutputType([string])]
    param([string[]]$Parts = $script:SnipNativeSources)

    $usings = [System.Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
    # Blank lines and line comments ahead of the first type are skipped too.
    $header = [regex]'\A(?:[ \t]*(?:using[ \t]+[\w.]+[ \t]*;|//[^\n]*)?[ \t]*\r?\n)*'
    $bodies = foreach ($part in $Parts) {
        $lead = $header.Match([string]$part).Value
        foreach ($directive in [regex]::Matches($lead, 'using[ \t]+[\w.]+[ \t]*;')) {
            [void]$usings.Add($directive.Value)
        }
        ([string]$part).Substring($lead.Length)
    }
    (@($usings) + @('') + @($bodies)) -join "`n"
}

# The compiler's references, as file paths under $PSHOME. Never resolve them as
# [SomeType].Assembly.Location: naming a WinForms type loads WinForms, and this
# runs before the DPI awareness request, which must come before any UI assembly.
function Get-SnipNativeReferencePath {
    [CmdletBinding()]
    [OutputType([string[]])]
    param()

    foreach ($name in 'System.Windows.Forms', 'System.Windows.Forms.Primitives',
        'System.ComponentModel.Primitives', 'System.Drawing.Common',
        'System.Drawing.Primitives', 'System.Private.Windows.GdiPlus',
        'System.Private.Windows.Core', 'Microsoft.Win32.SystemEvents',
        # Reference assemblies, as Add-Type itself resolves these names: once
        # any reference is named it no longer adds the ones List<T> and
        # Interlocked need (SnipCaptureNative).
        'ref\System.Runtime', 'ref\System.Collections',
        'ref\System.Runtime.InteropServices', 'ref\System.Threading',
        # Parallel.For in the native overlay's snapshot copy (SnipOverlaySession).
        'ref\System.Threading.Tasks.Parallel') {
        $path = Join-Path $PSHOME "$name.dll"
        if ([System.IO.File]::Exists($path)) { $path }
    }
}

# Compiles every part in memory, once per process. The compile does not load the
# assemblies it references, and the types are only resolved by name, so the DPI
# request can still follow it before any UI assembly loads.
function Import-SnipNativeAssembly {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    if ($null -ne ('SnipDpiBootstrap' -as [type])) { return 'Present' }
    try {
        # -unsafe: the native overlay copies and darkens snapshot rows through
        # pointers (SnipOverlaySession).
        Add-Type -TypeDefinition (Get-SnipNativeSource) `
            -ReferencedAssemblies @(Get-SnipNativeReferencePath) `
            -CompilerOptions '-unsafe' -ErrorAction Stop
        'InMemory'
    } catch {
        $script:SnipNativeCompileError = $_.Exception.Message
        'Failed'
    }
}
#endregion

#region DPI awareness (must run before any UI assembly loads) ================
# Windows latches the process DPI awareness mode the first time anything in the
# process asks the display subsystem a question, and every UI framework does
# that while its assembly initializes. PresentationFramework, PresentationCore
# and System.Windows.Forms all load further down in the bootstrap initializer,
# so the SetProcessDpiAwarenessContext call that used to sit next to the P/Invoke
# definitions ran far too late: the request was refused, its return value was
# discarded, and the process stayed system-aware without anyone noticing.
#
# That matters because the two halves of the monitor topology disagree under
# system awareness. Screen.AllScreens hands back bounds virtualized to the
# primary monitor's DPI, while GetDpiForMonitor keeps reporting each monitor's
# true DPI, so pairing them produces layouts that are wrong on every display
# whose scale differs from the primary's.
#
# So ask here, first thing, and then record what we were actually granted.
# The request can still be refused — a host that pre-loads a UI framework into
# the PowerShell process (Citrix does this) latches system awareness before our
# script's first line runs — which is exactly why we read the result back
# instead of assuming it.

$script:SnipDpiAwarenessGranted   = $false
$script:SnipProcessDpiAwareness   = 'Unknown'
$script:SnipThreadDpiAwareness    = 'Unknown'
$script:SnipDpiPerMonitorAware    = $false
$script:SnipDpiFallbackLogged     = $false

function Get-SnipDpiAwarenessName {
    # Maps the DPI_AWARENESS / PROCESS_DPI_AWARENESS enum (they share values)
    # onto the names SnipIT logs and branches on. Anything we do not recognise
    # is reported as 'Unknown' rather than guessed at, because the caller's
    # fallback for "unknown" and for "system" is deliberately the same.
    [CmdletBinding()]
    param([Parameter(Mandatory)] [int]$Value)

    switch ($Value) {
        0       { 'Unaware' }
        1       { 'System' }
        2       { 'PerMonitor' }
        default { 'Unknown' }
    }
}

function Resolve-SnipMonitorDpi {
    # Decides which DPI to report for a monitor given the awareness the process
    # actually holds.
    #
    # Per-monitor aware: the bounds we read are real physical pixels, so the
    # real per-monitor DPI belongs with them.
    #
    # Anything else: Windows has already scaled every monitor rectangle into the
    # primary monitor's DPI space, so the honest scale for those bounds is 1.0 —
    # 96 DPI everywhere. Reporting the true DPI here is what produced mixed-space
    # layouts: a true scale of 1.5 applied to bounds that were never in physical
    # pixels to begin with.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [double]$RawDpiX,
        [Parameter(Mandatory)] [double]$RawDpiY,
        [bool]$PerMonitorAware = $false
    )

    $usable = $PerMonitorAware -and
        [double]::IsFinite($RawDpiX) -and $RawDpiX -gt 0 -and
        [double]::IsFinite($RawDpiY) -and $RawDpiY -gt 0
    if ($usable) {
        [pscustomobject][ordered]@{
            DpiX = [double]$RawDpiX
            DpiY = [double]$RawDpiY
            Normalized = $false
        }
    } else {
        [pscustomobject][ordered]@{
            DpiX = 96.0
            DpiY = 96.0
            Normalized = $true
        }
    }
}

if (-not $CoreOnly -and $IsWindows) {
    $script:SnipNativeLoadResult = Import-SnipNativeAssembly
}

# The request itself is a no-op for portable core loads, for test mode, and off
# Windows — all three either have no display subsystem to configure or must not
# mutate the host process that is running the suite.
if (-not $CoreOnly -and -not $env:SNIPIT_TEST_MODE -and $IsWindows) {
    try {
        $script:SnipDpiAwarenessGranted = [bool][SnipDpiBootstrap]::SetProcessDpiAwarenessContext(
            [SnipDpiBootstrap]::PerMonitorAwareV2)
    } catch {
        $script:SnipDpiAwarenessGranted = $false
    }
    try {
        [int]$processAwareness = 1
        if ([SnipDpiBootstrap]::GetProcessDpiAwareness(
                [IntPtr]::Zero, [ref]$processAwareness) -eq 0) {
            $script:SnipProcessDpiAwareness = Get-SnipDpiAwarenessName -Value $processAwareness
        }
    } catch {}
    try {
        $threadContext = [SnipDpiBootstrap]::GetThreadDpiAwarenessContext()
        $script:SnipThreadDpiAwareness = Get-SnipDpiAwarenessName -Value (
            [SnipDpiBootstrap]::GetAwarenessFromDpiAwarenessContext($threadContext))
    } catch {}
    # Both have to agree: the process mode decides how Screen.AllScreens is
    # virtualized, and the thread mode decides how the Win32 rect queries behind
    # it answer. A thread that opted into per-monitor awareness inside a
    # system-aware process is not a topology we can read consistently.
    $script:SnipDpiPerMonitorAware =
        $script:SnipProcessDpiAwareness -eq 'PerMonitor' -and
        $script:SnipThreadDpiAwareness -eq 'PerMonitor'
}
#endregion

#region Core (pure logic, no UI / no Win32, cross-platform testable) =========

if (-not (Get-Variable -Name SnipEntryPath -Scope Script -ErrorAction Ignore)) {
    $script:SnipEntryPath = $PSCommandPath
}
if (-not (Get-Variable -Name SnipInstallSourcePath -Scope Script -ErrorAction Ignore)) {
    $script:SnipInstallSourcePath = $PSCommandPath
}

function Get-DragRectangle {
    param(
        [Parameter(Mandatory)] [double]$AnchorX,
        [Parameter(Mandatory)] [double]$AnchorY,
        [Parameter(Mandatory)] [double]$CurrentX,
        [Parameter(Mandatory)] [double]$CurrentY
    )
    [pscustomobject]@{
        X      = [math]::Min($AnchorX, $CurrentX)
        Y      = [math]::Min($AnchorY, $CurrentY)
        Width  = [math]::Abs($CurrentX - $AnchorX)
        Height = [math]::Abs($CurrentY - $AnchorY)
    }
}

function Test-IsClickVsDrag {
    param(
        [Parameter(Mandatory)] [double]$AnchorX,
        [Parameter(Mandatory)] [double]$AnchorY,
        [Parameter(Mandatory)] [double]$CurrentX,
        [Parameter(Mandatory)] [double]$CurrentY,
        [double]$Threshold = 4
    )
    $dx = [math]::Abs($CurrentX - $AnchorX)
    $dy = [math]::Abs($CurrentY - $AnchorY)
    if ($dx -lt $Threshold -and $dy -lt $Threshold) { 'click' } else { 'drag' }
}

function Get-DefaultSnipFilename {
    param(
        [datetime]$Timestamp = (Get-Date),
        [ValidateSet('Png','Jpeg','Bmp')] [string]$Format = 'Png'
    )
    $extension = switch ($Format) { 'Jpeg' { '.jpg' } 'Bmp' { '.bmp' } default { '.png' } }
    "snip-{0:yyyyMMdd-HHmmss}{1}" -f $Timestamp, $extension
}

function Get-ImageFormatNameFromPath {
    param([Parameter(Mandatory)] [string]$Path)
    switch ([IO.Path]::GetExtension($Path).ToLower()) {
        '.jpg'  { 'Jpeg' }
        '.jpeg' { 'Jpeg' }
        '.bmp'  { 'Bmp'  }
        default { 'Png'  }
    }
}

function Resolve-SaveImagePath {
    # If the user typed a non-image extension (e.g. "foo.txt"), force it to match the
    # selected filter so we never save PNG bytes under a misleading extension.
    param(
        [Parameter(Mandatory)] [string]$Path,
        [Parameter(Mandatory)] [ValidateSet('Png','Jpeg','Bmp')] [string]$FilterFormat
    )
    $ext = [IO.Path]::GetExtension($Path).ToLower()
    if ($ext -in '.png','.jpg','.jpeg','.bmp') { return $Path }
    $targetExt = switch ($FilterFormat) { 'Jpeg' { '.jpg' } 'Bmp' { '.bmp' } default { '.png' } }
    $dir  = [IO.Path]::GetDirectoryName($Path)
    $base = [IO.Path]::GetFileNameWithoutExtension($Path)
    if ([string]::IsNullOrEmpty($dir)) { "$base$targetExt" } else { Join-Path $dir "$base$targetExt" }
}

function Resolve-SaveDialogTarget {
    # Turns the name the Save dialog confirmed into the path SnipIT writes.
    # The dialog's overwrite prompt only vouched for the name it returned, so
    # when Resolve-SaveImagePath rewrites the extension (foo.txt -> foo.png)
    # and that corrected file already exists, it was never confirmed and must
    # not be silently replaced: NeedsConfirmation tells the caller to ask again.
    param(
        [Parameter(Mandatory)] [string]$DialogPath,
        [int]$FilterIndex = 1,
        [scriptblock]$TestPath = {
            param($candidate)
            Test-Path -LiteralPath $candidate -PathType Leaf
        }
    )
    $filterFormat = switch ($FilterIndex) { 2 { 'Jpeg' } 3 { 'Bmp' } default { 'Png' } }
    $path = Resolve-SaveImagePath -Path $DialogPath -FilterFormat $filterFormat
    $changed = -not [string]::Equals($path, $DialogPath, [StringComparison]::Ordinal)
    [pscustomobject][ordered]@{
        Path = $path
        Format = Get-ImageFormatNameFromPath $path
        Changed = $changed
        NeedsConfirmation = $changed -and [bool](& $TestPath $path)
    }
}

function Get-SnipShortErrorReason {
    # One line for a status bar: the innermost exception message (PowerShell
    # wraps .NET failures in a generic MethodInvocationException), whitespace
    # collapsed and trimmed to MaxLength.
    param(
        [AllowNull()] $ErrorRecord,
        [int]$MaxLength = 80
    )
    $exception = if ($ErrorRecord -is [System.Management.Automation.ErrorRecord]) {
        $ErrorRecord.Exception
    } elseif ($ErrorRecord -is [Exception]) { $ErrorRecord } else { $null }
    while ($null -ne $exception -and $null -ne $exception.InnerException) {
        $exception = $exception.InnerException
    }
    $text = if ($null -ne $exception) { [string]$exception.Message } else { [string]$ErrorRecord }
    $text = ($text -replace '\s+', ' ').Trim()
    if ([string]::IsNullOrEmpty($text)) { return 'Unknown error' }
    if ($MaxLength -gt 1 -and $text.Length -gt $MaxLength) {
        $text = $text.Substring(0, $MaxLength - 1).TrimEnd() + [char]0x2026
    }
    $text
}

function Get-SnipDispatcherCrashDisposition {
    # What the one session-wide Dispatcher.UnhandledException handler does:
    #   PassThrough  a Smart overlay is waiting in its dispatcher frame. Leave
    #                the exception unhandled so it unwinds into the overlay's
    #                own try/catch, which fails the capture and closes every
    #                overlay instead of leaving them up half-broken.
    #   LogOnly      a crash report is already on screen; record and swallow
    #                so a repeating fault cannot stack dialogs.
    #   Report       record, copy to the clipboard and show one topmost dialog.
    param(
        [bool]$OverlayActive,
        [bool]$ReportInProgress
    )
    if ($OverlayActive) { return 'PassThrough' }
    if ($ReportInProgress) { return 'LogOnly' }
    'Report'
}

function Get-SnipSaveDialogDefaults {
    # Projects the persisted save preferences onto the three SaveFileDialog
    # fields that decide where the dialog opens, what it pre-fills, and which
    # format filter is selected. Pure: no dialog, no file system, no WPF.
    [CmdletBinding()]
    param(
        $Settings,
        [datetime]$Now = (Get-Date),
        [string]$PicturesDir = [Environment]::GetFolderPath('MyPictures')
    )

    $format = 'Png'
    $folder = ''
    if ($null -ne $Settings) {
        $formatProperty = $Settings.PSObject.Properties['SaveFormat']
        if ($null -ne $formatProperty) {
            $format = switch ([string]$formatProperty.Value) {
                'Jpeg'  { 'Jpeg' }
                'Bmp'   { 'Bmp' }
                default { 'Png' }
            }
        }
        $folderProperty = $Settings.PSObject.Properties['SaveFolder']
        if ($null -ne $folderProperty) { $folder = [string]$folderProperty.Value }
    }
    if ([string]::IsNullOrWhiteSpace($folder)) {
        $folder = if ([string]::IsNullOrWhiteSpace($PicturesDir)) {
            'Snips'
        } else {
            Join-Path $PicturesDir 'Snips'
        }
    }

    [pscustomobject][ordered]@{
        InitialDirectory = $folder
        FileName         = Get-DefaultSnipFilename -Timestamp $Now -Format $format
        FilterIndex      = switch ($format) { 'Jpeg' { 2 } 'Bmp' { 3 } default { 1 } }
    }
}

function Open-SnipSaveFolder {
    # Tray "Open snips folder". An unusable configured folder (missing drive,
    # bad path, no permission) falls back to Pictures\Snips exactly like Save
    # does, and any remaining failure is reported and returned rather than
    # thrown into the WinForms menu handler. Returns the folder opened, or $null.
    [CmdletBinding()]
    param(
        $Settings,
        [string]$PicturesDir = [Environment]::GetFolderPath('MyPictures'),
        [scriptblock]$EnsureDirectory = {
            param($path)
            New-Item -ItemType Directory -Force -Path $path -ErrorAction Stop | Out-Null
        },
        [scriptblock]$OpenDirectory = {
            param($path)
            Start-Process -FilePath 'explorer.exe' -ArgumentList ('"{0}"' -f $path) -ErrorAction Stop
        },
        [scriptblock]$ReportFailure = { param($message,$errorRecord) }
    )
    $directory = (Get-SnipSaveDialogDefaults -Settings $Settings -PicturesDir $PicturesDir).InitialDirectory
    $fallback = Join-Path $PicturesDir 'Snips'
    try {
        & $EnsureDirectory $directory
    } catch {
        & $ReportFailure ("Save folder '{0}' is unavailable; opening '{1}'." -f $directory, $fallback) $_
        $directory = $fallback
        try {
            & $EnsureDirectory $directory
        } catch {
            & $ReportFailure ("Fallback folder '{0}' could not be created." -f $fallback) $_
            return $null
        }
    }
    try {
        & $OpenDirectory $directory
    } catch {
        & $ReportFailure ("Folder '{0}' could not be opened." -f $directory) $_
        return $null
    }
    $directory
}

function Get-SnipStrokeInsetBounds {
    # The path GDI+ must stroke so its outline covers the same pixels as a WPF
    # Rectangle/Ellipse of these bounds: WPF draws the stroke inside the shape
    # (centred on the bounds deflated by half the thickness), GDI+ centres the
    # pen on the path. Width/Height never go negative.
    param(
        [Parameter(Mandatory)] [double]$X,
        [Parameter(Mandatory)] [double]$Y,
        [Parameter(Mandatory)] [double]$Width,
        [Parameter(Mandatory)] [double]$Height,
        [double]$StrokeWidth = 0
    )
    $half = [math]::Max(0.0, $StrokeWidth) / 2.0
    [pscustomobject][ordered]@{
        X = $X + $half
        Y = $Y + $half
        Width = [math]::Max(0.0, $Width - (2.0 * $half))
        Height = [math]::Max(0.0, $Height - (2.0 * $half))
    }
}

function Get-SnipSnapshotCropRectangle {
    # Maps a Smart selection onto the frozen overlay snapshot. Both are in
    # physical virtual-screen pixels: the snapshot was copied from
    # VirtualBounds and the overlay reports physical selections, so the map is
    # a pure offset (VirtualBounds.X/Y go negative when a display sits left of
    # or above the primary) and mixed per-monitor DPI needs no scaling. The
    # result is clipped to the snapshot; X/Y/Width/Height are snapshot-local
    # and ScreenX/ScreenY the clipped rectangle's physical origin. $null when
    # nothing of the selection lies inside the snapshot.
    param(
        [Parameter(Mandatory)] $Selection,
        [Parameter(Mandatory)] $VirtualBounds,
        [Parameter(Mandatory)] [int]$SnapshotWidth,
        [Parameter(Mandatory)] [int]$SnapshotHeight
    )
    $left = [long]$Selection.X - [long]$VirtualBounds.X
    $top = [long]$Selection.Y - [long]$VirtualBounds.Y
    $right = $left + [long]$Selection.Width
    $bottom = $top + [long]$Selection.Height
    $left = [math]::Max([long]0, $left)
    $top = [math]::Max([long]0, $top)
    $right = [math]::Min([long]$SnapshotWidth, $right)
    $bottom = [math]::Min([long]$SnapshotHeight, $bottom)
    if ($right -le $left -or $bottom -le $top) { return $null }
    [pscustomobject][ordered]@{
        X = [int]$left
        Y = [int]$top
        Width = [int]($right - $left)
        Height = [int]($bottom - $top)
        ScreenX = [int]($left + [long]$VirtualBounds.X)
        ScreenY = [int]($top + [long]$VirtualBounds.Y)
    }
}

function Test-CaptureRectValid {
    param(
        [Parameter(Mandatory)] [int]$Width,
        [Parameter(Mandatory)] [int]$Height,
        [int]$MinSize = 2
    )
    ($Width -ge $MinSize) -and ($Height -ge $MinSize)
}

function Get-InstallPaths {
    param(
        [string]$LocalAppData = $env:LOCALAPPDATA,
        [string]$DesktopDir,
        [string]$StartupDir
    )
    [pscustomobject]@{
        AppDir          = Join-Path $LocalAppData 'SnipIT'
        ScriptPath      = Join-Path (Join-Path $LocalAppData 'SnipIT') 'SnipIT.ps1'
        Marker          = Join-Path (Join-Path $LocalAppData 'SnipIT') '.installed'
        DesktopShortcut = if ($DesktopDir) { Join-Path $DesktopDir 'SnipIT.lnk' } else { $null }
        StartupShortcut = if ($StartupDir) { Join-Path $StartupDir 'SnipIT.lnk' } else { $null }
    }
}

function Get-ShortcutArguments {
    param([Parameter(Mandatory)] [string]$ScriptPath)
    "-NoProfile -WindowStyle Hidden -Sta -File `"$ScriptPath`""
}

# Builds the .lnk Description ("Comment"), which doubles as a stamp of the icon
# artwork the shortcut was last written against.
#
# Explorer caches the bitmap it drew for a Desktop shortcut. Regenerating
# SnipIT.ico under an unchanged path leaves both the .lnk and its recorded icon
# location identical, so the shortcut looked up to date and the Desktop kept
# showing the previous artwork. Folding the icon's SHA-256 into a compared field
# turns an artwork change into ordinary shortcut drift: the .lnk is rewritten and
# the shell gets told to refresh it.
#
# An empty stamp yields the plain description, which Test-SnipShortcutCurrent
# still compares — callers without an icon simply get the unstamped text.
function Get-SnipShortcutDescription {
    [OutputType([string])]
    param([string]$IconStamp)

    $base = 'SnipIT - professional snipping tool'
    $stamp = ([string]$IconStamp).Trim()
    if ($stamp -eq '') { return $base }
    # 16 hex chars is far more than enough to notice a change and keeps the
    # tooltip Windows shows for the shortcut readable.
    if ($stamp.Length -gt 16) { $stamp = $stamp.Substring(0, 16) }
    "$base (icon $($stamp.ToLowerInvariant()))"
}

# Reads a named shortcut field off a plain snapshot object (or hashtable) and
# normalizes it for comparison: a missing/null value and an all-whitespace
# value both collapse to ''.
function Get-SnipShortcutField {
    param(
        $Source,
        [Parameter(Mandatory)] [string]$Name
    )

    if ($null -eq $Source) { return '' }
    $value = $null
    if ($Source -is [System.Collections.IDictionary]) {
        if ($Source.Contains($Name)) { $value = $Source[$Name] }
    } else {
        $property = $Source.psobject.Properties[$Name]
        if ($property) { $value = $property.Value }
    }
    if ($null -eq $value) { return '' }
    ([string]$value).Trim()
}

# Decides whether a shortcut already on disk still matches what we would
# write, so the installer can leave it alone instead of deleting and
# recreating the .lnk on every launch (which churns the Desktop / Startup
# folders and throws away any user customization).
#
# -Existing is a snapshot of the shortcut on disk ($null when there is none).
# -Desired holds the values we intend to write. A desired field that is empty
# counts as unmanaged and is not compared, so a caller that passes no icon
# does not force a rewrite. Comparison is case-insensitive; Windows paths are.
#
# Description carries the icon-artwork stamp (see Get-SnipShortcutDescription),
# so new artwork under an unchanged SnipIT.ico path counts as drift and the .lnk
# is rewritten — otherwise Explorer keeps drawing the icon it already cached.
function Test-SnipShortcutCurrent {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        $Existing,
        [Parameter(Mandatory)] $Desired
    )

    if ($null -eq $Existing) { return $false }

    foreach ($name in @('TargetPath', 'Arguments', 'IconLocation', 'Description')) {
        $wanted = Get-SnipShortcutField -Source $Desired -Name $name
        if ($wanted -eq '') { continue }
        if ((Get-SnipShortcutField -Source $Existing -Name $name) -ne $wanted) {
            return $false
        }
    }
    return $true
}

function Get-ClampedAnnotationRect {
    # Clamp an annotation rect (image-pixel coords) to a bitmap's bounds.
    # The origin is pinned to [0, W-1] / [0, H-1], and the width/height are
    # clamped so the rect still fits. Minimum size is 1x1 so the annotation
    # doesn't become zero-area if the user drew entirely past the right/bottom edge.
    param(
        [Parameter(Mandatory)] [int]$X,
        [Parameter(Mandatory)] [int]$Y,
        [Parameter(Mandatory)] [int]$Width,
        [Parameter(Mandatory)] [int]$Height,
        [Parameter(Mandatory)] [int]$BitmapWidth,
        [Parameter(Mandatory)] [int]$BitmapHeight
    )
    $nx = [math]::Max(0, [math]::Min($BitmapWidth  - 1, $X))
    $ny = [math]::Max(0, [math]::Min($BitmapHeight - 1, $Y))
    $nw = [math]::Max(1, [math]::Min($BitmapWidth  - $nx, $Width))
    $nh = [math]::Max(1, [math]::Min($BitmapHeight - $ny, $Height))
    [pscustomobject]@{ X = $nx; Y = $ny; Width = $nw; Height = $nh }
}

function Get-SnipZoomAnchoredOffset {
    # Scroll offset that puts image pixel (ImageX, ImageY) back under the
    # cursor once the zoom has been applied and laid out. The image does not
    # start at the scroll origin: the mat padding and the centring offset sit
    # in front of it and both change with the scale, so the caller measures
    # where image pixel 0,0 now lands (ImageOrigin) in the same element the
    # cursor was read against (Cursor). Any element works, because
    # ScrollViewer coordinates move with the offset: the pixel is at
    # Origin + Image*Scale, and the offset must grow by however far that is
    # from the cursor. Result is clamped to [0, Extent - Viewport].
    param(
        [Parameter(Mandatory)] [double]$ImageX,
        [Parameter(Mandatory)] [double]$ImageY,
        [Parameter(Mandatory)] [double]$NewScale,
        [Parameter(Mandatory)] [double]$ImageOriginX,
        [Parameter(Mandatory)] [double]$ImageOriginY,
        [Parameter(Mandatory)] [double]$CursorX,
        [Parameter(Mandatory)] [double]$CursorY,
        [Parameter(Mandatory)] [double]$OffsetX,
        [Parameter(Mandatory)] [double]$OffsetY,
        [Parameter(Mandatory)] [double]$ExtentWidth,
        [Parameter(Mandatory)] [double]$ExtentHeight,
        [Parameter(Mandatory)] [double]$ViewportWidth,
        [Parameter(Mandatory)] [double]$ViewportHeight
    )
    $newX = $OffsetX + $ImageOriginX + ($ImageX * $NewScale) - $CursorX
    $newY = $OffsetY + $ImageOriginY + ($ImageY * $NewScale) - $CursorY
    $maxX = [math]::Max(0.0, $ExtentWidth - $ViewportWidth)
    $maxY = [math]::Max(0.0, $ExtentHeight - $ViewportHeight)
    [pscustomobject]@{
        X = [math]::Max(0.0, [math]::Min($maxX, $newX))
        Y = [math]::Max(0.0, [math]::Min($maxY, $newY))
    }
}

function Get-SnipRecordValue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $InputObject,
        [Parameter(Mandatory)] [string]$Name,
        [AllowNull()] $Default = $null,
        [switch]$Required
    )

    $found = $false
    $value = $null
    if ($InputObject -is [System.Collections.IDictionary]) {
        foreach ($key in $InputObject.Keys) {
            if ([string]$key -ieq $Name) {
                $value = $InputObject[$key]
                $found = $true
                break
            }
        }
    } elseif ($null -ne $InputObject.PSObject) {
        $property = $InputObject.PSObject.Properties[$Name]
        if ($null -ne $property) {
            $value = $property.Value
            $found = $true
        }
    }

    if ($found) { return $value }
    if ($Required) {
        throw [ArgumentException]::new("Expected property '$Name'.", $Name)
    }
    return $Default
}

# Semantic records currently need only immutable text, booleans, characters,
# and numeric scalars. An explicit list prevents arbitrary structs from
# smuggling mutable or disposable references into history snapshots.
$script:SnipAtomicSemanticTypes = [System.Collections.Generic.HashSet[type]]::new([type[]]@(
    [string], [bool], [char], [sbyte], [byte], [int16], [uint16],
    [int32], [uint32], [int64], [uint64], [single], [double], [decimal]))

function Test-SnipAtomicSemanticValue {
    param([AllowNull()] $Value)

    if ($null -eq $Value) { return $false }
    $script:SnipAtomicSemanticTypes.Contains($Value.GetType())
}

function Copy-SnipSemanticKey {
    param([AllowNull()] $Key)

    if ($null -eq $Key -or -not (Test-SnipAtomicSemanticValue -Value $Key)) {
        $typeName = if ($null -eq $Key) { '<null>' } else { $Key.GetType().FullName }
        throw [ArgumentException]::new(
            "Unsupported semantic dictionary key type '$typeName'.", 'Key')
    }
    if ($Key -is [string]) {
        # Materialize a separate immutable key object instead of retaining the
        # source dictionary's reference.
        return [string]::new($Key.ToCharArray())
    }
    return $Key
}

function Copy-SnipSemanticValue {
    param([AllowNull()] $Value)

    if ($null -eq $Value) { return $null }
    # Disposable preview/cache objects are deliberately not semantic record
    # data. Reject them without disposing; Task 9 owns caches outside history.
    if ($Value -is [System.IDisposable]) {
        throw [ArgumentException]::new(
            "Disposable semantic values are unsupported ($($Value.GetType().FullName)).",
            'Value')
    }
    if (Test-SnipAtomicSemanticValue -Value $Value) { return $Value }
    if ($Value.GetType().IsValueType) {
        throw [ArgumentException]::new(
            "Unsupported semantic value type '$($Value.GetType().FullName)'.", 'Value')
    }

    if ($Value -is [System.Collections.Specialized.OrderedDictionary]) {
        $copy = [ordered]@{}
        foreach ($entry in $Value.GetEnumerator()) {
            $keyCopy = Copy-SnipSemanticKey -Key $entry.Key
            $valueCopy = Copy-SnipSemanticValue -Value $entry.Value
            $copy.Add($keyCopy, $valueCopy)
        }
        return $copy
    }
    if ($Value -is [System.Collections.IDictionary]) {
        $copy = @{}
        foreach ($entry in $Value.GetEnumerator()) {
            $keyCopy = Copy-SnipSemanticKey -Key $entry.Key
            $valueCopy = Copy-SnipSemanticValue -Value $entry.Value
            $copy.Add($keyCopy, $valueCopy)
        }
        return $copy
    }
    if ($Value.GetType().IsArray) {
        $copy = @($Value | ForEach-Object { Copy-SnipSemanticValue -Value $_ })
        return ,$copy
    }
    if ($Value -is [System.Collections.IList]) {
        $copy = [System.Collections.ArrayList]::new()
        foreach ($item in $Value) {
            [void]$copy.Add((Copy-SnipSemanticValue -Value $item))
        }
        return ,$copy
    }
    if ($Value -is [pscustomobject]) {
        $properties = [ordered]@{}
        foreach ($property in $Value.PSObject.Properties) {
            if (-not $property.IsGettable) { continue }
            $properties[$property.Name] = Copy-SnipSemanticValue -Value $property.Value
        }
        return [pscustomobject]$properties
    }

    # Unknown reference types could be mutable. Reject rather than introducing
    # a hidden alias or guessing at clone/ownership semantics.
    throw [ArgumentException]::new(
        "Unsupported semantic reference type '$($Value.GetType().FullName)'.", 'Value')
}

function ConvertTo-SnipAnnotationGeometry {
    param([Parameter(Mandatory)] $Geometry)

    # Fast path for a geometry object with every field present: the same
    # property reads Get-SnipRecordValue makes, without a call per field.
    # Anything else takes the general path below, errors included.
    if ($Geometry -isnot [System.Collections.IDictionary]) {
        $fields = $Geometry.PSObject.Properties
        $typeField = $fields['Type']
        $fastType = if ($null -ne $typeField) { ([string]$typeField.Value).ToLowerInvariant() } else { '' }
        if ($fastType -eq 'bounds' -or $fastType -eq 'textbounds' -or $fastType -eq 'stepbounds') {
            $xField = $fields['X']; $yField = $fields['Y']
            $widthField = $fields['Width']; $heightField = $fields['Height']
            if ($null -ne $xField -and $null -ne $yField -and
                $null -ne $widthField -and $null -ne $heightField) {
                return [pscustomobject][ordered]@{
                    Type = if ($fastType -eq 'bounds') { 'Bounds' }
                        elseif ($fastType -eq 'textbounds') { 'TextBounds' } else { 'StepBounds' }
                    X = [int]$xField.Value
                    Y = [int]$yField.Value
                    Width = [int]$widthField.Value
                    Height = [int]$heightField.Value
                }
            }
        } elseif ($fastType -eq 'line') {
            $startField = $fields['Start']; $endField = $fields['End']
            if ($null -ne $startField -and $null -ne $endField -and
                $null -ne $startField.Value -and $null -ne $endField.Value -and
                $startField.Value -isnot [System.Collections.IDictionary] -and
                $endField.Value -isnot [System.Collections.IDictionary]) {
                $startFields = $startField.Value.PSObject.Properties
                $endFields = $endField.Value.PSObject.Properties
                $startX = $startFields['X']; $startY = $startFields['Y']
                $endX = $endFields['X']; $endY = $endFields['Y']
                if ($null -ne $startX -and $null -ne $startY -and
                    $null -ne $endX -and $null -ne $endY) {
                    return [pscustomobject][ordered]@{
                        Type = 'Line'
                        Start = [pscustomobject][ordered]@{
                            X = [int]$startX.Value
                            Y = [int]$startY.Value
                        }
                        End = [pscustomobject][ordered]@{
                            X = [int]$endX.Value
                            Y = [int]$endY.Value
                        }
                    }
                }
            }
        }
    }

    $type = [string](Get-SnipRecordValue -InputObject $Geometry -Name Type -Required)
    switch ($type.ToLowerInvariant()) {
        'bounds' {
            return [pscustomobject][ordered]@{
                Type = 'Bounds'
                X = [int](Get-SnipRecordValue -InputObject $Geometry -Name X -Required)
                Y = [int](Get-SnipRecordValue -InputObject $Geometry -Name Y -Required)
                Width = [int](Get-SnipRecordValue -InputObject $Geometry -Name Width -Required)
                Height = [int](Get-SnipRecordValue -InputObject $Geometry -Name Height -Required)
            }
        }
        'textbounds' {
            return [pscustomobject][ordered]@{
                Type = 'TextBounds'
                X = [int](Get-SnipRecordValue -InputObject $Geometry -Name X -Required)
                Y = [int](Get-SnipRecordValue -InputObject $Geometry -Name Y -Required)
                Width = [int](Get-SnipRecordValue -InputObject $Geometry -Name Width -Required)
                Height = [int](Get-SnipRecordValue -InputObject $Geometry -Name Height -Required)
            }
        }
        'stepbounds' {
            return [pscustomobject][ordered]@{
                Type = 'StepBounds'
                X = [int](Get-SnipRecordValue -InputObject $Geometry -Name X -Required)
                Y = [int](Get-SnipRecordValue -InputObject $Geometry -Name Y -Required)
                Width = [int](Get-SnipRecordValue -InputObject $Geometry -Name Width -Required)
                Height = [int](Get-SnipRecordValue -InputObject $Geometry -Name Height -Required)
            }
        }
        'line' {
            $start = Get-SnipRecordValue -InputObject $Geometry -Name Start -Required
            $end = Get-SnipRecordValue -InputObject $Geometry -Name End -Required
            return [pscustomobject][ordered]@{
                Type = 'Line'
                Start = [pscustomobject][ordered]@{
                    X = [int](Get-SnipRecordValue -InputObject $start -Name X -Required)
                    Y = [int](Get-SnipRecordValue -InputObject $start -Name Y -Required)
                }
                End = [pscustomobject][ordered]@{
                    X = [int](Get-SnipRecordValue -InputObject $end -Name X -Required)
                    Y = [int](Get-SnipRecordValue -InputObject $end -Name Y -Required)
                }
            }
        }
        'points' {
            $sourcePoints = Get-SnipRecordValue -InputObject $Geometry -Name Points -Required
            $points = [System.Collections.ArrayList]::new()
            if ($null -ne $sourcePoints) {
                foreach ($point in $sourcePoints) {
                    # Same lookup Get-SnipRecordValue makes, without a call per
                    # field: a long pen stroke has hundreds of points.
                    $pointX = $null; $pointY = $null
                    if ($null -ne $point -and $point -isnot [System.Collections.IDictionary]) {
                        $pointProperties = $point.PSObject.Properties
                        $pointX = $pointProperties['X']; $pointY = $pointProperties['Y']
                    }
                    if ($null -ne $pointX -and $null -ne $pointY) {
                        [void]$points.Add([pscustomobject][ordered]@{
                            X = [int]$pointX.Value; Y = [int]$pointY.Value })
                        continue
                    }
                    [void]$points.Add([pscustomobject][ordered]@{
                        X = [int](Get-SnipRecordValue -InputObject $point -Name X -Required)
                        Y = [int](Get-SnipRecordValue -InputObject $point -Name Y -Required)
                    })
                }
            }
            return [pscustomobject][ordered]@{ Type = 'Points'; Points = @($points) }
        }
        default {
            # Unknown future geometry remains copyable and harmless. Consumers
            # that do not understand its discriminator must safely ignore it.
            return Copy-SnipSemanticValue -Value $Geometry
        }
    }
}

function New-SnipAnnotation {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string]$Kind,
        [Parameter(Mandatory)] $Geometry,
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Color,
        [Parameter(Mandatory)] [double]$StrokeWidth,
        [Parameter(Mandatory)] [double]$Opacity,
        [Parameter(Mandatory)] [AllowNull()] $Properties,
        [Parameter(Mandatory)] [double]$Z,
        [AllowNull()] [AllowEmptyString()] [string]$Id
    )

    if ($PSBoundParameters.ContainsKey('Id')) {
        if ([string]::IsNullOrWhiteSpace($Id)) {
            throw [ArgumentException]::new('An explicit annotation Id must be nonempty.', 'Id')
        }
        $recordId = $Id
    } else {
        $recordId = [guid]::NewGuid().ToString()
    }
    $semanticProperties = if ($null -eq $Properties) {
        [ordered]@{}
    } else {
        Copy-SnipSemanticValue -Value $Properties
    }

    [pscustomobject][ordered]@{
        Id = $recordId
        Kind = $Kind
        Geometry = ConvertTo-SnipAnnotationGeometry -Geometry $Geometry
        Color = $Color
        StrokeWidth = $StrokeWidth
        Opacity = $Opacity
        Properties = $semanticProperties
        Z = $Z
    }
}

function Copy-SnipAnnotation {
    param([Parameter(Mandatory)] $Annotation)

    # Fast path for a canonical record object: the same reads the general path
    # makes through Get-SnipRecordValue, without a call per field.
    if ($Annotation -isnot [System.Collections.IDictionary]) {
        $fields = $Annotation.PSObject.Properties
        $kindField = $fields['Kind']; $geometryField = $fields['Geometry']; $idField = $fields['Id']
        if ($null -ne $kindField -and $null -ne $geometryField -and $null -ne $idField -and
            $null -ne $geometryField.Value -and
            -not [string]::IsNullOrWhiteSpace([string]$kindField.Value) -and
            -not [string]::IsNullOrWhiteSpace([string]$idField.Value)) {
            $colorField = $fields['Color']; $strokeField = $fields['StrokeWidth']
            $opacityField = $fields['Opacity']; $propertiesField = $fields['Properties']
            $zField = $fields['Z']
            $kind = [string]$kindField.Value
            $color = if ($null -ne $colorField) { [string]$colorField.Value } else { '' }
            $strokeWidth = if ($null -ne $strokeField) { [double]$strokeField.Value } else { 1.0 }
            $opacity = if ($null -ne $opacityField) { [double]$opacityField.Value } else { 1.0 }
            $properties = if ($null -ne $propertiesField) { $propertiesField.Value } else { [ordered]@{} }
            $z = if ($null -ne $zField) { [double]$zField.Value } else { [double]0 }
            # The record New-SnipAnnotation builds for an explicit Id, in the
            # same order, so a failure surfaces from the same step.
            $semanticProperties = if ($null -eq $properties) {
                [ordered]@{}
            } else {
                Copy-SnipSemanticValue -Value $properties
            }
            return [pscustomobject][ordered]@{
                Id = [string]$idField.Value
                Kind = $kind
                Geometry = ConvertTo-SnipAnnotationGeometry -Geometry $geometryField.Value
                Color = $color
                StrokeWidth = $strokeWidth
                Opacity = $opacity
                Properties = $semanticProperties
                Z = $z
            }
        }
    }

    $kind = Get-SnipRecordValue -InputObject $Annotation -Name Kind
    $geometry = Get-SnipRecordValue -InputObject $Annotation -Name Geometry
    $id = [string](Get-SnipRecordValue -InputObject $Annotation -Name Id)
    if (-not [string]::IsNullOrWhiteSpace([string]$kind) -and $null -ne $geometry) {
        if ([string]::IsNullOrWhiteSpace($id)) {
            throw [ArgumentException]::new(
                'A canonical annotation must already own a nonempty stable Id.', 'Annotation')
        }
        $arguments = @{
            Kind = [string]$kind
            Geometry = $geometry
            Color = [string](Get-SnipRecordValue -InputObject $Annotation -Name Color -Default '')
            StrokeWidth = [double](Get-SnipRecordValue -InputObject $Annotation -Name StrokeWidth -Default 1.0)
            Opacity = [double](Get-SnipRecordValue -InputObject $Annotation -Name Opacity -Default 1.0)
            Properties = Get-SnipRecordValue -InputObject $Annotation -Name Properties -Default ([ordered]@{})
            Z = [double](Get-SnipRecordValue -InputObject $Annotation -Name Z -Default 0)
            Id = $id
        }
        return New-SnipAnnotation @arguments
    }

    $legacyType = [string](Get-SnipRecordValue -InputObject $Annotation -Name Type -Required)
    $x = [int](Get-SnipRecordValue -InputObject $Annotation -Name X -Required)
    $y = [int](Get-SnipRecordValue -InputObject $Annotation -Name Y -Required)
    $width = [int](Get-SnipRecordValue -InputObject $Annotation -Name W -Required)
    $height = [int](Get-SnipRecordValue -InputObject $Annotation -Name H -Required)
    $properties = [ordered]@{}
    switch ($legacyType.ToLowerInvariant()) {
        'highlight' {
            $canonicalKind = 'Highlight'
            $canonicalGeometry = [pscustomobject]@{
                Type='Bounds'; X=$x; Y=$y; Width=$width; Height=$height
            }
        }
        'rect' {
            $canonicalKind = 'Rectangle'
            $canonicalGeometry = [pscustomobject]@{
                Type='Bounds'; X=$x; Y=$y; Width=$width; Height=$height
            }
        }
        'arrow' {
            $canonicalKind = 'Arrow'
            $canonicalGeometry = [pscustomobject]@{
                Type='Line'
                Start=[pscustomobject]@{X=$x;Y=$y}
                End=[pscustomobject]@{X=($x + $width);Y=($y + $height)}
            }
        }
        'text' {
            $canonicalKind = 'Text'
            $canonicalGeometry = [pscustomobject]@{
                Type='TextBounds'; X=$x; Y=$y; Width=$width; Height=$height
            }
            $properties.Text = Get-SnipRecordValue -InputObject $Annotation -Name Text
            $properties.FontSize = Get-SnipRecordValue -InputObject $Annotation -Name FontSize -Default 0
        }
        default {
            throw [ArgumentException]::new("Unsupported legacy annotation type '$legacyType'.", 'Annotation')
        }
    }

    $arguments = @{
        Kind = $canonicalKind
        Geometry = $canonicalGeometry
        Color = [string](Get-SnipRecordValue -InputObject $Annotation -Name Color -Default '')
        StrokeWidth = [double](Get-SnipRecordValue -InputObject $Annotation -Name StrokeWidth -Default 1.0)
        Opacity = [double](Get-SnipRecordValue -InputObject $Annotation -Name Opacity -Default 1.0)
        Properties = $properties
        Z = [double](Get-SnipRecordValue -InputObject $Annotation -Name Z -Default 0)
    }
    if (-not [string]::IsNullOrWhiteSpace($id)) { $arguments.Id = $id }
    New-SnipAnnotation @arguments
}

# Annotation records are values: no code changes one in place. An edit makes a
# new record (New-SnipAnnotation, Copy-SnipAnnotation, Move-SnipAnnotation,
# Resize-SnipAnnotation all return fresh objects) and replaces the old one in
# the list. That is what lets history, the canvas visuals and the export share
# records instead of copying them. A record is shareable as is when it is not
# a dictionary and carries a nonempty Kind and Id and a Geometry; anything else
# (legacy shapes, records without an Id) goes through Copy-SnipAnnotation.
function Test-SnipSharedAnnotation {
    param([AllowNull()] $Annotation)
    if ($null -eq $Annotation -or $Annotation -is [System.Collections.IDictionary]) {
        return $false
    }
    $properties = $Annotation.PSObject.Properties
    $kind = $properties['Kind']; $geometry = $properties['Geometry']; $id = $properties['Id']
    $null -ne $kind -and $null -ne $geometry -and $null -ne $id -and
        $null -ne $geometry.Value -and
        -not [string]::IsNullOrWhiteSpace([string]$kind.Value) -and
        -not [string]::IsNullOrWhiteSpace([string]$id.Value)
}

# One undo/redo entry: the annotation list and the crop. The list is copied and
# its records shared (see Test-SnipSharedAnnotation), so a snapshot costs one
# list, not a deep copy of every annotation.
function New-SnipEditorSnapshot {
    [CmdletBinding()]
    param(
        [AllowNull()][AllowEmptyCollection()] $Annotations,
        [AllowNull()] $CropRectangle
    )

    $cropCopy = $null
    if ($null -ne $CropRectangle) {
        $cropCopy = [pscustomobject][ordered]@{
            X = [int](Get-SnipRecordValue -InputObject $CropRectangle -Name X -Required)
            Y = [int](Get-SnipRecordValue -InputObject $CropRectangle -Name Y -Required)
            Width = [int](Get-SnipRecordValue -InputObject $CropRectangle -Name Width -Required)
            Height = [int](Get-SnipRecordValue -InputObject $CropRectangle -Name Height -Required)
        }
    }
    $records = [System.Collections.ArrayList]::new()
    if ($null -ne $Annotations) {
        foreach ($annotation in $Annotations) {
            if (Test-SnipSharedAnnotation $annotation) {
                [void]$records.Add($annotation)
            } else {
                [void]$records.Add((Copy-SnipAnnotation -Annotation $annotation))
            }
        }
    }
    [pscustomobject][ordered]@{
        Version = 1
        Annotations = $records
        CropRectangle = $cropCopy
    }
}

function Test-SnipPointNearSegment {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [double]$PointX,
        [Parameter(Mandatory)] [double]$PointY,
        [Parameter(Mandatory)] [double]$StartX,
        [Parameter(Mandatory)] [double]$StartY,
        [Parameter(Mandatory)] [double]$EndX,
        [Parameter(Mandatory)] [double]$EndY,
        [Parameter(Mandatory)] [double]$Tolerance
    )

    $dx = $EndX - $StartX
    $dy = $EndY - $StartY
    $lengthSquared = ($dx * $dx) + ($dy * $dy)
    if ($lengthSquared -le 0) {
        $nearestX = $StartX
        $nearestY = $StartY
    } else {
        $projection = ((($PointX - $StartX) * $dx) + (($PointY - $StartY) * $dy)) / $lengthSquared
        $projection = [math]::Max(0.0, [math]::Min(1.0, $projection))
        $nearestX = $StartX + ($projection * $dx)
        $nearestY = $StartY + ($projection * $dy)
    }
    $distanceX = $PointX - $nearestX
    $distanceY = $PointY - $nearestY
    (($distanceX * $distanceX) + ($distanceY * $distanceY)) -le ($Tolerance * $Tolerance)
}

function Test-SnipAnnotationHit {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Annotation,
        [Parameter(Mandatory)] [double]$ImageX,
        [Parameter(Mandatory)] [double]$ImageY,
        [Parameter(Mandatory)] [double]$Tolerance
    )

    $geometry = $Annotation.Geometry
    if ($null -eq $geometry) { return $false }
    $geometryType = [string](Get-SnipRecordValue -InputObject $geometry -Name Type)
    switch ($geometryType.ToLowerInvariant()) {
        { $_ -in 'bounds', 'textbounds', 'stepbounds' } {
            $x = [double](Get-SnipRecordValue -InputObject $geometry -Name X -Required)
            $y = [double](Get-SnipRecordValue -InputObject $geometry -Name Y -Required)
            $width = [double](Get-SnipRecordValue -InputObject $geometry -Name Width -Required)
            $height = [double](Get-SnipRecordValue -InputObject $geometry -Name Height -Required)
            if ($width -le 0 -or $height -le 0) { return $false }
            return ($ImageX -ge ($x - $Tolerance) -and
                    $ImageY -ge ($y - $Tolerance) -and
                    $ImageX -lt ($x + $width + $Tolerance) -and
                    $ImageY -lt ($y + $height + $Tolerance))
        }
        'line' {
            $start = Get-SnipRecordValue -InputObject $geometry -Name Start -Required
            $end = Get-SnipRecordValue -InputObject $geometry -Name End -Required
            $startX = [double](Get-SnipRecordValue -InputObject $start -Name X -Required)
            $startY = [double](Get-SnipRecordValue -InputObject $start -Name Y -Required)
            $endX = [double](Get-SnipRecordValue -InputObject $end -Name X -Required)
            $endY = [double](Get-SnipRecordValue -InputObject $end -Name Y -Required)
            if ($startX -eq $endX -and $startY -eq $endY) { return $false }
            return Test-SnipPointNearSegment -PointX $ImageX -PointY $ImageY `
                -StartX $startX -StartY $startY -EndX $endX -EndY $endY `
                -Tolerance $Tolerance
        }
        'points' {
            $points = @(Get-SnipRecordValue -InputObject $geometry -Name Points -Required)
            if ($points.Count -eq 0) { return $false }
            if ($points.Count -eq 1) {
                $point = $points[0]
                return Test-SnipPointNearSegment -PointX $ImageX -PointY $ImageY `
                    -StartX (Get-SnipRecordValue -InputObject $point -Name X -Required) `
                    -StartY (Get-SnipRecordValue -InputObject $point -Name Y -Required) `
                    -EndX (Get-SnipRecordValue -InputObject $point -Name X -Required) `
                    -EndY (Get-SnipRecordValue -InputObject $point -Name Y -Required) `
                    -Tolerance $Tolerance
            }
            for ($index = 1; $index -lt $points.Count; $index++) {
                $start = $points[$index - 1]
                $end = $points[$index]
                if (Test-SnipPointNearSegment -PointX $ImageX -PointY $ImageY `
                    -StartX (Get-SnipRecordValue -InputObject $start -Name X -Required) `
                    -StartY (Get-SnipRecordValue -InputObject $start -Name Y -Required) `
                    -EndX (Get-SnipRecordValue -InputObject $end -Name X -Required) `
                    -EndY (Get-SnipRecordValue -InputObject $end -Name Y -Required) `
                    -Tolerance $Tolerance) {
                    return $true
                }
            }
            return $false
        }
        default { return $false }
    }
}

function Get-SnipAnnotationHitView {
    param([Parameter(Mandatory)] $Annotation)

    $kind = Get-SnipRecordValue -InputObject $Annotation -Name Kind
    $geometry = Get-SnipRecordValue -InputObject $Annotation -Name Geometry
    if (-not [string]::IsNullOrWhiteSpace([string]$kind) -and $null -ne $geometry) {
        $id = [string](Get-SnipRecordValue -InputObject $Annotation -Name Id)
        if ([string]::IsNullOrWhiteSpace($id)) {
            throw [ArgumentException]::new(
                'A canonical annotation must own a nonempty stable Id.', 'Annotation')
        }
        return [pscustomobject]@{
            Geometry = $geometry
            Z = [double](Get-SnipRecordValue -InputObject $Annotation -Name Z -Default 0)
        }
    }

    $legacyType = [string](Get-SnipRecordValue -InputObject $Annotation -Name Type -Required)
    $x = [int](Get-SnipRecordValue -InputObject $Annotation -Name X -Required)
    $y = [int](Get-SnipRecordValue -InputObject $Annotation -Name Y -Required)
    $width = [int](Get-SnipRecordValue -InputObject $Annotation -Name W -Required)
    $height = [int](Get-SnipRecordValue -InputObject $Annotation -Name H -Required)
    $geometry = switch ($legacyType.ToLowerInvariant()) {
        { $_ -in 'highlight', 'rect' } {
            [pscustomobject]@{ Type='Bounds'; X=$x; Y=$y; Width=$width; Height=$height }
            break
        }
        'arrow' {
            [pscustomobject]@{
                Type='Line'; Start=[pscustomobject]@{X=$x;Y=$y}
                End=[pscustomobject]@{X=($x + $width);Y=($y + $height)}
            }
            break
        }
        'text' {
            [pscustomobject]@{ Type='TextBounds'; X=$x; Y=$y; Width=$width; Height=$height }
            break
        }
        default {
            throw [ArgumentException]::new(
                "Unsupported legacy annotation type '$legacyType'.", 'Annotation')
        }
    }
    [pscustomobject]@{
        Geometry = $geometry
        Z = [double](Get-SnipRecordValue -InputObject $Annotation -Name Z -Default 0)
    }
}

# Solves one arrow into a shaft segment plus a filled triangular head.
#
# StrokeEndLineCap='Triangle' (WPF) and LineCap::ArrowAnchor (GDI+) draw two
# different, both barely visible, heads. Both renderers consume this instead so
# the on-screen arrow and the exported arrow are the same shape. The shaft stops
# just inside the head's base so the stroke never pokes through the tip.
function Get-SnipArrowGeometry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [double]$StartX,
        [Parameter(Mandatory)] [double]$StartY,
        [Parameter(Mandatory)] [double]$EndX,
        [Parameter(Mandatory)] [double]$EndY,
        [double]$StrokeWidth = 4
    )

    $deltaX = $EndX - $StartX
    $deltaY = $EndY - $StartY
    $length = [math]::Sqrt($deltaX * $deltaX + $deltaY * $deltaY)
    $width = [math]::Max(1.0, [double]$StrokeWidth)
    $headLength = [math]::Max(10.0, 4.0 * $width)
    $headHalf = [math]::Max(5.0, 2.0 * $width)
    if ($length -lt 1e-6) {
        # Degenerate drag: no direction to point in, so there is no head to draw.
        return [pscustomobject][ordered]@{
            Length=0.0; HeadLength=0.0; HeadHalfWidth=0.0
            ShaftEndX=$EndX; ShaftEndY=$EndY
            TipX=$EndX; TipY=$EndY
            LeftX=$EndX; LeftY=$EndY; RightX=$EndX; RightY=$EndY
        }
    }
    # A head longer than the arrow itself would invert the shaft, so cap it.
    if ($headLength -gt $length) { $headLength = $length }
    $unitX = $deltaX / $length
    $unitY = $deltaY / $length
    $baseX = $EndX - $unitX * $headLength
    $baseY = $EndY - $unitY * $headLength
    $shaftInset = [math]::Min($headLength, $headLength * 0.75)

    [pscustomobject][ordered]@{
        Length = $length
        HeadLength = $headLength
        HeadHalfWidth = $headHalf
        ShaftEndX = $EndX - $unitX * $shaftInset
        ShaftEndY = $EndY - $unitY * $shaftInset
        TipX = $EndX
        TipY = $EndY
        LeftX = $baseX - $unitY * $headHalf
        LeftY = $baseY + $unitX * $headHalf
        RightX = $baseX + $unitY * $headHalf
        RightY = $baseY - $unitX * $headHalf
    }
}

# Solves one Steps badge into the square StepBounds geometry the record stores.
# The badge is a palette-filled circle with a contrasting number, so the diameter has
# to grow with the stroke width the user picked while staying legible at the
# smallest one; 28 px is the floor at which the digit still reads.
function Get-SnipStepBadgeGeometry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [double]$CenterX,
        [Parameter(Mandatory)] [double]$CenterY,
        [double]$StrokeWidth = 3
    )

    $width = [math]::Max(0.0, [double]$StrokeWidth)
    $diameter = [int][math]::Max(28.0, [math]::Round(
        (3.0 * $width) + 18.0, 0, [MidpointRounding]::AwayFromZero))
    [pscustomobject][ordered]@{
        Diameter = $diameter
        X = [int][math]::Round($CenterX - ($diameter / 2.0), 0, [MidpointRounding]::AwayFromZero)
        Y = [int][math]::Round($CenterY - ($diameter / 2.0), 0, [MidpointRounding]::AwayFromZero)
        Width = $diameter
        Height = $diameter
        FontSize = [int][math]::Max(11.0, [math]::Round(
            $diameter * 0.5, 0, [MidpointRounding]::AwayFromZero))
    }
}

# Picks the ink for the number on a Steps badge: black or white, whichever reads
# better against the badge fill. The fills are the annotation swatches, which run
# from the near-black mat to a light yellow, so no single ink is legible on all
# of them -- white on Yellow is 1.3:1, black on Black is 1.1:1. The default
# coral takes black at 5.8:1 (white would be 3.7:1). The canvas
# and the exported bitmap both ask this one function, so the two always agree.
function Get-SnipStepBadgeInk {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [ValidateRange(0, 255)] [int]$Red,
        [Parameter(Mandatory)] [ValidateRange(0, 255)] [int]$Green,
        [Parameter(Mandatory)] [ValidateRange(0, 255)] [int]$Blue
    )

    $fill = '#{0:X2}{1:X2}{2:X2}' -f $Red, $Green, $Blue
    $onBlack = Get-SnipContrastRatio -Foreground '#000000' -Background $fill
    $onWhite = Get-SnipContrastRatio -Foreground '#FFFFFF' -Background $fill
    if ($onBlack -ge $onWhite) { 'Black' } else { 'White' }
}

# A text label's style from its record: size, weight, and whether it sits on
# a plate. The plate is black or white, whichever the label's own colour reads
# better on, so the label stays legible over any capture. Records written
# before weight and plate existed read as Semibold with no plate, which is how
# they always drew.
function Get-SnipTextStyle {
    [CmdletBinding()]
    param(
        [AllowNull()] $Properties,
        [AllowEmptyString()] [string]$Color = ''
    )

    if ($null -eq $Properties) { $Properties = @{} }
    $fontSize = [double](Get-SnipRecordValue -InputObject $Properties -Name FontSize -Default 18)
    if ($fontSize -le 0) { $fontSize = 18.0 }
    $weight = [string](Get-SnipRecordValue -InputObject $Properties -Name FontWeight -Default 'Semibold')
    if ($weight -notin @('Regular','Semibold','Bold')) { $weight = 'Semibold' }
    $background = [bool](Get-SnipRecordValue -InputObject $Properties -Name Background -Default $false)
    $plate = $null
    if ($background) {
        # The ink that reads on the label colour is the plate it reads on.
        $plate = 'Black'
        $swatches = Get-SnipMarkSwatches -IncludeAliases
        if ($swatches.Contains($Color)) {
            $channels = Get-SnipColorChannels -Color $swatches[$Color]
            $plate = Get-SnipStepBadgeInk -Red $channels.R -Green $channels.G -Blue $channels.B
        }
    }
    $paddingX = 0.0
    $paddingY = 0.0
    if ($background) {
        $paddingX = [double][math]::Max(3.0, [math]::Round($fontSize * 0.3))
        $paddingY = [double][math]::Max(1.0, [math]::Round($fontSize * 0.12))
    }
    [pscustomobject][ordered]@{
        FontSize = $fontSize
        Weight = $weight
        Background = $background
        Plate = $plate
        PaddingX = $paddingX
        PaddingY = $paddingY
    }
}

function ConvertTo-SnipFontWeight {
    [CmdletBinding()]
    param([AllowEmptyString()] [string]$Weight)

    switch ($Weight) {
        'Regular' { [System.Windows.FontWeights]::Normal }
        'Bold' { [System.Windows.FontWeights]::Bold }
        default { [System.Windows.FontWeights]::SemiBold }
    }
}

# Step numbers are never stored on the record: they are derived from creation
# order among the Step records that still exist. Deleting or undoing one
# therefore renumbers the rest for free, in every consumer at once.
function Get-SnipStepNumbering {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyCollection()] $Annotations)

    $numbering = [System.Collections.ArrayList]::new()
    if ($null -eq $Annotations) { return @() }
    $number = 0
    foreach ($annotation in $Annotations) {
        if ($null -eq $annotation) { continue }
        if ([string](Get-SnipRecordValue -InputObject $annotation -Name Kind) -ne 'Step') {
            continue
        }
        $number++
        [void]$numbering.Add([pscustomobject][ordered]@{
            Id = [string](Get-SnipRecordValue -InputObject $annotation -Name Id)
            Number = $number
        })
    }
    # Emitted unrolled: callers wrap the call in @() and expect the entries,
    # not a single nested array.
    $numbering.ToArray()
}

# One freehand pointer sample as a {X;Y} record, or $null when it lands within
# MinimumDistance of the previous sample. Without the filter a slow drag
# produces thousands of duplicate vertices, which is both a fat record and a
# visibly lumpy Polyline. The caller keeps the stroke in a list and appends,
# so a sample costs the same however long the stroke already is.
function Get-SnipFreehandSample {
    param(
        [AllowNull()] $Last,
        [double]$X,
        [double]$Y,
        [double]$MinimumDistance = 2.0
    )

    $nextX = [int][math]::Round($X, 0, [MidpointRounding]::AwayFromZero)
    $nextY = [int][math]::Round($Y, 0, [MidpointRounding]::AwayFromZero)
    if ($null -ne $Last) {
        $deltaX = $nextX - [int]$Last.X
        $deltaY = $nextY - [int]$Last.Y
        $threshold = [math]::Max(0.0, $MinimumDistance)
        if ((($deltaX * $deltaX) + ($deltaY * $deltaY)) -lt ($threshold * $threshold)) {
            return $null
        }
    }
    [pscustomobject][ordered]@{ X = $nextX; Y = $nextY }
}

# One source of truth for how hard Blur and Pixelate obscure, so the WPF preview
# effect and the flattened export are driven by the same numbers.
function Get-SnipObscureMetrics {
    [CmdletBinding()]
    param(
        [ValidateSet('Blur','Pixelate')] [string]$Mode = 'Blur',
        [double]$StrokeWidth = 3
    )

    $width = [math]::Max(0.0, [double]$StrokeWidth)
    [pscustomobject][ordered]@{
        Mode = $Mode
        BlockSize = [int][math]::Max(6.0, [math]::Round(
            $width * 3.0, 0, [MidpointRounding]::AwayFromZero))
        BlurRadius = [int][math]::Max(2.0, [math]::Round(
            $width * 2.0, 0, [MidpointRounding]::AwayFromZero))
    }
}

function Find-SnipAnnotation {
    [CmdletBinding()]
    param(
        [AllowNull()][AllowEmptyCollection()] $Annotations,
        [Parameter(Mandatory)] [double]$ImageX,
        [Parameter(Mandatory)] [double]$ImageY,
        [double]$Tolerance = 6.0
    )

    if ($null -eq $Annotations) { return $null }
    $safeTolerance = [math]::Max(0.0, $Tolerance)
    $bestSource = $null
    $bestZ = [double]::NegativeInfinity
    $bestIndex = -1
    $index = 0
    foreach ($annotation in $Annotations) {
        try {
            $hitView = Get-SnipAnnotationHitView -Annotation $annotation
            if (-not (Test-SnipAnnotationHit -Annotation $hitView -ImageX $ImageX `
                -ImageY $ImageY -Tolerance $safeTolerance)) {
                $index++
                continue
            }
            $z = [double]$hitView.Z
            if ($null -eq $bestSource -or $z -gt $bestZ -or ($z -eq $bestZ -and $index -gt $bestIndex)) {
                $bestSource = $annotation
                $bestZ = $z
                $bestIndex = $index
            }
        } catch {
            # Malformed or unsupported records are not selectable; one bad
            # compatibility record must not break selection for the whole list.
            Write-Debug "Ignoring malformed annotation at list index $index."
        }
        $index++
    }
    if ($null -eq $bestSource) { return $null }
    try {
        Copy-SnipAnnotation -Annotation $bestSource
    } catch {
        Write-Debug 'The selected annotation could not be normalized safely.'
        return $null
    }
}

function Select-SnipAnnotation {
    [CmdletBinding()]
    param(
        [AllowNull()][AllowEmptyCollection()] $Annotations,
        [Parameter(Mandatory)] [double]$ImageX,
        [Parameter(Mandatory)] [double]$ImageY,
        [double]$Tolerance = 6.0
    )

    $annotation = Find-SnipAnnotation -Annotations $Annotations -ImageX $ImageX `
        -ImageY $ImageY -Tolerance $Tolerance
    if ($null -eq $annotation) { return $null }
    [string]$annotation.Id
}

# The integer extent of a point list, as Measure-Object -Minimum/-Maximum
# reported it, in one pass.
function Get-SnipPointExtent {
    param([Parameter(Mandatory)] [object[]]$Points)

    $minimumX = [double]$Points[0].X; $maximumX = $minimumX
    $minimumY = [double]$Points[0].Y; $maximumY = $minimumY
    foreach ($point in $Points) {
        $pointX = [double]$point.X; $pointY = [double]$point.Y
        if ($pointX -lt $minimumX) { $minimumX = $pointX }
        if ($pointX -gt $maximumX) { $maximumX = $pointX }
        if ($pointY -lt $minimumY) { $minimumY = $pointY }
        if ($pointY -gt $maximumY) { $maximumY = $pointY }
    }
    [pscustomobject]@{
        MinimumX = [int]$minimumX; MaximumX = [int]$maximumX
        MinimumY = [int]$minimumY; MaximumY = [int]$maximumY
    }
}

function Move-SnipAnnotation {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Annotation,
        [Parameter(Mandatory)] [int]$DeltaX,
        [Parameter(Mandatory)] [int]$DeltaY,
        [Parameter(Mandatory)] [int]$SourceWidth,
        [Parameter(Mandatory)] [int]$SourceHeight
    )

    if ($SourceWidth -le 0) {
        throw [ArgumentOutOfRangeException]::new('SourceWidth', 'Source width must be positive.')
    }
    if ($SourceHeight -le 0) {
        throw [ArgumentOutOfRangeException]::new('SourceHeight', 'Source height must be positive.')
    }
    $copy = Copy-SnipAnnotation -Annotation $Annotation
    $geometry = $copy.Geometry
    switch ([string]$geometry.Type) {
        { $_ -in 'Bounds', 'TextBounds', 'StepBounds' } {
            if ([int]$geometry.Width -le 0 -or [int]$geometry.Height -le 0 -or
                [int]$geometry.Width -gt $SourceWidth -or [int]$geometry.Height -gt $SourceHeight) {
                throw [ArgumentException]::new(
                    'Bounds geometry must have positive dimensions no larger than the source.',
                    'Annotation')
            }
            $maxX = [math]::Max(0, $SourceWidth - [int]$geometry.Width)
            $maxY = [math]::Max(0, $SourceHeight - [int]$geometry.Height)
            $geometry.X = [int][math]::Max(0, [math]::Min($maxX, ([int]$geometry.X + $DeltaX)))
            $geometry.Y = [int][math]::Max(0, [math]::Min($maxY, ([int]$geometry.Y + $DeltaY)))
        }
        'Line' {
            $points = @($geometry.Start, $geometry.End)
            $extent = Get-SnipPointExtent -Points $points
            $minimumX = $extent.MinimumX; $maximumX = $extent.MaximumX
            $minimumY = $extent.MinimumY; $maximumY = $extent.MaximumY
            if (($maximumX - $minimumX) -gt ($SourceWidth - 1) -or
                ($maximumY - $minimumY) -gt ($SourceHeight - 1)) {
                throw [ArgumentException]::new(
                    'Line geometry span is larger than the source.', 'Annotation')
            }
            $actualDeltaX = [math]::Max(-$minimumX, [math]::Min(($SourceWidth - 1) - $maximumX, $DeltaX))
            $actualDeltaY = [math]::Max(-$minimumY, [math]::Min(($SourceHeight - 1) - $maximumY, $DeltaY))
            foreach ($point in $points) {
                $point.X = [int]$point.X + [int]$actualDeltaX
                $point.Y = [int]$point.Y + [int]$actualDeltaY
            }
        }
        'Points' {
            $points = @($geometry.Points)
            if ($points.Count -gt 0) {
                $extent = Get-SnipPointExtent -Points $points
                $minimumX = $extent.MinimumX; $maximumX = $extent.MaximumX
                $minimumY = $extent.MinimumY; $maximumY = $extent.MaximumY
                if (($maximumX - $minimumX) -gt ($SourceWidth - 1) -or
                    ($maximumY - $minimumY) -gt ($SourceHeight - 1)) {
                    throw [ArgumentException]::new(
                        'Point geometry span is larger than the source.', 'Annotation')
                }
                $actualDeltaX = [math]::Max(-$minimumX, [math]::Min(($SourceWidth - 1) - $maximumX, $DeltaX))
                $actualDeltaY = [math]::Max(-$minimumY, [math]::Min(($SourceHeight - 1) - $maximumY, $DeltaY))
                foreach ($point in $points) {
                    $point.X = [int]$point.X + [int]$actualDeltaX
                    $point.Y = [int]$point.Y + [int]$actualDeltaY
                }
            }
        }
    }
    $copy
}

# Shifts a point list inside the source, failing when it has no extent or
# cannot fit, and reports its new extent. Points are changed in place: the
# caller passes a fresh copy.
function Invoke-SnipPointGeometryNormalization {
    param(
        [AllowNull()][AllowEmptyCollection()][object[]]$Points,
        [Parameter(Mandatory)][string]$Label,
        [Parameter(Mandatory)][int]$SourceWidth,
        [Parameter(Mandatory)][int]$SourceHeight
    )

    if ($null -eq $Points -or $Points.Count -eq 0) {
        throw [ArgumentException]::new(
            "$Label geometry must contain points.", 'Annotation')
    }
    $minimumX = [int]$Points[0].X
    $maximumX = $minimumX
    $minimumY = [int]$Points[0].Y
    $maximumY = $minimumY
    for ($index = 1; $index -lt $Points.Count; $index++) {
        $pointX = [int]$Points[$index].X
        $pointY = [int]$Points[$index].Y
        $minimumX = [math]::Min($minimumX, $pointX)
        $maximumX = [math]::Max($maximumX, $pointX)
        $minimumY = [math]::Min($minimumY, $pointY)
        $maximumY = [math]::Max($maximumY, $pointY)
    }
    $spanX = [long]$maximumX - [long]$minimumX
    $spanY = [long]$maximumY - [long]$minimumY
    if (($spanX -eq 0 -and $spanY -eq 0) -or
        $spanX -gt ($SourceWidth - 1) -or $spanY -gt ($SourceHeight - 1)) {
        throw [ArgumentException]::new(
            "$Label geometry must have positive extent and fit inside the source.",
            'Annotation')
    }

    $shiftX = 0L
    if ($minimumX -lt 0) {
        $shiftX = -[long]$minimumX
    } elseif ($maximumX -gt ($SourceWidth - 1)) {
        $shiftX = [long]($SourceWidth - 1) - [long]$maximumX
    }
    $shiftY = 0L
    if ($minimumY -lt 0) {
        $shiftY = -[long]$minimumY
    } elseif ($maximumY -gt ($SourceHeight - 1)) {
        $shiftY = [long]($SourceHeight - 1) - [long]$maximumY
    }
    foreach ($point in $Points) {
        $point.X = [int]([long]$point.X + $shiftX)
        $point.Y = [int]([long]$point.Y + $shiftY)
    }

    [pscustomobject]@{
        Points = $Points
        MinimumX = [int]([long]$minimumX + $shiftX)
        MaximumX = [int]([long]$maximumX + $shiftX)
        MinimumY = [int]([long]$minimumY + $shiftY)
        MaximumY = [int]([long]$maximumY + $shiftY)
    }
}

function Resize-SnipAnnotation {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Annotation,
        [Parameter(Mandatory)]
        [ValidateSet('TopLeft','Top','TopRight','Right','BottomRight','Bottom','BottomLeft','Left','Start','End')]
        [string]$Handle,
        [Parameter(Mandatory)] [int]$DeltaX,
        [Parameter(Mandatory)] [int]$DeltaY,
        [Parameter(Mandatory)] [int]$SourceWidth,
        [Parameter(Mandatory)] [int]$SourceHeight
    )

    if ($SourceWidth -le 0) {
        throw [ArgumentOutOfRangeException]::new('SourceWidth', 'Source width must be positive.')
    }
    if ($SourceHeight -le 0) {
        throw [ArgumentOutOfRangeException]::new('SourceHeight', 'Source height must be positive.')
    }
    $copy = Copy-SnipAnnotation -Annotation $Annotation
    $geometry = $copy.Geometry
    $boundsHandles = @('TopLeft','Top','TopRight','Right','BottomRight','Bottom','BottomLeft','Left')
    if ([string]$geometry.Type -in @('Bounds','TextBounds','StepBounds')) {
        if ($Handle -notin $boundsHandles) {
            throw [ArgumentException]::new("Handle '$Handle' cannot resize $($geometry.Type) geometry.", 'Handle')
        }
        $width = [int]$geometry.Width
        $height = [int]$geometry.Height
        if ($width -le 0 -or $height -le 0 -or
            $width -gt $SourceWidth -or $height -gt $SourceHeight) {
            throw [ArgumentException]::new(
                'Bounds geometry must have positive dimensions no larger than the source.',
                'Annotation')
        }
        # Shift the intact starting rectangle inside the source before applying
        # a handle delta, including axes whose edges remain stationary.
        $left = [int][math]::Max(0, [math]::Min($SourceWidth - $width, [int]$geometry.X))
        $top = [int][math]::Max(0, [math]::Min($SourceHeight - $height, [int]$geometry.Y))
        $right = $left + $width
        $bottom = $top + $height
        $movesLeft = $Handle -in @('TopLeft','Left','BottomLeft')
        $movesRight = $Handle -in @('TopRight','Right','BottomRight')
        $movesTop = $Handle -in @('TopLeft','Top','TopRight')
        $movesBottom = $Handle -in @('BottomLeft','Bottom','BottomRight')
        if ($movesLeft) {
            $left = [int][math]::Max(0L, [math]::Min([long]$SourceWidth, [long]$left + [long]$DeltaX))
        }
        if ($movesRight) {
            $right = [int][math]::Max(0L, [math]::Min([long]$SourceWidth, [long]$right + [long]$DeltaX))
        }
        if ($movesTop) {
            $top = [int][math]::Max(0L, [math]::Min([long]$SourceHeight, [long]$top + [long]$DeltaY))
        }
        if ($movesBottom) {
            $bottom = [int][math]::Max(0L, [math]::Min([long]$SourceHeight, [long]$bottom + [long]$DeltaY))
        }

        if ($left -eq $right) {
            if ($movesLeft) {
                $normalizedLeft = [math]::Max(0, $right - 1)
                $normalizedRight = $normalizedLeft + 1
            } else {
                $normalizedLeft = [math]::Min($SourceWidth - 1, $left)
                $normalizedRight = $normalizedLeft + 1
            }
        } else {
            $normalizedLeft = [math]::Min($left, $right)
            $normalizedRight = [math]::Max($left, $right)
        }
        if ($top -eq $bottom) {
            if ($movesTop) {
                $normalizedTop = [math]::Max(0, $bottom - 1)
                $normalizedBottom = $normalizedTop + 1
            } else {
                $normalizedTop = [math]::Min($SourceHeight - 1, $top)
                $normalizedBottom = $normalizedTop + 1
            }
        } else {
            $normalizedTop = [math]::Min($top, $bottom)
            $normalizedBottom = [math]::Max($top, $bottom)
        }
        $geometry.X = [int]$normalizedLeft
        $geometry.Y = [int]$normalizedTop
        $geometry.Width = [int][math]::Max(1, $normalizedRight - $normalizedLeft)
        $geometry.Height = [int][math]::Max(1, $normalizedBottom - $normalizedTop)
        return $copy
    }

    if ([string]$geometry.Type -eq 'Line') {
        if ($Handle -notin @('Start','End')) {
            throw [ArgumentException]::new("Handle '$Handle' cannot resize Line geometry.", 'Handle')
        }
        [void](Invoke-SnipPointGeometryNormalization -Points @($geometry.Start, $geometry.End) -Label Line `
            -SourceWidth $SourceWidth -SourceHeight $SourceHeight)
        $point = if ($Handle -eq 'Start') { $geometry.Start } else { $geometry.End }
        $point.X = [int][math]::Max(0L, [math]::Min([long]($SourceWidth - 1), [long]$point.X + [long]$DeltaX))
        $point.Y = [int][math]::Max(0L, [math]::Min([long]($SourceHeight - 1), [long]$point.Y + [long]$DeltaY))
        [void](Invoke-SnipPointGeometryNormalization -Points @($geometry.Start, $geometry.End) -Label Line `
            -SourceWidth $SourceWidth -SourceHeight $SourceHeight)
        return $copy
    }

    if ([string]$geometry.Type -eq 'Points') {
        if ($Handle -notin $boundsHandles) {
            throw [ArgumentException]::new("Handle '$Handle' cannot resize Points geometry.", 'Handle')
        }
        $normalized = Invoke-SnipPointGeometryNormalization -Points @($geometry.Points) -Label Points `
            -SourceWidth $SourceWidth -SourceHeight $SourceHeight
        $points = @($normalized.Points)
        $minimumX = [double]$normalized.MinimumX
        $maximumX = [double]$normalized.MaximumX
        $minimumY = [double]$normalized.MinimumY
        $maximumY = [double]$normalized.MaximumY
        $movesLeft = $Handle -in @('TopLeft','Left','BottomLeft')
        $movesRight = $Handle -in @('TopRight','Right','BottomRight')
        $movesTop = $Handle -in @('TopLeft','Top','TopRight')
        $movesBottom = $Handle -in @('BottomLeft','Bottom','BottomRight')

        $anchorX = if ($movesLeft) { $maximumX } else { $minimumX }
        $movingOriginalX = if ($movesLeft) { $minimumX } else { $maximumX }
        $movingNewX = if ($movesLeft -or $movesRight) {
            [int][math]::Max(0L, [math]::Min([long]($SourceWidth - 1), [long]$movingOriginalX + [long]$DeltaX))
        } else { $movingOriginalX }
        $anchorY = if ($movesTop) { $maximumY } else { $minimumY }
        $movingOriginalY = if ($movesTop) { $minimumY } else { $maximumY }
        $movingNewY = if ($movesTop -or $movesBottom) {
            [int][math]::Max(0L, [math]::Min([long]($SourceHeight - 1), [long]$movingOriginalY + [long]$DeltaY))
        } else { $movingOriginalY }

        foreach ($point in $points) {
            if ($movesLeft -or $movesRight) {
                $ratioX = if ($movingOriginalX -eq $anchorX) { 0.0 } else {
                    ([double]$point.X - $anchorX) / ($movingOriginalX - $anchorX)
                }
                $scaledX = $anchorX + ($ratioX * ($movingNewX - $anchorX))
                $point.X = [int][math]::Max(0, [math]::Min($SourceWidth - 1,
                    [math]::Round($scaledX, 0, [MidpointRounding]::AwayFromZero)))
            }
            if ($movesTop -or $movesBottom) {
                $ratioY = if ($movingOriginalY -eq $anchorY) { 0.0 } else {
                    ([double]$point.Y - $anchorY) / ($movingOriginalY - $anchorY)
                }
                $scaledY = $anchorY + ($ratioY * ($movingNewY - $anchorY))
                $point.Y = [int][math]::Max(0, [math]::Min($SourceHeight - 1,
                    [math]::Round($scaledY, 0, [MidpointRounding]::AwayFromZero)))
            }
        }
        [void](Invoke-SnipPointGeometryNormalization -Points $points -Label Points `
            -SourceWidth $SourceWidth -SourceHeight $SourceHeight)
        return $copy
    }

    # Unknown future geometry is copied but intentionally not transformed.
    $copy
}

function Get-SnipCropRectangle {
    [CmdletBinding()]
    param(
        [AllowNull()] $Candidate,
        [Parameter(Mandatory)] [int]$SourceWidth,
        [Parameter(Mandatory)] [int]$SourceHeight,
        [ValidateSet('Free','Original','1:1','4:3','16:9')] [string]$Preset = 'Free'
    )

    if ($SourceWidth -le 0) {
        throw [ArgumentOutOfRangeException]::new('SourceWidth', 'Source width must be positive.')
    }
    if ($SourceHeight -le 0) {
        throw [ArgumentOutOfRangeException]::new('SourceHeight', 'Source height must be positive.')
    }
    $toIntegerRectangle = {
        param([double]$RectX, [double]$RectY, [double]$RectWidth, [double]$RectHeight)
        $integerX = [int][math]::Round($RectX, 0, [MidpointRounding]::AwayFromZero)
        $integerY = [int][math]::Round($RectY, 0, [MidpointRounding]::AwayFromZero)
        $integerWidth = [int][math]::Round($RectWidth, 0, [MidpointRounding]::AwayFromZero)
        $integerHeight = [int][math]::Round($RectHeight, 0, [MidpointRounding]::AwayFromZero)
        if ($integerWidth -le 0 -or $integerHeight -le 0 -or
            $integerX -ge $SourceWidth -or $integerY -ge $SourceHeight) {
            return $null
        }
        $integerX = [int][math]::Max(0, $integerX)
        $integerY = [int][math]::Max(0, $integerY)
        $integerWidth = [int][math]::Min($integerWidth, $SourceWidth - $integerX)
        $integerHeight = [int][math]::Min($integerHeight, $SourceHeight - $integerY)
        if ($integerWidth -le 0 -or $integerHeight -le 0) { return $null }
        [pscustomobject][ordered]@{
            X=$integerX; Y=$integerY; Width=$integerWidth; Height=$integerHeight
        }
    }.GetNewClosure()

    $usedFullSource = $null -eq $Candidate
    if ($usedFullSource) {
        $left = 0
        $top = 0
        $right = $SourceWidth
        $bottom = $SourceHeight
    } else {
        $candidateX = [double](Get-SnipRecordValue -InputObject $Candidate -Name X -Required)
        $candidateY = [double](Get-SnipRecordValue -InputObject $Candidate -Name Y -Required)
        $candidateWidth = [double](Get-SnipRecordValue -InputObject $Candidate -Name Width -Required)
        $candidateHeight = [double](Get-SnipRecordValue -InputObject $Candidate -Name Height -Required)
        if ($candidateWidth -eq 0 -or $candidateHeight -eq 0) { return $null }
        $candidateRight = $candidateX + $candidateWidth
        $candidateBottom = $candidateY + $candidateHeight
        # Keep the clamp in floating-point space. Mixing integer and double
        # arguments makes PowerShell bind Math.Min/Max to an integer overload,
        # which truncates midpoint coordinates before the explicit rounding step.
        $left = [math]::Max(0.0, [math]::Min($candidateX, $candidateRight))
        $top = [math]::Max(0.0, [math]::Min($candidateY, $candidateBottom))
        $right = [math]::Min([double]$SourceWidth, [math]::Max($candidateX, $candidateRight))
        $bottom = [math]::Min([double]$SourceHeight, [math]::Max($candidateY, $candidateBottom))
    }
    $width = [double]($right - $left)
    $height = [double]($bottom - $top)
    if ($width -le 0 -or $height -le 0) { return $null }

    if ($Preset -eq 'Free') {
        return & $toIntegerRectangle $left $top $width $height
    }

    $isPortrait = if ($usedFullSource) {
        $SourceHeight -gt $SourceWidth
    } else {
        $height -gt $width
    }
    $targetAspect = switch ($Preset) {
        'Original' { [double]$SourceWidth / [double]$SourceHeight }
        '1:1' { 1.0 }
        '4:3' { if ($isPortrait) { 3.0 / 4.0 } else { 4.0 / 3.0 } }
        '16:9' { if ($isPortrait) { 9.0 / 16.0 } else { 16.0 / 9.0 } }
    }
    $currentAspect = [double]$width / [double]$height
    if ($currentAspect -gt $targetAspect) {
        $targetHeight = $height
        $targetWidth = [int][math]::Round($targetHeight * $targetAspect, 0,
            [MidpointRounding]::AwayFromZero)
    } else {
        $targetWidth = $width
        $targetHeight = [int][math]::Round($targetWidth / $targetAspect, 0,
            [MidpointRounding]::AwayFromZero)
    }
    $targetWidth = [int][math]::Max(1, [math]::Min($width, $targetWidth))
    $targetHeight = [int][math]::Max(1, [math]::Min($height, $targetHeight))
    $offsetX = [int][math]::Round(($width - $targetWidth) / 2.0, 0,
        [MidpointRounding]::AwayFromZero)
    $offsetY = [int][math]::Round(($height - $targetHeight) / 2.0, 0,
        [MidpointRounding]::AwayFromZero)
    & $toIntegerRectangle ($left + $offsetX) ($top + $offsetY) $targetWidth $targetHeight
}

function Set-SnipCrop {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [ValidateSet('Apply','Reset')] [string]$Action,
        [AllowNull()] $Candidate,
        [Parameter(Mandatory)] [int]$SourceWidth,
        [Parameter(Mandatory)] [int]$SourceHeight,
        [ValidateSet('Free','Original','1:1','4:3','16:9')] [string]$Preset = 'Free'
    )

    if ($Action -eq 'Reset') { return $null }
    Get-SnipCropRectangle -Candidate $Candidate -SourceWidth $SourceWidth `
        -SourceHeight $SourceHeight -Preset $Preset
}

function Get-TrimmedRecent {
    # Keep only the top N items (for capping unbounded undo/redo stacks).
    # $Items is expected in most-recent-first order, matching [Stack].ToArray().
    param(
        [AllowNull()][AllowEmptyCollection()] $Items,
        [int]$MaxDepth = 100
    )
    if ($null -eq $Items) { return @() }
    $arr = @($Items)
    if ($arr.Count -le $MaxDepth) { return $arr }
    return $arr[0..($MaxDepth - 1)]
}

function Test-IsSelfWindowHandle {
    # True when $Hwnd is one of SnipIT's own registered window handles.
    # Used by the window-capture path to avoid snapshotting our own UI
    # when the foreground window is SnipIT (tray balloon, widget, preview).
    param(
        [AllowNull()] $Hwnd,
        [AllowNull()][AllowEmptyCollection()] $SelfWindowHandles
    )
    if ($null -eq $Hwnd) { return $false }
    if ($Hwnd -eq 0) { return $false }
    if ($null -eq $SelfWindowHandles) { return $false }
    foreach ($h in @($SelfWindowHandles)) {
        if ($null -eq $h) { continue }
        if ($h -eq 0) { continue }
        if ($h -eq $Hwnd) { return $true }
    }
    return $false
}

function Resolve-WindowCaptureTarget {
    # Pure decision layer for active-window capture. Returns the HWND we
    # should capture, or $null to signal "skip this target, caller should
    # fall back (typically to the full virtual desktop)".
    #
    # - No foreground window (zero handle)      => FallbackHwnd, else $null
    # - Foreground belongs to SnipIT          => FallbackHwnd, else $null
    # - Anything else                         => the HWND unchanged
    #
    # FallbackHwnd is the last foreground window that was not SnipIT's. Clicking
    # the widget's Window button or the tray menu hands the foreground to
    # SnipIT itself, so without it those entry points could never find a target.
    param(
        [AllowNull()] $ForegroundHwnd,
        [AllowNull()][AllowEmptyCollection()] $SelfWindowHandles,
        [AllowNull()] $FallbackHwnd,
        [switch]$ForegroundIsSelf
    )
    $fallback = $null
    if ($null -ne $FallbackHwnd -and $FallbackHwnd -ne 0 -and
        -not (Test-IsSelfWindowHandle -Hwnd $FallbackHwnd -SelfWindowHandles $SelfWindowHandles)) {
        $fallback = $FallbackHwnd
    }
    if ($null -eq $ForegroundHwnd) { return $fallback }
    if ($ForegroundHwnd -eq 0) { return $fallback }
    if ($ForegroundIsSelf -or
        (Test-IsSelfWindowHandle -Hwnd $ForegroundHwnd -SelfWindowHandles $SelfWindowHandles)) {
        return $fallback
    }
    return $ForegroundHwnd
}

function Get-SnipContrastRatio {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Foreground,
        [Parameter(Mandatory)] [string]$Background
    )

    function ConvertFrom-SnipHexColor {
        param([Parameter(Mandatory)] [string]$Hex)

        $value = $Hex.TrimStart('#')
        if ($value.Length -eq 8) {
            $alpha = [Convert]::ToInt32($value.Substring(0, 2), 16) / 255.0
            $offset = 2
        } elseif ($value.Length -eq 6) {
            $alpha = 1.0
            $offset = 0
        } else {
            throw [ArgumentException]::new('Expected #RRGGBB or #AARRGGBB')
        }
        $rgb = 0, 2, 4 | ForEach-Object {
            [Convert]::ToInt32($value.Substring($offset + $_, 2), 16)
        }
        [pscustomobject]@{ Alpha = $alpha; R = $rgb[0]; G = $rgb[1]; B = $rgb[2] }
    }

    function Get-RelativeLuminance {
        param([Parameter(Mandatory)] [double[]]$Rgb)

        $channels = $Rgb | ForEach-Object {
            $channel = $_ / 255.0
            if ($channel -le 0.03928) {
                $channel / 12.92
            } else {
                [math]::Pow(($channel + 0.055) / 1.055, 2.4)
            }
        }
        0.2126 * $channels[0] + 0.7152 * $channels[1] + 0.0722 * $channels[2]
    }

    $foregroundColor = ConvertFrom-SnipHexColor -Hex $Foreground
    $backgroundColor = ConvertFrom-SnipHexColor -Hex $Background
    $composite = @(
        $foregroundColor.R * $foregroundColor.Alpha + $backgroundColor.R * (1 - $foregroundColor.Alpha)
        $foregroundColor.G * $foregroundColor.Alpha + $backgroundColor.G * (1 - $foregroundColor.Alpha)
        $foregroundColor.B * $foregroundColor.Alpha + $backgroundColor.B * (1 - $foregroundColor.Alpha)
    )
    $foregroundLuminance = Get-RelativeLuminance -Rgb $composite
    $backgroundLuminance = Get-RelativeLuminance -Rgb @(
        $backgroundColor.R, $backgroundColor.G, $backgroundColor.B
    )
    [math]::Round(
        ([math]::Max($foregroundLuminance, $backgroundLuminance) + 0.05) /
        ([math]::Min($foregroundLuminance, $backgroundLuminance) + 0.05),
        2
    )
}

# Splits one colour into its four channels. -Color takes anything exposing byte
# A/R/G/B -- a WPF Color, a Drawing Color, a pscustomobject -- or a '#RRGGBB' /
# '#AARRGGBB' string, so every colour helper below stays arithmetic on integers
# and stays testable on a machine with no WPF.
#
# The result carries both spellings back: .Hex is '#AARRGGBB' for round-tripping
# a whole colour, .Rgb is '#RRGGBB' for identity comparisons where alpha is not
# part of the question -- which is how the accent swap recognises a colour as a
# member of the accent family whatever transparency the key applies to it.
function Get-SnipColorChannels {
    [CmdletBinding()]
    param([Parameter(Mandatory, Position = 0)] $Color)

    if ($Color -is [string]) {
        $value = $Color.TrimStart('#')
        if ($value.Length -eq 8) {
            $alpha = [Convert]::ToInt32($value.Substring(0, 2), 16)
            $offset = 2
        } elseif ($value.Length -eq 6) {
            $alpha = 255
            $offset = 0
        } else {
            throw [ArgumentException]::new('Expected #RRGGBB or #AARRGGBB')
        }
        $channels = 0, 2, 4 | ForEach-Object {
            [Convert]::ToInt32($value.Substring($offset + $_, 2), 16)
        }
        $red, $green, $blue = $channels
    } else {
        $malformed = [ArgumentException]::new(
            'Expected a colour with A/R/G/B bytes or a #RRGGBB / #AARRGGBB string')
        if ($null -eq $Color) { throw $malformed }
        $members = $Color.psobject.Properties
        foreach ($channel in 'A', 'R', 'G', 'B') {
            if ($null -eq $members[$channel]) { throw $malformed }
        }
        try {
            $alpha = [int]$Color.A
            $red = [int]$Color.R
            $green = [int]$Color.G
            $blue = [int]$Color.B
        } catch { throw $malformed }
    }
    foreach ($channel in $alpha, $red, $green, $blue) {
        if ($channel -lt 0 -or $channel -gt 255) {
            throw [ArgumentException]::new('Colour channels must be 0..255')
        }
    }

    [pscustomobject]@{
        A = $alpha
        R = $red
        G = $green
        B = $blue
        Hex = ('#{0:X2}{1:X2}{2:X2}{3:X2}' -f $alpha, $red, $green, $blue)
        Rgb = ('#{0:X2}{1:X2}{2:X2}' -f $red, $green, $blue)
    }
}

# ---------------------------------------------------------------------------
# Darkroom: SnipIT's one palette.
#
# Every colour the app spends on its own chrome is a token in this table and
# nowhere else. A dark mat sits under the capture like a print in a darkroom,
# the chrome and panels step up from it in small opaque increments, and two
# hues carry all of the meaning:
#
#   cyan  (Accent)  is the app talking -- focus, selection, the active tool,
#                   the primary button, toggles, the capture outline.
#   coral (Mark)    is the user talking -- the default colour of every mark
#                   they draw. The chrome never spends it.
#
# The values are hardened for a Citrix full-desktop session, where HDX encodes
# the screen lossily, ClearType may be off and WPF may render in software:
#
#   - Every surface is opaque. Fluent's translucent white washes are resolved
#     to the opaque token they read as ($script:SnipFluentBrushTokens), and
#     AccentDim is the cyan-over-chrome mix precomputed, not an alpha brush.
#   - Line is #4A4C55, not the mock's #3A3B42: a hairline at 1.2:1 dissolves
#     under compression, this one holds 1.9:1 on chrome and 1.8:1 on panel.
#   - Ink3 is #9799A2, lifted from the mock's #8B8D96 so tertiary text clears
#     4.5:1 on mat, chrome, panel and raised alike.
#
# Contrast (WCAG 2.x), text on surface:
#             Mat    Chrome  Panel  Raised
#   Ink      15.19   13.96   12.80  10.99
#   Ink2      7.48    6.87    6.30   5.41
#   Ink3      6.31    5.80    5.32   4.56
#   Accent    9.92    9.11    8.35   7.17   (6.77 on AccentDim)
#   Error     8.83    8.11    7.44   6.38
#   Success   8.83    8.11    7.44   6.39
#   OnAccent on Accent 8.37. Disabled is 2.79 on chrome by design (WCAG exempts
#   inactive controls). Mark is 4.51 on chrome as a swatch, never text.
#
# Each token is published to WPF as Snip<Token>Brush and Snip<Token>Color (see
# Register-SnipDarkroomResources), and the stock Fluent keys are repainted with
# the same values, so a surface can name either and get the same colour.
$script:SnipDarkroomTokens = [ordered]@{
    Mat = '#16171A'         # the canvas mat behind the capture
    Chrome = '#1E1F23'      # window ground, top bar, rail, status bar, caption
    Panel = '#25262B'       # inspector, dialogs, menus, tooltips
    Raised = '#303137'      # buttons and inputs at rest, hovered rows
    Hover = '#3A3B42'       # a raised control under the pointer
    Line = '#4A4C55'        # borders and dividers, one weight everywhere
    Ink = '#ECECEE'         # primary text and glyphs
    Ink2 = '#A6A7AE'        # secondary text
    Ink3 = '#9799A2'        # tertiary text: captions, readouts, shortcuts
    Disabled = '#62646C'    # unavailable controls (not text-critical)
    Accent = '#4FD1E8'      # cyan: the app's one signal colour
    OnAccent = '#0B2A30'    # ink on an Accent fill
    AccentDim = '#25383F'   # selected / active fill: 14 % Accent over Chrome, opaque
    Mark = '#F2445A'        # coral: the default annotation colour
    Highlight = '#80FFD60A' # the highlighter's default: yellow at 50 %
    Error = '#FF99A4'       # error text
    Success = '#6CCB5F'     # success text
}

# The palette as an object of '#RRGGBB' (or '#AARRGGBB') strings, in the order
# above. A copy, so a caller can never edit the table everyone reads.
function Get-SnipDarkroomPalette {
    [CmdletBinding()]
    param()

    $copy = [ordered]@{}
    foreach ($entry in $script:SnipDarkroomTokens.GetEnumerator()) {
        $copy[$entry.Key] = $entry.Value
    }
    [pscustomobject]$copy
}

# The WPF resource key a token is published under: Snip<Token>Brush for the
# frozen SolidColorBrush, Snip<Token>Color for the Color.
function Get-SnipDarkroomResourceKey {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)] [string]$Token,
        [ValidateSet('Brush', 'Color')] [string]$Kind = 'Brush'
    )

    if (-not $script:SnipDarkroomTokens.Contains($Token)) {
        throw [ArgumentException]::new("Unknown Darkroom token '$Token'", 'Token')
    }
    "Snip$Token$Kind"
}

# What the Darkroom makes of Microsoft's Fluent Dark dictionary: every Fluent
# key SnipIT repaints, grouped by the Darkroom token it takes. Nothing else in
# Fluent changes, and SnipIT still owns no styles or templates of its own.
#
#   - Surfaces, bars, cards, borders and text take the opaque token they read
#     as over the Fluent ground (#202020): the 6 % white wash of a control at
#     rest is Raised, the 8 % hover wash Hover, a stroke Line, and primary,
#     secondary, tertiary and disabled text Ink, Ink2, Ink3 and Disabled. No
#     translucent wash is left for Citrix to encode over whatever is behind it.
#   - Every accent takes the fixed cyan family (Get-SnipAccentPalette) one rung
#     per Fluent variant. Fluent Dark fills with the Windows accent's Light2
#     tint, so Light2 lands on the cyan base and the rest of the family keeps
#     its place around it. The Windows accent is never read, so SnipIT looks
#     the same whatever colour the taskbar is.
#   - A checked toggle is the dim cyan plate with cyan ink, focus is a cyan
#     ring over a mat keyline, and ink drawn on an accent fill is the on-accent
#     teal. 'Token@AA' keeps Fluent's alpha AA over the token.
#   - Hues with a meaning of their own (caution yellow, status backgrounds),
#     fully transparent keys and the near-black smoke and shadow washes stay
#     exactly as Fluent ships them.
#
# Brush keys, Color keys and gradient brushes are listed apart because the type
# of each key is Fluent's, not ours. A gradient is a copy of Fluent's own brush
# with its stops repainted in order; '-' keeps the colour Fluent's stop shows.
# Such a stop can hold a reference to another key (MenuPopupBrush's middle
# stop names ControlMediumColor), so it takes the colour the reference
# resolves to: the copy can then be frozen and looks exactly like Fluent's.
#
# The tables cover the union of the keys .NET 9's and .NET 10's Fluent Dark
# dictionaries carry (PowerShell 7.5 and 7.6); a key one runtime lacks is an
# unused resource there. The interactive suite fails on any colour key a
# runtime's Fluent adds that the tables neither cover nor deliberately leave.
#
# Get-SnipThemeDictionary turns the tables into one frozen dictionary per
# process, and Initialize-SnipWindowTheme merges it after Fluent's, so it wins
# every lookup without writing a single key into Fluent.
$script:SnipFluentBrushTokens = [ordered]@{
    Mat = '
        ControlOnImageFillColorTertiaryBrush FocusStrokeColorInnerBrush
        SolidBackgroundFillColorBaseAltBrush'
    Chrome = '
        ApplicationBackgroundBrush ApplicationBackgroundColorDarkBrush
        ApplicationBackgroundColorLightBrush CalendarViewBackground ContentDialogBackground
        ControlFillColorInputActiveBrush ControlOnImageFillColorDefaultBrush
        ControlOnImageFillColorDisabledBrush ControlOnImageFillColorSecondaryBrush
        DatePickerBackgroundFocused LoadingScreenBackground MessageBoxBackground
        NavigationWindowBackground SolidBackgroundFillColorBaseBrush
        SolidBackgroundFillColorSecondaryBrush TextControlBackgroundFocused WindowBackground'
    Panel = '
        ButtonBackgroundDisabled ButtonBackgroundPressed CardBackground CardBackgroundDisabled
        CardBackgroundFillColorDefaultBrush CardBackgroundFillColorSecondaryBrush
        CardBackgroundPressed CardFooterBackground
        CheckBoxCheckBackgroundFillUncheckedPointerOver ComboBoxBackgroundDisabled
        ComboBoxBackgroundPressed ComboBoxDropDownBackground
        ComboBoxDropDownBackgroundPointerPressed ContentDialogTopOverlay ContextMenuBackground
        ControlAltFillColorTertiaryBrush ControlFillColorDisabledBrush
        ControlFillColorTertiaryBrush DataGridHeaderBackground DataGridHeaderBackgroundPressed
        DataGridHeaderBackgroundSelected DatePickerPopupBackground ExpanderContentBackground
        ExpanderHeaderBackground FlyoutBackground FrameMenuItemBackgroundSelected
        GridsplitterBackgroundPointerOver GridViewColumnHeaderBackgroundPressed
        HyperlinkButtonBackgroundPressed InfoBarInformationalSeverityBackgroundBrush
        LayerFillColorAltBrush LayerFillColorDefaultBrush LayerOnAcrylicFillColorDefaultBrush
        LayerOnMicaBaseAltFillColorDefaultBrush LayerOnMicaBaseAltFillColorTertiaryBrush
        ListBoxBackground ListBoxItemUnselectedBackgroundPointerOverThemeBrush
        MenuBarItemBackgroundMousePointer MenuBarItemBackgroundPointerOver
        MenuBarItemBackgroundSelected MessageBoxTopOverlay NavigationViewContentBackground
        NavigationViewItemBackgroundPressed RadioButtonOuterEllipseFillPointerOver
        RepeatButtonBackgroundDisabled RepeatButtonBackgroundPressed
        ScrollBarTrackFillPointerOver SnackBarBackground
        SolidBackgroundFillColorQuarternaryBrush SolidBackgroundFillColorTertiaryBrush
        StatusBarItemBackgroundDisabled SubtleFillColorTertiaryBrush
        SystemFillColorAttentionBackgroundBrush SystemFillColorNeutralBackgroundBrush
        TabViewItemHeaderBackgroundSelected TextControlBackgroundDisabled
        TextControlButtonBackgroundPressed TimePickerButtonBackground
        TimePickerButtonBackgroundDisabled TimePickerButtonBackgroundPressed
        ToggleButtonBackgroundDisabled ToggleButtonBackgroundPressed
        ToggleSwitchFillOffPointerOver ToolTipBackground ToolTipBackgroundBrush'
    Raised = '
        ButtonBackground CalendarViewItemBackgroundPointerOver
        CheckBoxCheckBackgroundFillUncheckedPressed ComboBoxBackground ComboBoxBackgroundFocused
        ComboBoxDropDownBackgroundPointerOver ComboBoxFocusedDropDownBackgroundPointerPressed
        ComboBoxItemBackgroundSelected ControlAltFillColorQuarternaryBrush
        ControlFillColorDefaultBrush DataGridHeaderBackgroundPointerOver DatePickerBackground
        GridsplitterBackgroundPressed GridViewColumnHeaderBackgroundPointerOver
        HyperlinkButtonBackgroundPointerOver LayerOnMicaBaseAltFillColorSecondaryBrush
        ListViewItemBackgroundPointerOver NavigationViewItemBackgroundPointerOver
        NavigationViewItemBackgroundSelected NavigationViewItemBackgroundSelectedLeftFluent
        RadioButtonOuterEllipseFillPressed RepeatButtonBackground
        SubtleFillColorSecondaryBrush SystemFillColorSolidAttentionBackgroundBrush
        SystemFillColorSolidNeutralBackgroundBrush TextControlBackground
        TextControlButtonBackgroundPointerOver ToggleButtonBackground
        TreeViewItemBackgroundPointerOver TreeViewItemBackgroundSelected'
    Hover = '
        ButtonBackgroundPointerOver CardBackgroundPointerOver ComboBoxBackgroundPointerOver
        ControlFillColorSecondaryBrush DatePickerBackgroundPointerOver
        GridViewColumnHeaderGripperThumbFill RepeatButtonBackgroundPointerOver
        TextControlBackgroundPointerOver TimePickerButtonBackgroundPointerOver
        ToggleButtonBackgroundPointerOver'
    Line = '
        ButtonBorderBrushDisabled ButtonBorderBrushPressed CalendarViewBorderBrush
        CardBorderBrush CardBorderBrushDisabled CardBorderBrushPressed
        CardStrokeColorDefaultBrush CardStrokeColorDefaultSolidBrush
        CheckBoxCheckBackgroundStrokeUncheckedDisabled
        CheckBoxCheckBackgroundStrokeUncheckedPressed ComboBoxBorderBrushDisabled
        ComboBoxBorderBrushPressed ComboBoxDropDownBorderBrush ContentDialogBorderBrush
        ContentDialogSeparatorBorderBrush ContextMenuBorderBrush
        ControlSolidFillColorDefaultBrush ControlStrokeColorDefaultBrush
        ControlStrokeColorForStrongFillWhenOnImageBrush ControlStrokeColorSecondaryBrush
        ControlStrongFillColorDisabledBrush ControlStrongStrokeColorDisabledBrush
        DataGridHeaderBorderBrush DataGridHeaderBorderBrushDisabled
        DataGridHeaderBorderBrushPointerOver DataGridHeaderBorderBrushPressed
        DataGridHeaderBorderBrushSelected DataGridHeaderSeparatorBrush
        DividerStrokeColorDefaultBrush ExpanderHeaderBorderBrush
        ExpanderHeaderBorderPointerOverBrush ExpanderHeaderDisabledBorderBrush
        FlyoutBorderBrush InfoBarBorderBrush MenuBarItemBorderBrush
        MessageBoxSeparatorBorderBrush NavigationViewContentGridBorderBrush
        NavigationViewItemSeparatorForeground ProgressBarBorderBrush
        RadioButtonOuterEllipseCheckedFillDisabled
        RadioButtonOuterEllipseCheckedStrokeDisabled RadioButtonOuterEllipseStrokeDisabled
        RadioButtonOuterEllipseStrokePressed RepeatButtonBorderBrushDisabled
        RepeatButtonBorderBrushPressed SeparatorBorderBrush SliderOuterThumbBackground
        SnackBarBorderBrush SurfaceStrokeColorDefaultBrush SurfaceStrokeColorFlyoutBrush
        SurfaceStrokeColorInverseBrush TabViewBorderBrush TabViewSelectedItemBorderBrush
        TextControlBorderBrushDisabled ThumbBackgroundDisabled
        TimePickerButtonBorderBrushDisabled TimePickerButtonBorderBrushPressed
        ToggleButtonBackgroundCheckedDisabled ToggleButtonBorderBrushDisabled
        ToggleButtonBorderBrushPressed ToggleSwitchFillOnDisabled
        ToggleSwitchStrokeOffDisabled ToggleSwitchStrokeOnDisabled ToolTipBorderBrush'
    Ink = '
        BreadcrumbBarCurrentNormalForegroundBrush BreadcrumbBarNormalForegroundBrush
        ButtonForeground ButtonForegroundPointerOver CalendarViewForeground CardForeground
        CardForegroundPointerOver CheckBoxForegroundUnchecked ComboBoxDropDownForeground
        ComboBoxForeground ComboBoxForegroundFocused ComboBoxForegroundFocusedPressed
        ComboBoxForegroundPointerOver ComboBoxForegroundPressed ComboBoxItemForeground
        ComboBoxItemForegroundSelected ContentDialogForeground ContextMenuForeground
        DataGridColumnHeaderForeground DatePickerForeground DatePickerTextBoxCaretBrush
        DatePickerTextBoxForeground ExpanderHeaderForeground FrameForeground
        GroupBoxHeaderForeground InfoBarTitleForeground LabelForeground ListBoxItemForeground
        ListBoxItemSelectedForegroundThemeBrush ListViewItemForeground LoadingScreenForeground
        MenuBarForeground MessageBoxForeground NavigationViewItemForeground
        NavigationViewItemForegroundLeftFluent NavigationViewItemForegroundPointerOver
        NavigationViewItemForegroundPointerOverLeftFluent NavigationWindowForeground
        PageForeground RadioButtonForeground RepeatButtonForeground SnackBarForeground
        TabViewForeground TabViewItemForegroundSelected TextControlForeground
        TextControlForegroundFocused TextControlForegroundPointerOver
        TextFillColorDarkInverseBrush TextFillColorLightPrimaryBrush TextFillColorPrimaryBrush
        TimePickerButtonForegroundPointerOver ToggleButtonForeground
        ToggleSwitchContentForeground ToolTipForeground ToolTipForegroundBrush
        TreeViewItemForeground WindowForeground'
    Ink2 = '
        BreadcrumbBarHoverForegroundBrush ButtonForegroundPressed CalendarViewButtonForeground
        CalendarViewNavigationButtonForeground CardForegroundPressed
        ComboBoxDropDownGlyphForeground ComboBoxDropDownGlyphForegroundFocused
        ComboBoxDropDownGlyphForegroundFocusedPressed ComboBoxEditableDropDownGlyphForeground
        ControlStrongFillColorLightBrush GridViewColumnHeaderForeground
        NavigationViewItemForegroundPressed RepeatButtonForegroundPressed
        TextControlButtonForeground TextControlButtonForegroundPointerOver
        TextControlPlaceholderForeground TextFillColorLightSecondaryBrush
        TextFillColorSecondaryBrush TimePickerButtonForegroundDefault
        TimePickerButtonForegroundPressed ToggleButtonForegroundPressed
        ToggleSwitchKnobFillOff ToggleSwitchKnobFillOffPointerOver
        ToggleSwitchKnobFillOffPressed'
    Ink3 = '
        CheckBoxCheckBackgroundStrokeUnchecked
        CheckBoxCheckBackgroundStrokeUncheckedPointerOver ControlStrongFillColorDefaultBrush
        ControlStrongStrokeColorDefaultBrush DataGridColumnFloatingHeaderBorderBrush
        DataGridHeaderDropSeparatorBackground GridsplitterForeground
        KeyboardFocusBorderColorBrush ProgressBarBackground RadioButtonOuterEllipseStroke
        RadioButtonOuterEllipseStrokePointerOver ResizeGripForeground
        ScrollBarButtonArrowForeground ScrollBarThumbFill SliderTickBarFill SliderTrackFill
        SliderTrackFillPointerOver SystemFillColorNeutralBrush
        SystemFillColorSolidNeutralBrush TextControlButtonForegroundPressed
        TextFillColorLightTertiaryBrush TextFillColorTertiaryBrush ThumbBackground
        ToggleButtonForegroundCheckedDisabled ToggleSwitchKnobFillOnDisabled
        ToggleSwitchStrokeOff ToggleSwitchStrokeOffPointerOver'
    Disabled = '
        ButtonForegroundDisabled CardForegroundDisabled CheckBoxCheckGlyphForegroundDisabled
        CheckBoxForegroundUncheckedDisabled ComboBoxDropDownGlyphForegroundDisabled
        ComboBoxForegroundDisabled DataGridHeaderForegroundDisabled
        ExpanderHeaderDisabledForeground FrameMenuItemForegroundDisabled
        HyperlinkButtonForegroundDisabled HyperlinkForegroundDisabled
        RadioButtonForegroundDisabled RepeatButtonForegroundDisabled
        StatusBarItemForegroundDisabled TextControlForegroundDisabled
        TextFillColorDisabledBrush TextFillColorLightDisabledBrush
        TimePickerButtonForegroundDisabled ToggleButtonForegroundDisabled
        ToggleSwitchContentForegroundDisabled ToggleSwitchKnobFillOffDisabled'
    Accent = '
        AccentButtonBackground AccentButtonBackgroundPointerOver AccentButtonBackgroundPressed
        AccentFillColorDefaultBrush AccentFillColorSecondaryBrush AccentFillColorTertiaryBrush
        AccentTextFillColorTertiaryBrush CalendarViewSelectedBackground
        CalendarViewSelectedBorderBrush CalendarViewTodayBackground
        CheckBoxCheckBackgroundFillChecked CheckBoxCheckBackgroundFillCheckedPointerOver
        CheckBoxCheckBackgroundFillCheckedPressed CheckBoxCheckBackgroundFillIndeterminate
        CheckBoxCheckBackgroundFillIndeterminatePointerOver
        CheckBoxCheckBackgroundFillIndeterminatePressed CheckBoxCheckBackgroundStrokeChecked
        CheckBoxCheckBackgroundStrokeCheckedPointerOver
        CheckBoxCheckBackgroundStrokeCheckedPressed CheckBoxCheckBackgroundStrokeIndeterminate
        CheckBoxCheckBackgroundStrokeIndeterminatePointerOver
        CheckBoxCheckBackgroundStrokeIndeterminatePressed ComboBoxBorderBrushFocused
        ComboBoxItemPillFillBrush DatePickerBorderBrushFocused DatePickerFocusedBorderBrush
        FocusStrokeColorOuterBrush HyperlinkButtonForegroundPressed ListViewItemPillFillBrush
        NavigationViewSelectionIndicatorForeground ProgressBarForeground
        ProgressRingForegroundThemeBrush RadioButtonCheckOuterEllipseCheckedFillPointerOver
        RadioButtonCheckOuterEllipseCheckedFillPressed
        RadioButtonCheckOuterEllipseCheckedStrokePressed RadioButtonOuterEllipseCheckedFill
        RadioButtonOuterEllipseCheckedStroke RadioButtonOuterEllipseCheckedStrokePointerOver
        RatingControlSelectedForeground SliderThumbBackground SliderThumbBackgroundPointerOver
        TextControlFocusedBorderBrush TextControlSelectionHighlightColor
        ToggleButtonForegroundChecked ToggleButtonForegroundCheckedPressed ToggleSwitchFillOn
        ToggleSwitchFillOnPointerOver ToggleSwitchStrokeOn ToggleSwitchStrokeOnPointerOver
        TreeViewItemSelectionIndicatorForeground'
    OnAccent = '
        AccentButtonForeground AccentButtonForegroundPointerOver CheckBoxCheckGlyphForeground
        CheckBoxCheckGlyphForegroundPressed RadioButtonCheckGlyphFill
        TextOnAccentFillColorPrimaryBrush TextOnAccentFillColorSelectedTextBrush
        ToggleSwitchKnobFillOn ToggleSwitchKnobFillOnPointerOver ToggleSwitchKnobFillOnPressed'
    AccentDim = '
        ToggleButtonBackgroundChecked ToggleButtonBackgroundCheckedPointerOver
        ToggleButtonBackgroundCheckedPressed'
    AccentDark2 = '
        AccentFillColorSelectedTextBackgroundBrush InfoBarInformationalSeverityIconBackground
        ListBoxItemBackgroundSelectedPressedThemeBrush
        ListBoxItemSelectedBackgroundPointerOverThemeBrush
        ListBoxItemSelectedBackgroundPressedThemeBrush ListBoxItemSelectedBackgroundThemeBrush
        SystemFillColorAttentionBrush'
    AccentLight1 = '
        AccentTextFillColorPrimaryBrush AccentTextFillColorSecondaryBrush
        DataGridRowSelectedBackgroundThemeBrush HyperlinkButtonForeground
        HyperlinkButtonForegroundPointerOver HyperlinkForeground
        HyperlinkForegroundPointerOver ThumbRateForeground'
    'OnAccent@80' = 'AccentButtonForegroundPressed TextOnAccentFillColorSecondaryBrush'
    'OnAccent@87' = 'AccentButtonForegroundDisabled TextOnAccentFillColorDisabledBrush'
}

$script:SnipFluentColorTokens = [ordered]@{
    Mat = 'ControlOnImageFillColorTertiary FocusStrokeColorInner SolidBackgroundFillColorBaseAlt'
    Chrome = '
        ApplicationBackgroundColor ApplicationBackgroundColorDark
        ApplicationBackgroundColorLight ControlFillColorInputActive
        ControlOnImageFillColorDefault ControlOnImageFillColorDisabled
        ControlOnImageFillColorSecondary SolidBackgroundFillColorBase
        SolidBackgroundFillColorSecondary'
    Panel = '
        AcrylicBackgroundFillColorDefault CardBackgroundFillColorDefault
        CardBackgroundFillColorSecondary ControlAltFillColorTertiary ControlFillColorDisabled
        ControlFillColorTertiary LayerFillColorAlt LayerFillColorDefault
        LayerOnAcrylicFillColorDefault LayerOnMicaBaseAltFillColorDefault
        LayerOnMicaBaseAltFillColorTertiary SolidBackgroundFillColorQuarternary
        SolidBackgroundFillColorTertiary SubtleFillColorTertiary SystemChromeMediumLowColor
        SystemFillColorAttentionBackground SystemFillColorNeutralBackground'
    Raised = '
        ControlAltFillColorQuarternary ControlFillColorDefault
        LayerOnMicaBaseAltFillColorSecondary SubtleFillColorSecondary
        SystemFillColorSolidAttentionBackground SystemFillColorSolidNeutralBackground'
    Hover = 'ControlFillColorSecondary'
    Line = '
        CardStrokeColorDefault CardStrokeColorDefaultSolid ControlSolidFillColorDefault
        ControlStrokeColorDefault ControlStrokeColorForStrongFillWhenOnImage
        ControlStrokeColorSecondary ControlStrongFillColorDisabled
        ControlStrongStrokeColorDisabled DividerStrokeColorDefault SurfaceStrokeColorDefault
        SurfaceStrokeColorFlyout SurfaceStrokeColorInverse'
    Ink = '
        ControlLightColor TextFillColorDarkInverse TextFillColorLightPrimary
        TextFillColorPrimary'
    Ink2 = 'ControlStrongFillColorLight TextFillColorLightSecondary TextFillColorSecondary'
    Ink3 = '
        ControlStrongFillColorDefault ControlStrongStrokeColorDefault DisabledForegroundColor
        KeyboardFocusBorderColor SystemFillColorNeutral SystemFillColorSolidNeutral
        TextFillColorLightTertiary TextFillColorTertiary'
    Disabled = 'GlyphColor TextFillColorDisabled TextFillColorLightDisabled'
    Accent = 'FocusStrokeColorOuter SystemAccentColorLight2'
    OnAccent = 'TextOnAccentFillColorPrimary TextOnAccentFillColorSelectedText'
    AccentDark3 = '
        SystemAccentColorDark1 SystemAccentColorDark2 SystemAccentColorDark3
        SystemAccentColorSecondary SystemAccentColorTertiary'
    AccentDark2 = 'SystemAccentColor SystemAccentColorPrimary'
    AccentDark1 = 'SystemAccentColorLight1'
    AccentLight1 = 'SystemAccentColorLight3'
    'OnAccent@80' = 'TextOnAccentFillColorSecondary'
    'OnAccent@87' = 'TextOnAccentFillColorDisabled'
}

$script:SnipFluentGradientTokens = [ordered]@{
    ButtonBorderBrush = 'Line Line'
    ButtonBorderBrushPointerOver = 'Line Line'
    CircleElevationBorderBrush = 'Line Line'
    ComboBoxBorderBrush = 'Line Line'
    ComboBoxBorderBrushPointerOver = 'Line Line'
    ControlElevationBorderBrush = 'Line Line'
    MenuPopupBrush = 'Ink - Ink'
    TextControlBorderBrush = 'Ink3 Line'
    TextControlBorderBrushFocused = 'Accent -'
    TextControlBorderBrushPointerOver = 'Ink3 Line'
    TextControlElevationBorderBrush = 'Ink3 Line'
    TextControlElevationBorderFocusedBrush = 'Accent -'
}

# The annotation swatches, in the order the editor offers them. Coral is the
# default for every mark; the highlighter starts on Yellow instead (see
# $script:SnipHighlightDefaultColor). Black is the mat, not #000000, so it
# matches the chrome's own darkest value.
$script:SnipMarkSwatches = [ordered]@{
    Coral = '#F2445A'
    Orange = '#FF9F1C'
    Yellow = '#FFD60A'
    Green = '#3DDC84'
    Cyan = '#4FD1E8'
    Violet = '#7C8CFF'
    Black = '#16171A'
    White = '#FFFFFF'
}

# Colour names older builds wrote onto annotation records, resolved to the
# nearest current swatch so such a record still draws and still exports.
$script:SnipMarkSwatchAliases = [ordered]@{
    Red = 'Coral'
    Pink = 'Coral'
    Blue = 'Cyan'
}

$script:SnipMarkDefaultColor = 'Coral'
$script:SnipHighlightDefaultColor = 'Yellow'

# Swatch name -> '#RRGGBB'. -IncludeAliases adds the legacy names, each with
# the colour of the swatch it resolves to, for lookups that must not drop an
# old record; the editor offers only the real swatches.
function Get-SnipMarkSwatches {
    [CmdletBinding()]
    param([switch]$IncludeAliases)

    $swatches = [ordered]@{}
    foreach ($entry in $script:SnipMarkSwatches.GetEnumerator()) {
        $swatches[$entry.Key] = $entry.Value
    }
    if ($IncludeAliases) {
        foreach ($alias in $script:SnipMarkSwatchAliases.GetEnumerator()) {
            $swatches[$alias.Key] = $script:SnipMarkSwatches[$alias.Value]
        }
    }
    $swatches
}

# SnipIT's accent: the Darkroom cyan, fixed rather than inherited from Windows,
# so a screenshot of SnipIT looks like SnipIT whatever hue the user set for the
# taskbar. The Fluent accent family is derived from this one value.
$script:SnipAccentBaseHex = $script:SnipDarkroomTokens.Accent

# The colours of the tray menu, as '#RRGGBB'. The menu is WinForms, so it never
# inherits the WPF theme; these are the Darkroom tokens a WPF menu lands on: a
# panel surface, the raised grey for the hovered row with a Line keyline, Line
# for the frame and separators, Ink2 for the line icons and Ink3 for the
# right-aligned shortcut. Ink is 12.8:1 on the surface and 11.0:1 on the
# hover; Ink2 is 6.3:1 and 5.4:1, Ink3 5.3:1 and 4.6:1. No accent: hovering a
# row is not a selection.
function Get-SnipTrayMenuPalette {
    [CmdletBinding()]
    param()

    $palette = Get-SnipDarkroomPalette
    [pscustomobject][ordered]@{
        Surface = $palette.Panel
        Text = $palette.Ink
        Hover = $palette.Raised
        HoverBorder = $palette.Line
        Edge = $palette.Line
        Separator = $palette.Line
        Check = $palette.AccentDim
        Icon = $palette.Ink2
        Shortcut = $palette.Ink3
    }
}

# Mixes a colour toward white or black by -Amount, which is how the Windows
# accent tints are derived: Light1/2/3 are the base mixed with white at
# 20 / 40 / 60 %, and Dark1/2/3 the same mix with black. Alpha rides along
# untouched, and each channel is rounded away from zero so the ladder is
# symmetric about the base rather than drifting on .5 like banker's rounding.
#
# Windows itself blends in a perceptual space, so a computed tint lands a level
# or two off the shell's own for the same base. The ratios are what matter --
# an evenly spaced ladder either side of the base -- and computing them keeps
# the palette a function of one hex instead of seven hardcoded literals.
function Get-SnipAccentTint {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)] $Color,
        [Parameter(Mandatory, Position = 1)]
        [ValidateSet('White', 'Black')] [string]$Toward,
        [Parameter(Mandatory, Position = 2)]
        [ValidateRange(0.0, 1.0)] [double]$Amount
    )

    $channels = Get-SnipColorChannels -Color $Color
    $ceiling = if ($Toward -eq 'White') { 255 } else { 0 }
    $mix = {
        param([int]$Value)
        $mixed = [int][math]::Round($Value + ($ceiling - $Value) * $Amount,
            [MidpointRounding]::AwayFromZero)
        if ($mixed -lt 0) { 0 } elseif ($mixed -gt 255) { 255 } else { $mixed }
    }
    Get-SnipColorChannels -Color ('#{0:X2}{1:X2}{2:X2}{3:X2}' -f $channels.A,
        (& $mix $channels.R), (& $mix $channels.G), (& $mix $channels.B))
}

# The whole accent palette derived from one base: Base, Light1-3, Dark1-3 and
# the ink that goes on top of them.
#
# OnAccent is the Darkroom on-accent ink and is not derived. Stock Fluent flips
# between black and white ink depending on how light the ambient accent is,
# which is the right call for a colour it does not control; the fixed cyan is
# light at every rung the chrome fills with, so a deep teal ink is the legible
# answer (8.4:1 on the base) where white would be about 1.8:1.
function Get-SnipAccentPalette {
    [CmdletBinding()]
    param(
        [Parameter(Position = 0)] $Base = $script:SnipAccentBaseHex,
        $OnAccent = $script:SnipDarkroomTokens.OnAccent
    )

    $anchor = Get-SnipColorChannels -Color $Base
    $palette = [ordered]@{ Base = $anchor }
    foreach ($step in 1, 2, 3) {
        $amount = $step * 0.2
        $palette["Light$step"] = Get-SnipAccentTint -Color $anchor -Toward White -Amount $amount
        $palette["Dark$step"] = Get-SnipAccentTint -Color $anchor -Toward Black -Amount $amount
    }
    $palette['OnAccent'] = Get-SnipColorChannels -Color $OnAccent
    [pscustomobject]$palette
}

function Get-SnipDefaultSettings {
    param([string]$PicturesDir = [Environment]::GetFolderPath('MyPictures'))

    [pscustomobject][ordered]@{
        Version = 1
        Hotkey = [pscustomobject][ordered]@{ Modifiers = 0x4007; VirtualKey = 0x51 }
        SaveFolder = Join-Path $PicturesDir 'Snips'
        SaveFormat = 'Png'
        LaunchAtSignIn = $true
        WidgetVisible = $false
    }
}

function Test-SnipSettingsDocument {
    # True only when ConvertFrom-Json produced a JSON object. A settings file
    # holding just `null`, a number, a string or an array parses cleanly but
    # has no properties to read, so the loader must treat it like a malformed
    # file and fall back to defaults instead of indexing into it.
    param([AllowNull()] $Document)
    $Document -is [System.Management.Automation.PSCustomObject]
}

function Test-SnipSettingsUnchanged {
    # Decides whether a settings write can be skipped. Save-SnipSettings runs on
    # every launch, and rewriting an identical file only bumps the mtime, churns
    # the disk and makes "when did settings last change?" unanswerable.
    #
    # Existing is the raw on-disk text ($null when the file is absent); Candidate
    # is the JSON we are about to write. Set-Content appends a line terminator
    # that ConvertTo-Json never produces, so trailing newlines are not a
    # difference — but any other byte is, and rewriting then restores the
    # canonical form on the next launch.
    [OutputType([bool])]
    [CmdletBinding()]
    param(
        [AllowNull()] [AllowEmptyString()] [string]$Existing,
        [AllowNull()] [AllowEmptyString()] [string]$Candidate
    )

    if ($null -eq $Existing -or $null -eq $Candidate) { return $false }
    return [string]::Equals(
        $Existing.TrimEnd("`r", "`n"),
        $Candidate.TrimEnd("`r", "`n"),
        [System.StringComparison]::Ordinal)
}

function Test-SnipHotkeyDefinition {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [int]$Modifiers,
        [Parameter(Mandatory)] [int]$VirtualKey
    )

    $knownModifiers = 0x4007
    if (($Modifiers -band (-bnot $knownModifiers)) -ne 0) { return $false }
    if (($Modifiers -band 0x4000) -eq 0) { return $false }

    $chordModifierCount = 0
    foreach ($modifier in 0x1, 0x2, 0x4) {
        if (($Modifiers -band $modifier) -ne 0) { $chordModifierCount++ }
    }
    if ($chordModifierCount -lt 2) { return $false }

    return $VirtualKey -eq 0x20 -or
        ($VirtualKey -ge 0x30 -and $VirtualKey -le 0x39) -or
        ($VirtualKey -ge 0x41 -and $VirtualKey -le 0x5A) -or
        ($VirtualKey -ge 0x70 -and $VirtualKey -le 0x87)
}

function Format-SnipHotkey {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [int]$Modifiers,
        [Parameter(Mandatory)] [int]$VirtualKey
    )

    if (-not (Test-SnipHotkeyDefinition -Modifiers $Modifiers -VirtualKey $VirtualKey)) {
        throw [ArgumentException]::new('The hotkey definition is not supported.')
    }

    $parts = [System.Collections.Generic.List[string]]::new()
    if (($Modifiers -band 0x2) -ne 0) { $parts.Add('Ctrl') }
    if (($Modifiers -band 0x1) -ne 0) { $parts.Add('Alt') }
    if (($Modifiers -band 0x4) -ne 0) { $parts.Add('Shift') }

    $keyText = if ($VirtualKey -eq 0x20) {
        'Space'
    } elseif ($VirtualKey -ge 0x30 -and $VirtualKey -le 0x39) {
        [string][char]$VirtualKey
    } elseif ($VirtualKey -ge 0x41 -and $VirtualKey -le 0x5A) {
        [string][char]$VirtualKey
    } else {
        'F{0}' -f ($VirtualKey - 0x6F)
    }
    $parts.Add($keyText)
    $parts -join '+'
}

function Get-PreviewResponsiveMode {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [double]$Width,
        [Parameter(Mandatory)] [double]$Height
    )

    if ($Width -lt 900 -or $Height -lt 600) { return 'Narrow' }
    if ($Width -lt 1200 -or $Height -lt 700) { return 'Compact' }
    'Wide'
}

function ConvertTo-SnipDipPoint {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [double]$PhysicalX,
        [Parameter(Mandatory)] [double]$PhysicalY,
        [Parameter(Mandatory)] [double]$MonitorPhysicalX,
        [Parameter(Mandatory)] [double]$MonitorPhysicalY,
        [Parameter(Mandatory)] [double]$ScaleX,
        [Parameter(Mandatory)] [double]$ScaleY
    )

    if ($ScaleX -le 0) {
        throw [ArgumentOutOfRangeException]::new('ScaleX', 'ScaleX must be greater than zero.')
    }
    if ($ScaleY -le 0) {
        throw [ArgumentOutOfRangeException]::new('ScaleY', 'ScaleY must be greater than zero.')
    }
    [pscustomobject][ordered]@{
        X = [double](($PhysicalX - $MonitorPhysicalX) / $ScaleX)
        Y = [double](($PhysicalY - $MonitorPhysicalY) / $ScaleY)
    }
}

function ConvertTo-SnipPhysicalPoint {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [double]$DipX,
        [Parameter(Mandatory)] [double]$DipY,
        [Parameter(Mandatory)] [double]$MonitorPhysicalX,
        [Parameter(Mandatory)] [double]$MonitorPhysicalY,
        [Parameter(Mandatory)] [double]$ScaleX,
        [Parameter(Mandatory)] [double]$ScaleY
    )

    if ($ScaleX -le 0) {
        throw [ArgumentOutOfRangeException]::new('ScaleX', 'ScaleX must be greater than zero.')
    }
    if ($ScaleY -le 0) {
        throw [ArgumentOutOfRangeException]::new('ScaleY', 'ScaleY must be greater than zero.')
    }
    [pscustomobject][ordered]@{
        X = [int][math]::Round(
            $MonitorPhysicalX + $DipX * $ScaleX,
            0,
            [MidpointRounding]::AwayFromZero
        )
        Y = [int][math]::Round(
            $MonitorPhysicalY + $DipY * $ScaleY,
            0,
            [MidpointRounding]::AwayFromZero
        )
    }
}

function Get-SnipMonitorDisplayName {
    # Turns whatever the EDID / display-config lookup produced into the label the
    # tray's Display submenu shows. EDID strings arrive NUL-padded out of a fixed
    # 13-byte descriptor block, so strip control characters before deciding
    # whether we actually got a name. The fallback is positional rather than
    # device-derived on purpose: '\\.\DISPLAY3' means nothing to a person, and
    # the menu appends each display's resolution to whatever we return here.
    [CmdletBinding()]
    param(
        [AllowNull()] [string]$FriendlyName,
        [Parameter(Mandatory)] [int]$Index
    )

    $name = if ($null -eq $FriendlyName) { '' } else { [string]$FriendlyName }
    $name = ($name -replace '\p{C}', '').Trim()
    if (-not [string]::IsNullOrWhiteSpace($name)) { return $name }
    'Display {0}' -f ($Index + 1)
}

function Get-SnipMonitorInstanceKey {
    # Normalizes the two spellings Windows uses for the same monitor instance so
    # a device-interface path can be matched against a WMI instance name:
    #
    #   \\?\DISPLAY#DEL4091#5&1a2b&0&UID4353#{e6f07b5f-...}   (EnumDisplayDevices)
    #   DISPLAY\DEL4091\5&1a2b&0&UID4353_0                    (WmiMonitorID)
    #
    # Both reduce to DISPLAY\DEL4091\5&1A2B&0&UID4353.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()] [string]$Value)

    if ([string]::IsNullOrWhiteSpace($Value)) { return '' }
    $key = ([string]$Value).Trim()
    $key = $key -replace '^\\\\[?.]\\', ''
    $key = $key -replace '#', '\'
    # The device-interface class GUID is the same for every monitor, so it
    # carries no identity — drop it rather than trying to match on it.
    $key = $key -replace '\\\{[0-9a-fA-F-]+\}\s*$', ''
    # WMI appends an output ordinal to the instance path; the interface path
    # does not have one.
    $key = $key -replace '_\d+$', ''
    $key.Trim('\').ToUpperInvariant()
}

function Get-SnipMonitorSortKey {
    # Orders monitors primary-first, then left-to-right, then top-to-bottom, so
    # the Display submenu reads the way the desks are actually arranged. Ties
    # fall back to the device id purely so the order is stable between calls.
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Descriptor)

    [pscustomobject][ordered]@{
        PrimaryRank = if ([bool]$Descriptor.IsPrimary) { 0 } else { 1 }
        X = [int]$Descriptor.X
        Y = [int]$Descriptor.Y
        Id = [string]$Descriptor.Id
    }
}

function Sort-SnipMonitorDescriptors {
    # Puts monitors in the order a person would read them off the desk and gives
    # each one its final DisplayName.
    #
    # The naming has to happen after the sort, not before: the positional
    # fallback counts monitors in menu order, so 'Display 2' should mean the
    # second entry the user sees rather than whatever GDI happened to enumerate
    # second. A monitor that reported a real EDID name keeps it regardless.
    [CmdletBinding()]
    param([Parameter(Mandatory)] [object[]]$Descriptors)

    $sorted = @($Descriptors | Sort-Object -Property `
        @{ Expression = { (Get-SnipMonitorSortKey -Descriptor $_).PrimaryRank } },
        @{ Expression = { (Get-SnipMonitorSortKey -Descriptor $_).X } },
        @{ Expression = { (Get-SnipMonitorSortKey -Descriptor $_).Y } },
        @{ Expression = { (Get-SnipMonitorSortKey -Descriptor $_).Id } })
    for ($index = 0; $index -lt $sorted.Count; $index++) {
        $descriptor = $sorted[$index]
        $existing = $descriptor.PSObject.Properties['DisplayName']
        $friendlyName = if ($null -ne $existing) { [string]$existing.Value } else { '' }
        $displayName = Get-SnipMonitorDisplayName -FriendlyName $friendlyName -Index $index
        if ($null -eq $existing) {
            $descriptor | Add-Member -NotePropertyName DisplayName -NotePropertyValue $displayName
        } else {
            $descriptor.DisplayName = $displayName
        }
        $descriptor
    }
}

function Test-SnipOverlayIdleTimeout {
    # The Smart overlay is a modal, always-on-top, full-desktop surface. If
    # something steals the foreground away from it — a UAC prompt, a session
    # switch, a remote-control tool grabbing focus — the overlay can be left
    # covering every monitor with no way for the user to reach it. This decides
    # when to give up: no input for the whole timeout AND no overlay window
    # holding the foreground.
    #
    # Both conditions are required. An idle overlay that still owns the
    # foreground is just a user who has not decided yet.
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] [datetime]$LastInputUtc,
        [Parameter(Mandatory)] [datetime]$NowUtc,
        [Parameter(Mandatory)] [timespan]$Timeout,
        [bool]$OverlayIsForeground = $true
    )

    if ($OverlayIsForeground) { return $false }
    if ($Timeout -le [timespan]::Zero) { return $false }
    ($NowUtc - $LastInputUtc) -ge $Timeout
}

# Remote sessions (RDP, Citrix ICA/HDX) ship every changed pixel over the
# wire, so the overlay runs leaner there: no guides, a loupe that waits for
# the pointer to rest, and a dimmer left whole during a drag. Frames are
# capped at 30 a second in every session (SnipFrameGate).
$script:SnipOverlayLoggedMode = $null

function Test-SnipRemoteSession {
    # True when this process draws into a remote session. The first check that
    # answers wins:
    #   1. SNIPIT_REMOTE_SESSION=1 / 0 forces either answer (the suite, and a
    #      user who wants the full overlay on a fast LAN session, or the lean
    #      one locally); anything else falls through.
    #   2. SESSIONNAME starts with ICA- or RDP-.
    #   3. GetSystemMetrics(SM_REMOTESESSION). It can miss single-session
    #      Citrix desktop VDAs, which is why 2 comes first.
    #   4. WPF render tier 0 (no usable GPU, so every frame is software
    #      rendered): a weak hint, but the lean overlay suits it either way.
    # Each probe is injectable; one that throws or returns nothing is skipped.
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowNull()] [AllowEmptyString()] [string]$Override = $env:SNIPIT_REMOTE_SESSION,
        [AllowNull()] [AllowEmptyString()] [string]$SessionName = $env:SESSIONNAME,
        [scriptblock]$Probe = { [System.Windows.Forms.SystemInformation]::TerminalServerSession },
        [scriptblock]$RenderTier = { [System.Windows.Media.RenderCapability]::Tier -shr 16 }
    )

    if (-not [string]::IsNullOrWhiteSpace($Override)) {
        $value = $Override.Trim()
        if ($value -match '^(?:1|true|yes|on)$') { return $true }
        if ($value -match '^(?:0|false|no|off)$') { return $false }
    }
    $ask = {
        param([scriptblock]$Check)
        try {
            $output = @(& $Check)
            if ($output.Count -gt 0) { $output[-1] } else { $null }
        } catch { $null }
    }
    if (-not [string]::IsNullOrWhiteSpace($SessionName) -and
        $SessionName.Trim() -match '^(?:ICA|RDP)-') { return $true }
    if ([bool](& $ask $Probe)) { return $true }
    $tier = & $ask $RenderTier
    $null -ne $tier -and [int]$tier -eq 0
}

function Write-SnipOverlaySessionMode {
    # Logs which overlay mode is in force, once per process and again only if
    # the session flips (a console session reconnected over RDP, say).
    [CmdletBinding()]
    param([bool]$RemoteSession)

    $mode = if ($RemoteSession) { 'remote' } else { 'local' }
    if ($script:SnipOverlayLoggedMode -eq $mode) { return $false }
    $script:SnipOverlayLoggedMode = $mode
    $message = if ($RemoteSession) {
        'Smart overlay: remote session mode (guides off, loupe on pause, dimmer whole while dragging).'
    } else {
        'Smart overlay: local session mode.'
    }
    try { Write-SnipDiag -Message $message } catch {}
    $true
}

function Get-SnipMonitorLayouts {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object[]]$MonitorDescriptors
    )

    if ($null -eq $MonitorDescriptors -or $MonitorDescriptors.Count -eq 0) {
        throw [ArgumentException]::new(
            'At least one monitor descriptor is required.', 'MonitorDescriptors')
    }

    $layouts = [System.Collections.Generic.List[object]]::new()
    for ($index = 0; $index -lt $MonitorDescriptors.Count; $index++) {
        $descriptor = $MonitorDescriptors[$index]
        if ($null -eq $descriptor) {
            throw [ArgumentException]::new(
                "Monitor descriptor at index $index is null.", 'MonitorDescriptors')
        }
        foreach ($propertyName in 'Id','X','Y','Width','Height','DpiX','DpiY') {
            if ($null -eq $descriptor.PSObject.Properties[$propertyName]) {
                throw [ArgumentException]::new(
                    "Monitor descriptor at index $index is missing '$propertyName'.",
                    'MonitorDescriptors')
            }
        }

        try {
            $id = [string]$descriptor.Id
            $physicalX = [double]$descriptor.X
            $physicalY = [double]$descriptor.Y
            $physicalWidth = [double]$descriptor.Width
            $physicalHeight = [double]$descriptor.Height
            $dpiX = [double]$descriptor.DpiX
            $dpiY = [double]$descriptor.DpiY
        } catch {
            throw [ArgumentException]::new(
                "Monitor descriptor at index $index contains a non-numeric coordinate, size, or DPI.",
                'MonitorDescriptors', $_.Exception)
        }

        if ([string]::IsNullOrWhiteSpace($id)) {
            throw [ArgumentException]::new(
                "Monitor descriptor at index $index has an empty Id.", 'MonitorDescriptors')
        }
        if (-not [double]::IsFinite($physicalX)) {
            throw [ArgumentOutOfRangeException]::new('X', 'X must be finite.')
        }
        if (-not [double]::IsFinite($physicalY)) {
            throw [ArgumentOutOfRangeException]::new('Y', 'Y must be finite.')
        }
        if (-not [double]::IsFinite($physicalWidth) -or $physicalWidth -le 0) {
            throw [ArgumentOutOfRangeException]::new('Width', 'Width must be greater than zero.')
        }
        if (-not [double]::IsFinite($physicalHeight) -or $physicalHeight -le 0) {
            throw [ArgumentOutOfRangeException]::new('Height', 'Height must be greater than zero.')
        }
        if (-not [double]::IsFinite($dpiX) -or $dpiX -le 0) {
            throw [ArgumentOutOfRangeException]::new('DpiX', 'DpiX must be greater than zero.')
        }
        if (-not [double]::IsFinite($dpiY) -or $dpiY -le 0) {
            throw [ArgumentOutOfRangeException]::new('DpiY', 'DpiY must be greater than zero.')
        }

        $physicalX = [int][math]::Round(
            $physicalX, 0, [MidpointRounding]::AwayFromZero)
        $physicalY = [int][math]::Round(
            $physicalY, 0, [MidpointRounding]::AwayFromZero)
        $physicalWidth = [int][math]::Round(
            $physicalWidth, 0, [MidpointRounding]::AwayFromZero)
        $physicalHeight = [int][math]::Round(
            $physicalHeight, 0, [MidpointRounding]::AwayFromZero)
        if ($physicalWidth -le 0) {
            throw [ArgumentOutOfRangeException]::new(
                'Width', 'Width must normalize to at least one physical pixel.')
        }
        if ($physicalHeight -le 0) {
            throw [ArgumentOutOfRangeException]::new(
                'Height', 'Height must normalize to at least one physical pixel.')
        }

        $scaleX = $dpiX / 96.0
        $scaleY = $dpiY / 96.0
        $isPrimaryProperty = $descriptor.PSObject.Properties['IsPrimary']
        $layouts.Add([pscustomobject][ordered]@{
            Id = $id
            Index = $index
            IsPrimary = if ($null -ne $isPrimaryProperty) {
                [bool]$isPrimaryProperty.Value
            } else {
                $false
            }
            PhysicalX = $physicalX
            PhysicalY = $physicalY
            PhysicalWidth = $physicalWidth
            PhysicalHeight = $physicalHeight
            PhysicalRight = $physicalX + $physicalWidth
            PhysicalBottom = $physicalY + $physicalHeight
            DpiX = $dpiX
            DpiY = $dpiY
            ScaleX = $scaleX
            ScaleY = $scaleY
            DipX = $physicalX / $scaleX
            DipY = $physicalY / $scaleY
            DipWidth = $physicalWidth / $scaleX
            DipHeight = $physicalHeight / $scaleY
            Descriptor = $descriptor
        })
    }

    $layouts
}

function Get-SnipExportRectangle {
    # Resolves the source-pixel rectangle an export (Copy/Save) must cover.
    # No crop -> the whole bitmap; a crop -> the same clamp Get-SnipCropRectangle
    # already applies to editor state, so the flatten path stays a thin renderer
    # over a rectangle that is unit-testable without any GDI+ surface.
    # A degenerate crop (fully outside the source, or zero-sized) falls back to
    # the full bitmap rather than producing an unexportable empty image.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [int]$Width,
        [Parameter(Mandatory)] [int]$Height,
        [AllowNull()] $CropRectangle
    )

    if ($Width -le 0) {
        throw [ArgumentOutOfRangeException]::new('Width', 'Width must be positive.')
    }
    if ($Height -le 0) {
        throw [ArgumentOutOfRangeException]::new('Height', 'Height must be positive.')
    }

    $fullSource = [pscustomobject][ordered]@{
        X = 0; Y = 0; Width = $Width; Height = $Height
    }
    if ($null -eq $CropRectangle) { return $fullSource }

    $clamped = Get-SnipCropRectangle -Candidate $CropRectangle `
        -SourceWidth $Width -SourceHeight $Height -Preset 'Free'
    if ($null -eq $clamped) { return $fullSource }
    $clamped
}

function Resolve-PreviewKeyCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$FocusedRole,
        [Parameter(Mandatory)] [hashtable]$EditorState,
        [Parameter(Mandatory)] [string]$Key,
        [AllowNull()][AllowEmptyCollection()] [string[]]$Modifiers = @()
    )

    $hasCtrl = @($Modifiers) -contains 'Ctrl'
    $hasShift = @($Modifiers) -contains 'Shift'
    $hasAlt = @($Modifiers) -contains 'Alt'

    if ($hasCtrl -and $hasShift -and $Key -eq 'C') { return 'CopyKeepOpen' }
    if ($hasAlt -and $Key -eq 'F4') { return 'ClosePreview' }
    if ($hasAlt -and $Key -eq 'Space') { return 'ShowSystemMenu' }

    if ($EditorState.PopupOpen -or $FocusedRole -eq 'Popup') {
        if ($Key -eq 'Escape') { return 'ClosePopup' }
        if ($Key -in 'Up', 'Down', 'Home', 'End', 'Enter') { return 'PopupNavigation' }
        return $null
    }

    if ($FocusedRole -eq 'TextEditor' -or $EditorState.EditingText) {
        if ($hasCtrl -and $Key -eq 'C') { return 'TextCopy' }
        if ($hasCtrl -and $Key -eq 'Enter') { return 'CommitText' }
        if ($Key -eq 'Escape') { return 'CancelTextEdit' }
        return 'TextInput'
    }

    if ($FocusedRole -eq 'PropertyEditor' -or $EditorState.EditingProperty) {
        if ($Key -eq 'Escape') { return 'CancelPropertyEdit' }
        return 'PropertyInput'
    }

    if ($FocusedRole -eq 'Button' -and @($Modifiers).Count -eq 0 -and
        $Key -in 'Space', 'Enter') {
        return 'ActivateFocusedButton'
    }
    if ($null -ne $EditorState.Draft -and $Key -eq 'Escape') { return 'CancelDraft' }
    if ($null -ne $EditorState.Draft -and $hasCtrl -and $Key -eq 'Z') { return $null }
    if ($null -ne $EditorState.SelectionId -and $Key -eq 'Escape') {
        return 'ClearSelection'
    }

    # Annotation movement/deletion belongs exclusively to the canvas focus
    # scope. Selection Escape is global after popup/editor/draft precedence so
    # it cannot fall through to tool deactivation or window close.
    if ($FocusedRole -eq 'Canvas' -and $null -ne $EditorState.SelectionId) {
        if ($Key -eq 'Delete') { return 'DeleteSelection' }
        if ($Key -in 'Left', 'Right', 'Up', 'Down') {
            $direction = switch ($Key.ToLowerInvariant()) {
                'left' { 'Left' }
                'right' { 'Right' }
                'up' { 'Up' }
                'down' { 'Down' }
            }
            $distance = if ($hasShift) { 10 } else { 1 }
            return "MoveSelection$direction$distance"
        }
    }

    if ($Key -eq 'Escape' -and
        -not [string]::IsNullOrEmpty([string]$EditorState.ActiveTool) -and
        $EditorState.ActiveTool -ne 'Select') {
        return 'ActivateSelect'
    }

    if ($hasCtrl) {
        switch ($Key.ToLowerInvariant()) {
            'c' { return 'CopyKeepOpen' }
            'z' { if ($hasShift) { return 'Redo' } else { return 'Undo' } }
            'enter' { return 'CopyAndClose' }
            's' { return 'Save' }
            'n' { return 'NewSmartCapture' }
            { $_ -in 'plus', 'oemplus', 'add' } { return 'ZoomIn' }
            { $_ -in 'minus', 'oemminus', 'subtract' } { return 'ZoomOut' }
            { $_ -in 'd0', 'numpad0' } { return 'ZoomFit' }
        }
    }

    # One key per tool, unmodified. Text and property editors have already
    # claimed their keys above, so a letter here is never typed into a field.
    if (@($Modifiers).Count -eq 0) {
        $tool = switch ($Key.ToLowerInvariant()) {
            'v' { 'Select' }
            'h' { 'Highlight' }
            'r' { 'Rectangle' }
            'e' { 'Ellipse' }
            'a' { 'Arrow' }
            'l' { 'Line' }
            't' { 'Text' }
            'p' { 'Pen' }
            'n' { 'Steps' }
            'b' { 'Blur' }
            'x' { 'Pixelate' }
            'c' { 'Crop' }
            default { $null }
        }
        if ($null -ne $tool) { return "Activate$tool" }
    }

    if ($FocusedRole -eq 'Canvas' -and $Key -eq 'Space') { return 'TemporaryPan' }
    if ($Key -eq 'Escape') { return 'ClosePreview' }
    return $null
}

function Get-SnipCoordinatorDecision {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Phase,
        [Parameter(Mandatory)] [string]$Event,
        [Parameter(Mandatory)] [bool]$HasPending
    )

    $validPhases = @(
        'Idle', 'DelayPending', 'CaptureStarting', 'Selecting', 'Previewing',
        'Completing', 'Recovering', 'Auxiliary', 'ShuttingDown'
    )
    $validEvents = @(
        'Submit', 'DelayElapsed', 'SmartReady', 'DirectReady', 'SelectionCompleted',
        'CopyClosed', 'SaveCompleted', 'SurfaceClosed', 'UserCancelled', 'Preempted',
        'Failed', 'Recovered', 'ShutdownRequested', 'CleanupFinished'
    )
    if ($Phase -notin $validPhases) {
        throw [ArgumentException]::new("Unknown coordinator phase '$Phase'.", 'Phase')
    }
    if ($Event -notin $validEvents) {
        throw [ArgumentException]::new("Unknown coordinator event '$Event'.", 'Event')
    }

    $newDecision = {
        param(
            [string]$Action,
            [string]$NextPhase,
            [bool]$QueueLatest = $false,
            [bool]$CloseSurface = $false,
            [bool]$Reject = $false
        )
        [pscustomobject][ordered]@{
            Action = $Action
            NextPhase = $NextPhase
            QueueLatest = $QueueLatest
            CloseSurface = $CloseSurface
            Reject = $Reject
        }
    }

    if ($Event -eq 'Submit') {
        $decision = switch ($Phase) {
            'Idle' { & $newDecision 'Start' 'CaptureStarting' }
            'DelayPending' { & $newDecision 'CancelDelayAndStart' 'CaptureStarting' }
            'CaptureStarting' { & $newDecision 'QueueLatest' 'CaptureStarting' $true }
            'Selecting' { & $newDecision 'QueueLatestAndClose' 'Selecting' $true $true }
            'Previewing' { & $newDecision 'QueueLatestAndClose' 'Previewing' $true $true }
            'Completing' { & $newDecision 'QueueLatest' 'Completing' $true }
            'Recovering' { & $newDecision 'QueueLatest' 'Recovering' $true }
            'Auxiliary' { & $newDecision 'QueueLatestAndClose' 'Auxiliary' $true $true }
            'ShuttingDown' { & $newDecision 'Reject' 'ShuttingDown' $false $false $true }
        }
        return $decision
    }

    if ($Event -eq 'ShutdownRequested') {
        return (& $newDecision 'BeginShutdown' 'ShuttingDown')
    }
    if ($Event -eq 'Failed') {
        if ($Phase -eq 'ShuttingDown') {
            return (& $newDecision 'Reject' 'ShuttingDown' $false $false $true)
        }
        return (& $newDecision 'BeginRecovery' 'Recovering')
    }

    $phaseEvent = "$Phase|$Event"
    switch ($phaseEvent) {
        'DelayPending|DelayElapsed' {
            return (& $newDecision 'Start' 'CaptureStarting')
        }
        'CaptureStarting|SmartReady' {
            if ($HasPending) { return (& $newDecision 'DiscardAndStartPending' 'CaptureStarting') }
            return (& $newDecision 'OpenSelector' 'Selecting')
        }
        'CaptureStarting|DirectReady' {
            if ($HasPending) { return (& $newDecision 'DiscardAndStartPending' 'CaptureStarting') }
            return (& $newDecision 'OpenPreview' 'Previewing')
        }
        'Selecting|SelectionCompleted' {
            if ($HasPending) { return (& $newDecision 'DiscardAndStartPending' 'CaptureStarting') }
            return (& $newDecision 'OpenPreview' 'Previewing')
        }
        'Completing|CopyClosed' {
            if ($HasPending) { return (& $newDecision 'StartPending' 'CaptureStarting') }
            return (& $newDecision 'ReturnIdle' 'Idle')
        }
        'Completing|SaveCompleted' {
            if ($HasPending) { return (& $newDecision 'ClosePreviewAndStartPending' 'CaptureStarting') }
            return (& $newDecision 'ReturnPreview' 'Previewing')
        }
        { $_ -in @(
                'Selecting|SurfaceClosed', 'Previewing|SurfaceClosed', 'Auxiliary|SurfaceClosed',
                'DelayPending|UserCancelled', 'CaptureStarting|UserCancelled',
                'Selecting|UserCancelled', 'Previewing|UserCancelled', 'Auxiliary|UserCancelled',
                'DelayPending|Preempted', 'CaptureStarting|Preempted',
                'Selecting|Preempted', 'Previewing|Preempted', 'Auxiliary|Preempted',
                'Recovering|Recovered'
            ) } {
            if ($HasPending) { return (& $newDecision 'StartPending' 'CaptureStarting') }
            return (& $newDecision 'ReturnIdle' 'Idle')
        }
        'ShuttingDown|CleanupFinished' {
            return (& $newDecision 'ShutdownComplete' 'ShuttingDown')
        }
    }

    throw [InvalidOperationException]::new(
        "Coordinator event '$Event' is not supported while in phase '$Phase'."
    )
}

function New-SnipCaptureRequest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Smart', 'Full', 'Window', 'Display')]
        [string]$Mode,

        [timespan]$Delay = [timespan]::Zero,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Source,

        [guid]$Id = [guid]::NewGuid(),
        [datetimeoffset]$SubmittedAt = [datetimeoffset]::UtcNow,

        [string]$MonitorId
    )

    if ($Delay -lt [timespan]::Zero) {
        throw [ArgumentOutOfRangeException]::new('Delay', $Delay, 'Capture delay cannot be negative.')
    }
    if ([string]::IsNullOrWhiteSpace($Source)) {
        throw [ArgumentException]::new('Capture source cannot be blank.', 'Source')
    }

    $normalizedMode = switch ($Mode.ToLowerInvariant()) {
        'smart' { 'Smart' }
        'full' { 'Full' }
        'window' { 'Window' }
        'display' { 'Display' }
    }
    $normalizedMonitorId = $null
    if ($normalizedMode -eq 'Display') {
        if ([string]::IsNullOrWhiteSpace($MonitorId)) {
            throw [ArgumentException]::new('Display capture requires a monitor ID.', 'MonitorId')
        }
        $normalizedMonitorId = $MonitorId.Trim()
    }
    [pscustomobject][ordered]@{
        Id = $Id
        Mode = $normalizedMode
        MonitorId = $normalizedMonitorId
        Delay = $Delay
        Source = $Source
        SubmittedAt = $SubmittedAt
    }
}

function Get-SnipCoordinatorService {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Coordinator,
        [Parameter(Mandatory)] [string]$Name
    )

    $services = $Coordinator.Services
    if ($null -eq $services) { return $null }
    if ($services -is [System.Collections.IDictionary]) {
        return $services[$Name]
    }
    $property = $services.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    $property.Value
}

function Invoke-SnipResourceDispose {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Resource)

    $method = $Resource.PSObject.Methods['Dispose']
    if ($null -ne $method) {
        $Resource.Dispose()
        return
    }
    $property = $Resource.PSObject.Properties['Dispose']
    if ($null -ne $property -and $property.Value -is [scriptblock]) {
        & $property.Value
    }
}

function Remove-SnipCoordinatorBitmap {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Coordinator)

    $owned = $Coordinator.OwnedBitmap
    # Clear first so an exceptional Dispose cannot be attempted a second time
    # by a recovery or shutdown path.
    $Coordinator.OwnedBitmap = $null
    if ($null -eq $owned) { return }
    try {
        Invoke-SnipResourceDispose -Resource $owned
    } catch {
        $Coordinator.LastError = $_
    }
}

function ConvertTo-SnipSurfaceResult {
    [CmdletBinding()]
    param(
        $Value,
        [switch]$CaptureResult
    )

    $validResults = @('Completed', 'UserCancelled', 'Preempted', 'Failed', 'Shutdown')
    if ($null -eq $Value) {
        return [pscustomobject][ordered]@{ Result = 'UserCancelled'; Bitmap = $null; ErrorRecord = $null }
    }
    if ($Value -is [string]) {
        if ($Value -notin $validResults) {
            throw [InvalidOperationException]::new("Unknown surface result '$Value'.")
        }
        return [pscustomobject][ordered]@{ Result = $Value; Bitmap = $null; ErrorRecord = $null }
    }

    $resultProperty = $Value.PSObject.Properties['Result']
    if ($null -ne $resultProperty) {
        $result = [string]$resultProperty.Value
        if ($result -notin $validResults) {
            throw [InvalidOperationException]::new("Unknown surface result '$result'.")
        }
        $bitmapProperty = $Value.PSObject.Properties['Bitmap']
        $errorProperty = $Value.PSObject.Properties['ErrorRecord']
        return [pscustomobject][ordered]@{
            Result = $result
            Bitmap = if ($null -ne $bitmapProperty) { $bitmapProperty.Value } else { $null }
            ErrorRecord = if ($null -ne $errorProperty) { $errorProperty.Value } else { $null }
        }
    }

    if ($CaptureResult) {
        return [pscustomobject][ordered]@{ Result = 'Completed'; Bitmap = $Value; ErrorRecord = $null }
    }
    throw [InvalidOperationException]::new('A modal surface must return a supported result value.')
}

function New-SnipCaptureCoordinator {
    [CmdletBinding()]
    param(
        [scriptblock]$Post = { param($work) & $work },
        $Services = $null,
        $Settings = $null,
        $RegisteredHotkey = $null
    )

    [pscustomobject][ordered]@{
        Phase = 'Idle'
        ActiveRequest = $null
        PendingRequest = $null
        ActiveSurface = $null
        OwnedBitmap = $null
        PreviewWindow = $null
        Settings = $Settings
        RegisteredHotkey = $RegisteredHotkey
        ShutdownRequested = $false
        PumpScheduled = $false
        Post = $Post
        Services = $Services
        DelayHandle = $null
        LastResult = $null
        LastError = $null
        PumpRunning = $false
        PumpDispatching = $false
        PumpRescheduleRequested = $false
        PumpDepth = 0
        MaxPumpDepth = 0
        SurfaceCloseRequested = $false
    }
}

function Invoke-SnipCancelDelay {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Coordinator)

    $handle = $Coordinator.DelayHandle
    $Coordinator.DelayHandle = $null
    if ($null -eq $handle) { return }
    $cancel = Get-SnipCoordinatorService -Coordinator $Coordinator -Name CancelDelay
    try {
        if ($cancel -is [scriptblock]) {
            & $cancel $handle
        } else {
            Invoke-SnipResourceDispose -Resource $handle
        }
    } catch {
        $Coordinator.LastError = $_
    }
}

function Send-SnipCapturePump {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Coordinator)

    if ($Coordinator.ShutdownRequested -or $Coordinator.PumpScheduled) { return }
    $Coordinator.PumpScheduled = $true
    $coordinatorForPost = $Coordinator
    $dispatch = [pscustomobject]@{ Invoked = $false }
    $work = {
        $dispatch.Invoked = $true
        # A synchronous test Post, or a WinForms BeginInvoke that runs through a
        # nested modal dispatcher, may execute while an earlier posted work item
        # is still active.  Record a continuation instead of recursively pumping.
        if ($coordinatorForPost.PumpDispatching) {
            $coordinatorForPost.PumpRescheduleRequested = $true
            return
        }
        $coordinatorForPost.PumpDispatching = $true
        try {
            do {
                $coordinatorForPost.PumpRescheduleRequested = $false
                $coordinatorForPost.PumpScheduled = $false
                Invoke-SnipCapturePump -Coordinator $coordinatorForPost
            } while ($coordinatorForPost.PumpRescheduleRequested -and
                -not $coordinatorForPost.ShutdownRequested)
        } finally {
            $coordinatorForPost.PumpDispatching = $false
        }
    }.GetNewClosure()
    try {
        $postOutput = @(& $Coordinator.Post $work)
        $postValue = if ($postOutput.Count -gt 0) { $postOutput[-1] } else { $null }
        if (-not $dispatch.Invoked -and
            $postValue -is [bool] -and -not $postValue) {
            throw [InvalidOperationException]::new('Capture pump dispatch was declined.')
        }
    } catch {
        $Coordinator.LastError = $_
        if (-not $dispatch.Invoked) {
            $Coordinator.PumpScheduled = $false
            $Coordinator.PumpRescheduleRequested = $false
            $Coordinator.Phase = if ($Coordinator.ShutdownRequested) {
                'ShuttingDown'
            } else {
                'Recovering'
            }
        }
    }
}

function Request-SnipCapture {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Coordinator,
        [ValidateSet('Smart', 'Full', 'Window', 'Display')] [string]$Mode,
        [timespan]$Delay = [timespan]::Zero,
        [string]$Source,
        $Request = $null,
        [switch]$DelayElapsed,
        [string]$MonitorId
    )

    if ($Coordinator.ShutdownRequested -or $Coordinator.Phase -eq 'ShuttingDown') {
        return $null
    }
    if ($null -eq $Request) {
        if ([string]::IsNullOrWhiteSpace($Mode)) {
            throw [ArgumentException]::new('Mode is required when Request is not supplied.', 'Mode')
        }
        if ([string]::IsNullOrWhiteSpace($Source)) {
            throw [ArgumentException]::new('Source is required when Request is not supplied.', 'Source')
        }
        $Request = New-SnipCaptureRequest -Mode $Mode -Delay $Delay -Source $Source `
            -MonitorId $MonitorId
    }

    if ($DelayElapsed) {
        if ($Coordinator.Phase -ne 'DelayPending' -or
            $null -eq $Coordinator.ActiveRequest -or
            $Coordinator.ActiveRequest.Id -ne $Request.Id) {
            return $null
        }
        Invoke-SnipCancelDelay -Coordinator $Coordinator
        $Coordinator.Phase = 'CaptureStarting'
        Send-SnipCapturePump -Coordinator $Coordinator
        return $Request
    }

    $decision = Get-SnipCoordinatorDecision -Phase $Coordinator.Phase `
        -Event Submit -HasPending ($null -ne $Coordinator.PendingRequest)
    if ($decision.Reject) { return $null }

    if ($Coordinator.Phase -eq 'Idle') {
        $Coordinator.ActiveRequest = $Request
        if ($Request.Delay -gt [timespan]::Zero) {
            $Coordinator.Phase = 'DelayPending'
            $startDelay = Get-SnipCoordinatorService -Coordinator $Coordinator -Name StartDelay
            if ($startDelay -isnot [scriptblock]) {
                $Coordinator.ActiveRequest = $null
                $Coordinator.Phase = 'Idle'
                throw [InvalidOperationException]::new('A delayed capture requires the StartDelay service.')
            }
            $coordinatorForDelay = $Coordinator
            $requestForDelay = $Request
            $elapsed = {
                Request-SnipCapture -Coordinator $coordinatorForDelay `
                    -Request $requestForDelay -DelayElapsed | Out-Null
            }.GetNewClosure()
            try {
                $Coordinator.DelayHandle = & $startDelay $Request.Delay $elapsed $Request $Coordinator
            } catch {
                $Coordinator.LastError = $_
                $Coordinator.Phase = 'Recovering'
                Send-SnipCapturePump -Coordinator $Coordinator
            }
            return $Request
        }
        $Coordinator.Phase = 'CaptureStarting'
        Send-SnipCapturePump -Coordinator $Coordinator
        return $Request
    }

    if ($Coordinator.Phase -eq 'DelayPending') {
        Invoke-SnipCancelDelay -Coordinator $Coordinator
        $Coordinator.ActiveRequest = $Request
        $Coordinator.PendingRequest = $null
        # Per the approved transition table, a new request superseding a delay
        # starts immediately even if the new request also carries a delay.
        $Coordinator.Phase = 'CaptureStarting'
        Send-SnipCapturePump -Coordinator $Coordinator
        return $Request
    }

    $Coordinator.PendingRequest = $Request
    if ($Coordinator.Phase -eq 'Recovering') {
        # A transient Post failure leaves scheduling flags clear.  Retry once
        # when new external work arrives; persistent failure waits for the next
        # request instead of spinning, and PumpScheduled preserves latest-only.
        Send-SnipCapturePump -Coordinator $Coordinator
        return $Request
    }
    if ($decision.CloseSurface) {
        Close-SnipActiveSurface -Coordinator $Coordinator -Result Preempted | Out-Null
    }
    $Request
}

function Invoke-SnipPreviewTransfer {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Bitmap,
        [Parameter(Mandatory)] [scriptblock]$Preview
    )

    $ownership = [pscustomobject]@{ Accepted = $false }
    $accept = {
        $ownership.Accepted = $true
    }.GetNewClosure()
    $result = 'Failed'
    $errorRecord = $null
    try {
        $output = @(& $Preview $Bitmap $accept)
        $value = if ($output.Count -gt 0) { $output[-1] } else { $null }
        $surfaceResult = ConvertTo-SnipSurfaceResult -Value $value
        $result = $surfaceResult.Result
        $errorRecord = $surfaceResult.ErrorRecord
    } catch {
        $result = 'Failed'
        $errorRecord = $_
    } finally {
        if (-not $ownership.Accepted) {
            try { Invoke-SnipResourceDispose -Resource $Bitmap }
            catch { if ($null -eq $errorRecord) { $errorRecord = $_ } }
        }
    }

    [pscustomobject][ordered]@{
        Result = $result
        OwnershipTransferred = [bool]$ownership.Accepted
        ErrorRecord = $errorRecord
    }
}

function Set-SnipAuxiliarySurface {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Coordinator,
        [Parameter(Mandatory)] $Surface
    )

    $canPublish = -not $Coordinator.ShutdownRequested -and
        $Coordinator.Phase -eq 'Idle' -and
        $null -eq $Coordinator.ActiveSurface -and
        $null -eq $Coordinator.PreviewWindow
    if (-not $canPublish) {
        $closeResult = if ($Coordinator.ShutdownRequested -or
            $Coordinator.Phase -eq 'ShuttingDown') { 'Shutdown' } else { 'Preempted' }
        try {
            $closeProperty = $Surface.PSObject.Properties['Close']
            if ($null -ne $closeProperty -and $closeProperty.Value -is [scriptblock]) {
                & $closeProperty.Value $closeResult
            } elseif ($null -ne $Surface.PSObject.Methods['Close']) {
                $requestedProperty = $Surface.PSObject.Properties['RequestedResult']
                if ($null -ne $requestedProperty) { $requestedProperty.Value = $closeResult }
                $Surface.Close()
            }
        } catch {
            $Coordinator.LastError = $_
        }
        return $false
    }

    $Coordinator.Phase = 'Auxiliary'
    $Coordinator.ActiveSurface = $Surface
    $Coordinator.SurfaceCloseRequested = $false
    $true
}

function Complete-SnipAuxiliarySurface {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Coordinator,
        [Parameter(Mandatory)] $Surface,
        [Parameter(Mandatory)]
        [ValidateSet('Completed', 'UserCancelled', 'Preempted', 'Failed', 'Shutdown')]
        [string]$Result
    )

    if ($Coordinator.Phase -ne 'Auxiliary' -or
        $null -eq $Coordinator.ActiveSurface -or
        -not [object]::ReferenceEquals($Coordinator.ActiveSurface, $Surface)) {
        return $false
    }

    Complete-SnipSurface -Coordinator $Coordinator -Result $Result -Operation Preview
    $true
}

function Close-SnipActiveSurface {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Coordinator,
        [ValidateSet('Completed', 'UserCancelled', 'Preempted', 'Failed', 'Shutdown')]
        [string]$Result = 'Preempted'
    )

    if ($Coordinator.Phase -eq 'DelayPending') {
        Invoke-SnipCancelDelay -Coordinator $Coordinator
        $Coordinator.LastResult = $Result
        $Coordinator.ActiveRequest = $null
        if ($null -ne $Coordinator.PendingRequest) {
            $Coordinator.ActiveRequest = $Coordinator.PendingRequest
            $Coordinator.PendingRequest = $null
            $Coordinator.Phase = 'CaptureStarting'
            Send-SnipCapturePump -Coordinator $Coordinator
        } elseif ($Result -eq 'Shutdown') {
            $Coordinator.Phase = 'ShuttingDown'
        } else {
            $Coordinator.Phase = 'Idle'
        }
        return $true
    }

    if ($Coordinator.SurfaceCloseRequested) { return $true }
    $surface = $Coordinator.ActiveSurface
    if ($null -eq $surface -and $null -ne $Coordinator.PreviewWindow) {
        $surface = $Coordinator.PreviewWindow
    }
    if ($null -eq $surface) { return $false }

    $Coordinator.SurfaceCloseRequested = $true
    try {
        $closeProperty = $surface.PSObject.Properties['Close']
        if ($null -ne $closeProperty -and $closeProperty.Value -is [scriptblock]) {
            & $closeProperty.Value $Result
        } elseif ($null -ne $surface.PSObject.Methods['Close']) {
            $requestedProperty = $surface.PSObject.Properties['RequestedResult']
            if ($null -ne $requestedProperty) { $requestedProperty.Value = $Result }
            $surface.Close()
        } else {
            $Coordinator.SurfaceCloseRequested = $false
            return $false
        }
    } catch {
        $Coordinator.LastError = $_
        $Coordinator.SurfaceCloseRequested = $false
        return $false
    }
    $true
}

function Complete-SnipSurface {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Coordinator,
        [Parameter(Mandatory)]
        [ValidateSet('Completed', 'UserCancelled', 'Preempted', 'Failed', 'Shutdown')]
        [string]$Result,
        [ValidateSet('Capture', 'Selection', 'Preview', 'Copy', 'CopyKeepOpen', 'Save')]
        [string]$Operation = 'Preview'
    )

    if ($Result -eq 'Shutdown') {
        $Coordinator.LastResult = $Result
        Stop-SnipCaptureCoordinator -Coordinator $Coordinator
        return
    }
    if ($Coordinator.ShutdownRequested -or $Coordinator.Phase -eq 'ShuttingDown') {
        return
    }
    $Coordinator.LastResult = $Result

    # Output operations are deliberately non-preemptible.  A successful Save
    # (and today's keep-open Copy) returns to Preview unless a pending request
    # exists, in which case the installed Preview surface is asked to close.
    if ($Coordinator.Phase -eq 'Completing') {
        if ($Result -eq 'Completed' -and $Operation -in @('CopyKeepOpen', 'Save')) {
            $Coordinator.Phase = 'Previewing'
            if ($null -ne $Coordinator.PendingRequest) {
                Close-SnipActiveSurface -Coordinator $Coordinator -Result Preempted | Out-Null
            }
            return
        }
        if ($Result -in @('UserCancelled', 'Failed') -and
            $Operation -in @('Copy', 'CopyKeepOpen', 'Save')) {
            $Coordinator.Phase = 'Previewing'
            if ($null -ne $Coordinator.PendingRequest) {
                Close-SnipActiveSurface -Coordinator $Coordinator -Result Preempted | Out-Null
            }
            return
        }
    }

    Remove-SnipCoordinatorBitmap -Coordinator $Coordinator
    $Coordinator.ActiveSurface = $null
    $Coordinator.PreviewWindow = $null
    $Coordinator.SurfaceCloseRequested = $false
    $Coordinator.ActiveRequest = $null

    if ($Result -eq 'Failed') {
        $Coordinator.Phase = 'Recovering'
        Send-SnipCapturePump -Coordinator $Coordinator
        return
    }

    if ($null -ne $Coordinator.PendingRequest) {
        $Coordinator.ActiveRequest = $Coordinator.PendingRequest
        $Coordinator.PendingRequest = $null
        $Coordinator.Phase = 'CaptureStarting'
        Send-SnipCapturePump -Coordinator $Coordinator
    } else {
        $Coordinator.Phase = 'Idle'
    }
}

function Stop-SnipCaptureCoordinator {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Coordinator)

    # Idempotence here means every call may finish newly-available cleanup
    # (for example after a modal surface returns), while one-shot handles and
    # close signals are never repeated.
    $Coordinator.ShutdownRequested = $true
    $Coordinator.Phase = 'ShuttingDown'
    $Coordinator.PendingRequest = $null
    Invoke-SnipCancelDelay -Coordinator $Coordinator
    Remove-SnipCoordinatorBitmap -Coordinator $Coordinator
    Close-SnipActiveSurface -Coordinator $Coordinator -Result Shutdown | Out-Null
    if ($null -eq $Coordinator.ActiveSurface -and $null -eq $Coordinator.PreviewWindow) {
        $Coordinator.ActiveRequest = $null
    }
}

function Invoke-SnipCapturePump {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Coordinator)

    if ($Coordinator.PumpRunning) {
        $Coordinator.PumpRescheduleRequested = $true
        return
    }
    if ($Coordinator.ShutdownRequested) { return }

    if ($Coordinator.Phase -eq 'Recovering') {
        if ($null -ne $Coordinator.PendingRequest) {
            $Coordinator.ActiveRequest = $Coordinator.PendingRequest
            $Coordinator.PendingRequest = $null
            $Coordinator.Phase = 'CaptureStarting'
            Send-SnipCapturePump -Coordinator $Coordinator
        } else {
            $Coordinator.ActiveRequest = $null
            $Coordinator.Phase = 'Idle'
        }
        return
    }
    if ($Coordinator.Phase -ne 'CaptureStarting' -or
        $null -eq $Coordinator.ActiveRequest) {
        return
    }

    $Coordinator.PumpRunning = $true
    $Coordinator.PumpDepth++
    if ($Coordinator.PumpDepth -gt $Coordinator.MaxPumpDepth) {
        $Coordinator.MaxPumpDepth = $Coordinator.PumpDepth
    }
    try {
        $request = $Coordinator.ActiveRequest
        $captureServiceName = switch ($request.Mode) {
            'Smart' { 'SmartCapture' }
            'Full' { 'FullCapture' }
            'Window' { 'WindowCapture' }
            'Display' { 'DisplayCapture' }
        }
        $captureService = Get-SnipCoordinatorService -Coordinator $Coordinator -Name $captureServiceName
        if ($captureService -isnot [scriptblock]) {
            Complete-SnipSurface -Coordinator $Coordinator -Result UserCancelled `
                -Operation $(if ($request.Mode -eq 'Smart') { 'Selection' } else { 'Capture' })
            return
        }

        try {
            $captureOutput = @(& $captureService $Coordinator $request)
            $captureValue = if ($captureOutput.Count -gt 0) { $captureOutput[-1] } else { $null }
            $captureResult = ConvertTo-SnipSurfaceResult -Value $captureValue -CaptureResult
        } catch {
            $Coordinator.LastError = $_
            Complete-SnipSurface -Coordinator $Coordinator -Result Failed `
                -Operation $(if ($request.Mode -eq 'Smart') { 'Selection' } else { 'Capture' })
            return
        }

        $Coordinator.ActiveSurface = $null
        $Coordinator.PreviewWindow = $null
        $Coordinator.SurfaceCloseRequested = $false
        if ($null -ne $captureResult.ErrorRecord) { $Coordinator.LastError = $captureResult.ErrorRecord }
        if ($captureResult.Result -ne 'Completed') {
            Complete-SnipSurface -Coordinator $Coordinator -Result $captureResult.Result `
                -Operation $(if ($request.Mode -eq 'Smart') { 'Selection' } else { 'Capture' })
            return
        }
        if ($null -eq $captureResult.Bitmap) {
            $Coordinator.LastError = [InvalidOperationException]::new('Completed capture returned no bitmap.')
            Complete-SnipSurface -Coordinator $Coordinator -Result Failed -Operation Capture
            return
        }

        $Coordinator.OwnedBitmap = $captureResult.Bitmap
        if ($Coordinator.ShutdownRequested) {
            Complete-SnipSurface -Coordinator $Coordinator -Result Shutdown -Operation Capture
            return
        }
        if ($null -ne $Coordinator.PendingRequest) {
            # CaptureStarting cannot be interrupted, but a stale completed
            # bitmap is still coordinator-owned and must be disposed before the
            # latest request is posted.
            Complete-SnipSurface -Coordinator $Coordinator -Result Preempted -Operation Capture
            return
        }

        $Coordinator.Phase = 'Previewing'
        $previewService = Get-SnipCoordinatorService -Coordinator $Coordinator -Name Preview
        if ($previewService -isnot [scriptblock]) {
            Complete-SnipSurface -Coordinator $Coordinator -Result UserCancelled -Operation Preview
            return
        }
        $coordinatorForPreview = $Coordinator
        $requestForPreview = $request
        $previewInvoker = {
            param($bitmap,$accept)
            $handoff = [pscustomobject]@{
                Coordinator = $coordinatorForPreview
                Accept = $accept
            }
            $acceptAndRelinquish = {
                # Preview calls this only after its Closed cleanup is installed.
                # Relinquish synchronously so shutdown cannot dispose the same
                # bitmap while the modal Preview is still open.
                $handoff.Coordinator.OwnedBitmap = $null
                & $handoff.Accept
            }.GetNewClosure()
            & $previewService $bitmap $acceptAndRelinquish `
                $coordinatorForPreview $requestForPreview
        }.GetNewClosure()
        $transfer = Invoke-SnipPreviewTransfer -Bitmap $Coordinator.OwnedBitmap -Preview $previewInvoker
        # Transfer either handed ownership to Preview or disposed the bitmap;
        # in both cases the coordinator must forget it before any continuation.
        $Coordinator.OwnedBitmap = $null
        $Coordinator.ActiveSurface = $null
        $Coordinator.PreviewWindow = $null
        $Coordinator.SurfaceCloseRequested = $false
        if ($null -ne $transfer.ErrorRecord) { $Coordinator.LastError = $transfer.ErrorRecord }
        Complete-SnipSurface -Coordinator $Coordinator -Result $transfer.Result -Operation Preview
    } finally {
        $Coordinator.PumpDepth--
        $Coordinator.PumpRunning = $false
    }
}

$script:SnipEmbeddedXaml = [ordered]@{
    PreviewWindow = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="SnipIT Preview" Width="1180" Height="760" MinWidth="1000" MinHeight="600"
        WindowStartupLocation="Manual" WindowStyle="SingleBorderWindow"
        ResizeMode="CanResize" UseLayoutRounding="True" SnapsToDevicePixels="True"
        TextOptions.TextFormattingMode="Ideal"
        AutomationProperties.Name="SnipIT preview editor">
  <!-- Darkroom editor: a top bar, a tool rail on the left, the capture on its
       mat, an inspector on the right and a status bar. Every colour is a
       Darkroom token (Snip<Token>Brush) or a Fluent key Initialize-SnipWindowTheme
       rewrote onto one. Surfaces are opaque and 1 px lines are SnipLineBrush:
       nothing here blurs, shadows or animates, so a remoted (Citrix HDX)
       session only ever encodes flat fills. The native title bar stays. -->
  <Grid x:Name="StudioRoot" KeyboardNavigation.TabNavigation="Cycle">
    <Grid.ColumnDefinitions>
      <ColumnDefinition Width="52"/>
      <ColumnDefinition Width="*"/>
      <ColumnDefinition Width="248"/>
    </Grid.ColumnDefinitions>
    <Grid.RowDefinitions>
      <RowDefinition Height="44"/>
      <RowDefinition Height="*"/>
      <RowDefinition Height="28"/>
    </Grid.RowDefinitions>

    <!-- Tab order follows the eye: rail, canvas, inspector, then the top
         bar's actions and the status bar's zoom group. Each region is a Local
         tab group so its TabIndex orders the region as a whole. -->

    <!-- Top bar: what this is (mark, title, size and save state) and history
         on the left; the outputs on the right, primary last. -->
    <Border x:Name="PreviewTopBar" Grid.Row="0" Grid.ColumnSpan="3"
            Background="{DynamicResource SnipChromeBrush}"
            BorderBrush="{DynamicResource SnipLineBrush}" BorderThickness="0,0,0,1"
            KeyboardNavigation.TabNavigation="Local" KeyboardNavigation.TabIndex="3">
      <DockPanel LastChildFill="False">
        <StackPanel x:Name="TitleBlock" DockPanel.Dock="Left" Orientation="Horizontal"
                    Margin="12,0,0,0" VerticalAlignment="Center">
          <Border x:Name="AppMark" Width="26" Height="26" CornerRadius="6"
                  Margin="0,0,10,0" VerticalAlignment="Center"
                  Background="{DynamicResource SnipAccentBrush}">
            <TextBlock Text="&#xE8C6;" FontFamily="Segoe Fluent Icons" FontSize="15"
                       Foreground="{DynamicResource SnipOnAccentBrush}"
                       HorizontalAlignment="Center" VerticalAlignment="Center"/>
          </Border>
          <StackPanel VerticalAlignment="Center" Margin="0,0,14,0">
            <TextBlock x:Name="CaptureTitleText" Text="Capture" FontSize="13"
                       FontWeight="SemiBold" Foreground="{DynamicResource SnipInkBrush}"
                       AutomationProperties.Name="Capture title"/>
            <TextBlock x:Name="DimText" FontSize="11" IsHitTestVisible="False"
                       Foreground="{DynamicResource SnipInk3Brush}"
                       AutomationProperties.Name="Capture size and save state"/>
          </StackPanel>
          <Border Width="1" Height="20" Margin="0,0,6,0" VerticalAlignment="Center"
                  Background="{DynamicResource SnipLineBrush}"/>
          <StackPanel x:Name="HistoryPanel" Orientation="Horizontal"
                      VerticalAlignment="Center" AutomationProperties.Name="History"/>
        </StackPanel>
        <!-- A ToolBar keeps its own overflow popup: Close, New snip, Duplicate
             and Delete live behind the "..." toggle at its right end. -->
        <ToolBarTray x:Name="PreviewActionTray" DockPanel.Dock="Right" IsLocked="True"
                     VerticalAlignment="Center" Margin="0,0,8,0"
                     Background="Transparent">
          <ToolBar x:Name="PreviewActionToolBar" Band="0" BandIndex="0"
                   Background="Transparent"
                   KeyboardNavigation.TabNavigation="Local"
                   AutomationProperties.Name="Preview actions"/>
        </ToolBarTray>
      </DockPanel>
    </Border>

    <!-- Tool rail: one 40 x 38 toggle per tool, the one-key shortcut in its
         corner, Crop set apart below a rule. -->
    <Border x:Name="PreviewToolRail" Grid.Row="1" Grid.Column="0"
            Background="{DynamicResource SnipChromeBrush}"
            BorderBrush="{DynamicResource SnipLineBrush}" BorderThickness="0,0,1,0"
            KeyboardNavigation.TabNavigation="Local" KeyboardNavigation.TabIndex="0">
      <StackPanel x:Name="ToolRailPanel" Margin="0,8,0,8"
                  AutomationProperties.Name="Editing tools"/>
    </Border>

    <!-- The mat behind the capture is the Darkroom mat, a step below the
         chrome and free of hue, so nothing tints the image the user is about
         to annotate. A plain solid: a dot grid compresses badly over Citrix.
         The Fluent ScrollViewer template paints no background of its own, so
         the mat is a plain Border under the viewport. -->
    <Border x:Name="CanvasMat" Grid.Column="1" Grid.Row="1"
            Background="{DynamicResource SnipMatBrush}" IsHitTestVisible="False"/>
    <!-- Scrollbars are Auto: invisible while the capture fits, and the only
         sign the image continues once it is zoomed past the viewport. The
         padding is the mat's border around the print; fit-to-viewport reads
         it, so the inset is honoured rather than scrolled away. -->
    <ScrollViewer x:Name="Scroller" Grid.Column="1" Grid.Row="1" Padding="24"
                  Background="{DynamicResource SnipMatBrush}"
                  HorizontalScrollBarVisibility="Auto"
                  VerticalScrollBarVisibility="Auto"
                  KeyboardNavigation.TabNavigation="Local" KeyboardNavigation.TabIndex="1"
                  AutomationProperties.Name="Capture viewport">
      <!-- Centred like a print on a mat while it fits, edged by one 1 px line
           and no shadow; once zoomed past the viewport the presenter scrolls
           it. Every layer is positioned relative to ImageHost, so the frame
           moves nothing else. -->
      <Border x:Name="CaptureFrame" HorizontalAlignment="Center" VerticalAlignment="Center"
              BorderThickness="1" BorderBrush="{DynamicResource SnipLineBrush}">
        <Grid x:Name="ImageHost">
          <Image x:Name="PreviewImage" Stretch="None" HorizontalAlignment="Left"
                 VerticalAlignment="Top"/>
          <Canvas x:Name="AnnotationLayer" Background="Transparent"
                  HorizontalAlignment="Left" VerticalAlignment="Top"
                  IsHitTestVisible="False"/>
          <Canvas x:Name="InteractionLayer" Background="Transparent"
                  HorizontalAlignment="Left" VerticalAlignment="Top"
                  IsHitTestVisible="False"/>
          <Canvas x:Name="SelectionLayer" Background="Transparent"
                  HorizontalAlignment="Left" VerticalAlignment="Top"
                  IsHitTestVisible="False"/>
          <Canvas x:Name="HighlightLayer" Background="Transparent"
                  HorizontalAlignment="Left" VerticalAlignment="Top"
                  IsHitTestVisible="True" Focusable="True"
                  KeyboardNavigation.IsTabStop="True"
                  AutomationProperties.Name="Image editing canvas"/>
        </Grid>
      </Border>
    </ScrollViewer>

    <!-- Inspector: the active tool's properties in one section, at a fixed
         width so switching tools never moves the canvas. -->
    <Border x:Name="PreviewInspector" Grid.Row="1" Grid.Column="2"
            Background="{DynamicResource SnipPanelBrush}"
            BorderBrush="{DynamicResource SnipLineBrush}" BorderThickness="1,0,0,0"
            KeyboardNavigation.TabNavigation="Local" KeyboardNavigation.TabIndex="2">
      <ScrollViewer x:Name="InspectorScroller" Focusable="False" IsTabStop="False"
                    VerticalScrollBarVisibility="Auto"
                    HorizontalScrollBarVisibility="Disabled">
        <Border x:Name="PropertyIsland" Padding="14,12,14,16" VerticalAlignment="Top"
                BorderThickness="0,0,0,1" BorderBrush="{DynamicResource SnipLineBrush}"
                AutomationProperties.Name="Tool properties">
          <StackPanel x:Name="PropertyPanel"/>
        </Border>
      </ScrollViewer>
    </Border>

    <!-- Status bar: status and the pointer readout on the left, the zoom
         group on the right. The viewport group docks right and the status
         island has a ceiling, so a long status line trims instead of pushing
         the zoom controls off the window. -->
    <Border x:Name="PreviewFooter" Grid.Row="2" Grid.ColumnSpan="3"
            Background="{DynamicResource SnipChromeBrush}"
            BorderBrush="{DynamicResource SnipLineBrush}" BorderThickness="0,1,0,0"
            KeyboardNavigation.TabNavigation="Local" KeyboardNavigation.TabIndex="4">
      <StatusBar x:Name="PreviewStatusBar" Background="Transparent" BorderThickness="0"
                 Padding="4,0,6,0" FontSize="12"
                 Foreground="{DynamicResource SnipInk2Brush}">
        <StatusBarItem DockPanel.Dock="Right" Padding="0">
          <Border x:Name="ViewportIsland">
            <StackPanel x:Name="ViewportPanel" Orientation="Horizontal"
                        VerticalAlignment="Center">
              <Button x:Name="ZoomOutBtn" Width="24" Height="22" Padding="0"
                      ToolTip="Zoom out (Ctrl+-)"
                      AutomationProperties.Name="Zoom out">
                <TextBlock Text="&#xE738;" FontFamily="Segoe Fluent Icons" FontSize="12"/>
              </Button>
              <TextBlock x:Name="ZoomText" Text="100%" Width="44"
                         TextAlignment="Center" VerticalAlignment="Center"
                         Foreground="{DynamicResource SnipInkBrush}"
                         ToolTip="Current zoom level"
                         AutomationProperties.Name="Zoom level"/>
              <Button x:Name="ZoomInBtn" Width="24" Height="22" Padding="0"
                      ToolTip="Zoom in (Ctrl++)"
                      AutomationProperties.Name="Zoom in">
                <TextBlock Text="&#xE710;" FontFamily="Segoe Fluent Icons" FontSize="12"/>
              </Button>
              <Button x:Name="FitBtn" Height="22" Padding="7,0" Margin="6,0,0,0"
                      ToolTip="Fit to viewport (Ctrl+0)"
                      AutomationProperties.Name="Fit to viewport">
                <AccessText Text="_Fit"/>
              </Button>
              <Button x:Name="ActualSizeBtn" Height="22" Padding="7,0"
                      ToolTip="Actual size, 100%"
                      AutomationProperties.Name="Actual size">
                <TextBlock Text="100%"/>
              </Button>
            </StackPanel>
          </Border>
        </StatusBarItem>
        <StatusBarItem DockPanel.Dock="Left" Padding="0">
          <Border x:Name="StatusIsland" Padding="8,0" HorizontalAlignment="Left">
            <TextBlock x:Name="StatusText" Text="Ready"
                       VerticalAlignment="Center" TextTrimming="CharacterEllipsis"
                       AutomationProperties.Name="Editor status"/>
          </Border>
        </StatusBarItem>
        <StatusBarItem DockPanel.Dock="Left" Padding="0">
          <TextBlock x:Name="CoordinateText" Text="" Margin="10,0,0,0"
                     VerticalAlignment="Center" MinWidth="96"
                     ToolTip="Pointer position in image pixels"
                     AutomationProperties.Name="Pointer position"/>
        </StatusBarItem>
        <StatusBarItem Padding="0"/>
      </StatusBar>
    </Border>

    <Grid x:Name="HiddenLegacyControls" Visibility="Collapsed">
      <Button x:Name="NewBtn"/>
      <ToggleButton x:Name="RectBtn"/>
      <ToggleButton x:Name="ArrowBtn"/>
    </Grid>
  </Grid>
</Window>

'@
    SettingsWindow = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="SnipIT Settings" Width="500" Height="450"
        MinWidth="460" MinHeight="400" WindowStartupLocation="CenterScreen"
        WindowStyle="SingleBorderWindow" ResizeMode="CanResize"
        ShowInTaskbar="False" UseLayoutRounding="True" SnapsToDevicePixels="True"
        TextOptions.TextFormattingMode="Ideal"
        AutomationProperties.Name="SnipIT Settings">
  <!-- Darkroom panel: a header row, a two-column grid (right-aligned ink2
       labels, controls on the right) and a footer. Native title bar kept; no
       effects, every surface opaque, every line 1 px SnipLine. The custom
       styles live on the DockPanel, not on Window.Resources: a Window that
       declares its own resources never receives the themed Fluent defaults
       (Initialize-SnipWindowTheme), and the stock buttons and check boxes
       below would come up light. -->
  <DockPanel LastChildFill="True">
  <DockPanel.Resources>
    <!-- Segmented control segment: transparent at rest, raised when chosen,
         cyan ring while it holds keyboard focus. -->
    <Style x:Key="SnipSegmentStyle" TargetType="RadioButton">
      <Setter Property="Foreground" Value="{DynamicResource SnipInk2Brush}"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RadioButton">
            <Border x:Name="Seg" MinWidth="66" Height="26" CornerRadius="4"
                    Background="Transparent" BorderThickness="1"
                    BorderBrush="Transparent">
              <ContentPresenter HorizontalAlignment="Center"
                                VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="Seg" Property="Background"
                        Value="{DynamicResource SnipHoverBrush}"/>
                <Setter Property="Foreground" Value="{DynamicResource SnipInkBrush}"/>
              </Trigger>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="Seg" Property="Background"
                        Value="{DynamicResource SnipRaisedBrush}"/>
                <Setter TargetName="Seg" Property="BorderBrush"
                        Value="{DynamicResource SnipLineBrush}"/>
                <Setter Property="Foreground" Value="{DynamicResource SnipInkBrush}"/>
              </Trigger>
              <Trigger Property="IsKeyboardFocused" Value="True">
                <Setter TargetName="Seg" Property="BorderBrush"
                        Value="{DynamicResource SnipAccentBrush}"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter Property="Foreground" Value="{DynamicResource SnipDisabledBrush}"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- The field frame: chrome well, 1 px line, cyan while the control inside
         it has focus. -->
    <Style x:Key="SnipFieldFrameStyle" TargetType="Border">
      <Setter Property="Height" Value="32"/>
      <Setter Property="CornerRadius" Value="6"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Background" Value="{DynamicResource SnipChromeBrush}"/>
      <Setter Property="BorderBrush" Value="{DynamicResource SnipLineBrush}"/>
      <Style.Triggers>
        <Trigger Property="IsKeyboardFocusWithin" Value="True">
          <Setter Property="BorderBrush" Value="{DynamicResource SnipAccentBrush}"/>
        </Trigger>
      </Style.Triggers>
    </Style>

    <!-- A bare text box that lives inside a field frame. -->
    <Style x:Key="SnipFieldTextBoxStyle" TargetType="TextBox">
      <Setter Property="Foreground" Value="{DynamicResource SnipInkBrush}"/>
      <Setter Property="CaretBrush" Value="{DynamicResource SnipInkBrush}"/>
      <Setter Property="SelectionBrush" Value="{DynamicResource SnipAccentBrush}"/>
      <Setter Property="SelectionTextBrush" Value="{DynamicResource SnipOnAccentBrush}"/>
      <Setter Property="VerticalContentAlignment" Value="Center"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="Padding" Value="10,0,6,0"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="TextBox">
            <Border Background="Transparent" Padding="{TemplateBinding Padding}">
              <ScrollViewer x:Name="PART_ContentHost" Focusable="False"
                            VerticalAlignment="Center"
                            HorizontalScrollBarVisibility="Hidden"
                            VerticalScrollBarVisibility="Hidden"/>
            </Border>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
      <Style.Triggers>
        <Trigger Property="IsEnabled" Value="False">
          <Setter Property="Foreground" Value="{DynamicResource SnipDisabledBrush}"/>
        </Trigger>
      </Style.Triggers>
    </Style>

    <!-- The browse button that sits inside the field frame. -->
    <Style x:Key="SnipFieldIconButtonStyle" TargetType="Button">
      <Setter Property="Foreground" Value="{DynamicResource SnipInk2Brush}"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="Face" CornerRadius="4" BorderThickness="1"
                    Background="{DynamicResource SnipRaisedBrush}"
                    BorderBrush="Transparent">
              <ContentPresenter HorizontalAlignment="Center"
                                VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="Face" Property="Background"
                        Value="{DynamicResource SnipHoverBrush}"/>
                <Setter Property="Foreground" Value="{DynamicResource SnipInkBrush}"/>
              </Trigger>
              <Trigger Property="IsKeyboardFocused" Value="True">
                <Setter TargetName="Face" Property="BorderBrush"
                        Value="{DynamicResource SnipAccentBrush}"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter Property="Foreground" Value="{DynamicResource SnipDisabledBrush}"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- The shortcut recorder: a chrome well showing the combo as keycaps; a
         cyan frame with a dim outer ring (opaque, no glow) while recording. -->
    <Style x:Key="SnipRecorderStyle" TargetType="Button">
      <Setter Property="Foreground" Value="{DynamicResource SnipInkBrush}"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="HorizontalContentAlignment" Value="Stretch"/>
      <Setter Property="Padding" Value="8,0,8,0"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="Ring" CornerRadius="8" BorderThickness="2"
                    BorderBrush="Transparent">
              <Border x:Name="Face" MinHeight="32" CornerRadius="6"
                      BorderThickness="1" Padding="{TemplateBinding Padding}"
                      Background="{DynamicResource SnipChromeBrush}"
                      BorderBrush="{DynamicResource SnipLineBrush}">
                <ContentPresenter VerticalAlignment="Center"
                                  HorizontalAlignment="{TemplateBinding HorizontalContentAlignment}"/>
              </Border>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="Face" Property="BorderBrush"
                        Value="{DynamicResource SnipInk3Brush}"/>
              </Trigger>
              <Trigger Property="IsKeyboardFocused" Value="True">
                <Setter TargetName="Ring" Property="BorderBrush"
                        Value="{DynamicResource SnipAccentDimBrush}"/>
                <Setter TargetName="Face" Property="BorderBrush"
                        Value="{DynamicResource SnipAccentBrush}"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </DockPanel.Resources>
    <Border DockPanel.Dock="Top" Height="44" BorderThickness="0,0,0,1"
            BorderBrush="{DynamicResource SnipLineBrush}">
      <Grid Margin="20,0">
        <TextBlock Text="Settings" FontSize="14" FontWeight="SemiBold"
                   VerticalAlignment="Center"
                   Foreground="{DynamicResource SnipInkBrush}"/>
        <TextBlock HorizontalAlignment="Right" VerticalAlignment="Center"
                   FontSize="11" TextTrimming="CharacterEllipsis"
                   Foreground="{DynamicResource SnipInk3Brush}"
                   Text="Changes stay local to this Windows account."/>
      </Grid>
    </Border>

    <Border DockPanel.Dock="Bottom" BorderThickness="0,1,0,0"
            BorderBrush="{DynamicResource SnipLineBrush}">
      <Grid Margin="20,10,20,10" MinHeight="32">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>
        <!-- Status sits beside the buttons, so an empty message leaves no gap
             and a long one wraps without shifting them. -->
        <TextBlock x:Name="ErrorText" Margin="0,0,16,0" TextWrapping="Wrap"
                   VerticalAlignment="Center" FontSize="12"
                   Foreground="{DynamicResource SnipErrorBrush}"
                   AutomationProperties.Name="Settings status"
                   AutomationProperties.LiveSetting="Assertive"/>
        <StackPanel Grid.Column="1" Orientation="Horizontal"
                    VerticalAlignment="Center">
          <Button x:Name="CancelBtn" TabIndex="9" MinWidth="84" Height="32" FontSize="12"
                  Margin="0,0,8,0" ToolTip="Close without saving (Esc)"
                  AutomationProperties.Name="Cancel and close Settings">
            <AccessText Text="_Cancel"/>
          </Button>
          <Button x:Name="SaveBtn" TabIndex="10" MinWidth="116" Height="32" FontSize="12"
                  Style="{DynamicResource AccentButtonStyle}"
                  ToolTip="Save these settings"
                  AutomationProperties.Name="Save Settings changes">
            <AccessText Text="Save c_hanges"/>
          </Button>
        </StackPanel>
      </Grid>
    </Border>

    <ScrollViewer VerticalScrollBarVisibility="Auto" Focusable="False">
      <Grid Margin="20,20,20,16">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="136"/>
          <ColumnDefinition Width="14"/>
          <ColumnDefinition Width="*"/>
        </Grid.ColumnDefinitions>
        <Grid.RowDefinitions>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>

        <Label Grid.Row="0" Target="{Binding ElementName=ShortcutRecorder}"
               Padding="0" HorizontalContentAlignment="Right"
               VerticalAlignment="Center"
               Foreground="{DynamicResource SnipInk2Brush}"
               Content="_Smart capture shortcut"/>
        <Button x:Name="ShortcutRecorder" Grid.Row="0" Grid.Column="2" TabIndex="1"
                Style="{StaticResource SnipRecorderStyle}"
                ToolTip="Record the Smart capture shortcut"
                AutomationProperties.Name="Record Smart capture shortcut"
                AutomationProperties.HelpText="Press one key with Control, Alt, or Shift modifiers">
          <Grid>
            <Grid.ColumnDefinitions>
              <ColumnDefinition Width="*"/>
              <ColumnDefinition Width="Auto"/>
            </Grid.ColumnDefinitions>
            <!-- The canonical text stays in ShortcutText (collapsed); the
                 keycaps are drawn from it. -->
            <TextBlock x:Name="ShortcutText" Visibility="Collapsed"/>
            <StackPanel x:Name="KeycapPanel" Orientation="Horizontal"
                        VerticalAlignment="Center"/>
            <TextBlock x:Name="RecorderHint" Grid.Column="1" Text="Press new keys"
                       VerticalAlignment="Center" Visibility="Collapsed"
                       Margin="12,0,2,0" FontSize="11"
                       Foreground="{DynamicResource SnipAccentBrush}"/>
          </Grid>
        </Button>
        <TextBlock Grid.Row="1" Grid.Column="2" Margin="0,6,0,14" FontSize="11"
                   TextWrapping="Wrap"
                   Foreground="{DynamicResource SnipInk3Brush}"
                   Text="One key plus at least two modifiers."/>

        <Label Grid.Row="2" Target="{Binding ElementName=SaveFolderBox}"
               Padding="0" Margin="0,0,0,14" HorizontalContentAlignment="Right"
               VerticalAlignment="Center"
               Foreground="{DynamicResource SnipInk2Brush}"
               Content="Save _folder"/>
        <Border Grid.Row="2" Grid.Column="2" Margin="0,0,0,14"
                Style="{StaticResource SnipFieldFrameStyle}">
          <Grid>
            <Grid.ColumnDefinitions>
              <ColumnDefinition Width="*"/>
              <ColumnDefinition Width="Auto"/>
            </Grid.ColumnDefinitions>
            <TextBox x:Name="SaveFolderBox" TabIndex="2"
                     Style="{StaticResource SnipFieldTextBoxStyle}"
                     ToolTip="Folder used by Save actions"
                     AutomationProperties.Name="Default save folder"/>
            <Button x:Name="BrowseBtn" Grid.Column="1" TabIndex="3"
                    Width="26" Height="24" Margin="0,0,3,0"
                    Style="{StaticResource SnipFieldIconButtonStyle}"
                    ToolTip="Browse for a folder"
                    AutomationProperties.Name="Browse for the save folder">
              <TextBlock Text="&#xE838;" FontSize="14"
                         FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets"/>
            </Button>
          </Grid>
        </Border>

        <TextBlock Grid.Row="3" HorizontalAlignment="Right"
                   VerticalAlignment="Center"
                   Foreground="{DynamicResource SnipInk2Brush}"
                   Text="Save format"/>
        <Border x:Name="SaveFormatBox" Grid.Row="3" Grid.Column="2"
                HorizontalAlignment="Left" CornerRadius="6" Padding="2"
                BorderThickness="1"
                Background="{DynamicResource SnipChromeBrush}"
                BorderBrush="{DynamicResource SnipLineBrush}"
                AutomationProperties.Name="Default save format">
          <StackPanel Orientation="Horizontal">
            <RadioButton x:Name="SaveFormatPng" GroupName="SaveFormat" Tag="Png"
                         TabIndex="4" Content="PNG" Margin="0,0,2,0"
                         Style="{StaticResource SnipSegmentStyle}"
                         ToolTip="Preselect PNG in the Save dialog"
                         AutomationProperties.Name="PNG"
                         AutomationProperties.HelpText="Default save format"/>
            <RadioButton x:Name="SaveFormatJpeg" GroupName="SaveFormat" Tag="Jpeg"
                         TabIndex="5" Content="JPEG" Margin="0,0,2,0"
                         Style="{StaticResource SnipSegmentStyle}"
                         ToolTip="Preselect JPEG in the Save dialog"
                         AutomationProperties.Name="JPEG"
                         AutomationProperties.HelpText="Default save format"/>
            <RadioButton x:Name="SaveFormatBmp" GroupName="SaveFormat" Tag="Bmp"
                         TabIndex="6" Content="BMP"
                         Style="{StaticResource SnipSegmentStyle}"
                         ToolTip="Preselect BMP in the Save dialog"
                         AutomationProperties.Name="BMP"
                         AutomationProperties.HelpText="Default save format"/>
          </StackPanel>
        </Border>
        <TextBlock Grid.Row="4" Grid.Column="2" Margin="0,6,0,14" FontSize="11"
                   TextWrapping="Wrap"
                   Foreground="{DynamicResource SnipInk3Brush}"
                   Text="Preselected in the Save dialog; you can still switch format there."/>

        <TextBlock Grid.Row="5" HorizontalAlignment="Right"
                   VerticalAlignment="Top" Margin="0,2,0,0"
                   Foreground="{DynamicResource SnipInk2Brush}"
                   Text="Startup"/>
        <StackPanel Grid.Row="5" Grid.Column="2">
          <CheckBox x:Name="LaunchCheck" TabIndex="7" Margin="0,0,0,6" FontSize="12"
                    Content="_Launch SnipIT at sign-in"
                    ToolTip="Start SnipIT automatically after signing in"
                    AutomationProperties.Name="Launch SnipIT at sign-in"/>
          <CheckBox x:Name="WidgetCheck" TabIndex="8" FontSize="12"
                    Content="Show the _edge-reveal capture widget"
                    ToolTip="Show capture controls at the top screen edge"
                    AutomationProperties.Name="Show edge-reveal capture widget"/>
        </StackPanel>
      </Grid>
    </ScrollViewer>
  </DockPanel>
</Window>

'@
    AboutWindow = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="About SnipIT" Width="480" Height="410"
        WindowStartupLocation="CenterScreen" WindowStyle="SingleBorderWindow"
        ResizeMode="NoResize" ShowInTaskbar="False"
        UseLayoutRounding="True" SnapsToDevicePixels="True"
        TextOptions.TextFormattingMode="Ideal"
        AutomationProperties.Name="About SnipIT">
  <!-- Same language as Settings: panel ground, ink hierarchy, 1 px line
       separators, right-aligned ink2 labels over ink values. -->
  <DockPanel LastChildFill="True">
    <Border DockPanel.Dock="Bottom" BorderThickness="0,1,0,0"
            BorderBrush="{DynamicResource SnipLineBrush}">
      <Grid Margin="20,10,20,10" MinHeight="32">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>
        <TextBlock VerticalAlignment="Center" TextWrapping="Wrap" FontSize="11"
                   Margin="0,0,16,0"
                   Foreground="{DynamicResource SnipInk3Brush}"
                   Text="One script. No installer, no admin rights, nothing leaves your PC."/>
        <Button x:Name="CloseBtn" Grid.Column="1" TabIndex="1" MinWidth="96"
                Height="32" FontSize="12"
                Style="{DynamicResource AccentButtonStyle}"
                ToolTip="Close About (Esc)"
                AutomationProperties.Name="Close About">
          <AccessText Text="_Close"/>
        </Button>
      </Grid>
    </Border>

    <StackPanel>
      <!-- The mark, the name and what it is. -->
      <Grid Margin="24,24,24,20">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="*"/>
        </Grid.ColumnDefinitions>
        <Image x:Name="AppMark" Width="56" Height="56" Margin="0,0,18,0"
               VerticalAlignment="Top"
               RenderOptions.BitmapScalingMode="HighQuality"
               AutomationProperties.Name="SnipIT mark"/>
        <StackPanel Grid.Column="1" VerticalAlignment="Center">
          <TextBlock Text="SnipIT" FontSize="20" FontWeight="SemiBold"
                     Foreground="{DynamicResource SnipInkBrush}"/>
          <TextBlock Margin="0,4,0,0" TextWrapping="Wrap" FontSize="12"
                     Foreground="{DynamicResource SnipInk2Brush}"
                     Text="Capture, annotate, copy or save. A screenshot tool for Windows 11."/>
        </StackPanel>
      </Grid>
      <Border Height="1" Background="{DynamicResource SnipLineBrush}"/>

      <Grid Margin="24,18,24,16">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="136"/>
          <ColumnDefinition Width="14"/>
          <ColumnDefinition Width="*"/>
        </Grid.ColumnDefinitions>
        <Grid.RowDefinitions>
          <RowDefinition Height="Auto"/><RowDefinition Height="Auto"/>
          <RowDefinition Height="Auto"/><RowDefinition Height="Auto"/>
          <RowDefinition Height="Auto"/><RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>
        <TextBlock Grid.Row="0" Text="Version" Margin="0,0,0,10"
                   HorizontalAlignment="Right" FontSize="12"
                   Foreground="{DynamicResource SnipInk2Brush}"/>
        <TextBlock x:Name="VersionText" Grid.Row="0" Grid.Column="2" Margin="0,0,0,10"
                   FontSize="12" Foreground="{DynamicResource SnipInkBrush}"
                   AutomationProperties.Name="Version"/>
        <TextBlock Grid.Row="1" Text="PowerShell" Margin="0,0,0,10"
                   HorizontalAlignment="Right" FontSize="12"
                   Foreground="{DynamicResource SnipInk2Brush}"/>
        <TextBlock x:Name="PowerShellText" Grid.Row="1" Grid.Column="2" Margin="0,0,0,10"
                   FontSize="12" Foreground="{DynamicResource SnipInkBrush}"
                   AutomationProperties.Name="PowerShell version"/>
        <TextBlock Grid.Row="2" Text=".NET runtime" Margin="0,0,0,10"
                   HorizontalAlignment="Right" FontSize="12"
                   Foreground="{DynamicResource SnipInk2Brush}"/>
        <TextBlock x:Name="DotNetText" Grid.Row="2" Grid.Column="2" Margin="0,0,0,10"
                   FontSize="12" Foreground="{DynamicResource SnipInkBrush}"
                   AutomationProperties.Name=".NET runtime version"/>
        <TextBlock Grid.Row="3" Text="Smart capture shortcut" Margin="0,0,0,10"
                   HorizontalAlignment="Right" FontSize="12"
                   Foreground="{DynamicResource SnipInk2Brush}"/>
        <Border Grid.Row="3" Grid.Column="2" Margin="0,0,0,10"
                HorizontalAlignment="Left" CornerRadius="4" Padding="7,1,7,1"
                BorderThickness="0,0,0,2"
                Background="{DynamicResource SnipRaisedBrush}"
                BorderBrush="{DynamicResource SnipMatBrush}">
          <TextBlock x:Name="ShortcutText" FontSize="12" FontWeight="SemiBold"
                     Foreground="{DynamicResource SnipInkBrush}"
                     AutomationProperties.Name="Active Smart capture shortcut"/>
        </Border>
        <TextBlock Grid.Row="4" Text="Repository" Margin="0,0,0,10"
                   HorizontalAlignment="Right" FontSize="12"
                   Foreground="{DynamicResource SnipInk2Brush}"/>
        <TextBlock Grid.Row="4" Grid.Column="2" Margin="0,0,0,10" FontSize="12"
                   TextTrimming="CharacterEllipsis"
                   AutomationProperties.Name="Repository"><Hyperlink
            x:Name="RepositoryLink" ToolTip="Open the repository in your browser"
            Foreground="{DynamicResource SnipAccentBrush}"><Run
            x:Name="RepositoryText"/></Hyperlink></TextBlock>
        <TextBlock Grid.Row="5" Text="Licence"
                   HorizontalAlignment="Right" FontSize="12"
                   Foreground="{DynamicResource SnipInk2Brush}"/>
        <TextBlock x:Name="LicenseText" Grid.Row="5" Grid.Column="2" FontSize="12"
                   Foreground="{DynamicResource SnipInkBrush}"
                   AutomationProperties.Name="Licence"/>
      </Grid>
    </StackPanel>
  </DockPanel>
</Window>

'@
    FloatingWidget = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="SnipIT capture widget" WindowStyle="ToolWindow"
        Topmost="True" ShowInTaskbar="False" ShowActivated="False"
        ResizeMode="NoResize" Width="304" Height="108"
        WindowStartupLocation="Manual"
        UseLayoutRounding="True" SnapsToDevicePixels="True"
        TextOptions.TextFormattingMode="Ideal"
        AutomationProperties.Name="SnipIT capture widget">
  <!-- The top-edge capture bar: the chrome surface, four tiles with the icon
       over the label, Smart in cyan. Native tool-window title bar kept (no
       transparency, no effects). The styles live on the grid, not on
       Window.Resources: a Window that declares its own resources never
       receives the themed Fluent defaults (Initialize-SnipWindowTheme). -->
  <UniformGrid Rows="1" Columns="4" Margin="6" VerticalAlignment="Center">
    <UniformGrid.Resources>
      <Style x:Key="SnipWidgetTileStyle" TargetType="Button">
        <Setter Property="Foreground" Value="{DynamicResource SnipInk2Brush}"/>
        <Setter Property="Background" Value="Transparent"/>
        <Setter Property="FontSize" Value="11"/>
        <Setter Property="Margin" Value="2,0"/>
        <Setter Property="Height" Value="52"/>
        <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
        <Setter Property="Template">
          <Setter.Value>
            <ControlTemplate TargetType="Button">
              <Border x:Name="Tile" CornerRadius="6" BorderThickness="1"
                      Background="{TemplateBinding Background}"
                      BorderBrush="Transparent">
                <ContentPresenter HorizontalAlignment="Center"
                                  VerticalAlignment="Center"/>
              </Border>
              <ControlTemplate.Triggers>
                <Trigger Property="IsMouseOver" Value="True">
                  <Setter TargetName="Tile" Property="Background"
                          Value="{DynamicResource SnipRaisedBrush}"/>
                  <Setter Property="Foreground" Value="{DynamicResource SnipInkBrush}"/>
                </Trigger>
                <Trigger Property="IsPressed" Value="True">
                  <Setter TargetName="Tile" Property="Background"
                          Value="{DynamicResource SnipHoverBrush}"/>
                </Trigger>
                <Trigger Property="IsKeyboardFocused" Value="True">
                  <Setter TargetName="Tile" Property="BorderBrush"
                          Value="{DynamicResource SnipAccentBrush}"/>
                </Trigger>
                <Trigger Property="IsEnabled" Value="False">
                  <Setter Property="Foreground" Value="{DynamicResource SnipDisabledBrush}"/>
                </Trigger>
              </ControlTemplate.Triggers>
            </ControlTemplate>
          </Setter.Value>
        </Setter>
      </Style>
      <!-- The primary tile: cyan fill, on-accent ink. -->
      <Style x:Key="SnipWidgetPrimaryTileStyle" TargetType="Button"
             BasedOn="{StaticResource SnipWidgetTileStyle}">
        <Setter Property="Foreground" Value="{DynamicResource SnipOnAccentBrush}"/>
        <Setter Property="Background" Value="{DynamicResource SnipAccentBrush}"/>
        <Setter Property="Template">
          <Setter.Value>
            <ControlTemplate TargetType="Button">
              <Border x:Name="Tile" CornerRadius="6" BorderThickness="1"
                      Background="{TemplateBinding Background}"
                      BorderBrush="Transparent">
                <ContentPresenter HorizontalAlignment="Center"
                                  VerticalAlignment="Center"/>
              </Border>
              <ControlTemplate.Triggers>
                <Trigger Property="IsMouseOver" Value="True">
                  <Setter TargetName="Tile" Property="BorderBrush"
                          Value="{DynamicResource SnipOnAccentBrush}"/>
                </Trigger>
                <Trigger Property="IsPressed" Value="True">
                  <Setter TargetName="Tile" Property="Background"
                          Value="{DynamicResource SnipAccentDimBrush}"/>
                  <Setter Property="Foreground" Value="{DynamicResource SnipAccentBrush}"/>
                </Trigger>
                <Trigger Property="IsKeyboardFocused" Value="True">
                  <Setter TargetName="Tile" Property="BorderBrush"
                          Value="{DynamicResource SnipInkBrush}"/>
                </Trigger>
                <Trigger Property="IsEnabled" Value="False">
                  <Setter Property="Foreground" Value="{DynamicResource SnipDisabledBrush}"/>
                </Trigger>
              </ControlTemplate.Triggers>
            </ControlTemplate>
          </Setter.Value>
        </Setter>
      </Style>
    </UniformGrid.Resources>
    <Button x:Name="SmartBtn" TabIndex="0"
            Style="{StaticResource SnipWidgetPrimaryTileStyle}"
            ToolTip="Smart capture: click a window or drag a region"
            AutomationProperties.Name="Smart capture">
      <StackPanel>
        <TextBlock Text="&#xE7C5;" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets"
                   FontSize="18" HorizontalAlignment="Center" Margin="0,0,0,4"/>
        <AccessText Text="_Smart" HorizontalAlignment="Center"/>
      </StackPanel>
    </Button>
    <Button x:Name="FullBtn" TabIndex="1"
            Style="{StaticResource SnipWidgetTileStyle}"
            ToolTip="Capture the full desktop"
            AutomationProperties.Name="Full desktop capture">
      <StackPanel>
        <TextBlock Text="&#xE740;" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets"
                   FontSize="18" HorizontalAlignment="Center" Margin="0,0,0,4"/>
        <AccessText Text="_Full" HorizontalAlignment="Center"/>
      </StackPanel>
    </Button>
    <Button x:Name="WindowBtn" TabIndex="2"
            Style="{StaticResource SnipWidgetTileStyle}"
            ToolTip="Capture the active window"
            AutomationProperties.Name="Active window capture">
      <StackPanel>
        <TextBlock Text="&#xE737;" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets"
                   FontSize="18" HorizontalAlignment="Center" Margin="0,0,0,4"/>
        <AccessText Text="_Window" HorizontalAlignment="Center"/>
      </StackPanel>
    </Button>
    <Button x:Name="SettingsBtn" TabIndex="3"
            Style="{StaticResource SnipWidgetTileStyle}"
            ToolTip="Open SnipIT Settings"
            AutomationProperties.Name="Open SnipIT Settings">
      <StackPanel>
        <TextBlock Text="&#xE713;" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets"
                   FontSize="18" HorizontalAlignment="Center" Margin="0,0,0,4"/>
        <AccessText Text="Se_ttings" HorizontalAlignment="Center"/>
      </StackPanel>
    </Button>
  </UniformGrid>
</Window>

'@
}

# Portable presentation and display policy. No Windows runtime types belong here.

function New-SnipDisplayTopology {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$MonitorDescriptors,
        [string]$RequestId = ([guid]::NewGuid().ToString('N')),
        [datetime]$CapturedAtUtc = [datetime]::UtcNow
    )

    if ($null -eq $MonitorDescriptors -or $MonitorDescriptors.Count -eq 0) {
        throw [ArgumentException]::new(
            'At least one monitor descriptor is required.', 'MonitorDescriptors')
    }
    $descriptors = [Collections.Generic.List[object]]::new()
    foreach ($inputDescriptor in $MonitorDescriptors) {
        $descriptors.Add((Copy-SnipSemanticValue -Value $inputDescriptor))
    }
    $layouts = @(Get-SnipMonitorLayouts -MonitorDescriptors $descriptors.ToArray())

    foreach ($layout in $layouts) {
        $descriptor = $layout.Descriptor
        $workDefaults = [ordered]@{
            WorkX = [double]$layout.PhysicalX
            WorkY = [double]$layout.PhysicalY
            WorkWidth = [double]$layout.PhysicalWidth
            WorkHeight = [double]$layout.PhysicalHeight
        }
        foreach ($entry in $workDefaults.GetEnumerator()) {
            if ($null -eq $descriptor.PSObject.Properties[$entry.Key]) {
                $descriptor | Add-Member -NotePropertyName $entry.Key `
                    -NotePropertyValue $entry.Value
            }
        }
    }

    $left = [double]($layouts | Measure-Object -Property PhysicalX -Minimum).Minimum
    $top = [double]($layouts | Measure-Object -Property PhysicalY -Minimum).Minimum
    $right = [double]($layouts | ForEach-Object {
        [double]$_.PhysicalX + [double]$_.PhysicalWidth
    } | Measure-Object -Maximum).Maximum
    $bottom = [double]($layouts | ForEach-Object {
        [double]$_.PhysicalY + [double]$_.PhysicalHeight
    } | Measure-Object -Maximum).Maximum

    $fingerprintRows = foreach ($layout in $layouts) {
        $descriptor = $layout.Descriptor
        $idBytes = [Text.Encoding]::UTF8.GetBytes([string]$layout.Id)
        $format = [Globalization.CultureInfo]::InvariantCulture
        [string]::Format($format,
            '{0}|{1}|{2}|{3}|{4}|{5:R}|{6:R}|{7:R}|{8:R}|{9:R}|{10:R}|{11}',
            [Convert]::ToBase64String($idBytes),
            [int]$layout.PhysicalX, [int]$layout.PhysicalY,
            [int]$layout.PhysicalWidth, [int]$layout.PhysicalHeight,
            [double]$descriptor.WorkX, [double]$descriptor.WorkY,
            [double]$descriptor.WorkWidth, [double]$descriptor.WorkHeight,
            [double]$layout.DpiX, [double]$layout.DpiY,
            [bool]$layout.IsPrimary)
    }
    $fingerprintBytes = [Text.Encoding]::UTF8.GetBytes(
        [string]::Join("`n", [string[]]@($fingerprintRows)))
    $fingerprint = [Convert]::ToHexString(
        [Security.Cryptography.SHA256]::HashData($fingerprintBytes)).ToLowerInvariant()

    [pscustomobject][ordered]@{
        RequestId = [string]$RequestId
        CapturedAtUtc = $CapturedAtUtc.ToUniversalTime().ToString(
            'O', [Globalization.CultureInfo]::InvariantCulture)
        Descriptors = [object[]]@($descriptors.ToArray() | ForEach-Object {
            Copy-SnipSemanticValue -Value $_
        })
        Layouts = [object[]]@($layouts | ForEach-Object {
            Copy-SnipSemanticValue -Value $_
        })
        VirtualPhysicalBounds = [pscustomobject][ordered]@{
            X = [int][math]::Round($left)
            Y = [int][math]::Round($top)
            Width = [int][math]::Round($right - $left)
            Height = [int][math]::Round($bottom - $top)
        }
        Fingerprint = $fingerprint
    }
}

# Rows for the tray's Display submenu, one per monitor. Pure so the WinForms
# side has nothing left to decide: the list seeded at menu construction and the
# list rebuilt on DropDownOpening come from this one builder. An empty monitor
# list yields a single disabled placeholder row, because WinForms gates both the
# submenu arrow and DropDownOpening on HasDropDownItems - a submenu that starts
# empty and hoped to fill itself on opening never opens at all.
function Get-SnipDisplayMenuModel {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowNull()] [AllowEmptyCollection()] [object[]]$Descriptors
    )

    $rows = [Collections.Generic.List[object]]::new()
    foreach ($descriptor in @($Descriptors)) {
        if ($null -eq $descriptor) { continue }
        $monitorId = [string]$descriptor.Id
        $displayName = if ($null -ne $descriptor.PSObject.Properties['DisplayName'] -and
            -not [string]::IsNullOrWhiteSpace([string]$descriptor.DisplayName)) {
            [string]$descriptor.DisplayName
        } else { $monitorId }
        $primarySuffix = if ([bool]$descriptor.IsPrimary) { ' (Primary)' } else { '' }
        $itemName = 'Display_' + [Convert]::ToBase64String(
            [Text.Encoding]::UTF8.GetBytes($monitorId)).TrimEnd('=')
        $itemText = '{0} - {1} x {2}{3}' -f $displayName,
            [int]$descriptor.Width, [int]$descriptor.Height, $primarySuffix
        $rows.Add([pscustomobject][ordered]@{
            Name = $itemName
            Text = $itemText
            MonitorId = $monitorId
            Enabled = $true
            IsPlaceholder = $false
        })
    }
    if ($rows.Count -eq 0) {
        $rows.Add([pscustomobject][ordered]@{
            Name = 'Display_None'
            Text = 'No displays detected'
            MonitorId = ''
            Enabled = $false
            IsPlaceholder = $true
        })
    }
    [object[]]@($rows.ToArray())
}

function Get-SnipWidgetPlacement {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Topology,
        [Parameter(Mandatory)] $PointerPhysicalPosition,
        [AllowNull()][string]$LastValidMonitorId = $null
    )

    foreach ($propertyName in 'X','Y') {
        if ($null -eq $PointerPhysicalPosition.PSObject.Properties[$propertyName]) {
            throw [ArgumentException]::new(
                "Pointer position is missing '$propertyName'.", 'PointerPhysicalPosition')
        }
    }
    $descriptors = @($Topology.Descriptors)
    if ($descriptors.Count -eq 0) {
        throw [ArgumentException]::new(
            'At least one monitor descriptor is required.', 'Topology')
    }

    $pointerX = [double]$PointerPhysicalPosition.X
    $pointerY = [double]$PointerPhysicalPosition.Y
    $monitor = $null
    foreach ($candidate in $descriptors) {
        $left = [double]$candidate.X
        $top = [double]$candidate.Y
        $right = $left + [double]$candidate.Width
        $bottom = $top + [double]$candidate.Height
        if ($pointerX -ge $left -and $pointerX -lt $right -and
            $pointerY -ge $top -and $pointerY -lt $bottom) {
            $monitor = $candidate
            break
        }
    }
    $virtualBounds = $Topology.VirtualPhysicalBounds
    $pointerIsInsideVirtualBounds = $pointerX -ge [double]$virtualBounds.X -and
        $pointerX -lt ([double]$virtualBounds.X + [double]$virtualBounds.Width) -and
        $pointerY -ge [double]$virtualBounds.Y -and
        $pointerY -lt ([double]$virtualBounds.Y + [double]$virtualBounds.Height)
    if ($null -eq $monitor -and $pointerIsInsideVirtualBounds -and
        -not [string]::IsNullOrWhiteSpace($LastValidMonitorId)) {
        $monitor = @($descriptors | Where-Object {
            [string]$_.Id -ceq $LastValidMonitorId
        }) | Select-Object -First 1
    }
    if ($null -eq $monitor) {
        $monitor = @($descriptors | Where-Object { [bool]$_.IsPrimary }) |
            Select-Object -First 1
    }
    if ($null -eq $monitor) {
        $monitor = $descriptors[0]
    }

    foreach ($propertyName in 'WorkX','WorkY','WorkWidth','WorkHeight','DpiX','DpiY') {
        if ($null -eq $monitor.PSObject.Properties[$propertyName]) {
            throw [ArgumentException]::new(
                "Monitor descriptor is missing '$propertyName'.", 'Topology')
        }
    }
    $monitorX = [double]$monitor.X
    $monitorY = [double]$monitor.Y
    $workX = [double]$monitor.WorkX
    $workY = [double]$monitor.WorkY
    $workWidth = [double]$monitor.WorkWidth
    $workHeight = [double]$monitor.WorkHeight
    $scaleX = [double]$monitor.DpiX / 96.0
    $scaleY = [double]$monitor.DpiY / 96.0

    [pscustomobject][ordered]@{
        MonitorId = [string]$monitor.Id
        Monitor = Copy-SnipSemanticValue -Value $monitor
        WorkAreaPhysicalBounds = [pscustomobject][ordered]@{
            X = [int][math]::Round($workX)
            Y = [int][math]::Round($workY)
            Width = [int][math]::Round($workWidth)
            Height = [int][math]::Round($workHeight)
        }
        MonitorLocalDipWorkArea = [pscustomobject][ordered]@{
            X = (ConvertTo-SnipDipPoint -PhysicalX $workX -PhysicalY $workY `
                -MonitorPhysicalX $monitorX -MonitorPhysicalY $monitorY `
                -ScaleX $scaleX -ScaleY $scaleY).X
            Y = (ConvertTo-SnipDipPoint -PhysicalX $workX -PhysicalY $workY `
                -MonitorPhysicalX $monitorX -MonitorPhysicalY $monitorY `
                -ScaleX $scaleX -ScaleY $scaleY).Y
            Width = $workWidth / $scaleX
            Height = $workHeight / $scaleY
        }
    }
}

function Get-SnipPreviewPlacement {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $CaptureBounds,
        [Parameter(Mandatory)] $Topology,
        [AllowNull()] $PointerPhysicalPosition = $null,
        [double]$SpanningCoverage = 0.8
    )

    foreach ($propertyName in 'X','Y','Width','Height') {
        if ($null -eq $CaptureBounds.PSObject.Properties[$propertyName]) {
            throw [ArgumentException]::new(
                "Capture bounds is missing '$propertyName'.", 'CaptureBounds')
        }
    }
    $descriptors = @($Topology.Descriptors)
    if ($descriptors.Count -eq 0) {
        throw [ArgumentException]::new(
            'At least one monitor descriptor is required.', 'Topology')
    }

    $captureLeft = [double]$CaptureBounds.X
    $captureTop = [double]$CaptureBounds.Y
    $captureRight = $captureLeft + [double]$CaptureBounds.Width
    $captureBottom = $captureTop + [double]$CaptureBounds.Height
    $captureCenterX = $captureLeft + ([double]$CaptureBounds.Width / 2)
    $captureCenterY = $captureTop + ([double]$CaptureBounds.Height / 2)
    $captureMonitor = $null
    $largestIntersection = -1.0
    $captureMonitorContainsCenter = $false
    $fullyCoveredCount = 0
    foreach ($monitor in $descriptors) {
        $left = [double]$monitor.X
        $top = [double]$monitor.Y
        $right = $left + [double]$monitor.Width
        $bottom = $top + [double]$monitor.Height
        $intersectionWidth = [math]::Max(0.0,
            [math]::Min($captureRight, $right) - [math]::Max($captureLeft, $left))
        $intersectionHeight = [math]::Max(0.0,
            [math]::Min($captureBottom, $bottom) - [math]::Max($captureTop, $top))
        $intersection = $intersectionWidth * $intersectionHeight
        $monitorArea = [double]$monitor.Width * [double]$monitor.Height
        if ($monitorArea -gt 0 -and ($intersection / $monitorArea) -ge $SpanningCoverage) {
            $fullyCoveredCount++
        }
        $containsCenter = $captureCenterX -ge $left -and $captureCenterX -lt $right -and
            $captureCenterY -ge $top -and $captureCenterY -lt $bottom
        $shouldSelect = $intersection -gt $largestIntersection
        if (-not $shouldSelect -and $intersection -eq $largestIntersection) {
            if ($containsCenter -and -not $captureMonitorContainsCenter) {
                $shouldSelect = $true
            } elseif ($containsCenter -eq $captureMonitorContainsCenter -and
                [bool]$monitor.IsPrimary -and -not [bool]$captureMonitor.IsPrimary) {
                $shouldSelect = $true
            }
        }
        if ($shouldSelect) {
            $captureMonitor = $monitor
            $largestIntersection = $intersection
            $captureMonitorContainsCenter = $containsCenter
        }
    }

    # Largest-intersection is the right answer for a capture that lives on one
    # monitor. It is the wrong answer for a full-desktop capture, which covers
    # every monitor and therefore always resolves to whichever display happens
    # to have the most pixels — the editor opens on the 4K panel even when the
    # user pressed the hotkey on the laptop screen. When the capture covers most
    # of more than one monitor there is no "capture monitor" to speak of, so
    # follow the user instead: the pointer's display, else the primary.
    $spansMultipleMonitors = $fullyCoveredCount -gt 1
    $placementReason = 'LargestIntersection'
    if ($spansMultipleMonitors) {
        $pointerMonitor = $null
        if ($null -ne $PointerPhysicalPosition -and
            $null -ne $PointerPhysicalPosition.PSObject.Properties['X'] -and
            $null -ne $PointerPhysicalPosition.PSObject.Properties['Y']) {
            $pointerX = [double]$PointerPhysicalPosition.X
            $pointerY = [double]$PointerPhysicalPosition.Y
            foreach ($monitor in $descriptors) {
                $left = [double]$monitor.X
                $top = [double]$monitor.Y
                if ($pointerX -ge $left -and $pointerX -lt ($left + [double]$monitor.Width) -and
                    $pointerY -ge $top -and $pointerY -lt ($top + [double]$monitor.Height)) {
                    $pointerMonitor = $monitor
                    break
                }
            }
        }
        if ($null -ne $pointerMonitor) {
            $captureMonitor = $pointerMonitor
            $placementReason = 'PointerMonitor'
        } else {
            $primaryMonitor = @($descriptors | Where-Object { [bool]$_.IsPrimary }) |
                Select-Object -First 1
            if ($null -ne $primaryMonitor) {
                $captureMonitor = $primaryMonitor
                $placementReason = 'PrimaryMonitor'
            } else {
                $placementReason = 'SpanningFallback'
            }
        }
    }

    $workX = [double]$captureMonitor.WorkX
    $workY = [double]$captureMonitor.WorkY
    $workWidth = [double]$captureMonitor.WorkWidth
    $workHeight = [double]$captureMonitor.WorkHeight
    $scaleX = [double]$captureMonitor.DpiX / 96.0
    $scaleY = [double]$captureMonitor.DpiY / 96.0
    $initialPhysicalWidth = [math]::Min(
        $workWidth, [math]::Round(1180.0 * $scaleX))
    $initialPhysicalHeight = [math]::Min(
        $workHeight, [math]::Round(760.0 * $scaleY))
    $initialPhysicalWidth = [math]::Max(
        [math]::Min($workWidth, [math]::Round(860.0 * $scaleX)),
        $initialPhysicalWidth)
    $initialPhysicalHeight = [math]::Max(
        [math]::Min($workHeight, [math]::Round(540.0 * $scaleY)),
        $initialPhysicalHeight)
    # Centring on the capture only means something when the capture's centre is
    # on the display we are placing onto. Clamping a far-away centre into the
    # work area pins the window against whichever edge is nearest — a
    # full-desktop capture centred over the neighbouring monitor used to open
    # flush against this one's left edge. Once the centre is outside, drop the
    # pretence and centre the window on the work area itself.
    $centreIsOnWorkArea = $captureCenterX -ge $workX -and
        $captureCenterX -lt ($workX + $workWidth) -and
        $captureCenterY -ge $workY -and
        $captureCenterY -lt ($workY + $workHeight)
    if ($centreIsOnWorkArea) {
        $initialX = [math]::Max($workX, [math]::Min(
            $captureCenterX - ($initialPhysicalWidth / 2),
            $workX + $workWidth - $initialPhysicalWidth))
        $initialY = [math]::Max($workY, [math]::Min(
            $captureCenterY - ($initialPhysicalHeight / 2),
            $workY + $workHeight - $initialPhysicalHeight))
        $anchor = 'CaptureCentre'
    } else {
        $initialX = $workX + (($workWidth - $initialPhysicalWidth) / 2)
        $initialY = $workY + (($workHeight - $initialPhysicalHeight) / 2)
        $anchor = 'WorkAreaCentre'
    }

    $initialDip = ConvertTo-SnipDipPoint -PhysicalX $initialX -PhysicalY $initialY `
        -MonitorPhysicalX 0 -MonitorPhysicalY 0 -ScaleX $scaleX -ScaleY $scaleY
    $initialPhysical = ConvertTo-SnipPhysicalPoint -DipX $initialDip.X -DipY $initialDip.Y `
        -MonitorPhysicalX 0 -MonitorPhysicalY 0 -ScaleX $scaleX -ScaleY $scaleY

    [pscustomobject][ordered]@{
        CaptureMonitor = $captureMonitor
        PlacementReason = $placementReason
        Anchor = $anchor
        SpansMultipleMonitors = $spansMultipleMonitors
        InitialBounds = [pscustomobject][ordered]@{
            X = $initialDip.X
            Y = $initialDip.Y
            Width = $initialPhysicalWidth / $scaleX
            Height = $initialPhysicalHeight / $scaleY
        }
        InitialPhysicalBounds = [pscustomobject][ordered]@{
            X = $initialPhysical.X
            Y = $initialPhysical.Y
            Width = [int][math]::Round($initialPhysicalWidth)
            Height = [int][math]::Round($initialPhysicalHeight)
        }
    }
}

function New-SnipPresentationState {
    [CmdletBinding()]
    param(
        [string]$ActiveTool = 'Select',
        [double]$ViewportWidth = 1200,
        [double]$ViewportHeight = 760,
        [string]$StatusKind = 'Idle',
        [AllowNull()][string]$StatusText = '',
        [AllowNull()][string]$SelectionId = $null,
        [bool]$CanUndo = $false,
        [bool]$CanRedo = $false,
        [bool]$HasCrop = $false,
        [AllowNull()]$CaptureBounds = $null,
        [AllowNull()]$DisplayTopology = $null
    )

    [pscustomobject][ordered]@{
        ActiveTool = [string](Copy-SnipSemanticValue -Value $ActiveTool)
        ViewportWidth = [double]$ViewportWidth
        ViewportHeight = [double]$ViewportHeight
        StatusKind = [string](Copy-SnipSemanticValue -Value $StatusKind)
        StatusText = [string](Copy-SnipSemanticValue -Value $StatusText)
        SelectionId = Copy-SnipSemanticValue -Value $SelectionId
        CanUndo = [bool]$CanUndo
        CanRedo = [bool]$CanRedo
        HasCrop = [bool]$HasCrop
        CaptureBounds = Copy-SnipSemanticValue -Value $CaptureBounds
        DisplayTopology = Copy-SnipSemanticValue -Value $DisplayTopology
    }
}

function Get-SnipPreviewCapabilities {
    [CmdletBinding()]
    param()

    [pscustomobject][ordered]@{
        SupportedTools = [string[]]@(
            'Select','Highlight','RectangleEllipse','ArrowLine','Text','Pen','Steps',
            'BlurPixelate','Crop')
        ExposedTools = [string[]]@(
            'Select','Highlight','RectangleEllipse','ArrowLine','Text','Pen','Steps',
            'BlurPixelate','Crop')
        Commands = [string[]]@(
            'CopyAndClose','CopyKeepOpen','Save','Close','NewSnip','Undo','Redo',
            'DeleteSelection','DuplicateSelection','ApplyCrop','ResetCrop','FocusCanvas')
    }
}

function Get-SnipStatusPresentation {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$State,
        [Parameter(Mandatory)][double]$WindowWidth
    )

    $mode = Get-PreviewResponsiveMode -Width $State.ViewportWidth `
        -Height $State.ViewportHeight
    # Idle says so in plain words. In a narrow window the idle line is
    # dropped outright (no stand-in glyph) so the footer keeps its room.
    if ($State.StatusKind -eq 'Idle') {
        return [pscustomobject][ordered]@{
            Text = if ($mode -eq 'Narrow') { '' } else { 'Ready' }
            ToolTip = $null
            HelpText = ''
            Width = if ($mode -eq 'Narrow') { 0.0 } else { 150.0 }
            PaddingHorizontal = if ($mode -eq 'Narrow') { 0.0 } else { 10.0 }
            Trimming = 'None'
            IndicatorVisible = $mode -ne 'Narrow'
        }
    }

    $text = [string]$State.StatusText
    $desiredWidth = [math]::Max(150.0, 34.0 + $text.Length * 7.0)
    $width = switch ($mode) {
        'Compact' { 150.0 }
        'Narrow' {
            [math]::Min($desiredWidth, [math]::Max(150.0, $WindowWidth - 60.0))
        }
        default { $desiredWidth }
    }
    [pscustomobject][ordered]@{
        Text = $text
        ToolTip = $text
        HelpText = $text
        Width = [double]$width
        PaddingHorizontal = 10.0
        Trimming = if ($width -lt $desiredWidth) { 'CharacterEllipsis' } else { 'None' }
        IndicatorVisible = $mode -ne 'Narrow'
    }
}

function Get-SnipCommandPresentation {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$State)

    $capabilities = Get-SnipPreviewCapabilities
    $selectionEnabled = -not [string]::IsNullOrWhiteSpace([string]$State.SelectionId)
    for ($index = 0; $index -lt $capabilities.Commands.Count; $index++) {
        $name = $capabilities.Commands[$index]
        $enabled = switch ($name) {
            'Undo' { [bool]$State.CanUndo }
            'Redo' { [bool]$State.CanRedo }
            { $_ -in @('DeleteSelection','DuplicateSelection') } { $selectionEnabled }
            { $_ -in @('ApplyCrop','ResetCrop') } { [bool]$State.HasCrop }
            default { $true }
        }
        [pscustomobject][ordered]@{
            Name = $name
            Visible = $true
            Enabled = [bool]$enabled
            Checked = $false
            Priority = $index
        }
    }
}

function Resolve-SnipPresentationKeyIntent {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$FocusedRole,
        [Parameter(Mandatory)][hashtable]$EditorState,
        [Parameter(Mandatory)][string]$Key,
        [AllowNull()][AllowEmptyCollection()][string[]]$Modifiers = @()
    )

    $command = Resolve-PreviewKeyCommand -FocusedRole $FocusedRole `
        -EditorState $EditorState -Key $Key -Modifiers $Modifiers
    if ($null -eq $command) { return $null }
    $canonicalCommand = switch ($command) {
        'NewSmartCapture' { 'NewSnip' }
        'ClosePreview' { 'Close' }
        default { [string]$command }
    }
    $type = if ($canonicalCommand -in @(
        'CopyKeepOpen','CopyAndClose','Save','NewSnip','Close')) {
        'InvokeCommand'
    } else {
        'RouteCommand'
    }
    [pscustomobject][ordered]@{
        Type = $type
        Command = $canonicalCommand
        SourceCommand = [string]$command
    }
}

function Invoke-SnipPresentationIntent {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$State,
        [Parameter(Mandatory)]$Intent
    )

    # Copy-on-write: intents replace top-level fields only and never write into
    # CaptureBounds or DisplayTopology, so the next state shares those nested
    # values with the previous one instead of deep-copying them per intent.
    $nextState = if ($State -is [System.Management.Automation.PSCustomObject]) {
        $State.PSObject.Copy()
    } else {
        Copy-SnipSemanticValue -Value $State
    }
    $effects = [Collections.Generic.List[object]]::new()
    $type = [string]$Intent.Type
    switch ($type) {
        'ActivateTool' {
            $tool = [string]$Intent.Tool
            $changed = [string]$nextState.ActiveTool -ne $tool
            if ($changed) {
                $effects.Add([pscustomobject][ordered]@{ Name='CancelDraft' })
            }
            $nextState.ActiveTool = $tool
            $effects.Add([pscustomobject][ordered]@{ Name='RefreshActiveChrome' })
            if ($tool -in @(
                'Select','Crop','Pen','Highlight','ArrowLine','RectangleEllipse',
                'Text','Steps','BlurPixelate')) {
                $effects.Add([pscustomobject][ordered]@{ Name='RefreshPropertyIsland' })
            }
        }
        'ResizeViewport' {
            $nextState.ViewportWidth = [double]$Intent.Width
            $nextState.ViewportHeight = [double]$Intent.Height
            $effects.Add([pscustomobject][ordered]@{ Name='RefreshStatus' })
        }
        'SetStatus' {
            $nextState.StatusKind = [string]$Intent.Kind
            $nextState.StatusText = [string]$Intent.Text
            $effects.Add([pscustomobject][ordered]@{ Name='RefreshStatus' })
        }
        'ClearStatus' {
            $nextState.StatusKind = 'Idle'
            $nextState.StatusText = ''
            $effects.Add([pscustomobject][ordered]@{ Name='RefreshStatus' })
        }
        'SyncCommandState' {
            $nextState.SelectionId = Copy-SnipSemanticValue -Value $Intent.SelectionId
            $nextState.CanUndo = [bool]$Intent.CanUndo
            $nextState.CanRedo = [bool]$Intent.CanRedo
            $nextState.HasCrop = [bool]$Intent.HasCrop
        }
        'InvokeCommand' {
            $command = [string]$Intent.Command
            $commandState = @(Get-SnipCommandPresentation -State $nextState |
                Where-Object Name -eq $command | Select-Object -First 1)
            if ($commandState.Count -gt 0 -and $commandState[0].Enabled) {
                if ($command -in @('CopyAndClose','CopyKeepOpen')) {
                    $effects.Add([pscustomobject][ordered]@{
                        Name = 'Copy'
                        CloseAfter = $command -eq 'CopyAndClose'
                    })
                } else {
                    $effects.Add([pscustomobject][ordered]@{ Name=$command })
                }
            }
        }
        'UpdateDisplayTopology' {
            $nextState.DisplayTopology = Copy-SnipSemanticValue -Value $Intent.DisplayTopology
            $effects.Add([pscustomobject][ordered]@{ Name='ApplyPlacement' })
        }
        default {
            throw "Unknown presentation intent '$type'."
        }
    }

    [pscustomobject][ordered]@{
        State = $nextState
        Effects = [object[]]$effects.ToArray()
    }
}

if ($CoreOnly) { return }

if (-not $IsWindows) { throw 'SnipIT full runtime requires Windows. Use -CoreOnly for portable development.' }

$script:UndoStackMaxDepth = 100

$script:SnipITAppVersion = '0.2.0'

$script:UtilityContext = $null

# Cached EDID friendly names, keyed by the device-interface paths they were
# built from, so a monitor being plugged in invalidates them by itself.
$script:SnipMonitorNameCache = $null

$script:SingleInstanceMutex = $null

# Work that makes a first capture, editor or Settings window open faster but
# that nothing needs at launch: add a scriptblock here and Start-SnipIdleWarmup
# runs it once the tray is up, one action per idle moment of the UI thread.
$script:SnipIdleWarmupActions = [System.Collections.Generic.List[scriptblock]]::new()

# True once the capture coordinator has finished a capture of any kind.
function Test-SnipCaptureHasRun {
    $null -ne $script:CaptureCoordinator -and $null -ne $script:CaptureCoordinator.LastResult
}

# The capture path first: right after launch a capture is the likeliest thing
# a user does. Then the native overlay, then the imaging a capture is handed
# to the editor with and the theme the editor and Settings are built on (the
# overlay uses neither), and last the WMI monitor names, which only the tray's
# Display menu and the widget show. Each step holds the UI thread for well
# under 250 ms. The overlay steps are skipped once a capture has run, since
# that paid for them. Nothing here ever reads the screen: a capture happens
# only when the user asks for one.
$script:SnipIdleWarmupActions.AddRange([scriptblock[]]@(
    { [void](Initialize-SnipCaptureWarmup -Step Native) }
    { [void](Initialize-SnipCaptureWarmup -Step Layout) }
    { [void](Initialize-SnipCaptureWarmup -Step RemoteSession) }
    { if (-not (Test-SnipCaptureHasRun)) { [void](Initialize-SnipOverlayWarmup -Step Class) } }
    { if (-not (Test-SnipCaptureHasRun)) { [void](Initialize-SnipOverlayWarmup -Step Session) } }
    { [void](Initialize-SnipCaptureWarmup -Step Imaging) }
    { Initialize-SnipThemeWarmup -Step Icon }
    { Initialize-SnipThemeWarmup -Step Fluent }
    { Initialize-SnipThemeWarmup -Step Dictionary }
    { [void](Initialize-SnipCaptureWarmup -Step Names) }
))

$script:SnipBootstrapInitializer = {

    param([ValidateSet('Bootstrap', 'Settings')][string]$Phase)

    if ($Phase -eq 'Bootstrap') {

# The native types were compiled at the top of the file, before the DPI request.
if ($script:SnipNativeLoadResult -eq 'Failed') {
    throw "SnipIT could not compile its native helpers: $script:SnipNativeCompileError"
}

$h = [ConsoleHider]::GetConsoleWindow()

if ($h -ne [IntPtr]::Zero) {
    [ConsoleHider]::ShowWindow($h, 0) | Out-Null
    # Track even though hidden — a future ShowWindow we don't control could
    # bring it back, and the capture-target guard wants it in the self set.
    $script:ConsoleHwnd = $h
}

Add-Type -AssemblyName PresentationFramework

Add-Type -AssemblyName PresentationCore

Add-Type -AssemblyName WindowsBase

Add-Type -AssemblyName System.Windows.Forms

Add-Type -AssemblyName System.Drawing

if (-not $env:SNIPIT_TEST_MODE) {
    $script:SingleInstanceCreated = $false
    $script:SingleInstanceMutex   = New-Object System.Threading.Mutex(
        $true, 'Local\SnipIT-SingleInstance-v1', [ref]$script:SingleInstanceCreated)
    if (-not $script:SingleInstanceCreated) {
        try {
            [System.Windows.Forms.MessageBox]::Show(
                'SnipIT is already running. Check the system tray (bottom-right) or press Ctrl+Alt+Shift+Q.',
                'SnipIT', 'OK', 'Information') | Out-Null
        } catch {}
        try { $script:SingleInstanceMutex.Dispose() } catch {}
        return
    }
}

$desktopDir = [Environment]::GetFolderPath('Desktop')

$startupDir = [Environment]::GetFolderPath('Startup')

$script:InstallPaths = Get-InstallPaths -LocalAppData $env:LOCALAPPDATA `
    -DesktopDir $desktopDir -StartupDir $startupDir

$script:AppHomeDir = $script:InstallPaths.AppDir

$script:SettingsPath = Get-SnipSettingsPath

if (-not $env:SNIPIT_TEST_MODE) {
    New-Item -ItemType Directory -Force -Path $script:AppHomeDir | Out-Null
}

        return $true

    }

$script:Settings = Get-SnipDefaultSettings

$script:SnipFreshInstall = $false

if (-not $env:SNIPIT_TEST_MODE) {
    $script:Settings = Read-SnipSettings -Path $script:SettingsPath
    Save-SnipSettings -Settings $script:Settings -Path $script:SettingsPath
    $script:SnipFreshInstall = Install-SnipIT -Paths $script:InstallPaths
    # This replaces the legacy unconditional Startup link with settings-owned
    # synchronization. Re-running is idempotent after the one-time migration.
    Sync-SnipStartupShortcut -Settings $script:Settings -Paths $script:InstallPaths
}

    $true

}

function Get-SnipXamlText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Name
    )

    if ($null -ne $script:SnipEmbeddedXaml -and
        $script:SnipEmbeddedXaml.Contains($Name)) {
        return [string]$script:SnipEmbeddedXaml[$Name]
    }

    $resolver = Get-Variable -Name SnipDevelopmentXamlResolver -Scope Script `
        -ValueOnly -ErrorAction Ignore
    if ($resolver -is [scriptblock]) {
        return & $resolver $Name
    }

    throw ("Embedded XAML '$Name' is unavailable and no development XAML " +
        'resolver is configured.')
}

function Get-SnipSettingsPath {
    param([string]$LocalAppData = $env:LOCALAPPDATA)

    if ([string]::IsNullOrWhiteSpace($LocalAppData)) {
        $LocalAppData = [Environment]::GetFolderPath('LocalApplicationData')
    }
    Join-Path $LocalAppData 'SnipIT\settings.json'
}

function Write-SnipDiag {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Message,
        $ErrorRecord = $null,
        [string]$Path
    )

    $ts = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff')
    $line = if ($ErrorRecord) { "[$ts] $Message :: $($ErrorRecord.Exception.Message)" }
            else              { "[$ts] $Message" }

    try {
        if ([string]::IsNullOrWhiteSpace($Path)) {
            if ($env:SNIPIT_TEST_MODE) {
                # Test runs must never append to the installed app's log.
                $Path = Join-Path ([IO.Path]::GetTempPath()) 'snipit-test-logs\snipit.log'
            } else {
                $settingsDir = Split-Path (Get-SnipSettingsPath) -Parent
                $Path = Join-Path $settingsDir 'logs\snipit.log'
            }
        }
        $logDir = Split-Path $Path -Parent
        if (-not [string]::IsNullOrWhiteSpace($logDir)) {
            New-Item -ItemType Directory -Force -Path $logDir -ErrorAction Stop | Out-Null
        }
        Add-Content -LiteralPath $Path -Value $line -Encoding utf8 -ErrorAction Stop
    } catch {
        # Diagnostics must never become a second application failure.
    }
}

function Read-SnipSettings {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Path,
        [string]$PicturesDir = [Environment]::GetFolderPath('MyPictures')
    )

    $defaults = Get-SnipDefaultSettings -PicturesDir $PicturesDir
    $diagPath = Join-Path (Split-Path $Path -Parent) 'logs\snipit.log'
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf -ErrorAction Stop)) {
        Write-SnipDiag -Message "Settings file not found; using defaults: $Path" -Path $diagPath
        return $defaults
    }

    try {
        $loaded = Get-Content -Raw -LiteralPath $Path -ErrorAction Stop |
            ConvertFrom-Json -ErrorAction Stop
    } catch {
        Write-SnipDiag -Message "Settings file is malformed; using defaults: $Path" -ErrorRecord $_ -Path $diagPath
        return $defaults
    }
    if (-not (Test-SnipSettingsDocument -Document $loaded)) {
        Write-SnipDiag -Message "Settings file is not a JSON object; using defaults: $Path" -Path $diagPath
        return $defaults
    }

    function Get-LoadedSetting {
        param([Parameter(Mandatory)] [string]$Name)
        $property = $loaded.PSObject.Properties[$Name]
        if ($null -eq $property) { return $null }
        $property.Value
    }

    # Version 1 is the only supported schema. Unknown or ill-typed versions
    # are normalized property-by-property through the same defaults below.
    $version = $defaults.Version

    $hotkey = $defaults.Hotkey
    $loadedHotkey = Get-LoadedSetting -Name 'Hotkey'
    if ($null -ne $loadedHotkey) {
        try {
            $modifiersProperty = $loadedHotkey.PSObject.Properties['Modifiers']
            $virtualKeyProperty = $loadedHotkey.PSObject.Properties['VirtualKey']
            if ($null -ne $modifiersProperty -and $null -ne $virtualKeyProperty) {
                $modifiers = [int]$modifiersProperty.Value
                $virtualKey = [int]$virtualKeyProperty.Value
                if (Test-SnipHotkeyDefinition -Modifiers $modifiers -VirtualKey $virtualKey) {
                    $hotkey = [pscustomobject][ordered]@{
                        Modifiers = $modifiers
                        VirtualKey = $virtualKey
                    }
                }
            }
        } catch {
            $hotkey = $defaults.Hotkey
        }
    }

    $saveFolderValue = Get-LoadedSetting -Name 'SaveFolder'
    $saveFolder = if ($saveFolderValue -is [string] -and
        -not [string]::IsNullOrWhiteSpace($saveFolderValue)) {
        $saveFolderValue
    } else {
        $defaults.SaveFolder
    }

    $saveFormatValue = Get-LoadedSetting -Name 'SaveFormat'
    $saveFormat = if ($saveFormatValue -is [string] -and
        $saveFormatValue -cin @('Png', 'Jpeg', 'Bmp')) {
        $saveFormatValue
    } else {
        $defaults.SaveFormat
    }

    $launchValue = Get-LoadedSetting -Name 'LaunchAtSignIn'
    $launchAtSignIn = if ($launchValue -is [bool]) { $launchValue } else { $defaults.LaunchAtSignIn }
    $widgetValue = Get-LoadedSetting -Name 'WidgetVisible'
    $widgetVisible = if ($widgetValue -is [bool]) { $widgetValue } else { $defaults.WidgetVisible }

    [pscustomobject][ordered]@{
        Version = $version
        Hotkey = $hotkey
        SaveFolder = $saveFolder
        SaveFormat = $saveFormat
        LaunchAtSignIn = $launchAtSignIn
        WidgetVisible = $widgetVisible
    }
}

function Save-SnipSettings {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object]$Settings,
        [Parameter(Mandatory)] [string]$Path
    )

    $directory = Split-Path $Path -Parent
    $candidate = $Settings | ConvertTo-Json -Depth 4 -ErrorAction Stop

    # Startup calls this unconditionally right after Read-SnipSettings, so the
    # common case is "nothing changed". Skip the write then: the temp-file+move
    # path below is still the only way the file is ever modified.
    $existing = $null
    if (Test-Path -LiteralPath $Path -PathType Leaf -ErrorAction SilentlyContinue) {
        try { $existing = Get-Content -Raw -LiteralPath $Path -ErrorAction Stop }
        catch { $existing = $null }
    }
    if (Test-SnipSettingsUnchanged -Existing $existing -Candidate $candidate) { return }

    if (-not [string]::IsNullOrWhiteSpace($directory)) {
        New-Item -ItemType Directory -Force -Path $directory -ErrorAction Stop | Out-Null
    }
    $temporaryPath = Join-Path $directory ('.{0}.{1}.tmp' -f ([IO.Path]::GetFileName($Path)), [guid]::NewGuid())
    try {
        $candidate |
            Set-Content -LiteralPath $temporaryPath -Encoding utf8NoBOM -ErrorAction Stop
        Move-Item -LiteralPath $temporaryPath -Destination $Path -Force -ErrorAction Stop
    } finally {
        if (Test-Path -LiteralPath $temporaryPath -ErrorAction Stop) {
            Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction Stop
        }
    }
}

# Embedded logo artwork, base64-encoded transparent PNGs. The 256 px master
# drives the large ICO entry and the 48 px downscale; the simplified 32 px
# variant drives the 32 / 24 / 16 px slots, where the master's fine detail
# would collapse into mush. Both are the single source of the artwork:
# Get-SnipITLogoSource decodes them and the ICO
# writer never touches the encoding.
$script:SnipLogoPng256 = @'
iVBORw0KGgoAAAANSUhEUgAAAQAAAAEACAYAAABccqhmAABPUUlEQVR42uyYu24TQRSG5+xys3FiSEOBRA8VDUpBweUBQOIJeAaECB0UiIqOmiJCVAiJCjoQ
BUKiAAkJhOQ4iSEEQUtB4uzY/LbOMuOJ95IVyLL8f9Knmd2cXW/2zJzdWUMIIYQQQgghhBBCCCGEEEIIIYQQQgghhBBCCCGEEEIIIYQQQgghhBBCCCGEEEII
mWVkmmS6/j3M++wRwX3aTuu1x0xjZWRK72E8kAWhOpHqI7AG52BTnVeb8Cg8ov05taHtvLaHYcOLX9B23ouvw1oaG6r766rb56yPGbDCQpBPyft1KMxpcP8b
/thI44Lthn8O7dfUuj921LAf/mbd2z5oAlgIqlRPxyl4Az6F72ELrsOv6hfY0f43Nd235tlRV+GaxmyIMZtGzEYQv6K/09b41LW0L4MYqP10f1ttwQ/wGbwF
zxqFRaCYoPAfg1fhMnwLP+u97mgO12FbXQ1yve7Ubc2xH6v9ltpOjxGRYawE51H9nK94/U/wNXwAr2hRSImY2vLJPw0fwy3YDxVoSqvxk/UFvGAA14qlin8T
3oE/MvI4caXcvha8BvfzAZCPeJP/JjZ+683swW3YhTueiTqyLSLDNvy7aOtvp/GyOzaR4BwV7eq1J97guMcPRoWTfxF+hH21O1RG8pj4bc7YSHxFpGouk8DC
3Kt99Q08ySJQvN67r5PF6g1MoE2VQUHYrd2b7jgRCfbnan0FFl2HuH5XB28fPoIR14ZjJ/85I+aXFsstP/8ikpnHvNzI0PAYjclwD+PCFuQ9gdua95/wDJcD
2cm/DfveUzMj4aW1ofkxxeeTctdkM85tvSXNXT4N/hJBgcfFmO9uDORMrGCCG6d1+/KVCuMltOyDxisCm/AEFBaB0Qlw0XvdS7ISLrB6ISiOrZLwCsfv6P+1
yCIA3ER4YvTJnzep/qdlf0vC+MLCBF0ReM4CAICoB+A7rwDYccZxPLA3YW2WYayIjB9AbinwEkYD+QAw58flX0SsoBUYRZGdfM6L43Gd2cXFfRe4zOLv/vlL
uubbyXrdi12/N3HLP5nyikCi7eKMrwljbR+6V/+gAGg7qfxXeAPJKwJdbV/xQ7BL/jLsueQHE0ir/9LS9d402Vio5RWBbRn9FrDPzB6ibRN2YN/8Ydf8dZsI
gjDOGAmJhoIuoqHgj0SHAfEnRogeCgqUF+EFaHkDJBpEQZOCihegAxQlvttEThMXSZUmUqSksM/Kl8l3mcnEd7lElmLJKX7a9enkXe/3zezceeO7Hxf87Xb7
0ANT7wPMs1p38/c+uDfLyV+c8XOKP5D49lZEy6qfiz9GW5ubx/T7fcV9viRsDhHMWZOAiJw2g5WCv88wgYAWuW7wcz2tCewwNn7VmBefg535sNLfEgATP1oN
fKypUqc9rzXRLGpXcU9Tze3e1ZSYBFgJVD8CfpzdxwAT/w7Y0QWRa0NxC4XA1xbi6wL/X/o76q6sTDVZt6st5qpzxtz9bzlGzAT/aqqj1oTP08t59JmkMePv
CcZ/b8//Ifi58yOwivVer8D6FlznkunRn7pjntqyAqxL/p9nt/ozMzwCA3surkwAusB5lo1SnmuWTQmgn5OUZ6Dsg4T7cr3HXSf+epbZd5AwRhgnEMZEX+cK
02oVEHaCuAskM8DYA0K3wH3wFLwEr9i+YP81eMt/Ud7wcwfMgydgLgZdk2AN/bvgMXhWjunoOOYdHc7zIbgZdJcwzsK4BAD9T+z+0Kk4WuOk2lBD048EXa1P
TKtkrfmFutf5w65ry75LSJoEYhUQEwB+/NerCgAJAAwbJABdXJ8AgAlholKopDAgY5CiDeIbZjAzWTSSJRtvKDOPztUnABGJZwMGfAewBm6MMcI7sAj6YLc8
TegYGZVHUodgG/wBn8DtME6dLg/AF7AMdmja4QWOye6BHvgGnlcc/loQkboEoBUAAqs4oX3G9TfdyZgkH6Du3CBACPqgveK9h5Zg/OADaN8oAYDvVwngfBVA
2J3ZMtDROnEiyQeoCW8CmyHKewivWbLJnCmCYTifWAFoOSv+3w1WAMIE4HbFOfBLXBDx/nAElf16YsBugA/RdFGTA/auJtSyowifihlxMYOKOjogQUQJopNR
k4n4u3GZjTASf1CZTYSAoKBuzUZwISpEiGj8I4ILwShBxJ9IHI2oiIvw3n2LwIAj4s9oTDQkmTfvnUzq9qvOV6+q+3X3TeZmIHXg4957Tp/b957u+rqqurpa
Ytf/b8gG9fcC9vwlwcy4g/EiqedQJgBSGgCVNYCk/m+hjUEARY0NbazbCn3FlENZuQ6gP6BuYKOkGRQJgDwBfCsIgAmAQABAmQDQEADYGoLt1f0FANJAY6Mz
6IauaAGmc6AOdEytASh7FtAEABX5KOMBOb+9RF6bgPs86ODPu/J8t9XIfItuA/P+iwRhveDj4H1dqM8DpIE1EbKy85AigA/1mgCZkDed+aXVd6PZWa0Ar44M
0JcM0NcwGJS/PxEAt70lAB8QFCZAOt6kQ2VbBLBVIgDD/GhcX8ZrAvgM4bcdqWgmeJJBWU0A5Th2+AAeVPkDfjpRcoY+7oRZg/w1oH7NLKh6R8HZ9+GkeUDw
jdayGkhBpr8uMb4w4fjIAAGU/TELjOwCW6Zu8mFAKPUrQ/JKUxRYDVPavscE+GYQwDQd1+pRwwfgCQDC6Rgb9pqUsw0LoQfMvXbE8FiU/AZtAoAP4JwRggtp
NsTMg0sUWo6GE7Qj0pxAQhP4vZmmO0wpt4F0UFM/6m1GReqy6V7yGsFFwQ3y3083CUBMAOOAA0lDdTdqPNqz1I5+lAcg8MAWTD1vTo77AL4TBLCfAOZeAtCN
qs95Ty6/z4BgAygr172DUJf1jj84FnG/dQLWNQBJNnGYcb84Cy9OZINgVo+LJyK/kAmq/MkJx+mSHU7t+uYm/PdcME6wjyIK0BAApgExC+Sfu9IAitoeyuA+
tLlHLuPuxfWKw7BCADRNAFEQwKoEgAbHQ/ejN94bAe+B1yDK16tThnACtglAPOQ3KqfbbiECTuPJHvAzS+U1CZDRAhifnXD8KI9OpOsXQTTfjbr875o1eC7c
ERmB/M7JFOjNmgBIoNvfEgDI1raHvBY1PaOt2cEDqM4SbKJOS0RNApgyoP19NwhglADQ+HiPBq8LrBPeiiOR4e+pqo2uA8o9pTgACIAyAWhvEdTHrPAvyxNR
EiIJLtHIUWc455GmzvjZoRN6Argre+PVYqwdTUAShVmraxbgOs4ntV1FQ8IckNke2psiPGYJIAHtnwRJtT9jAxoZ7PxSGzXNOGgOCeYeoxkardBPJzNB9JoA
QQCWAPxSysIIYEZ9a7t51Y1HDAi6Kds4D4D9K9edmpk6AHda6QT4LzpBiIwCP1CRcDvO/pX/ziRQw1y7xh0xCa/UjVEYHfCH0gZHGA9qEkqEJcLH/6tat6B2
DWGx8p8yARB+x2sY780+AN0PJIQ6EUiOrEzCvqHbASRg+kJjdC+Ru/MBIPbEzzbg3gEfAGUCoHACYhagZGfWCEA3Ahi6OILnkYk/wzHUIAGwvkC+RwcdMSr3
SycRgVGjr08sgsVAn2Cc1ARAhgAktHQU6ffKCAxbvUwAL2X8pUYAEuLqgdDsymchAJAgfBCYDnudTH/+L52DFoRnJ7+D/0t6Fgj6cRF+VQKA+u6v6TYVDSZf
T/2HNQ6YHu1YkxEN4I4gACEAGiAANIIP1BE1LDUANxrs1fXCx4H7JBK78vlaxrtJL4aiMQKA4HnhEwJw04GE+fhEAJQy7FYJACO9rwvn/HkrCPsIQOIcjstv
+A2Ew68Ilf6w9naU52+F3kWHwhQcIoCvBQEIAXQHAhmWh/0lEPtbLcRZI9prwmn/CHxGnsFNB5gAM1RwqNZtgADSdxkTQPwP90j9L2GcaxFAScgbpJB8AckZ
aQiAQAAn5Dd8PPsBzIpQ40hbK3z/cxGgziwoRQLaPnAxAoFAAG9Euq9mIBAW+CysMw6vqgFmNSe+TtTXgmMefJbFNMS4SQSySACrmgB8XyIAJfiWAO5WC47O
VghgSUBL4U8YqH9maAKYNQFI/Y+ID2CSYKg/YyrSp4AjorW2ofSbJMisgcIJ6SIL0Q9BAF0awDeCAEAAXZGAYF3M78OuAwGI7am9yc85UspypDv/0oTj7bmz
I/AGtq8Is/VJGOCaID0vK3zwP6S6blcd8E+MS+RnAfJinEQE/HxnEQRXnw6fzjMBTEDpOzQJqZDgs2bjjHea9Ox25Hy2tQD/fb7/OQLYLC4cAyQUOAhglVBg
Gg0E0gQgD79hg60biPxDAMiPZQupFygn3D+yE4zM6Mc2/Cr268xAWq2yE/D0hONONRWH+xgSB2DQV783PxhIi/WLwsrAz6iFQztNYb2MhKBIGHEIdjoQTmN5
3xEKHCbA4FoAEID1wprAoFECQFRcA7sJdgEM9S6CkcAPeH4PFTZD+T4EEASwGnn5SEISqP/xsCRjkQNTcRNJedzvMPwbygR0axYA8/rpHKuA8lhd2EQ75z/a
0/+fNgFg/t8FIwkBhAYwQADXGWZvRQKauX4XjNO0wQTzmrcRe4DxvgkHFYjwMcaOYM6o2L5zho6/1+ch/BlpRL8g/+82k6mHGD/L6xHICBG+18DbzP434H9o
4V+I3U8C2y+uF01p7m0bWoKo2X5E5M71agCLjcr0H0LB6yZALAcuEsAJxjgBIMRTN0ZfJBZGiYeWqjft7djyb4XztNyTjpFfJ5Q5r/AvOfef9Iqy/2T8TTaz
/Lok93ihy4jjn8UnoQUYEqiPZu0yDNkCLQv/H2UJ8lVGC7mW8ZA46J6o1UWAfIbg0ES4Zu+laZsgAO8pdn5/7m2ML8taib+mZ4t2Oa9BCdwWDNtO7jODiPL7
RxlznQC8ExAwSWnGNIBvBwEYAuicBQAJWI/sRpMAZhWE8i6xv1/FeKXCUcYrDI66Mjh3LL2i7MsZL2507Nq1z5PeE09AggmvNewQw5ZRo94fGK+WutzIK4L5
dym7S+k5SZ2EOjKIka6jTpzHte2Jcvx/0nJO4T8PbQ9/hPEy3y6AtOUxfc6Vxftj8n23Yhq2RQAi6AYq4UhoAKsQAPUSgB/xteqfUMrJRuW0zK9fR+pzAXU9
E6zLP4uMQOPmCfmyDzO+wjiMuqr1v5ZxtwgEVGtBtV6q/xZ5/r9inBzs9FetQUDe30sAW3aJsB+IugiAwgkIHwAeTK8TUOLyEYPdIgAbiJNZ+LjyQNNlwerP
5Yikjf6qhOz+hPFzxr2MXwruY/w6veL9bxm/o73394ij6RbGNbqOZv1I1/05qf9eVccZedW4T87fv6xfcEbuvc3kA1y1w9OzCmRK/mAnAfg8Ed4ncKAJQBEJ
WCEArJVuZAQydj/e984CaAK47krbmOFydohBTYQu1xbwV+Bz/sAQAUD4EzZNspAWARAI4M4gAB6FB3wAfmmmJ4MRAjh+Be/MQnpzDQG1YIVN7r9a3o+3Ee6l
PniBt/VfqQRA/RpA2RnoZgHq+QAiIcj+6a/dgbUA9bRdC+Rnb5kAJAQQe7XHztQDPgCYm7Ws0+EEHA8FNgTQWg1os76aNfutOACui2ACBAEEAfBxikAAzVBg
2P4umUh1FoDU9HNkBR5fDVgMxdyy6b77CGBWeGsQQBDA0tlKQxqAEfruhCAggIgEHCUAnxSyktRz0SYA1Hd9EEAQAB83N3wA6H8wNU1m4o5ZAARTbYcJoJyA
3fkAQAAACIDRJgCzM8+JIIAggA4fgM1IZfrhom8a0K+FuCsIoEIAVCOAWo52kw+gGQgUTsA4RgkATmhLADUfQGtj2O8FAbAQ6nz1DQ2gvLFj3QmIDLt+xeFO
OAGDADQB0LgPwE9HIx9AbAwySgAEAujICAT2RYqwOgFA8EE2YQIEAcAH0NQAvPnppwG7CYBiMdD+OABqEwBisbEDENi3Pg0IAvDr/98SBBAE0BkJqJ1+FU3A
7w1oM1JRaADVOIB56iEAk/13kTFOALtBAEEAhgDGIgH9NmNhAqxKADltFXUTgNmjX1CKBAwCiKMVBzCwGlAn/ijtFBz5AEYJIKv+LQ2AH7io/Bt6U4ietQC1
lFY3BAEEASAOgAXTZEGqOgHrOxDH9uCrZgXG6FzVACD8EHznAxBNoUUAlxg3BgEEAcAJWCcAHlA8AWALca0JYDm66X+RE/CgSEDqIgAIPvICzktAI3AmwBwa
QBzPgABm7QREHkoIvQlKO3gxWmgAjgDeIIIPAmivBkxICzL2hH8WcsDWTG0n4A7jzUEAQQB8nCoRAPe/TABpXwTuX7MIvPUDAD0mAEKBbw8C2MvL9l+SHHQV
J0wiANluKj1gfq1CdtPFttTlTSkeYVwTBBAEkDYkQf9zSVC5Hz29y5H0wSpkExf0P5XkhrwJ8Cmp/+rpeXiQ+vML74VFhiBm4qwFZOT98e259LrYPND+33mK
vfMJiSKO4rhP0wiNIMSEKIqgWxDUwSgoRSlKpCIo+gNdFOpmdDK0ogQ7CEGXoC7du3Qp6tAlEISCoLwEBUIXiexQtDu7M9GX7U2/t49xfrOkgTNv4IPLsjvC
m/f7zpu3v9/vy//rvdyf38ZCU5FzsAssKhHQjwERW777iCAEtc+nbUnPN7yDToiKrcAPOfhBmhMMu7X6iGI3XFbeSBHYdkx2JFSiz0i4E0uISOafF+nIpAe/
qHLnxQatVHQBOCTm50cCvVegF6XcEl0B9JkA2CHK77NJfQC1MC0T3D/Qlve6/L9r+VevwE+1N502a2D3mTQi4Bb/KETwX4Fme/a3Awcx68A7JQK/GJl/PqSB
ir6ZhTzt/Qf+7gBkOegUcBdbY4WqEmhIeVNgw4ra+feb+vo3A1W0AMp5Dh4RAhB6c6xxynz+K5Z/yRfggjKE9IqA1whSutFy59WC79mJ2HOtcp6D46IZWM0y
6Mn/flVUn48s/9IvwIgIViVRjbkn4Al6CCrkmn4/wSULfiZDkC0sxpNgGoyBAdDqPpvrHBwTs0UDkYMgOee0CHCpX4mbzsx0XPbbL0/pF+AAeKMspiLnN+f1
xwvVd9+CfTb4vYO/g404v6U4HA+5OOY6Fn3IsTkg7dBCwIMaLO3NqPPvIzjH5yUb/NlEoBWcZwusrzKglM3OexE853O0xx1fC++SCd8NZp1VNie6oyriPO7i
mescbAfD9MfT8EtWT0Yx0ewlGAHrbcJZY4cOVBfYC4bAacEZcBIcAwOgD/TyAqM2oA+yCiCxA74BvObELaWUuhXxeHYtxyLQDFoT3tsKekC/yLd+zstT4Dg4
yj6Im+MvWuX5Dw2pjKq5m5X2NrgFboI74B6XtMPx9l+mxIlJ+ZjvXGXyP9+GIODPX82ZCOjc6OaBPQmmOK+ugwlwA1wGezw5vMZK/uUzlWwRytwBxsEnwM9p
qTbZVXawHQRN1oj5O/gvyvkXGQlFc2vEiUBuYrId3AcLvlKfAPiA16OgzQb9/1HnbWBGXJAKKINAUBYEICT3+SkpAgUv/edBBKqerrZE/7R1IhaBHAz+w2rg
B0RUl0vExL0RIQQv8LrT1pesbNJuiruzoKSnD5P6q6gQYCGYKOKzmRqooyRmvhHjYkgREQA6pko0voMeF8/V2/kHJR74ZdfR9wpildwkn1mw0SrMZT5EQJ+I
CxThHbloQ5M4HVPcuQYLKALErAVzcg2GjJWOG0+vTltbsQB2rsJ4EtMJPktBrIM0iZVSib//wHpNK1OeDegLRGrzBk1Lgi+AEIAZPjcVMJa9sSDyHV4LaW1V
JVa3YX77b/bOnjWKKArDeTf4hYWNYq2kESwEC3ux8Tf4UWll4w+wshHURrFQwcoiFv4Aa1EsTBc2aGFjl7T5IJDMJGfPnrO8c7jZySQT2OFO8XKzy6Y599yH
c++dec+8Pgcff8edbmxeVkSXPfk7Fo/ndpa0nfAEiCr5LUE+G6Fq4HoPgfYn6SPMUSWQ1yGgJgyiwsUTyMrUFYhj+dbPTziWDFP3YFj8+nniyxDil2p39Ut0
riMlMGw8K/oHqoaCPJ9Kk8eCFV83f91f/7U/Wb+9hRMR2pO1kERVJxbS6DudvEhzusp6lNFDQpzwK27CUueCIxBQGJhNG7dZO6jjzReKKTqw97+l5XyMA8Zx
uLd6aqQyyk1n5hAbf+rnb30F0G7SXqKnsXajW4u4sKhPm4xuG6YQEJcghUPcJjipBc8vMyE1J+NNS1SGoi/wCVDN3UYlcSwJAjqmRNurFw6BLngBhMNQNgGJ
C78CBAGE/s7jSLcCSzKivxFoL2mviDZFeynTRln8uuCD1LRxVAUQMGIF8D4TAHDCP4l3/yGmWjnJotfFb3bYqXZXKRUdeEYgxuOhaI+hOLbyQmLhJwFQIAKg
t5w7EQBsHFABaD8AXvhs0CjJ7JRO7dU+OACytGCLh39U/rvD7ZDarYmmQoB6PO6Y7sxofBkADyaNQcAAmKPFXw8AVAGw3AOgXQBcnQYAqwAYAIWM+n0KAABy
BABMP3j/DxO5MOven9qxu989O94mLa/5HXj7vCbjgs/ljALgvgOA8qMeAHEL0D4ABm7GYvK/0QOgmrCemEFJAJSZVgCw8YLoP8dRhWofBin3rR37UBW63mhM
zXZdIYCwDQjnAUui8zaXmEUA6HawPQD4lejpIwIAh4DlIMfHf9c9cUEAoAqgDgCUqAl34AxBCgdAuhGLl//ch1G/9+tB98IDUHcesEhxxiyfAYjKBgAo4hmA
PaX6V29bmgOAf3tN9NSubN+Jnolu85aurwAiAJpXAJ8yA8ANWPwApDzwSzoADItftwIqg0DyZiC4OfOB6ytfeB0DQNkUADL+EZ1pCIABXdO+oceSo35SX8v5
XACwINrCMbcAIADk1KKZ3ZZi+Q8fAQdAOAOgPnhDG5fHlUC8HkSipwOq8X4cIdAFAERN2wKg+RaA5+ei6DvddrHzEBuzbIju+v/mUgFsHhsAwH573wJmWVWd
WaurARUwQsCAokQFFA1RCA8nMUy+UREUlUwmPsLMp45GM2AGceJoTNQ4Kr5ijEEGo0FFMOIzYjTKF3UyamQEBMfuZgK+IIgBRKApHl1169yexen1k79/1jm7
Tld3Vdetvb/v73Pv7Vt16+6z17/XXk8lgA+tMgJ4ahYAFNbvsRIAt12HBuAkwJpBp3vQ6ArPQMz7r+ucL7cXwLY/AWxgI+AA4b8UuS5M0hxtiDqXUV78CMjJ
pBPAgY4ZMwMBNFhscgQouQGBWTNbjRrAcUIACHxRAsCZv9UCpBU72mPDPajt2JkAGKO4Xu94BN3f5fcC9BgBGXokIAIY2npO78svQPiz+AzMp/a4sC11Gh8A
A+tqiwMoEQBrAA7LWjT/5SojgF9nA6CSQBAA2mHDCAh3IABbALoxb92QtacnHs37FY4HYeEuMwGcLIFAiyCAQYFA07S5rVfh10hNggazvRq/b5IJ4FGOu3A2
EgLIA4FyIyBIAAvx7FVmBDwCBKoLDXEVIAAKAvKrgwhAiEA8A8geJMLNPQOfhCDuTAQAMtzmI4BZSQPQ6kNXifALcgKg+3hDhMpbYNUQQAMCQOw/tW/uMgKq
BvD+VUYAj3FsMtRGyLMAEQcAVR/HAMQExNVBROBEkXoGrD9r7nQI405kBAQBwOI/iAAcJRsAPvcQx/f5swVY531ZrXMO0QImnwBwBOBcgGahXgCkFCsBrKKk
qn/heQSyQCAIPpBrAL3uwS4CYKPgk3EPlokAXriVEJoQADDACOhYR7/f5DPh478mEX6QJoRfQ7W1KxbsKldFGrYFJo4ADkZvNRMCQOiqC7ySAIyAME6JGrqq
koGM5vNyGAJLGkB7DFgHT4ADLsEN7XMlAM4bEM9AWmloPhb7T6ma0JrlNwIKARBSAsgDgS7u+bzHO35MnznOwEZuR2NmfKzChsZax7MncS2voXZVGzMNgGLX
WxII9R/pwCAAvH81F27AXF6oCz5zq7rwxzFgnQq47v58PEDOQHslz4CWG9Nw4UuXIVwY9/wpDhdaQ24E10XoJYAQSlHJWwH9ND5DhP8oxw0F4deoTNWoVKua
jetE9h20uO7muBo7Fy3adufyCYIG0PhCbNZHyKoL/xb27CaA/4obtIrSgd/NRicT37cvemhPWwhgXRv8g7M/PAIk/CCA1mXI9gDkDEhJsU6j4Ifxdy7DsegW
2EUMc2JTIIF2k2G0O7/Rd+i2zK+l7/Orhi5XHcJvsvP7BsYeFjFmAxR9SMFHk+jC+jgYDyzN7Cs3auzApDVJw4t5c1BI5ZpVRADPz86efEwST0AcAxyx2wOk
ASgxtD8LEkCxETNLLdrklXn5EpMA1taHqAx4T01A+j8V/lhTjhlkQJJA/objVo04ZJjs/KSFlWoxzJNh+3FYz5NIACeJu6bzRvECU/XTzKCmfU2SU1ZTWPUd
DvIEpKonCMCxziHxAOsDTg59RsEFVhOCUXCOIwWXck5syxFzFGiM8hkAX0t9pdIRu/92Ef5nkgF7lLv20mxMIPeumGXxFc+dVI3WHLuaV/K1YGqxjuIGAXyz
lKWhph2PhbYK+wJcgQWpGgDUT93dERh0JaUHiyaQGQQLO1gaKXitY38I6BKSwCnGbelBAIkGKRvKPPUF+K5jT3IBPt/wu2iuAQiyEi8iMR2cgg2bQ1/W5Rsm
lQBwkx5t7sYyiZfuAfcImPMrLKZn6AJbzVWBdUE6OCJQCIBsAUAIPeUK4P9hFGyh4cIkZFpY9MtUCMOWcF5eTx2kRpyMozAHBC9wZXir1lCdgbF2XtK5Tt2v
61rDK+avJVyxA3QRwEdWQ1TgE8LgsRk2AUBu0CwQ9e/R0+1PVmNrMM0JQGKVEEBWF4AFGuDXZOdvyaEFXIVIGuJCIo5SYdE/W+LdbA2p7JcW+gIyNgah/rwD
4yUS76DHUxRTUeHn+W7JFOTrBKAEmh0BvjjJG5tmTr0vJj+9SdI0dN7xdcdTV3m5ZqPmqj/E3GQaALwBMEYhBgAL0sFHADwGKeD1NFyYXVqFEuMnLxMJTMda
eZPjUyFYf+e4yPH3ji+F2+33I1OVx3/HvAbEBUrCL0Tr89zOq19buN0Fc9qnQTEBXLyajFmIpX6B409D/blAcFa0cT6itge/D4m+h4yqJYMUdnKgM0sQQKgw
4O8fYhRsyKL++KVTa4d/jhj83oQ5FQOrEqwaWzGvRAD0Wk9VZglBvnT17GTDd4Xp2qllKwI83NglVdYCsCABqReQ7vz8fJBR0MK/HYa1PZb4yGYoxInPVVC7
+rXUXqws/FNbdn+Qq88vEWo3CWDONKp1tRKACvL94liwn+MAx8PCkrwXE0Xt2nofEvibTAuwHlsAgNgAqKj+HJpAZijEc1i1G/8djSzoDKNo4PIxHAV2Uk30
TNty5GyFH52F1MMCwvNjEKv9mbtVNYKuI0Cj/S5BYKtB+PcK9f4zsUtcH2GWPw3cEAkX347ot6PrMSCtDwA/PJ/JsdCwYDk/AAIvR4F1ES1I3gAqJRY/g3Dh
tu5gkj6cIQ8SWn7hh+r/0TSXP66J8PPOrxoVkyqEPzcC5oFUX1gtFYJOsjBiGRv+rNdy2zjOd+xTSWCr7/8VdQl2xAXIbqXGQIoPgOq/PskhWI+jQLGwqJ5x
73YcAwJb7nkL9f9zcEn3pPMiUlV3ftRa4LlkTap9DPuLuAGVABDbcj7mZ5J3rVdDqCO3He6/UQouqGiGai0PqyRw73z+asxNEqjSWS5c1VSo/ZI6TDYCCR5C
n4FSTUHSUDZHT4NfxL1bxjnb2/Ely3b+XPjRbk2PUnqsotoL986RZrX21Vd4B7SkyVysyN22COqxPDpLnwNBGJsdX72HwatNAPPq/RHUFoB5I8HkHUzV1vV0
dUgKMWkClE6M35Odby3Q0YJ8t2UI456mzNTL+wp5GNKrSfh93hrfxWnnh9EvIHMIEk08J3x/lABePIkEYHHd33ETjB5a0tonRtEysCk5IGzT/bW1hzsIsDWc
3oaEFlnQmVcAwpsGBgFXEgno7r9eQoWh4pKPHMgqOZ21xAt9LdWluJrO/ClZqfCj0WoSQwFbipIo5qmv8nIDQEPiPIpJzGI7TdNY6doJTtxwcFjmdY69agPH
WCwyv4AeBVCCDTYBnOtlceP1FkoIvMgRJIRIQRf+hbYgf+5SLHYu5GGepyBzlObyo06Fk1rjZIlmqw4hzLiCBMQACO0oPf+z8MdR5GdRXXhqUqsCfQkLgIUb
TOsqkqK9CdK9FZhDQlDVArb6/p9W1ZbO45qrnhwBYMTSmgF4TQiAjgYlo6DFFYs+NJbHYo3sYOF/SghYmkadkSSE379X6/KUXV+DqnAF2FBaOv/PRcTrVzEX
k6j+7zkV7Gtc096MravtovRJb6+OxgESwJkMmJVjwNrqEZiyKI7x41hgJaNgwR4AoZdQYfy/AD8/IHMQ5cXvv4NsOWspDf2u9MyfCz8fk9Rboju8/h/nAIiR
tGgAfO0krmWw2cMdt5uUBFtgZyD4YpukPfh7qwaQNg+Zp4i2LH1V4wPg84ewi0cgrokAkDaQqbx9zUehxX0AC38HRJm+IAJ7xlbO5cdahPBTgNQ6VvU1w1LB
7dhRar0rDZiPtU+AzExud+ACASCbqrMzEGwB1B68EkC6672+76yLnUhDhdn3DyJg1xY/d/DuqEVE0u7DCvJ/v3A7kYDRWngV1ptm9FmP8GMumOR0HvyaG/6A
IIBC/H/DnhF4RVZTe/DhBAD3CbUHrwSQCsAaxz/0lbDSIqIuvKrKAt3hw3CFsT2g0H1YMB/Y6Dh4kTug0c++iWoCzHcUAuFKykF460CEuauPXpd5INyHBEX1
T0OATwEBTnRvwKwqsBAAIyMAYK4SwIJI9wbaacaEUgmxrLdgZifQjEI1gJXsAXwvv+HYddBOmOeIvFuTejo6KUH4YewbO1SVVzII0GsABVIlsf9ptmQ8/qlj
X5BYJYAeAnDoonl/JYBee8AzEmEoGQXz3Z9VfjyWwCD8HzwFOEuLIPSVxHr3NuyEa3D1L30Ojj49wt8Cwu/fubX0u9A28l0lUSq1g1DEpEO0nx7h5/j/d+Ke
TfpudEeBAIpHAKOzY+QNvK8SQNEe8NqIvpxlI5hWtoE3RsJdu4Secwh49+eGIyBxLS9eajz6vAH3dJoKpHwWwl+K63fSg/C3Lj7/WyH8HN/fiXuPQ5Iunan+
lts+QE43Ox6C48ukdwe+c7toACCAqUoAA6zhnzAzJAyVjIJYzFjciTFQCQDEoPEDxXZjADfLnHEcSuunJPwPnpJisxk60nnZgKmuPf2OaujDFVZ/9oCU0qTn
xPU3Penn0UfCF2vSHHQQAVA3FategCGGsQf5g6tN8wXyIKFm6yAh9X9z3Lsi6ThUDhICWC3+P45d5WyfaTcHOK4o7Pww9qmWg0pHuuP3pfhyDwWNhCwddzQx
6mrppjTxBHB37EJN0hqMBL/kBXBUN+C22AOOCi1sPqAkUM4c5KsKhHgCaIfE63nSUPdR4GwSdkuE/yAz+6ce4R9zAJkIP4Qeoc4gLGg7RV//erL4YwMrGTzF
9Xcc359VogHkcQCDCAD+Y7N6BBhOAs8PLWwuPZua4eya5r6r3x/P81JiQK4i40hniYGMCP40CL1cj3FclzWaASSuH70ms+i+HEJ20l6dM/0y4S+5/d7K92XV
EECk8ioBtFbUgW7AWewSlQAGGwXf2dvfLs8cpDwBBMaIlVxUfyDrNMSVhacTYZFOQ7+G/pJx/TWjNl19aj80TJAP1H452jBRaVYkuzb5zK9ZkKWdn0ntIsca
uDtXCwE8KtMAwM4+wSUCgMqoBHBWJYBtKpT5ta7YeEui4yAAPbsjhRA71JdOhsSSPYBV5dBWvo+a/UEGt3T35W/Bwo+jBwf4SG5Dl6uPiEyOQURkReGXnf9H
jn1hm1lt/ezu7msPXjgCwKWiBPAXlQC22S37E0kaKjUYkTLh0kMgLyve5TvXICEIb1eizLnRoPM2iwi/QndeeJf8c9ugJJCQBu7kZdJVw8H7hwm/Jj7dTPH+
06ttwR0ShTzGiyEAv6ob8D2VAAaPaep4O7ItmO8hAbYH0C6v/QZV9c9rCVwpSUN9QsTFMnBNe/TlzTqw80Og2UAJgeY6fkoCSnLQXuDnl3WZl0an7kP/ZnWt
VY0EtKkZG6YBgGlZA2iBbECfybdVAliUPeAPt7Ki2wKDhAppwdASQBaJe3BQ0hDyR7B2rCD85MbE5+ExEZN4LtSzQXAS4aNLKvzWvfPf6jh2taatG9X9/x4x
OHcEbqOycHNQD0BdKyAAUQ1PrfUAFk0Cn4n7MltKGnIhgEVfhD8VMn496TfQ/p40SMgS1V7bc7E7OenRx9WPiXjyzD1AiQ3aCjL78Hdqb0QFxTPcROXs1652
lfOTlAKqbb/bM5ugrRTEximHulQOr9WBF11EZC/H/3PkZ2s1CkKt1mIhubDBbcYhw3hPobJwGRTaywlN6sOnz9OyZyCAvM4BSqex8Gs4s4Iq/FzjOKJuUP9K
AM+G9VaFn56Ps/ht2QXArl9xWO0UtF3uzeMddyB9dqGZgyrsaiRULwDA7+Hfo9peourrYw3t1VZmWt+AhJ+ISYKZOI/BIcZKw+f3hfh+x/GL9XhKR4Eo4/2N
aMG0iYV8OgQd4KrA0qZpnib5uDrB2/UocIpE1WHetZKQCpy6A/FYk4Xy5KEgAW0/DhIoxCp0CT9Z8tPYBPVM4P0s/O1VPRV6TLIAhad/3bFPXZu5MfDRjp/E
mXOTwahT6A1AO/8osgDfWFX/HUIC5wkJAFnSEIQky43XPoOq+tMO3Nl+nAW+q+UZuSihyjNUC6FIvizmvxzdpzETWt7si449q/D3k8AvOxDDDYv+vTCHPN8E
i2pM8h/XRqE7LGlod8dlGmJrWOgm9gAQQN5ROO82JFmDQGe7MbX/gIhsK6MfdnsigSw6kZ4neQ1EQn2lvAA9kn7YsUvdmDoWV2AXSuE8K0pDb14gvuV4ep3g
HW4PODT81vMLLCIC1x+QJdgoCSRuuBbZuTurpa9uPw1UkuQkfHYa4cdpy6UAH2ioehx9F9Z6XZvD+vnv7fj3jjc7zg+X1IXRQ+Ci6Nz6RxECalW1WrKjwItS
12BuD4BREMLGu3BWYCOtH4Crv1+LiCTttNO/gcN8cwLaILaI+LwswAdXhuYqhEb6tqqR0hAGRBLHgWFpPiJwpOOYeO3RjoNj5zm8fZ6waBX+JSeBs5E5KAJQ
qiycgWMAOCpPdmaHJg3ZfdXwMAI2HKMA4tC/wV8X9V8Sfxw4duD3dQX4GIVOx87/SqzLKvwioKGufyTO+xvFvYTzPK78eBQ/8z7Hk6vwL9uRbVfHPyIMl4Sg
EB/AkYCaFxBIogKpDBkiQTvtAXAby9+gPQ7YvafuSWgLhQCfVPixRv9TFf5c+J+IktSC1NKPs6YFQBCELzgOqiSwPDkcFuTt12ZYfACOAyKMuAbgcvOfbQEb
AHWKyuMDyolLqoEg3p99/MUAHwg/VP6Yj6fXAJ9c+F9CiTpz5kBwSUAafaaYj173s8S4N9Y+gMt3T9U1KMLRFR8QoPLiAGUFQtV3QeQo0PY5tICs8zADr2u3
I939IfzQVtTSb+WGptfU0N7u3eL3aKefS3f8DOX3zJLadXL1AiwLCZxtkoOP3dIK8QEETRjCDpwZ3PD7sKu3gm1mmT2gsZ7Cpq59tFV/iz7+svBf7nhEFf58
gTwJu7zklxdhBQIQQpkNQ6FVTWBJ7QG7RaHOzbbAIiKw/muaMM74UO3Vog+rPwsmSEDtAZoZqPYA/7wGcKHnaMOhwv+/HHtXDTRfILty8AhujEBDfAF9jvf3
aQIXVi1gWTS8xzru4OOcIrEHsA+e04BZmGHUGwuYDHAcKFbdTf6GtvHHAOHX4p3nO+5fhb979z8x6UGXJfsUIJ1bhN0lF+CwSgLLcq9fzPdaYY6kiIgWFMXu
T2d6rJuiQGtRUbUFZN2P+ajRSx62BSz873BM1bXWvyg+DnVJbqSm+yrGgYYhN0cBLeCN9Sy2bPEB7+2rww9rOp3FQQLaMlsEMQd+H1X2ZXsAKgsDIAK2B0Db
yIRfjzLzDvj4/7AG+JQLfezuuIa7/uImIOcfbZj8xjVR7AOA6wf/116hpjHDm5zJbEsq8FS9MctiD7if4zs9mkAeH7Bu66y/shqeC7P/HrUH6DrRnwNJqMbQ
CEZEbC+sPv6FZ/fNgj1FdcPO3/ZgQ1klAFVlcEYDChVjkRS0wa+7VhJYNq3viGgyQvUEgVR156i7xgmg0aMh7+AMvIc9DFcmRUU7yUO7SgG5fek2xwlVu1w4
ARwuVXr07NZg95eGDBwdhs6sDZUC18AMbav0fcfulQCWlQROSbSAYv2A0PJazRAhvaw5KqImBLQJhPCW+vApCaQQ4b/K8YQq/MMI4Fccm8mKq2mjagzSMk1I
yAARMAFkrD0f/ugfVALYKewBF5qZkICc3xPfvGb7pbt/oV2ZX9WeAGEvoUk69XzN8ZAq/MMJ4Cjk9SuUALSQJIQfVweYHUkgXQ0k0WBhz0oAy3f/A/s5rgU5
MwFobz7s4JTog/gBTb7RXoWacISNpNxkRJGf+T/quF91820bARxpBQJAvrbfuLx9lKSCspFIgSysWHQPrASw7Pf/4V0EoG26xB4AweX1ouCafyAPhBA3VwIF
e4DlBICj5P+obr7FLYAjRANQ9taCDZyUgS6s3ECylwBw46xqADtL9aBLHfkRAHEB7dUatQdwqW2c4xUu1Bzbz41JGwDaZNqaO+82NIrnp1VL/3YmAOvWACRB
RLHBIQTAVlyqwhI2h2oDWJ5hdEY+PxN+wCS4C6q+5AtgbSAhCMCuD+0RBmTRAKiCLxURmY61U1D9XxvfY5d6WxdxBCjaANgI2CX8G3oIIHcD/tCve1QCWDbj
35v7iodOO+LanGprQACNxgegWSgEnYG+fr4mpIYfl/UKQpAQY5BNV7YpHQFOrIa/pSMA3EBNCQWKBEA37ppqA1g24f8vmfBrA5dpx5f3268ZOwEcO7WltPt0
btVHARDtEI0AIq7kC3BTT0QZNv6eNuYkjgKduSXUX/AmxyHVBrAIN2DJCIgbjWoxOPer+q8EwOo/s3d83j87fq4SwJIL/3OQmp1Z/Y3O/RD+kVkzs4UE2vco
CSA9F9Z9nOkh2IC2IOcGpP6zbSSp/56GSQc9J6YSSBOPB9aQ30XYAEJIS/7brP0yoEZArQSr1tvrKgFsf8OeQs78xzrutrxaMHb9xkj4N02Zw9rH/hqEHyq6
Wvgh2FKxdx0XFuXa/tAO2kAzF/6WaObi82ZyEpA1Fc08bOoCEB2vp7q+hgcClY2AG6QqLF5TN2ASHCIE8KB6gxZ1/9YO8Hs/xnET2WFU+CFkKvzA2F8b+/9t
CRJLCniEsQ/qvFb41T7+iCtB/kj7mU0IP5FO05JOvztwUzSbOZ2MghZQgpzGvIEgKwEUjgBSokmEv+gFqASwvYU+n68HRi+7wx1HxPWwqOZ8mKF5KFn8deef
CoMfBHCOMHICAAmcaq3ggwTYKAhjHgeNaRcf7PwwHLdC3tzzGUaIY0eQABsmu7TKURQ6+beLKH9v1QhYIADpxCKGQCEAkxTP2H1qINDggZ0LA0lc/9nxIccl
jh877qCCrJjr2x13I9tzocI/guA7WDj9/6CaI1w8q+qbn/3JLhDvE+GPzwuMHAnplFyD/xLp7V92fCPm5rKojvx5x/sdr3P8luMQ9R5AM1i1GoAVAoFYhVOG
dxQDgdgLUAOBBgv+gY5XRtz7nVKKHdAe/Hh9lAu/P1bhNyIAEc5NdD6HBtDhGWACwK7PNf2aGVL5RxZCH6DPG885/PmYjZBMAKYGZkV3+fq7HN91fNDxLMce
SgT1CKAEkKn/5NftDARiAqi5AEP7Mxzu+CvHrSLoswGt2gzMA32+/mznZ4wYYhQEiZhZtl5Y9W9dfDjvQ8Ah+IwREM/vIYDUKCiQilPAiDCHOYvHYyGGHzre
7jhY7oNN/BHAFhgJCMt/bu2tcQDbMUlnKs70H4C7K4DFC6EeDBH+cSL8rI7rEcDR7sjtzxoIICntzTECLvytm89JQ7QKOmbQ6408FqOgAzv/ogDbwazFESJw
Z3RVOlDlZRJ3mKOCAQcQgIKOAJQOLIKfGQH3ZqvsoqEW3m0bht+zxJ+tu/5LHTfDRQuhN1Z7txEi/GMY/AgslONA03SdyaWUl3gGWvXfH2fnfQUEfhzg9zEJ
kBawCNhUQ7UMYEeYtdAMYv5fSfdzeiIJYNgRALs/BwOFcSezAdjWC4TqtV3v2GVpz9Blwd/O82vbEKjzSMeFsuMXd3u48VLI/+PMD+HfJDs/0JAKjl0/E34F
ewYQHTjjP8Pnfd3tGaP4LHkNngH5GwbOQ/f8qWYwS/fgK45H4b5O3BFgUBwAAjvYC0BxAAUbAGOT49OOcx0XOD4R1tsLAh8D4vlfO85znB+PL2jf75h2xPvO
d5zheF6ivllB+DH2cDzN8ceOv3ScQzg3PvujjvMDH3GcE+99i+N3HA/lzx6QnHOiP7uhIPi4T/miNoc8x5yrtX8uhJ/UcDIAkiU+kAp/mQQg/CARFmh/nBNA
49CjAl6fYy2EiU1QJEuZTwJrBJviftzg+E2QwESVBIsvODAScKgNQJFbaYGpxWNj7KQnFCLCjG7q6f7kB1awIDM63ntLnCH3LZCA0f+dxrs+C7tptF6Wr+9w
A1kLFwwAr40dSOzBLkxnfYcKoZz7x/H7CsKfrp9jY0cPiz6IRkiAhJ2OHXNCCiAAf94SCzwDmAM/evAc6DwIUYAY0w2KyWCW7vUfsYY3UQQQKGoA8OXi8Qaq
D1AiAD4WwDLLVtoezAKZdVchQvnBjrBjoyCazxkEGGdBR/bZDJP/N/ps21L38PEZCUik2lupKjO763LBj8ftQo8z8QxFzyVwYWkRrrcQfj3zB6AZiPCT/aAf
1oI0AWN7AwQYn8fnfjwPAhCbAF7noKSZ0AR8DhrMw7gDMwF/H0hhrHNqPXEGtgWb/X1vwLFtctyAWtk1LwnGYZ0gAoR7KgEk6n8Z2eLPVGBFwR20OQJB9sBx
QFpoXxTCf7djVDa05f9nQISnkrHz4fg8DUulnPzZgrsOj7HgcaZuwYKrmKP3QeCbFuLvF1LIjG64l0OQGB2FdCDkmVYAwacrkUATRMDzMOqaB3kvQpv975I5
7tQE5mk9nQoSmJRsQBUujQQEAcATwLEAagTkqsCLEn6FbQNxWAhjCBvUN9y4V0H4IcBiJcZ17FcG/38LJQIigc9B6MXY+MH4/01WcNdB8HmHUyHn3VwJYcSP
hQB0N8bvLrvdtA1Xfu8sdzvmBkBLAKEnNCABQIiMvvuY5gZEwsQITYKJoCHvRqMkYGYggRdhPa38ZKAyAYgNIMMGrfSaEEB5Fxc1cgDS36t149EwwiIX4Xpe
wICZDdU6cLThtmicsvobjinqhXBG+7o5SXRrEzhDtzsVdrhU6E2e47XSjq+wFiT8cJXlBIUr2UKKJEDJRrT7w0AoxECCG89DiAO5sbBhoc+8C0oSIAL/2yjY
KNcujQKv6L5Or/RcgGZBuQCy8yduQBAAhB+aANCgTjxA/98ExtsC7UgLSB25a8ge8EwtiW0OamShGDPk9ZwY7F6/8p/Smf9lvPOb+unjih0z3fE1gEZf0x1V
Q3x1xySQ8Bej7sig+weODYaw46S2v/8eQEiAkQQIWeIhIAi5OcRzwL+XjxpECnB14m9im4dxSbu4kq3ne7GeVlxmIRjraMQB2ILdgJoDENd4jNLg/nO5BgCU
d/Hh6Lfoqur2RrgkpbFp2w3p5Bt3yTAOZK+1c4YjgnwmWqH9OwlTbRgsdLHrj9Vdpzt4bsyD0JM7T4RL3gdyKRXjYFUYsfcvje/2BMdNMGim9gC6zkgUYrKT
KzHwTk5nfocpoREB6HusBbwKIBEQQer1sNzONBff/z2QqRVNAIISAbAdQCq+tIAmoGgEfe8ZDwVIB1ACiOd/G9/9LDLA8c5Pwl3EmBCaQPvZegT439G44lqk
5RaEn3b9RLhhTddjgGoJJuSQQzUAqQCUW8VDKF4ec7kbraefwcvTRwI+VwkJ5FpMflRhwSZIHQMAryO5iD0LHH0oJFBKQPLv2NoEjoFcTX4kIJAnBmnaZwZu
NNr3nqzQJJC+njeZ4JuFpI92nLkIAhgniLLW7TFHP/MSx+cthN9SS78Kf56cw2dhNoDBKyBgYYBA8YKHELEwwXWI3Q/XhsNm47v8DufUo/KQuVGVzsnjzLMB
+8YM/Z1NuvPLDq+Q78dWfgFlGIr9AM+DFPCZhVRk1gIuwtF60uoBlAOB1klq8Ia4OtD9ZXsCTUoV+PvQbw4JKqK2bvbr7VGS/M9LBCDqviAlADIiiuGIcvKZ
ACw7G6sKb+SflwId5OcG4BPnElscAKRWdVW9uRhHSgC0u1/n+HmHSVTj8ymmQusQKAlgx4XWkrsnVUNQoafvHr7+MeDPW0JrXYHqjjQlQaA3AhLzwHNxHMhw
EgkAbkBCWhiUmoaul+YhUk14HT2m19OqsXgu/4fyUwCiEdudWAiAmpLcGcE/JQIYA/y8zx6gBMDIhN/B1nFJzlEXHe10FAhDgS1p/DsFDEFQSC0OAlDkanAj
nhJ4Vt4gCx8kcKpjc5a9mJEAeTlE+IUEJL4h5mCskX5w2UrwFNypY/k8yU+gz5GoQ5kHNgj+Pdy9k1oSTNR/3fmDCPCcBD07OuQFRoH8Z1TolUjQnsyFmAkA
Agmj1YzjAY539xDAuAdNB9qf5QjIQWm5DvaPJ+f7saMRv3X5c2wLIABENC0S/zsEAwk47fcyMQrGfKI09y/AvSok8Iq0FBlgNAfxvUBMPA8MWOsdEPxx1s2I
vA74DA2oavT4ASjZ4LN68g7mA0eBDCeJAHAEUGHMvAC4yuuURQiBR3VY2f2T34Wf488G6HevQ5cZJQBNRb4jCOAVTAAWwoJGmEMIALt/20PPuj0bavQzMoaF
gIsQyq6PhSiLmYN1FNMB/rtODUEDEcCqzp+dWMSbnt3vFSz48vgNUpUodQ9iHhoJ9gny43Rk7Mg6B2MTDYthSgahHSU2F1zp+JV7RzRfwF9/F777RNYEzHfn
DaQBlMDaAxpGiGtRPoOOE+nvwOc7uMdciQAe5Pjl8PHO646J75/6/nMU3JtCCHkVXlVFWe3Hrl+IXS9qHGqAg6sx9QiAkCBwsvjZs3KZJsiITeBdSgI9R6Bx
eDkkaEeEn8iNhDwP01Yy6PG6zCX3QeMjTDQO6nh1NXUqtglwA0ooMO++Ipw4AsAVmAQKqaqvwg6B5seAaAWp1tBJANKTYGOk7JrfoW/FjZvj87kQR0nI8DNJ
Om5OAlh8x0qOvLjwODSXzqALE34LdCYWWZBACJ26HFkLKeXgQ/3lzUXq9L8AHpDUBkDRfRS+y38DzvvQ7uTvyN108lyOCpbGXVC4tGhjpAWIJiHr68mQsZVA
AE9cQCSgFnrsUvmxCyfn+g0ksL1Gv9TLAO1Ajx8gCX5NCYAiuGAEvM2vD4vvf7x1JeNYC8QUaA4AgPelBr80SKknLHZkEuqrwtef9zAvte9GSUAOvs/Wwsfx
9CYg4WM1W9Vfx5tJ6FXT/DuxBeRaEFvjhQTS2IR8DubMjL5/ZG7GXChBSHASayEgJa1I1KWBYR7+HPOwEgjgGCUAKzUHRUsnMvw56LVAahsAWNWHoAdAECAS
0i4y9b+FZCYKAShD3+bY34HxFgsXnQgO0AT0uRrDIICzPI8K9YE3WVhvvvNqx15oKpylphg75jIS6jNCArr4WfVWF6ccA4CpcBPeSCnPDQCjK6Upi5tvQEoy
jhdaATiQEZAl94QqILWQRCrVQrIj5iUrITQYzHwoFkgwJCYl6//Gws/CTK85mAggoFJKrEVp51cBJ6TP1+VGQIcSwM8cDxYifB2yvAhNCUbAz1GSz12F9Njs
3BmCIO24hMwII1rwtzoudpwXmYbfREYiaUBZMQze/eT831kXQNX/cXzfg5JybE/OYiDSZiRKgnT2NjMmnq6u041tcce9ynF8NAp5blRVnslKpFtAbBEQfhyN
gFJwELxMD9/ZA4Msrrs7fsQ3KCnrhGg7FWRAVXN+DqgLD4/5uSJz/enPIziohWsqrcaCpCM11MRucCXqEcpOdXhU4b3aMaPqPMAVjWBQiuudkRzy3lh0t6sX
wMjynYX7NgGo/qVwXNJoXoNFJ+NxjrNFRW5MSABFO0LV578nN4J1N+r87STl+tVa6cgAVf/FBoHX1PoOcpfP/q7jSY5sYLP7vGgCalRt55yLl9D9kWNAWiMB
9+RpmIeVoAVc6BjrpIAEoAWgqYNDwnGLkJ8rYsjPNgHkHrS7v+GMnlusP6vsLI/v73hkuEiPZMRrRzmODhzlODIeP5p6HZyULbRpuJ80dj/f9bAoW/SENR++
gFZXz0MCEtTwbOHPSBQiA+Tg85u5wmZDC3kHzr+0+C+QuWDjm6j/dOXdP1f9Qeo4fuwr5KMVm3GfP0OagFQySmwBSsy4N7mHYVbdoiuhZfTvtjuj2ZzuDlrq
2bWBnQ0NA+o+Cz9QvjlQWxdfiViDjABVe0ngsjOv7v66i98cOzw1xEz/nl14J9YsxLwluIQhlzMFERP/NxBCul5h8rniBRHvQzEhBwCRXU9G3bUlu1ek734f
v4PnNjuWNKIJwSBJBJCtsTNXAgFYXPfxBzeBUXsqBO+MaAi9YbiBjY4DFlKscyiEQC4cYvVWt5dfU4u37P4vhPAP6HXwf5UErOvvAqwYFMR/07fFALaX43rt
TdjXjxDYRPOgabnSZ/LkAcKG9/w3uj/4ncnflRPhTB8RmgkRroyswNfIjjUWoOjGUgO96PvQxDVTlbU815t24I0xIpYrMkEzFrSI/utIx01VXoPKa7A0i6pf
XvinlzST3DCZEwDI1iLM2tD1OUbYJW4tEoAk40gPwgaNZtXzEIS2doDVHe87FN4a0qhYM9HQaI3TUALQ9O+vr4RgIN7tdos/GoujWKTD4lqEsQHMut+Tk86A
zyyWA7uCC4PuKAIIAbiOF71YvxGDThl5afcbXvT6XV41UMUEURyLv6tAAOKSK2oA7GF5iAPjlxyzEjvQp3HoPKBKkxIAbA5vl3kYbvzOjya4RxKkVTgKETFx
EdiVEhb8UMcPUa7KMZ/VxtsRsKHv64+Eg+uPq/P+hF1UO/hIdYDjFnF9ZQQglW+K7a/Y6HUCBHvgPT5Edr6MACQbbxAB3IUuOhJoNt9x5KCMPKA4D7zTvmQo
AdB8fAcEYEoAGo49nACuYk/TiskODCG5VJpUwHIsUWW0swkGCf4iQZ+vwTgNuYd+Cd9zCebwEeECLBGAxJ2XFz59p6MHfh+877ER9lwkgGYBBMAGOfIkPWaH
E4Dda3Q8eSARGnl6vjdlvcZJnPsnngB0kdw/zsobJaoKAgaMejCfweia/t9w6GduJmyKem0PXIqgDO7qqwTgyAlg4MKn7/hEfObAI8AJcVbHou81fm3qI4D8
mDgb7lCMX2GyARIC6AoAQipzY/lZ+/c56WiADeBA/2fGzOgepd4JAsi6SACINVm70ghAF9RBUb76UqrzlrfDKrXP0vftONzquCz80Yfx91rCuTsg/o4SAYj/
v5sAuMYgSnENWfialWeUAl22yifJMEIAHGYNLws0Dhw5St4QzsVXI6CZqbENtpBzQXAD5+E/qpeGPQ08DxqhqEbaXAPwJLMVPCyZ0IcEmx/neIbjRMfTI9zy
aYET4vVntldHvBc4Id53PD1+ajx/pvzcsxzPjuuJ9PPHB/A38O98Ehaf7nxL7FZ9sOPGAQSgu2yfn3ku2lP9NRb0gF1vX8cN7EM3IhiNA9BSWY26v/IIuOsi
GApjP8fNOhcaDj2XFSlN3G0mJcltyzzvQ27Y4roOXCL5A42mJqfGUKNAIHhmctvEF2juV+iAm2lljullmHwjv/yGqUTVNt358uQX5N/zosTZF0efu4KQ8XkL
uYfn6a5nJFjHculwrY6TEVMSkee4TMKr93Bc26ratpW7bSwah2YA5oFAubCdWQiGwjyALM/gFHBAIgFBRESESUZgt5fmLCLoFT+M+9nt5LDAcgdXfQnChrDk
VNXWHIC+hJPc1bQvh95yQJIsvrcmockDk3LyPoGimXycNa/At8wJwDHK/O0NCoCoNkQVkFA6rKc2/ymi5mM+cJ3SACCQcfc8qCG03CadCODl9/4tdayqgcX2
Pgm4yYxMWb1/FjbpCpzufhsKCTAPznZ+0QD0WEI7cjEKEPUBsPBfl+QCfITJkNVm7LZyDOBdFxWAMBdZIRIQ4rsi8jAbBzs+RsI/n86D2iVkHrQoiSVZiVoU
pIrE6hpg/JcxAZRiAVjtpuaVSSXalATm/P8/EPaSx4Xh7YQwhF6vwl+0/uu5V+LfC96JpyTZgKeaWUKGSVEUoH/HbRQkeNdE9uPvOZ4TeR+fdNxuXKF4wO7P
9wQaSbr75+nmVkVidQ3YHQ6jBT+/kHwAoOmoRGsdC5+9M6gIlBXBSBc9ZQGOtCJuf3DSOKDCtwdHmKJlmBhD9fMTe4hDuvt0pUabmRwHxPtUmAeN/tNdH1dk
CKr635dtWsVhdQ01BK7nUNNSHLxD+/NjwWVWcA3CmZP01pGUOUsXvfToUw0Ej5GUk/r/yc13nqi9Rm3DrgZBaTUeOX5oNyB8PkqSqT1AMR/HkbkAHovKL/OQ
uyS1QjB1S5IcDek9Wc//1Q5wz/ifltgBLCABQVk23Bi7b0YCCtOyZYrCoqddf4jxjzWA5/L3l8fnJHMxTrwB2qZM7SIovY7vUcLweWAUjH/kRm3dklX9r4MX
/bEcBTcg+45VYAgFSECIoACjz5RFL75uqUaMx7z75+p/CMIPRP3XuXhql99dyZD/joZafxEJUFGSYURg8jP+e2ge5Lsn5KMVme2+yUl/VY1/dXCfvMsRI68L
EYuJF6ADKcJ+5fLYtAiFSIQMVMtQIeFMtzGr3EpA+Zm33B4sm4t4/WKcxdXvHmQoFXnTdFzuXtxonX/AeuYAQCcimQeqg4CSYHkAlMz1fMQ5HFUJoA4+/700
C75JqgNvEXhqWQ00miMfR4LpZJe3DkKQLjgw7qWGPzVCyq6XlT6/3XFgZvgSYXiRzkVfcxAWfC3GAZchWoNND1D7s3lQ8sN9SOwwfA81PPuL1fhXh+58u4cB
TNVfkEAjZblbzEld+oZCY7kTrjYFnSJoY1BoEVjsCggdEU1qeTeHxOP/GQl6aS6u0qNATz0+FUzNzEvnwqHNUTEPNH9S+FQ+A6XBhQQzLYt7MRxdd/86sp3v
JMu0gLw2P7QBIgCyhsuRAALNbcEBf67vk+AWUq1px2scmfCr4Y/q8e1Dbr/SXLygyyWnGlET6rf0KwS0YCmTgQK7PfVbzBuiAir82pMBj7kZSBX+OvoW/ieY
BKyFNK1UFRi2gLRrT7oTKqTqcEAWO44cWPQF4deF/zx8zwGJOF8FCYhHIetbSCSgAVMBTdmV+WhEc9DHI4EcfxZSlv2fotDommr5r6MrE++AyBBsRP3tIgHs
yA6yDeiil2IiGUaJX53O/yXhZ6jwf3gRVYlmkNxkZjwXOQlASxEyyAkAwP8z1OgJYE4k20/mQeINEF/wpLr717EQLeA3HRqOqnXptX03EQCQd7Btst0tDzLC
Y6j8UHf7hF+bcFyJXS9QHGoQNNQlkLlQElBCLAh/ri3k84XX1cCqZKSl6JgE31KFv44hXoHX91Vfns4XPxNBE0hU4WSHZwEQ6/Yc7fqnOnTHY8CIGdefOg5d
hMV7bUjMn2hwkM4Fruyyo0hFEX6ZDzUgdvcewK7Prj4WegWE/3M41lTVv44hu9+5KFkmi764+BtZ8OlO2G85Z0KhXZ988gHLm3DMSqbbYufi/TwXljXtFEIk
o1+m+uuRp4Uefxr1IGiiU/c8zEWewTej8IlV4a9jocOoU8+nrOM4YNKzj4kA/muGCr+CBYZ2fAh+uusbXR0j+ltP2h5x7uI1+Ci0IgPRYD6UmKwlAg7iaQgc
N6DnegY8JiT4kuWYzwWOP//o2Kv6/OvY5viAIIEzqVSWxgiku/J07ITw7cPNRTvaGMAOyYs9gmbSI4fCHJTnf4fjWRD+7UyIa+9JZzaaC7hJzZikynMBQPA3
iYuU5kFckOrf1zRfhPraP/jjvavw17FoEkCkIKmVs0oCXbugBvtgV2TgdV7cIkzxnCCLnhqQPhHCvwPn4g+ov/+cNEXNiYC1pOhfie/tGANpoFQg6YXJBDyi
UuznOHatwl/HogdyBShR5p/JQzBKSYBzCOKxvEeRL3h5nwJ57bEjf97xUAj/EhShfZrjWkqjnu/RTiRMuQDNCyhnVSLB527HaY6pKvx17CjvwP5RuWazEgHD
5DELQQ68r9y0BX0Z4vPvdLyGjXZLPBcfT+fC8PcXSEEg80bXvJ6AmaGoyLf9eoxjqlr769gRQ4XrPzjWF4iAMR6AVKuAIZI+82+pp8KawHLMxXPQvotqClI9
v+Hf37p3/BGOPIGbop36btXPX8dSDLaKP8BxOvo0mgMReAa1WFT5EixvMT4npbMucfyWCONyz8WujheDCIzIIDAaRABmjbaQsyA/amzyF46HVZW/juXWBn7O
8buObzoaqXEHAQYhANjVtHXanO70ZN3/VBQRNd71d7K52C20oy847pTv0Mh8oJflSL7/LL1ns+C7EaT1CMdUVfnr2Nk6Mx3teJvj29TxuAjLX7/ZcVFoGQep
0K2AuTjY8bKwmfyIDJZDsDH8+W+NWP61VfDrWAlEsCbCcH/bcYaZfTZ6IV7puDF29Dvjeot5LYJY6OdGzf5nUP9+7R5kK2AuVDPZ03FkHBPeGUFFXw6ivDzm
5uLwZpwdpHeC48DMCFnV/TpWYps2qMj7hgr7qLjuH52es2EreMGjzVc5Bbk81tYdv46VaCycFgEu7p4TutgNhMDfrzBn03Wnr2PShgXWADVRpe7qddRRRx11
1FFHHXXUUUcdddRRRx111FFHHXXUUUcdddRRRx111FFHHXXUUUcdddRRRx111FFHHXXUUUcdddRRRx111FFHHXXUUUcdddRRRx111FFHHXXUUUcdddRRx3Yd
/x9u+4KtBbU8WwAAAABJRU5ErkJggg==
'@

$script:SnipLogoPng32 = @'
iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAYAAABzenr0AAAHu0lEQVR42qVXa1BV1xXe+9yHwDVXnreUh4oICbY4ghalKB06E4pEkJcSQNGIrVCwj6SdTvuj
k/RBx9rEyaTpjFLTpmOniU1KoiWmsbE1DQgmSMmkgzatrxQMaLiogYR7z9mr37o5Z3I9UZjRPXys/Vzr22uvs/a+IqxogJwBDjFz0WbRgbE7LxrgMKGFwXGn
SrncC7wAvAwcCZNdpvzmLHoKgE5rnQ2HgIpP7NkKEbkh/uX1eil/1SpaseILtHz5csrNzaWVK1dSYmIiSSnJ7XY3YN46U9lyoASoNGX33LlzsXYFr2WE6vn5
X6SYmBjC+HkiijBNSjsBHjhdXl6u+8fHp0eGh4PXrl4NTvj9AYwF9uzZE3C5XHpUVBQBTIQVBpxOZ6gdGRnJbb2ysjJASgWuTkwAV4OXRkaC/nF/oKGhQcf4
u0Q091YE5kAMlZWV0eWxMX3f3r2qqamJGK2traHd8DSM6wOnTultbW06t0vXrjX6+/v1hx58MNROT0+nHTt20Pbt22kb1oK4Gh19z6irq+P1F2YjcPq+0lL6
cGpKLy4uZrfzjq6gfqWxsXEYHhjzeDy0YMECmjdvHisM7X7+/PkUHR3N7XHgYlFR0fvw5JXU1NRATk4OTX5wXb+/9n7iMSLyzEigFASmJicDGzdupISEhDPo
TwLiAS/OcxHmNAKbgS1AMdAAPABsA3J4h0AC4Fu2bFnPl4uKaPL69UBtbS3NdgQRoSNYV6ZQD9bX1/OCfwMucfulmz2JwjGg2AMzEXBDvINdU3V1TTA5OZkJ
vMH9gAS0sGTkNOv1mqY9gaPZIVDMfo3nMqSUh+PiYqmmpjqQnJTE+kbYk9b6m+WBauAsoAMExYNEdJfF2CY/DwMEGQK+hofCSZj1DoBMfaMiVmwQtypE5GCJ
z2t/YWEh7WxrUwguHf0ZNsNOQIDcduyeHv7hwx9lZGQE0cWfYpU5x0EkWF/v4s0aZX3dQVLInu8IkYY5EGITIG9GQAOBp7ds2UIvdHYaS5YsmUJ/up2AKVvg
AdXd3a2/fOQI5wcFQv6UlJSlPAgCbojjq57UjMJ9kmS2PKNViXM8BE0EudEiK8IrULIfhmn9+nLl8/kmiSjNIhA+LzY29qsgQB0d+3QkK7V7926DlUfMmfO2
3++PNj1wKn6FpM/ka7qIgtE4QS3NzR/GxMYYSUlJvwrfUHjlZwCZ+B8QbSOgAWLDhg15EGptSYk6d/asunDunGpubuaj4Cz5jDn3PkwfxNIQud3tPzcuXDgf
QKArX6xv3w0eICLLA08tXbqUYEDFx8dPhXvAfu06HI4jkNTe3q6/e/GiGhoaUqtXr+aA49zfmhYdXYhVI+4It3r00V8o9tTzzz0XwDrlinTtsTZ+Qwzg77cP
bN1KXYcPG5mZmeExYCcgcFEtllKO8T0AxQaT6Hn9deOziYm84wCg+HL7dUeHGn3vkhoYGFBI6SGCCdkJpXYPaCx9iYm/KygooE2bNqk1a9YE7QTsJBB8ZRBq
4cKFem9vr2ISBw4cIHiSUzQTU2Ojo+pETw8b5yPisd9ASob9JdTqdLkuW3kgLi7uTTN3SzuBcPd5o6J+DEElJV8xzv7nHXUe8dC0bZvKyspSo5cuqWOvvqrw
qSozPvZDuiyd9lR8Pjk5iRBMgbS0NEL7JDAHcDLsryFTSjN/HISgn+7apeM2VIk+nyrIz1cFhWvU4vR0Nq67vd6fWG6/5V1QUVGhUA/U1NSQlPItMUshOAC4
O1bTHhHsdq/XaG1pUY+0t6uTg4PK5/WGvJnqdj+PeQmAe6bb8AzfhhP+iSAupdD1iVzQaGauMiAf2GyieJ4QtbhZ3s4WYppV5IHAsBCqadEidbyvTxk7d6r+
yCjl0RyEuZOwPIV5JxYK8SWLxE0J4EWk88PEPDMOGq4zPopIEORJEegLtSlFCnpMSHpJSDUOvKQ5VCT6P4d1CCZFQJ/Q6I+Y0y4lxXys5wMg14q/G94D1VVV
dP3atWBfb69x9JVX1N+OHdN7kG7zVuYpnpb/uJNK/6qRM1rQfCgf1jTjKJT/CBiTmnoCJIR5SRWDOEmp/oGx7wNvoP+fUpuG1/jTetr+GUZxEK7CA/TQiy/q
B589qPg+6PxTp9HV1WXk5uYop1NQZKw27YkWAThPPQVjf5AaYQt6GtybBQN+GMyDugzUK2H0JGQK2otxBE4QPi01YzPWod5P1lsj7J4/YF6t5AB7icUW0M9u
fyxznbgnJkq0YIFxQkijDkaw8P3vQqEHc4akNGogk2BsF8b2AplISvVCDAgQfRbj7A3U38K/CGELBg/ydClutMrUuLgKlsgFlZBVeAveK8wI/jaCSIORJ0Hi
NezGhfo84HvAf3EMqTB+Dx8BCF6BR+5mkmgXABNSBnOwDh7oo9v4MSMBjsgYjb8QKHxTyulBKfW/CxkcFTJQJIXiYAVeA+hxGLwsNf045BjmfUNKTtEcjD+w
YuBTBsxOOzTb62kt4L8LytYD9UJSAsDK4aZ2VHxQ1sPt1eivg8yWkjRIKDvE3rYy8G3/lENwZX9LiF/C/X9B8yg0/h59VWHzPIX4OVcuBGfJP28V4hm8cr9m
rbcZvz0SVqEblUnG7Md550XjQLKMW8dnM+Ik09Us6Sb3wP8BG8nIb2IlAvwAAAAASUVORK5CYII=
'@

# Decodes one of the embedded base64 PNG constants. Returns $null when the
# constant is empty (which is what selects the procedural fallback).
function Get-SnipLogoPngBytes {
    [CmdletBinding()]
    param([ValidateSet('Master', 'Small')] [string]$Variant = 'Master')

    $encoded = if ($Variant -eq 'Small') { [string]$script:SnipLogoPng32 }
               else                      { [string]$script:SnipLogoPng256 }
    if ([string]::IsNullOrWhiteSpace($encoded)) { return $null }
    # The constants are wrapped for readability, so strip the line breaks.
    $compact = [System.Text.RegularExpressions.Regex]::Replace($encoded, '\s+', '')
    if ([string]::IsNullOrWhiteSpace($compact)) { return $null }
    return , [System.Convert]::FromBase64String($compact)
}

# Decodes PNG bytes into an owned 32-bpp ARGB Bitmap of the requested size.
function ConvertFrom-SnipLogoPng {
    [CmdletBinding()]
    [OutputType([System.Drawing.Bitmap])]
    param(
        [Parameter(Mandatory)] [byte[]]$Bytes,
        [Parameter(Mandatory)] [int]$Size
    )

    $stream = New-Object System.IO.MemoryStream (, $Bytes)
    try {
        $decoded = [System.Drawing.Image]::FromStream($stream)
        try {
            $canvas = New-Object System.Drawing.Bitmap $Size, $Size, `
                ([System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
            $painter = [System.Drawing.Graphics]::FromImage($canvas)
            try {
                $painter.CompositingMode = [System.Drawing.Drawing2D.CompositingMode]::SourceCopy
                $painter.CompositingQuality = [System.Drawing.Drawing2D.CompositingQuality]::HighQuality
                $painter.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
                $painter.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
                $painter.DrawImage($decoded, (New-Object System.Drawing.Rectangle 0, 0, $Size, $Size))
            } finally { $painter.Dispose() }
            return $canvas
        } finally { $decoded.Dispose() }
    } finally { $stream.Dispose() }
}

# Resolves everything the ICO writer needs from the embedded artwork:
#
#   Master    - a 256x256 Bitmap, always present; the procedural mark when
#               the embedded asset is absent or fails to decode.
#   MasterPng - the master's original encoded PNG bytes, so the 256 entry can
#               travel into the .ico byte-for-byte. $null when the procedural
#               fallback was used, which is what stops the writer from
#               pairing a fallback bitmap with unrelated PNG bytes.
#   Small     - the simplified 32x32 Bitmap for the small entries, or $null.
#
# Caller owns and must dispose Master and Small.
function Get-SnipITLogoSource {
    [CmdletBinding()]
    param()

    $masterPng = $null
    $master = $null
    try {
        $masterPng = Get-SnipLogoPngBytes -Variant Master
        if ($null -ne $masterPng) {
            $master = ConvertFrom-SnipLogoPng -Bytes $masterPng -Size 256
        }
    } catch {
        Write-SnipDiag -Message 'Embedded 256 px logo could not be decoded; using the procedural mark' -ErrorRecord $_
        $master = $null
    }
    if ($null -eq $master) {
        $masterPng = $null
        $master = New-SnipITProceduralLogoBitmap
    }

    $small = $null
    try {
        $smallPng = Get-SnipLogoPngBytes -Variant Small
        if ($null -ne $smallPng) {
            $small = ConvertFrom-SnipLogoPng -Bytes $smallPng -Size 32
        }
    } catch {
        Write-SnipDiag -Message 'Embedded 32 px logo could not be decoded; deriving small sizes from the master' -ErrorRecord $_
        $small = $null
    }

    [pscustomobject]@{ Master = $master; MasterPng = $masterPng; Small = $small }
}

# Fallback mark, drawn at 256x256 so every downscaled ICO entry still has
# real detail to work from.
function New-SnipITProceduralLogoBitmap {
    [CmdletBinding()]
    [OutputType([System.Drawing.Bitmap])]
    param()

    $size = 256
    $bmp = New-Object System.Drawing.Bitmap $size, $size, `
        ([System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.Clear([System.Drawing.Color]::Transparent)
    $toDrawingColor = {
        param([string]$Hex)
        $channels = Get-SnipColorChannels -Color $Hex
        [System.Drawing.Color]::FromArgb($channels.A, $channels.R, $channels.G, $channels.B)
    }
    # Rounded square background in the Darkroom chrome
    $bg = New-Object System.Drawing.SolidBrush (& $toDrawingColor $script:SnipDarkroomTokens.Chrome)
    $rect = New-Object System.Drawing.Rectangle 24, 24, 208, 208
    $gp = New-Object System.Drawing.Drawing2D.GraphicsPath
    $r = 36
    $gp.AddArc($rect.X, $rect.Y, $r, $r, 180, 90)
    $gp.AddArc($rect.Right - $r, $rect.Y, $r, $r, 270, 90)
    $gp.AddArc($rect.Right - $r, $rect.Bottom - $r, $r, $r, 0, 90)
    $gp.AddArc($rect.X, $rect.Bottom - $r, $r, $r, 90, 90)
    $gp.CloseFigure()
    $g.FillPath($bg, $gp)
    $bg.Dispose(); $gp.Dispose()
    # Selection-corner brackets in the accent cyan
    $pen = New-Object System.Drawing.Pen (& $toDrawingColor $script:SnipDarkroomTokens.Accent), 18
    $pen.StartCap = 'Round'; $pen.EndCap = 'Round'
    $g.DrawLine($pen, 70,  70,  70,  110); $g.DrawLine($pen, 70,  70,  110, 70)
    $g.DrawLine($pen, 186, 70,  146, 70);  $g.DrawLine($pen, 186, 70,  186, 110)
    $g.DrawLine($pen, 70,  186, 70,  146); $g.DrawLine($pen, 70,  186, 110, 186)
    $g.DrawLine($pen, 186, 186, 186, 146); $g.DrawLine($pen, 186, 186, 146, 186)
    $pen.Dispose(); $g.Dispose()

    return $bmp
}

# Renders one 32-bpp BGRA ICONDIRENTRY payload: a BITMAPINFOHEADER whose
# height is doubled (XOR colour bitmap stacked over the AND mask), the XOR
# rows bottom-up, then an all-zero AND mask. Windows picks these DIB entries
# for tray / taskbar / Explorer sizes; without them System.Drawing.Icon has
# only the 256 px PNG to squash down and the glyph reads as a blur.
function ConvertTo-SnipIconDibBytes {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Bitmap,
        [Parameter(Mandatory)] [int]$Size
    )

    $scaled = New-Object System.Drawing.Bitmap $Size, $Size, `
        ([System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $graphics = $null
    $attributes = $null
    try {
        $graphics = [System.Drawing.Graphics]::FromImage($scaled)
        # SourceCopy keeps the master's alpha instead of blending it against
        # the (transparent) canvas, which is what preserves crisp edges.
        $graphics.CompositingMode = [System.Drawing.Drawing2D.CompositingMode]::SourceCopy
        $graphics.CompositingQuality = [System.Drawing.Drawing2D.CompositingQuality]::HighQuality
        $graphics.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
        $graphics.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
        $graphics.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $attributes = New-Object System.Drawing.Imaging.ImageAttributes
        # Mirror at the edges so bicubic sampling never reaches past the
        # source rectangle and ghosts a transparent border in.
        $attributes.SetWrapMode([System.Drawing.Drawing2D.WrapMode]::TileFlipXY)
        $graphics.DrawImage($Bitmap,
            (New-Object System.Drawing.Rectangle 0, 0, $Size, $Size),
            0, 0, $Bitmap.Width, $Bitmap.Height,
            [System.Drawing.GraphicsUnit]::Pixel, $attributes)
    } finally {
        if ($null -ne $graphics)   { $graphics.Dispose() }
        if ($null -ne $attributes) { $attributes.Dispose() }
    }

    $lockRect = New-Object System.Drawing.Rectangle 0, 0, $Size, $Size
    $locked = $scaled.LockBits($lockRect,
        [System.Drawing.Imaging.ImageLockMode]::ReadOnly,
        [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $stride = [int]$locked.Stride
    $pixels = New-Object byte[] ($stride * $Size)
    try {
        [System.Runtime.InteropServices.Marshal]::Copy($locked.Scan0, $pixels, 0, $pixels.Length)
    } finally {
        $scaled.UnlockBits($locked)
        $scaled.Dispose()
    }

    $rowBytes = $Size * 4
    $maskStride = [int]([math]::Floor(($Size + 31) / 32) * 4)
    $xorLength = $rowBytes * $Size
    $andLength = $maskStride * $Size

    $stream = New-Object System.IO.MemoryStream
    $writer = New-Object System.IO.BinaryWriter $stream
    try {
        # BITMAPINFOHEADER (40 bytes)
        $writer.Write([uint32]40)                          # biSize
        $writer.Write([int32]$Size)                        # biWidth
        $writer.Write([int32]($Size * 2))                  # biHeight (XOR + AND)
        $writer.Write([uint16]1)                           # biPlanes
        $writer.Write([uint16]32)                          # biBitCount
        $writer.Write([uint32]0)                           # biCompression = BI_RGB
        $writer.Write([uint32]($xorLength + $andLength))   # biSizeImage
        $writer.Write([int32]0)                            # biXPelsPerMeter
        $writer.Write([int32]0)                            # biYPelsPerMeter
        $writer.Write([uint32]0)                           # biClrUsed
        $writer.Write([uint32]0)                           # biClrImportant
        # XOR bitmap, bottom-up. Format32bppArgb is already B,G,R,A in memory.
        for ($y = $Size - 1; $y -ge 0; $y--) {
            $writer.Write($pixels, ($y * $stride), $rowBytes)
        }
        # AND mask: ignored for 32-bpp entries, but the row-padded block has
        # to be present or the entry parses as truncated.
        $writer.Write((New-Object byte[] $andLength))
        $writer.Flush()
        return , $stream.ToArray()
    } finally {
        $writer.Dispose(); $stream.Dispose()
    }
}

# Builds a complete multi-entry .ICO: one 32-bpp DIB entry per requested
# -Sizes value plus the master as a trailing PNG entry. Pure with respect to
# the filesystem so it can be unit tested.
#
# -SmallBitmap is the optional simplified artwork used for every size at or
# below -SmallSizeMax; the master covers the rest. -MasterPngBytes embeds an
# already-encoded PNG for the trailing entry instead of re-encoding, which is
# what lets the shipped 256 px asset travel into the .ico byte-for-byte.
function ConvertTo-SnipIcoBytes {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Bitmap,
        [int[]]$Sizes = @(16, 24, 32, 48),
        $SmallBitmap = $null,
        [int]$SmallSizeMax = 32,
        [byte[]]$MasterPngBytes = $null
    )

    $entries = [System.Collections.Generic.List[object]]::new()

    foreach ($size in @($Sizes | Sort-Object -Unique)) {
        $source = if ($null -ne $SmallBitmap -and [int]$size -le $SmallSizeMax) {
            $SmallBitmap
        } else {
            $Bitmap
        }
        $entries.Add([pscustomobject]@{
            Width  = [int]$size
            Height = [int]$size
            Data   = (ConvertTo-SnipIconDibBytes -Bitmap $source -Size ([int]$size))
        })
    }

    # The master ships last, PNG-compressed. Windows uses it for the 256 px
    # "Extra large icons" view and for anything above the DIB set.
    if ($null -ne $MasterPngBytes -and $MasterPngBytes.Length -gt 0) {
        $entries.Add([pscustomobject]@{
            Width  = [int]$Bitmap.Width
            Height = [int]$Bitmap.Height
            Data   = $MasterPngBytes
        })
    } else {
        $pngStream = New-Object System.IO.MemoryStream
        try {
            $Bitmap.Save($pngStream, [System.Drawing.Imaging.ImageFormat]::Png)
            $entries.Add([pscustomobject]@{
                Width  = [int]$Bitmap.Width
                Height = [int]$Bitmap.Height
                Data   = $pngStream.ToArray()
            })
        } finally { $pngStream.Dispose() }
    }

    $offset = 6 + (16 * $entries.Count)

    $stream = New-Object System.IO.MemoryStream
    $writer = New-Object System.IO.BinaryWriter $stream
    try {
        # ICONDIR (6 bytes)
        $writer.Write([uint16]0)                  # idReserved
        $writer.Write([uint16]1)                  # idType = icon
        $writer.Write([uint16]$entries.Count)     # idCount
        # ICONDIRENTRY table (16 bytes each), offsets running past the table.
        foreach ($entry in $entries) {
            $writer.Write([byte]($entry.Width % 256))   # 256 encodes as 0
            $writer.Write([byte]($entry.Height % 256))
            $writer.Write([byte]0)                      # bColorCount (0 = truecolor)
            $writer.Write([byte]0)                      # bReserved
            $writer.Write([uint16]1)                    # wPlanes
            $writer.Write([uint16]32)                   # wBitCount
            $writer.Write([uint32]$entry.Data.Length)   # dwBytesInRes
            $writer.Write([uint32]$offset)              # dwImageOffset
            $offset += $entry.Data.Length
        }
        foreach ($entry in $entries) { $writer.Write($entry.Data) }
        $writer.Flush()
        return , $stream.ToArray()
    } finally {
        $writer.Dispose(); $stream.Dispose()
    }
}

# Writes the .ICO only when its content actually changed, tracked by a
# SnipIT.ico.sha256 sidecar. Returns $true when the file was rewritten.
function Save-SnipIconFile {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] [string]$Path,
        [Parameter(Mandatory)] [byte[]]$Bytes
    )

    $sidecar = "$Path.sha256"
    $hash = [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($Bytes))

    if ((Test-Path -LiteralPath $Path -PathType Leaf) -and
        (Test-Path -LiteralPath $sidecar -PathType Leaf)) {
        $recorded = $null
        try { $recorded = (Get-Content -LiteralPath $sidecar -Raw -ErrorAction Stop).Trim() }
        catch { $recorded = $null }
        if ($recorded -eq $hash) { return $false }
    }

    $parent = Split-Path $Path -Parent
    if (-not [string]::IsNullOrWhiteSpace($parent)) {
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
    }
    [System.IO.File]::WriteAllBytes($Path, $Bytes)
    Set-Content -LiteralPath $sidecar -Value $hash -Encoding ascii -NoNewline
    return $true
}

# Reads the SHA-256 recorded beside an .ico by Save-SnipIconFile, so the caller
# can tell one build of the artwork from another without re-rendering it. Falls
# back to hashing the file when the sidecar is missing (an .ico written by an
# older SnipIT), and returns '' when there is no icon at all — which
# Test-SnipShortcutCurrent then treats as an unmanaged field.
function Get-SnipIconStamp {
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$IconPath)

    if ([string]::IsNullOrWhiteSpace($IconPath)) { return '' }

    $sidecar = "$IconPath.sha256"
    if (Test-Path -LiteralPath $sidecar -PathType Leaf) {
        try {
            $recorded = (Get-Content -LiteralPath $sidecar -Raw -ErrorAction Stop).Trim()
            if ($recorded -ne '') { return $recorded }
        } catch { }
    }
    if (Test-Path -LiteralPath $IconPath -PathType Leaf) {
        try { return (Get-FileHash -LiteralPath $IconPath -Algorithm SHA256 -ErrorAction Stop).Hash }
        catch { }
    }
    return ''
}

# Returns $true when the .ico bytes on disk actually changed.
function New-SnipITIcon {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] [string]$Path,
        [int[]]$Sizes = @(16, 24, 32, 48)
    )

    # 48 px comes off the 256 master; 32 / 24 / 16 come off the simplified
    # small variant, and the master's own PNG bytes ship as the 256 entry.
    $logo = Get-SnipITLogoSource
    try {
        $bytes = ConvertTo-SnipIcoBytes -Bitmap $logo.Master -Sizes $Sizes `
            -SmallBitmap $logo.Small -SmallSizeMax 32 -MasterPngBytes $logo.MasterPng
    } finally {
        if ($null -ne $logo.Small) { $logo.Small.Dispose() }
        $logo.Master.Dispose()
    }

    return (Save-SnipIconFile -Path $Path -Bytes $bytes)
}

$script:SnipIconEnsuredPath = $null

# True once this launch has actually rewritten SnipIT.ico. Explorer's icon cache
# is keyed on the source path, not its contents, so new artwork under the same
# path needs an explicit shell notification before anyone sees it.
$script:SnipIconContentChanged = $false

# Fingerprints what SnipIT.ico is rendered from: the embedded PNGs and the code
# that decodes, draws and encodes them. Equal fingerprints render equal bytes.
function Get-SnipITIconSourceStamp {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    $material = @(
        $script:SnipLogoPng256, $script:SnipLogoPng32,
        ${function:New-SnipITIcon}, ${function:Get-SnipITLogoSource},
        ${function:Get-SnipLogoPngBytes}, ${function:ConvertFrom-SnipLogoPng},
        ${function:New-SnipITProceduralLogoBitmap}, ${function:ConvertTo-SnipIcoBytes},
        ${function:ConvertTo-SnipIconDibBytes}, ${function:Save-SnipIconFile}) -join "`n"
    [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData(
        [System.Text.Encoding]::UTF8.GetBytes($material)))
}

function Get-SnipITIconPath {
    $p = Join-Path $script:AppHomeDir 'SnipIT.ico'
    # Called twice per launch (Install-SnipIT, then the tray). The second call
    # is a no-op. The first renders and hashes the artwork only when the .ico,
    # its hash or the stamp (SnipIT.ico.source: the fingerprint of what it was
    # rendered from, and the hash it got) is missing or out of date, so an
    # ordinary launch reads two small files. The hash catches another build
    # rewriting the .ico and its hash but not the stamp.
    if ($script:SnipIconEnsuredPath -eq $p) { return $p }
    $sourcePath = "$p.source"
    $sourceStamp = Get-SnipITIconSourceStamp
    $readStamp = { "$sourceStamp $([System.IO.File]::ReadAllText("$p.sha256").Trim())" }
    $current = $false
    try {
        $current = [System.IO.File]::Exists($p) -and [System.IO.File]::Exists($sourcePath) -and
            [System.IO.File]::ReadAllText($sourcePath) -ceq (& $readStamp)
    } catch { $current = $false }
    if (-not $current) {
        if (New-SnipITIcon -Path $p) { $script:SnipIconContentChanged = $true }
        try { [System.IO.File]::WriteAllText($sourcePath, (& $readStamp)) }
        catch { Write-SnipDiag -Message 'Icon source stamp could not be written' -ErrorRecord $_ }
    }
    $script:SnipIconEnsuredPath = $p
    return $p
}

# Tells the shell that one item changed, so Explorer re-reads the icon for it
# instead of redrawing the bitmap it cached the first time it saw the .lnk.
# Best-effort: an icon that fails to refresh is cosmetic, never fatal.
function Update-SnipShellItem {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)] [string]$Path)

    if (-not ('Native' -as [type])) { return $false }

    $buffer = [IntPtr]::Zero
    try {
        $buffer = [Runtime.InteropServices.Marshal]::StringToCoTaskMemUni($Path)
        [Native]::SHChangeNotify([Native]::SHCNE_UPDATEITEM, [Native]::SHCNF_PATHW,
            $buffer, [IntPtr]::Zero)
        return $true
    } catch {
        Write-SnipDiag -Message "SHChangeNotify(UPDATEITEM) failed for '$Path': $($_.Exception.Message)"
        return $false
    } finally {
        if ($buffer -ne [IntPtr]::Zero) {
            [Runtime.InteropServices.Marshal]::FreeCoTaskMem($buffer)
        }
    }
}

$script:SnipShellIconCacheFlushed = $false

# SHCNE_UPDATEITEM refreshes the view entry for a shortcut but does not evict the
# icon bitmap the shell already cached for SnipIT.ico; only SHCNE_ASSOCCHANGED
# does that. It is a broadcast to every shell window, so it is sent at most once
# per launch and only when the .ico bytes really changed.
function Invoke-SnipShellIconCacheFlush {
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    if ($script:SnipShellIconCacheFlushed) { return $false }
    if (-not ('Native' -as [type])) { return $false }

    try {
        [Native]::SHChangeNotify([Native]::SHCNE_ASSOCCHANGED, [Native]::SHCNF_IDLIST,
            [IntPtr]::Zero, [IntPtr]::Zero)
        $script:SnipShellIconCacheFlushed = $true
        return $true
    } catch {
        Write-SnipDiag -Message "SHChangeNotify(ASSOCCHANGED) failed: $($_.Exception.Message)"
        return $false
    }
}

function Write-SnipITShortcuts {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object]$Paths,
        [string]$IconPath
    )

    if ([string]::IsNullOrWhiteSpace([string]$Paths.DesktopShortcut)) { return }
    Write-SnipITShortcut -Path $Paths.DesktopShortcut -AppDir $Paths.AppDir `
        -ScriptTarget $Paths.ScriptPath -IconPath $IconPath | Out-Null
}

# Creates or repairs the .lnk. The shortcut is only saved when it is missing
# or its TargetPath / Arguments / IconLocation drifted from what we want; an
# up-to-date shortcut is left completely untouched (never deleted first).
# Returns $true when the shortcut was written.
function Write-SnipITShortcut {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] [string]$Path,
        [Parameter(Mandatory)] [string]$AppDir,
        [Parameter(Mandatory)] [string]$ScriptTarget,
        [string]$IconPath
    )

    $parent = Split-Path $Path -Parent
    if (-not [string]::IsNullOrWhiteSpace($parent)) {
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
    }

    $desiredIcon = ''
    if (-not [string]::IsNullOrWhiteSpace($IconPath) -and
        (Test-Path -LiteralPath $IconPath -PathType Leaf)) {
        $desiredIcon = "$IconPath,0"
    }
    $desired = [pscustomobject]@{
        TargetPath   = [Environment]::ProcessPath
        Arguments    = Get-ShortcutArguments -ScriptPath $ScriptTarget
        IconLocation = $desiredIcon
        # Carries the icon's content hash, so redrawn artwork counts as drift.
        Description  = Get-SnipShortcutDescription -IconStamp (Get-SnipIconStamp -IconPath $IconPath)
    }

    # Reading the .lnk back through WScript.Shell is the slow part of this check.
    # A stamp in the app folder records what was last written or confirmed,
    # together with the .lnk's size and time, so a shortcut nobody touched since
    # is confirmed without COM. Any edit to the .lnk changes its time and falls
    # through to the full comparison below.
    $stampPath = Join-Path $AppDir ('shortcut-{0}.stamp' -f [Convert]::ToHexString(
        [System.Security.Cryptography.SHA256]::HashData(
            [System.Text.Encoding]::UTF8.GetBytes($Path.ToLowerInvariant()))).Substring(0, 12))
    $lnkFile = [System.IO.FileInfo]::new($Path)
    $getStamp = {
        $lnkFile.Refresh()
        @($desired.TargetPath, $desired.Arguments, $desired.IconLocation, $desired.Description,
            $AppDir, $lnkFile.Length, $lnkFile.LastWriteTimeUtc.Ticks) -join '|'
    }
    $writeStamp = {
        try { [System.IO.File]::WriteAllText($stampPath, (& $getStamp)) }
        catch { Write-SnipDiag -Message "Shortcut stamp could not be written: $stampPath" -ErrorRecord $_ }
    }
    try {
        if ($lnkFile.Exists -and [System.IO.File]::Exists($stampPath) -and
            [System.IO.File]::ReadAllText($stampPath) -ceq (& $getStamp)) {
            return $false
        }
    } catch {}

    $shell = $null
    $shortcut = $null
    try {
        $shell = New-Object -ComObject WScript.Shell
        # CreateShortcut loads the existing .lnk when one is there, so this
        # doubles as the read for the drift comparison below.
        $shortcut = $shell.CreateShortcut($Path)

        $existing = $null
        if (Test-Path -LiteralPath $Path -PathType Leaf) {
            $existing = [pscustomobject]@{
                TargetPath   = [string]$shortcut.TargetPath
                Arguments    = [string]$shortcut.Arguments
                IconLocation = [string]$shortcut.IconLocation
                Description  = [string]$shortcut.Description
            }
        }
        if (Test-SnipShortcutCurrent -Existing $existing -Desired $desired) {
            & $writeStamp
            return $false
        }

        $shortcut.TargetPath = $desired.TargetPath
        $shortcut.Arguments = $desired.Arguments
        $shortcut.WorkingDirectory = $AppDir
        if ($desired.IconLocation -ne '') {
            $shortcut.IconLocation = $desired.IconLocation
        }
        $shortcut.WindowStyle = 7
        $shortcut.Description = $desired.Description
        $shortcut.Save()
        & $writeStamp
        # The bytes on disk are right, but Explorer is still holding the bitmap
        # it drew the first time it saw this .lnk. Ask it to re-read the item.
        Update-SnipShellItem -Path $Path | Out-Null
        return $true
    } finally {
        if ($null -ne $shortcut -and [Runtime.InteropServices.Marshal]::IsComObject($shortcut)) {
            [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($shortcut)
        }
        if ($null -ne $shell -and [Runtime.InteropServices.Marshal]::IsComObject($shell)) {
            [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($shell)
        }
    }
}

function Sync-SnipStartupShortcut {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object]$Settings,
        [Parameter(Mandatory)] [object]$Paths
    )

    if ($env:SNIPIT_TEST_MODE -or
        [string]::IsNullOrWhiteSpace([string]$Paths.StartupShortcut)) {
        return
    }

    if ([bool]$Settings.LaunchAtSignIn) {
        $iconPath = Join-Path $Paths.AppDir 'SnipIT.ico'
        Write-SnipITShortcut -Path $Paths.StartupShortcut -AppDir $Paths.AppDir `
            -ScriptTarget $Paths.ScriptPath -IconPath $iconPath | Out-Null
    } elseif (Test-Path -LiteralPath $Paths.StartupShortcut) {
        Remove-Item -LiteralPath $Paths.StartupShortcut -Force -ErrorAction Stop
    }
}

function Install-SnipIT {
    param([object]$Paths = $script:InstallPaths)

    if ($env:SNIPIT_TEST_MODE) { return $false }

    $appDir = $Paths.AppDir
    $marker = $Paths.Marker
    $target = $Paths.ScriptPath

    $fresh = -not (Test-Path $marker)
    New-Item -ItemType Directory -Force -Path $appDir | Out-Null

    # Copy the running script into the per-user app directory unless it is
    # already the executing copy.
    $runningFull = [System.IO.Path]::GetFullPath($script:SnipInstallSourcePath)
    $targetFull  = [System.IO.Path]::GetFullPath($target)
    if ($runningFull -ne $targetFull) {
        Copy-Item -LiteralPath $script:SnipInstallSourcePath -Destination $target -Force
    }

    $iconPath = Get-SnipITIconPath
    Write-SnipITShortcuts -Paths $Paths -IconPath $iconPath

    # Rewriting the .lnk above is not enough on its own: the shell caches icon
    # bitmaps per source module, and only SHCNE_ASSOCCHANGED drops the one it
    # holds for SnipIT.ico. Sent only when this launch redrew the artwork.
    if ($script:SnipIconContentChanged) { Invoke-SnipShellIconCacheFlush | Out-Null }

    if ($fresh) { Set-Content -LiteralPath $marker -Value (Get-Date -Format o) }
    return $fresh
}

function Uninstall-SnipIT {
    Remove-Item -Force -ErrorAction SilentlyContinue `
        $script:InstallPaths.DesktopShortcut,
        $script:InstallPaths.StartupShortcut
    # Remove the app's user-scoped LocalAppData contents.
    if (Test-Path $script:AppHomeDir) {
        Get-ChildItem -LiteralPath $script:AppHomeDir -Force |
            Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# Reports whether Windows is in High Contrast. The read is injected through
# -Reader so the suite can pin either answer; a reader that cannot answer -- no
# UI assemblies, a hostile host -- reads as $false, which is the safe default
# because it only means the ordinary theme path runs.
function Test-SnipHighContrast {
    [CmdletBinding()]
    param(
        [scriptblock]$Reader = { [System.Windows.SystemParameters]::HighContrast }
    )

    try { [bool](& $Reader) } catch { $false }
}

# Opts WinForms into the dark colour mode, so the one piece of chrome SnipIT
# does not draw in WPF -- the tray context menu -- matches the fixed theme.
#
# That menu is a stock ContextMenuStrip on the stock ToolStripProfessionalRenderer
# and it stays that way: no custom renderer, no colour table of ours. What it
# needed was the opt-in, because WinForms renders its light palette whatever the
# system theme says until an app asks otherwise, which is why the menu came up
# white on a Dark desktop. SetColorMode is that vanilla opt-in and it has to run
# before the first Form, NotifyIcon or ContextMenuStrip exists.
#
# It arrived in .NET 9 and is still marked experimental, so it is reached by
# reflection: an absent type, an absent method or a host that refuses all land on
# $false and the menu simply looks the way it did before.
function Enable-SnipWinFormsColorMode {
    [CmdletBinding()]
    param(
        [ValidateSet('Classic', 'System', 'Dark')]
        [string]$ColorMode = 'Dark'
    )

    $modeType = 'System.Windows.Forms.SystemColorMode' -as [type]
    $applicationType = 'System.Windows.Forms.Application' -as [type]
    if ($null -eq $modeType -or $null -eq $applicationType) { return $false }
    try {
        $method = $applicationType.GetMethod('SetColorMode', [type[]]@($modeType))
        if ($null -eq $method) { return $false }
        [void]$method.Invoke($null, @([Enum]::Parse($modeType, $ColorMode)))
        $true
    } catch {
        Write-SnipDiag -Message 'WinForms colour mode opt-in failed' -ErrorRecord $_
        $false
    }
}

# High Contrast stand-ins for the Darkroom tokens: the system colour each role
# means, so a surface that names a Snip* key still follows the user's High
# Contrast palette. Mark and Highlight are the user's own marks and keep their
# colour in every theme.
$script:SnipDarkroomHighContrastColors = @{
    Mat = 'WindowColor'; Chrome = 'WindowColor'; Panel = 'WindowColor'
    Raised = 'ControlColor'; Hover = 'ControlColor'; AccentDim = 'WindowColor'
    Line = 'WindowTextColor'; Ink = 'WindowTextColor'; Ink2 = 'WindowTextColor'
    Ink3 = 'WindowTextColor'; Disabled = 'GrayTextColor'
    Accent = 'HighlightColor'; OnAccent = 'HighlightTextColor'
    Error = 'WindowTextColor'; Success = 'WindowTextColor'
}

# Publishes every Darkroom token into -Resources as Snip<Token>Color (a Color)
# and Snip<Token>Brush (a frozen SolidColorBrush), so XAML and code can name a
# token directly:
#
#   Background="{DynamicResource SnipPanelBrush}"
#   $element.SetResourceReference($property, 'SnipInk2Brush')
#
# -Resources is the shared theme dictionary (Get-SnipThemeDictionary), or in
# High Contrast the window's own. Returns the number of tokens published.
function Register-SnipDarkroomResources {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [System.Windows.ResourceDictionary]$Resources,
        [bool]$HighContrast = $false,
        $Palette = (Get-SnipDarkroomPalette)
    )

    $count = 0
    foreach ($token in $Palette.psobject.Properties) {
        $color = $null
        if ($HighContrast -and $script:SnipDarkroomHighContrastColors.ContainsKey($token.Name)) {
            $color = [System.Windows.SystemColors]::($script:SnipDarkroomHighContrastColors[$token.Name])
        }
        if ($null -eq $color) {
            $channels = Get-SnipColorChannels -Color ([string]$token.Value)
            $color = [System.Windows.Media.Color]::FromArgb(
                [byte]$channels.A, [byte]$channels.R, [byte]$channels.G, [byte]$channels.B)
        }
        $brush = [System.Windows.Media.SolidColorBrush]::new($color)
        $brush.Freeze()
        $Resources[(Get-SnipDarkroomResourceKey $token.Name -Kind Color)] = $color
        $Resources[(Get-SnipDarkroomResourceKey $token.Name -Kind Brush)] = $brush
        $count++
    }
    $count
}

# Makes the text selection cyan on every Fluent release.
#
# .NET 10's Fluent styles for TextBox, PasswordBox and RichTextBox bind
# SelectionBrush to TextControlSelectionHighlightColor, which the theme
# dictionary already paints cyan. .NET 9's (PowerShell 7.5) never set
# SelectionBrush, so a selection falls back to the Windows highlight blue.
# For a style with no SelectionBrush setter anywhere in its BasedOn chain this
# adds one BasedOn it, binding the same key, to -Dictionary; on .NET 10 every
# chain already has the setter and nothing is added. -Window is any window
# Fluent has themed: the stock styles are read through it. Returns the number
# of styles added.
function Add-SnipTextSelectionStyles {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [System.Windows.ResourceDictionary]$Dictionary,
        [Parameter(Mandatory)] [System.Windows.Window]$Window
    )

    $added = 0
    foreach ($type in [System.Windows.Controls.TextBox], [System.Windows.Controls.PasswordBox],
            [System.Windows.Controls.RichTextBox]) {
        $style = $Window.TryFindResource($type)
        if ($style -isnot [System.Windows.Style]) { continue }
        $property = if ($type -eq [System.Windows.Controls.PasswordBox]) {
            [System.Windows.Controls.PasswordBox]::SelectionBrushProperty
        } else { [System.Windows.Controls.Primitives.TextBoxBase]::SelectionBrushProperty }
        $hasSetter = $false
        for ($link = $style; $null -ne $link -and -not $hasSetter; $link = $link.BasedOn) {
            foreach ($setter in $link.Setters) {
                if ($setter -is [System.Windows.Setter] -and $setter.Property -eq $property) {
                    $hasSetter = $true
                    break
                }
            }
        }
        if ($hasSetter) { continue }
        $wrapped = [System.Windows.Style]::new($type, $style)
        $wrapped.Setters.Add([System.Windows.Setter]::new($property,
            [System.Windows.DynamicResourceExtension]::new('TextControlSelectionHighlightColor')))
        $wrapped.Seal()
        $Dictionary[$type] = $wrapped
        $added++
    }
    $added
}

# The one Darkroom theme dictionary, built on the first themed window and
# shared by every window after it.
$script:SnipThemeDictionary = $null

# Returns the process-wide Darkroom dictionary: every Darkroom token as
# Snip<Token>Brush / Snip<Token>Color, every Fluent key in the tables above on
# its token, and on .NET 9 the cyan text selection. Every brush is frozen and
# nothing in it is ever written again, so one instance serves every window.
#
# -Window is a window whose ThemeMode is already set and which does not merge
# this dictionary yet: the gradients are copies of Fluent's own brushes, and the
# text selection wraps Fluent's own styles, both read through it.
function Get-SnipThemeDictionary {
    [CmdletBinding()]
    [OutputType([System.Windows.ResourceDictionary])]
    param([Parameter(Mandatory)] [System.Windows.Window]$Window)

    if ($null -ne $script:SnipThemeDictionary) { return $script:SnipThemeDictionary }

    $dictionary = [System.Windows.ResourceDictionary]::new()
    [void](Register-SnipDarkroomResources -Resources $dictionary)
    $accent = Get-SnipAccentPalette
    $toColor = {
        param([string]$Spec)
        $token, $alpha = $Spec -split '@'
        $hex = if ($script:SnipDarkroomTokens.Contains($token)) {
            $script:SnipDarkroomTokens[$token]
        } else { $accent.($token -replace '^Accent', '').Hex }
        $channels = Get-SnipColorChannels -Color $hex
        $a = if ($alpha) { [Convert]::ToByte($alpha, 16) } else { [byte]$channels.A }
        [System.Windows.Media.Color]::FromArgb($a, [byte]$channels.R, [byte]$channels.G,
            [byte]$channels.B)
    }

    foreach ($group in $script:SnipFluentColorTokens.GetEnumerator()) {
        $color = & $toColor $group.Key
        foreach ($key in -split $group.Value) { $dictionary[$key] = $color }
    }
    foreach ($group in $script:SnipFluentBrushTokens.GetEnumerator()) {
        $brush = [System.Windows.Media.SolidColorBrush]::new((& $toColor $group.Key))
        $brush.Freeze()
        foreach ($key in -split $group.Value) { $dictionary[$key] = $brush }
    }
    foreach ($entry in $script:SnipFluentGradientTokens.GetEnumerator()) {
        $stock = $Window.TryFindResource($entry.Key)
        if ($stock -isnot [System.Windows.Media.GradientBrush]) { continue }
        $stops = @(-split $entry.Value)
        $brush = $stock.Clone()
        for ($index = 0; $index -lt [math]::Min($stops.Count, $brush.GradientStops.Count); $index++) {
            $brush.GradientStops[$index].Color = if ($stops[$index] -ne '-') {
                & $toColor $stops[$index]
            } else { $stock.GradientStops[$index].Color }
        }
        if (-not $brush.CanFreeze) {
            Write-SnipDiag -Message "theme gradient '$($entry.Key)' still holds a resource reference"
            continue
        }
        $brush.Freeze()
        $dictionary[$entry.Key] = $brush
    }
    [void](Add-SnipTextSelectionStyles -Dictionary $dictionary -Window $Window)

    $script:SnipThemeDictionary = $dictionary
    $dictionary
}

# Opts one window into Fluent's dictionaries. ThemeMode is the experimental
# .NET 9 API, so it is set through reflection and this is a no-op on a runtime
# where the type is absent.
function Set-SnipWindowThemeMode {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [System.Windows.Window]$Window,
        [string]$Mode = 'Dark'
    )

    $themeModeType = 'System.Windows.ThemeMode' -as [type]
    if ($null -eq $themeModeType) { return }
    try {
        $Window.GetType().GetProperty('ThemeMode').SetValue($Window,
            [Activator]::CreateInstance($themeModeType, @($Mode)))
    } catch {
        Write-SnipDiag -Message 'ThemeMode apply failed' -ErrorRecord $_
    }
}

# The never-shown window the Fluent step leaves for the Dictionary step.
$script:SnipThemeWarmupWindow = $null

# Pays the theme's one-time costs ahead of the first window a user opens, in
# three steps of roughly equal size: decoding the window icon (Icon), loading
# the Fluent assembly and its Dark dictionary (Fluent), and building the
# Darkroom dictionary (Dictionary). With no -Step all three run; the idle
# warm-up runs one per idle moment so none holds the UI thread for long. Once
# a window has built the dictionary, Fluent and Dictionary do nothing. Shows
# nothing, never throws, and is safe to call again.
function Initialize-SnipThemeWarmup {
    [CmdletBinding()]
    param(
        [ValidateSet('Icon', 'Fluent', 'Dictionary')]
        [string[]]$Step = @('Icon', 'Fluent', 'Dictionary')
    )

    foreach ($name in $Step) {
        try {
            switch ($name) {
                'Icon' { [void](Get-SnipWindowIconSource) }
                'Fluent' {
                    if ($null -ne $script:SnipThemeDictionary -or
                        $null -ne $script:SnipThemeWarmupWindow) { break }
                    $script:SnipThemeWarmupWindow = [System.Windows.Window]::new()
                    Set-SnipWindowThemeMode -Window $script:SnipThemeWarmupWindow
                    [void]$script:SnipThemeWarmupWindow.TryFindResource('ApplicationBackgroundBrush')
                }
                'Dictionary' {
                    $window = $script:SnipThemeWarmupWindow
                    $script:SnipThemeWarmupWindow = $null
                    try {
                        if ($null -eq $script:SnipThemeDictionary) {
                            if ($null -eq $window) { $window = [System.Windows.Window]::new() }
                            [void](Initialize-SnipWindowTheme -Window $window)
                        }
                    } finally {
                        if ($null -ne $window) { $window.Close() }
                    }
                }
            }
        } catch {
            Write-SnipDiag -Message "Theme warm-up step '$name' failed" -ErrorRecord $_
        }
    }
}

# Windows 11 21H2 is where the caption, border and backdrop attributes below
# arrived. Below it DWM ignores them and the caption stays the system's.
$script:SnipChromeBuildFloor = 22000

# Paints the chrome WPF does not own -- the caption bar, its text, the window
# border and the system backdrop behind them.
#
# ThemeMode opts every window into Mica, which composites the desktop wallpaper
# through the caption. On a coloured desktop that reads as a tinted band above
# the client area, and in a Citrix session it is a translucent surface the
# remoting codec has to re-encode on every wallpaper change. DWMSBT_NONE turns
# the backdrop off; the caption is then filled with the Darkroom chrome, its
# text with Ink, and the one-pixel window border takes Line -- structure, not
# a signal, so not the accent.
#
# COLORREF is 0x00BBGGRR, not RGB. Everything here is best-effort by design: the
# attributes are Windows 11 only, DWM rejects them on a window with no caption,
# and a machine that is simply older wants the system chrome anyway.
function Set-SnipWindowChrome {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [IntPtr]$Hwnd,
        $Caption = $script:SnipDarkroomTokens.Chrome,
        $CaptionText = $script:SnipDarkroomTokens.Ink,
        $Border = $script:SnipDarkroomTokens.Line,
        [version]$OSVersion = [Environment]::OSVersion.Version
    )

    if ($Hwnd -eq [IntPtr]::Zero) { return $false }
    if ($OSVersion.Major -lt 10 -or $OSVersion.Build -lt $script:SnipChromeBuildFloor) {
        return $false
    }

    $toColorRef = {
        param($Color)
        $channels = Get-SnipColorChannels -Color $Color
        ($channels.B -shl 16) -bor ($channels.G -shl 8) -bor $channels.R
    }
    # The backdrop goes first: on some builds DWM keeps compositing Mica over
    # the caption fill unless it has already been told there is no backdrop.
    $attributes = @(
        [pscustomobject]@{
            Name = 'DWMWA_SYSTEMBACKDROP_TYPE'
            Id = [Native]::DWMWA_SYSTEMBACKDROP_TYPE
            Value = [Native]::DWMSBT_NONE
        }
        [pscustomobject]@{
            Name = 'DWMWA_USE_IMMERSIVE_DARK_MODE'
            Id = [Native]::DWMWA_USE_IMMERSIVE_DARK_MODE
            Value = 1
        }
        [pscustomobject]@{
            Name = 'DWMWA_CAPTION_COLOR'
            Id = [Native]::DWMWA_CAPTION_COLOR
            Value = (& $toColorRef $Caption)
        }
        [pscustomobject]@{
            Name = 'DWMWA_TEXT_COLOR'
            Id = [Native]::DWMWA_TEXT_COLOR
            Value = (& $toColorRef $CaptionText)
        }
        [pscustomobject]@{
            Name = 'DWMWA_BORDER_COLOR'
            Id = [Native]::DWMWA_BORDER_COLOR
            Value = (& $toColorRef $Border)
        })

    $applied = $true
    foreach ($attribute in $attributes) {
        try {
            $value = [int]$attribute.Value
            if ([Native]::DwmSetWindowAttribute($Hwnd, [int]$attribute.Id, [ref]$value, 4) -ne 0) {
                $applied = $false
            }
        } catch {
            $applied = $false
            Write-SnipDiag -Message "window chrome attribute '$($attribute.Name)' failed" `
                -ErrorRecord $_
        }
    }
    $applied
}

# The SnipIT mark as a WPF window icon: decoded once from the embedded PNG
# (the 32 px artwork drawn for small sizes, else the master), frozen so any
# thread's window can share it, and cached. A failed decode is cached too, so
# a broken logo costs one diagnostic line rather than a retry per window, and
# the window simply keeps its default icon.
$script:SnipWindowIconSource = $null

function Get-SnipWindowIconSource {
    [CmdletBinding()]
    param()

    if ($null -ne $script:SnipWindowIconSource) {
        if ($script:SnipWindowIconSource -is [System.Windows.Media.ImageSource]) {
            return $script:SnipWindowIconSource
        }
        return $null
    }
    $script:SnipWindowIconSource = $false
    try {
        $iconBytes = Get-SnipLogoPngBytes -Variant Small
        if ($null -eq $iconBytes) { $iconBytes = Get-SnipLogoPngBytes -Variant Master }
        if ($null -eq $iconBytes) { return $null }
        $iconStream = [System.IO.MemoryStream]::new([byte[]]$iconBytes)
        try {
            $iconImage = [System.Windows.Media.Imaging.BitmapImage]::new()
            $iconImage.BeginInit()
            $iconImage.StreamSource = $iconStream
            $iconImage.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
            $iconImage.EndInit()
            $iconImage.Freeze()
        } finally { $iconStream.Dispose() }
        $script:SnipWindowIconSource = $iconImage
        return $iconImage
    } catch {
        Write-SnipDiag -Message 'Window icon could not be decoded; keeping the default icon' -ErrorRecord $_
        return $null
    }
}

# Applies the Darkroom theme to one window and returns the mode used.
#
# This is the whole theme layer. SnipIT owns no styles and no control
# templates: setting ThemeMode installs Microsoft's own Fluent dictionaries and
# the UI reads those keys by name. The Darkroom dictionary (Get-SnipThemeDictionary)
# is then merged after Fluent's, so it wins every lookup: the Darkroom tokens as
# Snip<Token>Brush / Snip<Token>Color for the surfaces Fluent has no key for
# (the mat), and every Fluent key the tables above repaint.
#
# Colour in the app therefore means one of two things: cyan, the app is
# pointing at something; coral and the other swatches, the user drew it.
#
# Show() rebuilds the Fluent dictionary it installed, but it replaces that one
# entry in place: the Darkroom dictionary stays merged after it and needs no
# second pass.
#
# -Surface picks the window's ground: Chrome for the editor, the overlay and
# the small tool windows, Panel for dialogs (Settings, About), which sit a
# step above the chrome the way the mock's dialogs do.
#
# High Contrast is the one theme SnipIT must not touch: those palettes are
# deliberately coloured and the user chose them to be legible, so -HighContrast
# leaves Fluent's keys alone, publishes the Snip* keys as the matching system
# colours and grounds the window by resource reference. The value is a
# parameter so the suite can exercise both paths.
#
# ThemeMode is the experimental .NET 9 API, so it is set through reflection and
# that step is a no-op on a runtime where the type is absent.
function Initialize-SnipWindowTheme {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Windows.Window]$Window,
        [bool]$HighContrast = (Test-SnipHighContrast),
        [ValidateSet('Chrome', 'Panel')] [string]$Surface = 'Chrome'
    )

    # One theme. The Fluent Dark dictionaries are the starting point because
    # their ink is light, and the Darkroom dictionary moves every surface onto
    # its tokens; the Windows app theme is never consulted.
    $Mode = 'Dark'

    # Every SnipIT window comes through here, so this is where it gets the
    # SnipIT mark for its caption, taskbar button and Alt+Tab entry instead of
    # the host's pwsh.exe icon.
    $windowIcon = Get-SnipWindowIconSource
    if ($null -ne $windowIcon -and $null -eq $Window.Icon) { $Window.Icon = $windowIcon }

    Set-SnipWindowThemeMode -Window $Window -Mode $Mode

    if ($HighContrast) {
        # Leave the High Contrast palette exactly as Windows built it, ground
        # included -- by reference, so a dictionary rebuild still resolves.
        [void](Register-SnipDarkroomResources -Resources $Window.Resources -HighContrast $true)
        if (-not $Window.AllowsTransparency) {
            $Window.SetResourceReference(
                [System.Windows.Controls.Control]::BackgroundProperty,
                'ApplicationBackgroundBrush')
        }
        return $Mode
    }

    $theme = Get-SnipThemeDictionary -Window $Window
    if (-not $Window.Resources.MergedDictionaries.Contains($theme)) {
        $Window.Resources.MergedDictionaries.Add($theme)
    }

    # Applying ThemeMode leaves Window.Background transparent so a DWM backdrop
    # can show through, and several Fluent bar fills are themselves translucent.
    # Ungrounded, those composite over whatever is behind the window. Ground the
    # window on the opaque, frozen token brush instead. AllowsTransparency
    # surfaces (the Smart overlay) must stay transparent.
    if (-not $Window.AllowsTransparency) {
        $Window.Background = $theme[(Get-SnipDarkroomResourceKey $Surface)]
    }

    # The caption bar is DWM's surface, not WPF's, so it needs an HWND, and
    # Loaded is the first moment one exists with the window about to appear.
    # The handler runs once and unhooks. GetNewClosure() runs it inside a
    # dynamic module whose command lookup does not always reach the scope this
    # script was dot-sourced into, so the functions it needs are captured as
    # scriptblocks -- the same idiom Connect-SnipWindowLifecycle uses.
    $chromeState = [pscustomobject]@{
        Handler = $null
        Chrome = ${function:Set-SnipWindowChrome}
        Diagnose = ${function:Write-SnipDiag}
    }
    $paintChrome = [System.Windows.RoutedEventHandler]{
        param($sender, $eventArgs)
        try {
            [void](& $chromeState.Chrome `
                -Hwnd ([System.Windows.Interop.WindowInteropHelper]::new($sender).Handle))
        } catch {
            & $chromeState.Diagnose -Message 'window chrome failed' -ErrorRecord $_
        } finally {
            $sender.Remove_Loaded($chromeState.Handler)
        }
    }.GetNewClosure()
    $chromeState.Handler = $paintChrome
    $Window.Add_Loaded($paintChrome)
    # A window that is already up -- a re-theme rather than a first paint --
    # never raises Loaded again, so take the handle now if there is one.
    [void](Set-SnipWindowChrome `
        -Hwnd ([System.Windows.Interop.WindowInteropHelper]::new($Window).Handle))

    $Mode
}


function Connect-SnipWindowLifecycle {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [System.Windows.Window]$Window,
        [scriptblock]$Register = { param($hwnd) Register-SelfWindowHandle -Hwnd $hwnd },
        [scriptblock]$Unregister = { param($hwnd) Unregister-SelfWindowHandle -Hwnd $hwnd }
    )

    $helper = [System.Windows.Interop.WindowInteropHelper]::new($Window)
    $state = [pscustomobject]@{
        Window = $Window
        Handle = [IntPtr]::Zero
        Connected = $false
        SourceInitializedHandler = $null
        ClosedHandler = $null
    }
    $registerWindow = $Register
    $unregisterWindow = $Unregister
    $sourceInitialized = [EventHandler]{
        param($sender, $eventArgs)
        $handle = $helper.Handle
        if ($handle -eq [IntPtr]::Zero -or $state.Connected) { return }
        & $registerWindow $handle
        $state.Handle = $handle
        $state.Connected = $true
    }.GetNewClosure()
    $closed = [EventHandler]{
        param($sender, $eventArgs)
        try {
            if ($state.Connected -and $state.Handle -ne [IntPtr]::Zero) {
                & $unregisterWindow $state.Handle
            }
        } finally {
            $state.Connected = $false
            $Window.Remove_SourceInitialized($sourceInitialized)
            $Window.Remove_Closed($state.ClosedHandler)
        }
    }.GetNewClosure()
    $state.SourceInitializedHandler = $sourceInitialized
    $state.ClosedHandler = $closed
    $Window.Add_SourceInitialized($sourceInitialized)
    $Window.Add_Closed($closed)
    $state
}

$script:SnipDispatcherCrashRegistration = $null
$script:SnipDispatcherCrashReporting = $false
$script:SnipOverlaySessionDepth = 0

function Register-SnipDispatcherCrashHandler {
    # Surfaces any WPF dispatcher exception: writes
    # %LOCALAPPDATA%\SnipIT\last-error.txt, copies the text to the clipboard (a
    # plain MessageBox does not always let you select text on Win11) and shows
    # one topmost dialog. Registered once per UI dispatcher; every editor used
    # to add its own copy and never removed it, so N editors meant N logs and N
    # dialogs per fault. Returns $true only when it attached a new handler.
    [CmdletBinding()]
    param(
        [System.Windows.Threading.Dispatcher]$Dispatcher =
            [System.Windows.Threading.Dispatcher]::CurrentDispatcher
    )
    $existing = $script:SnipDispatcherCrashRegistration
    if ($null -ne $existing -and [object]::ReferenceEquals($existing.Dispatcher, $Dispatcher)) {
        return $false
    }
    $handler = [System.Windows.Threading.DispatcherUnhandledExceptionEventHandler]{
        param($sender, $e)
        $ex = $e.Exception
        $msg = "$($ex.GetType().FullName)`n$($ex.Message)`n`n$($ex.StackTrace)"
        $disposition = Get-SnipDispatcherCrashDisposition `
            -OverlayActive ([int]$script:SnipOverlaySessionDepth -gt 0) `
            -ReportInProgress ([bool]$script:SnipDispatcherCrashReporting)
        # Seed the path before the try. The report below interpolates $logFile
        # from outside that block, so if Join-Path throws (unset $script:AppHomeDir
        # on an early-failing launch) the variable would never be set and the
        # interpolation would itself fail under Set-StrictMode — losing the crash
        # report inside the handler whose only job is to surface crashes.
        $logFile = '<unavailable>'
        try {
            $logFile = Join-Path $script:AppHomeDir 'last-error.txt'
            Set-Content -LiteralPath $logFile -Value $msg -Encoding UTF8
        } catch {}
        try { Write-SnipDiag -Message "Unhandled UI exception ($disposition): $($ex.Message)" } catch {}
        if ($disposition -eq 'PassThrough') { return }
        $e.Handled = $true
        if ($disposition -ne 'Report') { return }
        $script:SnipDispatcherCrashReporting = $true
        try {
            try { [System.Windows.Clipboard]::SetText($msg) } catch {}
            $report = "$msg`n`n--- ALSO COPIED TO CLIPBOARD ---`nFile: $logFile"
            $caption = 'SnipIT error (text on clipboard)'
            try {
                # MB_TOPMOST: an unowned WinForms MessageBox opens behind the
                # topmost capture overlays and the widget.
                [void][SnipTopmostMessage]::ShowError($report, $caption)
            } catch {
                try {
                    [System.Windows.Forms.MessageBox]::Show(
                        $report, $caption, 'OK', 'Error') | Out-Null
                } catch {}
            }
        } finally {
            $script:SnipDispatcherCrashReporting = $false
        }
    }
    $Dispatcher.add_UnhandledException($handler)
    $script:SnipDispatcherCrashRegistration = [pscustomobject]@{
        Dispatcher = $Dispatcher
        Handler = $handler
    }
    $true
}

function Convert-BitmapToBitmapSource {
    # One copy: WPF reads the locked GDI+ pixels straight into a frozen Bgra32
    # source. Going through GetHbitmap and CreateBitmapSourceFromHBitmap made
    # two more full copies, and the InteropBitmap it returned was never freed.
    # Unlike GetHbitmap, translucent pixels keep their own colour instead of
    # being blended with light grey; opaque pixels are identical.
    param([System.Drawing.Bitmap]$Bitmap)
    $rect = [System.Drawing.Rectangle]::new(0, 0, $Bitmap.Width, $Bitmap.Height)
    $data = $Bitmap.LockBits($rect, [System.Drawing.Imaging.ImageLockMode]::ReadOnly,
        [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    try {
        $src = [System.Windows.Media.Imaging.BitmapSource]::Create(
            $data.Width, $data.Height, 96.0, 96.0,
            [System.Windows.Media.PixelFormats]::Bgra32, $null,
            $data.Scan0, $data.Stride * $data.Height, $data.Stride)
        $src.Freeze()
        return $src
    } finally {
        $Bitmap.UnlockBits($data)
    }
}

function Save-CaptureToFile {
    param(
        [System.Drawing.Bitmap]$Bitmap,
        $Settings = $script:Settings
    )
    $dialogDefaults = Get-SnipSaveDialogDefaults -Settings $Settings
    $defaultDir = $dialogDefaults.InitialDirectory
    $fallbackDir = Join-Path ([Environment]::GetFolderPath('MyPictures')) 'Snips'
    try {
        New-Item -ItemType Directory -Force -Path $defaultDir -ErrorAction Stop | Out-Null
    } catch {
        Write-SnipDiag -Message ("Default save folder '{0}' is unavailable; using '{1}'." -f
            $defaultDir, $fallbackDir) -ErrorRecord $_
        $defaultDir = $fallbackDir
        try {
            New-Item -ItemType Directory -Force -Path $defaultDir -ErrorAction Stop | Out-Null
        } catch {
            Write-SnipDiag -Message ("Fallback save folder '{0}' could not be created." -f
                $fallbackDir) -ErrorRecord $_
        }
    }
    $dlg = New-Object Microsoft.Win32.SaveFileDialog
    $dlg.Filter = 'PNG image (*.png)|*.png|JPEG (*.jpg)|*.jpg|Bitmap (*.bmp)|*.bmp'
    $dlg.FileName = $dialogDefaults.FileName
    $dlg.FilterIndex = $dialogDefaults.FilterIndex
    $dlg.InitialDirectory = $defaultDir
    $dlg.OverwritePrompt = $true
    while ($dlg.ShowDialog()) {
        $target = Resolve-SaveDialogTarget -DialogPath $dlg.FileName -FilterIndex $dlg.FilterIndex
        if ($target.NeedsConfirmation) {
            # The extension was corrected onto a file that already exists. Reopen
            # the dialog on the corrected name so its own overwrite prompt
            # confirms the file that will actually be replaced.
            $dlg.InitialDirectory = [IO.Path]::GetDirectoryName($target.Path)
            $dlg.FileName = [IO.Path]::GetFileName($target.Path)
            continue
        }
        $savePath = $target.Path
        $fmt = switch ($target.Format) {
            'Jpeg' { [System.Drawing.Imaging.ImageFormat]::Jpeg }
            'Bmp'  { [System.Drawing.Imaging.ImageFormat]::Bmp  }
            default { [System.Drawing.Imaging.ImageFormat]::Png }
        }
        $Bitmap.Save($savePath, $fmt)
        return $savePath
    }
    return $null
}

$script:SnipNativeInitializer = {

# Harmless second attempt. The request that matters is the one at the very top
# of this file, before any UI assembly is loaded; by the time we get here the
# awareness mode has been latched for a long while and this call can only be
# refused. It stays as a belt-and-braces retry for the one case where it could
# still succeed — a host that somehow loaded nothing at all before us — and its
# result is deliberately not recorded, because $script:SnipDpiPerMonitorAware
# was already resolved from what Windows reported back then.
[Native]::SetProcessDpiAwarenessContext([Native]::DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) | Out-Null

$script:SelfWindowHandles = New-Object System.Collections.Generic.List[IntPtr]

$script:ActivePreviewContext = $null

}

function Get-VirtualScreenBounds {
    $vs = [System.Windows.Forms.SystemInformation]::VirtualScreen
    [pscustomobject]@{ X=$vs.X; Y=$vs.Y; Width=$vs.Width; Height=$vs.Height }
}

function Get-SnipPhysicalCursorPosition {
    # Returns $null rather than throwing: every caller has a sane answer for
    # "we do not know where the pointer is".
    [CmdletBinding()]
    param()

    try {
        $point = [Native+POINT]::new()
        if (-not [Native]::GetCursorPos([ref]$point)) { return $null }
        [pscustomobject][ordered]@{ X = [int]$point.X; Y = [int]$point.Y }
    } catch {
        $null
    }
}

function Get-SnipMonitorFriendlyNameMap {
    # Builds a '\\.\DISPLAY1' -> 'DELL U2412M' map from the EDID names Windows
    # already parsed into root\wmi. Getting from a GDI display name to an EDID
    # record takes two hops, because they are keyed on different things:
    #
    #   Screen.DeviceName  \\.\DISPLAY1                  (GDI adapter output)
    #     -> EnumDisplayDevices with the device-interface flag
    #   DeviceID           \\?\DISPLAY#DEL4091#5&1a2b&0&UID4353#{guid}
    #     -> normalize separators
    #   WmiMonitorID       DISPLAY\DEL4091\5&1a2b&0&UID4353_0
    #
    # The whole lookup is best effort. WMI can be disabled, a monitor can report
    # no EDID name, and a virtual / remote display has no EDID at all — in every
    # one of those cases the caller falls back to a positional label, which is
    # strictly better than showing '\\.\DISPLAY3' in a menu.
    #
    # Results are cached against the set of device paths they were built from, so
    # reopening the tray menu is free but plugging a monitor in rebuilds the map.
    # -CachedOnly returns an empty map instead of querying WMI when the cache
    # does not cover these devices.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$DeviceNames,
        [switch]$CachedOnly
    )

    $devicePaths = [ordered]@{}
    foreach ($deviceName in $DeviceNames) {
        $devicePaths[$deviceName] = ''
        try {
            $device = [Native+DISPLAY_DEVICE]::new()
            $device.cb = [Runtime.InteropServices.Marshal]::SizeOf($device)
            if ([Native]::EnumDisplayDevices(
                    $deviceName, 0, [ref]$device,
                    [Native]::EDD_GET_DEVICE_INTERFACE_NAME)) {
                $devicePaths[$deviceName] = [string]$device.DeviceID
            }
        } catch {}
    }

    $cacheKey = ($devicePaths.Values -join '|')
    if ($null -ne $script:SnipMonitorNameCache -and
        [string]$script:SnipMonitorNameCache.Key -ceq $cacheKey) {
        return $script:SnipMonitorNameCache.Map
    }
    if ($CachedOnly) { return @{} }

    $edidNames = @{}
    try {
        foreach ($record in @(Get-CimInstance -Namespace 'root\wmi' `
                -ClassName 'WmiMonitorID' -ErrorAction Stop)) {
            $codes = @($record.UserFriendlyName)
            if ($codes.Count -eq 0) { continue }
            # UserFriendlyName is a UInt16[] of character codes padded with
            # zeroes out to UserFriendlyNameLength; stop at the first zero.
            $builder = [Text.StringBuilder]::new()
            foreach ($code in $codes) {
                $value = [int]$code
                if ($value -le 0) { break }
                [void]$builder.Append([char]$value)
            }
            $name = $builder.ToString().Trim()
            if ([string]::IsNullOrWhiteSpace($name)) { continue }
            $key = Get-SnipMonitorInstanceKey -Value ([string]$record.InstanceName)
            if (-not [string]::IsNullOrWhiteSpace($key) -and -not $edidNames.ContainsKey($key)) {
                $edidNames[$key] = $name
            }
        }
    } catch {}

    $map = @{}
    foreach ($entry in $devicePaths.GetEnumerator()) {
        $key = Get-SnipMonitorInstanceKey -Value ([string]$entry.Value)
        if (-not [string]::IsNullOrWhiteSpace($key) -and $edidNames.ContainsKey($key)) {
            $map[$entry.Key] = $edidNames[$key]
        }
    }
    $script:SnipMonitorNameCache = [pscustomobject]@{ Key = $cacheKey; Map = $map }
    $map
}

$script:SnipCaptureNativeReady = $false

# SnipCaptureNative is compiled with the other native types at the top of the
# file; this only starts its display-change counter, once.
function Initialize-SnipCaptureNative {
    if ($script:SnipCaptureNativeReady) { return }
    if ($null -eq ('SnipCaptureNative' -as [type])) {
        throw "SnipIT's native helpers are not compiled: $script:SnipNativeCompileError"
    }
    [SnipCaptureNative]::WatchDisplayChanges()
    $script:SnipCaptureNativeReady = $true
}

function Get-SnipMonitorDescriptors {
    # One descriptor per monitor, primary first then left to right. -Monitors
    # reuses an enumeration the caller already holds. -SkipNameLookup never
    # waits on WMI for friendly names (the capture path): names already
    # cached are still used.
    [CmdletBinding()]
    param(
        [object[]]$Monitors,
        [switch]$SkipNameLookup
    )

    if ($null -eq $Monitors) {
        Initialize-SnipCaptureNative
        $Monitors = [SnipCaptureNative]::GetMonitors()
    }
    $perMonitorAware = [bool]$script:SnipDpiPerMonitorAware
    $friendlyNames = @{}
    try {
        $friendlyNames = Get-SnipMonitorFriendlyNameMap -CachedOnly:$SkipNameLookup -DeviceNames (
            [string[]]@($Monitors | ForEach-Object { [string]$_.DeviceName }))
    } catch {}

    $descriptors = foreach ($monitor in $Monitors) {
        $dpiX = [double]$monitor.DpiX
        $dpiY = [double]$monitor.DpiY
        # Monitor bounds are virtualized unless the process is per-monitor
        # aware; GetDpiForMonitor never is. Resolve-SnipMonitorDpi keeps the
        # pair in one space.
        $resolvedDpi = Resolve-SnipMonitorDpi -RawDpiX $dpiX -RawDpiY $dpiY `
            -PerMonitorAware $perMonitorAware
        if ($resolvedDpi.Normalized -and -not $script:SnipDpiFallbackLogged -and
            ($dpiX -ne 96 -or $dpiY -ne 96)) {
            $script:SnipDpiFallbackLogged = $true
            Write-SnipDiag -Message (
                ('Process DPI awareness is {0} (thread {1}; Per-Monitor v2 request ' +
                 'granted={2}); monitor bounds are virtualized, so reporting 96 DPI ' +
                 'for every display instead of the true {3}x{4}.') -f
                $script:SnipProcessDpiAwareness, $script:SnipThreadDpiAwareness,
                $script:SnipDpiAwarenessGranted, [int]$dpiX, [int]$dpiY)
        }
        $deviceName = [string]$monitor.DeviceName
        $friendlyName = if ($friendlyNames.ContainsKey($deviceName)) {
            [string]$friendlyNames[$deviceName]
        } else { '' }
        [pscustomobject][ordered]@{
            # Id stays the raw GDI device name: capture resolves a requested
            # display by matching on it, and a friendly name is not unique.
            Id = $deviceName
            DisplayName = $friendlyName
            X = [int]$monitor.X
            Y = [int]$monitor.Y
            Width = [int]$monitor.Width
            Height = [int]$monitor.Height
            WorkX = [int]$monitor.WorkX
            WorkY = [int]$monitor.WorkY
            WorkWidth = [int]$monitor.WorkWidth
            WorkHeight = [int]$monitor.WorkHeight
            DpiX = [double]$resolvedDpi.DpiX
            DpiY = [double]$resolvedDpi.DpiY
            IsPrimary = [bool]$monitor.IsPrimary
        }
    }

    # Primary first, then left-to-right, so the tray's Display submenu matches
    # the physical arrangement instead of GDI enumeration order.
    Sort-SnipMonitorDescriptors -Descriptors ([object[]]@($descriptors))
}

$script:SnipDisplayTopologyCache = $null

function Get-SnipDisplayTopology {
    # The topology captures, the tray's Display menu and the widget read.
    # Building one is milliseconds of PowerShell, plus a WMI query for monitor
    # names, so it is built once and reused while the monitors' device names,
    # bounds, work areas and DPI stay the same. That is checked against a fresh
    # native enumeration on every call (microseconds), so a display change can
    # never leave a capture placed on a stale layout.
    # -SkipNameLookup is for the capture path: it never waits on WMI. A later
    # call without it rebuilds once to add the names.
    # No monitors at all (a disconnected or locked session, a display driver
    # mid-reset) is not an error: the last good topology is reused, or else
    # the primary screen alone stands in, and neither is cached.
    [CmdletBinding()]
    param(
        [switch]$SkipNameLookup,
        [scriptblock]$EnumerateMonitors = { [SnipCaptureNative]::GetMonitors() }
    )

    Initialize-SnipCaptureNative
    $monitors = [SnipCaptureNative+Monitor[]]@(& $EnumerateMonitors)
    $cache = $script:SnipDisplayTopologyCache
    if ($monitors.Count -eq 0) {
        if ($null -ne $cache) { return $cache.Topology }
        $screen = [System.Windows.Forms.Screen]::PrimaryScreen
        $center = [Native+POINT]::new()
        $center.X = [int]($screen.Bounds.Left + [math]::Floor($screen.Bounds.Width / 2))
        $center.Y = [int]($screen.Bounds.Top + [math]::Floor($screen.Bounds.Height / 2))
        [uint32]$dpiX = 96
        [uint32]$dpiY = 96
        try {
            $handle = [Native]::MonitorFromPoint($center, [Native]::MONITOR_DEFAULTTONEAREST)
            if ([Native]::GetDpiForMonitor($handle, [Native]::MDT_EFFECTIVE_DPI,
                    [ref]$dpiX, [ref]$dpiY) -ne 0) { $dpiX = 96; $dpiY = 96 }
        } catch { $dpiX = 96; $dpiY = 96 }
        $primary = [SnipCaptureNative+Monitor]::new()
        $primary.DeviceName = [string]$screen.DeviceName
        $primary.X = $screen.Bounds.X; $primary.Y = $screen.Bounds.Y
        $primary.Width = $screen.Bounds.Width; $primary.Height = $screen.Bounds.Height
        $primary.WorkX = $screen.WorkingArea.X; $primary.WorkY = $screen.WorkingArea.Y
        $primary.WorkWidth = $screen.WorkingArea.Width
        $primary.WorkHeight = $screen.WorkingArea.Height
        $primary.DpiX = $dpiX; $primary.DpiY = $dpiY
        $primary.IsPrimary = $true
        return New-SnipDisplayTopology -MonitorDescriptors @(
            Get-SnipMonitorDescriptors -Monitors @($primary) -SkipNameLookup)
    }
    $key = [SnipCaptureNative]::GetLayoutKey($monitors)
    if ($null -ne $cache -and [string]$cache.Key -ceq $key -and
        ($SkipNameLookup -or $cache.NamesResolved)) {
        return $cache.Topology
    }
    $topology = New-SnipDisplayTopology -MonitorDescriptors @(
        Get-SnipMonitorDescriptors -Monitors $monitors -SkipNameLookup:$SkipNameLookup)
    $script:SnipDisplayTopologyCache = [pscustomobject]@{
        Key = $key
        Topology = $topology
        NamesResolved = -not $SkipNameLookup
    }
    $topology
}

function Register-SelfWindowHandle {
    # Tracks an HWND we own (widget, preview, hotkey form, console) so the
    # capture path can exclude it via Resolve-WindowCaptureTarget and the
    # snapshot path can hide it via Hide-OwnSnipITWindowsForCapture.
    param([IntPtr]$Hwnd)
    if ($Hwnd -eq [IntPtr]::Zero) { return }
    if (-not $script:SelfWindowHandles.Contains($Hwnd)) {
        [void]$script:SelfWindowHandles.Add($Hwnd)
    }
}

function Unregister-SelfWindowHandle {
    param([IntPtr]$Hwnd)
    [void]$script:SelfWindowHandles.Remove($Hwnd)
}

function Hide-OwnSnipITWindowsForCapture {
    # Hides every registered SnipIT-owned hwnd that is currently visible so
    # our widget / preview / etc. don't get baked into a desktop snapshot.
    # Returns the list of hidden hwnds; pass it to
    # Show-OwnSnipITWindowsForCapture to restore them without stealing focus.
    [OutputType([System.Collections.Generic.List[IntPtr]])]
    [CmdletBinding()]
    param(
        [scriptblock]$IsRemote = { Test-SnipRemoteSession },
        [scriptblock]$Flush = { Initialize-SnipCaptureNative; [SnipCaptureNative]::DwmFlush() }
    )

    if ($null -ne $script:ActivePreviewContext -and
        $null -ne $script:ActivePreviewContext.CommandRouter) {
        try { & $script:ActivePreviewContext.CommandRouter.CloseTransientMenus }
        catch { Write-SnipDiag -Message 'Preview transient-menu cleanup failed' -ErrorRecord $_ }
    }
    $hidden = New-Object System.Collections.Generic.List[IntPtr]
    foreach ($h in @($script:SelfWindowHandles)) {
        if ($h -eq [IntPtr]::Zero) { continue }
        if (-not [Native]::IsWindowVisible($h)) { continue }
        if ([Native]::ShowWindow($h, [Native]::SW_HIDE)) { $hidden.Add($h) }
    }
    if ($hidden.Count -gt 0) {
        # The grab reads the desktop DWM composed, so wait for a frame
        # presented without our windows (about one refresh, not a fixed
        # sleep); two in a remote session, where nobody can watch one be
        # enough. Only if DWM cannot be asked, fall back to a short sleep.
        $frames = if (& $IsRemote) { 2 } else { 1 }
        $flushed = $false
        try {
            for ($frame = 0; $frame -lt $frames; $frame++) { $flushed = (& $Flush) -eq 0 }
        } catch { $flushed = $false }
        if (-not $flushed) { Start-Sleep -Milliseconds 80 }
    }
    # Wrap in a single-element array so PowerShell does not unroll the List
    # across the output stream.
    ,$hidden
}

function Show-OwnSnipITWindowsForCapture {
    param($Hidden)
    if (-not $Hidden -or $Hidden.Count -eq 0) { return }
    foreach ($h in $Hidden) {
        # SW_SHOWNA = show without activating, so we don't yank focus from
        # whatever window the user was on while the snapshot ran.
        [void][Native]::ShowWindow([IntPtr]$h, [Native]::SW_SHOWNA)
    }
}

$script:CaptureCoordinator = $null

function New-ScreenBitmap {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [int]$X,
        [Parameter(Mandatory)] [int]$Y,
        [Parameter(Mandatory)] [int]$Width,
        [Parameter(Mandatory)] [int]$Height,
        [scriptblock]$BitmapFactory = {
            param($width,$height,$pixelFormat)
            [System.Drawing.Bitmap]::new($width, $height, $pixelFormat)
        },
        [scriptblock]$GraphicsFactory = {
            param($bitmap)
            [System.Drawing.Graphics]::FromImage($bitmap)
        },
        [scriptblock]$CopyPixels = {
            param($graphics,$x,$y,$width,$height)
            $graphics.CopyFromScreen(
                $x, $y, 0, 0,
                [System.Drawing.Size]::new($width, $height),
                [System.Drawing.CopyPixelOperation]::SourceCopy)
        }
    )

    $bmp = $null
    $graphics = $null
    $captureSucceeded = $false
    $graphicsCleanupFailed = $false
    try {
        $bmp = & $BitmapFactory $Width $Height `
            ([System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
        $graphics = & $GraphicsFactory $bmp
        & $CopyPixels $graphics $X $Y $Width $Height | Out-Null
        $captureSucceeded = $true
    } finally {
        try {
            if ($null -ne $graphics) {
                Invoke-SnipResourceDispose -Resource $graphics
            }
        } catch {
            # A bitmap cannot be transferred when its Graphics cleanup failed.
            $graphicsCleanupFailed = $true
            throw
        } finally {
            if ((-not $captureSucceeded -or $graphicsCleanupFailed) -and
                $null -ne $bmp) {
                Invoke-SnipResourceDispose -Resource $bmp
            }
        }
    }

    return $bmp
}

function Initialize-SnipCaptureWarmup {
    # Pays the one-time costs of the capture path ahead of the first capture,
    # so it is as fast as the fifth, in steps: the display-change watch and
    # the first DWM wait (Native), the display layout a capture reads
    # (Layout), the remote-session probes (RemoteSession), the WPF imaging a
    # capture is handed to the editor with (Imaging), and the WMI monitor
    # names only the tray's Display menu and the widget show (Names). None of
    # them reads a pixel of the screen: grabbing it unasked, even to throw the
    # copy away, is something a security tool can see. -Step runs the ones
    # named, in that order; the idle warm-up runs one per idle moment. Never
    # throws; returns the time each step took.
    [CmdletBinding()]
    param(
        [ValidateSet('Native', 'Layout', 'RemoteSession', 'Imaging', 'Names')]
        [string[]]$Step = @('Native', 'Layout', 'RemoteSession', 'Imaging', 'Names')
    )

    $steps = [ordered]@{
        Native = {
            Initialize-SnipCaptureNative
            [void][SnipCaptureNative]::DwmFlush()
            Show-OwnSnipITWindowsForCapture -Hidden @()
        }
        Layout = { [void](Get-SnipDisplayTopology -SkipNameLookup) }
        RemoteSession = { [void](Test-SnipRemoteSession) }
        # The overlay no longer needs a BitmapSource; only the editor does, so
        # a small bitmap pays the one-time cost without a second full-size copy.
        Imaging = {
            $bitmap = [System.Drawing.Bitmap]::new(64, 64,
                [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
            try { [void](Convert-BitmapToBitmapSource $bitmap) }
            finally { $bitmap.Dispose() }
        }
        Names = { [void](Get-SnipDisplayTopology) }
    }
    $timings = [ordered]@{}
    $stopwatch = [Diagnostics.Stopwatch]::new()
    foreach ($name in $steps.Keys) {
        if ($Step -notcontains $name) { continue }
        $stopwatch.Restart()
        try { & $steps[$name] }
        catch { Write-SnipDiag -Message "Capture warm-up step '$name' failed" -ErrorRecord $_ }
        $timings[$name] = [math]::Round($stopwatch.Elapsed.TotalMilliseconds, 1)
    }
    [pscustomobject]$timings
}

function Initialize-SnipOverlayNative {
    # The native Smart overlay (the C# in $script:SnipOverlayNativeSource) is
    # compiled with every other native type at load; this only confirms it is
    # there, so a failed compile surfaces as one clear error at capture time.
    [CmdletBinding()]
    param()

    if ($null -ne ('SnipOverlaySession' -as [type])) { return }
    throw "SnipIT's native overlay is not compiled: $script:SnipNativeCompileError"
}

function Initialize-SnipOverlayWarmup {
    # Pays the native Smart overlay's one-time costs ahead of the first
    # capture without reading the screen (the session works on an in-memory
    # bitmap and the window walk reads only window rectangles), in steps: the window class and the first z-order walk the hover
    # targets come from (Class), and a hidden, window-less session that copies,
    # darkens, drags and renders a small snapshot, which loads GDI+'s text and
    # imaging paths and the parallel row loops (Session). -Step runs the ones
    # named, in that order; the idle warm-up runs one per idle moment. Shows
    # nothing, creates no window, never throws, and is safe to call again;
    # returns the time each step took.
    [CmdletBinding()]
    param(
        [ValidateSet('Class', 'Session')]
        [string[]]$Step = @('Class', 'Session')
    )

    $steps = [ordered]@{
        Class = {
            Initialize-SnipOverlayNative
            [SnipOverlayNative]::EnsureClass()
            [void][SnipOverlaySession]::SnapshotWindows([IntPtr[]]@())
        }
        Session = {
            Initialize-SnipOverlayNative
            $area = [System.Drawing.Rectangle]::new(0, 0, 400, 300)
            $snapshot = [System.Drawing.Bitmap]::new(400, 300,
                [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
            $session = $null
            try {
                $session = [SnipOverlaySession]::new($snapshot, $area, [string[]]@('warmup'),
                    [System.Drawing.Rectangle[]]@($area), [double[]]@(1.0), $false, $false,
                    (Get-SnipOverlayPalette))
                $session.PointerSource = [Func[System.Drawing.Point]]{ [System.Drawing.Point]::new(10, 10) }
                $session.Start([System.Drawing.Point]::new(10, 10))
                [void]$session.BeginDrag([System.Drawing.Point]::new(10, 10))
                $session.Render(0).Dispose()
                $session.Crop([System.Drawing.Rectangle]::new(0, 0, 8, 8)).Dispose()
            } finally {
                if ($null -ne $session) { $session.Dispose() }
                $snapshot.Dispose()
            }
        }
    }
    $timings = [ordered]@{}
    $stopwatch = [Diagnostics.Stopwatch]::new()
    foreach ($name in $steps.Keys) {
        if ($Step -notcontains $name) { continue }
        $stopwatch.Restart()
        try { & $steps[$name] }
        catch { Write-SnipDiag -Message "Overlay warm-up step '$name' failed" -ErrorRecord $_ }
        $timings[$name] = [math]::Round($stopwatch.Elapsed.TotalMilliseconds, 1)
    }
    [pscustomobject]$timings
}

function Get-SnipOverlayPalette {
    # The overlay's colours as ARGB ints, in the order SnipOverlaySession reads
    # them: Accent, OnAccent, Chrome, Line, Ink, Ink2, Ink3, Raised, Mat, then
    # the High Contrast window and highlight fills. In High Contrast each
    # token takes the system colour the Darkroom resources map it to.
    [CmdletBinding()]
    [OutputType([int[]])]
    param([bool]$HighContrast = $false)

    $resolve = {
        param([string]$Token)
        if ($HighContrast -and $script:SnipDarkroomHighContrastColors.ContainsKey($Token)) {
            $name = $script:SnipDarkroomHighContrastColors[$Token] -replace 'Color$', ''
            return [System.Drawing.SystemColors]::$name.ToArgb()
        }
        $channels = Get-SnipColorChannels -Color $script:SnipDarkroomTokens[$Token]
        [System.Drawing.Color]::FromArgb(255, $channels.R, $channels.G, $channels.B).ToArgb()
    }
    $palette = foreach ($token in 'Accent', 'OnAccent', 'Chrome', 'Line', 'Ink', 'Ink2', 'Ink3', 'Raised', 'Mat') {
        & $resolve $token
    }
    [int[]]@($palette + [System.Drawing.SystemColors]::Window.ToArgb() +
        [System.Drawing.SystemColors]::Highlight.ToArgb())
}

function ConvertTo-SnipOverlayWindowEntries {
    # The hover targets, front to back, as SnipOverlayWindowEntry objects.
    # Accepts the native snapshot as is, or objects with Hwnd, X, Y, Width and
    # Height (the suite's seam).
    [CmdletBinding()]
    param([AllowNull()] [object[]]$Entries)

    $list = [System.Collections.Generic.List[SnipOverlayWindowEntry]]::new()
    foreach ($entry in @($Entries)) {
        if ($null -eq $entry) { continue }
        if ($entry -is [SnipOverlayWindowEntry]) { $list.Add($entry); continue }
        $converted = [SnipOverlayWindowEntry]::new()
        $converted.Hwnd = [IntPtr]$entry.Hwnd
        $converted.Bounds = [System.Drawing.Rectangle]::new([int]$entry.X, [int]$entry.Y,
            [int]$entry.Width, [int]$entry.Height)
        $list.Add($converted)
    }
    , $list.ToArray()
}

function Get-SnipOverlayService {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Services,
        [Parameter(Mandatory)] [string]$Name
    )

    $property = $Services.PSObject.Properties[$Name]
    if ($null -eq $property -or $null -eq $property.Value) {
        throw [ArgumentException]::new(
            "Smart overlay services are missing '$Name'.", 'Services')
    }
    $property.Value
}

function New-SnipOverlayContext {
    # The PowerShell half of one Smart overlay: the decisions that end it
    # (click or drag, valid or not) and the close path. The native session
    # owns pointer, hover, drawing and the per-move work.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Session,
        [Parameter(Mandatory)] $VirtualBounds,
        [Parameter(Mandatory)] [object[]]$MonitorLayouts,
        [Parameter(Mandatory)] $Services,
        [bool]$HighContrast = $false,
        [timespan]$IdleTimeout = ([timespan]::FromSeconds(20)),
        [bool]$RemoteSession = $false
    )

    $context = [pscustomobject][ordered]@{
        Session = $Session
        VirtualBounds = $VirtualBounds
        MonitorLayouts = @($MonitorLayouts)
        Services = $Services
        HighContrast = $HighContrast
        RemoteSession = $RemoteSession
        # Watchdog state. See Test-SnipOverlayIdleTimeout for why both halves
        # are needed before the overlay gives up on itself.
        IdleTimeout = $IdleTimeout
        IdleCancelled = $false
        ClickCandidateBounds = $null
        Selection = $null
        SurfaceResult = 'UserCancelled'
        ErrorRecord = $null
        Closing = $false
        Frame = $null
        Actions = $null
    }

    $readCursor = {
        $point = $context.Session.ReadPointer()
        [pscustomobject][ordered]@{ X=[int]$point.X; Y=[int]$point.Y }
    }.GetNewClosure()
    $close = {
        param(
            [ValidateSet('Completed','UserCancelled','Preempted','Failed','Shutdown')]
            [string]$Result = 'UserCancelled'
        )
        if ($context.Closing) { return }
        $context.Closing = $true
        $context.SurfaceResult = $Result
        if ($Result -ne 'Completed') { $context.Selection = $null }
        try { $context.Session.Close() } catch {}
        if ($null -ne $context.Frame) { $context.Frame.Continue = $false }
    }.GetNewClosure()
    $queuePointer = {
        param($Overlay)
        if ($context.Closing) { return }
        $context.Session.QueueInput()
    }.GetNewClosure()
    $beginDrag = {
        param($Overlay)
        if ($context.Closing) { return }
        $point = & $readCursor
        # The session settles the hover at this exact point before anchoring,
        # so a fast move-down-up commits the window actually under the press.
        $candidate = $context.Session.BeginDrag([System.Drawing.Point]::new($point.X, $point.Y))
        $context.ClickCandidateBounds = if ($candidate.IsEmpty) { $null } else {
            [pscustomobject][ordered]@{
                X=$candidate.X; Y=$candidate.Y; Width=$candidate.Width; Height=$candidate.Height
            }
        }
    }.GetNewClosure()
    $completeDrag = {
        if (-not $context.Session.Dragging -or $context.Closing) { return }
        $context.Session.LastInputUtc = [datetime]::UtcNow
        $point = & $readCursor
        $anchor = $context.Session.Anchor
        $kind = Test-IsClickVsDrag -AnchorX $anchor.X -AnchorY $anchor.Y `
            -CurrentX $point.X -CurrentY $point.Y
        if ($kind -eq 'click') {
            $context.Selection = $context.ClickCandidateBounds
        } else {
            $context.Selection = Get-DragRectangle -AnchorX $anchor.X -AnchorY $anchor.Y `
                -CurrentX $point.X -CurrentY $point.Y
        }
        $context.Session.EndDrag()
        $valid = $null -ne $context.Selection -and
            (Test-CaptureRectValid -Width ([int]$context.Selection.Width) `
                -Height ([int]$context.Selection.Height))
        & $close $(if ($valid) { 'Completed' } else { 'UserCancelled' })
    }.GetNewClosure()
    $cancel = { & $close 'UserCancelled' }.GetNewClosure()
    $fail = {
        param([Exception]$Exception)
        if ($null -eq $context.ErrorRecord) {
            $context.ErrorRecord = [System.Management.Automation.ErrorRecord]::new(
                $Exception, 'SnipOverlayFault',
                [System.Management.Automation.ErrorCategory]::NotSpecified, $null)
        }
        & $close 'Failed'
    }.GetNewClosure()
    $context.Actions = [pscustomobject][ordered]@{
        ReadCursor = $readCursor
        Close = $close
        QueuePointer = $queuePointer
        BeginDrag = $beginDrag
        CompleteDrag = $completeDrag
        Cancel = $cancel
        Fail = $fail
    }

    # The native windows call back into the actions above on press, release,
    # Esc or right-click, a window being closed, and any fault.
    $Session.MouseDown = [Action[int]]{ param($index) & $beginDrag }.GetNewClosure()
    $Session.MouseUp = [Action]{ & $completeDrag }.GetNewClosure()
    $Session.Cancel = [Action]{ & $cancel }.GetNewClosure()
    $Session.CloseRequested = [Action]{ & $cancel }.GetNewClosure()
    $Session.Faulted = [Action[Exception]]{ param($exception) & $fail $exception }.GetNewClosure()
    $context
}

function Invoke-SnipOverlayWatchdog {
    # Runs once a second while the overlay is up (and on every test tick),
    # because "nothing has happened for a while" is exactly the state it exists
    # to notice. Services are looked up optionally: a caller that cannot answer
    # "is an overlay in the foreground?" gets no watchdog rather than a
    # watchdog that guesses.
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    if ($Context.Closing -or $Context.Session.Dragging) { return $false }
    $foregroundProperty = $Context.Services.PSObject.Properties['GetForegroundWindow']
    if ($null -eq $foregroundProperty -or $null -eq $foregroundProperty.Value) {
        return $false
    }
    $nowUtc = [datetime]::UtcNow
    $nowProperty = $Context.Services.PSObject.Properties['GetUtcNow']
    if ($null -ne $nowProperty -and $null -ne $nowProperty.Value) {
        try {
            $nowOutput = @(& $nowProperty.Value)
            if ($nowOutput.Count) { $nowUtc = [datetime]$nowOutput[-1] }
        } catch { return $false }
    }

    $foreground = [IntPtr]::Zero
    try {
        $foregroundOutput = @(& $foregroundProperty.Value)
        if ($foregroundOutput.Count) { $foreground = [IntPtr]$foregroundOutput[-1] }
    } catch { return $false }
    $overlayIsForeground = $false
    foreach ($window in @($Context.Session.Windows)) {
        if ($window.Hwnd -ne [IntPtr]::Zero -and $window.Hwnd -eq $foreground) {
            $overlayIsForeground = $true
            break
        }
    }

    $lastInputUtc = $Context.Session.LastInputUtc
    $shouldCancel = Test-SnipOverlayIdleTimeout -LastInputUtc $lastInputUtc `
        -NowUtc $nowUtc -Timeout $Context.IdleTimeout `
        -OverlayIsForeground $overlayIsForeground
    if (-not $shouldCancel) { return $false }

    $Context.IdleCancelled = $true
    $message = ('Smart overlay self-cancelled: no pointer or key input for {0:n1}s ' +
        'and no overlay window held the foreground.') -f
        ($nowUtc - $lastInputUtc).TotalSeconds
    $diagProperty = $Context.Services.PSObject.Properties['WriteDiagnostic']
    if ($null -ne $diagProperty -and $null -ne $diagProperty.Value) {
        try { & $diagProperty.Value $message | Out-Null } catch {}
    } else {
        try { Write-SnipDiag -Message $message } catch {}
    }
    & $Context.Actions.Close 'UserCancelled' | Out-Null
    $true
}

function Show-SmartOverlaySet {
    [CmdletBinding()]
    param(
        [scriptblock]$OnSurfaceReady,
        $Services,
        [scriptblock]$TestAction,
        [scriptblock]$HideWindows,
        [scriptblock]$RestoreWindows,
        [scriptblock]$CaptureFactory,
        $DisplayTopology,
        [timespan]$IdleTimeout = ([timespan]::FromSeconds(20))
    )

    $snapshot = $null
    $session = $null
    $context = $null
    $watchdog = $null
    $registered = [System.Collections.Generic.List[IntPtr]]::new()
    $overlayServices = $Services
    try {
        if ($null -eq $overlayServices) {
            $overlayServices = [pscustomobject][ordered]@{
                GetMonitorDescriptors = { @(Get-SnipMonitorDescriptors) }
                GetVirtualBounds = { Get-VirtualScreenBounds }
                HideWindows = $HideWindows
                RestoreWindows = $RestoreWindows
                CaptureSnapshot = $CaptureFactory
                GetWindowSnapshot = {
                    param($ownHandles)
                    [SnipOverlaySession]::SnapshotWindows([IntPtr[]]@($ownHandles))
                }
                GetOwnWindowHandles = { @($script:SelfWindowHandles) }
                GetForegroundWindow = { [Native]::GetForegroundWindow() }
                GetUtcNow = { [datetime]::UtcNow }
                WriteDiagnostic = { param($message) Write-SnipDiag -Message $message }
                PositionWindow = {
                    param($hwnd,$layout)
                    if (-not [Native]::SetWindowPos(
                            $hwnd, [Native]::HWND_TOPMOST,
                            [int]$layout.PhysicalX, [int]$layout.PhysicalY,
                            [int]$layout.PhysicalWidth, [int]$layout.PhysicalHeight,
                            [Native]::SWP_NOACTIVATE)) {
                        $nativeError = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
                        throw [ComponentModel.Win32Exception]::new(
                            $nativeError,
                            "SetWindowPos failed for monitor '$($layout.Id)'.")
                    }
                    $true
                }
                RegisterWindow = { param($hwnd) Register-SelfWindowHandle -Hwnd $hwnd }
                UnregisterWindow = { param($hwnd) Unregister-SelfWindowHandle -Hwnd $hwnd }
                HighContrast = [bool][System.Windows.SystemParameters]::HighContrast
                RemoteSession = [bool](Test-SnipRemoteSession)
            }
        }

        $topologyWasSupplied = $null -ne $DisplayTopology
        $requiredServices = @('HideWindows','RestoreWindows','CaptureSnapshot',
            'GetWindowSnapshot','GetOwnWindowHandles','PositionWindow',
            'RegisterWindow','UnregisterWindow','HighContrast')
        if (-not $topologyWasSupplied) {
            $requiredServices = @('GetMonitorDescriptors','GetVirtualBounds') + $requiredServices
        }
        foreach ($name in $requiredServices) {
            [void](Get-SnipOverlayService -Services $overlayServices -Name $name)
        }
        if ($topologyWasSupplied) {
            $layouts = @($DisplayTopology.Layouts)
            $virtualBounds = $DisplayTopology.VirtualPhysicalBounds
        } else {
            $getDescriptors = Get-SnipOverlayService -Services $overlayServices `
                -Name GetMonitorDescriptors
            $descriptors = @(& $getDescriptors)
            $layouts = @(Get-SnipMonitorLayouts -MonitorDescriptors $descriptors)
            $getVirtualBounds = Get-SnipOverlayService -Services $overlayServices `
                -Name GetVirtualBounds
            $virtualOutput = @(& $getVirtualBounds)
            $virtualBounds = if ($virtualOutput.Count) { $virtualOutput[-1] } else { $null }
        }
        if ($null -eq $virtualBounds) {
            throw [InvalidOperationException]::new('Virtual screen bounds are unavailable.')
        }
        Initialize-SnipOverlayNative

        $hide = Get-SnipOverlayService -Services $overlayServices -Name HideWindows
        $restore = Get-SnipOverlayService -Services $overlayServices -Name RestoreWindows
        $capture = Get-SnipOverlayService -Services $overlayServices -Name CaptureSnapshot
        $snapshotWindows = Get-SnipOverlayService -Services $overlayServices -Name GetWindowSnapshot
        $ownHandles = Get-SnipOverlayService -Services $overlayServices -Name GetOwnWindowHandles
        $hidden = & $hide
        try {
            $captureOutput = @(& $capture $virtualBounds)
            $snapshot = if ($captureOutput.Count) { $captureOutput[-1] } else { $null }
            # The hover targets are read with the screen, so the highlight
            # matches the frozen picture rather than whatever moves later.
            $windowEntries = if ($null -ne $snapshot) {
                ConvertTo-SnipOverlayWindowEntries -Entries @(& $snapshotWindows @(& $ownHandles))
            }
        } finally {
            & $restore $hidden | Out-Null
        }
        if ($null -eq $snapshot) {
            throw [InvalidOperationException]::new('Virtual snapshot creation returned null.')
        }
        $highContrast = [bool](Get-SnipOverlayService `
            -Services $overlayServices -Name HighContrast)
        # Optional: injected services that predate remote mode get local mode.
        $remoteProperty = $overlayServices.PSObject.Properties['RemoteSession']
        $remoteSession = $null -ne $remoteProperty -and [bool]$remoteProperty.Value
        [void](Write-SnipOverlaySessionMode -RemoteSession $remoteSession)

        $virtualRectangle = [System.Drawing.Rectangle]::new([int]$virtualBounds.X,
            [int]$virtualBounds.Y, [int]$virtualBounds.Width, [int]$virtualBounds.Height)
        $session = [SnipOverlaySession]::new(
            $(if ($snapshot -is [System.Drawing.Bitmap]) { $snapshot } else { $null }),
            $virtualRectangle,
            [string[]]@($layouts | ForEach-Object { [string]$_.Id }),
            [System.Drawing.Rectangle[]]@($layouts | ForEach-Object {
                [System.Drawing.Rectangle]::new([int]$_.PhysicalX, [int]$_.PhysicalY,
                    [int]$_.PhysicalWidth, [int]$_.PhysicalHeight)
            }),
            [double[]]@($layouts | ForEach-Object { [double]$_.ScaleY }),
            $remoteSession, $highContrast, (Get-SnipOverlayPalette -HighContrast $highContrast))
        $session.SetWindowSnapshot($windowEntries)
        # The session holds its own copy of the pixels; the capture is done with.
        $snapshotToDispose = $snapshot
        $snapshot = $null
        Invoke-SnipResourceDispose -Resource $snapshotToDispose
        $cursorProperty = $overlayServices.PSObject.Properties['GetCursorPosition']
        if ($null -ne $cursorProperty -and $null -ne $cursorProperty.Value) {
            $getCursor = $cursorProperty.Value
            $session.PointerSource = [Func[System.Drawing.Point]]{
                $output = @(& $getCursor)
                $point = if ($output.Count -gt 0) { $output[-1] } else { $null }
                if ($null -eq $point -or $null -eq $point.PSObject.Properties['X'] -or
                    $null -eq $point.PSObject.Properties['Y']) {
                    throw [InvalidOperationException]::new(
                        'GetCursorPosition returned no physical point.')
                }
                [System.Drawing.Point]::new([int]$point.X, [int]$point.Y)
            }.GetNewClosure()
        }

        $context = New-SnipOverlayContext -Session $session -VirtualBounds $virtualBounds `
            -MonitorLayouts $layouts -Services $overlayServices `
            -HighContrast $highContrast -IdleTimeout $IdleTimeout `
            -RemoteSession $remoteSession
        $surface = [pscustomobject][ordered]@{
            Kind = 'Selecting'
            Context = $context
            Session = $session
            Close = {
                param([string]$result)
                & $context.Actions.Close $result
            }.GetNewClosure()
        }
        $showSurface = $true
        if ($OnSurfaceReady) {
            $readyOutput = @(& $OnSurfaceReady $surface)
            $readyValue = if ($readyOutput.Count) { $readyOutput[-1] } else { $null }
            if ($readyValue -is [bool] -and -not $readyValue) { $showSurface = $false }
        }

        if ($showSurface -and -not $context.Closing) {
            # Created here, under the calling thread's DPI context, so the
            # physical bounds mean the same thing they meant to the topology.
            $session.CreateWindows()
            $register = Get-SnipOverlayService -Services $overlayServices -Name RegisterWindow
            $position = Get-SnipOverlayService -Services $overlayServices -Name PositionWindow
            for ($index = 0; $index -lt $session.Windows.Length; $index++) {
                $hwnd = $session.Windows[$index].Hwnd
                $registered.Add($hwnd)
                & $register $hwnd | Out-Null
                $positioned = @(& $position $hwnd $layouts[$index])
                if ($positioned.Count -gt 0 -and $positioned[-1] -is [bool] -and -not $positioned[-1]) {
                    throw [InvalidOperationException]::new(
                        "SetWindowPos failed for monitor '$($layouts[$index].Id)'.")
                }
            }
            $session.Start($session.ReadPointer())

            if ($TestAction) {
                # The windows exist but stay hidden: the suite drives the
                # session through the kit and reads what it would draw.
                $kit = [pscustomobject][ordered]@{
                    Context = $context
                    Session = $session
                    Windows = @($session.Windows)
                    QueuePointer = $context.Actions.QueuePointer
                    BeginDrag = $context.Actions.BeginDrag
                    CompleteDrag = $context.Actions.CompleteDrag
                    Cancel = $context.Actions.Cancel
                    Close = $context.Actions.Close
                    RenderTick = {
                        if ($context.Closing) { return }
                        if (Invoke-SnipOverlayWatchdog -Context $context) { return }
                        [void]$session.Flush()
                    }.GetNewClosure()
                }
                & $TestAction $kit | Out-Null
                if (-not $context.Closing) { & $context.Actions.Cancel | Out-Null }
            } else {
                # Every overlay is shown modelessly and the wait is a nested
                # dispatcher frame, which also pumps the native windows'
                # messages. Close ends the frame.
                $context.Frame = [System.Windows.Threading.DispatcherFrame]::new()
                $watchdog = [System.Windows.Threading.DispatcherTimer]::new()
                $watchdog.Interval = [timespan]::FromSeconds(1)
                $watchdog.Add_Tick({
                    try { [void](Invoke-SnipOverlayWatchdog -Context $context) }
                    catch { & $context.Actions.Fail $_.Exception }
                }.GetNewClosure())
                # While the frame runs, the session crash handler leaves UI
                # exceptions unhandled so they unwind into this function's
                # catch and fail the capture cleanly.
                $script:SnipOverlaySessionDepth++
                try {
                    $focus = [math]::Max(0, $session.FocusIndex)
                    $session.Show($focus)
                    $watchdog.Start()
                    if (-not $context.Closing) {
                        [System.Windows.Threading.Dispatcher]::PushFrame($context.Frame)
                    }
                } finally {
                    $script:SnipOverlaySessionDepth = [math]::Max(0, $script:SnipOverlaySessionDepth - 1)
                    $watchdog.Stop()
                }
            }
        }
        if ($null -ne $session.Fault -and $null -eq $context.ErrorRecord) {
            & $context.Actions.Fail $session.Fault
            $context.SurfaceResult = 'Failed'
        }

        if ($context.SurfaceResult -eq 'Completed') {
            $validSelection = $null -ne $context.Selection
            if ($validSelection) {
                foreach ($propertyName in 'X','Y','Width','Height') {
                    if ($null -eq $context.Selection.PSObject.Properties[$propertyName]) {
                        $validSelection = $false
                        break
                    }
                }
            }
            if ($validSelection) {
                try {
                    $selection = [pscustomobject][ordered]@{
                        X = [int][math]::Round([double]$context.Selection.X, 0,
                            [MidpointRounding]::AwayFromZero)
                        Y = [int][math]::Round([double]$context.Selection.Y, 0,
                            [MidpointRounding]::AwayFromZero)
                        Width = [int][math]::Round([double]$context.Selection.Width, 0,
                            [MidpointRounding]::AwayFromZero)
                        Height = [int][math]::Round([double]$context.Selection.Height, 0,
                            [MidpointRounding]::AwayFromZero)
                    }
                    $validSelection = Test-CaptureRectValid `
                        -Width $selection.Width -Height $selection.Height
                } catch {
                    $validSelection = $false
                }
            }
            if (-not $validSelection) {
                $context.SurfaceResult = 'UserCancelled'
                $selection = $null
            }
        } else {
            $selection = $null
        }
        # Crop the frozen snapshot the user actually selected on. Re-grabbing
        # the live screen after the overlays close loses menus and tooltips
        # that were open in the snapshot and can catch the overlay mid-teardown.
        $croppedBitmap = $null
        if ($null -ne $selection -and $session.HasPixels) {
            $cropRectangle = Get-SnipSnapshotCropRectangle -Selection $selection `
                -VirtualBounds $virtualBounds `
                -SnapshotWidth $virtualRectangle.Width -SnapshotHeight $virtualRectangle.Height
            if ($null -ne $cropRectangle) {
                $croppedBitmap = $session.Crop([System.Drawing.Rectangle]::new(
                    [int]$cropRectangle.X, [int]$cropRectangle.Y,
                    [int]$cropRectangle.Width, [int]$cropRectangle.Height))
                $selection = [pscustomobject][ordered]@{
                    X = $cropRectangle.ScreenX
                    Y = $cropRectangle.ScreenY
                    Width = $cropRectangle.Width
                    Height = $cropRectangle.Height
                }
            }
        }
        [pscustomobject][ordered]@{
            Result = $context.SurfaceResult
            Selection = $selection
            Bitmap = $croppedBitmap
            ErrorRecord = $context.ErrorRecord
        }
    } catch {
        [pscustomobject][ordered]@{
            Result = 'Failed'
            Selection = $null
            Bitmap = $null
            ErrorRecord = $_
        }
    } finally {
        if ($null -ne $watchdog) { try { $watchdog.Stop() } catch {} }
        if ($null -ne $session) {
            try { $session.Close() } catch {}
            if ($registered.Count -gt 0) {
                try {
                    $unregister = Get-SnipOverlayService -Services $overlayServices `
                        -Name UnregisterWindow
                    foreach ($hwnd in $registered) {
                        try { & $unregister $hwnd | Out-Null } catch {}
                    }
                } catch {}
            }
            try { $session.Dispose() } catch {}
        }
        if ($null -ne $snapshot) {
            try { Invoke-SnipResourceDispose -Resource $snapshot } catch {}
        }
    }
}

function Show-SmartOverlay {
    [CmdletBinding()]
    param(
        [scriptblock]$OnSurfaceReady,
        $Services,
        [scriptblock]$TestAction,
        [scriptblock]$HideWindows = { Hide-OwnSnipITWindowsForCapture },
        [scriptblock]$RestoreWindows = {
            param($hidden)
            Show-OwnSnipITWindowsForCapture -Hidden $hidden
        },
        [scriptblock]$CaptureFactory = {
            param($bounds)
            New-ScreenBitmap -X $bounds.X -Y $bounds.Y `
                -Width $bounds.Width -Height $bounds.Height
        },
        $DisplayTopology,
        [timespan]$IdleTimeout = ([timespan]::FromSeconds(20))
    )

    Show-SmartOverlaySet -OnSurfaceReady $OnSurfaceReady `
        -Services $Services -TestAction $TestAction `
        -HideWindows $HideWindows -RestoreWindows $RestoreWindows `
        -CaptureFactory $CaptureFactory `
        -DisplayTopology $DisplayTopology -IdleTimeout $IdleTimeout
}

function New-SnipRuntimeCaptureServices {
    [CmdletBinding()]
    param(
        [scriptblock]$SmartOverlay = {
            param($onSurfaceReady,$coordinator,$request,$displayTopology)
            Show-SmartOverlay -OnSurfaceReady $onSurfaceReady `
                -DisplayTopology $displayTopology
        },
        [scriptblock]$GetMonitorDescriptors,
        [scriptblock]$GetVirtualBounds = { Get-VirtualScreenBounds },
        [scriptblock]$GetTopology,
        [scriptblock]$ResolveWindow = {
            $foreground = [Native]::GetForegroundWindow()
            # The widget button or tray menu that asked for this capture owns
            # the foreground now, so fall back to the last window the user was
            # on that SnipIT does not own.
            $trackerAvailable = $null -ne ('SnipForegroundTracker' -as [type])
            $fallback = if ($trackerAvailable) {
                [SnipForegroundTracker]::GetLastExternalWindow()
            } else { [IntPtr]::Zero }
            $foregroundIsSelf = $trackerAvailable -and
                [SnipForegroundTracker]::IsOwnProcessWindow($foreground)
            $target = Resolve-WindowCaptureTarget -ForegroundHwnd $foreground `
                -SelfWindowHandles $script:SelfWindowHandles `
                -FallbackHwnd $fallback -ForegroundIsSelf:$foregroundIsSelf
            if ($null -eq $target) { return $null }

            $bounds = New-Object Native+RECT
            $gotBounds = ([Native]::DwmGetWindowAttribute(
                $target, [Native]::DWMWA_EXTENDED_FRAME_BOUNDS, [ref]$bounds, 16) -eq 0)
            if (-not $gotBounds) {
                $gotBounds = [Native]::GetWindowRect($target, [ref]$bounds)
            }
            $width = $bounds.Right - $bounds.Left
            $height = $bounds.Bottom - $bounds.Top
            if (-not $gotBounds -or $width -le 0 -or $height -le 0) {
                return $null
            }
            [pscustomobject][ordered]@{
                Hwnd = $target
                X = $bounds.Left
                Y = $bounds.Top
                Width = $width
                Height = $height
            }
        },
        [scriptblock]$HideWindows = { Hide-OwnSnipITWindowsForCapture },
        [scriptblock]$RestoreWindows = {
            param($hidden)
            Show-OwnSnipITWindowsForCapture -Hidden $hidden
        },
        [scriptblock]$CaptureRectangle = {
            param($bounds)
            New-ScreenBitmap -X $bounds.X -Y $bounds.Y `
                -Width $bounds.Width -Height $bounds.Height
        },
        [scriptblock]$NotifyFailure = {
            param($message)
            try {
                if ($null -ne $script:tray) {
                    $script:tray.BalloonTipTitle = 'SnipIT'
                    $script:tray.BalloonTipText = [string]$message
                    $script:tray.ShowBalloonTip(3000)
                }
            } catch {}
        }
    )

    $smartOverlayForCapture = $SmartOverlay
    $getMonitorDescriptorsForCapture = $GetMonitorDescriptors
    $getVirtualBoundsForCapture = $GetVirtualBounds
    $getTopologyForCapture = $GetTopology
    $resolveWindowForCapture = $ResolveWindow
    $hideWindowsForCapture = $HideWindows
    $restoreWindowsForCapture = $RestoreWindows
    $captureRectangleForCapture = $CaptureRectangle
    $notifyFailureForCapture = $NotifyFailure
    $useInjectedDescriptors = $PSBoundParameters.ContainsKey('GetMonitorDescriptors')
    $useCompatibilityVirtualBounds = $PSBoundParameters.ContainsKey('GetVirtualBounds') -and
        -not $PSBoundParameters.ContainsKey('GetMonitorDescriptors') -and
        -not $PSBoundParameters.ContainsKey('GetTopology')
    $resolveTopology = {
        if ($null -ne $getTopologyForCapture) {
            $output = @(& $getTopologyForCapture)
            $topology = if ($output.Count) { $output[-1] } else { $null }
        } elseif ($useCompatibilityVirtualBounds) {
            $boundsOutput = @(& $getVirtualBoundsForCapture)
            $bounds = if ($boundsOutput.Count) { $boundsOutput[-1] } else { $null }
            if ($null -eq $bounds) {
                throw [InvalidOperationException]::new('Virtual screen bounds are unavailable.')
            }
            $topology = New-SnipDisplayTopology -MonitorDescriptors @(
                [pscustomobject][ordered]@{
                    Id='virtual-screen'; X=[int]$bounds.X; Y=[int]$bounds.Y
                    Width=[int]$bounds.Width; Height=[int]$bounds.Height
                    WorkX=[int]$bounds.X; WorkY=[int]$bounds.Y
                    WorkWidth=[int]$bounds.Width; WorkHeight=[int]$bounds.Height
                    DpiX=96.0; DpiY=96.0; IsPrimary=$true
                }
            )
        } elseif ($useInjectedDescriptors) {
            $descriptors = @(& $getMonitorDescriptorsForCapture)
            $topology = New-SnipDisplayTopology -MonitorDescriptors $descriptors
        } else {
            $topology = Get-SnipDisplayTopology -SkipNameLookup
        }
        foreach ($propertyName in 'Descriptors','Layouts','VirtualPhysicalBounds','Fingerprint') {
            if ($null -eq $topology -or $null -eq $topology.PSObject.Properties[$propertyName]) {
                throw [InvalidOperationException]::new(
                    "Display topology is missing '$propertyName'.")
            }
        }
        $topology
    }.GetNewClosure()
    $newCaptureFailure = {
        param([string]$message,[string]$errorId)
        & $notifyFailureForCapture $message | Out-Null
        $exception = [InvalidOperationException]::new($message)
        [pscustomobject][ordered]@{
            Result='Failed'
            Bitmap=$null
            ErrorRecord=[Management.Automation.ErrorRecord]::new(
                $exception, $errorId,
                [Management.Automation.ErrorCategory]::InvalidOperation, $null)
        }
    }.GetNewClosure()
    $captureBounds = {
        param($bounds,$displayTopology)
        $hidden = & $hideWindowsForCapture
        try {
            $captured = & $captureRectangleForCapture $bounds
            if ($captured -is [System.Drawing.Image]) {
                $captured.Tag = [pscustomobject][ordered]@{
                    X=[int]$bounds.X; Y=[int]$bounds.Y
                    Width=[int]$bounds.Width; Height=[int]$bounds.Height
                    DisplayTopology=$displayTopology
                }
            }
            $captured
        } finally {
            & $restoreWindowsForCapture $hidden | Out-Null
        }
    }.GetNewClosure()

    $fullCapture = {
        param($coordinator,$request)
        $topology = & $resolveTopology
        & $captureBounds $topology.VirtualPhysicalBounds $topology
    }.GetNewClosure()

    $windowCapture = {
        param($coordinator,$request)
        $topology = & $resolveTopology
        # Foreground HWND and bounds are deliberately resolved for every fresh
        # Window request, immediately before that request's snapshot.
        $descriptor = & $resolveWindowForCapture
        $validDescriptor = $null -ne $descriptor
        $captureDescriptor = $null
        if ($validDescriptor) {
            foreach ($propertyName in 'X','Y','Width','Height') {
                if ($null -eq $descriptor.PSObject.Properties[$propertyName]) {
                    $validDescriptor = $false
                    break
                }
            }
        }
        if ($validDescriptor) {
            try {
                $x = [int]$descriptor.X
                $y = [int]$descriptor.Y
                $width = [int]$descriptor.Width
                $height = [int]$descriptor.Height
                $validDescriptor = ($width -gt 0 -and $height -gt 0)
                if ($validDescriptor) {
                    $hwndProperty = $descriptor.PSObject.Properties['Hwnd']
                    $captureDescriptor = [pscustomobject][ordered]@{
                        Hwnd = if ($null -ne $hwndProperty) { $hwndProperty.Value } else { $null }
                        X = $x
                        Y = $y
                        Width = $width
                        Height = $height
                    }
                }
            } catch {
                $validDescriptor = $false
            }
        }
        if (-not $validDescriptor) {
            return (& $newCaptureFailure 'No capturable active window' `
                'SnipIT.NoCapturableActiveWindow')
        }
        & $captureBounds $captureDescriptor $topology
    }.GetNewClosure()

    $displayCapture = {
        param($coordinator,$request)
        $topology = & $resolveTopology
        $monitorId = [string]$request.MonitorId
        $layout = @($topology.Layouts | Where-Object {
            [string]$_.Id -ceq $monitorId
        } | Select-Object -First 1)
        if ($layout.Count -eq 0) {
            return (& $newCaptureFailure `
                "Display '$monitorId' is no longer available" `
                'SnipIT.DisplayNoLongerAvailable')
        }
        $bounds = [pscustomobject][ordered]@{
            X=[int]$layout[0].PhysicalX
            Y=[int]$layout[0].PhysicalY
            Width=[int]$layout[0].PhysicalWidth
            Height=[int]$layout[0].PhysicalHeight
        }
        & $captureBounds $bounds $topology
    }.GetNewClosure()

    $smartCapture = {
        param($coordinator,$request)
        # One read: Get-SnipDisplayTopology checks the cached layout against
        # the live monitors on every call.
        $topology = & $resolveTopology
        $surfaceContext = [pscustomobject]@{
            Coordinator = $coordinator
            Request = $request
        }
        $surfaceReady = {
            param($surface)
            $owner = $surfaceContext.Coordinator

            if ($owner.ShutdownRequested -or $owner.Phase -eq 'ShuttingDown') {
                $owner.ActiveSurface = $surface
                $owner.SurfaceCloseRequested = $false
                $owner.Phase = 'ShuttingDown'
                Close-SnipActiveSurface -Coordinator $owner -Result Shutdown | Out-Null
                return $false
            }

            if ($null -ne $owner.PendingRequest -or
                $null -eq $owner.ActiveRequest -or
                $owner.ActiveRequest.Id -ne $surfaceContext.Request.Id) {
                # Register only long enough to close the stale surface.  Its
                # transaction never exposes Selecting.
                $owner.ActiveSurface = $surface
                $owner.SurfaceCloseRequested = $false
                Close-SnipActiveSurface -Coordinator $owner -Result Preempted | Out-Null
                return $false
            }

            # The current request publishes its closable surface and Selecting
            # atomically on this UI-thread callback.
            $owner.ActiveSurface = $surface
            $owner.SurfaceCloseRequested = $false
            $owner.Phase = 'Selecting'
            return $true
        }.GetNewClosure()
        $overlayOutput = @(& $smartOverlayForCapture $surfaceReady $coordinator $request $topology)
        $overlayResult = if ($overlayOutput.Count) { $overlayOutput[-1] } else { $null }
        if ($null -eq $overlayResult) {
            return [pscustomobject][ordered]@{
                Result='UserCancelled'; Bitmap=$null; ErrorRecord=$null
            }
        }
        $resultProperty = $overlayResult.PSObject.Properties['Result']
        $resultName = if ($null -ne $resultProperty) {
            [string]$resultProperty.Value
        } else {
            'UserCancelled'
        }
        $overlayBitmapProperty = $overlayResult.PSObject.Properties['Bitmap']
        $overlayBitmap = if ($null -ne $overlayBitmapProperty -and
            $overlayBitmapProperty.Value -is [System.Drawing.Image]) {
            $overlayBitmapProperty.Value
        } else { $null }
        if ($resultName -ne 'Completed') {
            if ($null -ne $overlayBitmap) {
                try { $overlayBitmap.Dispose() } catch {}
                $overlayResult.Bitmap = $null
            }
            return $overlayResult
        }

        $selectionProperty = $overlayResult.PSObject.Properties['Selection']
        $selection = if ($null -ne $selectionProperty) {
            $selectionProperty.Value
        } else {
            $null
        }
        $validSelection = $null -ne $selection
        if ($validSelection) {
            foreach ($propertyName in 'X','Y','Width','Height') {
                if ($null -eq $selection.PSObject.Properties[$propertyName]) {
                    $validSelection = $false
                    break
                }
            }
        }
        if ($validSelection) {
            try {
                $selectionBounds = [pscustomobject][ordered]@{
                    X = [int]$selection.X
                    Y = [int]$selection.Y
                    Width = [int]$selection.Width
                    Height = [int]$selection.Height
                }
                $validSelection = Test-CaptureRectValid `
                    -Width $selectionBounds.Width -Height $selectionBounds.Height
            } catch {
                $validSelection = $false
            }
        }
        if (-not $validSelection) {
            if ($null -ne $overlayBitmap) { try { $overlayBitmap.Dispose() } catch {} }
            return [pscustomobject][ordered]@{
                Result='UserCancelled'; Bitmap=$null; ErrorRecord=$null
            }
        }

        if ($null -ne $overlayBitmap) {
            # The overlay already cropped its frozen snapshot: that is exactly
            # what the user saw and selected on, so hand it on unchanged.
            $overlayBitmap.Tag = [pscustomobject][ordered]@{
                X=$selectionBounds.X; Y=$selectionBounds.Y
                Width=$selectionBounds.Width; Height=$selectionBounds.Height
                DisplayTopology=$topology
            }
            return $overlayBitmap
        }

        # An overlay that returns only physical geometry (no snapshot crop)
        # falls back to a fresh capture after all overlay HWNDs close.
        & $captureBounds $selectionBounds $topology
    }.GetNewClosure()

    $preview = {
        param($bitmap,$accept,$coordinator,$request)
        $coordinatorForPreview = $coordinator
        $surfaceReady = {
            param($surface)
            $coordinatorForPreview.ActiveSurface = $surface
            $coordinatorForPreview.PreviewWindow = $surface.Window
            $coordinatorForPreview.SurfaceCloseRequested = $false
        }.GetNewClosure()
        $newSnip = {
            Request-SnipCapture -Coordinator $coordinatorForPreview `
                -Mode Smart -Source PreviewNew | Out-Null
        }.GetNewClosure()
        $outputStarting = {
            param($kind)
            if ($coordinatorForPreview.Phase -eq 'Previewing') {
                $coordinatorForPreview.Phase = 'Completing'
            }
        }.GetNewClosure()
        $outputCompleted = {
            param($kind,$success)
            $result = if ($success) { 'Completed' } else { 'UserCancelled' }
            $operation = switch ($kind) {
                'CopyAndClose' { 'Copy' }
                'CopyKeepOpen' { 'CopyKeepOpen' }
                default { 'Save' }
            }
            Complete-SnipSurface -Coordinator $coordinatorForPreview `
                -Result $result -Operation $operation | Out-Null
        }.GetNewClosure()
        $tag = if ($bitmap -is [System.Drawing.Image]) { $bitmap.Tag } else { $null }
        $displayTopology = if ($null -ne $tag -and
            $null -ne $tag.PSObject.Properties['DisplayTopology']) {
            $tag.DisplayTopology
        } else { $null }
        $settingsProperty = if ($null -ne $coordinatorForPreview) {
            $coordinatorForPreview.PSObject.Properties['Settings']
        } else { $null }
        $previewSettings = if ($null -ne $settingsProperty -and $null -ne $settingsProperty.Value) {
            $settingsProperty.Value
        } else { $script:Settings }
        Show-PreviewWindow -Bitmap $bitmap -DisplayTopology $displayTopology `
            -Settings $previewSettings `
            -OnOwnershipAccepted $accept `
            -OnSurfaceReady $surfaceReady `
            -OnNewSnip $newSnip `
            -OnOutputStarting $outputStarting `
            -OnOutputCompleted $outputCompleted
    }.GetNewClosure()

    $startDelay = {
        param($delay,$callback,$request,$coordinator)
        $timer = New-Object System.Windows.Forms.Timer
        $timer.Interval = [math]::Max(1, [int][math]::Ceiling($delay.TotalMilliseconds))
        $timer.Add_Tick({
            $timer.Stop()
            # The timer continuation re-enters the one public request API;
            # Request-SnipCapture owns cancellation and disposal of this timer.
            & $callback
        }.GetNewClosure())
        $timer.Start()
        $timer
    }.GetNewClosure()

    $cancelDelay = {
        param($timer)
        try { $timer.Stop() } finally { $timer.Dispose() }
    }

    [pscustomobject]@{
        SmartCapture = $smartCapture
        FullCapture = $fullCapture
        WindowCapture = $windowCapture
        DisplayCapture = $displayCapture
        Preview = $preview
        StartDelay = $startDelay
        CancelDelay = $cancelDelay
    }
}


function New-SnipPreviewContext {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [System.Drawing.Bitmap]$Bitmap,
        [System.Windows.Media.Imaging.BitmapSource]$BitmapSource,
        $CaptureBounds,
        [object[]]$MonitorDescriptors,
        $DisplayTopology,
        $Settings = $script:Settings,
        [scriptblock]$RegisterWindow = { param($hwnd) Register-SelfWindowHandle -Hwnd $hwnd },
        [scriptblock]$UnregisterWindow = { param($hwnd) Unregister-SelfWindowHandle -Hwnd $hwnd },
        # Only consulted for captures that span most of several monitors, where
        # "the monitor the capture is on" has no answer and the pointer's
        # display is the best stand-in for where the user is looking.
        [scriptblock]$GetPointerPosition = { Get-SnipPhysicalCursorPosition },
        [scriptblock]$SetWindowPosition = {
            param($hwnd, $bounds)
            [Native]::SetWindowPos(
                $hwnd, [IntPtr]::Zero,
                [int]$bounds.X, [int]$bounds.Y,
                [int]$bounds.Width, [int]$bounds.Height,
                [Native]::SWP_NOZORDER -bor [Native]::SWP_NOACTIVATE)
        }
    )

    if ($null -ne $DisplayTopology) {
        $MonitorDescriptors = @($DisplayTopology.Descriptors)
    } elseif ($null -eq $MonitorDescriptors -or $MonitorDescriptors.Count -eq 0) {
        $MonitorDescriptors = @(Get-SnipMonitorDescriptors)
    }
    if ($null -eq $BitmapSource) {
        $BitmapSource = Convert-BitmapToBitmapSource $Bitmap
    }
    if (-not $BitmapSource.IsFrozen -and $BitmapSource.CanFreeze) {
        $BitmapSource.Freeze()
    }
    if ($null -eq $CaptureBounds) {
        $tag = $Bitmap.Tag
        if ($null -ne $tag -and
            $null -ne $tag.PSObject.Properties['X'] -and
            $null -ne $tag.PSObject.Properties['Y'] -and
            $null -ne $tag.PSObject.Properties['Width'] -and
            $null -ne $tag.PSObject.Properties['Height']) {
            $CaptureBounds = $tag
        } elseif ($MonitorDescriptors.Count -gt 0) {
            $fallback = @($MonitorDescriptors | Where-Object IsPrimary | Select-Object -First 1)
            if ($fallback.Count -eq 0) { $fallback = @($MonitorDescriptors[0]) }
            $CaptureBounds = [pscustomobject]@{
                X = [double]$fallback[0].X
                Y = [double]$fallback[0].Y
                Width = [double]$fallback[0].Width
                Height = [double]$fallback[0].Height
            }
        } else {
            $CaptureBounds = [pscustomobject]@{ X=0; Y=0; Width=$Bitmap.Width; Height=$Bitmap.Height }
        }
    }

    $topology = if ($null -ne $DisplayTopology) {
        $DisplayTopology
    } else {
        New-SnipDisplayTopology -MonitorDescriptors $MonitorDescriptors
    }
    # A pointer we cannot read is not a failure — placement falls back to the
    # primary monitor on its own — so never let it take the capture down.
    $pointerPosition = $null
    try {
        $pointerOutput = @(& $GetPointerPosition)
        if ($pointerOutput.Count) { $pointerPosition = $pointerOutput[-1] }
    } catch {
        $pointerPosition = $null
    }
    $placement = Get-SnipPreviewPlacement `
        -CaptureBounds $CaptureBounds -Topology $topology `
        -PointerPhysicalPosition $pointerPosition
    $presentationState = New-SnipPresentationState `
        -ViewportWidth $placement.InitialBounds.Width `
        -ViewportHeight $placement.InitialBounds.Height `
        -CaptureBounds $CaptureBounds
    $topologyResult = Invoke-SnipPresentationIntent `
        -State $presentationState `
        -Intent ([pscustomobject]@{
            Type = 'UpdateDisplayTopology'
            DisplayTopology = $topology
        })
    $presentationState = $topologyResult.State
    $placementEffect = @($topologyResult.Effects |
        Where-Object Name -eq 'ApplyPlacement' | Select-Object -First 1)[0]

    [pscustomobject][ordered]@{
        Bitmap = $Bitmap
        BitmapSource = $BitmapSource
        Annotations = [System.Collections.ArrayList]::new()
        SelectedAnnotationId = $null
        CropRectangle = $null
        Draft = $null
        Interaction = $null
        AnnotationDraftClearCount = 0
        UndoStack = [System.Collections.Stack]::new()
        RedoStack = [System.Collections.Stack]::new()
        PresentationState = $presentationState
        ActiveTool = 'Select'
        # Per-tool property-row state. Width/Opacity/Fill back the contextual row's
        # editors so the row reports a real value instead of a bare caption.
        ToolProperties = [ordered]@{
            Select = [pscustomobject]@{ Width=3.0; Opacity=1.0; Fill=$false }
            Crop = [pscustomobject]@{ Preset='Free'; Width=3.0; Opacity=1.0; Fill=$false }
            Pen = [pscustomobject]@{ Width=3.0; Opacity=1.0; Fill=$false }
            Highlight = [pscustomobject]@{ Width=1.5; Opacity=0.5; Fill=$true }
            ArrowLine = [pscustomobject]@{ Width=4.0; Opacity=1.0; Fill=$false }
            RectangleEllipse = [pscustomobject]@{ Width=3.0; Opacity=1.0; Fill=$false }
            Text = [pscustomobject]@{
                Width=3.0; Opacity=1.0; Fill=$false
                FontSize=18.0; Weight='Semibold'; Background=$false
            }
            Steps = [pscustomobject]@{ Width=3.0; Opacity=1.0; Fill=$false }
            # Width doubles as the obscure strength: Get-SnipObscureMetrics turns
            # it into a mosaic block size and a blur radius.
            BlurPixelate = [pscustomobject]@{ Width=3.0; Opacity=1.0; Fill=$false }
        }
        # Mirrors the editor's active annotation colour so the property row's
        # swatch can paint it without reaching into Show-PreviewWindow locals.
        ActiveColor = $script:SnipMarkDefaultColor
        ActiveColorHex = ('#FF' + $script:SnipMarkSwatches[$script:SnipMarkDefaultColor].TrimStart('#'))
        CaptureBounds = $CaptureBounds
        CaptureMonitor = $placement.CaptureMonitor
        InitialBounds = $placement.InitialBounds
        InitialPhysicalBounds = $placement.InitialPhysicalBounds
        Settings = $Settings
        RegisterWindow = $RegisterWindow
        UnregisterWindow = $UnregisterWindow
        SetWindowPosition = $SetWindowPosition
        GetKeyboardModifiers = { [System.Windows.Input.Keyboard]::Modifiers }
        ClipboardSetter = { param($image) [System.Windows.Clipboard]::SetImage($image) }
        SaveBitmap = { param($image) Save-CaptureToFile -Bitmap $image -Settings $Settings }.GetNewClosure()
        RetryDelay = { param($milliseconds) [System.Threading.Thread]::Sleep($milliseconds) }
        PlacementState = [pscustomobject]@{
            HandlersAttached=$false
            IsApplied=$false
            Effect=$placementEffect
        }
        Window = $null
        Chrome = $null
        Shell = $null
        EditorState = $null
        PropertyControls = [ordered]@{}
        PropertyBindings = [System.Collections.ArrayList]::new()
        PropertySections = @{}
        SelectCropPreset = $null
        ApplySplitSubtype = $null
        PlaceStep = $null
        ApplyCrop = $null
        ResetCrop = $null
        CancelDraft = $null
        DeleteSelection = $null
        DuplicateSelection = $null
        EditingProperty = $false
        ApplySelectionProperty = $null
        ActivePropertyTool = 'Select'
        ToolMetadata = [ordered]@{
            Select=[pscustomobject]@{ Icon='↖'; DisplayName='Select' }
            Crop=[pscustomobject]@{ Icon='⌗'; DisplayName='Crop' }
            Pen=[pscustomobject]@{ Icon='✎'; DisplayName='Pen' }
            Highlight=[pscustomobject]@{ Icon='▰'; DisplayName='Highlight' }
            ArrowLine=[pscustomobject]@{ Icon='↗'; DisplayName='Arrow/Line' }
            RectangleEllipse=[pscustomobject]@{ Icon='□'; DisplayName='Rectangle/Ellipse' }
            Text=[pscustomobject]@{ Icon='T'; DisplayName='Text' }
            Steps=[pscustomobject]@{ Icon='①'; DisplayName='Steps' }
            BlurPixelate=[pscustomobject]@{ Icon='▒'; DisplayName='Blur/Pixelate' }
            Color=[pscustomobject]@{ Icon='●'; DisplayName='Color' }
        }
        ToolControls = [ordered]@{}
        SetStatus = $null
        ClearStatus = $null
        # Title block state: capture time, and an edit revision the last save
        # is compared against ("saved" / "not saved").
        CapturedAt = $null
        EditRevision = 0
        SavedRevision = -1
        RefreshTitleBlock = $null
        # The editor's colour picker, so inspector swatches built before the
        # editor engine exists can still reach it at click time.
        PickColor = $null
        ApplyPropertyPresentation = $null
        PropertyState = [pscustomobject]@{
            Tool='Select'; Visible=[string[]]@(); Overflow=[string[]]@()
            HorizontalScrollBarVisibility=[System.Windows.Controls.ScrollBarVisibility]::Disabled
        }
        SplitControls = [ordered]@{}
        TransientMenus = [System.Collections.ArrayList]::new()
        AnnotationMenuControl = $null
        CommandRouter = $null
        RoutePreviewKeyDown = $null
        PopupRouteMenu = $null
    }
}

function Set-SnipPreviewMenuStyle {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [System.Windows.Controls.ContextMenu]$Menu,
        [Parameter(Mandatory)] $Context
    )

    $pending = [System.Collections.Generic.Queue[System.Windows.Controls.MenuItem]]::new()
    $menuItems = [System.Collections.ArrayList]::new()
    foreach ($rootItem in @($Menu.Items)) {
        if ($rootItem -is [System.Windows.Controls.MenuItem]) {
            $pending.Enqueue($rootItem)
        }
    }
    while ($pending.Count -gt 0) {
        $item = $pending.Dequeue()
        $menuItems.Add($item) | Out-Null
        foreach ($childItem in @($item.Items)) {
            if ($childItem -is [System.Windows.Controls.MenuItem]) {
                $pending.Enqueue($childItem)
            }
        }
    }

    $existingLifecycle = $Menu.Tag
    if ($null -ne $existingLifecycle -and
        $null -ne $existingLifecycle.PSObject.Properties['Kind'] -and
        $existingLifecycle.Kind -eq 'SnipPreviewMenuLifecycle' -and
        $existingLifecycle.HandlersAttached) {
        return $Menu
    }

    $nestedStates = [System.Collections.ArrayList]::new()
    $lifecycle = [pscustomobject][ordered]@{
        Kind = 'SnipPreviewMenuLifecycle'
        Menu = $Menu
        NestedStates = $nestedStates
        CloseNestedPopups = $null
        Disconnect = $null
        WindowClosedHandler = $null
        PopupKeyRouteHandler = $null
        PopupKeyRouteAttached = $false
        PopupKeyRouteAttachCount = 0
        PopupKeyRouteInvocationCount = 0
        LastPopupKeyOrigin = $null
        LastPopupRouteCommand = $null
        LastPopupRouteHandled = $false
        HandlersAttached = $true
    }
    $popupKeyRouteHandler = [System.Windows.Input.KeyEventHandler]({
        param($sender,$eventArgs)
        $lifecycle.PopupKeyRouteInvocationCount++
        $lifecycle.LastPopupKeyOrigin = $eventArgs.OriginalSource
        $previousRouteMenu = $Context.PopupRouteMenu
        $Context.PopupRouteMenu = $Menu
        try {
            if ($null -ne $Context.RoutePreviewKeyDown) {
                & $Context.RoutePreviewKeyDown $eventArgs
            }
            $lifecycle.LastPopupRouteCommand = if ($null -ne $Context.CommandRouter) {
                $Context.CommandRouter.LastCommand
            } else { $null }
        } finally {
            $lifecycle.LastPopupRouteHandled = [bool]$eventArgs.Handled
            $Context.PopupRouteMenu = $previousRouteMenu
        }
    }.GetNewClosure())
    $lifecycle.PopupKeyRouteHandler = $popupKeyRouteHandler
    $Menu.AddHandler(
        [System.Windows.Input.Keyboard]::PreviewKeyDownEvent,
        $popupKeyRouteHandler,
        $true)
    $lifecycle.PopupKeyRouteAttached = $true
    $lifecycle.PopupKeyRouteAttachCount++
    $unregisterNested = {
        param($NestedState)
        if ($NestedState.IsRegistered -and $NestedState.Handle -ne [IntPtr]::Zero) {
            & $Context.UnregisterWindow $NestedState.Handle
        }
        $NestedState.Handle = [IntPtr]::Zero
        $NestedState.IsRegistered = $false
    }.GetNewClosure()
    # A MenuItem's ControlTemplate is re-resolved when the menu is opened (a themed
    # window and the ContextMenu's own popup tree resolve different templates), which
    # replaces PART_Popup and would strand the lifecycle handlers on a dead Popup.
    # Rebind the state to whichever Popup the live template currently carries.
    $bindNestedPopup = {
        param($NestedState)
        $livePopup = $NestedState.Item.Template.FindName('PART_Popup',$NestedState.Item)
        if ($livePopup -isnot [System.Windows.Controls.Primitives.Popup]) { return }
        if ([object]::ReferenceEquals($livePopup,$NestedState.Popup)) { return }
        if ($null -ne $NestedState.Popup -and $NestedState.HandlersAttached) {
            $NestedState.Popup.Remove_Opened($NestedState.OpenedHandler)
            $NestedState.Popup.Remove_Closed($NestedState.ClosedHandler)
        }
        # The outgoing Popup can never raise Closed for us again, so release its HWND
        # here. Without this, a swap that lands while the old Popup is registered would
        # leave IsRegistered true and the catch-up below would skip the new HWND.
        if ($null -ne $NestedState.Popup) { & $unregisterNested $NestedState }
        # Menus open instantly: a fade is frames a remoted session (Citrix HDX)
        # has to encode for nothing, whatever the local animation setting says.
        $livePopup.PopupAnimation = [System.Windows.Controls.Primitives.PopupAnimation]::None
        $livePopup.Tag = $NestedState
        $NestedState.Popup = $livePopup
        if ($NestedState.HandlersAttached) {
            $livePopup.Add_Opened($NestedState.OpenedHandler)
            $livePopup.Add_Closed($NestedState.ClosedHandler)
            # A swap can land after the replacement Popup already opened, so the
            # Opened event is gone; register the live HWND directly instead.
            if ($livePopup.IsOpen) { & $NestedState.OpenedHandler }
        }
    }.GetNewClosure()
    foreach ($menuItem in @($menuItems)) {
        $menuItem.ApplyTemplate() | Out-Null
        $popup = $menuItem.Template.FindName('PART_Popup',$menuItem)
        if ($popup -isnot [System.Windows.Controls.Primitives.Popup]) { continue }
        $nestedState = [pscustomobject][ordered]@{
            Item = $menuItem
            Popup = $null
            Handle = [IntPtr]::Zero
            IsRegistered = $false
            OpenedHandler = $null
            ClosedHandler = $null
            ItemLoadedHandler = $null
            HandlersAttached = $true
        }
        $stateForHandler = $nestedState
        $openedHandler = {
            $livePopup = $stateForHandler.Popup
            $source = if ($null -ne $livePopup -and $null -ne $livePopup.Child) {
                [System.Windows.PresentationSource]::FromVisual($livePopup.Child)
            } else { $null }
            if ($source -is [System.Windows.Interop.HwndSource] -and
                $source.Handle -ne [IntPtr]::Zero -and
                -not $stateForHandler.IsRegistered) {
                & $Context.RegisterWindow $source.Handle
                $stateForHandler.Handle = $source.Handle
                $stateForHandler.IsRegistered = $true
            }
        }.GetNewClosure()
        $closedHandler = {
            & $unregisterNested $stateForHandler
        }.GetNewClosure()
        $nestedState.OpenedHandler = $openedHandler
        $nestedState.ClosedHandler = $closedHandler
        & $bindNestedPopup $nestedState
        # Opening the menu reloads its items; that is where the template swap lands.
        $itemLoadedHandler = [System.Windows.RoutedEventHandler]{
            param($sender,$eventArgs)
            & $bindNestedPopup $stateForHandler
        }.GetNewClosure()
        $nestedState.ItemLoadedHandler = $itemLoadedHandler
        $menuItem.Add_Loaded($itemLoadedHandler)
        $nestedStates.Add($nestedState) | Out-Null
    }
    $closeNestedPopups = {
        for ($index = $nestedStates.Count - 1; $index -ge 0; $index--) {
            $nestedState = $nestedStates[$index]
            if ($nestedState.Item.IsSubmenuOpen) {
                $nestedState.Item.IsSubmenuOpen = $false
            }
            & $unregisterNested $nestedState
        }
    }.GetNewClosure()
    $disconnect = {
        & $closeNestedPopups
        if ($lifecycle.PopupKeyRouteAttached) {
            $Menu.RemoveHandler(
                [System.Windows.Input.Keyboard]::PreviewKeyDownEvent,
                $lifecycle.PopupKeyRouteHandler)
            $lifecycle.PopupKeyRouteAttached = $false
        }
        foreach ($nestedState in @($nestedStates)) {
            if (-not $nestedState.HandlersAttached) { continue }
            if ($null -ne $nestedState.ItemLoadedHandler) {
                $nestedState.Item.Remove_Loaded($nestedState.ItemLoadedHandler)
            }
            if ($null -ne $nestedState.Popup) {
                $nestedState.Popup.Remove_Opened($nestedState.OpenedHandler)
                $nestedState.Popup.Remove_Closed($nestedState.ClosedHandler)
            }
            $nestedState.HandlersAttached = $false
        }
        if ($null -ne $Context.Window -and
            $null -ne $lifecycle.WindowClosedHandler) {
            $Context.Window.Remove_Closed($lifecycle.WindowClosedHandler)
        }
        $lifecycle.HandlersAttached = $false
    }.GetNewClosure()
    $lifecycle.CloseNestedPopups = $closeNestedPopups
    $lifecycle.Disconnect = $disconnect
    if ($null -ne $Context.Window) {
        $windowClosedHandler = { & $lifecycle.Disconnect }.GetNewClosure()
        $lifecycle.WindowClosedHandler = $windowClosedHandler
        $Context.Window.Add_Closed($windowClosedHandler)
    }
    $Menu.Tag = $lifecycle
    $Menu
}

function Connect-SnipPreviewTransientContextMenu {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [System.Windows.Controls.ContextMenu]$Menu,
        [Parameter(Mandatory)] [System.Windows.FrameworkElement]$PlacementTarget,
        [Parameter(Mandatory)] $Context,
        [Parameter(Mandatory)] [string]$Name,
        [scriptblock]$Cleanup = {}
    )

    Set-SnipPreviewMenuStyle -Menu $Menu -Context $Context | Out-Null
    $Menu.PlacementTarget = $PlacementTarget
    $state = [pscustomobject][ordered]@{
        IsExpanded = $false
        MenuHandle = [IntPtr]::Zero
        IsMenuWindowRegistered = $false
        HandlersAttached = $false
        CleanupRan = $false
    }
    $open = {
        $Menu.PlacementTarget = $PlacementTarget
        $Menu.IsOpen = $true
    }.GetNewClosure()
    $close = {
        if ($null -ne $Menu.Tag -and $null -ne $Menu.Tag.CloseNestedPopups) {
            & $Menu.Tag.CloseNestedPopups
        }
        if ($Menu.IsOpen) { $Menu.IsOpen = $false }
        if ($state.IsMenuWindowRegistered -and $state.MenuHandle -ne [IntPtr]::Zero) {
            & $Context.UnregisterWindow $state.MenuHandle
        }
        $state.IsExpanded = $false
        $state.MenuHandle = [IntPtr]::Zero
        $state.IsMenuWindowRegistered = $false
        try { $PlacementTarget.Focus() | Out-Null } catch {}
    }.GetNewClosure()
    $registerMenuWindow = {
        if (-not $Menu.IsOpen) { return }
        $source = [System.Windows.PresentationSource]::FromVisual($Menu)
        if ($source -is [System.Windows.Interop.HwndSource] -and
            $source.Handle -ne [IntPtr]::Zero -and
            -not $state.IsMenuWindowRegistered) {
            & $Context.RegisterWindow $source.Handle
            $state.MenuHandle = $source.Handle
            $state.IsMenuWindowRegistered = $true
        }
    }.GetNewClosure()
    $openedHandler = {
        $state.IsExpanded = $true
        & $registerMenuWindow
        if (-not $state.IsMenuWindowRegistered) {
            $retryRegistration = [Action]{ & $registerMenuWindow }.GetNewClosure()
            [void]$Menu.Dispatcher.BeginInvoke(
                [System.Windows.Threading.DispatcherPriority]::Render,
                $retryRegistration)
        }
    }.GetNewClosure()
    $closedHandler = { & $close }.GetNewClosure()
    $disconnect = $null
    $windowClosedHandler = $null
    $disconnect = {
        & $close
        if ($state.HandlersAttached) {
            $Menu.Remove_Opened($openedHandler)
            $Menu.Remove_Closed($closedHandler)
            if ($null -ne $Context.Window -and $null -ne $windowClosedHandler) {
                $Context.Window.Remove_Closed($windowClosedHandler)
            }
            $state.HandlersAttached = $false
        }
        if ($null -ne $Menu.Tag -and $null -ne $Menu.Tag.Disconnect) {
            & $Menu.Tag.Disconnect
        }
        if (-not $state.CleanupRan) {
            & $Cleanup
            $state.CleanupRan = $true
        }
    }.GetNewClosure()
    $windowClosedHandler = { & $disconnect }.GetNewClosure()
    $Menu.Add_Opened($openedHandler)
    $Menu.Add_Closed($closedHandler)
    if ($null -ne $Context.Window) { $Context.Window.Add_Closed($windowClosedHandler) }
    $state.HandlersAttached = $true
    $control = [pscustomobject][ordered]@{
        Name = $Name
        State = $state
        Menu = $Menu
        PlacementTarget = $PlacementTarget
        OpenOptions = $open
        CloseOptions = $close
        Disconnect = $disconnect
    }
    $Context.TransientMenus.Add($control) | Out-Null
    $control
}

# Control templates for the Darkroom editor's own controls: the rail tools,
# icon buttons, segmented choices, colour swatches and numeric fields. Every
# brush is a Snip* token by DynamicResource, every state switches instantly
# (no Storyboard), and nothing casts a shadow. Templates are sealed once
# parsed, so they are cached per dispatcher thread and shared by every editor
# window on it.
$script:SnipEditorTemplateXaml = [ordered]@{
    RailTool = @'
<ControlTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
                 xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
                 TargetType="ToggleButton">
  <Grid Background="Transparent">
    <Border x:Name="Bar" Width="2" Height="20" CornerRadius="1"
            HorizontalAlignment="Left" VerticalAlignment="Center"
            Background="{DynamicResource SnipAccentBrush}" Visibility="Hidden"/>
    <Border x:Name="Plate" Margin="6,0,0,0" CornerRadius="6" Background="Transparent">
      <Grid>
        <ContentPresenter x:Name="ContentPresenter" HorizontalAlignment="Center"
                          VerticalAlignment="Center"
                          TextElement.Foreground="{DynamicResource SnipInk2Brush}"/>
        <TextBlock x:Name="Shortcut" FontSize="11" FontWeight="SemiBold"
                   HorizontalAlignment="Right" VerticalAlignment="Bottom"
                   Margin="0,0,3,0" IsHitTestVisible="False"
                   Foreground="{DynamicResource SnipInk3Brush}"
                   Text="{Binding Path=(AutomationProperties.AcceleratorKey), RelativeSource={RelativeSource TemplatedParent}}"/>
      </Grid>
    </Border>
  </Grid>
  <ControlTemplate.Triggers>
    <Trigger Property="IsMouseOver" Value="True">
      <Setter TargetName="Plate" Property="Background" Value="{DynamicResource SnipRaisedBrush}"/>
      <Setter TargetName="ContentPresenter" Property="TextElement.Foreground" Value="{DynamicResource SnipInkBrush}"/>
    </Trigger>
    <Trigger Property="IsPressed" Value="True">
      <Setter TargetName="Plate" Property="Background" Value="{DynamicResource SnipHoverBrush}"/>
      <Setter TargetName="Shortcut" Property="Foreground" Value="{DynamicResource SnipInk2Brush}"/>
    </Trigger>
    <Trigger Property="IsChecked" Value="True">
      <Setter TargetName="Plate" Property="Background" Value="{DynamicResource SnipAccentDimBrush}"/>
      <Setter TargetName="ContentPresenter" Property="TextElement.Foreground" Value="{DynamicResource SnipAccentBrush}"/>
      <Setter TargetName="Shortcut" Property="Foreground" Value="{DynamicResource SnipAccentBrush}"/>
      <Setter TargetName="Bar" Property="Visibility" Value="Visible"/>
    </Trigger>
    <Trigger Property="IsEnabled" Value="False">
      <Setter TargetName="ContentPresenter" Property="TextElement.Foreground" Value="{DynamicResource SnipDisabledBrush}"/>
    </Trigger>
  </ControlTemplate.Triggers>
</ControlTemplate>
'@
    IconButton = @'
<ControlTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
                 xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
                 TargetType="ButtonBase">
  <Border x:Name="Plate" Background="Transparent" CornerRadius="5"
          Padding="{TemplateBinding Padding}">
    <ContentPresenter x:Name="ContentPresenter" RecognizesAccessKey="True"
                      HorizontalAlignment="Center" VerticalAlignment="Center"
                      TextElement.Foreground="{DynamicResource SnipInkBrush}"/>
  </Border>
  <ControlTemplate.Triggers>
    <Trigger Property="IsMouseOver" Value="True">
      <Setter TargetName="Plate" Property="Background" Value="{DynamicResource SnipRaisedBrush}"/>
    </Trigger>
    <Trigger Property="IsPressed" Value="True">
      <Setter TargetName="Plate" Property="Background" Value="{DynamicResource SnipHoverBrush}"/>
    </Trigger>
    <Trigger Property="IsEnabled" Value="False">
      <Setter TargetName="ContentPresenter" Property="TextElement.Foreground" Value="{DynamicResource SnipDisabledBrush}"/>
    </Trigger>
  </ControlTemplate.Triggers>
</ControlTemplate>
'@
    IconToggle = @'
<ControlTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
                 xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
                 TargetType="ToggleButton">
  <Border x:Name="Plate" Background="Transparent" CornerRadius="5"
          Padding="{TemplateBinding Padding}">
    <ContentPresenter x:Name="ContentPresenter" RecognizesAccessKey="True"
                      HorizontalAlignment="Center" VerticalAlignment="Center"
                      TextElement.Foreground="{DynamicResource SnipInkBrush}"/>
  </Border>
  <ControlTemplate.Triggers>
    <Trigger Property="IsMouseOver" Value="True">
      <Setter TargetName="Plate" Property="Background" Value="{DynamicResource SnipRaisedBrush}"/>
    </Trigger>
    <Trigger Property="IsPressed" Value="True">
      <Setter TargetName="Plate" Property="Background" Value="{DynamicResource SnipHoverBrush}"/>
    </Trigger>
    <Trigger Property="IsChecked" Value="True">
      <Setter TargetName="Plate" Property="Background" Value="{DynamicResource SnipAccentDimBrush}"/>
      <Setter TargetName="ContentPresenter" Property="TextElement.Foreground" Value="{DynamicResource SnipAccentBrush}"/>
    </Trigger>
    <Trigger Property="IsEnabled" Value="False">
      <Setter TargetName="ContentPresenter" Property="TextElement.Foreground" Value="{DynamicResource SnipDisabledBrush}"/>
    </Trigger>
  </ControlTemplate.Triggers>
</ControlTemplate>
'@
    Segment = @'
<ControlTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
                 xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
                 TargetType="ToggleButton">
  <Border x:Name="Plate" Background="Transparent" CornerRadius="4"
          Padding="{TemplateBinding Padding}">
    <ContentPresenter x:Name="ContentPresenter" HorizontalAlignment="Center"
                      VerticalAlignment="Center"
                      TextElement.Foreground="{DynamicResource SnipInk2Brush}"/>
  </Border>
  <ControlTemplate.Triggers>
    <Trigger Property="IsMouseOver" Value="True">
      <Setter TargetName="Plate" Property="Background" Value="{DynamicResource SnipPanelBrush}"/>
      <Setter TargetName="ContentPresenter" Property="TextElement.Foreground" Value="{DynamicResource SnipInkBrush}"/>
    </Trigger>
    <Trigger Property="IsChecked" Value="True">
      <Setter TargetName="Plate" Property="Background" Value="{DynamicResource SnipRaisedBrush}"/>
      <Setter TargetName="ContentPresenter" Property="TextElement.Foreground" Value="{DynamicResource SnipInkBrush}"/>
    </Trigger>
    <Trigger Property="IsEnabled" Value="False">
      <Setter TargetName="ContentPresenter" Property="TextElement.Foreground" Value="{DynamicResource SnipDisabledBrush}"/>
    </Trigger>
  </ControlTemplate.Triggers>
</ControlTemplate>
'@
    Swatch = @'
<ControlTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
                 xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
                 TargetType="ToggleButton">
  <Border x:Name="Ring" CornerRadius="6" BorderThickness="2" Padding="2"
          BorderBrush="Transparent" Background="Transparent">
    <Border CornerRadius="3" BorderThickness="1"
            BorderBrush="{DynamicResource SnipLineBrush}"
            Background="{TemplateBinding Background}"/>
  </Border>
  <ControlTemplate.Triggers>
    <Trigger Property="IsMouseOver" Value="True">
      <Setter TargetName="Ring" Property="BorderBrush" Value="{DynamicResource SnipInk3Brush}"/>
    </Trigger>
    <Trigger Property="IsChecked" Value="True">
      <Setter TargetName="Ring" Property="BorderBrush" Value="{DynamicResource SnipInkBrush}"/>
    </Trigger>
  </ControlTemplate.Triggers>
</ControlTemplate>
'@
    NumberBox = @'
<ControlTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
                 xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
                 TargetType="TextBox">
  <Border x:Name="Frame" CornerRadius="5" BorderThickness="1" Padding="7,0"
          Background="{DynamicResource SnipChromeBrush}"
          BorderBrush="{DynamicResource SnipLineBrush}">
    <DockPanel LastChildFill="True">
      <TextBlock x:Name="Suffix" DockPanel.Dock="Right" Margin="3,0,0,0"
                 VerticalAlignment="Center" IsHitTestVisible="False"
                 Foreground="{DynamicResource SnipInk3Brush}" Text="__SUFFIX__"/>
      <ScrollViewer x:Name="PART_ContentHost" Focusable="False" VerticalAlignment="Center"
                    HorizontalScrollBarVisibility="Hidden"
                    VerticalScrollBarVisibility="Hidden"/>
    </DockPanel>
  </Border>
  <ControlTemplate.Triggers>
    <Trigger Property="IsMouseOver" Value="True">
      <Setter TargetName="Frame" Property="BorderBrush" Value="{DynamicResource SnipInk3Brush}"/>
    </Trigger>
    <Trigger Property="IsKeyboardFocused" Value="True">
      <Setter TargetName="Frame" Property="BorderBrush" Value="{DynamicResource SnipAccentBrush}"/>
    </Trigger>
    <Trigger Property="IsEnabled" Value="False">
      <Setter Property="Foreground" Value="{DynamicResource SnipDisabledBrush}"/>
    </Trigger>
  </ControlTemplate.Triggers>
</ControlTemplate>
'@
}

$script:SnipEditorTemplateCache = @{}

function Get-SnipEditorTemplate {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('RailTool','IconButton','IconToggle','Segment','Swatch','NumberBox')]
        [string]$Name,
        [AllowEmptyString()] [string]$Suffix = ''
    )

    $threadId = [System.Threading.Thread]::CurrentThread.ManagedThreadId
    $key = "$threadId/$Name/$Suffix"
    if (-not $script:SnipEditorTemplateCache.ContainsKey($key)) {
        $xaml = [string]$script:SnipEditorTemplateXaml[$Name]
        if ($Name -eq 'NumberBox') {
            $xaml = $xaml.Replace('__SUFFIX__',
                [System.Security.SecurityElement]::Escape($Suffix))
        }
        $script:SnipEditorTemplateCache[$key] =
            [System.Windows.Markup.XamlReader]::Parse($xaml)
    }
    $script:SnipEditorTemplateCache[$key]
}

# A templated control's content is a logical child of the control, so it
# inherits the control's own Foreground and never sees the state brush the
# template puts on its ContentPresenter. Binding the content to that presenter
# lets checked, hover and disabled reach the glyph. Re-run after a template
# swap: a new template brings a new presenter.
function Connect-SnipTemplateForeground {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [System.Windows.Controls.ContentControl]$Control)

    if ($Control.Content -isnot [System.Windows.FrameworkElement]) { return }
    $binding = [System.Windows.Data.Binding]::new()
    $binding.Path = [System.Windows.PropertyPath]::new(
        [System.Windows.Documents.TextElement]::ForegroundProperty)
    $binding.RelativeSource = [System.Windows.Data.RelativeSource]::new(
        [System.Windows.Data.RelativeSourceMode]::FindAncestor,
        [System.Windows.Controls.ContentPresenter], 1)
    [System.Windows.Data.BindingOperations]::SetBinding(
        $Control.Content, [System.Windows.Documents.TextElement]::ForegroundProperty,
        $binding) | Out-Null
}

# Glyph + optional label content in the Segoe Fluent Icons face, sized for
# the inspector and the top bar.
function New-SnipGlyphLabel {
    [CmdletBinding()]
    param(
        [int]$Glyph = 0,
        [AllowEmptyString()] [string]$Text = '',
        [double]$GlyphSize = 14,
        [double]$FontSize = 12
    )

    $panel = [System.Windows.Controls.StackPanel]::new()
    $panel.Orientation = [System.Windows.Controls.Orientation]::Horizontal
    if ($Glyph -ne 0) {
        $icon = [System.Windows.Controls.TextBlock]::new()
        $icon.Text = [string][char]$Glyph
        $icon.FontFamily = [System.Windows.Media.FontFamily]::new('Segoe Fluent Icons')
        $icon.FontSize = $GlyphSize
        $icon.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
        if (-not [string]::IsNullOrEmpty($Text)) {
            $icon.Margin = [System.Windows.Thickness]::new(0,0,6,0)
        }
        $panel.Children.Add($icon) | Out-Null
    }
    if (-not [string]::IsNullOrEmpty($Text)) {
        $label = [System.Windows.Controls.TextBlock]::new()
        $label.Text = $Text
        $label.FontSize = $FontSize
        $label.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
        $panel.Children.Add($label) | Out-Null
    }
    $panel
}

# A segmented choice: one chrome frame, one toggle per option, the chosen one
# raised. Returns the frame and the option toggles by name. The caller owns
# what a click does; the toggles only report the choice.
function New-SnipSegmentedControl {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string[]]$Options,
        [Parameter(Mandatory)] [string]$Selected,
        [Parameter(Mandatory)] [string]$AutomationName,
        [hashtable]$Glyphs = @{},
        [hashtable]$ToolTips = @{},
        [int]$Columns = 0,
        [string]$NamePrefix = ''
    )

    $frame = [System.Windows.Controls.Border]::new()
    $frame.CornerRadius = [System.Windows.CornerRadius]::new(6)
    $frame.BorderThickness = [System.Windows.Thickness]::new(1)
    $frame.Padding = [System.Windows.Thickness]::new(2)
    $frame.SetResourceReference(
        [System.Windows.Controls.Border]::BackgroundProperty, 'SnipChromeBrush')
    $frame.SetResourceReference(
        [System.Windows.Controls.Border]::BorderBrushProperty, 'SnipLineBrush')
    [System.Windows.Automation.AutomationProperties]::SetName($frame, $AutomationName)
    $grid = [System.Windows.Controls.Primitives.UniformGrid]::new()
    if ($Columns -gt 0) { $grid.Columns = $Columns } else { $grid.Rows = 1 }
    $items = [ordered]@{}
    $connectForeground = ${function:Connect-SnipTemplateForeground}
    foreach ($option in $Options) {
        $toggle = [System.Windows.Controls.Primitives.ToggleButton]::new()
        if (-not [string]::IsNullOrEmpty($NamePrefix)) {
            $toggle.Name = $NamePrefix + ($option -replace '[^A-Za-z0-9]','_')
        }
        $glyph = if ($Glyphs.ContainsKey($option)) { [int]$Glyphs[$option] } else { 0 }
        $toggle.Content = New-SnipGlyphLabel -Glyph $glyph -Text $option -GlyphSize 14
        $toggle.Template = Get-SnipEditorTemplate -Name Segment
        $toggle.Height = 26
        $toggle.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Stretch
        $toggle.Margin = [System.Windows.Thickness]::new(1)
        $toggle.Padding = [System.Windows.Thickness]::new(6,0,6,0)
        $toggle.FontSize = 12
        $toggle.IsChecked = [string]$option -eq $Selected
        $toggle.ToolTip = if ($ToolTips.ContainsKey($option)) {
            [string]$ToolTips[$option]
        } else { [string]$option }
        [System.Windows.Automation.AutomationProperties]::SetName($toggle, [string]$option)
        Connect-SnipTemplateForeground -Control $toggle
        # The tool subtype switches are built before the window exists and
        # re-parented on every tool change; a binding first resolved off-tree
        # stays broken (PathError, black ink), so bind again each time the
        # toggle joins a live tree and its template presenter is reachable.
        $toggle.Add_Loaded(({
            param($sender, $eventArgs)
            & $connectForeground -Control $sender
        }.GetNewClosure()))
        $grid.Children.Add($toggle) | Out-Null
        $items[[string]$option] = $toggle
    }
    $frame.Child = $grid
    [pscustomobject]@{ Panel = $frame; Items = $items }
}

# The inspector: the active tool's properties in one section on the right.
# Each section is built once per window and shown again on later tool changes
# with its values refreshed; per-tool values live in Context.ToolProperties, so
# a section always shows what the tool will draw.
function Set-SnipPropertyIsland {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Context,
        [Parameter(Mandatory)]
        [ValidateSet('Select','Crop','Pen','Highlight','ArrowLine','RectangleEllipse','Text','Steps','BlurPixelate')]
        [string]$Tool
    )

    $definitions = [ordered]@{
        Select = @('Position','Size')
        Crop = @('Aspect','Apply','Reset')
        Pen = @('Color','Width','Opacity')
        Highlight = @('Color','Width','Opacity')
        ArrowLine = @('Mode','Color','Width','Opacity')
        RectangleEllipse = @('Mode','StrokeColor','Width','Opacity','Fill')
        Text = @('Color','FontSize','Weight','Background')
        Steps = @('Color','Size','NextNumber')
        BlurPixelate = @('Mode','Strength')
    }
    $shortcutKeys = @{
        Select='V'; Crop='C'; Pen='P'; Highlight='H'; ArrowLine='A, L'
        RectangleEllipse='R, E'; Text='T'; Steps='N'; BlurPixelate='B, X'
    }
    $Context.ActivePropertyTool = $Tool
    foreach ($binding in @($Context.PropertyBindings)) {
        Set-SnipPropertyBinding -Binding $binding -Attached $false
    }
    $Context.PropertyBindings.Clear()
    $Context.PropertyControls.Clear()
    $hasSelection = $null -ne $Context.SelectedAnnotationId
    [string[]]$visible = if ($Tool -eq 'Select' -and -not $hasSelection) {
        @()
    } else { @($definitions[$Tool]) }
    $Context.PropertyState.Tool = $Tool
    $Context.PropertyState.Visible = $visible
    $Context.PropertyState.Overflow = [string[]]@()
    if ($null -eq $Context.Shell -or $null -eq $Context.Shell.PropertyPanel) {
        return $Context.PropertyState
    }
    $Context.Shell.PropertyIsland.Visibility = [System.Windows.Visibility]::Visible
    $panel = $Context.Shell.PropertyPanel
    # Persistent segmented controls (the paired tools' subtype) are re-parented
    # into the new section; detach them before the old one is dropped.
    foreach ($split in @($Context.SplitControls.Values)) {
        if ($null -eq $split -or $null -eq $split.PSObject.Properties['Segment'] -or
            $null -eq $split.Segment) { continue }
        $segmentParent = $split.Segment.Parent -as [System.Windows.Controls.Panel]
        if ($null -ne $segmentParent) { $segmentParent.Children.Remove($split.Segment) }
    }
    $panel.Children.Clear()
    $toolState = $Context.ToolProperties[$Tool]
    $split = if ($Context.SplitControls.Contains($Tool)) {
        $Context.SplitControls[$Tool]
    } else { $null }
    # Each section is built once per window and kept: switching back to a tool
    # re-attaches its controls and handlers and refreshes the values they show.
    $sections = if ($null -ne $Context.PSObject.Properties['PropertySections']) {
        $Context.PropertySections
    } else { $null }
    $sectionKey = if ($Tool -ne 'Select') { $Tool }
        elseif ($hasSelection) { 'Select:Selected' } else { 'Select:Empty' }
    if ($null -ne $sections -and $sections.ContainsKey($sectionKey)) {
        $section = $sections[$sectionKey]
        if ([object]::ReferenceEquals($section.ToolState, $toolState) -and
            [object]::ReferenceEquals($section.Split, $split)) {
            foreach ($child in $section.Children) { $panel.Children.Add($child) | Out-Null }
            foreach ($entry in $section.Controls.GetEnumerator()) {
                $Context.PropertyControls[$entry.Key] = $entry.Value
            }
            foreach ($binding in $section.Bindings) {
                Set-SnipPropertyBinding -Binding $binding -Attached $true
                $Context.PropertyBindings.Add($binding) | Out-Null
            }
            Update-SnipPropertySection -Context $Context -Tool $Tool -Section $section
            return $Context.PropertyState
        }
    }
    $sectionSliders = [System.Collections.Generic.List[object]]::new()
    $selectionKindText = $null
    $register = {
        param([string]$Name,$Element,$Button = $null,$Extra = @{})
        $entry = [ordered]@{
            Name=$Name; Element=$Element; Button=$Button
            Menu=$null; MenuItems=$null; Controller=$null; Swatch=$null
        }
        foreach ($extraKey in $Extra.Keys) { $entry[$extraKey] = $Extra[$extraKey] }
        $Context.PropertyControls[$Name] = [pscustomobject]$entry
    }
    $bind = {
        param($Target,[string]$Event,$Handler)
        $binding = [pscustomobject]@{ Target=$Target; Event=$Event; Handler=$Handler }
        Set-SnipPropertyBinding -Binding $binding -Attached $true
        $Context.PropertyBindings.Add($binding) | Out-Null
    }
    $newText = {
        param([string]$Text,[string]$Brush = 'SnipInk2Brush',[double]$Size = 12)
        $block = [System.Windows.Controls.TextBlock]::new()
        $block.Text = $Text
        $block.FontSize = $Size
        $block.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
        $block.SetResourceReference(
            [System.Windows.Controls.TextBlock]::ForegroundProperty, $Brush)
        $block
    }
    # A caption row: the property name on the left and, optionally, its
    # current value on the right. Returns the value block for live updates.
    $addCaption = {
        param([string]$Caption,[string]$Value = $null)
        $row = [System.Windows.Controls.DockPanel]::new()
        $row.LastChildFill = $false
        $row.Margin = [System.Windows.Thickness]::new(0,12,0,6)
        $captionBlock = & $newText $Caption
        [System.Windows.Controls.DockPanel]::SetDock($captionBlock,
            [System.Windows.Controls.Dock]::Left)
        $row.Children.Add($captionBlock) | Out-Null
        $valueBlock = $null
        if ($null -ne $Value) {
            $valueBlock = & $newText $Value 'SnipInkBrush'
            [System.Windows.Controls.DockPanel]::SetDock($valueBlock,
                [System.Windows.Controls.Dock]::Right)
            $row.Children.Add($valueBlock) | Out-Null
        }
        $panel.Children.Add($row) | Out-Null
        $valueBlock
    }
    $newNumberBox = {
        param([string]$Suffix,[double]$Width = 62)
        $box = [System.Windows.Controls.TextBox]::new()
        $box.Template = Get-SnipEditorTemplate -Name NumberBox -Suffix $Suffix
        $box.Width = $Width
        $box.Height = 26
        $box.MinHeight = 0
        $box.Padding = [System.Windows.Thickness]::new(0)
        $box.FontSize = 12
        $box.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
        $box.VerticalContentAlignment = [System.Windows.VerticalAlignment]::Center
        $box.SetResourceReference(
            [System.Windows.Controls.TextBox]::ForegroundProperty, 'SnipInkBrush')
        $box.SetResourceReference(
            [System.Windows.Controls.TextBox]::CaretBrushProperty, 'SnipInkBrush')
        $box
    }
    # Slider plus numeric field over one stored number. $Get reads the stored
    # value, $Set stores a requested one and returns what it kept (clamped).
    # Either control commits; the other follows without echoing back.
    $addSliderField = {
        param(
            [string]$Name,[double]$Minimum,[double]$Maximum,[string]$Suffix,
            [scriptblock]$Get,[scriptblock]$Set,[string]$AccessibleName,[string]$Tip,
            [string]$ElementRole = 'Box'
        )
        $format = '{0:0.##}'
        $sync = @{ Busy = $false }
        $grid = [System.Windows.Controls.Grid]::new()
        $sliderColumn = [System.Windows.Controls.ColumnDefinition]::new()
        $sliderColumn.Width = [System.Windows.GridLength]::new(1,
            [System.Windows.GridUnitType]::Star)
        $boxColumn = [System.Windows.Controls.ColumnDefinition]::new()
        $boxColumn.Width = [System.Windows.GridLength]::Auto
        $grid.ColumnDefinitions.Add($sliderColumn)
        $grid.ColumnDefinitions.Add($boxColumn)
        $slider = [System.Windows.Controls.Slider]::new()
        $slider.Minimum = $Minimum
        $slider.Maximum = $Maximum
        $slider.SmallChange = 1
        $slider.LargeChange = [math]::Max(1.0, [math]::Round(($Maximum - $Minimum) / 10.0))
        $slider.IsMoveToPointEnabled = $true
        $slider.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
        $slider.Margin = [System.Windows.Thickness]::new(0,0,10,0)
        $slider.Value = [math]::Max($Minimum, [math]::Min($Maximum, [double](& $Get)))
        $slider.ToolTip = $Tip
        [System.Windows.Automation.AutomationProperties]::SetName($slider, $AccessibleName)
        [System.Windows.Controls.Grid]::SetColumn($slider, 0)
        $grid.Children.Add($slider) | Out-Null
        $box = & $newNumberBox $Suffix
        $box.Text = $format -f [double](& $Get)
        $box.ToolTip = $Tip
        [System.Windows.Automation.AutomationProperties]::SetName($box, $Name)
        [System.Windows.Automation.AutomationProperties]::SetHelpText($box, $AccessibleName)
        [System.Windows.Controls.Grid]::SetColumn($box, 1)
        $grid.Children.Add($box) | Out-Null
        # Slider has no Click to unhook; the handler lives as long as the
        # cached section, and a refresh sets the value with $sync.Busy held.
        $sectionSliders.Add([pscustomobject]@{
            Slider=$slider; Box=$box; Get=$Get; Sync=$sync; Format=$format
        })
        $slider.Add_ValueChanged({
            if ($sync.Busy) { return }
            $sync.Busy = $true
            try {
                $kept = & $Set ([math]::Round([double]$slider.Value, 2))
                $box.Text = $format -f [double]$kept
            } finally { $sync.Busy = $false }
        }.GetNewClosure())
        $commitBox = {
            $parsed = 0.0
            if ([double]::TryParse(([string]$box.Text).Trim(),
                    [System.Globalization.NumberStyles]::Float,
                    [System.Globalization.CultureInfo]::CurrentCulture,
                    [ref]$parsed)) {
                $kept = & $Set $parsed
                $sync.Busy = $true
                try {
                    $slider.Value = [math]::Max($slider.Minimum,
                        [math]::Min($slider.Maximum, [double]$kept))
                } finally { $sync.Busy = $false }
                $box.Text = $format -f [double]$kept
            } else {
                $box.Text = $format -f [double](& $Get)
            }
        }.GetNewClosure()
        $boxLostFocus = { & $commitBox }.GetNewClosure()
        $boxKeyDown = {
            if ($_.Key -eq [System.Windows.Input.Key]::Enter) {
                & $commitBox; $_.Handled = $true
            } elseif ($_.Key -eq [System.Windows.Input.Key]::Escape) {
                $box.Text = $format -f [double](& $Get)
                $_.Handled = $true
            }
        }.GetNewClosure()
        & $bind $box 'LostKeyboardFocus' $boxLostFocus
        & $bind $box 'KeyDown' $boxKeyDown
        $panel.Children.Add($grid) | Out-Null
        $element = if ($ElementRole -eq 'Slider') { $slider } else { $box }
        & $register $Name $element $null @{ Slider=$slider; Box=$box }
    }
    $addCheck = {
        param([string]$Name,[string]$Content,[bool]$Value,[scriptblock]$Set,[string]$Tip)
        $check = [System.Windows.Controls.CheckBox]::new()
        $check.Content = $Content
        $check.FontSize = 12
        $check.IsChecked = $Value
        $check.Margin = [System.Windows.Thickness]::new(0,12,0,0)
        $check.ToolTip = $Tip
        $check.SetResourceReference(
            [System.Windows.Controls.CheckBox]::ForegroundProperty, 'SnipInkBrush')
        [System.Windows.Automation.AutomationProperties]::SetName($check, $Content)
        $handler = { & $Set ([bool]$check.IsChecked) }.GetNewClosure()
        & $bind $check 'Click' $handler
        $panel.Children.Add($check) | Out-Null
        & $register $Name $check $check
    }

    # Header: what the section edits, and the keys that reach it.
    $headerName = Get-SnipInspectorHeaderName -Context $Context -Tool $Tool
    $header = [System.Windows.Controls.DockPanel]::new()
    $header.Name = 'InspectorHeader'
    $header.LastChildFill = $false
    $header.Margin = [System.Windows.Thickness]::new(0,0,0,10)
    $headerTitle = & $newText $headerName 'SnipInkBrush'
    $headerTitle.FontWeight = [System.Windows.FontWeights]::SemiBold
    [System.Windows.Automation.AutomationProperties]::SetName(
        $headerTitle, "$headerName properties")
    [System.Windows.Controls.DockPanel]::SetDock($headerTitle,
        [System.Windows.Controls.Dock]::Left)
    $header.Children.Add($headerTitle) | Out-Null
    $headerKeys = & $newText ([string]$shortcutKeys[$Tool]) 'SnipInk3Brush'
    $headerKeys.ToolTip = 'Keyboard shortcut'
    [System.Windows.Controls.DockPanel]::SetDock($headerKeys,
        [System.Windows.Controls.Dock]::Right)
    $header.Children.Add($headerKeys) | Out-Null
    $panel.Children.Add($header) | Out-Null
    $Context.PropertyControls['Header'] = [pscustomobject]@{
        Name='Header'; Element=$header; Title=$headerTitle; Keys=$headerKeys
    }

    if ($Tool -eq 'Select' -and -not $hasSelection) {
        $empty = & $newText 'Click an annotation to select it. Drag to move it, or use the arrow keys.'
        $empty.TextWrapping = [System.Windows.TextWrapping]::Wrap
        $panel.Children.Add($empty) | Out-Null
        & $register 'EmptyState' $empty
    }

    $markSwatches = Get-SnipMarkSwatches
    $allSwatches = Get-SnipMarkSwatches -IncludeAliases
    foreach ($propertyName in $visible) {
        switch ($propertyName) {
            'Mode' {
                if ($null -ne $split -and $null -ne $split.Segment) {
                    $panel.Children.Add($split.Segment) | Out-Null
                    & $register 'Mode' $split.Segment $null @{ Items=$split.MenuItems }
                    $Context.PropertyControls.Mode.MenuItems = $split.MenuItems
                }
            }
            { $_ -in @('Color','StrokeColor') } {
                $colorName = Get-SnipInspectorColorName -Context $Context -Tool $Tool
                $hex = if ($allSwatches.Contains($colorName)) {
                    ([string]$allSwatches[$colorName]).ToUpperInvariant()
                } else { '' }
                $valueText = & $addCaption 'Colour' $hex
                $valueText.ToolTip = $colorName
                $grid = [System.Windows.Controls.Primitives.UniformGrid]::new()
                $grid.Columns = $markSwatches.Count
                $grid.Margin = [System.Windows.Thickness]::new(-2,0,-2,0)
                $swatches = [ordered]@{}
                foreach ($swatchName in @($markSwatches.Keys)) {
                    $channels = Get-SnipColorChannels -Color $markSwatches[$swatchName]
                    $swatch = [System.Windows.Controls.Primitives.ToggleButton]::new()
                    $swatch.Template = Get-SnipEditorTemplate -Name Swatch
                    $swatch.Height = 30
                    $swatch.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Stretch
                    $swatch.Background = [System.Windows.Media.SolidColorBrush]::new(
                        [System.Windows.Media.Color]::FromRgb(
                            [byte]$channels.R, [byte]$channels.G, [byte]$channels.B))
                    $swatch.IsChecked = $swatchName -eq $colorName
                    $swatch.ToolTip = $swatchName
                    [System.Windows.Automation.AutomationProperties]::SetName(
                        $swatch, "Colour $swatchName")
                    $pickHandlers = New-SnipSwatchPickHandlers -Context $Context `
                        -ColorName ([string]$swatchName)
                    & $bind $swatch 'PreviewMouseLeftButtonDown' $pickHandlers.Pick
                    & $bind $swatch 'Click' $pickHandlers.PickOnClick
                    $grid.Children.Add($swatch) | Out-Null
                    $swatches[$swatchName] = $swatch
                }
                $panel.Children.Add($grid) | Out-Null
                & $register $propertyName $grid $null @{
                    Swatches=$swatches; ValueText=$valueText
                }
            }
            { $_ -in @('Width','Size','Strength') -and $Tool -ne 'Select' } {
                if ($null -eq $toolState) { continue }
                $caption = switch ($propertyName) {
                    'Size' { 'Size' }
                    'Strength' { 'Strength' }
                    default { 'Width' }
                }
                $tip = switch ($propertyName) {
                    'Size' { 'Step badge size' }
                    'Strength' { 'Obscure strength; drives blur radius and mosaic block size' }
                    default { 'Stroke width in pixels' }
                }
                & $addCaption $caption | Out-Null
                $getWidth = { [double]$toolState.Width }.GetNewClosure()
                $setWidth = {
                    param([double]$Value)
                    $toolState.Width = [math]::Max(1.0,[math]::Min(48.0,$Value))
                    [double]$toolState.Width
                }.GetNewClosure()
                $suffix = if ($propertyName -eq 'Width') { 'px' } else { '' }
                $accessibleWidth = if ($suffix) { "$caption $suffix" } else { $caption }
                & $addSliderField $propertyName 1 48 $suffix $getWidth $setWidth `
                    $accessibleWidth $tip
            }
            'Opacity' {
                if ($null -eq $toolState) { continue }
                & $addCaption 'Opacity' | Out-Null
                $getOpacity = { [math]::Round([double]$toolState.Opacity * 100.0) }.GetNewClosure()
                $setOpacity = {
                    param([double]$Value)
                    $percent = [math]::Round([math]::Max(0.0,[math]::Min(100.0,$Value)))
                    $toolState.Opacity = $percent / 100.0
                    $percent
                }.GetNewClosure()
                & $addSliderField 'Opacity' 0 100 '%' $getOpacity $setOpacity `
                    'Opacity percent' 'Opacity of the next mark' 'Slider'
            }
            'Fill' {
                if ($null -eq $toolState) { continue }
                $setFill = { param([bool]$Value) $toolState.Fill = $Value }.GetNewClosure()
                & $addCheck 'Fill' 'Fill the shape' ([bool]$toolState.Fill) $setFill `
                    'Fill the shape as well as stroking it'
            }
            'FontSize' {
                if ($null -eq $toolState) { continue }
                & $addCaption 'Size' | Out-Null
                $getFontSize = {
                    $stored = $toolState.PSObject.Properties['FontSize']
                    if ($null -ne $stored) { [double]$stored.Value } else { 18.0 }
                }.GetNewClosure()
                $setFontSize = {
                    param([double]$Value)
                    $toolState.FontSize = [double][math]::Round(
                        [math]::Max(8.0,[math]::Min(96.0,$Value)))
                    [double]$toolState.FontSize
                }.GetNewClosure()
                & $addSliderField 'FontSize' 8 96 'px' $getFontSize $setFontSize `
                    'Text size px' 'Text size in pixels'
            }
            'Weight' {
                if ($null -eq $toolState) { continue }
                & $addCaption 'Weight' | Out-Null
                $weight = [string]$toolState.Weight
                if ([string]::IsNullOrWhiteSpace($weight)) { $weight = 'Semibold' }
                $weightSegment = New-SnipSegmentedControl `
                    -Options @('Regular','Semibold','Bold') -Selected $weight `
                    -AutomationName 'Text weight' -NamePrefix 'TextWeight'
                foreach ($weightEntry in $weightSegment.Items.GetEnumerator()) {
                    $weightEntry.Value.SetValue(
                        [System.Windows.Controls.Control]::FontWeightProperty,
                        $(switch ($weightEntry.Key) {
                            'Regular' { [System.Windows.FontWeights]::Normal }
                            'Bold' { [System.Windows.FontWeights]::Bold }
                            default { [System.Windows.FontWeights]::SemiBold }
                        }))
                    $weightName = [string]$weightEntry.Key
                    $weightItems = $weightSegment.Items
                    $weightHandler = {
                        $toolState.Weight = $weightName
                        foreach ($sibling in $weightItems.GetEnumerator()) {
                            $sibling.Value.IsChecked = [string]$sibling.Key -eq $weightName
                        }
                    }.GetNewClosure()
                    & $bind $weightEntry.Value 'Click' $weightHandler
                }
                $panel.Children.Add($weightSegment.Panel) | Out-Null
                & $register 'Weight' $weightSegment.Panel $null @{
                    MenuItems=$weightSegment.Items
                }
                $Context.PropertyControls.Weight.MenuItems = $weightSegment.Items
            }
            'Background' {
                if ($null -eq $toolState) { continue }
                $setBackground = {
                    param([bool]$Value) $toolState.Background = $Value
                }.GetNewClosure()
                & $addCheck 'Background' 'Background plate' ([bool]$toolState.Background) `
                    $setBackground 'Set the text on a contrasting plate'
            }
            'NextNumber' {
                $nextNumber = 1 + @($Context.Annotations | Where-Object {
                    [string]$_.Kind -eq 'Step' }).Count
                $nextText = & $addCaption 'Next number' ([string]$nextNumber)
                [System.Windows.Automation.AutomationProperties]::SetName(
                    $nextText, 'Next step number')
                & $register 'NextNumber' $nextText
            }
            'Aspect' {
                & $addCaption 'Aspect' | Out-Null
                $preset = [string]$Context.ToolProperties.Crop.Preset
                if ([string]::IsNullOrWhiteSpace($preset)) { $preset = 'Free' }
                # Two rows in one frame: the free and source shapes, then the
                # fixed ratios. Five equal cells would crop "Original".
                $aspectFrame = [System.Windows.Controls.Border]::new()
                $aspectFrame.CornerRadius = [System.Windows.CornerRadius]::new(6)
                $aspectFrame.BorderThickness = [System.Windows.Thickness]::new(1)
                $aspectFrame.Padding = [System.Windows.Thickness]::new(2)
                $aspectFrame.SetResourceReference(
                    [System.Windows.Controls.Border]::BackgroundProperty, 'SnipChromeBrush')
                $aspectFrame.SetResourceReference(
                    [System.Windows.Controls.Border]::BorderBrushProperty, 'SnipLineBrush')
                [System.Windows.Automation.AutomationProperties]::SetName(
                    $aspectFrame, 'Crop aspect')
                $aspectRows = [System.Windows.Controls.StackPanel]::new()
                $aspectItems = [ordered]@{}
                foreach ($rowOptions in @(@('Free','Original'), @('1:1','4:3','16:9'))) {
                    $rowSegment = New-SnipSegmentedControl -Options $rowOptions `
                        -Selected $preset -AutomationName 'Crop aspect' `
                        -NamePrefix 'CropAspect'
                    $rowGrid = $rowSegment.Panel.Child
                    $rowSegment.Panel.Child = $null
                    $aspectRows.Children.Add($rowGrid) | Out-Null
                    foreach ($rowEntry in $rowSegment.Items.GetEnumerator()) {
                        $aspectItems[$rowEntry.Key] = $rowEntry.Value
                    }
                }
                foreach ($aspectEntry in $aspectItems.GetEnumerator()) {
                    $presetName = [string]$aspectEntry.Key
                    [System.Windows.Automation.AutomationProperties]::SetName(
                        $aspectEntry.Value, "Crop aspect $presetName")
                    $aspectEntry.Value.ToolTip = if ($presetName -eq 'Free') {
                        'Any shape'
                    } elseif ($presetName -eq 'Original') {
                        'The capture''s own proportions'
                    } else { "Fixed $presetName" }
                    $presetHandler = {
                        if ($Context.SelectCropPreset) {
                            & $Context.SelectCropPreset $presetName
                        }
                        foreach ($sibling in $aspectItems.GetEnumerator()) {
                            $sibling.Value.IsChecked = [string]$sibling.Key -eq $presetName
                        }
                    }.GetNewClosure()
                    & $bind $aspectEntry.Value 'Click' $presetHandler
                }
                $aspectFrame.Child = $aspectRows
                $panel.Children.Add($aspectFrame) | Out-Null
                & $register 'Aspect' $aspectFrame $null @{ MenuItems=$aspectItems }
                $Context.PropertyControls.Aspect.MenuItems = $aspectItems
            }
            { $_ -in @('Apply','Reset') } {
                if ($propertyName -eq 'Reset') { continue }
                # Apply and Reset share one row, Reset first, Apply (primary)
                # at the right edge.
                $actionsGrid = [System.Windows.Controls.Grid]::new()
                $actionsGrid.Margin = [System.Windows.Thickness]::new(0,14,0,0)
                foreach ($columnIndex in 0..2) {
                    $column = [System.Windows.Controls.ColumnDefinition]::new()
                    $column.Width = if ($columnIndex -eq 1) {
                        [System.Windows.GridLength]::new(8)
                    } else {
                        [System.Windows.GridLength]::new(1,[System.Windows.GridUnitType]::Star)
                    }
                    $actionsGrid.ColumnDefinitions.Add($column)
                }
                foreach ($actionSpec in @(
                    [pscustomobject]@{ Name='Reset'; Column=0; Label='Reset'
                        Accessible='Reset crop'; Tip='Reset the crop to the whole capture' },
                    [pscustomobject]@{ Name='Apply'; Column=2; Label='Apply'
                        Accessible='Apply crop'; Tip='Apply the crop' })) {
                    $actionButton = [System.Windows.Controls.Button]::new()
                    $actionButton.Content = $actionSpec.Label
                    $actionButton.Height = 30
                    $actionButton.FontSize = 12
                    $actionButton.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Stretch
                    $actionButton.ToolTip = $actionSpec.Tip
                    [System.Windows.Automation.AutomationProperties]::SetName(
                        $actionButton, [string]$actionSpec.Accessible)
                    if ($actionSpec.Name -eq 'Apply' -and $null -ne $Context.Window) {
                        $accentStyle = $Context.Window.TryFindResource('AccentButtonStyle')
                        if ($null -ne $accentStyle) { $actionButton.Style = $accentStyle }
                    }
                    [System.Windows.Controls.Grid]::SetColumn($actionButton, [int]$actionSpec.Column)
                    $actionsGrid.Children.Add($actionButton) | Out-Null
                    $semanticName = [string]$actionSpec.Name
                    $semanticHandler = {
                        switch ($semanticName) {
                            'Reset' { if ($Context.ResetCrop) { & $Context.ResetCrop } }
                            'Apply' { if ($Context.ApplyCrop) { & $Context.ApplyCrop } }
                        }
                    }.GetNewClosure()
                    & $bind $actionButton 'Click' $semanticHandler
                    & $register $semanticName $actionButton $actionButton
                }
                $panel.Children.Add($actionsGrid) | Out-Null
            }
            { $_ -in @('Position','Size') -and $Tool -eq 'Select' } {
                # Handled below as one two-column block.
            }
        }
    }

    if ($Tool -eq 'Select' -and $hasSelection) {
        $readout = Get-SnipSelectionReadout -Context $Context
        $kindText = & $newText $readout.Kind
        $panel.Children.Add($kindText) | Out-Null
        $selectionKindText = $kindText
        $selectionGrid = [System.Windows.Controls.Grid]::new()
        $selectionGrid.Margin = [System.Windows.Thickness]::new(0,12,0,0)
        foreach ($columnIndex in 0..2) {
            $column = [System.Windows.Controls.ColumnDefinition]::new()
            $column.Width = if ($columnIndex -eq 1) {
                [System.Windows.GridLength]::new(10)
            } else {
                [System.Windows.GridLength]::new(1,[System.Windows.GridUnitType]::Star)
            }
            $selectionGrid.ColumnDefinitions.Add($column)
        }
        foreach ($rowIndex in 0..1) {
            $selectionGrid.RowDefinitions.Add([System.Windows.Controls.RowDefinition]::new())
        }
        $columnIndex = 0
        foreach ($propertyName in @('Position','Size')) {
            $caption = & $newText $propertyName
            $caption.Margin = [System.Windows.Thickness]::new(0,0,0,6)
            [System.Windows.Controls.Grid]::SetColumn($caption, $columnIndex)
            $selectionGrid.Children.Add($caption) | Out-Null
            $editor = & $newNumberBox '' 0
            $editor.Width = [double]::NaN
            $editor.Text = if ($propertyName -eq 'Position') {
                $readout.Position
            } else { $readout.Size }
            $editor.ToolTip = if ($propertyName -eq 'Position') {
                'Position in image pixels: x, y'
            } else { 'Size in image pixels: width x height' }
            $editor.Tag = [pscustomobject]@{
                Role='PropertyEditor'; Name=$propertyName; OriginalText=$editor.Text
            }
            [System.Windows.Automation.AutomationProperties]::SetName(
                $editor, "Selected annotation $propertyName")
            [System.Windows.Controls.Grid]::SetColumn($editor, $columnIndex)
            [System.Windows.Controls.Grid]::SetRow($editor, 1)
            $selectionGrid.Children.Add($editor) | Out-Null
            $editedProperty = $propertyName
            $commitProperty = {
                if ($Context.ApplySelectionProperty) {
                    & $Context.ApplySelectionProperty $editedProperty $editor.Text
                }
                $Context.EditingProperty = $false
                $editor.Tag.OriginalText = $editor.Text
            }.GetNewClosure()
            $focusHandler = {
                $Context.EditingProperty = $true
                $editor.Tag.OriginalText = $editor.Text
            }.GetNewClosure()
            $lostFocusHandler = {
                if ($Context.EditingProperty) { & $commitProperty }
            }.GetNewClosure()
            $editorKeyHandler = {
                if ($_.Key -eq [System.Windows.Input.Key]::Enter) {
                    & $commitProperty; $_.Handled = $true
                } elseif ($_.Key -eq [System.Windows.Input.Key]::Escape) {
                    $editor.Text = [string]$editor.Tag.OriginalText
                    $Context.EditingProperty = $false
                    $_.Handled = $true
                }
            }.GetNewClosure()
            & $bind $editor 'GotKeyboardFocus' $focusHandler
            & $bind $editor 'LostKeyboardFocus' $lostFocusHandler
            & $bind $editor 'KeyDown' $editorKeyHandler
            & $register $propertyName $editor
            $columnIndex += 2
        }
        $panel.Children.Add($selectionGrid) | Out-Null
    }
    if ($null -ne $sections) {
        $controlsCopy = [ordered]@{}
        foreach ($entry in $Context.PropertyControls.GetEnumerator()) {
            $controlsCopy[$entry.Key] = $entry.Value
        }
        $sections[$sectionKey] = [pscustomobject]@{
            ToolState = $toolState
            Split = $split
            Children = [object[]]@($panel.Children)
            Controls = $controlsCopy
            Bindings = [object[]]$Context.PropertyBindings.ToArray()
            Sliders = [object[]]$sectionSliders.ToArray()
            KindText = $selectionKindText
        }
    }
    $Context.PropertyState
}

# Attaches or detaches one recorded inspector handler.
function Set-SnipPropertyBinding {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Binding, [bool]$Attached)

    $target = $Binding.Target
    $handler = $Binding.Handler
    $bindingEvent = if ($null -ne $Binding.PSObject.Properties['Event']) {
        [string]$Binding.Event
    } else { 'Click' }
    switch ($bindingEvent) {
        'GotKeyboardFocus' {
            if ($Attached) { $target.Add_GotKeyboardFocus($handler) }
            else { $target.Remove_GotKeyboardFocus($handler) }
        }
        'LostKeyboardFocus' {
            if ($Attached) { $target.Add_LostKeyboardFocus($handler) }
            else { $target.Remove_LostKeyboardFocus($handler) }
        }
        'KeyDown' {
            if ($Attached) { $target.Add_KeyDown($handler) }
            else { $target.Remove_KeyDown($handler) }
        }
        'PreviewMouseLeftButtonDown' {
            if ($Attached) { $target.Add_PreviewMouseLeftButtonDown($handler) }
            else { $target.Remove_PreviewMouseLeftButtonDown($handler) }
        }
        default {
            if ($Attached) { $target.Add_Click($handler) }
            else { $target.Remove_Click($handler) }
        }
    }
}

# The swatch handlers close over only the context and the colour name.
function New-SnipSwatchPickHandlers {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context, [Parameter(Mandatory)] [string]$ColorName)

    # Picked on press, before the swatch takes focus: a text label still being
    # typed commits on losing focus, and must commit in the colour just chosen.
    $pick = {
        if ($null -ne $Context.PickColor) {
            & $Context.PickColor $ColorName
        }
    }.GetNewClosure()
    $pickOnClick = {
        & $pick
        $this.IsChecked = $true
    }.GetNewClosure()
    [pscustomobject]@{ Pick=$pick; PickOnClick=$pickOnClick }
}

function Get-SnipInspectorHeaderName {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context, [Parameter(Mandatory)] [string]$Tool)

    $split = if ($Context.SplitControls.Contains($Tool)) {
        $Context.SplitControls[$Tool]
    } else { $null }
    if ($null -ne $split -and $null -ne $split.PSObject.Properties['DefaultCommand']) {
        [string]$split.DefaultCommand
    } elseif ($null -ne $Context.ToolMetadata[$Tool]) {
        [string]$Context.ToolMetadata[$Tool].DisplayName
    } else { $Tool }
}

# Colour shown is what the next mark will draw: the highlighter starts on its
# own default until the user picks a colour.
function Get-SnipInspectorColorName {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context, [Parameter(Mandatory)] [string]$Tool)

    $colorName = [string]$Context.ActiveColor
    $editorState = $Context.EditorState
    $colorPicked = $null -ne $editorState -and
        $null -ne $editorState.PSObject.Properties['ColorPicked'] -and
        [bool]$editorState.ColorPicked
    if ($Tool -eq 'Highlight' -and -not $colorPicked -and
        $colorName -eq $script:SnipMarkDefaultColor) {
        $colorName = $script:SnipHighlightDefaultColor
    }
    $colorName
}

# Kind, position and size text for the selected annotation's inspector.
function Get-SnipSelectionReadout {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    $selectedId = [string]$Context.SelectedAnnotationId
    $selectedRecord = $null
    foreach ($annotation in $Context.Annotations) {
        if ([string]$annotation.Id -eq $selectedId) { $selectedRecord = $annotation; break }
    }
    $geometry = $null
    if ($null -ne $selectedRecord) {
        $sourceGeometry = $selectedRecord.Geometry
        if ($sourceGeometry.Type -in @('Bounds','TextBounds','StepBounds')) {
            $geometry = $sourceGeometry
        } elseif ($sourceGeometry.Type -eq 'Line') {
            $geometry = [pscustomobject]@{
                X=[math]::Min($sourceGeometry.Start.X,$sourceGeometry.End.X)
                Y=[math]::Min($sourceGeometry.Start.Y,$sourceGeometry.End.Y)
                Width=[math]::Max(1,[math]::Abs($sourceGeometry.End.X-$sourceGeometry.Start.X))
                Height=[math]::Max(1,[math]::Abs($sourceGeometry.End.Y-$sourceGeometry.Start.Y))
            }
        } elseif ($sourceGeometry.Type -eq 'Points' -and @($sourceGeometry.Points).Count -gt 0) {
            $minimumX = [double]::PositiveInfinity; $maximumX = [double]::NegativeInfinity
            $minimumY = [double]::PositiveInfinity; $maximumY = [double]::NegativeInfinity
            foreach ($point in $sourceGeometry.Points) {
                $pointX = [double]$point.X; $pointY = [double]$point.Y
                if ($pointX -lt $minimumX) { $minimumX = $pointX }
                if ($pointX -gt $maximumX) { $maximumX = $pointX }
                if ($pointY -lt $minimumY) { $minimumY = $pointY }
                if ($pointY -gt $maximumY) { $maximumY = $pointY }
            }
            $geometry = [pscustomobject]@{
                X=$minimumX; Y=$minimumY
                Width=[math]::Max(1,$maximumX-$minimumX)
                Height=[math]::Max(1,$maximumY-$minimumY)
            }
        }
    }
    [pscustomobject]@{
        Kind = if ($null -ne $selectedRecord) {
            "Selected: $([string]$selectedRecord.Kind)"
        } else { 'Selected' }
        Position = if ($null -eq $geometry) { '' } else {
            "$([int]$geometry.X), $([int]$geometry.Y)"
        }
        Size = if ($null -eq $geometry) { '' } else {
            "$([int]$geometry.Width) $([char]0x00D7) $([int]$geometry.Height)"
        }
    }
}

# Brings a cached inspector section's controls up to date with the context:
# the same values a fresh build would have shown.
function Update-SnipPropertySection {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Context,
        [Parameter(Mandatory)] [string]$Tool,
        [Parameter(Mandatory)] $Section
    )

    $controls = $Context.PropertyControls
    $toolState = $Section.ToolState
    $header = $controls['Header']
    if ($null -ne $header) {
        $headerName = Get-SnipInspectorHeaderName -Context $Context -Tool $Tool
        $header.Title.Text = $headerName
        [System.Windows.Automation.AutomationProperties]::SetName(
            $header.Title, "$headerName properties")
    }
    foreach ($colorKey in @('Color','StrokeColor')) {
        $colorEntry = $controls[$colorKey]
        if ($null -eq $colorEntry) { continue }
        $colorName = Get-SnipInspectorColorName -Context $Context -Tool $Tool
        $allSwatches = Get-SnipMarkSwatches -IncludeAliases
        $colorEntry.ValueText.Text = if ($allSwatches.Contains($colorName)) {
            ([string]$allSwatches[$colorName]).ToUpperInvariant()
        } else { '' }
        $colorEntry.ValueText.ToolTip = $colorName
        foreach ($swatchEntry in $colorEntry.Swatches.GetEnumerator()) {
            $swatchEntry.Value.IsChecked = $swatchEntry.Key -eq $colorName
        }
    }
    foreach ($sliderField in $Section.Sliders) {
        $value = [double](& $sliderField.Get)
        $slider = $sliderField.Slider
        $sliderField.Sync.Busy = $true
        try {
            $slider.Value = [math]::Max($slider.Minimum, [math]::Min($slider.Maximum, $value))
        } finally { $sliderField.Sync.Busy = $false }
        $sliderField.Box.Text = $sliderField.Format -f $value
    }
    if ($null -ne $controls['Fill']) { $controls['Fill'].Element.IsChecked = [bool]$toolState.Fill }
    if ($null -ne $controls['Background']) {
        $controls['Background'].Element.IsChecked = [bool]$toolState.Background
    }
    if ($null -ne $controls['Weight']) {
        $weight = [string]$toolState.Weight
        if ([string]::IsNullOrWhiteSpace($weight)) { $weight = 'Semibold' }
        foreach ($weightEntry in $controls['Weight'].MenuItems.GetEnumerator()) {
            $weightEntry.Value.IsChecked = [string]$weightEntry.Key -eq $weight
        }
    }
    if ($null -ne $controls['Aspect']) {
        $preset = [string]$Context.ToolProperties.Crop.Preset
        if ([string]::IsNullOrWhiteSpace($preset)) { $preset = 'Free' }
        foreach ($aspectEntry in $controls['Aspect'].MenuItems.GetEnumerator()) {
            $aspectEntry.Value.IsChecked = [string]$aspectEntry.Key -eq $preset
        }
    }
    if ($null -ne $controls['Apply'] -and $null -ne $Context.Window) {
        # Showing the window replaces the Fluent style instances.
        $accentStyle = $Context.Window.TryFindResource('AccentButtonStyle')
        if ($null -ne $accentStyle) { $controls['Apply'].Element.Style = $accentStyle }
    }
    Update-SnipInspectorReadouts -Context $Context
    if ($null -ne $Section.KindText) {
        $readout = Get-SnipSelectionReadout -Context $Context
        $Section.KindText.Text = $readout.Kind
        foreach ($propertyName in @('Position','Size')) {
            $editorEntry = $controls[$propertyName]
            if ($null -eq $editorEntry) { continue }
            $editor = $editorEntry.Element
            $editor.Text = if ($propertyName -eq 'Position') { $readout.Position } else { $readout.Size }
            $editor.Tag.OriginalText = $editor.Text
        }
    }
}

# Readouts in the inspector that follow the document rather than the tool:
# the next step number. Called after every render.
function Update-SnipInspectorReadouts {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    $nextEntry = $Context.PropertyControls['NextNumber']
    if ($null -ne $nextEntry -and $nextEntry.Element -is [System.Windows.Controls.TextBlock]) {
        $steps = 0
        foreach ($annotation in $Context.Annotations) {
            if ([string]$annotation.Kind -eq 'Step') { $steps++ }
        }
        $nextEntry.Element.Text = [string](1 + $steps)
    }
}

function Set-SnipPreviewStatusPresentation {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    if ($null -eq $Context.Shell -or $null -eq $Context.Shell.StatusText) { return }
    $presentation = Get-SnipStatusPresentation `
        -State $Context.PresentationState `
        -WindowWidth ([double]$Context.PresentationState.ViewportWidth)
    $statusText = $Context.Shell.StatusText
    $statusIsland = $Context.Shell.StatusIsland
    $statusText.Text = [string]$presentation.Text
    # The island is the status bar's filling item, so the room it really gets
    # can be less than the presentation's width: always trim, and treat that
    # width as a ceiling rather than a size.
    $statusText.TextTrimming = [System.Windows.TextTrimming]::CharacterEllipsis
    $statusText.ToolTip = $presentation.ToolTip
    [System.Windows.Automation.AutomationProperties]::SetHelpText(
        $statusText, [string]$presentation.HelpText)
    $statusIsland.MaxWidth = [double]$presentation.Width
    $statusIsland.Padding = [System.Windows.Thickness]::new(
        [double]$presentation.PaddingHorizontal, 0,
        [double]$presentation.PaddingHorizontal, 0)
}

# Marks (or releases) the "this control is the active tool" state on one
# toolbar control. It sets IsChecked and nothing else: the Fluent ToggleButton
# style already paints a checked state with the cyan accent, so painting a
# plate of our own here would only fight it.
function Set-SnipPreviewActiveChrome {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [System.Windows.Controls.Control]$Control,
        [bool]$Active
    )

    if ($Control -is [System.Windows.Controls.Primitives.ToggleButton]) {
        $Control.IsChecked = [bool]$Active
    }
    $Control
}

function Set-SnipPreviewResponsiveMode {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Context,
        [Parameter(Mandatory)] [double]$Width,
        [Parameter(Mandatory)] [double]$Height
    )

    $Context.PresentationState.ActiveTool = [string]$Context.ActiveTool
    $result = Invoke-SnipPresentationIntent `
        -State $Context.PresentationState `
        -Intent ([pscustomobject]@{
            Type='ResizeViewport'; Width=$Width; Height=$Height
        })
    $Context.PresentationState = $result.State
    foreach ($effect in @($result.Effects)) {
        switch ([string]$effect.Name) {
            'RefreshStatus' {
                Set-SnipPreviewStatusPresentation -Context $Context
            }
        }
    }
}

function Initialize-SnipPreviewAnnotations {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [System.Collections.IList]$Annotations
    )

    for ($index = 0; $index -lt $Annotations.Count; $index++) {
        $annotation = $Annotations[$index]
        if (Test-SnipSharedAnnotation $annotation) { continue }
        $kind = Get-SnipRecordValue -InputObject $annotation -Name Kind
        $geometry = Get-SnipRecordValue -InputObject $annotation -Name Geometry
        $id = [string](Get-SnipRecordValue -InputObject $annotation -Name Id)
        if (-not [string]::IsNullOrWhiteSpace([string]$kind) -and
            $null -ne $geometry -and
            -not [string]::IsNullOrWhiteSpace($id)) {
            continue
        }
        $Annotations[$index] = Copy-SnipAnnotation -Annotation $annotation
    }
    $Annotations
}

function New-SnipPreviewWindow {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    Initialize-SnipPreviewAnnotations -Annotations $Context.Annotations | Out-Null

    [xml]$xaml = [xml](Get-SnipXamlText -Name 'PreviewWindow')
    $reader = [System.Xml.XmlNodeReader]::new($xaml)
    $window = [System.Windows.Markup.XamlReader]::Load($reader)
    # Same seam Settings/About/Widget use: theme immediately after the load so the
    # Fluent dictionaries (and therefore AccentButtonStyle and the ToolBar style
    # keys) are resolvable while the toolbars below are being populated, and long
    # before ShowDialog realises any template.
    [void](Initialize-SnipWindowTheme -Window $window)
    $window.Left = [double]$Context.InitialBounds.X
    $window.Top = [double]$Context.InitialBounds.Y
    $window.Width = [double]$Context.InitialBounds.Width
    $window.Height = [double]$Context.InitialBounds.Height
    $placementState = $Context.PlacementState
    $setWindowPosition = $Context.SetWindowPosition
    $initialPhysicalBounds = $Context.InitialPhysicalBounds
    $placementHelper = [System.Windows.Interop.WindowInteropHelper]::new($window)
    $sourceInitializedHandler = {
        if ($placementState.Effect.Name -eq 'ApplyPlacement' -and
            $placementHelper.Handle -ne [IntPtr]::Zero) {
            $placementState.IsApplied = [bool](& $setWindowPosition `
                $placementHelper.Handle $initialPhysicalBounds)
        }
    }.GetNewClosure()
    $closedPlacementHandler = $null
    $closedPlacementHandler = {
        $window.Remove_SourceInitialized($sourceInitializedHandler)
        $placementState.HandlersAttached = $false
    }.GetNewClosure()
    $window.Add_SourceInitialized($sourceInitializedHandler)
    $window.Add_Closed($closedPlacementHandler)
    $placementState.HandlersAttached = $true
    $Context.Window = $window
    $Context.Chrome = $null

    $actionBar = $window.FindName('PreviewActionToolBar')
    $toolRail = $window.FindName('ToolRailPanel')
    $historyPanel = $window.FindName('HistoryPanel')
    $glyphFont = [System.Windows.Media.FontFamily]::new('Segoe Fluent Icons')
    # Glyph + label content. The label is an AccessText, not a TextBlock, so the
    # mnemonic underscore drives Alt navigation instead of rendering literally.
    # -IconOnly keeps the label in the tree, collapsed, so the split relabelling
    # and the accessible fallbacks keep working while only the glyph is painted.
    $newGlyphContent = {
        param([int]$Glyph,[string]$Label,[double]$GlyphSize = 15,[switch]$IconOnly)
        $panel = [System.Windows.Controls.StackPanel]::new()
        $panel.Orientation = [System.Windows.Controls.Orientation]::Horizontal
        $icon = [System.Windows.Controls.TextBlock]::new()
        $icon.Text = [string][char]$Glyph
        $icon.FontFamily = $glyphFont
        $icon.FontSize = $GlyphSize
        $icon.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
        $icon.Margin = if ($IconOnly) {
            [System.Windows.Thickness]::new(0)
        } else { [System.Windows.Thickness]::new(0,0,7,0) }
        $panel.Children.Add($icon) | Out-Null
        if (-not [string]::IsNullOrEmpty($Label)) {
            $access = [System.Windows.Controls.AccessText]::new()
            $access.Text = $Label
            $access.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
            if ($IconOnly) { $access.Visibility = [System.Windows.Visibility]::Collapsed }
            $panel.Children.Add($access) | Out-Null
        }
        $panel
    }.GetNewClosure()
    $iconButtonTemplate = Get-SnipEditorTemplate -Name IconButton
    $iconToggleTemplate = Get-SnipEditorTemplate -Name IconToggle
    $railToolTemplate = Get-SnipEditorTemplate -Name RailTool
    # -IconOnly: a 30 px square icon button on the top bar (no plate until
    # hovered). Without it: glyph and label, left to the ToolBar's own style.
    $newButton = {
        param([string]$Name,[string]$Text,[string]$AutomationName,[int]$Glyph = 0,[switch]$IconOnly)
        $button = [System.Windows.Controls.Button]::new()
        $button.Name = $Name
        $button.Content = if ($Glyph -ne 0) {
            & $newGlyphContent $Glyph $Text 16 -IconOnly:$IconOnly
        } else { $Text }
        if ($IconOnly) {
            $button.Template = $iconButtonTemplate
            $button.Width = 30
            $button.Height = 30
            $button.Padding = [System.Windows.Thickness]::new(0)
            Connect-SnipTemplateForeground -Control $button
        } else {
            $button.Padding = [System.Windows.Thickness]::new(9,4,10,5)
            $button.Margin = [System.Windows.Thickness]::new(1,0,1,0)
        }
        [System.Windows.Automation.AutomationProperties]::SetName($button, $AutomationName)
        $window.RegisterName($Name, $button)
        $button
    }.GetNewClosure()
    # -Rail: a 40 x 38 tool on the rail, with a 6 px strip on its left for the
    # active bar and its one-key shortcut in the corner (from AcceleratorKey).
    # -IconOnly: a 30 px square toggle on the top bar.
    $newToggle = {
        param([string]$Name,[string]$Text,[string]$AutomationName,[int]$Glyph = 0,
            [switch]$Rail,[switch]$IconOnly,[string]$Shortcut = '')
        $button = [System.Windows.Controls.Primitives.ToggleButton]::new()
        $button.Name = $Name
        $glyphSize = if ($Rail) { 18 } else { 16 }
        $button.Content = if ($Glyph -ne 0) {
            & $newGlyphContent $Glyph $Text $glyphSize -IconOnly:($Rail -or $IconOnly)
        } else { $Text }
        if ($Rail) {
            $button.Template = $railToolTemplate
            $button.Width = 46
            $button.Height = 38
            $button.Margin = [System.Windows.Thickness]::new(0,0,0,2)
            $button.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Left
            $button.Padding = [System.Windows.Thickness]::new(0)
            Connect-SnipTemplateForeground -Control $button
        } elseif ($IconOnly) {
            $button.Template = $iconToggleTemplate
            $button.Width = 30
            $button.Height = 30
            $button.Padding = [System.Windows.Thickness]::new(0)
            Connect-SnipTemplateForeground -Control $button
        }
        if (-not [string]::IsNullOrEmpty($Shortcut)) {
            [System.Windows.Automation.AutomationProperties]::SetAcceleratorKey($button, $Shortcut)
        }
        [System.Windows.Automation.AutomationProperties]::SetName($button, $AutomationName)
        $window.RegisterName($Name, $button)
        $button
    }.GetNewClosure()

    # Top bar, right: Pin, Save, then the primary Copy and close with its real
    # shortcut beside the label, then the ToolBar's own "..." overflow.
    $copy = & $newButton 'CopyBtn' '_Copy and close' 'Copy and close' 0xE8C8
    $copyShortcut = [System.Windows.Controls.TextBlock]::new()
    $copyShortcut.Text = 'Ctrl+Enter'
    $copyShortcut.FontSize = 11
    $copyShortcut.Opacity = 0.8
    $copyShortcut.Margin = [System.Windows.Thickness]::new(8,0,0,0)
    $copyShortcut.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
    $copy.Content.Children.Add($copyShortcut) | Out-Null
    $copy.Content.Children[0].Margin = [System.Windows.Thickness]::new(0,0,7,0)
    # AccentButtonStyle sets RecognizesAccessKey=False, so the mnemonic only works
    # because the content above is an explicit AccessText rather than a string.
    $accentButtonStyle = $window.TryFindResource('AccentButtonStyle')
    if ($null -ne $accentButtonStyle) { $copy.Style = $accentButtonStyle }
    $save = & $newButton 'SaveBtn' '_Save' 'Save snip' 0xE74E
    # Save keeps the stock raised button rather than the ToolBar's flat one.
    $defaultButtonStyle = $window.TryFindResource([System.Windows.Controls.Button])
    if ($null -ne $defaultButtonStyle) { $save.Style = $defaultButtonStyle }
    foreach ($outputButton in @($copy,$save)) {
        $outputButton.Height = 30
        $outputButton.MinHeight = 0
        $outputButton.Padding = [System.Windows.Thickness]::new(12,0,12,0)
        $outputButton.Margin = [System.Windows.Thickness]::new(3,0,3,0)
        $outputButton.FontSize = 12
        $outputButton.FontWeight = [System.Windows.FontWeights]::SemiBold
        $outputButton.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
    }
    # Pin is icon-only, so its hidden label carries no mnemonic; Alt+P is
    # registered on the button itself below.
    $pin = & $newToggle 'PinBtn' 'Pin' 'Pin window on top' 0xE718 -IconOnly
    $pin.Margin = [System.Windows.Thickness]::new(0,0,3,0)
    [System.Windows.Input.AccessKeyManager]::Register('P', $pin)
    $close = & $newButton 'CloseBtn' 'C_lose' 'Close preview' 0xE711
    $newSnip = $window.FindName('NewBtn')
    $window.FindName('HiddenLegacyControls').Children.Remove($newSnip)
    $newSnip.Content = & $newGlyphContent 0xE710 '_New snip'
    $newSnip.Padding = [System.Windows.Thickness]::new(9,4,10,5)
    [System.Windows.Automation.AutomationProperties]::SetName($newSnip, 'New snip')
    $duplicate = & $newButton 'DuplicateBtn' '_Duplicate' 'Duplicate selection' 0xE7C4
    $delete = & $newButton 'DeleteBtn' 'De_lete' 'Delete selection' 0xE74D
    $pin.ToolTip = 'Keep preview on top (Alt+P)'
    $save.ToolTip = 'Save (Ctrl+S)'
    $copy.ToolTip = 'Copy and close (Ctrl+Enter)'
    $close.ToolTip = 'Close preview (Esc)'
    $newSnip.ToolTip = 'New snip (Ctrl+N)'
    $duplicate.ToolTip = 'Duplicate selection'
    $delete.ToolTip = 'Delete selection (Del)'
    # Tab walks the top bar left to right: Pin, Save, Copy, then the overflow
    # toggle, which the ToolBar template puts ahead of the items in its tree.
    $pin.TabIndex = 0
    $save.TabIndex = 1
    $copy.TabIndex = 2
    # Everything that is not Pin, Save or Copy lives behind the overflow. The
    # overflow panel wraps at 200 px, so each entry is made wider than half
    # of that: one entry per line, a single-column menu with the shortcut
    # in a column of its own on the right.
    foreach ($secondarySpec in @(
        [pscustomobject]@{ Control=$close; Shortcut='Esc' },
        [pscustomobject]@{ Control=$newSnip; Shortcut='Ctrl+N' },
        [pscustomobject]@{ Control=$duplicate; Shortcut='' },
        [pscustomobject]@{ Control=$delete; Shortcut='Del' })) {
        $secondary = $secondarySpec.Control
        [System.Windows.Controls.ToolBar]::SetOverflowMode(
            $secondary, [System.Windows.Controls.OverflowMode]::Always)
        # Fixed glyph, label and shortcut columns so every entry is the same
        # width and the three columns line up down the menu.
        $secondary.MinWidth = 208
        $secondary.Margin = [System.Windows.Thickness]::new(1,0,1,0)
        $secondary.HorizontalContentAlignment = [System.Windows.HorizontalAlignment]::Left
        $secondaryContent = $secondary.Content
        $secondaryContent.Children[0].Width = 20
        $secondaryContent.Children[0].FontSize = 16
        $secondaryContent.Children[0].TextAlignment = [System.Windows.TextAlignment]::Center
        $secondaryContent.Children[1].Width = 100
        $shortcutText = [System.Windows.Controls.TextBlock]::new()
        $shortcutText.Text = [string]$secondarySpec.Shortcut
        $shortcutText.Width = 52
        $shortcutText.TextAlignment = [System.Windows.TextAlignment]::Right
        $shortcutText.Margin = [System.Windows.Thickness]::new(8,0,0,0)
        $shortcutText.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
        $shortcutText.SetResourceReference(
            [System.Windows.Controls.TextBlock]::ForegroundProperty,
            'TextFillColorSecondaryBrush')
        $secondaryContent.Children.Add($shortcutText) | Out-Null
        if (-not [string]::IsNullOrEmpty($secondarySpec.Shortcut)) {
            [System.Windows.Automation.AutomationProperties]::SetAcceleratorKey(
                $secondary, [string]$secondarySpec.Shortcut)
        }
    }
    foreach ($control in @(
            $pin,$save,$copy,$close,$newSnip,$duplicate,$delete)) {
        $actionBar.Items.Add($control) | Out-Null
    }

    # Rail tools are icon-only; the corner letter and the tooltip carry the
    # one-key shortcut, and the automation name is what assistive tech reads
    # out. The labels are hidden, so they carry no Alt mnemonic: the one-key
    # shortcuts already cover every tool. Every tool is a ToggleButton so the
    # active one reads as checked; Select is the tool the editor opens on.
    $select = & $newToggle 'SelectToolBtn' 'Select' 'Select tool' 0xE8B3 -Rail -Shortcut 'V'
    $select.IsChecked = $true
    $highlight = & $newToggle 'HighlightBtn' 'Highlight' 'Highlight tool' 0xE7E6 -Rail -Shortcut 'H'
    $rectangle = & $newToggle 'RectangleToolBtn' 'Rectangle' 'Rectangle tool' 0xE739 -Rail -Shortcut 'R'
    $arrow = & $newToggle 'ArrowToolBtn' 'Arrow' 'Arrow tool' 0xE72A -Rail -Shortcut 'A'
    $text = & $newToggle 'TextBtn' 'Text' 'Text tool' 0xE8D2 -Rail -Shortcut 'T'
    $pen = & $newToggle 'PenToolBtn' 'Pen' 'Pen tool' 0xE70F -Rail -Shortcut 'P'
    $steps = & $newToggle 'StepsToolBtn' 'Steps' 'Numbered steps tool' 0xE8FD -Rail -Shortcut 'N'
    $privacy = & $newToggle 'BlurPixelateToolBtn' 'Blur' 'Blur tool' 0xEB42 -Rail -Shortcut 'B'
    $crop = & $newToggle 'CropToolBtn' 'Crop' 'Crop tool' 0xE7A8 -Rail -Shortcut 'C'
    $select.ToolTip = 'Select and move an annotation (V)'
    $highlight.ToolTip = 'Highlight a region (H)'
    $rectangle.ToolTip = 'Draw a rectangle (R) or ellipse (E)'
    $arrow.ToolTip = 'Draw an arrow (A) or line (L)'
    $text.ToolTip = 'Add a text label (T)'
    $pen.ToolTip = 'Freehand pen (P)'
    $steps.ToolTip = 'Numbered step badges (N)'
    $privacy.ToolTip = 'Blur (B) or pixelate (X) a region'
    $crop.ToolTip = 'Crop the capture (C)'
    # Undo and Redo sit on the top bar, beside the title they change.
    $undo = & $newButton 'UndoBtn' 'Undo' 'Undo' 0xE7A7 -IconOnly
    $redo = & $newButton 'RedoBtn' 'Redo' 'Redo' 0xE7A6 -IconOnly
    $undo.ToolTip = 'Undo (Ctrl+Z)'
    $redo.ToolTip = 'Redo (Ctrl+Shift+Z)'
    $undo.IsEnabled = $false
    $redo.IsEnabled = $false
    $duplicate.IsEnabled = $false
    $delete.IsEnabled = $false
    $historyPanel.Children.Add($undo) | Out-Null
    $historyPanel.Children.Add($redo) | Out-Null

    # The status bar's zoom group: flat icon and text buttons on the chrome.
    foreach ($zoomButtonName in @('ZoomOutBtn','ZoomInBtn','FitBtn','ActualSizeBtn')) {
        $zoomButton = $window.FindName($zoomButtonName)
        $zoomButton.Template = $iconButtonTemplate
        $zoomButton.FontSize = 12
        Connect-SnipTemplateForeground -Control $zoomButton
    }

    # Paired tools keep one rail button each; which of the pair it draws is a
    # segmented control in the inspector, built once and re-parented into the
    # section whenever that tool's properties are shown.
    $newToolSegment = {
        param([string]$SplitName,[string[]]$Options,[hashtable]$Glyphs,[hashtable]$Keys)
        $tips = @{}
        foreach ($option in $Options) { $tips[$option] = "$option ($($Keys[$option]))" }
        New-SnipSegmentedControl -Options $Options -Selected $Options[0] `
            -AutomationName "$SplitName subtype" -Glyphs $Glyphs -ToolTips $tips `
            -NamePrefix "$($SplitName)Segment"
    }
    $rectangleSegment = & $newToolSegment 'RectangleEllipse' @('Rectangle','Ellipse') `
        @{ Rectangle=0xE739; Ellipse=0xEA3A } @{ Rectangle='R'; Ellipse='E' }
    $arrowSegment = & $newToolSegment 'ArrowLine' @('Arrow','Line') `
        @{ Arrow=0xE72A; Line=0xE738 } @{ Arrow='A'; Line='L' }
    $privacySegment = & $newToolSegment 'BlurPixelate' @('Blur','Pixelate') `
        @{ Blur=0xEB42; Pixelate=0xECA5 } @{ Blur='B'; Pixelate='X' }

    # Showing the window rebuilds the merged Fluent dictionaries, so the Style
    # instances resolved during construction are replaced by fresh ones. Re-resolve
    # once loaded, otherwise the hand-styled controls silently drift out of step.
    $refreshFluentStyles = {
        $liveAccent = $window.TryFindResource('AccentButtonStyle')
        if ($null -ne $liveAccent) { $copy.Style = $liveAccent }
        $liveButton = $window.TryFindResource([System.Windows.Controls.Button])
        if ($null -ne $liveButton) { $save.Style = $liveButton }
        # ToolBar's own overflow toggle is an unnamed template part, so it ships
        # with no accessible name and announces as an unlabelled button. The
        # Fluent template does not expose it under a known part name, so find it
        # structurally: it is the only unnamed ToggleButton in the band's tree.
        $pendingVisuals =
            [System.Collections.Generic.Queue[System.Windows.DependencyObject]]::new()
        $pendingVisuals.Enqueue($actionBar)
        while ($pendingVisuals.Count -gt 0) {
            $visual = $pendingVisuals.Dequeue()
            $toggle = $visual -as [System.Windows.Controls.Primitives.ToggleButton]
            if ($null -ne $toggle -and [string]::IsNullOrEmpty($toggle.Name) -and
                [string]::IsNullOrWhiteSpace(
                    [System.Windows.Automation.AutomationProperties]::GetName($toggle))) {
                [System.Windows.Automation.AutomationProperties]::SetName(
                    $toggle, 'More preview actions')
                $toggle.ToolTip = 'More preview actions'
                # The template collapses this toggle to Width 0 until
                # HasOverflowItems flips, which happens mid-measure; the tray
                # then sizes the band without it and the toggle is laid out past
                # the band's right edge, off the window. A MinWidth reserves its
                # slot from the first pass (the band always has overflow
                # entries) and gives it a real hit target.
                $toggle.MinWidth = 32
                $toggle.MinHeight = 30
            }
            # The overflow toggle reads as "...", centred in its 32 px slot.
            $glyph = $visual -as [System.Windows.Controls.TextBlock]
            if ($null -ne $glyph -and
                $glyph.TemplatedParent -is [System.Windows.Controls.Primitives.ToggleButton] -and
                [string]::IsNullOrEmpty($glyph.TemplatedParent.Name)) {
                $glyph.Text = [string][char]0xE712
                $glyph.FontFamily = $glyphFont
                $glyph.FontSize = 16
                $glyph.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Center
                $glyph.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
            }
            $visualChildCount =
                [System.Windows.Media.VisualTreeHelper]::GetChildrenCount($visual)
            for ($visualIndex = 0; $visualIndex -lt $visualChildCount; $visualIndex++) {
                $pendingVisuals.Enqueue(
                    [System.Windows.Media.VisualTreeHelper]::GetChild($visual, $visualIndex))
            }
        }
    }.GetNewClosure()
    $window.Add_Loaded($refreshFluentStyles)
    $railRule = [System.Windows.Controls.Border]::new()
    $railRule.Name = 'ToolRailRule'
    $railRule.Height = 1
    $railRule.Margin = [System.Windows.Thickness]::new(10,4,4,6)
    $railRule.SetResourceReference(
        [System.Windows.Controls.Border]::BackgroundProperty, 'SnipLineBrush')
    foreach ($control in @(
            $select,$highlight,$rectangle,$arrow,$text,$pen,$steps,$privacy,
            $railRule,$crop)) {
        $toolRail.Children.Add($control) | Out-Null
    }

    $copyKeepOpenItem = [System.Windows.Controls.MenuItem]::new()
    $copyKeepOpenItem.Header = 'Copy and keep open'
    $copyMenu = [System.Windows.Controls.ContextMenu]::new()
    $copyMenu.Items.Add($copyKeepOpenItem) | Out-Null
    $copy.ContextMenu = $copyMenu
    $Context.SplitControls.Copy = [pscustomobject]@{
        Name='CopyAndClose'; DefaultCommand='CopyAndClose'; OptionOrder=@('CopyKeepOpen')
        Root=$copy; PrimaryButton=$copy; OptionsButton=$null; Menu=$copyMenu
        MenuItems=[ordered]@{ CopyKeepOpen=$copyKeepOpenItem }
        State=[pscustomobject]@{ HandlersAttached=$false }
    }
    # A split tool's Label/Glyph point at the live content of its rail button,
    # so choosing the alternate shape restyles the button the user is looking
    # at. MenuItems are the inspector segment's option toggles: picking one is
    # the same route the old chevron menu took.
    $newToolSplitControl = {
        param([string]$Name,[string]$DefaultCommand,$Primary,$Segment)
        $content = $Primary.Content
        [pscustomobject]@{
            Name=$Name; DefaultCommand=$DefaultCommand
            OptionOrder=[string[]]@($Segment.Items.Keys)
            Root=$Primary; PrimaryButton=$Primary
            OptionsButton=$null; Menu=$null; MenuItems=$Segment.Items
            Segment=$Segment.Panel
            Glyph=$content.Children[0]; Label=$content.Children[1]
            Controller=$null
            State=[pscustomobject]@{ IsExpanded=$false; HandlersAttached=$false }
            OpenOptions=$null; CloseOptions=$null
        }
    }
    $Context.SplitControls.ArrowLine = & $newToolSplitControl `
        'ArrowLine' 'Arrow' $arrow $arrowSegment
    $Context.SplitControls.RectangleEllipse = & $newToolSplitControl `
        'RectangleEllipse' 'Rectangle' $rectangle $rectangleSegment
    $Context.SplitControls.BlurPixelate = & $newToolSplitControl `
        'BlurPixelate' 'Blur' $privacy $privacySegment
    $Context.ToolControls = [ordered]@{
        Select=$select; Crop=$crop; Pen=$pen; Highlight=$highlight; ArrowLine=$arrow
        RectangleEllipse=$rectangle; Text=$text; Steps=$steps; BlurPixelate=$privacy
        Undo=$undo; Redo=$redo
    }
    $Context.Shell = [pscustomobject][ordered]@{
        Window=$window; StudioRoot=$window.FindName('StudioRoot'); Scroller=$window.FindName('Scroller')
        ImageHost=$window.FindName('ImageHost'); PreviewImage=$window.FindName('PreviewImage')
        AnnotationLayer=$window.FindName('AnnotationLayer')
        InteractionLayer=$window.FindName('InteractionLayer')
        SelectionLayer=$window.FindName('SelectionLayer')
        HighlightLayer=$window.FindName('HighlightLayer')
        PropertyIsland=$window.FindName('PropertyIsland')
        ToolDock=$window.FindName('PreviewToolRail'); ViewportIsland=$window.FindName('ViewportIsland')
        StatusIsland=$window.FindName('StatusIsland'); ToolPanel=$toolRail
        PropertyPanel=$window.FindName('PropertyPanel')
        CoordinateText=$window.FindName('CoordinateText'); ZoomOutButton=$window.FindName('ZoomOutBtn')
        ZoomInButton=$window.FindName('ZoomInBtn'); StatusText=$window.FindName('StatusText')
        PreviewTopBar=$window.FindName('PreviewTopBar')
        PreviewToolRail=$window.FindName('PreviewToolRail'); ToolRailPanel=$toolRail
        PreviewActionTray=$window.FindName('PreviewActionTray')
        PreviewFooter=$window.FindName('PreviewFooter')
        PreviewActionToolBar=$actionBar
        PreviewInspector=$window.FindName('PreviewInspector')
        PreviewStatusBar=$window.FindName('PreviewStatusBar')
        CaptureTitleText=$window.FindName('CaptureTitleText')
        CaptureSubtitleText=$window.FindName('DimText')
    }
    $setPropertyIslandPresentation = ${function:Set-SnipPropertyIsland}
    $Context.ApplyPropertyPresentation = {
        param([string]$Tool)
        & $setPropertyIslandPresentation -Context $Context -Tool $Tool | Out-Null
    }.GetNewClosure()
    $closeMenus = {
        foreach ($splitControl in @($Context.TransientMenus)) {
            if ($null -ne $splitControl -and $null -ne $splitControl.CloseOptions) {
                & $splitControl.CloseOptions
            }
        }
        # The footer's overflow is the ToolBar's own popup, not a menu we
        # registered, so it is closed here by hand.
        if ($actionBar.IsOverflowOpen) { $actionBar.IsOverflowOpen = $false }
    }.GetNewClosure()
    $resolveCommand = {
        param([string]$FocusedRole,[hashtable]$EditorState,[string]$Key,$Modifiers)
        Resolve-SnipPresentationKeyIntent `
            -FocusedRole $FocusedRole -EditorState $EditorState `
            -Key $Key -Modifiers @($Modifiers)
    }.GetNewClosure()
    $clearStatus = {
        $result = Invoke-SnipPresentationIntent `
            -State $Context.PresentationState `
            -Intent ([pscustomobject]@{ Type='ClearStatus' })
        $Context.PresentationState = $result.State
        foreach ($effect in @($result.Effects)) {
            if ([string]$effect.Name -eq 'RefreshStatus') {
                Set-SnipPreviewStatusPresentation -Context $Context
            }
        }
    }.GetNewClosure()
    $setStatus = {
        param([string]$Text, [string]$Kind = 'Info')
        if ([string]::IsNullOrWhiteSpace($Text)) {
            & $clearStatus
            return
        }
        $result = Invoke-SnipPresentationIntent `
            -State $Context.PresentationState `
            -Intent ([pscustomobject]@{ Type='SetStatus'; Kind=$Kind; Text=$Text })
        $Context.PresentationState = $result.State
        foreach ($effect in @($result.Effects)) {
            if ([string]$effect.Name -eq 'RefreshStatus') {
                Set-SnipPreviewStatusPresentation -Context $Context
            }
        }
    }.GetNewClosure()
    $Context.ClearStatus = $clearStatus
    $Context.SetStatus = $setStatus

    $defaultSystemMenuAction = {
        $point = $window.PointToScreen([System.Windows.Point]::new(0, 0))
        [System.Windows.SystemCommands]::ShowSystemMenu($window, $point)
    }.GetNewClosure()
    $closePreviewAction = { $window.Close() }.GetNewClosure()
    $commandRouter = [pscustomobject][ordered]@{
        Resolve = $resolveCommand
        CloseTransientMenus = $closeMenus
        SupportsNativeSystemMenu = $true
        LastCommand = $null
        ResolveCount = 0
        SystemMenuAction = $defaultSystemMenuAction
        CloseAction = $closePreviewAction
    }
    $Context.CommandRouter = $commandRouter
    Set-SnipPreviewResponsiveMode -Context $Context -Width $window.Width -Height $window.Height | Out-Null
    Set-SnipPropertyIsland -Context $Context -Tool Select | Out-Null
    $Context.Shell
}

function Show-PreviewWindow {
    [CmdletBinding()]
    param(
        [System.Drawing.Bitmap]$Bitmap,
        # Harness hook. When a scriptblock is provided, Show-PreviewWindow
        # still calls ShowDialog() (so its local scope stays alive and the
        # event handlers keep working), but on the Loaded event it posts
        # $TestAction back to the dispatcher, which then invokes it with a
        # hashtable of handles and closes the window.
        # The window is positioned off-screen for a headless feel.
        [scriptblock]$TestAction,
        $DisplayTopology,
        $Settings = $script:Settings,
        [scriptblock]$OnOwnershipAccepted,
        [scriptblock]$OnSurfaceReady,
        [scriptblock]$OnNewSnip,
        [scriptblock]$OnOutputStarting,
        [scriptblock]$OnOutputCompleted
    )

    $previewLifecycle = [pscustomobject]@{
        Result = 'UserCancelled'
        CleanupInstalled = $false
        OwnershipAccepted = $false
        BitmapDisposed = $false
    }
    $src = Convert-BitmapToBitmapSource $Bitmap

    # The legacy editor below remains the annotation engine; the Floating
    # Studio owns only construction, layout, chrome, and command surfaces.
    # Keeping this adapter at the old construction seam preserves every named
    # closure and the public Show-PreviewWindow signature.
    $previewContext = New-SnipPreviewContext -Bitmap $Bitmap -BitmapSource $src `
        -DisplayTopology $DisplayTopology -Settings $Settings
    $studioShell = New-SnipPreviewWindow -Context $previewContext
    $script:ActivePreviewContext = $previewContext
    $win = $studioShell.Window

    # Selection outlines, resize handles and the crop frame are the only chrome
    # the annotation renderer paints itself. They read the theme through the
    # live window, so they take the Darkroom cyan; the fallbacks below are the
    # same Darkroom tokens for a window with no theme. Resolving per call
    # matters because Show() rebuilds the theme dictionaries and invalidates
    # cached brushes.
    $findThemeBrush = {
        param([string]$Key, [System.Windows.Media.Brush]$Fallback)
        $resolved = $win.TryFindResource($Key)
        if ($resolved -is [System.Windows.Media.Brush]) { $resolved } else { $Fallback }
    }.GetNewClosure()
    $darkroomBrush = {
        param([string]$Token)
        $channels = Get-SnipColorChannels -Color $script:SnipDarkroomTokens[$Token]
        $brush = [System.Windows.Media.SolidColorBrush]::new(
            [System.Windows.Media.Color]::FromArgb(
                [byte]$channels.A, [byte]$channels.R, [byte]$channels.G, [byte]$channels.B))
        $brush.Freeze()
        $brush
    }
    $fallbackAccentBrush = & $darkroomBrush 'Accent'
    $fallbackChromeBrush = & $darkroomBrush 'Chrome'
    $fallbackInkBrush = & $darkroomBrush 'Ink'
    # Two washes sit over the capture itself rather than over the chrome, so
    # they keep an alpha: the crop frame's faint cyan tint, and the chrome
    # behind a text label while it is being typed.
    $accentChannels = Get-SnipColorChannels -Color $script:SnipDarkroomTokens.Accent
    $cropWashBrush = [System.Windows.Media.SolidColorBrush]::new(
        [System.Windows.Media.Color]::FromArgb(
            24, [byte]$accentChannels.R, [byte]$accentChannels.G, [byte]$accentChannels.B))
    $cropWashBrush.Freeze()
    $chromeChannels = Get-SnipColorChannels -Color $script:SnipDarkroomTokens.Chrome
    $textEditBackgroundBrush = [System.Windows.Media.SolidColorBrush]::new(
        [System.Windows.Media.Color]::FromArgb(
            180, [byte]$chromeChannels.R, [byte]$chromeChannels.G, [byte]$chromeChannels.B))
    $textEditBackgroundBrush.Freeze()
    $getSelectionBrush = {
        & $findThemeBrush 'SnipAccentBrush' $fallbackAccentBrush
    }.GetNewClosure()
    $getSurfaceBrush = {
        & $findThemeBrush 'SnipChromeBrush' $fallbackChromeBrush
    }.GetNewClosure()
    $getPrimaryTextBrush = {
        & $findThemeBrush 'SnipInkBrush' $fallbackInkBrush
    }.GetNewClosure()

    $previewImage = $win.FindName('PreviewImage')
    $previewImage.Source = $previewContext.BitmapSource
    $win.Title = "SnipIT Preview - $($Bitmap.Width) x $($Bitmap.Height) px"
    # Title block: when this was captured, then its output size (the crop, once
    # applied) and whether that output has been saved since the last edit.
    $previewContext.CapturedAt = Get-Date
    $previewContext.EditRevision = 0
    $previewContext.SavedRevision = -1
    $captureTitle = $win.FindName('CaptureTitleText')
    if ($null -ne $captureTitle) {
        $captureTitle.Text = 'Capture {0:HH:mm}' -f $previewContext.CapturedAt
    }
    $dimensionReadout = $win.FindName('DimText')
    $refreshTitleBlock = {
        if ($null -eq $dimensionReadout) { return }
        $outputWidth = $Bitmap.Width; $outputHeight = $Bitmap.Height
        if ($null -ne $previewContext.CropRectangle) {
            $outputWidth = [int]$previewContext.CropRectangle.Width
            $outputHeight = [int]$previewContext.CropRectangle.Height
        }
        $saveState = if ([int]$previewContext.SavedRevision -eq
            [int]$previewContext.EditRevision) { 'saved' } else { 'not saved' }
        $dimensionReadout.Text =
            "$outputWidth $([char]0x00D7) $outputHeight px, $saveState"
    }.GetNewClosure()
    $previewContext.RefreshTitleBlock = $refreshTitleBlock
    & $refreshTitleBlock

    # The crash reporter is one handler per UI dispatcher, not one per editor:
    # startup registers it, and this call is a no-op unless the editor runs on
    # a dispatcher that has none yet (tests, headless hosts).
    [void](Register-SnipDispatcherCrashHandler -Dispatcher $win.Dispatcher)

    $highlightLayer = $win.FindName('HighlightLayer')
    $annotationLayer = $win.FindName('AnnotationLayer')
    $interactionLayer = $win.FindName('InteractionLayer')
    $selectionLayer = $win.FindName('SelectionLayer')
    # Crop and selection outlines and handles, kept across redraws by role so
    # a drag moves the same shapes instead of building new ones per sample.
    $interactionVisuals = @{}
    $highlightBtn   = $win.FindName('HighlightBtn')
    $rectBtn        = $win.FindName('RectBtn')
    $arrowBtn       = $win.FindName('ArrowBtn')
    $textBtn        = $win.FindName('TextBtn')
    $imageHost      = $win.FindName('ImageHost')
    $scroller       = $win.FindName('Scroller')
    $captureFrame   = $win.FindName('CaptureFrame')
    $zoomText       = $win.FindName('ZoomText')
    # Create the shared transform before any gesture closure captures it.
    # Selection/crop hit tolerances and handle sizes must observe the live
    # object rather than a pre-initialization $null captured by GetNewClosure().
    $layoutScale = [System.Windows.Media.ScaleTransform]::new(1,1)
    $imageHost.LayoutTransform = $layoutScale

    # Annotation colours: swatch name -> R/G/B, from Get-SnipMarkSwatches. The
    # legacy names ride along so an older record still draws and exports; the
    # colour bar and the menus offer only the real swatches.
    $palette = [ordered]@{}
    foreach ($swatchEntry in (Get-SnipMarkSwatches -IncludeAliases).GetEnumerator()) {
        $swatchRgb = Get-SnipColorChannels -Color $swatchEntry.Value
        $palette[$swatchEntry.Key] = @{ R=$swatchRgb.R; G=$swatchRgb.G; B=$swatchRgb.B }
    }
    $highlightDefaultColor = $script:SnipHighlightDefaultColor
    $markSwatchNames = [string[]]@($script:SnipMarkSwatches.Keys)
    $markDefaultColor = $script:SnipMarkDefaultColor

    $state = [pscustomobject]@{
        Annotations  = $previewContext.Annotations
        UndoStack    = $previewContext.UndoStack
        RedoStack    = $previewContext.RedoStack
        SelectionId  = $previewContext.SelectedAnnotationId
        CropRectangle = $previewContext.CropRectangle
        Draft        = $previewContext.Draft
        ActiveColor  = $script:SnipMarkDefaultColor
        # False until the user picks a colour. Until then, while the active
        # colour is still the coral default, the highlighter draws in
        # $highlightDefaultColor instead.
        ColorPicked  = $false
        Drawing      = $false
        DrawingTool  = $null
        AnchorCanvas = $null
        DraftRect    = $null
        EditingText  = $false
        Zoom         = 1.0
        # Pan (Hand) mode: active when no annotation tool is checked.
        Panning      = $false
        TemporaryPan = $false
        PanStartSv   = $null   # mouse position at pan-begin, in Scroller-local coords
        PanOrigX     = 0.0     # Scroller.HorizontalOffset at pan-begin
        PanOrigY     = 0.0     # Scroller.VerticalOffset   at pan-begin
        ActiveStudioTool = $previewContext.ActiveTool
    }
    $previewContext.EditorState = $state

    function script:Get-DisplayedImageBounds {
        # Canvas coordinates are in natural image-pixel space — the
        # LayoutTransform only affects rendering, not local coords. Image
        # and Canvas are both sized to Bitmap.Width x Bitmap.Height.
        [pscustomobject]@{
            X     = 0
            Y     = 0
            W     = $Bitmap.Width
            H     = $Bitmap.Height
            Scale = 1.0
        }
    }

    function script:To-WpfColor {
        param([int]$A, [int]$R, [int]$G, [int]$B)
        [System.Windows.Media.Color]::FromArgb($A, $R, $G, $B)
    }

    function script:Get-PreviewAnnotationBounds {
        param($Annotation)
        if ($null -eq $Annotation -or $null -eq $Annotation.Geometry) { return $null }
        $geometry = $Annotation.Geometry
        switch ([string]$geometry.Type) {
            { $_ -in @('Bounds','TextBounds','StepBounds') } {
                return [pscustomobject]@{
                    X=[double]$geometry.X; Y=[double]$geometry.Y
                    Width=[double]$geometry.Width; Height=[double]$geometry.Height
                }
            }
            'Line' {
                $left = [math]::Min([double]$geometry.Start.X,[double]$geometry.End.X)
                $top = [math]::Min([double]$geometry.Start.Y,[double]$geometry.End.Y)
                return [pscustomobject]@{
                    X=$left; Y=$top
                    Width=[math]::Max(1.0,[math]::Abs([double]$geometry.End.X-[double]$geometry.Start.X))
                    Height=[math]::Max(1.0,[math]::Abs([double]$geometry.End.Y-[double]$geometry.Start.Y))
                }
            }
            'Points' {
                $points = @($geometry.Points)
                if ($points.Count -eq 0) { return $null }
                $left = [double]$points[0].X; $right = $left
                $top = [double]$points[0].Y; $bottom = $top
                foreach ($point in $points) {
                    $pointX = [double]$point.X; $pointY = [double]$point.Y
                    if ($pointX -lt $left) { $left = $pointX }
                    if ($pointX -gt $right) { $right = $pointX }
                    if ($pointY -lt $top) { $top = $pointY }
                    if ($pointY -gt $bottom) { $bottom = $pointY }
                }
                return [pscustomobject]@{
                    X=$left; Y=$top
                    Width=[math]::Max(1.0,$right-$left)
                    Height=[math]::Max(1.0,$bottom-$top)
                }
            }
        }
        $null
    }

    function script:Get-PreviewAnnotationById {
        param([AllowNull()][string]$Id)
        if ([string]::IsNullOrWhiteSpace($Id)) { return $null }
        foreach ($annotation in $previewContext.Annotations) {
            if ([string]$annotation.Id -eq $Id) { return $annotation }
        }
        $null
    }

    function script:Get-PreviewAnnotationIndexById {
        param([AllowNull()][string]$Id)
        if ([string]::IsNullOrWhiteSpace($Id)) { return -1 }
        for ($index = 0; $index -lt $previewContext.Annotations.Count; $index++) {
            if ([string]$previewContext.Annotations[$index].Id -eq $Id) { return $index }
        }
        -1
    }

    function script:Test-PreviewAnnotationEqual {
        param($Left,$Right)
        if ($null -eq $Left -or $null -eq $Right) { return $null -eq $Left -and $null -eq $Right }
        if ([object]::ReferenceEquals($Left, $Right)) { return $true }
        # Move and Resize change only the geometry. Two geometries of the same
        # type with an integer coordinate that differs would differ in the
        # JSON too, so that settles the answer without serialising both.
        $leftGeometry = $Left.Geometry; $rightGeometry = $Right.Geometry
        $geometryType = if ($null -ne $leftGeometry -and $null -ne $rightGeometry -and
            $leftGeometry -isnot [System.Collections.IDictionary] -and
            $rightGeometry -isnot [System.Collections.IDictionary] -and
            [string]$leftGeometry.Type -ceq [string]$rightGeometry.Type) {
            [string]$leftGeometry.Type
        } else { '' }
        if ($geometryType -ceq 'Bounds' -or $geometryType -ceq 'TextBounds' -or
            $geometryType -ceq 'StepBounds') {
            foreach ($axis in 'X','Y','Width','Height') {
                $leftValue = $leftGeometry.$axis; $rightValue = $rightGeometry.$axis
                if ($leftValue -is [int] -and $rightValue -is [int] -and
                    $leftValue -ne $rightValue) { return $false }
            }
        } elseif ($geometryType -ceq 'Line') {
            foreach ($end in @(
                @($leftGeometry.Start, $rightGeometry.Start),
                @($leftGeometry.End, $rightGeometry.End))) {
                if ($null -eq $end[0] -or $null -eq $end[1]) { continue }
                foreach ($axis in 'X','Y') {
                    $leftValue = $end[0].$axis; $rightValue = $end[1].$axis
                    if ($leftValue -is [int] -and $rightValue -is [int] -and
                        $leftValue -ne $rightValue) { return $false }
                }
            }
        } elseif ($geometryType -ceq 'Points') {
            $leftPoints = $leftGeometry.Points; $rightPoints = $rightGeometry.Points
            if ($leftPoints -is [array] -and $rightPoints -is [array] -and
                $leftPoints.Length -eq $rightPoints.Length) {
                for ($index = 0; $index -lt $leftPoints.Length; $index++) {
                    $leftPoint = $leftPoints[$index]; $rightPoint = $rightPoints[$index]
                    if ($null -eq $leftPoint -or $null -eq $rightPoint) { continue }
                    foreach ($axis in 'X','Y') {
                        $leftValue = $leftPoint.$axis; $rightValue = $rightPoint.$axis
                        if ($leftValue -is [int] -and $rightValue -is [int] -and
                            $leftValue -ne $rightValue) { return $false }
                    }
                }
            }
        }
        (ConvertTo-Json $Left -Depth 32 -Compress) -ceq
            (ConvertTo-Json $Right -Depth 32 -Compress)
    }

    function script:Test-PreviewCropEqual {
        param($Left,$Right)
        if ($null -eq $Left -or $null -eq $Right) { return $null -eq $Left -and $null -eq $Right }
        [int]$Left.X -eq [int]$Right.X -and [int]$Left.Y -eq [int]$Right.Y -and
            [int]$Left.Width -eq [int]$Right.Width -and
            [int]$Left.Height -eq [int]$Right.Height
    }

    function script:Get-PreviewWpfBrush {
        param([string]$Color,[int]$Alpha=255)
        $rgb = $palette[$Color]
        if ($null -eq $rgb) { return (& $getPrimaryTextBrush) }
        [System.Windows.Media.SolidColorBrush]::new(
            (To-WpfColor $Alpha $rgb.R $rgb.G $rgb.B))
    }

    function script:Add-PreviewHandleSet {
        param(
            [Parameter(Mandatory)] [System.Windows.Controls.Canvas]$Layer,
            [Parameter(Mandatory)] $Bounds,
            [Parameter(Mandatory)] [string]$Role,
            [string[]]$Handles = @('TopLeft','Top','TopRight','Right','BottomRight','Bottom','BottomLeft','Left'),
            [System.Windows.Media.Brush]$Fill = $null,
            [System.Windows.Media.Brush]$Stroke = $null,
            # Collects the handles here instead of adding them to the layer.
            [System.Collections.Generic.List[System.Windows.UIElement]]$Into = $null
        )
        if ($null -eq $Fill) { $Fill = & $getSelectionBrush }
        if ($null -eq $Stroke) { $Stroke = & $getSurfaceBrush }
        $zoom = if ($null -ne $layoutScale -and $layoutScale.ScaleX -gt 0) {
            [double]$layoutScale.ScaleX
        } else { 1.0 }
        $diameter = 10.0 / $zoom
        $half = $diameter / 2.0
        $left = [double]$Bounds.X; $top = [double]$Bounds.Y
        $width = [double]$Bounds.Width; $height = [double]$Bounds.Height
        # Size, brushes and stroke change only with zoom or theme: restyle a
        # kept handle when they differ from the style it was last given.
        $style = $interactionVisuals["$Role|Style"]
        if ($null -eq $style -or $style.Zoom -ne $zoom -or
            -not [object]::ReferenceEquals($style.Fill, $Fill) -or
            -not [object]::ReferenceEquals($style.Stroke, $Stroke)) {
            $style = [pscustomobject]@{ Zoom=$zoom; Fill=$Fill; Stroke=$Stroke }
            $interactionVisuals["$Role|Style"] = $style
        }
        foreach ($handleName in $Handles) {
            $key = "$Role|$handleName"
            $handle = $interactionVisuals[$key]
            if ($null -eq $handle) {
                $handle = [System.Windows.Shapes.Ellipse]::new()
                $handle.IsHitTestVisible = $false
                $handle.Tag = [pscustomobject]@{ Role=$Role; Handle=$handleName }
                $interactionVisuals[$key] = $handle
            }
            if (-not [object]::ReferenceEquals($interactionVisuals["$key|Style"], $style)) {
                $handle.Width = $diameter; $handle.Height = $diameter
                $handle.Fill = $Fill
                $handle.Stroke = $Stroke
                $handle.StrokeThickness = 1.0 / $zoom
                $interactionVisuals["$key|Style"] = $style
            }
            if ($handleName -eq 'TopLeft' -or $handleName -eq 'BottomLeft' -or $handleName -eq 'Left') {
                $centerX = $left
            } elseif ($handleName -eq 'Top' -or $handleName -eq 'Bottom') {
                $centerX = $left + $width/2.0
            } else { $centerX = $left + $width }
            if ($handleName -eq 'TopLeft' -or $handleName -eq 'Top' -or $handleName -eq 'TopRight') {
                $centerY = $top
            } elseif ($handleName -eq 'Right' -or $handleName -eq 'Left') {
                $centerY = $top + $height/2.0
            } else { $centerY = $top + $height }
            [System.Windows.Controls.Canvas]::SetLeft($handle,$centerX-$half)
            [System.Windows.Controls.Canvas]::SetTop($handle,$centerY-$half)
            if ($null -ne $Into) { $Into.Add($handle) } else { $Layer.Children.Add($handle) | Out-Null }
        }
    }

    # Lays out the crop and selection shapes, then makes each layer hold
    # exactly its list. The shapes are kept by role across redraws and an
    # unchanged layer is left alone, so a drag only moves shapes already there.
    # Inline on purpose: each script function call costs a drag sample time
    # and allocation.
    function script:Render-PreviewInteraction {
        $visuals = $interactionVisuals
        $interactionItems = [System.Collections.Generic.List[System.Windows.UIElement]]::new()
        $selectionItems = [System.Collections.Generic.List[System.Windows.UIElement]]::new()
        :layout do {
            $zoom = if ($null -ne $layoutScale -and $layoutScale.ScaleX -gt 0) {
                [double]$layoutScale.ScaleX
            } else { 1.0 }
            # One theme lookup per redraw, not one per shape.
            $selectionBrush = $win.TryFindResource('SnipAccentBrush')
            if ($selectionBrush -isnot [System.Windows.Media.Brush]) { $selectionBrush = $fallbackAccentBrush }
            $surfaceBrush = $win.TryFindResource('SnipChromeBrush')
            if ($surfaceBrush -isnot [System.Windows.Media.Brush]) { $surfaceBrush = $fallbackChromeBrush }

            $crop = if ($null -ne $previewContext.Draft -and
                $previewContext.Draft.Kind -eq 'Crop') {
                $previewContext.Draft.Candidate
            } else { $previewContext.CropRectangle }
            if ($null -ne $crop) {
                $cropOutline = $visuals['CropOverlay']
                if ($null -eq $cropOutline) {
                    $cropOutline = [System.Windows.Shapes.Rectangle]::new(); $visuals['CropOverlay'] = $cropOutline
                }
                $cropOutline.Width=[double]$crop.Width; $cropOutline.Height=[double]$crop.Height
                $cropOutline.Stroke=$selectionBrush
                $cropOutline.StrokeThickness=2.0/$zoom
                $cropOutline.Fill=$cropWashBrush
                $cropOutline.IsHitTestVisible=$false
                if ($null -eq $cropOutline.Tag) { $cropOutline.Tag=[pscustomobject]@{ Role='CropOverlay' } }
                [System.Windows.Controls.Canvas]::SetLeft($cropOutline,[double]$crop.X)
                [System.Windows.Controls.Canvas]::SetTop($cropOutline,[double]$crop.Y)
                $interactionItems.Add($cropOutline)
                Add-PreviewHandleSet -Layer $interactionLayer -Bounds $crop `
                    -Role CropHandle -Fill $selectionBrush -Stroke $surfaceBrush -Into $interactionItems
            }

            $selected = Get-PreviewAnnotationById $previewContext.SelectedAnnotationId
            if ($null -eq $selected) {
                if ($null -ne $previewContext.SelectedAnnotationId) {
                    $previewContext.SelectedAnnotationId = $null
                    $state.SelectionId = $null
                }
                break layout
            }
            if ($null -ne $previewContext.Interaction -and
                $previewContext.Interaction.Kind -eq 'Select' -and
                $null -ne $previewContext.Interaction.Candidate) {
                $selected = $previewContext.Interaction.Candidate
            }
            $geometry = $selected.Geometry
            if ($geometry.Type -eq 'Line') {
                $outline = $visuals['SelectionOutline|Line']
                if ($null -eq $outline) {
                    $outline = [System.Windows.Shapes.Line]::new(); $visuals['SelectionOutline|Line'] = $outline
                }
                $outline.X1=[double]$geometry.Start.X; $outline.Y1=[double]$geometry.Start.Y
                $outline.X2=[double]$geometry.End.X; $outline.Y2=[double]$geometry.End.Y
                $outline.Stroke=$selectionBrush; $outline.StrokeThickness=2.0/$zoom
                $outline.IsHitTestVisible=$false
                if ($null -eq $outline.Tag) { $outline.Tag=[pscustomobject]@{ Role='SelectionOutline' } }
                $selectionItems.Add($outline)
                foreach ($endpoint in @(
                    [pscustomobject]@{ Name='Start'; X=$geometry.Start.X; Y=$geometry.Start.Y },
                    [pscustomobject]@{ Name='End'; X=$geometry.End.X; Y=$geometry.End.Y })) {
                    $diameter=10.0/$zoom
                    $handle=$visuals["SelectionEndpoint|$($endpoint.Name)"]
                    if ($null -eq $handle) {
                        $handle=[System.Windows.Shapes.Ellipse]::new()
                        $visuals["SelectionEndpoint|$($endpoint.Name)"]=$handle
                    }
                    $handle.Width=$diameter; $handle.Height=$diameter
                    $handle.Fill=$selectionBrush; $handle.IsHitTestVisible=$false
                    if ($null -eq $handle.Tag) {
                        $handle.Tag=[pscustomobject]@{ Role='SelectionHandle'; Handle=$endpoint.Name }
                    }
                    [System.Windows.Controls.Canvas]::SetLeft($handle,[double]$endpoint.X-$diameter/2)
                    [System.Windows.Controls.Canvas]::SetTop($handle,[double]$endpoint.Y-$diameter/2)
                    $selectionItems.Add($handle)
                }
                break layout
            }
            $bounds = Get-PreviewAnnotationBounds $selected
            if ($null -eq $bounds) { break layout }
            $selectionOutline = $visuals['SelectionOutline|Bounds']
            if ($null -eq $selectionOutline) {
                $selectionOutline = [System.Windows.Shapes.Rectangle]::new()
                $visuals['SelectionOutline|Bounds'] = $selectionOutline
            }
            $selectionOutline.Width=$bounds.Width; $selectionOutline.Height=$bounds.Height
            $selectionOutline.Stroke=$selectionBrush
            $selectionOutline.StrokeThickness=2.0/$zoom
            $dashPattern=$selectionOutline.StrokeDashArray
            if ($null -eq $dashPattern -or $dashPattern.Count -ne 2 -or
                $dashPattern[0] -ne 3.0/$zoom -or $dashPattern[1] -ne 2.0/$zoom) {
                $dashPattern=[System.Windows.Media.DoubleCollection]::new()
                $dashPattern.Add(3.0/$zoom)
                $dashPattern.Add(2.0/$zoom)
                $selectionOutline.StrokeDashArray=$dashPattern
            }
            $selectionOutline.IsHitTestVisible=$false
            if ($null -eq $selectionOutline.Tag) {
                $selectionOutline.Tag=[pscustomobject]@{ Role='SelectionOutline' }
            }
            [System.Windows.Controls.Canvas]::SetLeft($selectionOutline,$bounds.X)
            [System.Windows.Controls.Canvas]::SetTop($selectionOutline,$bounds.Y)
            $selectionItems.Add($selectionOutline)
            Add-PreviewHandleSet -Layer $selectionLayer -Bounds $bounds `
                -Role SelectionHandle -Fill $selectionBrush -Stroke $surfaceBrush -Into $selectionItems
        } while ($false)
        foreach ($layerItems in @(
            @($interactionLayer, $interactionItems), @($selectionLayer, $selectionItems))) {
            $children = $layerItems[0].Children
            $items = $layerItems[1]
            $same = $children.Count -eq $items.Count
            for ($index = 0; $same -and $index -lt $items.Count; $index++) {
                $same = [object]::ReferenceEquals($children[$index], $items[$index])
            }
            if ($same) { continue }
            $children.Clear()
            foreach ($item in $items) { $children.Add($item) | Out-Null }
        }
    }

    # Both WPF composition and compatibility bitmap output consume this same
    # stable projection. Sorting the wrapper records leaves the authoritative
    # annotation list and its canonical record identities untouched.
    $getOrderedAnnotations = {
        Initialize-SnipPreviewAnnotations `
            -Annotations $previewContext.Annotations | Out-Null
        $source = $previewContext.Annotations
        $count = $source.Count
        $ordered = [object[]]::new($count)
        $zOrder = [double[]]::new($count)
        $inOrder = $true
        for ($index = 0; $index -lt $count; $index++) {
            $ordered[$index] = $source[$index]
            $zOrder[$index] = [double]$source[$index].Z
            if ($index -gt 0 -and $zOrder[$index] -lt $zOrder[$index - 1]) { $inOrder = $false }
        }
        if (-not $inOrder) {
            # By Z, ties in list order: the (Z, index) pair is the sort key.
            $keys = [System.Tuple[double,int][]]::new($count)
            for ($index = 0; $index -lt $count; $index++) {
                $keys[$index] = [System.Tuple[double,int]]::new($zOrder[$index], $index)
            }
            # Sort the keys alone: PowerShell's binding of Sort(keys, items)
            # can hand .NET a converted copy of the items array.
            [System.Array]::Sort($keys)
            for ($index = 0; $index -lt $count; $index++) {
                $ordered[$index] = $source[$keys[$index].Item2]
            }
        }
        $ordered
    }.GetNewClosure()

    # Blur and Pixelate show the capture's own pixels re-rendered, not a grey
    # box, so the preview reads exactly like the exported file.
    #
    # Both modes are one operation with two scaling modes: reduce the cropped
    # region, then blow it back up — nearest-neighbour gives the mosaic, Fant
    # gives the blur. Doing it with bitmap scaling rather than a BlurEffect
    # keeps the result inside its own bounds (an Effect smears well past the
    # region) and keeps it visible to RenderTargetBitmap, which ignores Effects.
    $newObscureVisual = {
        param($Annotation)
        $geometry = $Annotation.Geometry
        $left = [int]$geometry.X
        $top = [int]$geometry.Y
        $width = [int]$geometry.Width
        $height = [int]$geometry.Height
        $source = $previewContext.BitmapSource
        if ($null -eq $source) { return $null }
        $left = [math]::Max(0,[math]::Min($source.PixelWidth - 1,$left))
        $top = [math]::Max(0,[math]::Min($source.PixelHeight - 1,$top))
        $width = [math]::Max(1,[math]::Min($source.PixelWidth - $left,$width))
        $height = [math]::Max(1,[math]::Min($source.PixelHeight - $top,$height))
        $metrics = Get-SnipObscureMetrics -Mode ([string]$Annotation.Kind) `
            -StrokeWidth ([double]$Annotation.StrokeWidth)
        try {
            $cropped = [System.Windows.Media.Imaging.CroppedBitmap]::new(
                $source, [System.Windows.Int32Rect]::new($left,$top,$width,$height))
            if ($cropped.CanFreeze) { $cropped.Freeze() }
        } catch {
            Write-Debug 'The obscured region could not be cropped from the capture.'
            return $null
        }
        $image = [System.Windows.Controls.Image]::new()
        $image.Width = $width
        $image.Height = $height
        $image.Stretch = [System.Windows.Media.Stretch]::Fill
        $isMosaic = [string]$Annotation.Kind -eq 'Pixelate'
        # Pixelate reduces by the mosaic block; Blur by its radius, which is the
        # same neighbourhood SnipPixels::BoxBlur averages over on export.
        $factor = [double][math]::Min(
            [int]$(if ($isMosaic) { $metrics.BlockSize } else { $metrics.BlurRadius }),
            [math]::Max(1,[math]::Min($width,$height)))
        $reduced = [System.Windows.Media.Imaging.TransformedBitmap]::new(
            $cropped, [System.Windows.Media.ScaleTransform]::new(
                1.0 / $factor, 1.0 / $factor))
        if ($reduced.CanFreeze) { $reduced.Freeze() }
        $image.Source = $reduced
        [System.Windows.Media.RenderOptions]::SetBitmapScalingMode($image,
            $(if ($isMosaic) {
                [System.Windows.Media.BitmapScalingMode]::NearestNeighbor
            } else {
                [System.Windows.Media.BitmapScalingMode]::Fant
            }))
        $clipHost = [System.Windows.Controls.Canvas]::new()
        $clipHost.Width = $width
        $clipHost.Height = $height
        $clipHost.ClipToBounds = $true
        $clipHost.IsHitTestVisible = $false
        $clipHost.Tag = [pscustomobject]@{ Role='Annotation'; Id=$Annotation.Id }
        $clipHost.Children.Add($image) | Out-Null
        $clipHost
    }.GetNewClosure()

    # The canvas visuals of each record, built once. Records are never changed
    # in place (see Test-SnipSharedAnnotation), so a record that is still in the
    # list draws as it did; the entry also keeps the fields a visual depends on
    # and is rebuilt if any of them is a different object. A record that leaves
    # the list and history takes its visuals with it.
    $visualCache = [System.Runtime.CompilerServices.ConditionalWeakTable[object,object]]::new()

    function script:Render-Annotations {
        $ordered = @(& $getOrderedAnnotations)
        $desired = [System.Collections.Generic.List[object]]::new()
        # Step numbers are positional, so they follow the same ordering the
        # visuals are laid out in.
        $stepCount = 0
        foreach ($a in $ordered) {
            $stepNumber = 0
            if ([string]$a.Kind -eq 'Step') { $stepCount++; $stepNumber = $stepCount }
            $cached = $null
            if ($visualCache.TryGetValue($a, [ref]$cached) -and
                $cached.Step -eq $stepNumber -and
                [object]::ReferenceEquals($cached.Geometry, $a.Geometry) -and
                [object]::ReferenceEquals($cached.Properties, $a.Properties) -and
                [string]$cached.Kind -ceq [string]$a.Kind -and
                [string]$cached.Color -ceq [string]$a.Color -and
                $cached.Opacity -eq $a.Opacity -and
                $cached.StrokeWidth -eq $a.StrokeWidth) {
                $desired.AddRange($cached.Visuals)
                continue
            }
            $built = [System.Collections.Generic.List[object]]::new()
            $geometry = $a.Geometry
            $alpha = [int][math]::Round(255.0 * [math]::Max(0.0,[math]::Min(1.0,[double]$a.Opacity)))
            $brush = Get-PreviewWpfBrush -Color ([string]$a.Color) -Alpha $alpha
            switch ([string]$a.Kind) {
                { $_ -in @('Highlight','Rectangle','Ellipse') } {
                    $shape = if ($a.Kind -eq 'Ellipse') {
                        [System.Windows.Shapes.Ellipse]::new()
                    } else { [System.Windows.Shapes.Rectangle]::new() }
                    $shape.Width=[double]$geometry.Width; $shape.Height=[double]$geometry.Height
                    if ($a.Kind -eq 'Highlight') { $shape.Fill=$brush }
                    elseif ([bool](Get-SnipRecordValue -InputObject $a.Properties `
                        -Name Fill -Default $false)) {
                        $shape.Fill=$brush
                    }
                    $shape.Stroke=$brush
                    $shape.StrokeThickness=[double]$a.StrokeWidth
                    $shape.IsHitTestVisible=$false
                    $shape.Tag=[pscustomobject]@{ Role='Annotation'; Id=$a.Id }
                    [System.Windows.Controls.Canvas]::SetLeft($shape,[double]$geometry.X)
                    [System.Windows.Controls.Canvas]::SetTop($shape,[double]$geometry.Y)
                    $built.Add($shape)
                }
                { $_ -in @('Arrow','Line') } {
                    $line=[System.Windows.Shapes.Line]::new()
                    $line.X1=[double]$geometry.Start.X; $line.Y1=[double]$geometry.Start.Y
                    $line.X2=[double]$geometry.End.X; $line.Y2=[double]$geometry.End.Y
                    $line.Stroke=$brush; $line.StrokeThickness=[double]$a.StrokeWidth
                    $line.StrokeStartLineCap='Round'
                    $line.StrokeEndLineCap='Round'
                    $line.IsHitTestVisible=$false
                    $line.Tag=[pscustomobject]@{ Role='Annotation'; Id=$a.Id }
                    $arrowGeometry = if ($a.Kind -eq 'Arrow') {
                        Get-SnipArrowGeometry `
                            -StartX ([double]$geometry.Start.X) -StartY ([double]$geometry.Start.Y) `
                            -EndX ([double]$geometry.End.X) -EndY ([double]$geometry.End.Y) `
                            -StrokeWidth ([double]$a.StrokeWidth)
                    } else { $null }
                    if ($null -ne $arrowGeometry -and $arrowGeometry.Length -gt 0) {
                        $line.X2=$arrowGeometry.ShaftEndX
                        $line.Y2=$arrowGeometry.ShaftEndY
                    }
                    $built.Add($line)
                    if ($null -ne $arrowGeometry -and $arrowGeometry.Length -gt 0) {
                        $head=[System.Windows.Shapes.Polygon]::new()
                        $head.Fill=$brush
                        foreach ($vertex in @(
                            @($arrowGeometry.TipX,$arrowGeometry.TipY),
                            @($arrowGeometry.LeftX,$arrowGeometry.LeftY),
                            @($arrowGeometry.RightX,$arrowGeometry.RightY))) {
                            $head.Points.Add(
                                [System.Windows.Point]::new($vertex[0],$vertex[1]))
                        }
                        $head.IsHitTestVisible=$false
                        # Deliberately not Role='Annotation': the head is a second visual
                        # for one record, and the Z-order probes count records by role.
                        $head.Tag=[pscustomobject]@{ Role='ArrowHead'; Id=$a.Id }
                        $built.Add($head)
                    }
                }
                'Text' {
                    $textStyle = Get-SnipTextStyle -Properties $a.Properties `
                        -Color ([string]$a.Color)
                    $textBlock=[System.Windows.Controls.TextBlock]::new()
                    $textBlock.Text=[string]$a.Properties.Text
                    $textBlock.FontFamily=[System.Windows.Media.FontFamily]::new('Segoe UI')
                    $textBlock.FontWeight=ConvertTo-SnipFontWeight -Weight $textStyle.Weight
                    $textBlock.FontSize=[double]$textStyle.FontSize
                    $textBlock.Foreground=$brush; $textBlock.IsHitTestVisible=$false
                    $textVisual = $textBlock
                    if ($textStyle.Background) {
                        # The plate fills the record's bounds; the label sits
                        # inside it at the plate's padding.
                        $plate=[System.Windows.Controls.Border]::new()
                        $plate.Width=[double]$geometry.Width
                        $plate.Height=[double]$geometry.Height
                        $plate.CornerRadius=[System.Windows.CornerRadius]::new(3)
                        $plate.Background = [System.Windows.Media.Brushes]::Black
                        if ($textStyle.Plate -eq 'White') {
                            $plate.Background = [System.Windows.Media.Brushes]::White
                        }
                        $plate.Padding=[System.Windows.Thickness]::new(
                            $textStyle.PaddingX,$textStyle.PaddingY,0,0)
                        $plate.IsHitTestVisible=$false
                        $plate.Child=$textBlock
                        $textVisual = $plate
                    }
                    $textVisual.Tag=[pscustomobject]@{ Role='Annotation'; Id=$a.Id }
                    [System.Windows.Controls.Canvas]::SetLeft($textVisual,[double]$geometry.X)
                    [System.Windows.Controls.Canvas]::SetTop($textVisual,[double]$geometry.Y)
                    $built.Add($textVisual)
                }
                'Step' {
                    # Circle plus centred number in one visual, so the Z-order
                    # probes still count one Role='Annotation' element per record.
                    $diameter = [double]$geometry.Width
                    $badge=[System.Windows.Controls.Border]::new()
                    $badge.Width=$diameter; $badge.Height=[double]$geometry.Height
                    $badge.CornerRadius=[System.Windows.CornerRadius]::new($diameter/2.0)
                    $badge.Background=$brush
                    $badge.BorderBrush=[System.Windows.Media.Brushes]::White
                    $badge.BorderThickness=[System.Windows.Thickness]::new(
                        [math]::Max(2.0,[double]$a.StrokeWidth * 0.6))
                    $badge.IsHitTestVisible=$false
                    $badge.Tag=[pscustomobject]@{ Role='Annotation'; Id=$a.Id }
                    $numberText=[System.Windows.Controls.TextBlock]::new()
                    $numberText.Text=[string]$stepNumber
                    $badgeInkRgb = $palette[$a.Color]
                    $numberText.Foreground = if ($null -ne $badgeInkRgb -and
                        (Get-SnipStepBadgeInk -Red $badgeInkRgb.R -Green $badgeInkRgb.G `
                            -Blue $badgeInkRgb.B) -eq 'Black') {
                        [System.Windows.Media.Brushes]::Black
                    } else { [System.Windows.Media.Brushes]::White }
                    $numberText.FontFamily=[System.Windows.Media.FontFamily]::new('Segoe UI')
                    $numberText.FontWeight=[System.Windows.FontWeights]::Bold
                    $numberText.FontSize=[double](Get-SnipRecordValue `
                        -InputObject $a.Properties -Name FontSize `
                        -Default ([math]::Max(11.0,$diameter * 0.5)))
                    $numberText.HorizontalAlignment=[System.Windows.HorizontalAlignment]::Center
                    $numberText.VerticalAlignment=[System.Windows.VerticalAlignment]::Center
                    $badge.Child=$numberText
                    [System.Windows.Controls.Canvas]::SetLeft($badge,[double]$geometry.X)
                    [System.Windows.Controls.Canvas]::SetTop($badge,[double]$geometry.Y)
                    $built.Add($badge)
                }
                { $_ -in @('Blur','Pixelate') } {
                    $obscured = & $newObscureVisual $a
                    if ($null -ne $obscured) {
                        [System.Windows.Controls.Canvas]::SetLeft($obscured,[double]$geometry.X)
                        [System.Windows.Controls.Canvas]::SetTop($obscured,[double]$geometry.Y)
                        $built.Add($obscured)
                    }
                }
                default {
                    if ($geometry.Type -eq 'Points') {
                        $polyline=[System.Windows.Shapes.Polyline]::new()
                        foreach ($point in @($geometry.Points)) {
                            $polyline.Points.Add([System.Windows.Point]::new($point.X,$point.Y))
                        }
                        $polyline.Stroke=$brush; $polyline.StrokeThickness=[double]$a.StrokeWidth
                        $polyline.StrokeStartLineCap='Round'
                        $polyline.StrokeEndLineCap='Round'
                        $polyline.StrokeLineJoin='Round'
                        $polyline.IsHitTestVisible=$false
                        $polyline.Tag=[pscustomobject]@{ Role='Annotation'; Id=$a.Id }
                        $built.Add($polyline)
                    }
                }
            }
            $visualCache.AddOrUpdate($a, [pscustomobject]@{
                Visuals=$built.ToArray(); Step=$stepNumber; Geometry=$a.Geometry
                Properties=$a.Properties; Kind=$a.Kind; Color=$a.Color
                Opacity=$a.Opacity; StrokeWidth=$a.StrokeWidth
            })
            $desired.AddRange($built)
        }
        # Keep the children that are already in place and replace only from
        # the first difference: a new annotation appends one visual, an undo
        # of the last one removes it.
        $children = $annotationLayer.Children
        $keep = 0
        $limit = [math]::Min($children.Count, $desired.Count)
        while ($keep -lt $limit -and
            [object]::ReferenceEquals($children[$keep], $desired[$keep])) { $keep++ }
        if ($children.Count -gt $keep) {
            $children.RemoveRange($keep, $children.Count - $keep)
        }
        for ($index = $keep; $index -lt $desired.Count; $index++) {
            [void]$children.Add($desired[$index])
        }
        Render-PreviewInteraction
        Update-SnipInspectorReadouts -Context $previewContext
        if ($null -ne $previewContext.RefreshTitleBlock) {
            & $previewContext.RefreshTitleBlock
        }
    }

    function script:Trim-SnipStack {
        # Cap a Stack<T> to its $Max most recent entries (oldest drop off the bottom).
        param($Stack, [int]$Max = $script:UndoStackMaxDepth)
        if ($Stack.Count -le $Max) { return }
        $keep = Get-TrimmedRecent -Items $Stack.ToArray() -MaxDepth $Max
        $Stack.Clear()
        for ($i = $keep.Count - 1; $i -ge 0; $i--) { [void]$Stack.Push($keep[$i]) }
    }

    function script:Snapshot-State {
        $previewContext.UndoStack.Push((New-SnipEditorSnapshot `
            -Annotations $previewContext.Annotations `
            -CropRectangle $previewContext.CropRectangle))
        $previewContext.RedoStack.Clear()
        Trim-SnipStack $previewContext.UndoStack
        $previewContext.EditRevision++
        Update-SnipUndoRedoState
    }

    # Every undo/redo stack change lands here, so the rail's Undo/Redo buttons
    # (and the presentation state the keyboard router reads) never lag the
    # stacks, whichever path - drawing, a button, Ctrl+Z - changed them.
    function script:Update-SnipUndoRedoState {
        if ($null -ne $previewContext.RefreshTitleBlock) {
            & $previewContext.RefreshTitleBlock
        }
        if ($null -ne $syncPresentationCommandState) {
            & $syncPresentationCommandState | Out-Null
            return
        }
        $win.FindName('UndoBtn').IsEnabled = $previewContext.UndoStack.Count -gt 0
        $win.FindName('RedoBtn').IsEnabled = $previewContext.RedoStack.Count -gt 0
    }

    function script:Restore-State {
        # The snapshot leaves its stack here, so its list and crop are handed
        # over as they are: records are never changed in place.
        param($snapshot)
        $previewContext.Annotations.Clear()
        $previewContext.Annotations.AddRange($snapshot.Annotations)
        $previewContext.CropRectangle = $snapshot.CropRectangle
        $state.CropRectangle = $previewContext.CropRectangle
        $previewContext.Draft = $null; $state.Draft = $null
        $previewContext.Interaction = $null
        if ($null -eq (Get-PreviewAnnotationById $previewContext.SelectedAnnotationId)) {
            # Through the one selection setter, so Duplicate/Delete and the
            # Select property row drop the vanished annotation too.
            if ($null -ne $setSelectedAnnotation) {
                & $setSelectedAnnotation $null | Out-Null
            } else {
                $previewContext.SelectedAnnotationId = $null
                $state.SelectionId = $null
            }
        }
        Render-Annotations
    }

    function script:Do-Undo {
        if ($previewContext.UndoStack.Count -eq 0) { return }
        $previewContext.RedoStack.Push((New-SnipEditorSnapshot `
            -Annotations $previewContext.Annotations `
            -CropRectangle $previewContext.CropRectangle))
        Trim-SnipStack $previewContext.RedoStack
        Restore-State $previewContext.UndoStack.Pop()
        $previewContext.EditRevision++
        Update-SnipUndoRedoState
    }

    function script:Do-Redo {
        if ($previewContext.RedoStack.Count -eq 0) { return }
        $previewContext.UndoStack.Push((New-SnipEditorSnapshot `
            -Annotations $previewContext.Annotations `
            -CropRectangle $previewContext.CropRectangle))
        Trim-SnipStack $previewContext.UndoStack
        Restore-State $previewContext.RedoStack.Pop()
        $previewContext.EditRevision++
        Update-SnipUndoRedoState
    }

    # Named color picker. Tests and the real swatch click handler both call
    # this. Also live-updates the foreground of any text box that is
    # currently being edited, so the user sees the color change immediately.
    $pickColor = {
        param([string]$Name)
        if (-not $palette.Contains($Name)) { return }
        $state.ActiveColor = $Name
        $state.ColorPicked = $true
        $activeRgb = $palette[$Name]
        $previewContext.ActiveColor = $Name
        $previewContext.ActiveColorHex = '#FF{0:X2}{1:X2}{2:X2}' -f `
            [int]$activeRgb.R, [int]$activeRgb.G, [int]$activeRgb.B
        # Re-mark the inspector's swatch grid and hex readout in place.
        # Rebuilding the section here would tear down the very swatch whose
        # click is still being routed.
        foreach ($swatchKey in @('Color','StrokeColor')) {
            $swatchEntry = $previewContext.PropertyControls[$swatchKey]
            if ($null -eq $swatchEntry -or
                $null -eq $swatchEntry.PSObject.Properties['Swatches']) { continue }
            foreach ($swatchOption in $swatchEntry.Swatches.GetEnumerator()) {
                $swatchOption.Value.IsChecked = [string]$swatchOption.Key -eq $Name
            }
            if ($null -ne $swatchEntry.ValueText) {
                $swatchEntry.ValueText.Text = ('#{0:X2}{1:X2}{2:X2}' -f `
                    [int]$activeRgb.R, [int]$activeRgb.G, [int]$activeRgb.B)
                $swatchEntry.ValueText.ToolTip = $Name
            }
        }
        if ($state.EditingText) {
            foreach ($child in $highlightLayer.Children) {
                if ($child -is [System.Windows.Controls.TextBox]) {
                    $rgbL = $palette[$Name]
                    $child.Foreground = New-Object System.Windows.Media.SolidColorBrush(
                        (To-WpfColor 255 $rgbL.R $rgbL.G $rgbL.B))
                    $child.BorderBrush = New-Object System.Windows.Media.SolidColorBrush(
                        (To-WpfColor 200 $rgbL.R $rgbL.G $rgbL.B))
                    break
                }
            }
        }
    }.GetNewClosure()

    $previewContext.PickColor = $pickColor

    # Tool toggle interlock — at most one tool active. No tool = pan (Hand) mode.
    $tools = @($highlightBtn, $rectBtn, $arrowBtn, $textBtn)
    foreach ($t in $tools) {
        $t.Add_Checked({
            $me = $this
            foreach ($other in $tools) { if ($other -ne $me) { $other.IsChecked = $false } }
        }.GetNewClosure())
    }
    # No tool checked by default → pan mode is active.
    # Note: $scroller is resolved later (XAML lookup). We bind the cursor
    # refresh to tool-button state changes so it stays in sync as the
    # user toggles tools on/off.
    $updateCursor = {
        $anyTool = $highlightBtn.IsChecked -or $rectBtn.IsChecked -or
                   $arrowBtn.IsChecked     -or $textBtn.IsChecked -or
                   ([string]$previewContext.ActiveTool -in
                       @('Pen','Steps','BlurPixelate','Crop'))
        $highlightLayer.Cursor = if ($anyTool) {
            [System.Windows.Input.Cursors]::Cross
        } else {
            [System.Windows.Input.Cursors]::Hand
        }
    }.GetNewClosure()
    foreach ($t in $tools) {
        $t.Add_Checked($updateCursor)
        $t.Add_Unchecked($updateCursor)
    }
    & $updateCursor   # initial: Hand (no tool)

    $invokeCopy = $null
    $invokeSave = $null
    $invokeNewSnip = $null
    $platformActions = [pscustomobject]@{
        Copy=$null; Save=$null; NewSnip=$null
    }
    $applyPresentationEffect = {
        param($Effect)
        switch ([string]$Effect.Name) {
            'CancelDraft' {
                if ($previewContext.CancelDraft) { & $previewContext.CancelDraft }
            }
            'RefreshActiveChrome' {
                $activeTool = [string]$previewContext.PresentationState.ActiveTool
                # The active tool's own button is never cleared on the way
                # through, so it raises no Unchecked/Checked churn.
                foreach ($buttonName in @('Select','Crop','Pen','Steps')) {
                    if ($buttonName -eq $activeTool) { continue }
                    Set-SnipPreviewActiveChrome `
                        -Control $previewContext.ToolControls[$buttonName] -Active $false | Out-Null
                }
                foreach ($splitName in @('ArrowLine','RectangleEllipse','BlurPixelate')) {
                    if ($splitName -eq $activeTool) { continue }
                    Set-SnipPreviewActiveChrome `
                        -Control $previewContext.SplitControls[$splitName].PrimaryButton `
                        -Active $false | Out-Null
                }
                switch ($activeTool) {
                    'Highlight' { $highlightBtn.IsChecked = $true }
                    'RectangleEllipse' { $rectBtn.IsChecked = $true }
                    'ArrowLine' { $arrowBtn.IsChecked = $true }
                    'Text' { $textBtn.IsChecked = $true }
                    default {
                        foreach ($legacyTool in $tools) { $legacyTool.IsChecked = $false }
                    }
                }
                $activeButton = switch ($activeTool) {
                    'Select' { $previewContext.ToolControls.Select }
                    'Crop' { $previewContext.ToolControls.Crop }
                    'Pen' { $previewContext.ToolControls.Pen }
                    'Steps' { $previewContext.ToolControls.Steps }
                    'ArrowLine' { $previewContext.SplitControls.ArrowLine.PrimaryButton }
                    'RectangleEllipse' { $previewContext.SplitControls.RectangleEllipse.PrimaryButton }
                    'BlurPixelate' { $previewContext.SplitControls.BlurPixelate.PrimaryButton }
                    default { $null }
                }
                if ($null -ne $activeButton) {
                    Set-SnipPreviewActiveChrome -Control $activeButton -Active $true | Out-Null
                }
            }
            'RefreshPropertyIsland' {
                & $previewContext.ApplyPropertyPresentation `
                    ([string]$previewContext.PresentationState.ActiveTool)
            }
            'Copy' { & $platformActions.Copy ([bool]$Effect.CloseAfter) | Out-Null }
            'Save' { & $platformActions.Save }
            'Close' { & $previewContext.CommandRouter.CloseAction }
            'NewSnip' { & $platformActions.NewSnip }
        }
    }.GetNewClosure()
    $toolActivation = @{ Busy = $false; Tool = $null }
    $setStudioTool = {
        param([string]$Tool)
        # Checking a legacy tool toggle below raises its Checked handler, which
        # asks for this same tool again while the outer call is still applying
        # it; the outer call goes on to do all of that work anyway.
        if ($toolActivation.Busy -and $toolActivation.Tool -eq $Tool) { return }
        $outerActivation = @{ Busy = $toolActivation.Busy; Tool = $toolActivation.Tool }
        $toolActivation.Busy = $true; $toolActivation.Tool = $Tool
        try {
            $result = Invoke-SnipPresentationIntent `
                -State $previewContext.PresentationState `
                -Intent ([pscustomobject]@{ Type='ActivateTool'; Tool=$Tool })
            foreach ($effect in $result.Effects) {
                if ([string]$effect.Name -eq 'CancelDraft') { & $applyPresentationEffect $effect }
            }
            $previewContext.PresentationState = $result.State
            $previewContext.ActiveTool = [string]$result.State.ActiveTool
            $state.ActiveStudioTool = [string]$result.State.ActiveTool
            foreach ($effect in $result.Effects) {
                if ([string]$effect.Name -ne 'CancelDraft') { & $applyPresentationEffect $effect }
            }
            # Pen/Steps/Blur/Crop are not in the legacy interlock, so their Checked
            # events never reach the cursor updater; drive it from the one place
            # every tool change lands.
            & $updateCursor
        } finally {
            $toolActivation.Busy = $outerActivation.Busy
            $toolActivation.Tool = $outerActivation.Tool
        }
    }.GetNewClosure()
    $highlightBtn.Add_Checked({ & $setStudioTool 'Highlight' }.GetNewClosure())
    $textBtn.Add_Checked({ & $setStudioTool 'Text' }.GetNewClosure())
    $arrowBtn.Add_Checked({ & $setStudioTool 'ArrowLine' }.GetNewClosure())
    $rectBtn.Add_Checked({ & $setStudioTool 'RectangleEllipse' }.GetNewClosure())
    foreach ($legacySpec in @(
        [pscustomobject]@{ Button=$highlightBtn; Tool='Highlight' },
        [pscustomobject]@{ Button=$textBtn; Tool='Text' },
        [pscustomobject]@{ Button=$arrowBtn; Tool='ArrowLine' },
        [pscustomobject]@{ Button=$rectBtn; Tool='RectangleEllipse' })) {
        $legacyToolName=$legacySpec.Tool
        $legacySpec.Button.Add_Unchecked({
            $anyLegacy=$highlightBtn.IsChecked -or $rectBtn.IsChecked -or
                $arrowBtn.IsChecked -or $textBtn.IsChecked
            if(-not $anyLegacy -and $previewContext.ActiveTool -eq $legacyToolName){
                $previewContext.PresentationState.ActiveTool=''
                $previewContext.ActiveTool=$null
                $state.ActiveStudioTool=$null
            }
        }.GetNewClosure())
    }

    $previewContext.SplitControls.ArrowLine.PrimaryButton.Add_Click({
        & $setStudioTool 'ArrowLine'
    }.GetNewClosure())
    $previewContext.SplitControls.RectangleEllipse.PrimaryButton.Add_Click({
        & $setStudioTool 'RectangleEllipse'
    }.GetNewClosure())
    $previewContext.SplitControls.BlurPixelate.PrimaryButton.Add_Click({
        & $setStudioTool 'BlurPixelate'
    }.GetNewClosure())
    # Choosing an alternate shape restyles the primary button in place — glyph,
    # mnemonic label, accessible name and the menu's own check state — so the
    # band always reports which of the two shapes the next drag will draw.
    $applySplitSubtype = {
        param([string]$SplitName,[string]$Subtype)
        $split = $previewContext.SplitControls[$SplitName]
        $split.DefaultCommand = $Subtype
        $presentation = switch ($Subtype) {
            'Arrow' { @(0xE72A,'Arrow') }
            'Line' { @(0xE738,'Line') }
            'Rectangle' { @(0xE739,'Rectangle') }
            'Ellipse' { @(0xEA3A,'Ellipse') }
            'Blur' { @(0xEB42,'Blur') }
            'Pixelate' { @(0xECA5,'Pixelate') }
            default { $null }
        }
        if ($null -ne $presentation) {
            $split.Glyph.Text = [string][char][int]$presentation[0]
            $split.Label.Text = [string]$presentation[1]
        }
        [System.Windows.Automation.AutomationProperties]::SetName(
            $split.PrimaryButton, "$($previewContext.ToolMetadata[$SplitName].DisplayName) tool, selected subtype $Subtype")
        foreach ($entry in $split.MenuItems.GetEnumerator()) {
            $entry.Value.IsChecked = [string]$entry.Key -eq $Subtype
        }
    }.GetNewClosure()
    $previewContext.ApplySplitSubtype = $applySplitSubtype
    foreach ($splitSpec in @(
        [pscustomobject]@{ Split='ArrowLine'; Subtypes=@('Arrow','Line') },
        [pscustomobject]@{ Split='RectangleEllipse'; Subtypes=@('Rectangle','Ellipse') },
        [pscustomobject]@{ Split='BlurPixelate'; Subtypes=@('Blur','Pixelate') })) {
        $splitName = [string]$splitSpec.Split
        foreach ($subtype in $splitSpec.Subtypes) {
            $selectedSubtype = [string]$subtype
            $selectedSplit = $splitName
            $previewContext.SplitControls[$splitName].MenuItems[$subtype].Add_Click({
                & $applySplitSubtype $selectedSplit $selectedSubtype
                if ($null -ne $previewContext.SplitControls[$selectedSplit].CloseOptions) {
                    & $previewContext.SplitControls[$selectedSplit].CloseOptions
                }
                & $setStudioTool $selectedSplit
            }.GetNewClosure())
        }
    }
    $previewContext.ToolControls.Select.Add_Click({ & $setStudioTool 'Select' }.GetNewClosure())
    $previewContext.ToolControls.Crop.Add_Click({ & $setStudioTool 'Crop' }.GetNewClosure())
    $previewContext.ToolControls.Pen.Add_Click({ & $setStudioTool 'Pen' }.GetNewClosure())
    $previewContext.ToolControls.Steps.Add_Click({ & $setStudioTool 'Steps' }.GetNewClosure())
    # These tools stay on until another tool replaces them, so the checked
    # state mirrors ActiveTool: a toggle (e.g. through UI Automation) onto an
    # inactive tool activates it, and toggling the active tool off is undone.
    foreach ($toggleToolName in @('Select','Crop','Pen','Steps','BlurPixelate')) {
        $toggleTool = $toggleToolName
        $toggleControl = $previewContext.ToolControls[$toggleTool]
        $toggleControl.Add_Checked({
            if ([string]$previewContext.ActiveTool -ne $toggleTool) {
                & $setStudioTool $toggleTool
            }
        }.GetNewClosure())
        $toggleControl.Add_Unchecked({
            if ([string]$previewContext.ActiveTool -eq $toggleTool) {
                $this.IsChecked = $true
            }
        }.GetNewClosure())
    }
    # ---- Named core helpers (closures so tests can drive them directly) ----

    $beginPan = {
        param([System.Windows.Point]$SvPoint)
        $state.Panning    = $true
        $state.PanStartSv = $SvPoint
        $state.PanOrigX   = $scroller.HorizontalOffset
        $state.PanOrigY   = $scroller.VerticalOffset
        $highlightLayer.Cursor = [System.Windows.Input.Cursors]::SizeAll
        try { $highlightLayer.CaptureMouse() | Out-Null } catch {}
    }.GetNewClosure()

    $updatePan = {
        param([System.Windows.Point]$SvPoint)
        if (-not $state.Panning) { return }
        $dx = $SvPoint.X - $state.PanStartSv.X
        $dy = $SvPoint.Y - $state.PanStartSv.Y
        $scroller.ScrollToHorizontalOffset($state.PanOrigX - $dx)
        $scroller.ScrollToVerticalOffset(  $state.PanOrigY - $dy)
    }.GetNewClosure()

    $endPan = {
        $state.TemporaryPan = $false
        if (-not $state.Panning) {
            $highlightLayer.Cursor = [System.Windows.Input.Cursors]::Hand
            return
        }
        $state.Panning = $false
        try { $highlightLayer.ReleaseMouseCapture() } catch {}
        $highlightLayer.Cursor = [System.Windows.Input.Cursors]::Hand
    }.GetNewClosure()

    # Context owns annotation draft semantics and the active interaction.
    # The legacy state fields are kept as reference mirrors for older preview
    # helpers and the interactive harness; no caller writes them independently.
    $setAnnotationDraft = {
        param([AllowNull()]$Draft)
        $clearedAnnotation = $null -eq $Draft -and
            $null -ne $previewContext.Draft -and
            $previewContext.Draft.Kind -eq 'Annotation'
        $previewContext.Draft = $Draft
        $state.Draft = $Draft
        if ($null -eq $Draft) {
            if ($null -ne $previewContext.Interaction -and
                $previewContext.Interaction.Kind -eq 'Annotation') {
                $previewContext.Interaction = $null
            }
            $state.Drawing = $false
            $state.DrawingTool = $null
            $state.AnchorCanvas = $null
            $state.DraftRect = $null
            if ($clearedAnnotation) {
                $previewContext.AnnotationDraftClearCount++
            }
            return
        }
        $previewContext.Interaction = [pscustomobject][ordered]@{
            Kind = 'Annotation'
            Mode = 'Create'
            Draft = $Draft
        }
        $state.Drawing = $true
        $state.DrawingTool = $Draft.Tool
        $state.AnchorCanvas = $Draft.Anchor
        $state.DraftRect = $Draft.Visual
    }.GetNewClosure()

    # Maps a draw-tool token onto the property-row bucket that owns its
    # Colour/Width/Opacity/Fill, and onto the annotation Kind it commits.
    $toolPropertyKey = {
        param([string]$Tool)
        switch ([string]$Tool) {
            'highlight' { 'Highlight' }
            'rect' { 'RectangleEllipse' }
            'ellipse' { 'RectangleEllipse' }
            'arrow' { 'ArrowLine' }
            'line' { 'ArrowLine' }
            'pen' { 'Pen' }
            'step' { 'Steps' }
            'blur' { 'BlurPixelate' }
            'pixelate' { 'BlurPixelate' }
            default { 'Select' }
        }
    }.GetNewClosure()
    $recordKindForTool = {
        param([string]$Tool)
        switch ([string]$Tool) {
            'highlight' { 'Highlight' }
            'rect' { 'Rectangle' }
            'ellipse' { 'Ellipse' }
            'arrow' { 'Arrow' }
            'line' { 'Line' }
            'pen' { 'Pen' }
            'step' { 'Step' }
            'blur' { 'Blur' }
            'pixelate' { 'Pixelate' }
            default { 'Rectangle' }
        }
    }.GetNewClosure()
    # The property row is the single source of truth for a new annotation's
    # width, opacity and fill. Context.ToolProperties is seeded with exactly the
    # constants the editor used before, so an untouched row draws as it always did.
    $getToolProperties = {
        param([string]$Tool)
        $key = & $toolPropertyKey $Tool
        $stored = $previewContext.ToolProperties[$key]
        [pscustomobject][ordered]@{
            Key = $key
            Width = if ($null -ne $stored) {
                [math]::Max(0.5,[double]$stored.Width)
            } else { 3.0 }
            Opacity = if ($null -ne $stored) {
                [math]::Max(0.0,[math]::Min(1.0,[double]$stored.Opacity))
            } else { 1.0 }
            Fill = if ($null -ne $stored) { [bool]$stored.Fill } else { $false }
        }
    }.GetNewClosure()

    $beginDraw = {
        param([string]$Tool, [System.Windows.Point]$P)
        # The highlighter starts on yellow until the user picks a colour; every
        # other tool starts on the coral mark colour.
        $colorName = if ($Tool -eq 'highlight' -and -not $state.ColorPicked -and
                $state.ActiveColor -eq $markDefaultColor) {
            $highlightDefaultColor
        } else { $state.ActiveColor }
        $rgb = $palette[$colorName]
        $visual = $null
        $kind = & $recordKindForTool $Tool
        $toolProperties = & $getToolProperties $Tool
        $strokeWidth = [double]$toolProperties.Width
        $opacity = [double]$toolProperties.Opacity
        $fillAlpha = [int][math]::Round(255.0 * $opacity)
        $geometry = if ($Tool -in @('arrow','line')) {
            [pscustomobject][ordered]@{
                Type='Line'
                Start=[pscustomobject]@{ X=$P.X; Y=$P.Y }
                End=[pscustomobject]@{ X=$P.X; Y=$P.Y }
            }
        } elseif ($Tool -eq 'pen') {
            # A list the stroke appends to; the record is built once on commit.
            $penPoints = [System.Collections.Generic.List[object]]::new()
            $penPoints.Add([pscustomobject]@{ X=[int]$P.X; Y=[int]$P.Y })
            [pscustomobject][ordered]@{ Type='Points'; Points=$penPoints }
        } else {
            [pscustomobject][ordered]@{
                Type='Bounds'; X=$P.X; Y=$P.Y; Width=0.0; Height=0.0
            }
        }
        $headVisual = $null
        if ($Tool -in @('arrow','line')) {
            $arrowBrush = New-Object System.Windows.Media.SolidColorBrush(
                (To-WpfColor $fillAlpha $rgb.R $rgb.G $rgb.B))
            $line = New-Object System.Windows.Shapes.Line
            $line.X1 = $P.X; $line.Y1 = $P.Y; $line.X2 = $P.X; $line.Y2 = $P.Y
            $line.Stroke = $arrowBrush
            $line.StrokeThickness = $strokeWidth
            $line.StrokeStartLineCap = 'Round'
            $line.StrokeEndLineCap   = 'Round'
            $line.IsHitTestVisible = $false
            [void]$interactionLayer.Children.Add($line)
            if ($Tool -eq 'arrow') {
                # The draft carries the same filled head the committed arrow gets,
                # so the shape does not change under the pointer on mouse-up.
                $headVisual = New-Object System.Windows.Shapes.Polygon
                $headVisual.Fill = $arrowBrush
                $headVisual.IsHitTestVisible = $false
                [void]$interactionLayer.Children.Add($headVisual)
            }
            $visual = $line
        } elseif ($Tool -eq 'pen') {
            $stroke = New-Object System.Windows.Shapes.Polyline
            $stroke.Stroke = New-Object System.Windows.Media.SolidColorBrush(
                (To-WpfColor $fillAlpha $rgb.R $rgb.G $rgb.B))
            $stroke.StrokeThickness = $strokeWidth
            $stroke.StrokeStartLineCap = 'Round'
            $stroke.StrokeEndLineCap = 'Round'
            $stroke.StrokeLineJoin = 'Round'
            $stroke.IsHitTestVisible = $false
            $stroke.Points.Add([System.Windows.Point]::new($P.X,$P.Y))
            [void]$interactionLayer.Children.Add($stroke)
            $visual = $stroke
        } else {
            $shape = if ($Tool -eq 'ellipse') {
                New-Object System.Windows.Shapes.Ellipse
            } else {
                New-Object System.Windows.Shapes.Rectangle
            }
            if ($Tool -eq 'highlight' -or
                ($toolProperties.Fill -and $Tool -in @('rect','ellipse'))) {
                $shape.Fill = New-Object System.Windows.Media.SolidColorBrush(
                    (To-WpfColor $fillAlpha $rgb.R $rgb.G $rgb.B))
            }
            $shape.Stroke = New-Object System.Windows.Media.SolidColorBrush(
                (To-WpfColor 220 $rgb.R $rgb.G $rgb.B))
            $shape.StrokeThickness = $strokeWidth
            if ($Tool -in @('blur','pixelate')) {
                # Nothing is obscured until the drag commits, so the draft states
                # the region with a marching-ants outline rather than a fake blur.
                $dashes = [System.Windows.Media.DoubleCollection]::new()
                $dashes.Add(4.0); $dashes.Add(3.0)
                $shape.StrokeDashArray = $dashes
                $shape.Fill = New-Object System.Windows.Media.SolidColorBrush(
                    (To-WpfColor 40 $rgb.R $rgb.G $rgb.B))
            }
            $shape.IsHitTestVisible = $false
            [System.Windows.Controls.Canvas]::SetLeft($shape, $P.X)
            [System.Windows.Controls.Canvas]::SetTop($shape,  $P.Y)
            $shape.Width = 0; $shape.Height = 0
            [void]$interactionLayer.Children.Add($shape)
            $visual = $shape
        }
        $candidateProperties = [ordered]@{}
        if ($toolProperties.Fill -and $Tool -in @('rect','ellipse')) {
            $candidateProperties.Fill = $true
        }
        & $setAnnotationDraft ([pscustomobject][ordered]@{
            Kind='Annotation'; Tool=$Tool; RecordKind=$kind; Anchor=$P
            Candidate=[pscustomobject][ordered]@{
                Kind=$kind; Geometry=$geometry; Color=$colorName
                StrokeWidth=$strokeWidth; Opacity=$opacity
                Properties=$candidateProperties
            }
            Visual=$visual
            HeadVisual=$headVisual
        })
        try { $highlightLayer.CaptureMouse() | Out-Null } catch {}
    }.GetNewClosure()

    $updateDraw = {
        param([System.Windows.Point]$P)
        $draft = $previewContext.Draft
        if ($null -eq $draft -or $draft.Kind -ne 'Annotation' -or
            $null -eq $draft.Visual) { return }
        if ($draft.Tool -eq 'pen') {
            # Sampled in canvas space so the min-distance filter stays honest at
            # any zoom; the record is converted to image space once on commit.
            $points = $draft.Candidate.Geometry.Points
            $sample = Get-SnipFreehandSample -Last $points[$points.Count - 1] `
                -X $P.X -Y $P.Y -MinimumDistance 2.0
            if ($null -ne $sample) {
                $points.Add($sample)
                $draft.Visual.Points.Add(
                    [System.Windows.Point]::new([double]$sample.X,[double]$sample.Y))
            }
            return
        }
        if ($draft.Tool -in @('arrow','line')) {
            $draft.Visual.X2 = $P.X
            $draft.Visual.Y2 = $P.Y
            $draft.Candidate.Geometry.End = [pscustomobject]@{ X=$P.X; Y=$P.Y }
            $headVisual = if ($null -ne $draft.PSObject.Properties['HeadVisual']) {
                $draft.HeadVisual
            } else { $null }
            if ($null -ne $headVisual) {
                $headVisual.Points.Clear()
                $draftArrow = Get-SnipArrowGeometry `
                    -StartX $draft.Visual.X1 -StartY $draft.Visual.Y1 `
                    -EndX $P.X -EndY $P.Y `
                    -StrokeWidth ([double]$draft.Candidate.StrokeWidth)
                if ($draftArrow.Length -gt 0) {
                    $draft.Visual.X2 = $draftArrow.ShaftEndX
                    $draft.Visual.Y2 = $draftArrow.ShaftEndY
                    foreach ($vertex in @(
                        @($draftArrow.TipX,$draftArrow.TipY),
                        @($draftArrow.LeftX,$draftArrow.LeftY),
                        @($draftArrow.RightX,$draftArrow.RightY))) {
                        $headVisual.Points.Add(
                            [System.Windows.Point]::new($vertex[0],$vertex[1]))
                    }
                }
            }
        } else {
            $r = Get-DragRectangle -AnchorX $draft.Anchor.X -AnchorY $draft.Anchor.Y `
                -CurrentX $P.X -CurrentY $P.Y
            [System.Windows.Controls.Canvas]::SetLeft($draft.Visual, $r.X)
            [System.Windows.Controls.Canvas]::SetTop($draft.Visual,  $r.Y)
            $draft.Visual.Width  = $r.Width
            $draft.Visual.Height = $r.Height
            $draft.Candidate.Geometry = [pscustomobject][ordered]@{
                Type='Bounds'; X=$r.X; Y=$r.Y; Width=$r.Width; Height=$r.Height
            }
        }
    }.GetNewClosure()

    $getNextAnnotationZ = {
        if ($previewContext.Annotations.Count -eq 0) { return 0.0 }
        $maximum = @($previewContext.Annotations | ForEach-Object {
            if ($null -ne $_.PSObject.Properties['Z']) { [double]$_.Z } else { 0.0 }
        } | Measure-Object -Maximum).Maximum
        [double]$maximum + 1.0
    }.GetNewClosure()

    $openText = {
        param([System.Windows.Point]$P)
        $b = Get-DisplayedImageBounds
        if (-not $b) { return $null }

        # Locals the inner $commit closure needs to capture. PS's chained
        # GetNewClosure() does not propagate outer-closure captures into a
        # nested .GetNewClosure(), so we must materialize them as real
        # locals here before creating $commit.
        $stateL    = $state
        $winL      = $win
        $hlLayerL  = $highlightLayer
        $textBtnL  = $textBtn
        $paletteL  = $palette
        $bL        = $b
        $getNextAnnotationZL = $getNextAnnotationZ

        # The Text tool's inspector values: size, weight and plate.
        $textTool = $previewContext.ToolProperties.Text
        $textStyleL = Get-SnipTextStyle -Color ([string]$state.ActiveColor) `
            -Properties ([ordered]@{
                FontSize=[double]$textTool.FontSize; FontWeight=[string]$textTool.Weight
                Background=[bool]$textTool.Background
            })
        $tb = New-Object System.Windows.Controls.TextBox
        $tb.Background = $textEditBackgroundBrush
        if ($textStyleL.Background) {
            $tb.Background = if ($textStyleL.Plate -eq 'White') {
                [System.Windows.Media.Brushes]::White
            } else { [System.Windows.Media.Brushes]::Black }
        }
        $rgb = $palette[$state.ActiveColor]
        $tb.Foreground = New-Object System.Windows.Media.SolidColorBrush(
            (To-WpfColor 255 $rgb.R $rgb.G $rgb.B))
        $tb.BorderBrush = New-Object System.Windows.Media.SolidColorBrush(
            (To-WpfColor 200 $rgb.R $rgb.G $rgb.B))
        $tb.BorderThickness = New-Object System.Windows.Thickness 1
        $tb.FontFamily = New-Object System.Windows.Media.FontFamily 'Segoe UI'
        $tb.FontWeight = ConvertTo-SnipFontWeight -Weight $textStyleL.Weight
        $tb.FontSize   = [double]$textStyleL.FontSize
        $tb.Padding    = New-Object System.Windows.Thickness 4, 1, 4, 1
        $tb.MinWidth   = 80
        [System.Windows.Controls.Canvas]::SetLeft($tb, $P.X)
        [System.Windows.Controls.Canvas]::SetTop($tb,  $P.Y)
        [void]$highlightLayer.Children.Add($tb)
        $state.EditingText = $true

        # Reentrance guard: ClearFocus / Children.Remove can synchronously
        # fire LostFocus on the TextBox and recurse back into $commit. Using
        # a hashtable field so the mutation propagates across invocations.
        $commitGuard = @{ Done = $false }
        $commit = {
            if ($commitGuard.Done) { return }
            $commitGuard.Done = $true
            $stateL.EditingText = $false
            $text = $tb.Text
            try { [System.Windows.Input.Keyboard]::ClearFocus() } catch {}
            try { [System.Windows.Input.Mouse]::Capture($null) } catch {}
            try { $winL.Focus() | Out-Null } catch {}
            [void]$hlLayerL.Children.Remove($tb)
            if ([string]::IsNullOrWhiteSpace($text)) { return }
            $imgX = [int][math]::Round(($P.X - $bL.X) / $bL.Scale)
            $imgY = [int][math]::Round(($P.Y - $bL.Y) / $bL.Scale)
            $fontSize = [int][math]::Round([double]$textStyleL.FontSize / $bL.Scale)
            Snapshot-State
            $textProperties = [ordered]@{ Text=$text; FontSize=$fontSize }
            $textWidth = [math]::Max(1,[int][math]::Ceiling(
                $text.Length * $fontSize * 0.6))
            $textHeight = [math]::Max(1,[int][math]::Ceiling($fontSize * 1.3))
            if ($textStyleL.Weight -ne 'Semibold') {
                $textProperties.FontWeight = [string]$textStyleL.Weight
            }
            if ($textStyleL.Background) {
                # A plated label's bounds are the plate: the measured text
                # plus its padding, so the editor and the export fill the same
                # rectangle and selection hugs what the user sees.
                $textProperties.Background = $true
                $measured = [System.Windows.Media.FormattedText]::new($text,
                    [System.Globalization.CultureInfo]::CurrentUICulture,
                    [System.Windows.FlowDirection]::LeftToRight,
                    [System.Windows.Media.Typeface]::new(
                        [System.Windows.Media.FontFamily]::new('Segoe UI'),
                        [System.Windows.FontStyles]::Normal,
                        (ConvertTo-SnipFontWeight -Weight $textStyleL.Weight),
                        [System.Windows.FontStretches]::Normal),
                    [double]$fontSize, [System.Windows.Media.Brushes]::Black, 1.0)
                $textWidth = [int][math]::Ceiling(
                    $measured.WidthIncludingTrailingWhitespace + 2 * $textStyleL.PaddingX)
                $textHeight = [int][math]::Ceiling(
                    $measured.Height + 2 * $textStyleL.PaddingY)
            }
            [void]$stateL.Annotations.Add((New-SnipAnnotation -Kind Text `
                -Geometry ([pscustomobject]@{
                    Type='TextBounds'; X=$imgX; Y=$imgY
                    Width=$textWidth; Height=$textHeight
                }) -Color $stateL.ActiveColor -StrokeWidth 1 -Opacity 1 `
                -Properties $textProperties `
                -Z (& $getNextAnnotationZL)))
            Render-Annotations
        }.GetNewClosure()

        $tb.Add_KeyDown({
            if ($_.Key -eq 'Enter') {
                & $commit
                $textBtnL.IsChecked = $false
                $_.Handled = $true
            }
            elseif ($_.Key -eq 'Escape') {
                $commitGuard.Done = $true
                $stateL.EditingText = $false
                [void]$hlLayerL.Children.Remove($tb)
                try { [System.Windows.Input.Keyboard]::ClearFocus() } catch {}
                try { $hlLayerL.Focus() | Out-Null } catch {}
                $_.Handled = $true
            }
        }.GetNewClosure())
        $tb.Add_LostFocus({ & $commit }.GetNewClosure())
        try { $tb.Focus() | Out-Null } catch {}
        # Tests and external callers can drive commit via $tb.Tag
        $tb.Tag = $commit
        return $tb
    }.GetNewClosure()

    $finishDraw = {
        $draft = $previewContext.Draft
        if ($null -eq $draft -or $draft.Kind -ne 'Annotation') { return }
        $visual = $draft.Visual
        if ($null -ne $visual) {
            [void]$interactionLayer.Children.Remove($visual)
        }
        if ($null -ne $draft.PSObject.Properties['HeadVisual'] -and
            $null -ne $draft.HeadVisual) {
            [void]$interactionLayer.Children.Remove($draft.HeadVisual)
        }
        & $setAnnotationDraft $null
        try { $highlightLayer.ReleaseMouseCapture() } catch {}
        $b = Get-DisplayedImageBounds
        if (-not $b) {
            Render-PreviewInteraction
            return
        }
        $candidate = $draft.Candidate
        if ($draft.Tool -in @('arrow','line')) {
            $start = $candidate.Geometry.Start
            $end = $candidate.Geometry.End
            $dx = $end.X - $start.X; $dy = $end.Y - $start.Y
            if ([math]::Sqrt($dx * $dx + $dy * $dy) -lt 6) {
                Render-PreviewInteraction
                return
            }
            $x1 = [int][math]::Round(($start.X - $b.X) / $b.Scale)
            $y1 = [int][math]::Round(($start.Y - $b.Y) / $b.Scale)
            $x2 = [int][math]::Round(($end.X - $b.X) / $b.Scale)
            $y2 = [int][math]::Round(($end.Y - $b.Y) / $b.Scale)
            Snapshot-State
            [void]$previewContext.Annotations.Add((New-SnipAnnotation `
                -Kind ([string]$candidate.Kind) `
                -Geometry ([pscustomobject]@{
                    Type='Line'
                    Start=[pscustomobject]@{ X=$x1; Y=$y1 }
                    End=[pscustomobject]@{ X=$x2; Y=$y2 }
                }) -Color $candidate.Color -StrokeWidth $candidate.StrokeWidth `
                -Opacity $candidate.Opacity `
                -Properties ([ordered]@{}) -Z (& $getNextAnnotationZ)))
            Render-Annotations
            return
        }
        if ($draft.Tool -eq 'pen') {
            $imagePoints = [System.Collections.Generic.List[object]]::new()
            $maxX = $Bitmap.Width - 1; $maxY = $Bitmap.Height - 1
            foreach ($point in $candidate.Geometry.Points) {
                $imagePoints.Add([pscustomobject]@{
                    X = [int][math]::Max(0,[math]::Min($maxX,
                        [math]::Round(([double]$point.X - $b.X) / $b.Scale)))
                    Y = [int][math]::Max(0,[math]::Min($maxY,
                        [math]::Round(([double]$point.Y - $b.Y) / $b.Scale)))
                })
            }
            # One tap is a dot, not a stroke; drop it rather than store a
            # zero-extent path the selection maths cannot resize.
            if ($imagePoints.Count -lt 2) {
                Render-PreviewInteraction
                return
            }
            Snapshot-State
            [void]$previewContext.Annotations.Add((New-SnipAnnotation -Kind Pen `
                -Geometry ([pscustomobject]@{
                    Type='Points'; Points=@($imagePoints.ToArray())
                }) -Color $candidate.Color -StrokeWidth $candidate.StrokeWidth `
                -Opacity $candidate.Opacity `
                -Properties ([ordered]@{}) -Z (& $getNextAnnotationZ)))
            Render-Annotations
            return
        }
        if ($candidate.Geometry.Width -lt 3 -or $candidate.Geometry.Height -lt 3) {
            Render-PreviewInteraction
            return
        }
        $canvasX = [double]$candidate.Geometry.X
        $canvasY = [double]$candidate.Geometry.Y
        $rawX = [int][math]::Round(($canvasX - $b.X) / $b.Scale)
        $rawY = [int][math]::Round(($canvasY - $b.Y) / $b.Scale)
        $rawW = [int][math]::Round($candidate.Geometry.Width  / $b.Scale)
        $rawH = [int][math]::Round($candidate.Geometry.Height / $b.Scale)
        $clamped = Get-ClampedAnnotationRect -X $rawX -Y $rawY -Width $rawW -Height $rawH `
            -BitmapWidth $Bitmap.Width -BitmapHeight $Bitmap.Height
        Snapshot-State
        [void]$previewContext.Annotations.Add((New-SnipAnnotation `
            -Kind $candidate.Kind `
            -Geometry ([pscustomobject]@{
                Type='Bounds'; X=$clamped.X; Y=$clamped.Y
                Width=$clamped.Width; Height=$clamped.Height
            }) -Color $candidate.Color -StrokeWidth $candidate.StrokeWidth `
            -Opacity $candidate.Opacity -Properties $candidate.Properties `
            -Z (& $getNextAnnotationZ)))
        Render-Annotations
    }.GetNewClosure()

    # Steps is a click tool, not a drag tool: one click drops one badge. The
    # badge carries no number of its own — Get-SnipStepNumbering derives it from
    # creation order at render time, so deleting or undoing one renumbers the rest.
    $placeStep = {
        param([System.Windows.Point]$P)
        $b = Get-DisplayedImageBounds
        if (-not $b) { return $null }
        $toolProperties = & $getToolProperties 'step'
        $centerX = ([double]$P.X - $b.X) / $b.Scale
        $centerY = ([double]$P.Y - $b.Y) / $b.Scale
        $badge = Get-SnipStepBadgeGeometry -CenterX $centerX -CenterY $centerY `
            -StrokeWidth ([double]$toolProperties.Width)
        $clamped = Get-ClampedAnnotationRect -X $badge.X -Y $badge.Y `
            -Width $badge.Width -Height $badge.Height `
            -BitmapWidth $Bitmap.Width -BitmapHeight $Bitmap.Height
        Snapshot-State
        $record = New-SnipAnnotation -Kind Step -Geometry ([pscustomobject]@{
                Type='StepBounds'; X=$clamped.X; Y=$clamped.Y
                Width=$clamped.Width; Height=$clamped.Height
            }) -Color $state.ActiveColor `
            -StrokeWidth ([double]$toolProperties.Width) `
            -Opacity ([double]$toolProperties.Opacity) `
            -Properties ([ordered]@{ FontSize=[int]$badge.FontSize }) `
            -Z (& $getNextAnnotationZ)
        [void]$previewContext.Annotations.Add($record)
        Render-Annotations
        $record
    }.GetNewClosure()
    $previewContext.PlaceStep = $placeStep

    $setSelectedAnnotation = {
        param([AllowNull()][string]$Id)
        if (-not [string]::IsNullOrWhiteSpace($Id) -and
            $null -eq (Get-PreviewAnnotationById $Id)) {
            $Id = $null
        }
        $previewContext.SelectedAnnotationId = $Id
        $state.SelectionId = $Id
        $win.FindName('DuplicateBtn').IsEnabled = `
            -not [string]::IsNullOrWhiteSpace($Id)
        $win.FindName('DeleteBtn').IsEnabled = `
            -not [string]::IsNullOrWhiteSpace($Id)
        if ($previewContext.ActiveTool -eq 'Select') {
            Set-SnipPropertyIsland -Context $previewContext -Tool Select | Out-Null
        }
        Render-PreviewInteraction
        $Id
    }.GetNewClosure()

    $getResizeHandleAt = {
        param([System.Windows.Point]$Point)
        $annotation = Get-PreviewAnnotationById $previewContext.SelectedAnnotationId
        if ($null -eq $annotation) { return $null }
        $zoom = if ($layoutScale.ScaleX -gt 0) { [double]$layoutScale.ScaleX } else { 1.0 }
        $tolerance = 7.0 / $zoom
        if ($annotation.Geometry.Type -eq 'Line') {
            foreach ($endpoint in @(
                [pscustomobject]@{ Name='Start'; Point=$annotation.Geometry.Start },
                [pscustomobject]@{ Name='End'; Point=$annotation.Geometry.End })) {
                $dx=$Point.X-[double]$endpoint.Point.X
                $dy=$Point.Y-[double]$endpoint.Point.Y
                if ([math]::Sqrt($dx*$dx+$dy*$dy) -le $tolerance) {
                    return $endpoint.Name
                }
            }
            return $null
        }
        $bounds = Get-PreviewAnnotationBounds $annotation
        if ($null -eq $bounds) { return $null }
        $centers = [ordered]@{
            TopLeft=@(([double]$bounds.X),([double]$bounds.Y))
            Top=@(([double]$bounds.X+([double]$bounds.Width/2.0)),([double]$bounds.Y))
            TopRight=@(([double]$bounds.X+[double]$bounds.Width),([double]$bounds.Y))
            Right=@(([double]$bounds.X+[double]$bounds.Width),
                ([double]$bounds.Y+([double]$bounds.Height/2.0)))
            BottomRight=@(([double]$bounds.X+[double]$bounds.Width),
                ([double]$bounds.Y+[double]$bounds.Height))
            Bottom=@(([double]$bounds.X+([double]$bounds.Width/2.0)),
                ([double]$bounds.Y+[double]$bounds.Height))
            BottomLeft=@(([double]$bounds.X),([double]$bounds.Y+[double]$bounds.Height))
            Left=@(([double]$bounds.X),
                ([double]$bounds.Y+([double]$bounds.Height/2.0)))
        }
        foreach ($entry in $centers.GetEnumerator()) {
            $dx=$Point.X-[double]$entry.Value[0]
            $dy=$Point.Y-[double]$entry.Value[1]
            if ([math]::Sqrt($dx*$dx+$dy*$dy) -le $tolerance) {
                return [string]$entry.Key
            }
        }
        $null
    }.GetNewClosure()

    $beginSelectGesture = {
        param([System.Windows.Point]$Point)
        $highlightLayer.Focus() | Out-Null
        $handle = & $getResizeHandleAt $Point
        $selectedId = $previewContext.SelectedAnnotationId
        if ($null -eq $handle) {
            $selectedId = Select-SnipAnnotation -Annotations $previewContext.Annotations `
                -ImageX $Point.X -ImageY $Point.Y `
                -Tolerance (6.0/[math]::Max(0.05,[double]$layoutScale.ScaleX))
            if ([string]::IsNullOrWhiteSpace([string]$selectedId)) {
                & $setSelectedAnnotation $null | Out-Null
                $previewContext.Interaction = $null
                return
            }
            & $setSelectedAnnotation $selectedId | Out-Null
        }
        $original = Get-PreviewAnnotationById $selectedId
        if ($null -eq $original) { return }
        $previewContext.Interaction = [pscustomobject][ordered]@{
            Kind='Select'; Mode=if($null -ne $handle){'Resize'}else{'Move'}
            Handle=$handle; Start=$Point
            Original=$null; Candidate=$null
            Changed=$false
        }
        # Nothing changes the fresh copy, so it is also the first candidate.
        $previewContext.Interaction.Original = Copy-SnipAnnotation -Annotation $original
        $previewContext.Interaction.Candidate = $previewContext.Interaction.Original
        try { $highlightLayer.CaptureMouse() | Out-Null } catch {}
        Render-PreviewInteraction
    }.GetNewClosure()

    $updateSelectGesture = {
        param([System.Windows.Point]$Point)
        $interaction = $previewContext.Interaction
        if ($null -eq $interaction -or $interaction.Kind -ne 'Select') { return }
        $deltaX=[int][math]::Round($Point.X-[double]$interaction.Start.X)
        $deltaY=[int][math]::Round($Point.Y-[double]$interaction.Start.Y)
        try {
            $candidate = if ($interaction.Mode -eq 'Resize') {
                Resize-SnipAnnotation -Annotation $interaction.Original `
                    -Handle $interaction.Handle -DeltaX $deltaX -DeltaY $deltaY `
                    -SourceWidth $Bitmap.Width -SourceHeight $Bitmap.Height
            } else {
                Move-SnipAnnotation -Annotation $interaction.Original `
                    -DeltaX $deltaX -DeltaY $deltaY `
                    -SourceWidth $Bitmap.Width -SourceHeight $Bitmap.Height
            }
        } catch [System.ArgumentException] {
            # A transient pointer sample may exactly collapse a Line or Points
            # extent. Keep the last valid immutable candidate; release or a
            # later valid sample remains safe and unexpected faults still escape.
            Render-PreviewInteraction
            return
        }
        $interaction.Candidate = $candidate
        $interaction.Changed = -not (Test-PreviewAnnotationEqual `
            $interaction.Original $candidate)
        Render-PreviewInteraction
    }.GetNewClosure()

    $completeSelectGesture = {
        $interaction = $previewContext.Interaction
        if ($null -eq $interaction -or $interaction.Kind -ne 'Select') { return }
        $previewContext.Interaction = $null
        try { $highlightLayer.ReleaseMouseCapture() } catch {}
        if ($interaction.Changed) {
            $index = Get-PreviewAnnotationIndexById $interaction.Original.Id
            if ($index -ge 0) {
                Snapshot-State
                # The candidate is a fresh record nothing else will change.
                $previewContext.Annotations[$index] = $interaction.Candidate
            }
        }
        Render-Annotations
    }.GetNewClosure()

    $cancelSelectGesture = {
        if ($null -ne $previewContext.Interaction -and
            $previewContext.Interaction.Kind -eq 'Select') {
            $previewContext.Interaction = $null
            try { $highlightLayer.ReleaseMouseCapture() } catch {}
            Render-PreviewInteraction
        }
    }.GetNewClosure()

    $getCropHandleAt = {
        param([System.Windows.Point]$Point)
        $crop = if ($null -ne $previewContext.Draft -and
            $previewContext.Draft.Kind -eq 'Crop') {
            $previewContext.Draft.Candidate
        } else { $previewContext.CropRectangle }
        if ($null -eq $crop) { return $null }
        $zoom=[math]::Max(0.05,[double]$layoutScale.ScaleX)
        $tolerance=7.0/$zoom
        $centers=[ordered]@{
            TopLeft=@(([double]$crop.X),([double]$crop.Y))
            Top=@(([double]$crop.X+([double]$crop.Width/2.0)),([double]$crop.Y))
            TopRight=@(([double]$crop.X+[double]$crop.Width),([double]$crop.Y))
            Right=@(([double]$crop.X+[double]$crop.Width),
                ([double]$crop.Y+([double]$crop.Height/2.0)))
            BottomRight=@(([double]$crop.X+[double]$crop.Width),
                ([double]$crop.Y+[double]$crop.Height))
            Bottom=@(([double]$crop.X+([double]$crop.Width/2.0)),
                ([double]$crop.Y+[double]$crop.Height))
            BottomLeft=@(([double]$crop.X),([double]$crop.Y+[double]$crop.Height))
            Left=@(([double]$crop.X),
                ([double]$crop.Y+([double]$crop.Height/2.0)))
        }
        foreach($entry in $centers.GetEnumerator()){
            $dx=$Point.X-[double]$entry.Value[0]
            $dy=$Point.Y-[double]$entry.Value[1]
            if([math]::Sqrt($dx*$dx+$dy*$dy) -le $tolerance){return [string]$entry.Key}
        }
        $null
    }.GetNewClosure()

    $beginCropDraft = {
        param([System.Windows.Point]$Point)
        $highlightLayer.Focus() | Out-Null
        $resizeHandle=& $getCropHandleAt $Point
        if($null -ne $resizeHandle){
            $existing=if($null -ne $previewContext.Draft -and
                $previewContext.Draft.Kind -eq 'Crop'){
                $previewContext.Draft.Candidate
            }else{$previewContext.CropRectangle}
            $baseCandidate=[pscustomobject]@{
                X=[int]$existing.X;Y=[int]$existing.Y
                Width=[int]$existing.Width;Height=[int]$existing.Height
            }
            $previewContext.Draft=[pscustomobject][ordered]@{
                Kind='Crop';Anchor=$Point;BaseCandidate=$baseCandidate
                OriginalCandidate=$baseCandidate;Candidate=(Get-SnipCropRectangle `
                    -Candidate $baseCandidate -SourceWidth $Bitmap.Width `
                    -SourceHeight $Bitmap.Height -Preset Free)
                Preset=$previewContext.ToolProperties.Crop.Preset
                ResizeHandle=$resizeHandle
            }
            $state.Draft=$previewContext.Draft
            $previewContext.Interaction=[pscustomobject]@{Kind='Crop'}
            try{$highlightLayer.CaptureMouse()|Out-Null}catch{}
            Render-PreviewInteraction
            return
        }
        $anchor = [System.Windows.Point]::new(
            [math]::Max(0,[math]::Min($Bitmap.Width-1,[int][math]::Round($Point.X))),
            [math]::Max(0,[math]::Min($Bitmap.Height-1,[int][math]::Round($Point.Y))))
        $baseCandidate = [pscustomobject]@{
            X=[int]$anchor.X; Y=[int]$anchor.Y; Width=1; Height=1
        }
        $candidate = Get-SnipCropRectangle -Candidate $baseCandidate `
            -SourceWidth $Bitmap.Width -SourceHeight $Bitmap.Height `
            -Preset $previewContext.ToolProperties.Crop.Preset
        $previewContext.Draft = [pscustomobject][ordered]@{
            Kind='Crop'; Anchor=$anchor; BaseCandidate=$baseCandidate
            Candidate=$candidate; Preset=$previewContext.ToolProperties.Crop.Preset
        }
        $state.Draft = $previewContext.Draft
        $previewContext.Interaction = [pscustomobject]@{ Kind='Crop' }
        try { $highlightLayer.CaptureMouse() | Out-Null } catch {}
        Render-PreviewInteraction
    }.GetNewClosure()

    $updateCropDraft = {
        param([System.Windows.Point]$Point)
        $draft = $previewContext.Draft
        if ($null -eq $draft -or $draft.Kind -ne 'Crop') { return }
        if($null -ne $draft.PSObject.Properties['ResizeHandle'] -and
            -not [string]::IsNullOrWhiteSpace([string]$draft.ResizeHandle)){
            $deltaX=[int][math]::Round($Point.X-[double]$draft.Anchor.X)
            $deltaY=[int][math]::Round($Point.Y-[double]$draft.Anchor.Y)
            $left=[int]$draft.OriginalCandidate.X
            $top=[int]$draft.OriginalCandidate.Y
            $right=$left+[int]$draft.OriginalCandidate.Width
            $bottom=$top+[int]$draft.OriginalCandidate.Height
            switch([string]$draft.ResizeHandle){
                'TopLeft'{$left+=$deltaX;$top+=$deltaY}
                'Top'{$top+=$deltaY}
                'TopRight'{$right+=$deltaX;$top+=$deltaY}
                'Right'{$right+=$deltaX}
                'BottomRight'{$right+=$deltaX;$bottom+=$deltaY}
                'Bottom'{$bottom+=$deltaY}
                'BottomLeft'{$left+=$deltaX;$bottom+=$deltaY}
                'Left'{$left+=$deltaX}
            }
            $raw=[pscustomobject]@{
                X=$left;Y=$top;Width=($right-$left);Height=($bottom-$top)
            }
            $draft.BaseCandidate=$raw
            $draft.Candidate=Get-SnipCropRectangle -Candidate $raw `
                -SourceWidth $Bitmap.Width -SourceHeight $Bitmap.Height `
                -Preset $draft.Preset
            Render-PreviewInteraction
            return
        }
        $rectangle = Get-DragRectangle -AnchorX $draft.Anchor.X -AnchorY $draft.Anchor.Y `
            -CurrentX $Point.X -CurrentY $Point.Y
        if ($rectangle.Width -le 0 -or $rectangle.Height -le 0) { return }
        $draft.BaseCandidate = [pscustomobject]@{
            X=[int][math]::Round($rectangle.X); Y=[int][math]::Round($rectangle.Y)
            Width=[int][math]::Round($rectangle.Width)
            Height=[int][math]::Round($rectangle.Height)
        }
        $draft.Candidate = Get-SnipCropRectangle -Candidate $draft.BaseCandidate `
            -SourceWidth $Bitmap.Width -SourceHeight $Bitmap.Height `
            -Preset $draft.Preset
        Render-PreviewInteraction
    }.GetNewClosure()

    $selectCropPreset = {
        param([ValidateSet('Free','Original','1:1','4:3','16:9')][string]$Preset)
        $previewContext.ToolProperties.Crop.Preset = $Preset
        $baseCandidate = if ($null -ne $previewContext.Draft -and
            $previewContext.Draft.Kind -eq 'Crop') {
            $previewContext.Draft.BaseCandidate
        } elseif ($null -ne $previewContext.CropRectangle) {
            $previewContext.CropRectangle
        } else { $null }
        $candidate = Get-SnipCropRectangle -Candidate $baseCandidate `
            -SourceWidth $Bitmap.Width -SourceHeight $Bitmap.Height -Preset $Preset
        $previewContext.Draft = [pscustomobject][ordered]@{
            Kind='Crop'; Anchor=$null; BaseCandidate=$baseCandidate
            Candidate=$candidate; Preset=$Preset
        }
        $state.Draft = $previewContext.Draft
        foreach ($item in @($previewContext.PropertyControls.Aspect.MenuItems.Values)) {
            $item.IsChecked = [string]$item.Header -eq $Preset
        }
        Render-PreviewInteraction
    }.GetNewClosure()

    $cancelCropDraft = {
        if ($null -ne $previewContext.Draft -and $previewContext.Draft.Kind -eq 'Crop') {
            $previewContext.Draft = $null; $state.Draft = $null
            $previewContext.Interaction = $null
            try { $highlightLayer.ReleaseMouseCapture() } catch {}
            Render-PreviewInteraction
        }
    }.GetNewClosure()

    $applyCropDraft = {
        $draft = $previewContext.Draft
        if ($null -eq $draft -or $draft.Kind -ne 'Crop' -or $null -eq $draft.Candidate) {
            return
        }
        $applied = Set-SnipCrop -Action Apply -Candidate $draft.Candidate `
            -SourceWidth $Bitmap.Width -SourceHeight $Bitmap.Height `
            -Preset $draft.Preset
        if (-not (Test-PreviewCropEqual $previewContext.CropRectangle $applied)) {
            Snapshot-State
            $previewContext.CropRectangle = $applied
            $state.CropRectangle = $applied
        }
        $previewContext.Draft = $null; $state.Draft = $null
        $previewContext.Interaction = $null
        try { $highlightLayer.ReleaseMouseCapture() } catch {}
        Render-PreviewInteraction
    }.GetNewClosure()

    $resetCrop = {
        & $cancelCropDraft
        if ($null -eq $previewContext.CropRectangle) { return }
        Snapshot-State
        $previewContext.CropRectangle = Set-SnipCrop -Action Reset `
            -Candidate $previewContext.CropRectangle `
            -SourceWidth $Bitmap.Width -SourceHeight $Bitmap.Height
        $state.CropRectangle = $previewContext.CropRectangle
        Render-PreviewInteraction
    }.GetNewClosure()

    $deleteSelection = {
        $index = Get-PreviewAnnotationIndexById $previewContext.SelectedAnnotationId
        if ($index -lt 0) {
            & $setSelectedAnnotation $null | Out-Null
            return
        }
        Snapshot-State
        $previewContext.Annotations.RemoveAt($index)
        & $setSelectedAnnotation $null | Out-Null
        Render-Annotations
    }.GetNewClosure()

    $duplicateSelection = {
        $source = Get-PreviewAnnotationById $previewContext.SelectedAnnotationId
        if ($null -eq $source) { return $null }
        $offsetCopy = Move-SnipAnnotation -Annotation $source `
            -DeltaX 12 -DeltaY 12 -SourceWidth $Bitmap.Width `
            -SourceHeight $Bitmap.Height
        $duplicate = New-SnipAnnotation -Kind $source.Kind `
            -Geometry $offsetCopy.Geometry -Color $source.Color `
            -StrokeWidth $source.StrokeWidth -Opacity $source.Opacity `
            -Properties $source.Properties -Z (& $getNextAnnotationZ)
        Snapshot-State
        $previewContext.Annotations.Add($duplicate) | Out-Null
        & $setSelectedAnnotation $duplicate.Id | Out-Null
        Render-Annotations
        $duplicate
    }.GetNewClosure()

    $applySelectionProperty = {
        param([ValidateSet('Position','Size')][string]$Name,[string]$Text)
        if($Text -notmatch '^\s*(-?\d+)\s*[,x×]\s*(-?\d+)\s*$'){return $false}
        $first=[int]$Matches[1];$second=[int]$Matches[2]
        $current=Get-PreviewAnnotationById $previewContext.SelectedAnnotationId
        if($null -eq $current){return $false}
        $bounds=Get-PreviewAnnotationBounds $current
        if($null -eq $bounds){return $false}
        $updated=if($Name -eq 'Position'){
            Move-SnipAnnotation -Annotation $current `
                -DeltaX ($first-[int]$bounds.X) -DeltaY ($second-[int]$bounds.Y) `
                -SourceWidth $Bitmap.Width -SourceHeight $Bitmap.Height
        }elseif($current.Geometry.Type -ne 'Line'){
            Resize-SnipAnnotation -Annotation $current -Handle BottomRight `
                -DeltaX ($first-[int]$bounds.Width) `
                -DeltaY ($second-[int]$bounds.Height) `
                -SourceWidth $Bitmap.Width -SourceHeight $Bitmap.Height
        }else{return $false}
        if(Test-PreviewAnnotationEqual $current $updated){return $false}
        Snapshot-State
        $index=Get-PreviewAnnotationIndexById $current.Id
        if($index -ge 0){$previewContext.Annotations[$index]=$updated}
        Render-Annotations
        $true
    }.GetNewClosure()

    $cancelDraft = {
        if ($null -ne $previewContext.Interaction -and
            $previewContext.Interaction.Kind -eq 'Select') {
            & $cancelSelectGesture
            return
        }
        if ($null -ne $previewContext.Draft -and
            $previewContext.Draft.Kind -eq 'Annotation') {
            $visual = $previewContext.Draft.Visual
            if ($null -ne $visual) {
                [void]$interactionLayer.Children.Remove($visual)
            }
            & $setAnnotationDraft $null
            try { $highlightLayer.ReleaseMouseCapture() } catch {}
            Render-PreviewInteraction
            return
        }
        if ($null -ne $previewContext.Draft -and $previewContext.Draft.Kind -eq 'Crop') {
            & $cancelCropDraft
            return
        }
    }.GetNewClosure()
    $previewContext.SelectCropPreset = $selectCropPreset
    $previewContext.ApplyCrop = $applyCropDraft
    $previewContext.ResetCrop = $resetCrop
    $previewContext.CancelDraft = $cancelDraft
    $previewContext.DeleteSelection = $deleteSelection
    $previewContext.DuplicateSelection = $duplicateSelection
    $previewContext.ApplySelectionProperty = $applySelectionProperty

    # ---- Mouse interactions on the highlight layer ----
    # Named dispatcher for MouseLeftButtonDown so tests can drive it with
    # synthetic points. Event handler below is a thin wrapper.
    $handleMouseDown = {
        param(
            [System.Windows.Point]$HlPoint,
            [System.Windows.Point]$SvPoint
        )
        if ($state.EditingText) { return }
        if ($state.Panning) { return }
        $b = Get-DisplayedImageBounds; if (-not $b) { return }
        $p = $HlPoint
        if ($p.X -lt $b.X -or $p.Y -lt $b.Y -or
            $p.X -gt $b.X + $b.W -or $p.Y -gt $b.Y + $b.H) { return }

        switch ([string]$previewContext.ActiveTool) {
            'Select' { & $beginSelectGesture $p; return }
            'Crop' { & $beginCropDraft $p; return }
            'Steps' { & $placeStep $p | Out-Null; return }
        }

        $tool = $null
        if     ($highlightBtn.IsChecked) { $tool = 'highlight' }
        elseif ($rectBtn.IsChecked)      {
            # The split's DefaultCommand decides which of the two shapes the
            # shared toggle draws; the toggle itself only says "this pair".
            $tool = if ($previewContext.SplitControls.RectangleEllipse.DefaultCommand -eq
                'Ellipse') { 'ellipse' } else { 'rect' }
        }
        elseif ($arrowBtn.IsChecked)     {
            $tool = if ($previewContext.SplitControls.ArrowLine.DefaultCommand -eq
                'Line') { 'line' } else { 'arrow' }
        }
        elseif ($previewContext.ActiveTool -eq 'Pen') { $tool = 'pen' }
        elseif ($previewContext.ActiveTool -eq 'BlurPixelate') {
            $tool = if ($previewContext.SplitControls.BlurPixelate.DefaultCommand -eq
                'Pixelate') { 'pixelate' } else { 'blur' }
        }

        if ($tool) {
            & $beginDraw $tool $p
        }
        elseif ($textBtn.IsChecked) {
            & $openText $p
        } elseif ([string]::IsNullOrWhiteSpace([string]$previewContext.ActiveTool)) {
            & $beginPan $SvPoint
        }
    }.GetNewClosure()

    $handleMouseMove = {
        param(
            [System.Windows.Point]$HlPoint,
            [System.Windows.Point]$SvPoint
        )
        if ($state.Panning) { & $updatePan $SvPoint; return }
        if ($null -ne $previewContext.Interaction) {
            switch ($previewContext.Interaction.Kind) {
                'Select' { & $updateSelectGesture $HlPoint; return }
                'Crop' { & $updateCropDraft $HlPoint; return }
            }
        }
        if ($null -ne $previewContext.Draft -and
            $previewContext.Draft.Kind -eq 'Annotation') {
            & $updateDraw $HlPoint
        }
    }.GetNewClosure()

    $handleMouseUp = {
        param([System.Windows.Point]$HlPoint)
        if ($state.Panning) {
            if (-not $state.TemporaryPan) { & $endPan }
            return
        }
        if ($null -ne $previewContext.Interaction) {
            switch ($previewContext.Interaction.Kind) {
                'Select' { & $completeSelectGesture; return }
                'Crop' {
                    & $updateCropDraft $HlPoint
                    $previewContext.Interaction = $null
                    try { $highlightLayer.ReleaseMouseCapture() } catch {}
                    Render-PreviewInteraction
                    return
                }
            }
        }
        if ($null -ne $previewContext.Draft -and
            $previewContext.Draft.Kind -eq 'Annotation') {
            & $finishDraw
        }
    }.GetNewClosure()

    $highlightLayer.Add_MouseLeftButtonDown({
        & $handleMouseDown ($_.GetPosition($highlightLayer)) ($_.GetPosition($scroller))
        if ($state.Panning -or $state.Drawing -or $state.EditingText -or
            $null -ne $previewContext.Interaction -or $null -ne $previewContext.Draft) {
            $_.Handled = $true
        }
    }.GetNewClosure())

    # Pointer readout: the canvas is in image pixels, so its local position
    # is the readout. Blank while the pointer is off the capture.
    $coordinateText = $win.FindName('CoordinateText')
    $updatePointerReadout = {
        param($Point)
        if ($null -eq $coordinateText) { return }
        if ($null -eq $Point) { $coordinateText.Text = ''; return }
        $pointerX = [int][math]::Max(0, [math]::Min($Bitmap.Width - 1,
            [math]::Floor([double]$Point.X)))
        $pointerY = [int][math]::Max(0, [math]::Min($Bitmap.Height - 1,
            [math]::Floor([double]$Point.Y)))
        $coordinateText.Text = "x $pointerX  y $pointerY"
    }.GetNewClosure()
    $highlightLayer.Add_MouseLeave({
        & $updatePointerReadout $null
    }.GetNewClosure())
    $highlightLayer.Add_MouseMove({
        & $updatePointerReadout ($_.GetPosition($highlightLayer))
        $isSynthetic = $_.GetType().Name -eq 'SnipTestMouseEventArgs'
        if ($state.TemporaryPan -or $isSynthetic -or
            $_.LeftButton -eq [System.Windows.Input.MouseButtonState]::Pressed) {
            & $handleMouseMove ($_.GetPosition($highlightLayer)) ($_.GetPosition($scroller))
        }
    }.GetNewClosure())

    $highlightLayer.Add_MouseLeftButtonUp({
        & $handleMouseUp ($_.GetPosition($highlightLayer))
    }.GetNewClosure())
    $highlightLayer.Add_LostMouseCapture({
        if ($null -ne $previewContext.Interaction -or
            ($null -ne $previewContext.Draft -and
                $previewContext.Draft.Kind -eq 'Annotation')) {
            & $cancelDraft
        } elseif ($state.Panning) {
            & $endPan
        }
    }.GetNewClosure())

    # Hit-test helper: returns the topmost annotation index under a canvas point, or -1
    function script:Find-AnnotationAt {
        param([double]$CanvasX, [double]$CanvasY)
        $hit = Find-SnipAnnotation -Annotations $state.Annotations `
            -ImageX $CanvasX -ImageY $CanvasY -Tolerance 6
        if ($null -eq $hit) { return -1 }
        Get-PreviewAnnotationIndexById $hit.Id
    }

    # Right-click an existing annotation → color/delete context menu
    $highlightLayer.Add_MouseRightButtonDown({
        if ($state.EditingText) { return }
        $p = $_.GetPosition($highlightLayer)
        $idx = Find-AnnotationAt -CanvasX $p.X -CanvasY $p.Y
        if ($idx -lt 0) { return }
        $_.Handled = $true

        # Local aliases so menu-item closures can find them
        $stateL   = $state
        $paletteL = $palette
        $targetId = [string]$state.Annotations[$idx].Id

        if ($null -ne $previewContext.AnnotationMenuControl) {
            & $previewContext.AnnotationMenuControl.Disconnect
            $previewContext.TransientMenus.Remove(
                $previewContext.AnnotationMenuControl)
            $previewContext.AnnotationMenuControl = $null
        }

        $menu = New-Object System.Windows.Controls.ContextMenu
        $menu.StaysOpen = $true
        $menuBindings = [System.Collections.ArrayList]::new()
        foreach ($name in $markSwatchNames) {
            $rgb = $paletteL[$name]
            $mi = New-Object System.Windows.Controls.MenuItem
            $mi.Header = $name
            $swatch = New-Object System.Windows.Shapes.Rectangle
            $swatch.Width = 14; $swatch.Height = 14
            $swatch.Fill = New-Object System.Windows.Media.SolidColorBrush(
                ([System.Windows.Media.Color]::FromArgb(255, $rgb.R, $rgb.G, $rgb.B)))
            $mi.Icon = $swatch
            [System.Windows.Automation.AutomationProperties]::SetName($mi, $name)
            $nameL = $name
            $colorClickHandler = {
                $currentIndex = Get-PreviewAnnotationIndexById $targetId
                if ($currentIndex -ge 0 -and
                    [string]$stateL.Annotations[$currentIndex].Color -ne $nameL) {
                    Snapshot-State
                    $updated = Copy-SnipAnnotation `
                        -Annotation $stateL.Annotations[$currentIndex]
                    $updated.Color = $nameL
                    $stateL.Annotations[$currentIndex] = $updated
                    Render-Annotations
                }
                if ($null -ne $previewContext.AnnotationMenuControl) {
                    & $previewContext.AnnotationMenuControl.CloseOptions
                }
            }.GetNewClosure()
            $mi.Add_Click($colorClickHandler)
            $menuBindings.Add([pscustomobject]@{
                Item=$mi; Handler=$colorClickHandler
            }) | Out-Null
            [void]$menu.Items.Add($mi)
        }
        [void]$menu.Items.Add((New-Object System.Windows.Controls.Separator))
        $delMi = New-Object System.Windows.Controls.MenuItem
        $delMi.Header = 'Delete'
        [System.Windows.Automation.AutomationProperties]::SetName($delMi, 'Delete')
        $deleteClickHandler = {
            $currentIndex = Get-PreviewAnnotationIndexById $targetId
            if ($currentIndex -ge 0) {
                Snapshot-State
                $stateL.Annotations.RemoveAt($currentIndex)
                if ($previewContext.SelectedAnnotationId -eq $targetId) {
                    & $setSelectedAnnotation $null | Out-Null
                }
                Render-Annotations
            }
            if ($null -ne $previewContext.AnnotationMenuControl) {
                & $previewContext.AnnotationMenuControl.CloseOptions
            }
        }.GetNewClosure()
        $delMi.Add_Click($deleteClickHandler)
        $menuBindings.Add([pscustomobject]@{
            Item=$delMi; Handler=$deleteClickHandler
        }) | Out-Null
        [void]$menu.Items.Add($delMi)

        $annotationCleanup = {
            foreach ($binding in @($menuBindings)) {
                $binding.Item.Remove_Click($binding.Handler)
            }
        }.GetNewClosure()
        $previewContext.AnnotationMenuControl =
            Connect-SnipPreviewTransientContextMenu -Menu $menu `
                -PlacementTarget $highlightLayer -Context $previewContext `
                -Name Annotation -Cleanup $annotationCleanup
        & $previewContext.AnnotationMenuControl.OpenOptions
    })

    # Toolbar buttons
    $win.FindName('UndoBtn').Add_Click({ Do-Undo })
    $win.FindName('RedoBtn').Add_Click({ Do-Redo })

    $setResponsiveMode = {
        param([double]$Width,[double]$Height)
        Set-SnipPreviewResponsiveMode -Context $previewContext -Width $Width -Height $Height | Out-Null
    }.GetNewClosure()
    $responsiveSizeChanged = [System.Windows.SizeChangedEventHandler]{
        param($sender,$eventArgs)
        & $setResponsiveMode $eventArgs.NewSize.Width $eventArgs.NewSize.Height
    }.GetNewClosure()
    $win.Add_SizeChanged($responsiveSizeChanged)

    # Always-on-top pin
    $pinBtn = $win.FindName('PinBtn')
    $pinBtn.Add_Checked({   $win.Topmost = $true  })
    $pinBtn.Add_Unchecked({ $win.Topmost = $false })

    # Zoom controls. Uses LayoutTransform on ImageHost. The ScaleTransform
    # itself is the single source of truth for the current zoom — reading
    # $layoutScale.ScaleX through a captured object reference is immune to
    # the PS-scope / closure quirks that broke prior attempts using
    # $script: or $Global: variables inside WPF event handlers.
    # ($scroller and $zoomText already resolved near the top of this function)

    foreach ($canvas in @($annotationLayer,$interactionLayer,$selectionLayer,$highlightLayer)) {
        $canvas.Width = $Bitmap.Width
        $canvas.Height = $Bitmap.Height
    }

    $setZoom = {
        param([double]$s)
        # NB: literal doubles required. [math]::Min(10, 1.25) resolves to
        # the Min(int,int) overload in PowerShell and truncates to 1.
        $s = [math]::Max(0.05, [math]::Min(10.0, $s))
        $layoutScale.ScaleX = $s
        $layoutScale.ScaleY = $s
        $imageHost.InvalidateMeasure()
        $imageHost.UpdateLayout()
        try { $scroller.InvalidateScrollInfo() } catch {}
        if ($zoomText) { $zoomText.Text = '{0:P0}' -f $s }
        Render-PreviewInteraction
    }.GetNewClosure()

    $zoomBy = {
        param([double]$factor)
        & $setZoom ($layoutScale.ScaleX * $factor)
    }.GetNewClosure()

    $fitToViewport = {
        if (-not $scroller -or $scroller.ViewportWidth -le 0) { return }
        # Scrollbars are Auto, so while zoomed in they eat into ViewportWidth.
        # Fit against the viewport they would leave once the image fits (the
        # scroller less its mat padding and border); never smaller than the
        # live viewport.
        # The capture's 1 px frame sits outside the zoomed image, so it is
        # taken off the room too.
        $chrome = $scroller.Padding
        $edge = $scroller.BorderThickness
        $frameEdge = if ($null -ne $captureFrame) {
            $captureFrame.BorderThickness
        } else { [System.Windows.Thickness]::new(0) }
        $fitWidth = [math]::Max([double]$scroller.ViewportWidth,
            $scroller.ActualWidth - $chrome.Left - $chrome.Right - $edge.Left - $edge.Right) -
            $frameEdge.Left - $frameEdge.Right
        $fitHeight = [math]::Max([double]$scroller.ViewportHeight,
            $scroller.ActualHeight - $chrome.Top - $chrome.Bottom - $edge.Top - $edge.Bottom) -
            $frameEdge.Top - $frameEdge.Bottom
        $fw = $fitWidth  / $Bitmap.Width
        $fh = $fitHeight / $Bitmap.Height
        $fit = [math]::Min($fw, $fh)
        if ($fit -gt 1) { $fit = 1 }
        & $setZoom $fit
    }.GetNewClosure()

    $win.Add_Loaded({ & $fitToViewport }.GetNewClosure())

    $win.FindName('ZoomInBtn').Add_Click({  & $zoomBy 1.25       }.GetNewClosure())
    $win.FindName('ZoomOutBtn').Add_Click({ & $zoomBy (1 / 1.25) }.GetNewClosure())
    $win.FindName('FitBtn').Add_Click({     & $fitToViewport     }.GetNewClosure())
    $win.FindName('ActualSizeBtn').Add_Click({ & $setZoom 1.0 }.GetNewClosure())

    # Zoom by Factor keeping image pixel ImagePoint under Cursor (a point in
    # Scroller coordinates). ImageHost's local space is image pixels (the zoom
    # is its LayoutTransform), so the wheel handler reads ImagePoint straight
    # off ImageHost.
    $zoomAtPoint = {
        param([System.Windows.Point]$ImagePoint, [System.Windows.Point]$Cursor, [double]$Factor)
        & $zoomBy $Factor
        $scroller.UpdateLayout()
        $origin = $imageHost.TranslatePoint([System.Windows.Point]::new(0,0), $scroller)
        $offset = Get-SnipZoomAnchoredOffset `
            -ImageX $ImagePoint.X -ImageY $ImagePoint.Y `
            -NewScale $layoutScale.ScaleX `
            -ImageOriginX $origin.X -ImageOriginY $origin.Y `
            -CursorX $Cursor.X -CursorY $Cursor.Y `
            -OffsetX $scroller.HorizontalOffset -OffsetY $scroller.VerticalOffset `
            -ExtentWidth $scroller.ExtentWidth -ExtentHeight $scroller.ExtentHeight `
            -ViewportWidth  $scroller.ViewportWidth `
            -ViewportHeight $scroller.ViewportHeight
        $scroller.ScrollToHorizontalOffset($offset.X)
        $scroller.ScrollToVerticalOffset(  $offset.Y)
    }.GetNewClosure()

    $win.Add_PreviewMouseWheel({
        if (([System.Windows.Input.Keyboard]::Modifiers -band [System.Windows.Input.ModifierKeys]::Control) -ne 0) {
            $factor = if ($_.Delta -gt 0) { 1.25 } else { 1 / 1.25 }
            & $zoomAtPoint $_.GetPosition($imageHost) $_.GetPosition($scroller) $factor
            $_.Handled = $true
        }
    }.GetNewClosure())

    # Keyboard shortcuts
    $syncPresentationCommandState = {
        $syncResult = Invoke-SnipPresentationIntent `
            -State $previewContext.PresentationState `
            -Intent ([pscustomobject]@{
                Type='SyncCommandState'
                SelectionId=$previewContext.SelectedAnnotationId
                CanUndo=($previewContext.UndoStack.Count -gt 0)
                CanRedo=($previewContext.RedoStack.Count -gt 0)
                HasCrop=($null -ne $previewContext.CropRectangle)
            })
        $previewContext.PresentationState = $syncResult.State
        $win.FindName('UndoBtn').IsEnabled = [bool]$syncResult.State.CanUndo
        $win.FindName('RedoBtn').IsEnabled = [bool]$syncResult.State.CanRedo
        $win.FindName('DuplicateBtn').IsEnabled = `
            -not [string]::IsNullOrWhiteSpace([string]$syncResult.State.SelectionId)
        $win.FindName('DeleteBtn').IsEnabled = `
            -not [string]::IsNullOrWhiteSpace([string]$syncResult.State.SelectionId)
        $syncResult.State
    }.GetNewClosure()

    $handlePreviewKeyDown = {
        param([System.Windows.Input.KeyEventArgs]$EventArgs)
        $modifierFlags = & $previewContext.GetKeyboardModifiers
        $eventKey = if ($EventArgs.Key -eq [System.Windows.Input.Key]::System) {
            $EventArgs.SystemKey
        } else { $EventArgs.Key }
        $eventKeyName = [string]$eventKey
        if ($eventKeyName -eq 'Return') { $eventKeyName = 'Enter' }
        $focused = [System.Windows.Input.Keyboard]::FocusedElement
        $openMenus = @($previewContext.TransientMenus | Where-Object {
            $null -ne $_.State -and $_.State.IsExpanded
        })
        # The footer overflow is a transient popup too: Esc while it is open,
        # or while focus sits inside it, closes the popup and nothing else.
        $previewActionBar = $win.FindName('PreviewActionToolBar')
        $overflowOpen = $null -ne $previewActionBar -and
            [bool]$previewActionBar.IsOverflowOpen
        $overflowPanel = if ($null -ne $previewActionBar -and
            $null -ne $previewActionBar.Template) {
            $previewActionBar.Template.FindName(
                'PART_ToolBarOverflowPanel', $previewActionBar)
        } else { $null }
        $overflowFocused = $null -ne $overflowPanel -and
            [bool]$overflowPanel.IsKeyboardFocusWithin
        $overflowOpen = $overflowOpen -or $overflowFocused
        $focusedRole = if ($openMenus.Count -gt 0 -or $overflowOpen -or
            $focused -is [System.Windows.Controls.MenuItem] -or
            $focused -is [System.Windows.Controls.ContextMenu]) {
            'Popup'
        } elseif ($null -ne $focused -and $null -ne $focused.PSObject.Properties['Tag'] -and
            $null -ne $focused.Tag -and
            $null -ne $focused.Tag.PSObject.Properties['Role'] -and
            $focused.Tag.Role -eq 'PropertyEditor') {
            'PropertyEditor'
        } elseif ($state.EditingText -or
            $focused -is [System.Windows.Controls.TextBox] -or
            $focused -is [System.Windows.Controls.RichTextBox]) {
            'TextEditor'
        } elseif ($focused -is [System.Windows.Controls.Primitives.ButtonBase]) {
            'Button'
        } elseif ($highlightLayer.IsKeyboardFocusWithin -or
            [object]::ReferenceEquals($focused,$highlightLayer)) {
            'Canvas'
        } else { 'Window' }
        $modifierNames = @()
        if (($modifierFlags -band [System.Windows.Input.ModifierKeys]::Control) -ne 0) {
            $modifierNames += 'Ctrl'
        }
        if (($modifierFlags -band [System.Windows.Input.ModifierKeys]::Shift) -ne 0) {
            $modifierNames += 'Shift'
        }
        if (($modifierFlags -band [System.Windows.Input.ModifierKeys]::Alt) -ne 0) {
            $modifierNames += 'Alt'
        }
        $draftForKeys = if ($null -ne $previewContext.Interaction) {
            $previewContext.Interaction
        } else { $previewContext.Draft }
        $editorState = @{
            PopupOpen=($openMenus.Count -gt 0 -or $overflowOpen)
            EditingText=[bool]$state.EditingText
            EditingProperty=[bool]$previewContext.EditingProperty
            Draft=$draftForKeys
            SelectionId=$previewContext.SelectedAnnotationId
            ActiveTool=$previewContext.ActiveTool
        }
        $previewContext.CommandRouter.ResolveCount++
        $intent = & $previewContext.CommandRouter.Resolve $focusedRole `
            $editorState $eventKeyName $modifierNames
        $previewContext.CommandRouter.LastCommand = if ($null -eq $intent) {
            $null
        } else { [string]$intent.SourceCommand }
        if ($null -eq $intent) { return }
        if ([string]$intent.Type -eq 'InvokeCommand') {
            & $syncPresentationCommandState | Out-Null
            $commandResult = Invoke-SnipPresentationIntent `
                -State $previewContext.PresentationState `
                -Intent ([pscustomobject]@{
                    Type='InvokeCommand'; Command=[string]$intent.Command
                })
            $previewContext.PresentationState = $commandResult.State
            foreach ($effect in @($commandResult.Effects)) {
                & $applyPresentationEffect $effect
            }
            $EventArgs.Handled=$true
            return
        }
        $command = [string]$intent.SourceCommand

        switch -Regex ($command) {
            '^ClosePopup$' {
                if ($overflowOpen) {
                    $previewActionBar.IsOverflowOpen = $false
                    # Focus was in the closed popup: hand it back to the
                    # toggle that opened it (the popup's logical parent).
                    if ($overflowFocused) {
                        $overflowPopup = $previewActionBar.Template.FindName(
                            'OverflowPopup', $previewActionBar)
                        $overflowToggle = if ($null -ne $overflowPopup) {
                            $overflowPopup.Parent -as [System.Windows.UIElement]
                        } else { $null }
                        if ($null -ne $overflowToggle) { $overflowToggle.Focus() | Out-Null }
                    }
                    $EventArgs.Handled=$true; return
                }
                $owningMenu = $null
                if ($null -ne $previewContext.PopupRouteMenu) {
                    $owningMenu = @($openMenus | Where-Object {
                        [object]::ReferenceEquals(
                            $_.Menu,$previewContext.PopupRouteMenu)
                    } | Select-Object -Last 1)
                    $owningMenu = if ($owningMenu.Count -gt 0) {
                        $owningMenu[0]
                    } else { $null }
                }
                if ($null -eq $owningMenu -and $openMenus.Count -gt 0) {
                    $owningMenu = $openMenus[-1]
                }
                if ($null -ne $owningMenu) { & $owningMenu.CloseOptions }
                $EventArgs.Handled=$true; return
            }
            '^(TextCopy|TextInput|CommitText|CancelTextEdit|PropertyInput|CancelPropertyEdit|ActivateFocusedButton|PopupNavigation)$' {
                return
            }
            '^CancelDraft$' {
                & $cancelDraft; $EventArgs.Handled=$true; return
            }
            '^ClearSelection$' {
                & $setSelectedAnnotation $null | Out-Null
                $EventArgs.Handled=$true; return
            }
            '^DeleteSelection$' {
                & $deleteSelection; $EventArgs.Handled=$true; return
            }
            '^MoveSelection(Left|Right|Up|Down)(1|10)$' {
                $direction=$Matches[1]; $distance=[int]$Matches[2]
                $deltaX=0; $deltaY=0
                switch ($direction) {
                    'Left' { $deltaX=-$distance }
                    'Right' { $deltaX=$distance }
                    'Up' { $deltaY=-$distance }
                    'Down' { $deltaY=$distance }
                }
                $current = Get-PreviewAnnotationById $previewContext.SelectedAnnotationId
                if ($null -ne $current) {
                    $moved = Move-SnipAnnotation -Annotation $current `
                        -DeltaX $deltaX -DeltaY $deltaY `
                        -SourceWidth $Bitmap.Width -SourceHeight $Bitmap.Height
                    if (-not (Test-PreviewAnnotationEqual $current $moved)) {
                        Snapshot-State
                        $index=Get-PreviewAnnotationIndexById $current.Id
                        if ($index -ge 0) { $previewContext.Annotations[$index]=$moved }
                        Render-Annotations
                    }
                }
                $EventArgs.Handled=$true; return
            }
            '^Activate(Select|Highlight|Text|Pen|Steps|Crop)$' {
                & $setStudioTool $Matches[1]
                $EventArgs.Handled=$true; return
            }
            '^Activate(Rectangle|Ellipse|Arrow|Line|Blur|Pixelate)$' {
                $subtype = $Matches[1]
                $splitName = switch ($subtype) {
                    { $_ -in 'Rectangle','Ellipse' } { 'RectangleEllipse' }
                    { $_ -in 'Arrow','Line' } { 'ArrowLine' }
                    default { 'BlurPixelate' }
                }
                & $applySplitSubtype $splitName $subtype
                & $setStudioTool $splitName
                $EventArgs.Handled=$true; return
            }
            '^Undo$' { Do-Undo; $EventArgs.Handled=$true; return }
            '^Redo$' { Do-Redo; $EventArgs.Handled=$true; return }
            '^ZoomIn$' { & $zoomBy 1.25; $EventArgs.Handled=$true; return }
            '^ZoomOut$' { & $zoomBy (1/1.25); $EventArgs.Handled=$true; return }
            '^ZoomFit$' { & $fitToViewport; $EventArgs.Handled=$true; return }
            '^TemporaryPan$' {
                if (-not $state.Panning) {
                    $state.TemporaryPan = $true
                    & $beginPan ([System.Windows.Input.Mouse]::GetPosition($scroller))
                }
                $EventArgs.Handled=$true; return
            }
            '^ShowSystemMenu$' {
                & $previewContext.CommandRouter.SystemMenuAction
                $EventArgs.Handled=$true; return
            }
        }
    }.GetNewClosure()
    $previewContext.RoutePreviewKeyDown = $handlePreviewKeyDown
    $previewKeyDownHandler = {
        & $handlePreviewKeyDown $_
    }.GetNewClosure()
    $win.Add_PreviewKeyDown($previewKeyDownHandler)
    $previewKeyUpHandler = [System.Windows.Input.KeyEventHandler]({
        param($sender,$eventArgs)
        $eventKey = if ($eventArgs.Key -eq [System.Windows.Input.Key]::System) {
            $eventArgs.SystemKey
        } else { $eventArgs.Key }
        if ($eventKey -eq [System.Windows.Input.Key]::Space -and
            $state.TemporaryPan) {
            & $endPan
            $eventArgs.Handled = $true
        }
    }.GetNewClosure())
    $win.Add_PreviewKeyUp($previewKeyUpHandler)

    # Rewrites the pixels under one region in place. The kernels are compiled
    # because a PowerShell loop over a large selection would freeze the editor;
    # the Graphics is torn down first so GDI+ never holds the bitmap while
    # LockBits does, and the caller rebuilds it.
    $applyObscureRegion = {
        param($Target, $Annotation)
        $left = [int][math]::Max(0,[int]$Annotation.Geometry.X)
        $top = [int][math]::Max(0,[int]$Annotation.Geometry.Y)
        $width = [int][math]::Min([int]$Annotation.Geometry.Width, $Target.Width - $left)
        $height = [int][math]::Min([int]$Annotation.Geometry.Height, $Target.Height - $top)
        if ($width -le 0 -or $height -le 0) { return }
        if (-not ('SnipPixels' -as [type])) { return }
        $metrics = Get-SnipObscureMetrics -Mode ([string]$Annotation.Kind) `
            -StrokeWidth ([double]$Annotation.StrokeWidth)
        $region = [System.Drawing.Rectangle]::new($left,$top,$width,$height)
        $data = $Target.LockBits($region,
            [System.Drawing.Imaging.ImageLockMode]::ReadWrite,
            [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
        try {
            $stride = [int]$data.Stride
            $buffer = New-Object byte[] ($stride * $height)
            [System.Runtime.InteropServices.Marshal]::Copy(
                $data.Scan0, $buffer, 0, $buffer.Length)
            if ([string]$Annotation.Kind -eq 'Pixelate') {
                [SnipPixels]::Pixelate($buffer,$width,$height,$stride,
                    [int]$metrics.BlockSize)
            } else {
                [SnipPixels]::BoxBlur($buffer,$width,$height,$stride,
                    [int]$metrics.BlurRadius)
            }
            [System.Runtime.InteropServices.Marshal]::Copy(
                $buffer, 0, $data.Scan0, $buffer.Length)
        } finally {
            $Target.UnlockBits($data)
        }
    }.GetNewClosure()

    function script:Get-FlattenedBitmap {
        $exportCrop = $previewContext.CropRectangle
        $orderedAnnotations = @(& $getOrderedAnnotations)
        # Nothing to compose and nothing to trim: hand back the shared source.
        # Callers guard disposal with `$flat -ne $Bitmap`.
        if ($orderedAnnotations.Count -eq 0 -and $null -eq $exportCrop) {
            return $Bitmap
        }
        $stepNumbers = @{}
        foreach ($stepEntry in @(Get-SnipStepNumbering -Annotations $orderedAnnotations)) {
            $stepNumbers[[string]$stepEntry.Id] = [int]$stepEntry.Number
        }
        # Every Graphics is released on every path, and the bitmap being built
        # is disposed unless it is handed back: an exception mid-compose (a bad
        # font, an out-of-memory blit) used to leak both.
        $flat = $null
        $g = $null
        $cropped = $null
        $cropGraphics = $null
        $succeeded = $false
        try {
            $flat = New-Object System.Drawing.Bitmap $Bitmap.Width, $Bitmap.Height,
                ([System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
            $g = [System.Drawing.Graphics]::FromImage($flat)
            $g.SmoothingMode     = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
            $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
            $g.DrawImage($Bitmap, 0, 0, $Bitmap.Width, $Bitmap.Height)
            foreach ($a in $orderedAnnotations) {
                $rgb = $palette[$a.Color]
                if (-not $rgb) { continue }
                $alpha = [int][math]::Round(255.0 *
                    [math]::Max(0.0,[math]::Min(1.0,[double]$a.Opacity)))
                if ($a.Kind -eq 'Highlight') {
                    $brush = New-Object System.Drawing.SolidBrush(
                        [System.Drawing.Color]::FromArgb($alpha, $rgb.R, $rgb.G, $rgb.B))
                    $g.FillRectangle($brush, [int]$a.Geometry.X, [int]$a.Geometry.Y,
                        [int]$a.Geometry.Width, [int]$a.Geometry.Height)
                    $brush.Dispose()
                } elseif ($a.Kind -in @('Rectangle','Ellipse')) {
                    # WPF strokes a Rectangle/Ellipse inside its bounds (the
                    # outline is centred on the bounds deflated by half the
                    # stroke, and the fill covers that deflated shape), while
                    # GDI+ centres the pen on the path it is given. Deflate the
                    # same way so the exported outline lands where the editor
                    # drew it instead of half a stroke further out.
                    $shape = Get-SnipStrokeInsetBounds -X ([int]$a.Geometry.X) `
                        -Y ([int]$a.Geometry.Y) -Width ([int]$a.Geometry.Width) `
                        -Height ([int]$a.Geometry.Height) -StrokeWidth ([double]$a.StrokeWidth)
                    if ([bool](Get-SnipRecordValue -InputObject $a.Properties `
                        -Name Fill -Default $false)) {
                        $fillBrush = New-Object System.Drawing.SolidBrush(
                            [System.Drawing.Color]::FromArgb($alpha, $rgb.R, $rgb.G, $rgb.B))
                        if ($a.Kind -eq 'Ellipse') {
                            $g.FillEllipse($fillBrush, [single]$shape.X, [single]$shape.Y,
                                [single]$shape.Width, [single]$shape.Height)
                        } else {
                            $g.FillRectangle($fillBrush, [single]$shape.X, [single]$shape.Y,
                                [single]$shape.Width, [single]$shape.Height)
                        }
                        $fillBrush.Dispose()
                    }
                    $pen = New-Object System.Drawing.Pen(
                        [System.Drawing.Color]::FromArgb($alpha, $rgb.R, $rgb.G, $rgb.B),
                        [single]$a.StrokeWidth)
                    if ($a.Kind -eq 'Ellipse') {
                        $g.DrawEllipse($pen, [single]$shape.X, [single]$shape.Y,
                            [single]$shape.Width, [single]$shape.Height)
                    } else {
                        $g.DrawRectangle($pen, [single]$shape.X, [single]$shape.Y,
                            [single]$shape.Width, [single]$shape.Height)
                    }
                    $pen.Dispose()
                } elseif ($a.Kind -in @('Arrow','Line')) {
                    $strokeColor = [System.Drawing.Color]::FromArgb(
                        $alpha, $rgb.R, $rgb.G, $rgb.B)
                    $pen = New-Object System.Drawing.Pen($strokeColor, [single]$a.StrokeWidth)
                    $pen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
                    $pen.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
                    # Same solver as Render-Annotations, so export matches the screen.
                    $arrowGeometry = if ($a.Kind -eq 'Arrow') {
                        Get-SnipArrowGeometry `
                            -StartX ([double]$a.Geometry.Start.X) `
                            -StartY ([double]$a.Geometry.Start.Y) `
                            -EndX ([double]$a.Geometry.End.X) `
                            -EndY ([double]$a.Geometry.End.Y) `
                            -StrokeWidth ([double]$a.StrokeWidth)
                    } else { $null }
                    if ($null -ne $arrowGeometry -and $arrowGeometry.Length -gt 0) {
                        $g.DrawLine($pen, [single]$a.Geometry.Start.X,
                            [single]$a.Geometry.Start.Y,
                            [single]$arrowGeometry.ShaftEndX, [single]$arrowGeometry.ShaftEndY)
                        $headBrush = New-Object System.Drawing.SolidBrush($strokeColor)
                        $g.FillPolygon($headBrush, [System.Drawing.PointF[]]@(
                            [System.Drawing.PointF]::new(
                                [single]$arrowGeometry.TipX, [single]$arrowGeometry.TipY),
                            [System.Drawing.PointF]::new(
                                [single]$arrowGeometry.LeftX, [single]$arrowGeometry.LeftY),
                            [System.Drawing.PointF]::new(
                                [single]$arrowGeometry.RightX, [single]$arrowGeometry.RightY)))
                        $headBrush.Dispose()
                    } else {
                        $g.DrawLine($pen, [int]$a.Geometry.Start.X, [int]$a.Geometry.Start.Y,
                            [int]$a.Geometry.End.X, [int]$a.Geometry.End.Y)
                    }
                    $pen.Dispose()
                } elseif ($a.Kind -eq 'Text') {
                    $textStyle = Get-SnipTextStyle -Properties $a.Properties `
                        -Color ([string]$a.Color)
                    $textX = [single]$a.Geometry.X
                    $textY = [single]$a.Geometry.Y
                    if ($textStyle.Background) {
                        $plateColor = [System.Drawing.Color]::Black
                        if ($textStyle.Plate -eq 'White') {
                            $plateColor = [System.Drawing.Color]::White
                        }
                        $plateBrush = New-Object System.Drawing.SolidBrush($plateColor)
                        $g.FillRectangle($plateBrush, [single]$a.Geometry.X,
                            [single]$a.Geometry.Y, [single]$a.Geometry.Width,
                            [single]$a.Geometry.Height)
                        $plateBrush.Dispose()
                        $textX += [single]$textStyle.PaddingX
                        $textY += [single]$textStyle.PaddingY
                    }
                    # GDI+ has no semibold face under 'Segoe UI', so Semibold
                    # exports bold, as it always has.
                    $fontStyle = [System.Drawing.FontStyle]::Bold
                    if ($textStyle.Weight -eq 'Regular') {
                        $fontStyle = [System.Drawing.FontStyle]::Regular
                    }
                    $brush = New-Object System.Drawing.SolidBrush(
                        [System.Drawing.Color]::FromArgb($alpha, $rgb.R, $rgb.G, $rgb.B))
                    $font = New-Object System.Drawing.Font 'Segoe UI', ([single]$textStyle.FontSize),
                        $fontStyle, ([System.Drawing.GraphicsUnit]::Pixel)
                    $g.DrawString([string]$a.Properties.Text, $font, $brush, $textX, $textY)
                    $font.Dispose(); $brush.Dispose()
                } elseif ($a.Kind -eq 'Step') {
                    # Same badge the canvas draws: filled disc, white ring, bold number
                    # in the ink Get-SnipStepBadgeInk picks, centred, numbered by position not by record.
                    $diameter = [single][int]$a.Geometry.Width
                    $bounds = New-Object System.Drawing.RectangleF(
                        [single][int]$a.Geometry.X, [single][int]$a.Geometry.Y,
                        $diameter, [single][int]$a.Geometry.Height)
                    $badgeBrush = New-Object System.Drawing.SolidBrush(
                        [System.Drawing.Color]::FromArgb($alpha, $rgb.R, $rgb.G, $rgb.B))
                    $g.FillEllipse($badgeBrush, $bounds)
                    $ringPen = New-Object System.Drawing.Pen(
                        [System.Drawing.Color]::White,
                        [single][math]::Max(2.0,[double]$a.StrokeWidth * 0.6))
                    $g.DrawEllipse($ringPen, $bounds)
                    $badgeFontSize = [double](Get-SnipRecordValue -InputObject $a.Properties `
                        -Name FontSize -Default ([math]::Max(11.0,[double]$diameter * 0.5)))
                    $badgeFont = New-Object System.Drawing.Font 'Segoe UI',
                        ([single]$badgeFontSize), ([System.Drawing.FontStyle]::Bold),
                        ([System.Drawing.GraphicsUnit]::Pixel)
                    $badgeFormat = New-Object System.Drawing.StringFormat
                    $badgeFormat.Alignment = [System.Drawing.StringAlignment]::Center
                    $badgeFormat.LineAlignment = [System.Drawing.StringAlignment]::Center
                    $badgeNumber = if ($stepNumbers.ContainsKey([string]$a.Id)) {
                        $stepNumbers[[string]$a.Id]
                    } else { 1 }
                    $badgeInk = if ((Get-SnipStepBadgeInk -Red $rgb.R -Green $rgb.G `
                            -Blue $rgb.B) -eq 'Black') {
                        [System.Drawing.Color]::Black
                    } else { [System.Drawing.Color]::White }
                    $whiteBrush = New-Object System.Drawing.SolidBrush($badgeInk)
                    $g.DrawString([string]$badgeNumber, $badgeFont, $whiteBrush,
                        $bounds, $badgeFormat)
                    $whiteBrush.Dispose(); $badgeFormat.Dispose(); $badgeFont.Dispose()
                    $ringPen.Dispose(); $badgeBrush.Dispose()
                } elseif ($a.Kind -in @('Blur','Pixelate')) {
                    # Obscures the capture's own pixels under the region, the
                    # same source the editor's Blur/Pixelate visual crops, so
                    # annotations beneath it are covered on export exactly as
                    # they are on screen: the original region is blitted back
                    # pixel-exact first. The Graphics is released for the
                    # duration of the pixel pass.
                    $obscureLeft = [math]::Max(0, [int]$a.Geometry.X)
                    $obscureTop = [math]::Max(0, [int]$a.Geometry.Y)
                    $obscureWidth = [math]::Min([int]$a.Geometry.Width, $Bitmap.Width - $obscureLeft)
                    $obscureHeight = [math]::Min([int]$a.Geometry.Height, $Bitmap.Height - $obscureTop)
                    if ($obscureWidth -gt 0 -and $obscureHeight -gt 0) {
                        $obscureRect = [System.Drawing.Rectangle]::new(
                            $obscureLeft, $obscureTop, $obscureWidth, $obscureHeight)
                        $g.InterpolationMode =
                            [System.Drawing.Drawing2D.InterpolationMode]::NearestNeighbor
                        $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::Half
                        $g.CompositingMode = [System.Drawing.Drawing2D.CompositingMode]::SourceCopy
                        $g.DrawImage($Bitmap, $obscureRect, $obscureRect,
                            [System.Drawing.GraphicsUnit]::Pixel)
                    }
                    $g.Flush()
                    $g.Dispose()
                    & $applyObscureRegion $flat $a
                    $g = [System.Drawing.Graphics]::FromImage($flat)
                    $g.SmoothingMode     = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
                    $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
                } elseif ($a.Geometry.Type -eq 'Points') {
                    $points = @($a.Geometry.Points)
                    if ($points.Count -gt 1) {
                        $pen = New-Object System.Drawing.Pen(
                            [System.Drawing.Color]::FromArgb($alpha,$rgb.R,$rgb.G,$rgb.B),
                            [single]$a.StrokeWidth)
                        $pen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
                        $pen.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
                        $pen.LineJoin = [System.Drawing.Drawing2D.LineJoin]::Round
                        $g.DrawLines($pen, [System.Drawing.PointF[]]@(
                            $points | ForEach-Object {
                                [System.Drawing.PointF]::new(
                                    [single][int]$_.X,[single][int]$_.Y)
                            }))
                        $pen.Dispose()
                    }
                }
            }
            $g.Dispose()
            if ($null -eq $exportCrop) {
                $succeeded = $true
                return $flat
            }
            # Annotations were painted in source coordinates, so trimming the
            # composed bitmap is enough: the crop needs no per-annotation maths.
            $exportRectangle = Get-SnipExportRectangle -Width $Bitmap.Width `
                -Height $Bitmap.Height -CropRectangle $exportCrop
            $cropped = New-Object System.Drawing.Bitmap $exportRectangle.Width,
                $exportRectangle.Height,
                ([System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
            $cropGraphics = [System.Drawing.Graphics]::FromImage($cropped)
            # Nearest-neighbour + SourceCopy keeps the blit pixel-exact: no
            # resampling, no half-pixel shift, and source alpha is preserved.
            $cropGraphics.InterpolationMode =
                [System.Drawing.Drawing2D.InterpolationMode]::NearestNeighbor
            $cropGraphics.PixelOffsetMode =
                [System.Drawing.Drawing2D.PixelOffsetMode]::Half
            $cropGraphics.CompositingMode =
                [System.Drawing.Drawing2D.CompositingMode]::SourceCopy
            $cropGraphics.DrawImage($flat,
                [System.Drawing.Rectangle]::new(0, 0,
                    [int]$exportRectangle.Width, [int]$exportRectangle.Height),
                [System.Drawing.Rectangle]::new([int]$exportRectangle.X,
                    [int]$exportRectangle.Y, [int]$exportRectangle.Width,
                    [int]$exportRectangle.Height),
                [System.Drawing.GraphicsUnit]::Pixel)
            $cropGraphics.Dispose()
            $flat.Dispose()
            $succeeded = $true
            return $cropped
        } finally {
            if ($null -ne $g) { try { $g.Dispose() } catch {} }
            if ($null -ne $cropGraphics) { try { $cropGraphics.Dispose() } catch {} }
            if (-not $succeeded) {
                if ($null -ne $cropped) { try { $cropped.Dispose() } catch {} }
                if ($null -ne $flat) { try { $flat.Dispose() } catch {} }
            }
        }
    }

    $copyBtn = $win.FindName('CopyBtn')
    $invokeCopy = {
        param([bool]$CloseAfterCopy)
        $operation = if ($CloseAfterCopy) { 'CopyAndClose' } else { 'CopyKeepOpen' }
        if ($OnOutputStarting) { & $OnOutputStarting $operation }
        $flat = $null
        $success = $false
        $copyError = $null
        try {
            $flat = Get-FlattenedBitmap
            $clipSrc = Convert-BitmapToBitmapSource $flat
            $retrySchedule = @(50, 100, 200)
            for ($attempt = 0; $attempt -le $retrySchedule.Count; $attempt++) {
                try {
                    & $previewContext.ClipboardSetter $clipSrc
                    $success = $true
                    break
                } catch {
                    $copyError = $_
                    if ($attempt -lt $retrySchedule.Count) {
                        & $previewContext.RetryDelay $retrySchedule[$attempt]
                    }
                }
            }
            if ($success) {
                # A crop changes what the clipboard actually holds, so say so.
                $copyStatus = if ($null -ne $previewContext.CropRectangle) {
                    'Copied {0} {1} {2} px' -f $clipSrc.PixelWidth,
                        ([char]0x00D7), $clipSrc.PixelHeight
                } else { 'Copied to clipboard' }
                & $previewContext.SetStatus $copyStatus 'Success'
            } else {
                & $previewContext.SetStatus 'Clipboard is unavailable' 'Error'
                if ($null -ne $copyError) {
                    Write-SnipDiag -Message 'Clipboard copy failed' -ErrorRecord $copyError
                }
            }
        } catch {
            & $previewContext.SetStatus 'Clipboard is unavailable' 'Error'
            Write-SnipDiag -Message 'Clipboard copy failed' -ErrorRecord $_
        } finally {
            if ($null -ne $flat -and $flat -ne $Bitmap) {
                try { $flat.Dispose() } catch {}
            }
            if ($OnOutputCompleted) { & $OnOutputCompleted $operation $success }
        }
        if ($success -and $CloseAfterCopy) {
            $previewLifecycle.Result = 'Completed'
            $win.Close()
        }
        $success
    }.GetNewClosure()
    $platformActions.Copy = $invokeCopy
    $copyBtn.Add_Click({
        & $applyPresentationEffect ([pscustomobject]@{ Name='Copy'; CloseAfter=$true })
    }.GetNewClosure())
    $previewContext.SplitControls.Copy.MenuItems.CopyKeepOpen.Add_Click({
        & $applyPresentationEffect ([pscustomobject]@{ Name='Copy'; CloseAfter=$false })
    }.GetNewClosure())
    $invokeSave = {
        if ($OnOutputStarting) { & $OnOutputStarting 'Save' }
        $flat = $null
        $success = $false
        try {
            $flat = Get-FlattenedBitmap
            $savedPath = & $previewContext.SaveBitmap $flat
            $success = -not [string]::IsNullOrWhiteSpace([string]$savedPath)
            if ($success) {
                $previewContext.SavedRevision = $previewContext.EditRevision
                if ($null -ne $previewContext.RefreshTitleBlock) {
                    & $previewContext.RefreshTitleBlock
                }
            }
            # Only announce on a cropped save: the uncropped path keeps its
            # existing silent-status behaviour.
            if ($success -and $null -ne $previewContext.CropRectangle) {
                & $previewContext.SetStatus (
                    'Saved {0} {1} {2} px' -f $flat.Width,
                        ([char]0x00D7), $flat.Height) 'Success'
            }
        } catch {
            Write-SnipDiag -Message 'Save failed' -ErrorRecord $_
            $saveFailure = Get-SnipShortErrorReason -ErrorRecord $_
            try { & $previewContext.SetStatus "Save failed: $saveFailure" 'Error' } catch {}
        } finally {
            if ($null -ne $flat -and $flat -ne $Bitmap) {
                try { $flat.Dispose() } catch {}
            }
            if ($OnOutputCompleted) { & $OnOutputCompleted 'Save' $success }
        }
    }.GetNewClosure()
    $platformActions.Save = $invokeSave
    $win.FindName('SaveBtn').Add_Click({
        & $applyPresentationEffect ([pscustomobject]@{ Name='Save' })
    }.GetNewClosure())
    $invokeNewSnip = {
        $previewLifecycle.Result = 'Preempted'
        if ($OnNewSnip) { & $OnNewSnip }
        $win.Close()
    }.GetNewClosure()
    $platformActions.NewSnip = $invokeNewSnip
    $win.FindName('NewBtn').Add_Click({
        & $applyPresentationEffect ([pscustomobject]@{ Name='NewSnip' })
    }.GetNewClosure())
    $win.FindName('DuplicateBtn').Add_Click({ & $duplicateSelection }.GetNewClosure())
    $win.FindName('DeleteBtn').Add_Click({ & $deleteSelection }.GetNewClosure())
    $win.FindName('CloseBtn').Add_Click({
        & $applyPresentationEffect ([pscustomobject]@{ Name='Close' })
    }.GetNewClosure())

    $previewHelper = New-Object System.Windows.Interop.WindowInteropHelper $win
    # SourceInitialized fires once the OS hwnd exists but before the window
    # paints. Register here so a window-capture triggered with the preview
    # in focus correctly falls back to the virtual desktop.
    $win.Add_SourceInitialized({
        Register-SelfWindowHandle -Hwnd $previewHelper.Handle
    }.GetNewClosure())
    $previewSurface = [pscustomobject]@{
        Kind = 'Preview'
        Window = $win
        Close = {
            param([string]$result)
            $previewLifecycle.Result = $result
            $win.Close()
        }.GetNewClosure()
    }
    $win.Add_Closed({
        try { $win.Remove_SizeChanged($responsiveSizeChanged) } catch {}
        try { & $cancelDraft } catch {}
        try { & $previewContext.CommandRouter.CloseTransientMenus } catch {}
        if ([object]::ReferenceEquals($script:ActivePreviewContext, $previewContext)) {
            $script:ActivePreviewContext = $null
        }
        try { Unregister-SelfWindowHandle -Hwnd $previewHelper.Handle } catch {}
        # Preview owns the original only after the transfer callback succeeds.
        # The one-shot guard protects exceptional close paths from re-disposal.
        if ($previewLifecycle.OwnershipAccepted -and -not $previewLifecycle.BitmapDisposed) {
            $previewLifecycle.BitmapDisposed = $true
            try { if ($Bitmap) { $Bitmap.Dispose() } }
            catch { Write-SnipDiag -Message 'Bitmap dispose failed' -ErrorRecord $_ }
        }
    }.GetNewClosure())
    $previewLifecycle.CleanupInstalled = $true
    try {
        if ($OnSurfaceReady) { & $OnSurfaceReady $previewSurface }
        if ($OnOwnershipAccepted) { & $OnOwnershipAccepted $previewLifecycle }
        $previewLifecycle.OwnershipAccepted = $true
    } catch {
        try { $win.Close() } catch {}
        throw
    }

    if ($TestAction) {
        $kit = @{
            Win            = $win
            Context        = $previewContext
            CommandRouter  = $previewContext.CommandRouter
            StudioRoot     = $studioShell.StudioRoot
            State          = $state
            LayoutScale    = $layoutScale
            Scroller       = $scroller
            ImageHost      = $imageHost
            PreviewImage   = $previewImage
            AnnotationLayer = $annotationLayer
            InteractionLayer = $interactionLayer
            SelectionLayer = $selectionLayer
            HighlightLayer = $highlightLayer
            PropertyIsland = $studioShell.PropertyIsland
            ToolDock       = $studioShell.ToolDock
            ViewportIsland = $studioShell.ViewportIsland
            StatusIsland   = $studioShell.StatusIsland
            SplitControls  = $previewContext.SplitControls
            PropertyState  = $previewContext.PropertyState
            SetResponsiveMode = $setResponsiveMode
            SetStudioTool   = $setStudioTool
            SyncPresentationCommandState = $syncPresentationCommandState
            SetSelectedAnnotation = $setSelectedAnnotation
            SetStatus       = $previewContext.SetStatus
            ClearStatus     = $previewContext.ClearStatus
            ZoomText       = $zoomText
            HighlightBtn   = $highlightBtn
            RectBtn        = $rectBtn
            ArrowBtn       = $arrowBtn
            TextBtn        = $textBtn
            Bitmap         = $Bitmap
            Palette        = $palette
            SetZoom        = $setZoom
            ZoomBy         = $zoomBy
            ZoomAtPoint    = $zoomAtPoint
            FitToViewport  = $fitToViewport
            BeginPan       = $beginPan
            UpdatePan      = $updatePan
            EndPan         = $endPan
            BeginDraw      = $beginDraw
            UpdateDraw     = $updateDraw
            FinishDraw     = $finishDraw
            PlaceStep      = $placeStep
            GetToolProperties = $getToolProperties
            OpenText       = $openText
            HandleMouseDown = $handleMouseDown
            HandlePreviewKeyDown = $handlePreviewKeyDown
            BeginSelectGesture = $beginSelectGesture
            UpdateSelectGesture = $updateSelectGesture
            CompleteSelectGesture = $completeSelectGesture
            BeginCropDraft = $beginCropDraft
            GetCropHandleAt = $getCropHandleAt
            UpdateCropDraft = $updateCropDraft
            ApplyCropDraft = $applyCropDraft
            ResetCrop = $resetCrop
            PickColor       = $pickColor
            Render         = ${function:script:Render-Annotations}
            Snapshot       = ${function:script:Snapshot-State}
            Undo           = ${function:script:Do-Undo}
            Redo           = ${function:script:Do-Redo}
            FindAt         = ${function:script:Find-AnnotationAt}
            Flatten        = ${function:script:Get-FlattenedBitmap}
            Surface        = $previewSurface
            OwnershipState = $previewLifecycle
        }
        # The Loaded handler below is a GetNewClosure() block, where $script:
        # resolves to the closure's own dynamic module rather than this
        # script, so a failure is handed back through a shared object.
        $pwTestFailure = @{ Error = $null }
        # Hide off-screen so the window is effectively headless.
        $win.WindowStartupLocation = 'Manual'
        $win.Left = -5000; $win.Top = -5000
        # Loaded is raised before the first present, so running the test body
        # inline there leaves the client area unpainted for any TestAction that
        # pumps a nested DispatcherFrame (screenshot/driver harnesses capture a
        # blank window). Post the invocation instead so Loaded returns and the
        # window renders once before the test body runs.
        $win.Add_Loaded({
            $win.Dispatcher.BeginInvoke(
                [System.Windows.Threading.DispatcherPriority]::ApplicationIdle,
                [action]{
                    try { & $TestAction $kit }
                    catch { $pwTestFailure.Error = $_ }
                    finally { try { $win.Close() } catch {} }
                }) | Out-Null
        }.GetNewClosure())
        $win.ShowDialog() | Out-Null
        if ($pwTestFailure.Error) { throw $pwTestFailure.Error }
        return $previewLifecycle.Result
    }

    try {
        $win.ShowDialog() | Out-Null
    } catch {
        $previewLifecycle.Result = 'Failed'
        try { $win.Close() } catch {}
    }
    return $previewLifecycle.Result
}

$script:WidgetWindow = $null

# Set once teardown starts so closing the widget then is not read as the user
# switching it off. Closures reach it through these functions: a
# GetNewClosure scriptblock has its own $script: scope.
$script:SnipShuttingDown = $false

function Set-SnipShuttingDown {
    param([bool]$Value = $true)
    $script:SnipShuttingDown = $Value
}

function Test-SnipShuttingDown { [bool]$script:SnipShuttingDown }

# True while a capture, the editor or a Settings / About window is in progress:
# the warm-up then holds off, so it never stalls an overlay being dragged, and
# whatever it would have paid for is being paid by the real thing.
function Test-SnipWarmupDeferred {
    $coordinator = $script:CaptureCoordinator
    $null -ne $coordinator -and $coordinator.Phase -ne 'Idle'
}

# Runs the warm-up actions one at a time at ApplicationIdle priority: each one
# waits until the dispatcher has no input or other work pending, and the next
# is only queued once it returns, so a click or key press never waits for more
# than the single action already running. While -Wait answers true nothing
# runs; it is asked again every -RetryInterval. A failing action is logged and
# the rest still run; nothing more starts once SnipIT is shutting down.
function Start-SnipIdleWarmup {
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()] [scriptblock[]]$Actions = @($script:SnipIdleWarmupActions),
        [System.Windows.Threading.Dispatcher]$Dispatcher =
            [System.Windows.Threading.Dispatcher]::CurrentDispatcher,
        [scriptblock]$Wait = { Test-SnipWarmupDeferred },
        [timespan]$RetryInterval = [timespan]::FromSeconds(1)
    )

    if (@($Actions).Count -eq 0) { return }
    $state = [pscustomobject]@{
        Pending = [System.Collections.Generic.Queue[scriptblock]]::new([scriptblock[]]$Actions)
        Dispatcher = $Dispatcher
        Wait = $Wait
        Retry = [System.Windows.Threading.DispatcherTimer]::new(
            [System.Windows.Threading.DispatcherPriority]::Background, $Dispatcher)
        Step = $null
    }
    $state.Retry.Interval = $RetryInterval
    $state.Retry.add_Tick({
        $state.Retry.Stop()
        [void]$state.Dispatcher.BeginInvoke(
            [System.Windows.Threading.DispatcherPriority]::ApplicationIdle, $state.Step)
    }.GetNewClosure())
    $state.Step = [Action]{
        if ($state.Pending.Count -eq 0 -or (Test-SnipShuttingDown)) { return }
        $busy = $false
        try { $busy = [bool](& $state.Wait) }
        catch { Write-SnipDiag -Message 'Idle warm-up wait check failed' -ErrorRecord $_ }
        if ($busy) { $state.Retry.Start(); return }
        $action = $state.Pending.Dequeue()
        try { & $action }
        catch { Write-SnipDiag -Message 'Idle warm-up action failed' -ErrorRecord $_ }
        if ($state.Pending.Count -gt 0) {
            [void]$state.Dispatcher.BeginInvoke(
                [System.Windows.Threading.DispatcherPriority]::ApplicationIdle, $state.Step)
        }
    }.GetNewClosure()
    [void]$Dispatcher.BeginInvoke(
        [System.Windows.Threading.DispatcherPriority]::ApplicationIdle, $state.Step)
}

function Show-SettingsWindow {
    [CmdletBinding()]
    param(
        $Context = $script:UtilityContext,
        [scriptblock]$TestAction
    )

    if ($null -eq $Context) {
        throw [ArgumentNullException]::new('Context')
    }
    foreach ($requiredProperty in 'Settings','SettingsPath','RegisteredHotkey','Hwnd') {
        if ($null -eq $Context.PSObject.Properties[$requiredProperty]) {
            throw [ArgumentException]::new("Settings context is missing '$requiredProperty'.", 'Context')
        }
    }

    [xml]$xaml = [xml](Get-SnipXamlText -Name 'SettingsWindow')
    $reader = [System.Xml.XmlNodeReader]::new($xaml)
    try {
        $window = [System.Windows.Markup.XamlReader]::Load($reader)
    } finally {
        $reader.Dispose()
    }
    [void](Initialize-SnipWindowTheme -Window $window -Surface Panel)

    $shortcutRecorder = $window.FindName('ShortcutRecorder')
    $recorderHint = $window.FindName('RecorderHint')
    $shortcutText = $window.FindName('ShortcutText')
    $keycapPanel = $window.FindName('KeycapPanel')
    $saveFolderBox = $window.FindName('SaveFolderBox')
    $browseButton = $window.FindName('BrowseBtn')
    $saveFormatBox = $window.FindName('SaveFormatBox')
    # The segmented control: one RadioButton per format, keyed by the token the
    # settings file stores (its Tag), so the UI label ("PNG") stays free of the
    # settings vocabulary ("Png").
    $saveFormatOptions = [ordered]@{
        Png = $window.FindName('SaveFormatPng')
        Jpeg = $window.FindName('SaveFormatJpeg')
        Bmp = $window.FindName('SaveFormatBmp')
    }
    $launchCheck = $window.FindName('LaunchCheck')
    $widgetCheck = $window.FindName('WidgetCheck')
    $errorText = $window.FindName('ErrorText')
    $cancelButton = $window.FindName('CancelBtn')
    $saveButton = $window.FindName('SaveBtn')

    $saveFolderBox.Text = [string]$Context.Settings.SaveFolder
    $normalizeSaveFormat = {
        param($Value)
        switch ([string]$Value) { 'Jpeg' { 'Jpeg' } 'Bmp' { 'Bmp' } default { 'Png' } }
    }
    $formatSettingProperty = $Context.Settings.PSObject.Properties['SaveFormat']
    $seededFormatValue = if ($null -ne $formatSettingProperty) { $formatSettingProperty.Value } else { 'Png' }
    $seededFormat = & $normalizeSaveFormat $seededFormatValue
    $saveFormatOptions[$seededFormat].IsChecked = $true
    $readSaveFormat = {
        $selectedTag = 'Png'
        foreach ($option in $saveFormatOptions.Values) {
            if ([bool]$option.IsChecked) { $selectedTag = $option.Tag; break }
        }
        & $normalizeSaveFormat $selectedTag
    }.GetNewClosure()
    $launchCheck.IsChecked = [bool]$Context.Settings.LaunchAtSignIn
    $widgetCheck.IsChecked = [bool]$Context.Settings.WidgetVisible
    $formatActiveShortcut = {
        param($binding)
        if ($null -eq $binding) { return 'Unavailable' }
        Format-SnipHotkey -Modifiers ([int]$binding.Modifiers) -VirtualKey ([int]$binding.VirtualKey)
    }
    # The combo is shown as keycaps -- raised, with a small bottom edge -- drawn
    # from the canonical text, which ShortcutText keeps (collapsed) for the suite.
    $showShortcut = {
        param([string]$Text)
        $shortcutText.Text = $Text
        $keycapPanel.Children.Clear()
        foreach ($part in @($Text -split '\+')) {
            if ([string]::IsNullOrWhiteSpace($part)) { continue }
            $keycap = [System.Windows.Controls.Border]::new()
            $keycap.CornerRadius = [System.Windows.CornerRadius]::new(4)
            $keycap.BorderThickness = [System.Windows.Thickness]::new(0, 0, 0, 2)
            $keycap.Padding = [System.Windows.Thickness]::new(7, 1, 7, 1)
            $keycap.Margin = [System.Windows.Thickness]::new(0, 0, 4, 0)
            $keycap.SetResourceReference([System.Windows.Controls.Border]::BackgroundProperty, 'SnipRaisedBrush')
            $keycap.SetResourceReference([System.Windows.Controls.Border]::BorderBrushProperty, 'SnipMatBrush')
            $label = [System.Windows.Controls.TextBlock]::new()
            $label.Text = $part
            $label.FontSize = 12
            $label.FontWeight = [System.Windows.FontWeights]::SemiBold
            $label.SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, 'SnipInkBrush')
            $keycap.Child = $label
            [void]$keycapPanel.Children.Add($keycap)
        }
    }.GetNewClosure()
    & $showShortcut (& $formatActiveShortcut $Context.RegisteredHotkey)

    $registerProperty = $Context.PSObject.Properties['RegisterHotkey']
    $registerHotkey = if ($null -ne $registerProperty -and $registerProperty.Value -is [scriptblock]) {
        $registerProperty.Value
    } else {
        { param($hwnd,$id,$modifiers,$virtualKey) [Native]::RegisterHotKey($hwnd,$id,$modifiers,$virtualKey) }
    }
    $unregisterProperty = $Context.PSObject.Properties['UnregisterHotkey']
    $unregisterHotkey = if ($null -ne $unregisterProperty -and $unregisterProperty.Value -is [scriptblock]) {
        $unregisterProperty.Value
    } else {
        { param($hwnd,$id) [Native]::UnregisterHotKey($hwnd,$id) }
    }
    $setFeedback = {
        param([string]$Message, [ValidateSet('Error','Success','Neutral')] [string]$Kind = 'Error')
        $errorText.Text = $Message
        # Darkroom tokens, referenced by key: error and success text both clear
        # 4.5:1 on the panel the footer sits on.
        $brushKey = switch ($Kind) {
            'Success' { 'SnipSuccessBrush' }
            'Neutral' { 'SnipInk2Brush' }
            default { 'SnipErrorBrush' }
        }
        $errorText.SetResourceReference(
            [System.Windows.Controls.TextBlock]::ForegroundProperty, $brushKey)
    }.GetNewClosure()
    $recordShortcut = {
        param([int]$Modifiers, [int]$VirtualKey)

        $result = Set-SnipHotkeyBinding -Context $Context `
            -Candidate ([pscustomobject]@{ Modifiers = $Modifiers; VirtualKey = $VirtualKey }) `
            -Register $registerHotkey -Unregister $unregisterHotkey
        & $showShortcut (& $formatActiveShortcut $result.ActiveBinding)
        if ($result.Success) {
            & $setFeedback '' Neutral
        } elseif ($result.RollbackError -and $null -ne $result.ActiveBinding) {
            & $setFeedback ("{0} {1} Retry with another shortcut or close SnipIT to retry cleanup." -f
                $result.CandidateError, $result.RollbackError) Error
        } elseif ($result.RollbackError) {
            & $setFeedback ("{0} {1} No global shortcut is active; capture remains available from the tray." -f
                $result.CandidateError, $result.RollbackError) Error
        } elseif ($null -ne $result.ActiveBinding) {
            & $setFeedback ("{0}; previous shortcut remains active." -f $result.CandidateError) Error
        } else {
            & $setFeedback ("{0} No global shortcut is active; capture remains available from the tray." -f
                $result.CandidateError) Error
        }

        $hotkeyChangedProperty = $Context.PSObject.Properties['OnHotkeyChanged']
        if ($null -ne $hotkeyChangedProperty -and $hotkeyChangedProperty.Value -is [scriptblock]) {
            & $hotkeyChangedProperty.Value $result | Out-Null
        }
        $result
    }.GetNewClosure()
    $recorderState = [pscustomobject]@{ LastHandled = $false }
    $recordKey = {
        param(
            [System.Windows.Input.Key]$Key,
            [System.Windows.Input.Key]$SystemKey,
            [System.Windows.Input.ModifierKeys]$Modifiers
        )

        $recorderState.LastHandled = $false
        $resolvedKey = if ($Key -eq [System.Windows.Input.Key]::System) { $SystemKey } else { $Key }
        if ($resolvedKey -eq [System.Windows.Input.Key]::Tab) {
            return $null
        }
        $recorderState.LastHandled = $true
        if ($resolvedKey -in @(
            [System.Windows.Input.Key]::LeftCtrl, [System.Windows.Input.Key]::RightCtrl,
            [System.Windows.Input.Key]::LeftAlt, [System.Windows.Input.Key]::RightAlt,
            [System.Windows.Input.Key]::LeftShift, [System.Windows.Input.Key]::RightShift,
            [System.Windows.Input.Key]::LWin, [System.Windows.Input.Key]::RWin)) {
            return $null
        }

        $modifierBits = 0x4000
        if (($Modifiers -band [System.Windows.Input.ModifierKeys]::Control) -ne 0) { $modifierBits = $modifierBits -bor 0x2 }
        if (($Modifiers -band [System.Windows.Input.ModifierKeys]::Alt) -ne 0) { $modifierBits = $modifierBits -bor 0x1 }
        if (($Modifiers -band [System.Windows.Input.ModifierKeys]::Shift) -ne 0) { $modifierBits = $modifierBits -bor 0x4 }
        if (($Modifiers -band [System.Windows.Input.ModifierKeys]::Windows) -ne 0) { $modifierBits = $modifierBits -bor 0x8 }
        $virtualKey = [System.Windows.Input.KeyInterop]::VirtualKeyFromKey($resolvedKey)
        & $recordShortcut $modifierBits $virtualKey
    }.GetNewClosure()
    $saveChanges = {
        $previousSettings = [pscustomobject][ordered]@{
            Version = $Context.Settings.Version
            Hotkey = $Context.Settings.Hotkey
            SaveFolder = $Context.Settings.SaveFolder
            SaveFormat = $Context.Settings.SaveFormat
            LaunchAtSignIn = $Context.Settings.LaunchAtSignIn
            WidgetVisible = $Context.Settings.WidgetVisible
        }
        $candidatePersisted = $false
        $startupAttempted = $false
        $widgetAttempted = $false
        try {
            $folder = $saveFolderBox.Text.Trim()
            if ([string]::IsNullOrWhiteSpace($folder)) {
                throw [ArgumentException]::new('Choose a default save folder.')
            }
            $updatedSettings = [pscustomobject][ordered]@{
                Version = $Context.Settings.Version
                Hotkey = $Context.Settings.Hotkey
                SaveFolder = $folder
                SaveFormat = & $readSaveFormat
                LaunchAtSignIn = [bool]$launchCheck.IsChecked
                WidgetVisible = [bool]$widgetCheck.IsChecked
            }
            Save-SnipSettings -Settings $updatedSettings -Path ([string]$Context.SettingsPath)
            $candidatePersisted = $true

            $Context.Settings.SaveFolder = $updatedSettings.SaveFolder
            $Context.Settings.SaveFormat = $updatedSettings.SaveFormat
            $Context.Settings.LaunchAtSignIn = $updatedSettings.LaunchAtSignIn
            $Context.Settings.WidgetVisible = $updatedSettings.WidgetVisible
            $syncProperty = $Context.PSObject.Properties['SyncStartup']
            if ($null -ne $syncProperty -and $syncProperty.Value -is [scriptblock]) {
                $startupAttempted = $true
                & $syncProperty.Value $Context.Settings | Out-Null
            }
            $widgetProperty = $Context.PSObject.Properties['SetWidgetVisible']
            if ($null -ne $widgetProperty -and $widgetProperty.Value -is [scriptblock]) {
                $widgetAttempted = $true
                & $widgetProperty.Value ([bool]$Context.Settings.WidgetVisible) | Out-Null
            }
            & $setFeedback 'Settings saved.' Success
            return $true
        } catch {
            $failureMessage = $_.Exception.Message
            $rollbackErrors = [System.Collections.Generic.List[string]]::new()
            try {
                $Context.Settings.SaveFolder = $previousSettings.SaveFolder
                $Context.Settings.SaveFormat = $previousSettings.SaveFormat
                $Context.Settings.LaunchAtSignIn = $previousSettings.LaunchAtSignIn
                $Context.Settings.WidgetVisible = $previousSettings.WidgetVisible
            } catch {
                $rollbackErrors.Add("in-memory settings: $($_.Exception.Message)")
            }
            if ($startupAttempted) {
                try { & $syncProperty.Value $previousSettings | Out-Null }
                catch { $rollbackErrors.Add("launch-at-sign-in: $($_.Exception.Message)") }
            }
            if ($widgetAttempted) {
                try { & $widgetProperty.Value ([bool]$previousSettings.WidgetVisible) | Out-Null }
                catch { $rollbackErrors.Add("widget visibility: $($_.Exception.Message)") }
            }
            if ($candidatePersisted) {
                try {
                    Save-SnipSettings -Settings $previousSettings -Path ([string]$Context.SettingsPath)
                } catch {
                    $rollbackErrors.Add("settings file: $($_.Exception.Message)")
                }
            }
            if ($rollbackErrors.Count -eq 0) {
                & $setFeedback ("Settings could not be saved: {0} Previous settings were restored." -f
                    $failureMessage) Error
            } else {
                & $setFeedback ("Settings could not be saved: {0} Previous settings could not be fully restored: {1}" -f
                    $failureMessage, ($rollbackErrors -join '; ')) Error
            }
            return $false
        }
    }.GetNewClosure()

    $surfaceState = [pscustomobject]@{ Result = 'UserCancelled'; Published = $false }
    $surface = [pscustomobject]@{ Window = $window; RequestedResult = 'UserCancelled'; Close = $null }
    $closeSurface = {
        param([string]$Result = 'Preempted')
        $surfaceState.Result = $Result
        $surface.RequestedResult = $Result
        if ($window.IsVisible) { $window.Close() }
    }.GetNewClosure()
    $surface.Close = $closeSurface

    $lifecycleParameters = @{ Window = $window }
    $registerWindowProperty = $Context.PSObject.Properties['RegisterWindow']
    $unregisterWindowProperty = $Context.PSObject.Properties['UnregisterWindow']
    if ($null -ne $registerWindowProperty -and $registerWindowProperty.Value -is [scriptblock]) {
        $lifecycleParameters.Register = $registerWindowProperty.Value
    }
    if ($null -ne $unregisterWindowProperty -and $unregisterWindowProperty.Value -is [scriptblock]) {
        $lifecycleParameters.Unregister = $unregisterWindowProperty.Value
    }
    $lifecycle = Connect-SnipWindowLifecycle @lifecycleParameters
    $surfaceReadyProperty = $Context.PSObject.Properties['OnSurfaceReady']
    $surfaceReadyHandler = [EventHandler]{
        param($sender, $eventArgs)
        if (-not $surfaceState.Published -and $null -ne $surfaceReadyProperty -and
            $surfaceReadyProperty.Value -is [scriptblock]) {
            $surfaceState.Published = $true
            & $surfaceReadyProperty.Value $surface | Out-Null
        }
    }.GetNewClosure()

    $recorderKeyHandler = [System.Windows.Input.KeyEventHandler]{
        param($sender, $eventArgs)
        & $recordKey $eventArgs.Key $eventArgs.SystemKey ([System.Windows.Input.Keyboard]::Modifiers) | Out-Null
        $eventArgs.Handled = [bool]$recorderState.LastHandled
    }.GetNewClosure()
    $windowKeyHandler = [System.Windows.Input.KeyEventHandler]{
        param($sender, $eventArgs)
        if ($eventArgs.Key -eq [System.Windows.Input.Key]::Escape) {
            $surfaceState.Result = 'UserCancelled'
            $window.Close()
            $eventArgs.Handled = $true
        }
    }.GetNewClosure()
    $closeClickHandler = [System.Windows.RoutedEventHandler]{
        param($sender, $eventArgs)
        $surfaceState.Result = 'UserCancelled'
        $window.Close()
    }.GetNewClosure()
    $saveClickHandler = [System.Windows.RoutedEventHandler]{ param($sender,$eventArgs) & $saveChanges | Out-Null }.GetNewClosure()
    # The browse button asks for a folder (the Context may supply the picker, so
    # the suite never opens a real dialog) and only a chosen one replaces the text.
    $browseProperty = $Context.PSObject.Properties['BrowseFolder']
    $browseFolder = if ($null -ne $browseProperty -and $browseProperty.Value -is [scriptblock]) {
        $browseProperty.Value
    } else {
        {
            param([string]$InitialDirectory, $Owner)
            if ($null -ne ('Microsoft.Win32.OpenFolderDialog' -as [type])) {
                $dialog = [Microsoft.Win32.OpenFolderDialog]::new()
                $dialog.Title = 'Choose the default save folder'
                if (-not [string]::IsNullOrWhiteSpace($InitialDirectory) -and
                    (Test-Path -LiteralPath $InitialDirectory -PathType Container)) {
                    $dialog.InitialDirectory = $InitialDirectory
                }
                if ($dialog.ShowDialog($Owner)) { [string]$dialog.FolderName }
            } else {
                $dialog = [System.Windows.Forms.FolderBrowserDialog]::new()
                try {
                    $dialog.Description = 'Choose the default save folder'
                    if (-not [string]::IsNullOrWhiteSpace($InitialDirectory) -and
                        (Test-Path -LiteralPath $InitialDirectory -PathType Container)) {
                        $dialog.SelectedPath = $InitialDirectory
                    }
                    if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
                        [string]$dialog.SelectedPath
                    }
                } finally { $dialog.Dispose() }
            }
        }
    }
    $browseClickHandler = [System.Windows.RoutedEventHandler]{
        param($sender,$eventArgs)
        try {
            $chosen = & $browseFolder $saveFolderBox.Text.Trim() $window
            if (-not [string]::IsNullOrWhiteSpace([string]$chosen)) {
                $saveFolderBox.Text = [string]$chosen
            }
        } catch {
            Write-SnipDiag -Message 'Folder picker failed' -ErrorRecord $_
            & $setFeedback 'The folder picker could not be opened. Type the folder path instead.' Error
        }
    }.GetNewClosure()
    $window.Add_SourceInitialized($surfaceReadyHandler)
    $shortcutRecorder.Add_PreviewKeyDown($recorderKeyHandler)
    # The recorder only listens while it holds keyboard focus, so the "Press a
    # key" prompt is shown for exactly that long.
    $recorderFocusHandler = [System.Windows.DependencyPropertyChangedEventHandler]{
        param($sender, $eventArgs)
        $recorderHint.Visibility = if ($sender.IsKeyboardFocused) { 'Visible' } else { 'Collapsed' }
    }.GetNewClosure()
    $shortcutRecorder.Add_IsKeyboardFocusedChanged($recorderFocusHandler)
    $window.Add_KeyDown($windowKeyHandler)
    $cancelButton.Add_Click($closeClickHandler)
    $saveButton.Add_Click($saveClickHandler)
    $browseButton.Add_Click($browseClickHandler)

    $kit = [pscustomobject]@{
        Window = $window
        Lifecycle = $lifecycle
        ShortcutRecorder = $shortcutRecorder
        KeycapPanel = $keycapPanel
        BrowseButton = $browseButton
        SaveFormatOptions = $saveFormatOptions
        RecorderHint = $recorderHint
        ShortcutText = $shortcutText
        SaveFolderBox = $saveFolderBox
        SaveFormatBox = $saveFormatBox
        ReadSaveFormat = $readSaveFormat
        LaunchCheck = $launchCheck
        WidgetCheck = $widgetCheck
        ErrorText = $errorText
        RecordShortcut = $recordShortcut
        RecordKey = $recordKey
        RecorderState = $recorderState
        SaveChanges = $saveChanges
        Close = $closeSurface
    }

    try {
        if ($TestAction) {
            $window.WindowStartupLocation = 'Manual'
            $window.Left = -10000
            $window.Top = -10000
            $window.ShowActivated = $false
            $window.Show()
            $window.UpdateLayout()
            & $TestAction $kit | Out-Null
            if ($window.IsVisible) { $window.Close() }
        } else {
            $window.ShowDialog() | Out-Null
        }
    } catch {
        $surfaceState.Result = 'Failed'
        throw
    } finally {
        try {
            if ($window.IsVisible) { $window.Close() }
            $window.Remove_SourceInitialized($surfaceReadyHandler)
            $shortcutRecorder.Remove_PreviewKeyDown($recorderKeyHandler)
            $shortcutRecorder.Remove_IsKeyboardFocusedChanged($recorderFocusHandler)
            $window.Remove_KeyDown($windowKeyHandler)
            $cancelButton.Remove_Click($closeClickHandler)
            $saveButton.Remove_Click($saveClickHandler)
            $browseButton.Remove_Click($browseClickHandler)
        } finally {
            $surfaceClosedProperty = $Context.PSObject.Properties['OnSurfaceClosed']
            if ($null -ne $surfaceClosedProperty -and
                $surfaceClosedProperty.Value -is [scriptblock]) {
                & $surfaceClosedProperty.Value $surfaceState.Result $surface | Out-Null
            }
        }
    }
    $surfaceState.Result
}

function Show-AboutWindow {
    [CmdletBinding()]
    param(
        $Context = $script:UtilityContext,
        [scriptblock]$TestAction
    )

    if ($null -eq $Context) { $Context = [pscustomobject]@{} }
    $appVersionProperty = $Context.PSObject.Properties['AppVersion']
    $repositoryProperty = $Context.PSObject.Properties['Repository']
    $licenseProperty = $Context.PSObject.Properties['License']
    $hotkeyProperty = $Context.PSObject.Properties['RegisteredHotkey']
    $activeBinding = if ($null -ne $hotkeyProperty) { $hotkeyProperty.Value } else { $null }
    $metadata = [pscustomobject][ordered]@{
        Version = if ($null -ne $appVersionProperty -and
            -not [string]::IsNullOrWhiteSpace([string]$appVersionProperty.Value)) {
            [string]$appVersionProperty.Value
        } else { $script:SnipITAppVersion }
        PowerShell = $PSVersionTable.PSVersion.ToString()
        DotNet = [Environment]::Version.ToString()
        Repository = if ($null -ne $repositoryProperty -and
            -not [string]::IsNullOrWhiteSpace([string]$repositoryProperty.Value)) {
            [string]$repositoryProperty.Value
        } else { 'https://github.com/RandomCodeSpace/snipIT' }
        License = if ($null -ne $licenseProperty -and
            -not [string]::IsNullOrWhiteSpace([string]$licenseProperty.Value)) {
            [string]$licenseProperty.Value
        } else { 'MIT License' }
        ActiveShortcut = if ($null -eq $activeBinding) {
            'Unavailable'
        } else {
            Format-SnipHotkey -Modifiers ([int]$activeBinding.Modifiers) `
                -VirtualKey ([int]$activeBinding.VirtualKey)
        }
    }

    [xml]$xaml = [xml](Get-SnipXamlText -Name 'AboutWindow')
    $reader = [System.Xml.XmlNodeReader]::new($xaml)
    try { $window = [System.Windows.Markup.XamlReader]::Load($reader) }
    finally { $reader.Dispose() }
    [void](Initialize-SnipWindowTheme -Window $window -Surface Panel)

    # The embedded logo, decoded straight from its PNG bytes; if it cannot be
    # decoded the title still reads without it.
    try {
        $markBytes = Get-SnipLogoPngBytes -Variant Master
        if ($null -ne $markBytes) {
            $markStream = [System.IO.MemoryStream]::new([byte[]]$markBytes)
            try {
                $markImage = [System.Windows.Media.Imaging.BitmapImage]::new()
                $markImage.BeginInit()
                $markImage.StreamSource = $markStream
                $markImage.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
                $markImage.DecodePixelWidth = 112
                $markImage.EndInit()
                $markImage.Freeze()
                $window.FindName('AppMark').Source = $markImage
            } finally { $markStream.Dispose() }
        }
    } catch {
        Write-SnipDiag -Message 'About mark could not be decoded' -ErrorRecord $_
    }
    $window.FindName('VersionText').Text = $metadata.Version
    $window.FindName('PowerShellText').Text = $metadata.PowerShell
    $window.FindName('DotNetText').Text = $metadata.DotNet
    $window.FindName('ShortcutText').Text = $metadata.ActiveShortcut
    $window.FindName('RepositoryText').Text = $metadata.Repository
    $window.FindName('LicenseText').Text = $metadata.License
    # The repository row is a real Hyperlink: it opens in the default browser
    # through the shell, and only for an absolute http(s) URI.
    $repositoryLink = $window.FindName('RepositoryLink')
    $repositoryUri = $null
    if ([Uri]::TryCreate([string]$metadata.Repository,
            [UriKind]::Absolute, [ref]$repositoryUri) -and
        $repositoryUri.Scheme -in @('http','https')) {
        $repositoryLink.NavigateUri = $repositoryUri
    } else {
        $repositoryLink.IsEnabled = $false
    }
    $navigateHandler = [System.Windows.Navigation.RequestNavigateEventHandler]{
        param($sender, $eventArgs)
        try {
            Start-Process -FilePath ([string]$eventArgs.Uri.AbsoluteUri) | Out-Null
        } catch {
            Write-SnipDiag -Message 'Repository link launch failed' -ErrorRecord $_
        }
        $eventArgs.Handled = $true
    }
    $repositoryLink.Add_RequestNavigate($navigateHandler)
    $closeButton = $window.FindName('CloseBtn')

    $lifecycleParameters = @{ Window = $window }
    $registerWindowProperty = $Context.PSObject.Properties['RegisterWindow']
    $unregisterWindowProperty = $Context.PSObject.Properties['UnregisterWindow']
    if ($null -ne $registerWindowProperty -and $registerWindowProperty.Value -is [scriptblock]) {
        $lifecycleParameters.Register = $registerWindowProperty.Value
    }
    if ($null -ne $unregisterWindowProperty -and $unregisterWindowProperty.Value -is [scriptblock]) {
        $lifecycleParameters.Unregister = $unregisterWindowProperty.Value
    }
    $lifecycle = Connect-SnipWindowLifecycle @lifecycleParameters
    $surfaceState = [pscustomobject]@{ Result = 'UserCancelled'; Published = $false }
    $surface = [pscustomobject]@{ Window = $window; RequestedResult = 'UserCancelled'; Close = $null }
    $closeSurface = {
        param([string]$Result = 'Preempted')
        $surfaceState.Result = $Result
        $surface.RequestedResult = $Result
        if ($window.IsVisible) { $window.Close() }
    }.GetNewClosure()
    $surface.Close = $closeSurface
    $surfaceReadyProperty = $Context.PSObject.Properties['OnSurfaceReady']
    $surfaceReadyHandler = [EventHandler]{
        param($sender,$eventArgs)
        if (-not $surfaceState.Published -and $null -ne $surfaceReadyProperty -and
            $surfaceReadyProperty.Value -is [scriptblock]) {
            $surfaceState.Published = $true
            & $surfaceReadyProperty.Value $surface | Out-Null
        }
    }.GetNewClosure()
    $closeClickHandler = [System.Windows.RoutedEventHandler]{
        param($sender,$eventArgs)
        $surfaceState.Result = 'UserCancelled'
        $window.Close()
    }.GetNewClosure()
    $keyHandler = [System.Windows.Input.KeyEventHandler]{
        param($sender,$eventArgs)
        if ($eventArgs.Key -eq [System.Windows.Input.Key]::Escape) {
            $surfaceState.Result = 'UserCancelled'
            $window.Close()
            $eventArgs.Handled = $true
        }
    }.GetNewClosure()
    $window.Add_SourceInitialized($surfaceReadyHandler)
    $window.Add_KeyDown($keyHandler)
    $closeButton.Add_Click($closeClickHandler)

    $kit = [pscustomobject]@{
        Window = $window
        Lifecycle = $lifecycle
        Metadata = $metadata
        Close = $closeSurface
    }
    try {
        if ($TestAction) {
            $window.WindowStartupLocation = 'Manual'
            $window.Left = -10000
            $window.Top = -10000
            $window.ShowActivated = $false
            $window.Show()
            $window.UpdateLayout()
            & $TestAction $kit | Out-Null
            if ($window.IsVisible) { $window.Close() }
        } else {
            $window.ShowDialog() | Out-Null
        }
    } catch {
        $surfaceState.Result = 'Failed'
        throw
    } finally {
        try {
            if ($window.IsVisible) { $window.Close() }
            $window.Remove_SourceInitialized($surfaceReadyHandler)
            $window.Remove_KeyDown($keyHandler)
            $repositoryLink.Remove_RequestNavigate($navigateHandler)
            $closeButton.Remove_Click($closeClickHandler)
        } finally {
            $surfaceClosedProperty = $Context.PSObject.Properties['OnSurfaceClosed']
            if ($null -ne $surfaceClosedProperty -and
                $surfaceClosedProperty.Value -is [scriptblock]) {
                & $surfaceClosedProperty.Value $surfaceState.Result $surface | Out-Null
            }
        }
    }
    $surfaceState.Result
}

function Clear-SnipWidgetWindow {
    param([System.Windows.Window]$Window)
    if ($script:WidgetWindow -eq $Window) { $script:WidgetWindow = $null }
}

function Show-FloatingWidget {
    [CmdletBinding()]
    param(
        $Context = $script:UtilityContext,
        [scriptblock]$TestAction
    )

    if ($null -eq $Context -or $null -eq $Context.PSObject.Properties['Settings']) {
        throw [ArgumentException]::new('The widget requires a settings context.', 'Context')
    }
    if (-not [bool]$Context.Settings.WidgetVisible) {
        if ($script:WidgetWindow -and $script:WidgetWindow.IsVisible) {
            $script:WidgetWindow.Close()
        }
        return $null
    }
    if ($script:WidgetWindow -and -not $TestAction) {
        if (-not $script:WidgetWindow.IsVisible) { $script:WidgetWindow.Show() }
        return $script:WidgetWindow
    }

    $submitProperty = $Context.PSObject.Properties['SubmitRequest']
    $settingsProperty = $Context.PSObject.Properties['OpenSettings']
    if ($null -eq $submitProperty -or $submitProperty.Value -isnot [scriptblock]) {
        throw [ArgumentException]::new('The widget requires a SubmitRequest service.', 'Context')
    }
    if ($null -eq $settingsProperty -or $settingsProperty.Value -isnot [scriptblock]) {
        throw [ArgumentException]::new('The widget requires an OpenSettings service.', 'Context')
    }
    $submitRequest = $submitProperty.Value
    $openSettings = $settingsProperty.Value
    $topologyProviderProperty = $Context.PSObject.Properties['GetDisplayTopology']
    $topologyProvider = if ($null -ne $topologyProviderProperty -and
        $topologyProviderProperty.Value -is [scriptblock]) {
        $topologyProviderProperty.Value
    } else {
        { Get-SnipDisplayTopology }
    }
    $pointerProviderProperty = $Context.PSObject.Properties['GetPointerPhysicalPosition']
    $pointerProvider = if ($null -ne $pointerProviderProperty -and
        $pointerProviderProperty.Value -is [scriptblock]) {
        $pointerProviderProperty.Value
    } else {
        {
            $position = [System.Windows.Forms.Control]::MousePosition
            [pscustomobject]@{ X=[int]$position.X; Y=[int]$position.Y }
        }
    }
    $setWidgetPositionProperty = $Context.PSObject.Properties['SetWidgetPosition']
    $setWidgetPosition = if ($null -ne $setWidgetPositionProperty -and
        $setWidgetPositionProperty.Value -is [scriptblock]) {
        $setWidgetPositionProperty.Value
    } else {
        {
            param($hwnd,$bounds)
            [Native]::SetWindowPos(
                $hwnd, [IntPtr]::Zero,
                [int]$bounds.X, [int]$bounds.Y,
                [int]$bounds.Width, [int]$bounds.Height,
                [Native]::SWP_NOZORDER -bor [Native]::SWP_NOACTIVATE)
        }
    }

    [xml]$xaml = [xml](Get-SnipXamlText -Name 'FloatingWidget')
    $reader = [System.Xml.XmlNodeReader]::new($xaml)
    try { $window = [System.Windows.Markup.XamlReader]::Load($reader) }
    finally { $reader.Dispose() }
    [void](Initialize-SnipWindowTheme -Window $window)

    Initialize-SnipCaptureNative
    $widgetState = [pscustomobject]@{
        LastAnimationDuration = [timespan]::Zero
        Closed = $false
        ClosedHandler = $null
        SuppressVisibilitySync = $false
        LastValidMonitorId = $null
        Placement = $null
        PhysicalBounds = $null
        ShownPhysicalBounds = $null
        HiddenPhysicalBounds = $null
        CurrentPhysicalBounds = $null
        Topology = $null
        DisplayGeneration = [long]-1
        PointerRegion = $null
    }
    # Placement depends only on the topology and on which monitor (or gap, or
    # outside) the pointer is on, so it is recomputed only when one of those
    # changes: a display change bumps [SnipCaptureNative]::DisplayGeneration,
    # and -Reload (explicit reveal / conceal) rereads the topology anyway.
    $refreshWidgetPlacement = {
        param($PointerPhysicalPosition = $null, [bool]$Reload = $true)
        $generation = [SnipCaptureNative]::DisplayGeneration
        if ($Reload -or $null -eq $widgetState.Topology -or
            $generation -ne $widgetState.DisplayGeneration) {
            $widgetState.Topology = & $topologyProvider
            $widgetState.DisplayGeneration = $generation
            $widgetState.PointerRegion = $null
        }
        $topology = $widgetState.Topology
        $pointer = if ($null -eq $PointerPhysicalPosition) {
            & $pointerProvider
        } else { $PointerPhysicalPosition }
        $pointerX = [double]$pointer.X
        $pointerY = [double]$pointer.Y
        # Region: the index of the monitor under the pointer, -1 in a gap
        # between monitors, -2 outside the desktop.
        $region = -1
        $descriptors = $topology.Descriptors
        for ($index = 0; $index -lt $descriptors.Count; $index++) {
            $descriptor = $descriptors[$index]
            if ($pointerX -ge [double]$descriptor.X -and
                $pointerX -lt ([double]$descriptor.X + [double]$descriptor.Width) -and
                $pointerY -ge [double]$descriptor.Y -and
                $pointerY -lt ([double]$descriptor.Y + [double]$descriptor.Height)) {
                $region = $index
                break
            }
        }
        $pointerIsOnMonitor = $region -ge 0
        if (-not $pointerIsOnMonitor) {
            $virtualBounds = $topology.VirtualPhysicalBounds
            if (-not ($pointerX -ge [double]$virtualBounds.X -and
                $pointerX -lt ([double]$virtualBounds.X + [double]$virtualBounds.Width) -and
                $pointerY -ge [double]$virtualBounds.Y -and
                $pointerY -lt ([double]$virtualBounds.Y + [double]$virtualBounds.Height))) {
                $region = -2
            }
        }
        if ($null -ne $widgetState.Placement -and $region -eq $widgetState.PointerRegion) {
            return $widgetState.Placement
        }

        $placement = Get-SnipWidgetPlacement -Topology $topology `
            -PointerPhysicalPosition $pointer `
            -LastValidMonitorId $widgetState.LastValidMonitorId
        if ($pointerIsOnMonitor) { $widgetState.LastValidMonitorId = $placement.MonitorId }
        $widgetState.PointerRegion = $region

        $scaleX = [double]$placement.Monitor.DpiX / 96.0
        $scaleY = [double]$placement.Monitor.DpiY / 96.0
        $width = [int][math]::Round([double]$window.Width * $scaleX)
        $height = [int][math]::Round([double]$window.Height * $scaleY)
        $workArea = $placement.WorkAreaPhysicalBounds
        $left = [int][math]::Round([double]$workArea.X +
            (([double]$workArea.Width - $width) / 2.0))
        $shownTop = [int][math]::Round([double]$workArea.Y + (10.0 * $scaleY))
        $hiddenTop = [int][math]::Round([double]$workArea.Y - $height + (9.0 * $scaleY))
        $widgetState.Placement = $placement
        $widgetState.PhysicalBounds = [pscustomobject]@{
            X=$left; Y=$hiddenTop; Width=$width; Height=$height
        }
        $widgetState.ShownPhysicalBounds = [pscustomobject]@{
            X=$left; Y=$shownTop; Width=$width; Height=$height
        }
        $widgetState.HiddenPhysicalBounds = [pscustomobject]@{
            X=$left; Y=$hiddenTop; Width=$width; Height=$height
        }
        $placement
    }.GetNewClosure()
    & $refreshWidgetPlacement | Out-Null

    $applyWidgetPosition = {
        param([Parameter(Mandatory)] $PhysicalBounds)
        $helper = [System.Windows.Interop.WindowInteropHelper]::new($window)
        if ($helper.Handle -eq [IntPtr]::Zero) { return }
        [void](& $setWidgetPosition $helper.Handle $PhysicalBounds)
        $widgetState.CurrentPhysicalBounds = $PhysicalBounds
    }.GetNewClosure()
    $sourceInitializedHandler = [EventHandler]{
        param($sender,$eventArgs)
        & $applyWidgetPosition $widgetState.HiddenPhysicalBounds
    }.GetNewClosure()
    $window.Add_SourceInitialized($sourceInitializedHandler)
    $moveWidget = {
        param([bool]$Reveal)
        & $refreshWidgetPlacement | Out-Null
        $targetPhysicalBounds = if ($Reveal) {
            $widgetState.ShownPhysicalBounds
        } else {
            $widgetState.HiddenPhysicalBounds
        }
        $widgetState.LastAnimationDuration = [timespan]::Zero
        & $applyWidgetPosition $targetPhysicalBounds
    }.GetNewClosure()
    $reveal = { & $moveWidget $true }.GetNewClosure()
    $conceal = { & $moveWidget $false }.GetNewClosure()

    $buttons = [ordered]@{
        SmartBtn = $window.FindName('SmartBtn')
        FullBtn = $window.FindName('FullBtn')
        WindowBtn = $window.FindName('WindowBtn')
        SettingsBtn = $window.FindName('SettingsBtn')
    }
    $activeShortcutProperty = $Context.PSObject.Properties['ActiveShortcut']
    $activeShortcut = if ($null -ne $activeShortcutProperty -and
        -not [string]::IsNullOrWhiteSpace([string]$activeShortcutProperty.Value)) {
        [string]$activeShortcutProperty.Value
    } elseif ($null -ne $Context.PSObject.Properties['RegisteredHotkey'] -and
        $null -ne $Context.RegisteredHotkey) {
        Format-SnipHotkey -Modifiers ([int]$Context.RegisteredHotkey.Modifiers) `
            -VirtualKey ([int]$Context.RegisteredHotkey.VirtualKey)
    } else { 'Unavailable' }
    $buttons.SmartBtn.ToolTip = "Smart capture ($activeShortcut)"
    $smartClick = [System.Windows.RoutedEventHandler]{ param($sender,$eventArgs) & $submitRequest 'Smart' ([timespan]::Zero) 'Widget' | Out-Null }.GetNewClosure()
    $fullClick = [System.Windows.RoutedEventHandler]{ param($sender,$eventArgs) & $submitRequest 'Full' ([timespan]::Zero) 'Widget' | Out-Null }.GetNewClosure()
    $windowClick = [System.Windows.RoutedEventHandler]{ param($sender,$eventArgs) & $submitRequest 'Window' ([timespan]::Zero) 'Widget' | Out-Null }.GetNewClosure()
    $settingsClick = [System.Windows.RoutedEventHandler]{ param($sender,$eventArgs) & $openSettings | Out-Null }.GetNewClosure()
    $buttons.SmartBtn.Add_Click($smartClick)
    $buttons.FullBtn.Add_Click($fullClick)
    $buttons.WindowBtn.Add_Click($windowClick)
    $buttons.SettingsBtn.Add_Click($settingsClick)

    $mouseEnterHandler = [System.Windows.Input.MouseEventHandler]{ param($sender,$eventArgs) & $reveal }.GetNewClosure()
    $mouseLeaveHandler = [System.Windows.Input.MouseEventHandler]{
        param($sender,$eventArgs)
        if (-not $window.IsMouseOver) { & $conceal }
    }.GetNewClosure()
    $window.Add_MouseEnter($mouseEnterHandler)
    $window.Add_MouseLeave($mouseLeaveHandler)

    $timer = [System.Windows.Threading.DispatcherTimer]::new()
    $timer.Interval = [timespan]::FromMilliseconds(150)
    # Polls the pointer (there is no event for "the pointer reached the top
    # edge"), and moves the window only when its target changes.
    $timerTickHandler = [EventHandler]{
        param($sender,$eventArgs)
        $position = & $pointerProvider
        [void](& $refreshWidgetPlacement $position $false)
        $shownBounds = $widgetState.ShownPhysicalBounds
        $workArea = $widgetState.Placement.WorkAreaPhysicalBounds
        $target = if ([double]$position.Y -le ([double]$workArea.Y + 4.0) -and
            [double]$position.X -ge [double]$shownBounds.X -and
            [double]$position.X -le ([double]$shownBounds.X + [double]$shownBounds.Width)) {
            $shownBounds
        } elseif (-not $window.IsMouseOver -and
            [double]$position.Y -gt ([double]$shownBounds.Y + [double]$shownBounds.Height + 8.0)) {
            $widgetState.HiddenPhysicalBounds
        } else { $null }
        if ($null -ne $target -and
            -not [object]::ReferenceEquals($target, $widgetState.CurrentPhysicalBounds)) {
            $widgetState.LastAnimationDuration = [timespan]::Zero
            & $applyWidgetPosition $target
        }
    }.GetNewClosure()
    $timer.Add_Tick($timerTickHandler)
    $tickWidgetTimer = {
        $timerTickHandler.Invoke($timer, [EventArgs]::Empty)
    }.GetNewClosure()

    $lifecycleParameters = @{ Window = $window }
    $registerWindowProperty = $Context.PSObject.Properties['RegisterWindow']
    $unregisterWindowProperty = $Context.PSObject.Properties['UnregisterWindow']
    if ($null -ne $registerWindowProperty -and $registerWindowProperty.Value -is [scriptblock]) {
        $lifecycleParameters.Register = $registerWindowProperty.Value
    }
    if ($null -ne $unregisterWindowProperty -and $unregisterWindowProperty.Value -is [scriptblock]) {
        $lifecycleParameters.Unregister = $unregisterWindowProperty.Value
    }
    $lifecycle = Connect-SnipWindowLifecycle @lifecycleParameters
    $closedHandler = [EventHandler]{
        param($sender,$eventArgs)
        if ($widgetState.Closed) { return }
        $widgetState.Closed = $true
        $timer.Stop()
        $timer.Remove_Tick($timerTickHandler)
        $window.Remove_SourceInitialized($sourceInitializedHandler)
        $window.Remove_MouseEnter($mouseEnterHandler)
        $window.Remove_MouseLeave($mouseLeaveHandler)
        $buttons.SmartBtn.Remove_Click($smartClick)
        $buttons.FullBtn.Remove_Click($fullClick)
        $buttons.WindowBtn.Remove_Click($windowClick)
        $buttons.SettingsBtn.Remove_Click($settingsClick)
        Clear-SnipWidgetWindow -Window $window
        $window.Remove_Closed($widgetState.ClosedHandler)
        # The user closed the widget with its X: persist that and untick the
        # tray item, unless SnipIT itself is closing it (teardown, the setting
        # already off, or a test harness finishing).
        if (-not $widgetState.SuppressVisibilitySync -and -not (Test-SnipShuttingDown) -and
            [bool]$Context.Settings.WidgetVisible) {
            $setVisibleProperty = $Context.PSObject.Properties['SetWidgetVisible']
            try {
                if ($null -ne $setVisibleProperty -and $setVisibleProperty.Value -is [scriptblock]) {
                    & $setVisibleProperty.Value $false | Out-Null
                } else {
                    $Context.Settings.WidgetVisible = $false
                }
            } catch {
                Write-SnipDiag -Message 'Widget visibility could not be synced after close' -ErrorRecord $_
            }
        }
    }.GetNewClosure()
    $widgetState.ClosedHandler = $closedHandler
    $window.Add_Closed($closedHandler)

    $click = {
        param([Parameter(Mandatory)] [string]$Name)
        if (-not $buttons.Contains($Name)) { throw [ArgumentException]::new("Unknown widget control '$Name'.") }
        $eventArgs = [System.Windows.RoutedEventArgs]::new([System.Windows.Controls.Button]::ClickEvent)
        $buttons[$Name].RaiseEvent($eventArgs)
    }.GetNewClosure()
    $kit = [pscustomobject]@{
        Window = $window
        Lifecycle = $lifecycle
        Order = [string[]]@('Smart','Full','Window','Settings')
        Buttons = $buttons
        Click = $click
        Reveal = $reveal
        Conceal = $conceal
        TimerTick = $tickWidgetTimer
        State = $widgetState
    }

    $script:WidgetWindow = $window
    if ($TestAction) {
        $window.Left = -10000
        $window.Top = -10000
        $window.Show()
        $window.UpdateLayout()
        try { & $TestAction $kit | Out-Null }
        finally {
            $widgetState.SuppressVisibilitySync = $true
            if ($window.IsVisible) { $window.Close() }
            Clear-SnipWidgetWindow -Window $window
        }
        return $null
    }

    $window.Show()
    $timer.Start()
    $window
}

function Register-SnipHotkeyBinding {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [IntPtr]$Hwnd,
        [Parameter(Mandatory)] [object]$Binding,
        [Parameter(Mandatory)] [scriptblock]$Register
    )

    $activeBinding = $null
    $candidateError = $null
    try {
        $modifiers = [int]$Binding.Modifiers
        $virtualKey = [int]$Binding.VirtualKey
        if (-not (Test-SnipHotkeyDefinition -Modifiers $modifiers -VirtualKey $virtualKey)) {
            throw [ArgumentException]::new('The hotkey definition is not supported.')
        }
        $normalized = [pscustomobject][ordered]@{
            Modifiers = $modifiers
            VirtualKey = $virtualKey
        }
        if ([bool](& $Register $Hwnd 1 $modifiers $virtualKey)) {
            $activeBinding = $normalized
        } else {
            $candidateError = "RegisterHotKey rejected $(Format-SnipHotkey -Modifiers $modifiers -VirtualKey $virtualKey)."
        }
    } catch {
        $candidateError = $_.Exception.Message
    }

    [pscustomobject]@{
        Success = $null -ne $activeBinding
        ActiveBinding = $activeBinding
        CandidateError = $candidateError
        RollbackError = $null
    }
}

function Set-SnipHotkeyBinding {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object]$Context,
        [Parameter(Mandatory)] [object]$Candidate,
        [Parameter(Mandatory)] [scriptblock]$Register,
        [Parameter(Mandatory)] [scriptblock]$Unregister
    )

    $hwnd = [IntPtr]::Zero
    $hwndProperty = $Context.PSObject.Properties['Hwnd']
    if ($null -ne $hwndProperty -and $null -ne $hwndProperty.Value) {
        $hwnd = [IntPtr]$hwndProperty.Value
    }

    $previousBinding = $null
    if ($null -ne $Context.RegisteredHotkey) {
        $previousBinding = [pscustomobject][ordered]@{
            Modifiers = [int]$Context.RegisteredHotkey.Modifiers
            VirtualKey = [int]$Context.RegisteredHotkey.VirtualKey
        }
    }

    $candidateError = $null
    $rollbackError = $null
    try {
        $candidateBinding = [pscustomobject][ordered]@{
            Modifiers = [int]$Candidate.Modifiers
            VirtualKey = [int]$Candidate.VirtualKey
        }
        if (-not (Test-SnipHotkeyDefinition -Modifiers $candidateBinding.Modifiers `
            -VirtualKey $candidateBinding.VirtualKey)) {
            throw [ArgumentException]::new('The hotkey definition is not supported.')
        }
    } catch {
        return [pscustomobject]@{
            Success = $false
            ActiveBinding = $previousBinding
            CandidateError = $_.Exception.Message
            RollbackError = $null
        }
    }

    if ($null -ne $previousBinding) {
        try {
            if (-not [bool](& $Unregister $hwnd 1)) {
                throw [InvalidOperationException]::new('Could not unregister the active hotkey.')
            }
        } catch {
            return [pscustomobject]@{
                Success = $false
                ActiveBinding = $previousBinding
                CandidateError = $_.Exception.Message
                RollbackError = $null
            }
        }
    }

    $candidateResult = Register-SnipHotkeyBinding -Hwnd $hwnd -Binding $candidateBinding -Register $Register
    if (-not $candidateResult.Success) {
        $candidateError = $candidateResult.CandidateError
        $activeBinding = $null
        if ($null -ne $previousBinding) {
            $rollbackResult = Register-SnipHotkeyBinding -Hwnd $hwnd -Binding $previousBinding -Register $Register
            if ($rollbackResult.Success) {
                $activeBinding = $rollbackResult.ActiveBinding
                $Context.RegisteredHotkey = $activeBinding
            } else {
                $rollbackError = "Could not restore the previous hotkey: $($rollbackResult.CandidateError)"
                $Context.RegisteredHotkey = $null
            }
        } else {
            $Context.RegisteredHotkey = $null
        }

        $diagPath = $null
        $settingsPathProperty = $Context.PSObject.Properties['SettingsPath']
        if ($null -ne $settingsPathProperty -and
            -not [string]::IsNullOrWhiteSpace([string]$settingsPathProperty.Value)) {
            $diagPath = Join-Path (Split-Path $settingsPathProperty.Value -Parent) 'logs\snipit.log'
        }
        $message = "Hotkey replacement failed: $candidateError"
        if ($rollbackError) { $message += " Rollback failed: $rollbackError" }
        Write-SnipDiag -Message $message -Path $diagPath

        return [pscustomobject]@{
            Success = $false
            ActiveBinding = $activeBinding
            CandidateError = $candidateError
            RollbackError = $rollbackError
        }
    }

    $updatedSettings = [pscustomobject][ordered]@{
        Version = $Context.Settings.Version
        Hotkey = $candidateBinding
        SaveFolder = $Context.Settings.SaveFolder
        SaveFormat = $Context.Settings.SaveFormat
        LaunchAtSignIn = $Context.Settings.LaunchAtSignIn
        WidgetVisible = $Context.Settings.WidgetVisible
    }
    try {
        Save-SnipSettings -Settings $updatedSettings -Path $Context.SettingsPath
    } catch {
        $candidateError = "The new hotkey registered but its settings could not be saved: $($_.Exception.Message)"
        $activeBinding = $null
        $candidateRemoved = $false
        try {
            if (-not [bool](& $Unregister $hwnd 1)) {
                throw [InvalidOperationException]::new('Could not unregister the unsaved candidate hotkey.')
            }
            $candidateRemoved = $true
        } catch {
            $candidateText = Format-SnipHotkey -Modifiers $candidateBinding.Modifiers `
                -VirtualKey $candidateBinding.VirtualKey
            $rollbackError = "The unsaved shortcut $candidateText may remain active because native cleanup failed: $($_.Exception.Message)"
            $activeBinding = $candidateBinding
            $Context.RegisteredHotkey = $candidateBinding
        }
        if ($candidateRemoved) {
            try {
                if ($null -ne $previousBinding) {
                    $rollbackResult = Register-SnipHotkeyBinding -Hwnd $hwnd `
                        -Binding $previousBinding -Register $Register
                    if (-not $rollbackResult.Success) {
                        throw [InvalidOperationException]::new($rollbackResult.CandidateError)
                    }
                    $Context.RegisteredHotkey = $rollbackResult.ActiveBinding
                } else {
                    $Context.RegisteredHotkey = $null
                }
                $activeBinding = $Context.RegisteredHotkey
            } catch {
                $rollbackError = "Could not restore the previous hotkey: $($_.Exception.Message)"
                $Context.RegisteredHotkey = $null
                $activeBinding = $null
            }
        }
        $diagPath = Join-Path (Split-Path $Context.SettingsPath -Parent) 'logs\snipit.log'
        $message = "Hotkey persistence failed: $candidateError"
        if ($rollbackError) { $message += " Rollback failed: $rollbackError" }
        Write-SnipDiag -Message $message -Path $diagPath
        return [pscustomobject]@{
            Success = $false
            ActiveBinding = $activeBinding
            CandidateError = $candidateError
            RollbackError = $rollbackError
        }
    }

    $Context.Settings.Hotkey = $candidateBinding
    $Context.RegisteredHotkey = $candidateBinding
    [pscustomobject]@{
        Success = $true
        ActiveBinding = $candidateBinding
        CandidateError = $null
        RollbackError = $null
    }
}

# One factory for every Display submenu entry, so the items seeded when the menu
# is built and the items rebuilt on DropDownOpening are wired identically: same
# Name, same Tag shape, same click handler. Placeholder rows carry no handler.
function New-SnipDisplayMenuItem {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Model,
        [Parameter(Mandatory)] [scriptblock]$SubmitRequest
    )

    $item = [System.Windows.Forms.ToolStripMenuItem]::new([string]$Model.Text)
    $item.Name = [string]$Model.Name
    $item.Enabled = [bool]$Model.Enabled
    $item.Tag = [pscustomobject]@{
        MonitorId = [string]$Model.MonitorId
        SubmitRequest = $SubmitRequest
        ClickHandler = $null
        IsPlaceholder = [bool]$Model.IsPlaceholder
    }
    if (-not [bool]$Model.IsPlaceholder) {
        $displayClick = [EventHandler]{
            param($sender,$eventArgs)
            & $sender.Tag.SubmitRequest 'Display' ([timespan]::Zero) 'Tray' `
                ([string]$sender.Tag.MonitorId) | Out-Null
        }.GetNewClosure()
        $item.Tag.ClickHandler = $displayClick
        $item.Add_Click($displayClick)
    }
    $item
}

# A ProfessionalColorTable that answers every menu colour from the palette
# above. The C# lives in the Native code region (SnipTrayPaintingSource).
function New-SnipTrayColorTable {
    [CmdletBinding()]
    param($Palette = (Get-SnipTrayMenuPalette))

    $toColor = {
        param([string]$Hex)
        $channels = Get-SnipColorChannels -Color $Hex
        [System.Drawing.Color]::FromArgb(255, $channels.R, $channels.G, $channels.B)
    }
    New-Object SnipTrayColorTable (& $toColor $Palette.Surface), (& $toColor $Palette.Hover),
        (& $toColor $Palette.HoverBorder), (& $toColor $Palette.Edge),
        (& $toColor $Palette.Separator), (& $toColor $Palette.Check)
}

# The renderer that paints with the table above.
function New-SnipTrayRenderer {
    [CmdletBinding()]
    param($Palette = (Get-SnipTrayMenuPalette))

    $table = New-SnipTrayColorTable -Palette $Palette
    $toColor = {
        param([string]$Hex)
        $channels = Get-SnipColorChannels -Color $Hex
        [System.Drawing.Color]::FromArgb(255, $channels.R, $channels.G, $channels.B)
    }
    New-Object SnipTrayRenderer $table, (& $toColor $Palette.Icon), (& $toColor $Palette.Shortcut),
        (& $toColor (Get-SnipDarkroomPalette).Accent)
}

# The tray menu is WinForms, so it never inherits the WPF Fluent theme that
# Initialize-SnipWindowTheme applies to every window. It keeps the shell's own
# ToolStripProfessionalRenderer -- no owner drawing -- but hands it a colour
# table of the Darkroom tokens (Get-SnipTrayMenuPalette) in place of
# the stock dark one, whose Windows-blue hover and border do not belong to the
# app, and a renderer that rounds the hover row and draws the line icons. Rows
# are 28 px, the shortcut sits right-aligned in tertiary ink, the icons are the
# editor's 1.5 px line style drawn at the menu's own scale. High Contrast keeps
# the stock renderer and the system colours, and draws no icons.
function New-SnipTrayMenu {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Context
    )

    foreach ($requiredService in 'SubmitRequest','OpenSettings','OpenAbout','Exit') {
        $property = $Context.PSObject.Properties[$requiredService]
        if ($null -eq $property -or $property.Value -isnot [scriptblock]) {
            throw [ArgumentException]::new("Tray context is missing the $requiredService service.", 'Context')
        }
    }
    # The tray menu is the one surface WPF's Fluent theme cannot reach, so it
    # uses the system ToolStripProfessionalRenderer -- no owner drawing -- fed
    # the Darkroom colour table. Under High Contrast the stock table and the
    # system menu colours are left alone.
    $menu = [System.Windows.Forms.ContextMenuStrip]::new()
    $menu.Name = 'SnipTrayMenu'
    $highContrast = Test-SnipHighContrast
    $menu.ShowImageMargin = -not $highContrast
    $menu.ShowCheckMargin = $highContrast
    $menu.RenderMode = [System.Windows.Forms.ToolStripRenderMode]::Professional
    $renderer = if ($highContrast) {
        [System.Windows.Forms.ToolStripProfessionalRenderer]::new()
    } else {
        New-SnipTrayRenderer
    }
    $renderer.RoundedEdges = $false
    $menu.Renderer = $renderer
    # The menu's scale: the icons and the 28 px rows follow the system DPI.
    $menuScale = 1.0
    if (-not $highContrast) {
        try {
            $probe = [System.Drawing.Graphics]::FromHwnd([IntPtr]::Zero)
            try { $menuScale = [math]::Max(1.0, [double]$probe.DpiX / 96.0) } finally { $probe.Dispose() }
        } catch { $menuScale = 1.0 }
        $iconSize = [int][math]::Round(16 * $menuScale)
        $menu.ImageScalingSize = [System.Drawing.Size]::new($iconSize, $iconSize)
        $menu.Padding = [System.Windows.Forms.Padding]::new(
            [int][math]::Round(3 * $menuScale), [int][math]::Round(4 * $menuScale),
            [int][math]::Round(3 * $menuScale), [int][math]::Round(4 * $menuScale))
    }
    if (-not $highContrast) {
        $menu.BackColor = $renderer.ColorTable.ToolStripDropDownBackground
        $textChannels = Get-SnipColorChannels -Color (Get-SnipTrayMenuPalette).Text
        $menu.ForeColor = [System.Drawing.Color]::FromArgb(
            255, $textChannels.R, $textChannels.G, $textChannels.B)
    }

    $submitRequest = $Context.SubmitRequest
    $openSettings = $Context.OpenSettings
    $openAbout = $Context.OpenAbout
    $exitApplication = $Context.Exit
    $handlerList = [System.Collections.Generic.List[object]]::new()
    $items = [ordered]@{}
    $activeShortcutProperty = $Context.PSObject.Properties['ActiveShortcut']
    $activeShortcut = if ($null -ne $activeShortcutProperty -and
        -not [string]::IsNullOrWhiteSpace([string]$activeShortcutProperty.Value)) {
        [string]$activeShortcutProperty.Value
    } else { 'Unavailable' }

    # The shortcut is its own right-aligned column, not part of the label; the
    # accessible name still carries it.
    $items.Smart = [System.Windows.Forms.ToolStripMenuItem]::new('Smart capture')
    $items.Smart.Name = 'Smart'
    $items.Smart.AccessibleName = "Smart capture ($activeShortcut)"
    if ($activeShortcut -ne 'Unavailable') { $items.Smart.ShortcutKeyDisplayString = $activeShortcut }
    $smartClick = [EventHandler]{ param($sender,$eventArgs) & $submitRequest 'Smart' ([timespan]::Zero) | Out-Null }.GetNewClosure()
    $items.Smart.Add_Click($smartClick); $handlerList.Add($smartClick)
    [void]$menu.Items.Add($items.Smart)

    $items.Full = [System.Windows.Forms.ToolStripMenuItem]::new('Full desktop')
    $items.Full.Name = 'Full'
    $fullClick = [EventHandler]{ param($sender,$eventArgs) & $submitRequest 'Full' ([timespan]::Zero) | Out-Null }.GetNewClosure()
    $items.Full.Add_Click($fullClick); $handlerList.Add($fullClick)
    [void]$menu.Items.Add($items.Full)

    $items.Window = [System.Windows.Forms.ToolStripMenuItem]::new('Active window')
    $items.Window.Name = 'Window'
    $windowClick = [EventHandler]{ param($sender,$eventArgs) & $submitRequest 'Window' ([timespan]::Zero) | Out-Null }.GetNewClosure()
    $items.Window.Add_Click($windowClick); $handlerList.Add($windowClick)
    [void]$menu.Items.Add($items.Window)

    $items.Display = [System.Windows.Forms.ToolStripMenuItem]::new('Display')
    $items.Display.Name = 'Display'
    [void]$menu.Items.Add($items.Display)
    $topologyProviderProperty = $Context.PSObject.Properties['GetDisplayTopology']
    $displayTopologyProvider = if ($null -ne $topologyProviderProperty -and
        $topologyProviderProperty.Value -is [scriptblock]) {
        $topologyProviderProperty.Value
    } else {
        { Get-SnipDisplayTopology }
    }
    $displayChildHandlers = [System.Collections.Generic.List[object]]::new()
    $clearDisplayItems = {
        foreach ($child in @($items.Display.DropDownItems)) {
            $handler = $child.Tag
            if ($handler -is [pscustomobject] -and
                $null -ne $handler.PSObject.Properties['ClickHandler'] -and
                $handler.ClickHandler -is [EventHandler]) {
                $child.Remove_Click($handler.ClickHandler)
            }
            try { $child.Dispose() } catch {}
        }
        $items.Display.DropDownItems.Clear()
        $displayChildHandlers.Clear()
    }.GetNewClosure()
    $rebuildDisplayItems = {
        & $clearDisplayItems
        # Enumeration is hardware-facing, so a failing provider must degrade to
        # the placeholder rather than take the whole tray menu down with it.
        $descriptors = @()
        try {
            $topology = & $displayTopologyProvider
            if ($null -ne $topology) { $descriptors = @($topology.Descriptors) }
        } catch {
            $descriptors = @()
        }
        foreach ($model in @(Get-SnipDisplayMenuModel -Descriptors $descriptors)) {
            $displayItem = New-SnipDisplayMenuItem -Model $model -SubmitRequest $submitRequest
            if ($displayItem.Tag.ClickHandler -is [EventHandler]) {
                $displayChildHandlers.Add($displayItem.Tag.ClickHandler)
            }
            [void]$items.Display.DropDownItems.Add($displayItem)
        }
    }.GetNewClosure()
    # Seed the submenu with a disabled stand-in row. WinForms gates both the
    # submenu arrow and the whole open path on HasDropDownItems, so a Display
    # item with an empty DropDownItems collection never raises DropDownOpening
    # and can never open. The real rows need the monitor topology, whose EDID
    # name lookup is a WMI query of a few hundred milliseconds, so they are
    # only built when the submenu opens -- before it is shown, so the stand-in
    # is never seen -- and not every time the menu is constructed.
    [void]$items.Display.DropDownItems.Add((New-SnipDisplayMenuItem -SubmitRequest $submitRequest `
        -Model ([pscustomobject]@{ Name = 'Display_Pending'; Text = 'Finding displays'
            MonitorId = ''; Enabled = $false; IsPlaceholder = $true })))
    $displayOpeningHandler = [EventHandler]{
        param($sender,$eventArgs)
        & $rebuildDisplayItems
    }.GetNewClosure()
    # Rebuilt on every open, so hot-plugged or removed monitors show up.
    $items.Display.Add_DropDownOpening($displayOpeningHandler)

    $items.Separator1 = [System.Windows.Forms.ToolStripSeparator]::new()
    $items.Separator1.Name = 'Separator1'
    [void]$menu.Items.Add($items.Separator1)

    $items.Delay = [System.Windows.Forms.ToolStripMenuItem]::new('Delay capture')
    $items.Delay.Name = 'Delay'
    foreach ($delaySpec in @(
        [pscustomobject]@{ Text='Smart in 3 seconds'; Mode='Smart'; Seconds=3 },
        [pscustomobject]@{ Text='Smart in 5 seconds'; Mode='Smart'; Seconds=5 },
        [pscustomobject]@{ Text='Smart in 10 seconds'; Mode='Smart'; Seconds=10 },
        [pscustomobject]@{ Text='Full in 3 seconds'; Mode='Full'; Seconds=3 },
        [pscustomobject]@{ Text='Window in 3 seconds'; Mode='Window'; Seconds=3 })) {
        $delayItem = [System.Windows.Forms.ToolStripMenuItem]::new($delaySpec.Text)
        $delayItem.Tag = $delaySpec
        $delayClick = [EventHandler]{
            param($sender,$eventArgs)
            & $submitRequest $sender.Tag.Mode ([timespan]::FromSeconds([int]$sender.Tag.Seconds)) | Out-Null
        }.GetNewClosure()
        $delayItem.Add_Click($delayClick)
        $handlerList.Add($delayClick)
        [void]$items.Delay.DropDownItems.Add($delayItem)
    }
    [void]$menu.Items.Add($items.Delay)

    $items.Settings = [System.Windows.Forms.ToolStripMenuItem]::new('Settings')
    $items.Settings.Name = 'Settings'
    $settingsClick = [EventHandler]{ param($sender,$eventArgs) & $openSettings | Out-Null }.GetNewClosure()
    $items.Settings.Add_Click($settingsClick); $handlerList.Add($settingsClick)
    [void]$menu.Items.Add($items.Settings)

    $items.Widget = [System.Windows.Forms.ToolStripMenuItem]::new('Edge-reveal widget')
    $items.Widget.Name = 'Widget'
    $items.Widget.CheckOnClick = $true
    $items.Widget.Checked = [bool]$Context.Settings.WidgetVisible
    $toggleWidgetProperty = $Context.PSObject.Properties['SetWidgetVisible']
    $widgetClick = [EventHandler]{
        param($sender,$eventArgs)
        $visible = [bool]$sender.Checked
        if ($null -ne $toggleWidgetProperty -and $toggleWidgetProperty.Value -is [scriptblock]) {
            & $toggleWidgetProperty.Value $visible | Out-Null
        } else {
            $Context.Settings.WidgetVisible = $visible
        }
    }.GetNewClosure()
    $items.Widget.Add_Click($widgetClick); $handlerList.Add($widgetClick)
    [void]$menu.Items.Add($items.Widget)

    $items.OpenFolder = [System.Windows.Forms.ToolStripMenuItem]::new('Open snips folder')
    $items.OpenFolder.Name = 'OpenFolder'
    $openFolderProperty = $Context.PSObject.Properties['OpenFolder']
    $openFolderClick = [EventHandler]{
        param($sender,$eventArgs)
        if ($null -ne $openFolderProperty -and $openFolderProperty.Value -is [scriptblock]) {
            & $openFolderProperty.Value | Out-Null
        }
    }.GetNewClosure()
    $items.OpenFolder.Add_Click($openFolderClick); $handlerList.Add($openFolderClick)
    [void]$menu.Items.Add($items.OpenFolder)

    $items.Separator2 = [System.Windows.Forms.ToolStripSeparator]::new()
    $items.Separator2.Name = 'Separator2'
    [void]$menu.Items.Add($items.Separator2)

    $items.About = [System.Windows.Forms.ToolStripMenuItem]::new('About SnipIT')
    $items.About.Name = 'About'
    $aboutClick = [EventHandler]{ param($sender,$eventArgs) & $openAbout | Out-Null }.GetNewClosure()
    $items.About.Add_Click($aboutClick); $handlerList.Add($aboutClick)
    [void]$menu.Items.Add($items.About)

    $items.Uninstall = [System.Windows.Forms.ToolStripMenuItem]::new('Uninstall')
    $items.Uninstall.Name = 'Uninstall'
    $uninstallProperty = $Context.PSObject.Properties['Uninstall']
    $uninstallClick = [EventHandler]{
        param($sender,$eventArgs)
        if ($null -ne $uninstallProperty -and $uninstallProperty.Value -is [scriptblock]) {
            & $uninstallProperty.Value | Out-Null
        }
    }.GetNewClosure()
    $items.Uninstall.Add_Click($uninstallClick); $handlerList.Add($uninstallClick)
    [void]$menu.Items.Add($items.Uninstall)

    $items.Exit = [System.Windows.Forms.ToolStripMenuItem]::new('Exit')
    $items.Exit.Name = 'Exit'
    $exitClick = [EventHandler]{ param($sender,$eventArgs) & $exitApplication | Out-Null }.GetNewClosure()
    $items.Exit.Add_Click($exitClick); $handlerList.Add($exitClick)
    [void]$menu.Items.Add($items.Exit)

    # Line icons and 28 px rows. The bitmaps belong to the menu and are released
    # with it (the Disposed handler below).
    $iconBitmaps = [System.Collections.Generic.List[System.Drawing.Bitmap]]::new()
    if (-not $highContrast) {
        $iconInk = Get-SnipColorChannels -Color (Get-SnipTrayMenuPalette).Icon
        $iconColor = [System.Drawing.Color]::FromArgb(255, $iconInk.R, $iconInk.G, $iconInk.B)
        $iconNames = [ordered]@{
            Smart = 'smart'; Full = 'full'; Window = 'window'; Display = 'display'
            Delay = 'delay'; Settings = 'settings'; Widget = 'widget'
            OpenFolder = 'folder'; About = 'about'; Uninstall = 'uninstall'; Exit = 'exit'
        }
        $rowPad = [int][math]::Round(4 * $menuScale)
        foreach ($entry in $iconNames.GetEnumerator()) {
            $row = $items[$entry.Key]
            $bitmap = [SnipTrayIcons]::Draw($entry.Value, $menu.ImageScalingSize.Width, $iconColor)
            if ($null -ne $bitmap) {
                $iconBitmaps.Add($bitmap)
                $row.Image = $bitmap
                $row.ImageScaling = [System.Windows.Forms.ToolStripItemImageScaling]::None
            }
            $row.Padding = [System.Windows.Forms.Padding]::new(4, $rowPad, 4, $rowPad)
        }
    }

    $registerWindowProperty = $Context.PSObject.Properties['RegisterWindow']
    $unregisterWindowProperty = $Context.PSObject.Properties['UnregisterWindow']
    $registerMenuWindow = if ($null -ne $registerWindowProperty -and
        $registerWindowProperty.Value -is [scriptblock]) { $registerWindowProperty.Value } else { $null }
    $unregisterMenuWindow = if ($null -ne $unregisterWindowProperty -and
        $unregisterWindowProperty.Value -is [scriptblock]) { $unregisterWindowProperty.Value } else { $null }
    $dropDownLifecycles = [System.Collections.Generic.List[object]]::new()
    $connectDropDownLifecycle = {
        param([Parameter(Mandatory)] [System.Windows.Forms.ToolStripDropDown]$DropDown)

        $windowState = [pscustomobject]@{
            DropDown = $DropDown
            Handle = [IntPtr]::Zero
            Registered = $false
            OpenedHandler = $null
            ClosedHandler = $null
            DisposedHandler = $null
            RegisterWindow = $registerMenuWindow
            UnregisterWindow = $unregisterMenuWindow
        }
        $disconnect = {
            if (-not $windowState.Registered) { return }
            try {
                if ($null -ne $windowState.UnregisterWindow -and
                    $windowState.Handle -ne [IntPtr]::Zero) {
                    & $windowState.UnregisterWindow $windowState.Handle
                }
            } finally {
                $windowState.Handle = [IntPtr]::Zero
                $windowState.Registered = $false
            }
        }.GetNewClosure()
        $opened = [EventHandler]{
            param($sender,$eventArgs)
            if ($windowState.Registered -or $null -eq $windowState.RegisterWindow) { return }
            $handle = $DropDown.Handle
            if ($handle -eq [IntPtr]::Zero) { return }
            & $windowState.RegisterWindow $handle
            $windowState.Handle = $handle
            $windowState.Registered = $true
        }.GetNewClosure()
        $closed = [System.Windows.Forms.ToolStripDropDownClosedEventHandler]{
            param($sender,$eventArgs)
            & $disconnect
        }.GetNewClosure()
        $disposed = [EventHandler]{
            param($sender,$eventArgs)
            try { & $disconnect }
            finally {
                $DropDown.Remove_Opened($windowState.OpenedHandler)
                $DropDown.Remove_Closed($windowState.ClosedHandler)
                $DropDown.Remove_Disposed($windowState.DisposedHandler)
            }
        }.GetNewClosure()
        $windowState.OpenedHandler = $opened
        $windowState.ClosedHandler = $closed
        $windowState.DisposedHandler = $disposed
        $DropDown.Add_Opened($opened)
        $DropDown.Add_Closed($closed)
        $DropDown.Add_Disposed($disposed)
        $dropDownLifecycles.Add($windowState)
        $windowState
    }.GetNewClosure()

    $pendingDropDowns = [System.Collections.Generic.Queue[System.Windows.Forms.ToolStripDropDown]]::new()
    # Display is seeded, so the child walk finds it like any other submenu; the
    # explicit enqueue stays as the guarantee that its drop-down is styled and
    # lifecycle-tracked, and the visited set keeps that from double-registering.
    $visitedDropDowns = [System.Collections.Generic.HashSet[object]]::new()
    $pendingDropDowns.Enqueue($menu)
    $pendingDropDowns.Enqueue($items.Display.DropDown)
    while ($pendingDropDowns.Count -gt 0) {
        $dropDown = $pendingDropDowns.Dequeue()
        if (-not $visitedDropDowns.Add($dropDown)) { continue }
        # One renderer instance for the whole tree so nested drop-downs cannot
        # fall back to a different stock look than the root.
        $dropDown.Renderer = $renderer
        $dropDown.BackColor = $menu.BackColor
        $dropDown.ForeColor = $menu.ForeColor
        $dropDown.Font = $menu.Font
        $dropDown.Margin = $menu.Margin
        $dropDown.Padding = $menu.Padding
        if ($dropDown -is [System.Windows.Forms.ToolStripDropDownMenu]) {
            $dropDown.ShowImageMargin = $menu.ShowImageMargin
            $dropDown.ShowCheckMargin = $menu.ShowCheckMargin
        }
        & $connectDropDownLifecycle $dropDown | Out-Null
        foreach ($item in $dropDown.Items) {
            if ($item -is [System.Windows.Forms.ToolStripDropDownItem] -and
                $item.HasDropDownItems) {
                $pendingDropDowns.Enqueue($item.DropDown)
            }
        }
    }
    $rootWindowState = $dropDownLifecycles[0]

    $state = [pscustomobject]@{
        OwnerDrawn = $false
        PrimaryOrder = [string[]]@('Smart','Full','Window','Display','Settings','About','Exit')
        Order = [string[]]@(
            'Smart','Full','Window','Display','Separator1','Delay','Settings','Widget',
            'OpenFolder','Separator2','About','Uninstall','Exit')
        Items = $items
        Handlers = $handlerList
        Renderer = $renderer
        WindowState = $rootWindowState
        OpenedHandler = $rootWindowState.OpenedHandler
        ClosedHandler = $rootWindowState.ClosedHandler
        DropDownLifecycles = $dropDownLifecycles
        DisplayOpeningHandler = $displayOpeningHandler
        DisplayChildHandlers = $displayChildHandlers
        ClearDisplayItems = $clearDisplayItems
        DisposeHandler = $null
    }
    $menu.Tag = $state
    $disposeHandler = [EventHandler]{
        param($sender,$eventArgs)
        $items.Display.Remove_DropDownOpening($state.DisplayOpeningHandler)
        & $state.ClearDisplayItems
        $menu.Remove_Disposed($state.DisposeHandler)
        foreach ($bitmap in $iconBitmaps) { try { $bitmap.Dispose() } catch {} }
        $iconBitmaps.Clear()
    }.GetNewClosure()
    $state.DisposeHandler = $disposeHandler
    $menu.Add_Disposed($disposeHandler)
    $menu
}

$hotkeyForm = $null

$tray = $null

$utilityState = $null

$trayDoubleClickHandler = $null

$trayMouseDownHandler = $null

$hkWin = $null

$registeredHotkey = $null

$applicationExitHandler = $null

$processExitHandler = $null

$script:SnipEmergencyTeardownDone = $false

try {
$bootstrapReady = & $script:SnipBootstrapInitializer -Phase Bootstrap

if (-not $bootstrapReady) { return }

& $script:SnipNativeInitializer

$null = & $script:SnipBootstrapInitializer -Phase Settings

$script:SnipBootstrapInitializer = $null

$script:SnipNativeInitializer = $null

if ($env:SNIPIT_TEST_MODE) { return }

# Before the first Form, NotifyIcon or ContextMenuStrip: WinForms latches its
# palette on first use, so the tray menu only picks up the dark colour mode if
# the opt-in happens here rather than anywhere later.
[void](Enable-SnipWinFormsColorMode)

# Remembers the last non-SnipIT foreground window so the widget and tray
# "Active window" entries have something to capture once they take focus.
try { [void][SnipForegroundTracker]::Start() }
catch { Write-SnipDiag -Message 'Foreground tracker failed to start' -ErrorRecord $_ }

# One crash reporter for the whole session, registered on this UI thread.
try { [void](Register-SnipDispatcherCrashHandler) }
catch { Write-SnipDiag -Message 'Dispatcher crash handler failed to register' -ErrorRecord $_ }

$hotkeyForm = New-Object System.Windows.Forms.Form

$hotkeyForm.FormBorderStyle = 'FixedToolWindow'

$hotkeyForm.ShowInTaskbar = $false

$hotkeyForm.Opacity = 0

$hotkeyForm.Size = New-Object System.Drawing.Size 1, 1

$hotkeyForm.StartPosition = 'Manual'

$hotkeyForm.Location = New-Object System.Drawing.Point -2000, -2000

$HOTKEY_SMART = 1

$hotkeyForm.CreateControl()

$null = $hotkeyForm.Handle

Register-SelfWindowHandle -Hwnd $hotkeyForm.Handle

if ($script:ConsoleHwnd) { Register-SelfWindowHandle -Hwnd $script:ConsoleHwnd }

$postToHost = {
    param($work)
    if ($null -eq $hotkeyForm -or $hotkeyForm.IsDisposed -or
        -not $hotkeyForm.IsHandleCreated) { return $false }
    $postedAction = [Action]{ & $work }.GetNewClosure()
    [void]$hotkeyForm.BeginInvoke($postedAction)
    return $true
}.GetNewClosure()

$script:CaptureCoordinator = New-SnipCaptureCoordinator `
    -Post $postToHost `
    -Services (New-SnipRuntimeCaptureServices) `
    -Settings $script:Settings

$hkWin = New-Object HotkeyWindow $hotkeyForm

$hkWin.Callback = [Action[int]]{
    param([int]$id)
    try {
        if ($id -eq $HOTKEY_SMART) {
            Request-SnipCapture -Coordinator $script:CaptureCoordinator `
                -Mode Smart -Source Hotkey | Out-Null
        }
    } catch {
        Write-SnipDiag -Message 'Hotkey capture failed' -ErrorRecord $_
        try {
            $script:tray.BalloonTipTitle = 'SnipIT error'
            $script:tray.BalloonTipText  = $_.Exception.Message
            $script:tray.ShowBalloonTip(3000)
        } catch {}
    }
}

$registerNativeHotkey = {
    param($hwnd, $id, $modifiers, $virtualKey)
    [Native]::RegisterHotKey($hwnd, $id, $modifiers, $virtualKey)
}

$initialHotkeyResult = Register-SnipHotkeyBinding -Hwnd $hotkeyForm.Handle `
    -Binding $script:Settings.Hotkey -Register $registerNativeHotkey

$registeredHotkey = $initialHotkeyResult.ActiveBinding

$script:CaptureCoordinator.RegisteredHotkey = $registeredHotkey

$configuredHotkeyText = Format-SnipHotkey -Modifiers $script:Settings.Hotkey.Modifiers `
    -VirtualKey $script:Settings.Hotkey.VirtualKey

$hotkeyText = if ($registeredHotkey) {
    Format-SnipHotkey -Modifiers $registeredHotkey.Modifiers -VirtualKey $registeredHotkey.VirtualKey
} else {
    'Unavailable'
}

$script:tray = New-Object System.Windows.Forms.NotifyIcon

$tray = $script:tray

$tray.Visible = $true

$tray.Text = if ($registeredHotkey) { "SnipIT - $hotkeyText to snip" } else { 'SnipIT - use tray to capture' }

try {
    # Ask for the shell's small-icon metric so the multi-entry .ico resolves to
    # the 16/24 px entry instead of squashing the 256 px master.
    $tray.Icon = New-Object System.Drawing.Icon (
        (Get-SnipITIconPath), [System.Windows.Forms.SystemInformation]::SmallIconSize)
} catch { $tray.Icon = [System.Drawing.SystemIcons]::Application }

$utilityState = [pscustomobject]@{
    Coordinator = $script:CaptureCoordinator
    Tray = $tray
    Menu = $null
    Context = $null
}

$installPathsForUtilities = $script:InstallPaths

$unregisterNativeHotkey = {
    param($hwnd, $id)
    [Native]::UnregisterHotKey($hwnd, $id)
}

$submitUtilityRequest = {
    param(
        [string]$Mode,
        [timespan]$Delay = [timespan]::Zero,
        [string]$Source = 'Tray',
        [string]$MonitorId
    )
    Request-SnipCapture -Coordinator $utilityState.Coordinator `
        -Mode $Mode -Delay $Delay -Source $Source -MonitorId $MonitorId | Out-Null
}.GetNewClosure()

$getDisplayTopology = {
    Get-SnipDisplayTopology
}.GetNewClosure()

$getPointerPhysicalPosition = {
    $position = [System.Windows.Forms.Control]::MousePosition
    [pscustomobject]@{ X=[int]$position.X; Y=[int]$position.Y }
}.GetNewClosure()

$publishAuxiliarySurface = {
    param($surface)
    Set-SnipAuxiliarySurface -Coordinator $utilityState.Coordinator -Surface $surface
}.GetNewClosure()

$completeAuxiliarySurface = {
    param([string]$Result, $surface)
    Complete-SnipAuxiliarySurface -Coordinator $utilityState.Coordinator `
        -Surface $surface -Result $Result | Out-Null
}.GetNewClosure()

$openSettings = {
    if ($utilityState.Coordinator.Phase -ne 'Idle') {
        $utilityState.Tray.BalloonTipTitle = 'SnipIT is busy'
        $utilityState.Tray.BalloonTipText = 'Finish or cancel the current capture before opening Settings.'
        $utilityState.Tray.ShowBalloonTip(2500)
        return
    }
    try { Show-SettingsWindow -Context $utilityState.Context | Out-Null }
    catch {
        Write-SnipDiag -Message 'Settings window failed' -ErrorRecord $_
        $utilityState.Tray.BalloonTipTitle = 'SnipIT Settings error'
        $utilityState.Tray.BalloonTipText = $_.Exception.Message
        $utilityState.Tray.ShowBalloonTip(3000)
    }
}.GetNewClosure()

$openAbout = {
    if ($utilityState.Coordinator.Phase -ne 'Idle') {
        $utilityState.Tray.BalloonTipTitle = 'SnipIT is busy'
        $utilityState.Tray.BalloonTipText = 'Finish or cancel the current capture before opening About.'
        $utilityState.Tray.ShowBalloonTip(2500)
        return
    }
    try { Show-AboutWindow -Context $utilityState.Context | Out-Null }
    catch {
        Write-SnipDiag -Message 'About window failed' -ErrorRecord $_
        $utilityState.Tray.BalloonTipTitle = 'SnipIT About error'
        $utilityState.Tray.BalloonTipText = $_.Exception.Message
        $utilityState.Tray.ShowBalloonTip(3000)
    }
}.GetNewClosure()

$syncStartup = {
    param($settings)
    Sync-SnipStartupShortcut -Settings $settings -Paths $installPathsForUtilities
}.GetNewClosure()

$setWidgetVisible = {
    param([bool]$Visible)
    $previous = [bool]$utilityState.Context.Settings.WidgetVisible
    if ($previous -ne $Visible) {
        $utilityState.Context.Settings.WidgetVisible = $Visible
        try {
            Save-SnipSettings -Settings $utilityState.Context.Settings `
                -Path $utilityState.Context.SettingsPath
        } catch {
            $utilityState.Context.Settings.WidgetVisible = $previous
            $Visible = $previous
            Write-SnipDiag -Message 'Widget visibility could not be saved' -ErrorRecord $_
            $utilityState.Tray.BalloonTipTitle = 'SnipIT Settings error'
            $utilityState.Tray.BalloonTipText = 'Widget visibility could not be saved.'
            $utilityState.Tray.ShowBalloonTip(3000)
        }
    }
    if ($utilityState.Menu -and $utilityState.Menu.Tag -and
        $utilityState.Menu.Tag.Items['Widget']) {
        $utilityState.Menu.Tag.Items['Widget'].Checked = $Visible
    }
    Show-FloatingWidget -Context $utilityState.Context | Out-Null
}.GetNewClosure()

$openFolder = {
    $folderTray = $utilityState.Tray
    $reportFolderFailure = {
        param($message,$errorRecord)
        Write-SnipDiag -Message $message -ErrorRecord $errorRecord
        try {
            $folderTray.BalloonTipTitle = 'SnipIT'
            $folderTray.BalloonTipText = [string]$message
            $folderTray.ShowBalloonTip(3000)
        } catch {}
    }.GetNewClosure()
    try {
        Open-SnipSaveFolder -Settings $utilityState.Context.Settings `
            -ReportFailure $reportFolderFailure | Out-Null
    } catch {
        Write-SnipDiag -Message 'Open snips folder failed' -ErrorRecord $_
    }
}.GetNewClosure()

$exitApplication = {
    Set-SnipShuttingDown
    Stop-SnipCaptureCoordinator -Coordinator $utilityState.Coordinator
    $utilityState.Tray.Visible = $false
    [System.Windows.Forms.Application]::Exit()
}.GetNewClosure()

$uninstallApplication = {
    $response = [System.Windows.Forms.MessageBox]::Show(
        'Remove SnipIT shortcuts and AppData folder?',
        'Uninstall SnipIT', 'YesNo', 'Warning')
    if ($response -eq 'Yes') {
        Set-SnipShuttingDown
        Stop-SnipCaptureCoordinator -Coordinator $utilityState.Coordinator
        Uninstall-SnipIT
        $utilityState.Tray.Visible = $false
        [System.Windows.Forms.Application]::Exit()
    }
}.GetNewClosure()

$hotkeyChanged = {
    param($result)
    $active = $result.ActiveBinding
    $utilityState.Coordinator.RegisteredHotkey = $active
    $utilityState.Context.RegisteredHotkey = $active
    $text = if ($null -eq $active) {
        'Unavailable'
    } else {
        Format-SnipHotkey -Modifiers ([int]$active.Modifiers) -VirtualKey ([int]$active.VirtualKey)
    }
    $utilityState.Context.ActiveShortcut = $text
    $utilityState.Tray.Text = if ($null -eq $active) { 'SnipIT - use tray to capture' } else { "SnipIT - $text to snip" }
    if ($utilityState.Menu -and $utilityState.Menu.Tag -and
        $utilityState.Menu.Tag.Items['Smart']) {
        $utilityState.Menu.Tag.Items['Smart'].Text = "Smart capture ($text)"
    }
}.GetNewClosure()

$script:UtilityContext = [pscustomobject][ordered]@{
    AppVersion = $script:SnipITAppVersion
    Repository = 'https://github.com/RandomCodeSpace/snipIT'
    License = 'MIT License'
    Settings = $script:Settings
    SettingsPath = $script:SettingsPath
    RegisteredHotkey = $registeredHotkey
    ActiveShortcut = $hotkeyText
    Hwnd = $hotkeyForm.Handle
    RegisterHotkey = $registerNativeHotkey
    UnregisterHotkey = $unregisterNativeHotkey
    SubmitRequest = $submitUtilityRequest
    GetDisplayTopology = $getDisplayTopology
    GetPointerPhysicalPosition = $getPointerPhysicalPosition
    OpenSettings = $openSettings
    OpenAbout = $openAbout
    OpenFolder = $openFolder
    Exit = $exitApplication
    Uninstall = $uninstallApplication
    SyncStartup = $syncStartup
    SetWidgetVisible = $setWidgetVisible
    OnHotkeyChanged = $hotkeyChanged
    OnSurfaceReady = $publishAuxiliarySurface
    OnSurfaceClosed = $completeAuxiliarySurface
    RegisterWindow = { param($hwnd) Register-SelfWindowHandle -Hwnd $hwnd }
    UnregisterWindow = { param($hwnd) Unregister-SelfWindowHandle -Hwnd $hwnd }
}

$utilityState.Context = $script:UtilityContext

# The tray menu is built once the message loop runs rather than before it, so
# the icon and the hotkey are live a few hundred milliseconds sooner. Posted
# here, the build is the first thing the loop does, ahead of any click on the
# icon. A right-click that somehow comes first builds it on the spot: the
# button-down arrives before the button-up that opens the menu.
$ensureTrayMenu = {
    if ($null -ne $utilityState.Menu) { return }
    try {
        $utilityState.Menu = New-SnipTrayMenu -Context $utilityState.Context
        $utilityState.Tray.ContextMenuStrip = $utilityState.Menu
    } catch {
        Write-SnipDiag -Message 'Tray menu could not be built' -ErrorRecord $_
    }
}.GetNewClosure()

$trayMouseDownHandler = [System.Windows.Forms.MouseEventHandler]{
    param($sender,$eventArgs)
    if ($eventArgs.Button -eq [System.Windows.Forms.MouseButtons]::Right) { & $ensureTrayMenu }
}.GetNewClosure()

$tray.Add_MouseDown($trayMouseDownHandler)

[void]$hotkeyForm.BeginInvoke([Action]{ & $ensureTrayMenu }.GetNewClosure())

$trayDoubleClickHandler = [EventHandler]{
    param($sender,$eventArgs)
    & $utilityState.Context.SubmitRequest 'Smart' ([timespan]::Zero) 'Tray' | Out-Null
}.GetNewClosure()

$tray.Add_DoubleClick($trayDoubleClickHandler)

if ($script:Settings.WidgetVisible) {
    Show-FloatingWidget -Context $script:UtilityContext | Out-Null
}

if (-not $initialHotkeyResult.Success) {
    Write-SnipDiag -Message "Hotkey registration failed: $($initialHotkeyResult.CandidateError)"
    $tray.BalloonTipTitle = 'SnipIT — hotkey conflict'
    $tray.BalloonTipText  = "Could not register $configuredHotkeyText. Choose another shortcut in Settings; capture remains available from the tray."
    $tray.ShowBalloonTip(5000)
    $conflictSettingsAction = [Action]{
        & $utilityState.Context.OpenSettings | Out-Null
    }.GetNewClosure()
    [void]$hotkeyForm.BeginInvoke($conflictSettingsAction)
} elseif ($script:SnipFreshInstall) {
    $tray.BalloonTipTitle = 'SnipIT installed'
    $tray.BalloonTipText  = "Press $hotkeyText to capture. Right-click the tray icon for options."
    $tray.ShowBalloonTip(4000)
}

# Last-resort teardown. The normal path is the `finally` at the bottom of this
# try, but an unexpected message-loop exit (or a process shutdown that skips
# it) would otherwise leave the NotifyIcon registered with the shell — a ghost
# tray icon that only disappears when the user hovers it — and the global
# hotkey still owned by a dead window. Both handlers funnel through one
# idempotent block so running twice is harmless.
$snipEmergencyTeardown = {
    if ($script:SnipEmergencyTeardownDone) { return }
    $script:SnipEmergencyTeardownDone = $true
    try {
        if ($script:tray) {
            $script:tray.Visible = $false
            $script:tray.Dispose()
        }
    } catch {}
    try {
        if ($hotkeyForm -and -not $hotkeyForm.IsDisposed) {
            [Native]::UnregisterHotKey($hotkeyForm.Handle, $HOTKEY_SMART) | Out-Null
        }
    } catch {}
}.GetNewClosure()

$applicationExitHandler = [EventHandler]{
    param($sender, $eventArgs)
    & $snipEmergencyTeardown
}.GetNewClosure()

$processExitHandler = [EventHandler]{
    param($sender, $eventArgs)
    & $snipEmergencyTeardown
}.GetNewClosure()

[System.Windows.Forms.Application]::add_ApplicationExit($applicationExitHandler)
[AppDomain]::CurrentDomain.add_ProcessExit($processExitHandler)

try { Start-SnipIdleWarmup }
catch { Write-SnipDiag -Message 'Idle warm-up could not start' -ErrorRecord $_ }

[System.Windows.Forms.Application]::Run()
}
catch {
    # Surface the actual inner exception (PS wraps the .NET one in a
    # MethodInvocationException whose Message is unhelpfully generic).
    $msg = $_.Exception.Message
    if ($_.Exception.InnerException) {
        $inner = $_.Exception.InnerException
        $msg = "$($inner.GetType().FullName): $($inner.Message)`n`n$($inner.StackTrace)"
    }
    Write-SnipDiag -Message 'Unhandled SnipIT failure' -ErrorRecord $_
    if ($env:SNIPIT_TEST_MODE) { throw }
    try {
        [System.Windows.Forms.MessageBox]::Show($msg, 'SnipIT runtime error', 'OK', 'Error') | Out-Null
    } catch {
        [Console]::Error.WriteLine($msg)
    }
}
finally {
    if ($applicationExitHandler) {
        try { [System.Windows.Forms.Application]::remove_ApplicationExit($applicationExitHandler) } catch {}
    }
    if ($processExitHandler) {
        try { [AppDomain]::CurrentDomain.remove_ProcessExit($processExitHandler) } catch {}
    }
    if ($script:CaptureCoordinator) {
        try { Stop-SnipCaptureCoordinator -Coordinator $script:CaptureCoordinator }
        catch { Write-SnipDiag -Message 'Capture coordinator cleanup failed' -ErrorRecord $_ }
    }
    $activeHotkeyAtShutdown = if ($script:UtilityContext) {
        $script:UtilityContext.RegisteredHotkey
    } else {
        $registeredHotkey
    }
    if ($activeHotkeyAtShutdown -and $hotkeyForm) {
        try { [Native]::UnregisterHotKey($hotkeyForm.Handle, 1) | Out-Null }
        catch { Write-SnipDiag -Message 'Hotkey cleanup failed' -ErrorRecord $_ }
    }
    # Closing the widget during teardown must not be mistaken for the user
    # turning it off with its X button. Test mode leaves through this finally
    # straight after bootstrap while the dot-sourcing harness keeps going.
    if (-not $env:SNIPIT_TEST_MODE) { Set-SnipShuttingDown }
    if ($script:WidgetWindow -and $script:WidgetWindow.IsVisible) {
        try { $script:WidgetWindow.Close() } catch {}
    }
    if ('SnipForegroundTracker' -as [type]) {
        try { [SnipForegroundTracker]::Stop() } catch {}
    }
    if ($tray -and $trayDoubleClickHandler) {
        try { $tray.Remove_DoubleClick($trayDoubleClickHandler) } catch {}
    }
    if ($tray -and $trayMouseDownHandler) {
        try { $tray.Remove_MouseDown($trayMouseDownHandler) } catch {}
    }
    if ($utilityState -and $utilityState.Menu) { try { $utilityState.Menu.Dispose() } catch {} }
    if ($tray)        { try { $tray.Dispose() }        catch {} }
    if ($hotkeyForm)  { try { $hotkeyForm.Dispose() }  catch {} }
    if ($script:SingleInstanceMutex) {
        try { $script:SingleInstanceMutex.ReleaseMutex() } catch {}
        try { $script:SingleInstanceMutex.Dispose() }      catch {}
    }
    $script:SnipBootstrapInitializer = $null
    $script:SnipNativeInitializer = $null
}
