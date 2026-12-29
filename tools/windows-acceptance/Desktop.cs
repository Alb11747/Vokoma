using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Imaging;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Automation;

namespace Acceptance;

static class Win32 {
    [StructLayout(LayoutKind.Sequential)]
    public struct RECT { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential)]
    public struct POINT { public int X, Y; }
    [StructLayout(LayoutKind.Sequential)]
    public struct WINDOWPLACEMENT {
        public int Length, Flags, ShowCmd;
        public POINT Min, Max;
        public RECT Normal;
    }
    [StructLayout(LayoutKind.Sequential)]
    public struct MONITORINFO { public int Size; public RECT Monitor, Work; public uint Flags; }

    public const int GWL_STYLE = -16, GWL_EXSTYLE = -20;
    public const long WS_CAPTION = 0x00C00000, WS_EX_TOPMOST = 0x8, WS_EX_TRANSPARENT = 0x20, WS_EX_LAYERED = 0x80000;
    public const int SW_RESTORE = 9, SW_MAXIMIZE = 3;
    public const byte VK_LCONTROL = 0xA2, VK_LMENU = 0xA4, VK_SHIFT = 0x10, VK_ESCAPE = 0x1B, VK_RETURN = 0x0D;

    [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr context);
    [DllImport("user32.dll", SetLastError = true)] public static extern IntPtr OpenInputDesktop(uint flags, bool inherit, uint access);
    [DllImport("user32.dll")] public static extern bool CloseDesktop(IntPtr desktop);
    [DllImport("user32.dll")] public static extern int GetSystemMetrics(int index);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] public static extern bool GetCursorPos(out POINT point);
    [DllImport("user32.dll")] public static extern void mouse_event(uint flags, int x, int y, uint data, UIntPtr extra);
    [DllImport("user32.dll")] public static extern void keybd_event(byte key, byte scan, uint flags, UIntPtr extra);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern short VkKeyScanW(char character);
    [DllImport("user32.dll")] public static extern uint MapVirtualKeyW(uint code, uint type);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr window, out RECT rect);
    [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr window, out RECT rect);
    [DllImport("user32.dll")] public static extern bool ClientToScreen(IntPtr window, ref POINT point);
    [DllImport("user32.dll")] public static extern bool MoveWindow(IntPtr window, int x, int y, int width, int height, bool repaint);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr window, int command);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr window);
    [DllImport("user32.dll")] public static extern bool IsZoomed(IntPtr window);
    [DllImport("user32.dll")] public static extern bool GetWindowPlacement(IntPtr window, ref WINDOWPLACEMENT placement);
    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW")] public static extern IntPtr GetWindowLongPtr(IntPtr window, int index);
    [DllImport("user32.dll")] public static extern bool GetLayeredWindowAttributes(IntPtr window, out uint key, out byte alpha, out uint flags);
    [DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr window);
    [DllImport("user32.dll")] public static extern IntPtr WindowFromPoint(POINT point);
    [DllImport("user32.dll")] public static extern IntPtr GetAncestor(IntPtr window, uint flags);
    [DllImport("user32.dll")] public static extern IntPtr GetWindow(IntPtr window, uint command);
    [DllImport("user32.dll")] public static extern IntPtr MonitorFromWindow(IntPtr window, uint flags);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern bool GetMonitorInfoW(IntPtr monitor, ref MONITORINFO info);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassNameW(IntPtr window, StringBuilder name, int size);
    public delegate bool EnumWindowsProc(IntPtr window, IntPtr parameter);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc callback, IntPtr parameter);

    public static Rectangle Rect(IntPtr window) {
        if (!GetWindowRect(window, out var r)) throw new InvalidOperationException("The window is gone");
        return Rectangle.FromLTRB(r.Left, r.Top, r.Right, r.Bottom);
    }

    public static Rectangle Client(IntPtr window) {
        var origin = new POINT();
        if (!GetClientRect(window, out var r) || !ClientToScreen(window, ref origin)) {
            throw new InvalidOperationException("The window is gone");
        }
        return new Rectangle(origin.X, origin.Y, r.Right, r.Bottom);
    }

    public static long Style(IntPtr window) => GetWindowLongPtr(window, GWL_STYLE).ToInt64();
    public static long ExStyle(IntPtr window) => GetWindowLongPtr(window, GWL_EXSTYLE).ToInt64();
    public static double Scale(IntPtr window) => GetDpiForWindow(window) / 96.0;

    public static Rectangle WorkArea(IntPtr window) {
        var info = new MONITORINFO { Size = Marshal.SizeOf<MONITORINFO>() };
        if (!GetMonitorInfoW(MonitorFromWindow(window, 2), ref info)) throw new InvalidOperationException("No monitor");
        return Rectangle.FromLTRB(info.Work.Left, info.Work.Top, info.Work.Right, info.Work.Bottom);
    }

    public static WINDOWPLACEMENT Placement(IntPtr window) {
        var placement = new WINDOWPLACEMENT { Length = Marshal.SizeOf<WINDOWPLACEMENT>() };
        if (!GetWindowPlacement(window, ref placement)) throw new InvalidOperationException("The window is gone");
        return placement;
    }

    /// The visible window of a class that belongs to [owner].
    public static IntPtr Owned(IntPtr owner, string className) {
        var found = IntPtr.Zero;
        EnumWindows((window, _) => {
            var name = new StringBuilder(64);
            GetClassNameW(window, name, name.Capacity);
            if (name.ToString() == className && GetWindow(window, 4) == owner && IsWindowVisible(window)) found = window;
            return found == IntPtr.Zero;
        }, IntPtr.Zero);
        return found;
    }
}

/// <summary>Real mouse and keyboard input.</summary>
static class Input {
    public static void Move(Point to) {
        // From the side, because the app ignores a mouse that has not moved.
        Win32.SetCursorPos(to.X - 5, to.Y);
        Thread.Sleep(30);
        Win32.SetCursorPos(to.X, to.Y);
        Thread.Sleep(30);
    }

    public static void Press() => Win32.mouse_event(0x2, 0, 0, 0, UIntPtr.Zero);
    public static void Release() => Win32.mouse_event(0x4, 0, 0, 0, UIntPtr.Zero);

    public static void Click(Point at) {
        Move(at);
        Press();
        Thread.Sleep(40);
        Release();
    }

    public static void Drag(Point from, Size by) {
        Move(from);
        Press();
        for (var step = 1; step <= 10; step++) {
            Thread.Sleep(40);
            Win32.SetCursorPos(from.X + by.Width * step / 10, from.Y + by.Height * step / 10);
        }
        Thread.Sleep(100);
        Release();
        Thread.Sleep(200);
    }

    public static void Down(byte key) => Win32.keybd_event(key, (byte)Win32.MapVirtualKeyW(key, 0), 0, UIntPtr.Zero);
    public static void Up(byte key) => Win32.keybd_event(key, (byte)Win32.MapVirtualKeyW(key, 0), 2, UIntPtr.Zero);

    public static void Key(byte key) {
        Down(key);
        Thread.Sleep(30);
        Up(key);
        Thread.Sleep(30);
    }

    public static void Type(string text) {
        foreach (var character in text) {
            var code = Win32.VkKeyScanW(character);
            var shift = (code & 0x100) != 0;
            if (shift) Down(Win32.VK_SHIFT);
            Key((byte)code);
            if (shift) Up(Win32.VK_SHIFT);
        }
    }
}

/// <summary>What the app tells screen readers. Asking for it makes Flutter build it.</summary>
static class Ui {
    public record Node(string Text, Rectangle Place);

    public static List<Node> Tree(IntPtr window) {
        var result = new List<Node>();
        var request = new CacheRequest { TreeFilter = Automation.RawViewCondition };
        request.Add(AutomationElement.NameProperty);
        request.Add(AutomationElement.HelpTextProperty);
        request.Add(AutomationElement.BoundingRectangleProperty);
        try {
            using (request.Activate()) {
                foreach (AutomationElement element in
                         AutomationElement.FromHandle(window).FindAll(TreeScope.Descendants, Condition.TrueCondition)) {
                    var place = element.Cached.BoundingRectangle;
                    if (place.IsEmpty || place.Width < 1 || place.Height < 1) continue;
                    result.Add(new Node($"{element.Cached.Name}\n{element.Cached.HelpText}".Trim(),
                        new Rectangle((int)place.X, (int)place.Y, (int)place.Width, (int)place.Height)));
                }
            }
        } catch (Exception error) when (error is ElementNotAvailableException or COMException or InvalidOperationException) {
            // The screen changed while it was read. The caller asks again.
        }
        return result;
    }

    /// The smallest place with [text], or null after [seconds].
    public static Rectangle? Find(IntPtr window, string text, double seconds) {
        var deadline = DateTime.UtcNow.AddSeconds(seconds);
        do {
            var node = Tree(window).Where(n => n.Text.Contains(text, StringComparison.OrdinalIgnoreCase))
                .OrderBy(n => (long)n.Place.Width * n.Place.Height).FirstOrDefault();
            if (node != null) return node.Place;
            Thread.Sleep(200);
        } while (DateTime.UtcNow < deadline);
        return null;
    }
}

/// <summary>Reads pixels from the screen. They are never stored.</summary>
static class Pixels {
    [DllImport("user32.dll")]
    static extern IntPtr GetDC(IntPtr window);
    [DllImport("user32.dll")]
    static extern int ReleaseDC(IntPtr window, IntPtr dc);
    [DllImport("gdi32.dll", SetLastError = true)]
    static extern bool BitBlt(IntPtr destination, int x, int y, int width, int height,
        IntPtr source, int sourceX, int sourceY, uint operation);

    static Bitmap Grab(Rectangle area) {
        // CopyFromScreen rejects combined flags. Native BitBlt needs both
        // SRCCOPY and CAPTUREBLT to include the layered PiP window.
        const uint copyLayered = 0x00CC0020 | 0x40000000;
        var bitmap = new Bitmap(area.Width, area.Height, PixelFormat.Format32bppRgb);
        try {
            using var graphics = Graphics.FromImage(bitmap);
            var screen = GetDC(IntPtr.Zero);
            if (screen == IntPtr.Zero) throw new InvalidOperationException("No screen device context");
            try {
                var destination = graphics.GetHdc();
                try {
                    if (!BitBlt(destination, 0, 0, area.Width, area.Height, screen, area.X, area.Y, copyLayered))
                        throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
                } finally {
                    graphics.ReleaseHdc(destination);
                }
            } finally {
                ReleaseDC(IntPtr.Zero, screen);
            }
            return bitmap;
        } catch {
            bitmap.Dispose();
            throw;
        }
    }

    static double Light(Color c) => 0.299 * c.R + 0.587 * c.G + 0.114 * c.B;

    /// The difference between the brightest and the darkest pixel, from 0 to 255.
    public static double Contrast(Rectangle area) {
        area.Intersect(new Rectangle(0, 0, Win32.GetSystemMetrics(0), Win32.GetSystemMetrics(1)));
        if (area.Width < 1 || area.Height < 1) return 0;
        using var bitmap = Grab(area);
        double low = 255, high = 0;
        for (var y = 0; y < area.Height; y += 2) {
            for (var x = 0; x < area.Width; x += 2) {
                var light = Light(bitmap.GetPixel(x, y));
                (low, high) = (Math.Min(low, light), Math.Max(high, light));
            }
        }
        return Math.Max(0, high - low);
    }

    /// The second that the picture shows (see media.sh), or null if there is no
    /// valid marker. [picture] is where the video is on the screen.
    public static int? Marker(Rectangle picture) {
        if (picture.Width < 160 || picture.Height < 90) return null;  // Minimized or changing.
        var band = new Rectangle(picture.X, picture.Y + (int)(picture.Height * 0.35), picture.Width, Math.Max(5, picture.Height / 20));
        using var bitmap = Grab(band);
        var cells = new double[16];
        for (var cell = 0; cell < 16; cell++) {
            var center = (int)((cell + 0.5) * band.Width / 16);
            for (var dx = -2; dx <= 2; dx++) {
                for (var dy = -2; dy <= 2; dy++) cells[cell] += Light(bitmap.GetPixel(center + dx, band.Height / 2 + dy)) / 25;
            }
        }
        double white = (cells[0] + cells[15]) / 2, black = cells[1];
        // Below 80 it is no marker, even through a window of 80% opacity.
        if (white - black < 80 || Math.Abs(cells[0] - cells[15]) > 60) return null;
        int value = 0, ones = 0;
        for (var cell = 2; cell <= 14; cell++) {
            var level = (cells[cell] - black) / (white - black);
            if (level is > 0.35 and < 0.65) return null;
            if (level < 0.5) continue;
            ones++;
            if (cell < 14) value |= 1 << (cell - 2);
        }
        return ones % 2 == 1 ? value : null;
    }
}
