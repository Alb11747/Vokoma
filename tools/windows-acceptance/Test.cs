using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

namespace Acceptance;

enum Result { NotRun, Passed, Failed, Inconclusive }

/// <summary>
/// Something kept the test from going on. [Inconclusive] when that does not
/// show a fault of the app, for example without a desktop.
/// </summary>
sealed class Stop(string check, Result result, string reason) : Exception(reason) {
    public string Check { get; } = check;
    public Result Result { get; } = result;
}

sealed class Test {
    const string Desktop = "Interactive desktop", Rendering = "App window is drawn", Login = "Sign in and open the library",
        Start = "Start from the beginning", Playing = "Steady playback", ChatStart = "Chat at the start",
        FarSeek = "Far seek", ChatFar = "Chat after the far seek", PipEnter = "PiP: size, place and picture",
        PipThrough = "PiP: clicks pass through", PipAdjust = "PiP: Ctrl+Alt drag and resize",
        PipExit = "PiP: exit button restores the window", PipMaximized = "PiP: restores a maximized window",
        Progress = "Progress saved on the server", Resume = "Reopening resumes there", NearEnd = "Seek near the end",
        ChatEnd = "Chat near the end", ProgressEnd = "Progress saved near the end";

    readonly Dictionary<string, (Result Result, string Detail)> _checks = new();
    readonly string[] _order = {
        Desktop, Rendering, Login, Start, Playing, ChatStart, FarSeek, ChatFar, PipEnter, PipThrough, PipAdjust,
        PipExit, PipMaximized, Progress, Resume, NearEnd, ChatEnd, ProgressEnd,
    };
    readonly string _folder;
    readonly Server _server;
    Process? _app;
    IntPtr _window;
    string? _aborted;
    readonly List<Timeline> _timelines = new();
    long _slowestRead;

    public Test(string folder, string media) {
        _folder = folder;
        _server = new Server(media);
    }

    public int Run() {
        Win32.SetProcessDpiAwarenessContext(new IntPtr(-4));
        try {
            CheckDesktop();
            _server.Start().GetAwaiter().GetResult();
            Launch();
            SignIn();
            Play();
            Pip();
            SaveAndResume();
            End();
        } catch (Stop stop) {
            Set(stop.Check, stop.Result, stop.Message);
        } catch (Exception error) {
            // The report still has to say what was checked until here.
            _aborted = _app is { HasExited: true } ended ? $"The app ended with code {ended.ExitCode}" : $"{error.GetType().Name}: {error.Message}";
        } finally {
            if (_app is { HasExited: false }) _app.Kill(entireProcessTree: true);
            _server.DisposeAsync().AsTask().Wait(TimeSpan.FromSeconds(10));
        }
        return Report();
    }

    // Steps

    void CheckDesktop() {
        var desktop = Win32.OpenInputDesktop(0, false, 0x1);
        if (desktop == IntPtr.Zero) throw new Stop(Desktop, Result.Inconclusive, "No input desktop");
        Win32.CloseDesktop(desktop);
        int width = Win32.GetSystemMetrics(0), height = Win32.GetSystemMetrics(1);
        Win32.SetCursorPos(width / 2, height / 2);
        if (!Win32.GetCursorPos(out var at) || at.X != width / 2 || at.Y != height / 2) {
            throw new Stop(Desktop, Result.Inconclusive, $"{width}x{height}, but the mouse cannot be moved");
        }
        Set(Desktop, Result.Passed, $"{width}x{height}, mouse input works");
    }

    void Launch() {
        var start = new ProcessStartInfo(Path.Combine(_folder, "vokoma.exe")) {
            UseShellExecute = false, WorkingDirectory = _folder, RedirectStandardOutput = true, RedirectStandardError = true,
        };
        // The runner firewall enforces isolation. The proxy also lets us
        // report updater requests that use it without contacting GitHub.
        start.Environment["https_proxy"] = _server.Address;
        var app = _app = Process.Start(start)!;
        // Dropped: the public log needs nothing from it.
        app.BeginOutputReadLine();
        app.BeginErrorReadLine();
        if (!Wait(30, () => {
            app.Refresh();
            return app.HasExited || (_window = app.MainWindowHandle) != IntPtr.Zero && Win32.IsWindowVisible(_window);
        }) || app.HasExited) {
            throw new Stop(Rendering, app.HasExited ? Result.Failed : Result.Inconclusive,
                app.HasExited ? $"The app ended with code {app.ExitCode}" : "No window within 30 s");
        }
        // The runner's screen can be smaller than the window.
        var work = Win32.WorkArea(_window);
        Win32.MoveWindow(_window, work.X + 20, work.Y + 20, Math.Min(1200, work.Width - 60), Math.Min(720, work.Height - 60), true);
        double contrast = 0;
        var drawn = Wait(20, () => (contrast = Pixels.Contrast(Win32.Client(_window))) > 100);
        Set(Rendering, drawn ? Result.Passed : Result.Inconclusive, $"Contrast {contrast:0} of 255");
        if (!drawn) throw new Stop(Rendering, Result.Inconclusive, "The window stays blank on this runner");
    }

    void SignIn() {
        // Without these names nothing can be clicked, which says nothing about playback.
        Rectangle Field(string name) => Ui.Find(_window, name, 20) ??
            throw new Stop(Login, Result.Inconclusive, $"'{name}' is not in the accessibility tree ({Ui.Tree(_window).Count} elements)");
        void Fill(string name, string value) {
            Input.Click(Center(Field(name)));
            Thread.Sleep(300);
            Input.Type(value);
        }
        Fill("Server address", _server.Address);
        Fill("User name", Server.Username);
        Fill("Password", _server.Password);
        Input.Key(Win32.VK_RETURN);
        if (!Wait(20, () => _server.Logins + _server.RejectedLogins > 0) || _server.Logins == 0) {
            throw new Stop(Login, Result.Inconclusive, "The typed address or account did not arrive as typed");
        }
        Input.Click(Center(Ui.Find(_window, Server.RootName, 20) ??
            throw new Stop(Login, Result.Failed, "Signed in, but the library is not listed")));
        _ = File();
        Set(Login, Result.Passed, "Signed in with the throwaway account, library and file listed");
    }

    Rectangle File() => Ui.Find(_window, Server.FileName, 20) ??
        throw new Stop(Login, Result.Failed, "The file is not listed");

    void Play() {
        var (file, lookup) = FindFile();
        Input.Move(file);
        var click = _server.Now;
        var clock = Stopwatch.StartNew();
        PressAndRelease();
        // The first proof that this runner can show video at all.
        var picture = WaitMarker(clock, 0, 10, 45);
        Trace(Start, new[] { click }, lookup, picture?.After);
        var first = picture ?? throw new Stop(Start, Result.Inconclusive,
            $"No readable picture within 45 s ({_server.ContentRequests} range requests). The app or the runner's graphics can be the cause");
        Set(Start, Result.Passed, $"First picture after {Seconds(first.After)}, at second {first.Marker}");
        Steady(Playing, 10);
        Chat(ChatStart);

        var seek = Seek(FarSeek, 0.6);
        if (seek) Chat(ChatFar);
    }

    void Pip() {
        var before = State();
        if (!EnterPip(PipEnter, before)) return;
        CheckPassThrough();
        CheckAdjust();
        ExitPip(PipExit, before);

        Win32.ShowWindow(_window, Win32.SW_MAXIMIZE);
        Thread.Sleep(1500);
        before = State();
        if (!Win32.IsZoomed(_window)) {
            Set(PipMaximized, Result.Inconclusive, "The window could not be maximized first");
        } else if (EnterPip(PipMaximized, before)) {
            ExitPip(PipMaximized, before);
        }
        Win32.ShowWindow(_window, Win32.SW_RESTORE);
        Thread.Sleep(1500);
    }

    void SaveAndResume() {
        var saved = Leave(Progress);
        if (saved is not { } position) return;
        // Reading the accessibility tree takes seconds, which are not the app's.
        var (file, lookup) = FindFile();
        Input.Move(file);
        var click = _server.Now;
        var clock = Stopwatch.StartNew();
        PressAndRelease();
        var first = WaitMarker(clock, position - 10, position + 10, 45);
        Trace(Resume, new[] { click }, lookup, first?.After);
        Set(Resume, first == null ? Result.Failed : Result.Passed, first is { } f
            ? $"Saved at {position} s, resumed at {f.Marker} s, {Seconds(f.After)} after the click"
            : $"Saved at {position} s, but the picture did not return near it within 45 s");
        if (first == null) throw new Stop(Resume, Result.Failed, _checks[Resume].Detail);
        Thread.Sleep(5000);
    }

    void End() {
        if (!Seek(NearEnd, 0.988)) return;
        Chat(ChatEnd);
        Leave(ProgressEnd);
    }

    // Parts of steps

    /// Clicks on the seek bar and measures until a picture from there is shown.
    bool Seek(string check, double fraction) {
        var target = (int)(Server.DurationSeconds * fraction);
        // A message, for example about the missing sound device, can cover the bar
        // for a few seconds. A click that asks for no data has not arrived.
        var clicks = new List<long>();
        for (var attempt = 1; attempt <= 3; attempt++) {
            ShowControls();
            if (Ui.Find(_window, "Seek bar", 5) is not { } bar) {
                Thread.Sleep(3000);
                continue;
            }
            var requests = _server.ContentRequests;
            Input.Move(new Point(bar.X + (int)(bar.Width * fraction), bar.Y + bar.Height / 2));
            clicks.Add(_server.Now);
            var clock = Stopwatch.StartNew();
            PressAndRelease();
            Input.Move(Resting());
            if (!Wait(3, () => _server.ContentRequests > requests)) {
                Thread.Sleep(4000);
                continue;
            }
            // The player goes to a keyframe near the place in .ts files.
            var landed = WaitMarker(clock, target - 12, target + 12, 45);
            Trace(check, clicks, null, landed?.After);
            if (landed is not { } l) {
                throw new Stop(check, Result.Failed, $"No picture near {target} s within 45 s, last seen {Marker()?.ToString() ?? "none"}");
            }
            var asked = _server.ContentRequests - requests;
            var moving = WaitMarker(clock, l.Marker + 1, l.Marker + 12, 20);
            Set(check, moving == null ? Result.Failed : Result.Passed,
                $"Picture after {Seconds(l.After)}, target {target} s, shown {l.Marker} s, {asked} range requests, " +
                (moving is { } m ? $"next second after {Seconds(m.After)}" : "but it does not go on"));
            return moving != null;
        }
        Trace(check, clicks, null, null);
        Set(check, Result.Inconclusive, "The click on the seek bar did not arrive in three attempts");
        return false;
    }

    /// [Lookup] is how long the test needed to find the file, before the click.
    record Timeline(string Check, IReadOnlyList<long> Clicks, long? Lookup, long? Picture, long End, long SlowestRead,
        List<Server.Request> AtEnd);

    /// Notes what the server was asked for until the picture came. [picture] is
    /// counted from the last click.
    void Trace(string check, IReadOnlyList<long> clicks, long? lookup, long? picture) {
        if (clicks.Count == 0) return;
        var end = picture is { } p ? clicks[^1] + p : _server.Now;
        _timelines.Add(new Timeline(check, clicks, lookup, picture, end, _slowestRead, _server.Requests()));
    }

    (Point Place, long Took) FindFile() {
        var clock = Stopwatch.StartNew();
        var place = Center(File());
        return (place, clock.ElapsedMilliseconds);
    }

    static void PressAndRelease() {
        Input.Press();
        Thread.Sleep(40);
        Input.Release();
    }

    void Steady(string check, int seconds) {
        var begun = Marker();
        if (begun == null) {
            Set(check, Result.Failed, "The picture went away");
            return;
        }
        var clock = Stopwatch.StartNew();
        long changed = 0, longest = 0;
        var last = begun.Value;
        while (clock.Elapsed.TotalSeconds < seconds) {
            if (Marker() is { } now && now != last) {
                (last, longest, changed) = (now, Math.Max(longest, clock.ElapsedMilliseconds - changed), clock.ElapsedMilliseconds);
            }
            Thread.Sleep(50);
        }
        longest = Math.Max(longest, clock.ElapsedMilliseconds - changed);
        var advanced = last - begun.Value;
        Set(check, Math.Abs(advanced - seconds) <= 2 ? Result.Passed : Result.Failed,
            $"{advanced} s of video in {seconds} s, a second was shown for at most {Seconds(longest)}");
    }

    /// Compares the newest visible chat line with the time in the picture.
    void Chat(string check) {
        var clock = Stopwatch.StartNew();
        var seen = "no chat line in the accessibility tree";
        var read = false;
        while (clock.Elapsed.TotalSeconds < 20) {
            var before = Marker();
            var client = Win32.Client(_window);
            var line = Ui.Tree(_window)
                .Select(n => (n.Place, Match: Regex.Match(n.Text, @"\bmark (\d+)")))
                // A list also builds lines outside the visible part. Each line's
                // own node is low; a parent could join several.
                .Where(n => n.Match.Success && n.Place.Height < 60 && client.Contains(n.Place))
                .Select(n => (n.Place, Second: int.Parse(n.Match.Groups[1].Value)))
                .OrderByDescending(n => n.Second).FirstOrDefault();
            var after = Marker();
            if (line.Place.Width > 0 && before is { } b && after is { } a) {
                read = true;
                var contrast = Pixels.Contrast(line.Place);
                seen = $"newest line is from {line.Second} s, picture at {b} to {a} s, contrast {contrast:0}";
                // There is a line every 2 s.
                if (line.Second >= b - 4 && line.Second <= a + 1 && contrast > 80) {
                    Set(check, Result.Passed, $"{seen}, {Seconds(clock.ElapsedMilliseconds)} after the check began");
                    return;
                }
            }
            Thread.Sleep(200);
        }
        Set(check, read ? Result.Failed : Result.Inconclusive, seen);
    }

    record WindowState(Rectangle Rect, int Show, Rectangle Normal, long Style, long ExStyle);

    WindowState State() {
        var placement = Win32.Placement(_window);
        var normal = placement.Normal;
        return new WindowState(Win32.Rect(_window), placement.ShowCmd,
            Rectangle.FromLTRB(normal.Left, normal.Top, normal.Right, normal.Bottom), Win32.Style(_window), Win32.ExStyle(_window));
    }

    bool InPip => (Win32.Style(_window) & Win32.WS_CAPTION) != Win32.WS_CAPTION;
    IntPtr ExitWindow => Win32.Owned(_window, "VOKOMA_PIP_EXIT");

    bool EnterPip(string check, WindowState before) {
        ShowControls();
        var button = Ui.Find(_window, "Picture-in-picture", 3);
        var client = Win32.Client(_window);
        var scale = Win32.Scale(_window);
        // Its tooltip may be missing from the tree. It is the second from the right
        // above the video.
        var at = button is { } b ? Center(b) : new Point(client.X + (int)(VideoWidth(client, scale) - 76 * scale), client.Y + (int)(26 * scale));
        ShowControls();
        Input.Click(at);
        const long wanted = Win32.WS_EX_TOPMOST | Win32.WS_EX_LAYERED | Win32.WS_EX_TRANSPARENT;
        if (!Wait(5, () => InPip && (Win32.ExStyle(_window) & wanted) == wanted && ExitWindow != IntPtr.Zero)) {
            var entered = InPip;
            Set(check, button == null && !entered ? Result.Inconclusive : Result.Failed,
                entered ? "Not on top, click-through and with an exit button" : "The window did not change after the click");
            if (entered) throw new Stop(check, Result.Failed, _checks[check].Detail);
            return false;
        }
        Win32.GetLayeredWindowAttributes(_window, out _, out var alpha, out _);
        var work = Win32.WorkArea(_window);
        var rect = Win32.Rect(_window);
        int margin = Scaled(16, scale), width = Scaled(480, scale), height = Scaled(270, scale);
        var expected = new Rectangle(work.Right - margin - width, work.Bottom - margin - height, width, height);
        var moving = GoesOn(pip: true);
        var ok = Near(rect, expected, 1) && Math.Abs(alpha - 204) <= 1 && moving;
        if (check == PipEnter || !ok) {
            Set(check, ok ? Result.Passed : Result.Failed,
                $"{rect.Width}x{rect.Height} at {rect.X},{rect.Y}, expected {expected.X},{expected.Y}, opacity {alpha * 100 / 255}%, " +
                (moving ? "video goes on" : "video does not go on") + $", window before {before.Rect.Width}x{before.Rect.Height}");
        }
        return true;
    }

    bool HitsApp(Point at) {
        var hit = Win32.WindowFromPoint(new Win32.POINT { X = at.X, Y = at.Y });
        return Win32.GetAncestor(hit, 2) == _window;
    }

    void CheckPassThrough() {
        var hits = HitsApp(Center(Win32.Rect(_window)));
        Set(PipThrough, hits ? Result.Failed : Result.Passed,
            hits ? "Windows would give the click to the app" : "Windows gives a click in the middle to the window behind");
    }

    void CheckAdjust() {
        var start = Win32.Rect(_window);
        bool solid, moved, resized;
        Rectangle dragged, sized;
        Input.Down(Win32.VK_LCONTROL);
        Input.Down(Win32.VK_LMENU);
        try {
            solid = Wait(2, () => (Win32.ExStyle(_window) & Win32.WS_EX_TRANSPARENT) == 0) && HitsApp(Center(start));
            Input.Drag(Center(start), new Size(-120, -80));
            dragged = Win32.Rect(_window);
            moved = Near(dragged, new Rectangle(start.X - 120, start.Y - 80, start.Width, start.Height), 20) && dragged.Size == start.Size;
            Input.Drag(new Point(dragged.X + 4, dragged.Y + 4), new Size(-60, -40));
            sized = Win32.Rect(_window);
            resized = sized.Width > dragged.Width + 30 && sized.Height > dragged.Height + 15 &&
                      Math.Abs(sized.Right - dragged.Right) <= 1 && Math.Abs(sized.Bottom - dragged.Bottom) <= 1;
        } finally {
            Input.Up(Win32.VK_LMENU);
            Input.Up(Win32.VK_LCONTROL);
        }
        var released = Wait(2, () => (Win32.ExStyle(_window) & Win32.WS_EX_TRANSPARENT) != 0);
        Set(PipAdjust, solid && moved && resized && released ? Result.Passed : Result.Failed,
            $"solid while held: {solid}, dragged by {dragged.X - start.X},{dragged.Y - start.Y}: {moved}, " +
            $"resized to {sized.Width}x{sized.Height}: {resized}, click-through after release: {released}");
    }

    void ExitPip(string check, WindowState before) {
        var exit = ExitWindow;
        if (exit == IntPtr.Zero) throw new Stop(check, Result.Failed, "The exit button is gone");
        Input.Click(Center(Win32.Rect(exit)));
        if (!Wait(5, () => !InPip)) throw new Stop(check, Result.Failed, "The exit button did not restore the window");
        Thread.Sleep(500);
        var after = State();
        var gone = ExitWindow == IntPtr.Zero;
        var moving = GoesOn();
        // An earlier failure of this check stays.
        if (_checks.TryGetValue(check, out var earlier) && earlier.Result == Result.Failed) return;
        Set(check, after == before && gone && moving ? Result.Passed : Result.Failed,
            (after == before ? "Place, state and styles are as before" : $"Before {before}, after {after}") +
            (gone ? "" : ", exit button still there") + (moving ? ", video goes on" : ", video does not go on"));
    }

    /// Leaves the player and returns the saved position in seconds, or null.
    int? Leave(string check) {
        if (Marker() is not { } shown) {
            Set(check, Result.Failed, "No picture before leaving the player");
            return null;
        }
        var left = DateTime.UtcNow;
        Input.Key(Win32.VK_ESCAPE);
        if (!Wait(10, () => _server.Position is { } p && p.Received > left)) {
            throw new Stop(check, Result.Failed, "No position arrived within 10 s of leaving the player");
        }
        Thread.Sleep(1000);
        var saved = (int)(_server.Position!.Value.Ms / 1000);
        Set(check, Math.Abs(saved - shown) <= 3 ? Result.Passed : Result.Failed, $"Last picture at {shown} s, saved {saved} s");
        return saved;
    }

    // Reading the screen

    static double VideoWidth(Rectangle client, double scale) => Math.Max(client.Width * 2 / 3.0, client.Width - 400 * scale);

    /// Where the player draws the picture; see chat_layout.dart for the chat.
    static Rectangle Picture(Rectangle client, double width) {
        var fitted = Math.Min(width, client.Height * 16 / 9.0);
        var height = fitted * 9 / 16;
        return new Rectangle(client.X + (int)((width - fitted) / 2), client.Y + (int)((client.Height - height) / 2), (int)fitted, (int)height);
    }

    int? Marker(bool pip = false) {
        if (_app!.HasExited) throw new Stop(Playing, Result.Failed, $"The app ended with code {_app.ExitCode}");
        if (pip) return Pixels.Marker(Win32.Rect(_window));
        var client = Win32.Client(_window);
        return Pixels.Marker(Picture(client, VideoWidth(client, Win32.Scale(_window)))) ?? Pixels.Marker(Picture(client, client.Width));
    }

    /// Whether the time in the picture moves on within 8 s.
    bool GoesOn(bool pip = false) {
        int? first = null;
        return Wait(8, () => {
            var now = Marker(pip);
            if (first == null) first = now;
            return now > first;
        });
    }

    (int Marker, long After)? WaitMarker(Stopwatch clock, int from, int to, int seconds) {
        (int, long)? found = null;
        _slowestRead = 0;
        var last = clock.ElapsedMilliseconds;
        Wait(seconds, () => {
            _slowestRead = Math.Max(_slowestRead, clock.ElapsedMilliseconds - last);
            last = clock.ElapsedMilliseconds;
            if (Marker() is { } marker && marker >= from && marker <= to) found = (marker, clock.ElapsedMilliseconds);
            return found != null;
        }, 30);
        return found;
    }

    /// In the picture, below the marker and away from all buttons.
    Point Resting() {
        var client = Win32.Client(_window);
        return new Point(client.X + (int)(VideoWidth(client, Win32.Scale(_window)) / 2), client.Y + (int)(client.Height * 0.6));
    }

    void ShowControls() {
        Input.Move(Resting());
        Thread.Sleep(400);
    }

    static bool Wait(double seconds, Func<bool> condition, int pause = 100) {
        var clock = Stopwatch.StartNew();
        while (!condition()) {
            if (clock.Elapsed.TotalSeconds > seconds) return false;
            Thread.Sleep(pause);
        }
        return true;
    }

    static Point Center(Rectangle r) => new(r.X + r.Width / 2, r.Y + r.Height / 2);
    static int Scaled(int size, double scale) => (int)Math.Round(size * scale);
    static string Seconds(long milliseconds) => FormattableString.Invariant($"{milliseconds / 1000.0:0.0} s");
    static bool Near(Rectangle a, Rectangle b, int by) =>
        Math.Abs(a.X - b.X) <= by && Math.Abs(a.Y - b.Y) <= by && Math.Abs(a.Width - b.Width) <= by && Math.Abs(a.Height - b.Height) <= by;

    // Report

    void Set(string check, Result result, string detail) => _checks[check] = (result, detail);

    /// 0 only if everything ran and passed, so that a green job never stands for
    /// something that was not checked.
    int Report() {
        var results = _order.Select(c => _checks.TryGetValue(c, out var r) ? r.Result : Result.NotRun).ToList();
        var failed = results.Contains(Result.Failed);
        var complete = results.All(r => r == Result.Passed);
        var text = new StringBuilder();
        text.AppendLine(complete ? "## Passed" : failed ? "## Failed" : "## Inconclusive: not everything could be checked");
        if (_aborted != null) text.AppendLine().AppendLine($"The test ended early. {_aborted}");
        text.AppendLine().AppendLine("| Check | Result | Measured |").AppendLine("| --- | --- | --- |");
        foreach (var check in _order) {
            var (result, detail) = _checks.TryGetValue(check, out var r) ? r : (Result.NotRun, "");
            text.AppendLine($"| {check} | {(result == Result.NotRun ? "**not run**" : result == Result.Passed ? "passed" : $"**{result.ToString().ToLowerInvariant()}**")} | {detail.Replace('|', '/').Replace('\n', ' ')} |");
        }
        var delays = _server.Delays;
        text.AppendLine();
        if (delays.Length > 0) {
            text.AppendLine($"{delays.Length} range requests, each held back {delays.Min()} to {delays.Max()} ms (average {delays.Average():0} ms).");
        }
        text.AppendLine($"Requests with a wrong token: {_server.RejectedTokens}. HTTPS proxy requests refused: " +
                        (_server.Outside.Length == 0 ? "none seen." : string.Join(", ", _server.Outside) + "."));
        foreach (var timeline in _timelines) Describe(timeline, text);
        text.AppendLine();
        text.AppendLine("Not covered: sound, hardware decoding, and how smooth the picture looks on a real screen.");
        Console.WriteLine(text);
        if (Environment.GetEnvironmentVariable("GITHUB_STEP_SUMMARY") is { Length: > 0 } summary) System.IO.File.AppendAllText(summary, text.ToString());
        return complete ? 0 : 1;
    }

    /// Everything the app asked for from the first click to the picture, and what
    /// was still open at the click.
    void Describe(Timeline timeline, StringBuilder text) {
        var click = timeline.Clicks[^1];
        string At(long time) => FormattableString.Invariant($"{(time - click) / 1000.0:+0.000;-0.000;0.000}");
        // The list only grows, so a request has the same place in both.
        var now = _server.Requests();
        var shown = timeline.AtEnd.Select((before, i) => (Before: before, After: now[i]))
            .Where(r => r.Before.Arrived <= timeline.End && (r.After.Finished ?? long.MaxValue) >= timeline.Clicks[0]).ToList();
        var first = shown.FirstOrDefault(r => r.Before.Name == "media" && r.Before.Arrived >= click).Before;
        text.AppendLine().AppendLine($"### Timeline: {timeline.Check}").AppendLine();
        text.AppendLine("Seconds from the click. " +
            (timeline.Lookup is { } lookup ? $"Finding the file took {Seconds(lookup)} before it. " : "") +
            (timeline.Clicks.Count > 1 ? $"Earlier clicks without an effect: {string.Join(", ", timeline.Clicks.SkipLast(1).Select(At))}. " : "") +
            $"First media request: {(first == null ? "none" : At(first.Arrived))}. " +
            $"Correct picture: {(timeline.Picture == null ? "none" : At(timeline.End))}. " +
            $"The screen was read at least every {timeline.SlowestRead} ms.");
        text.AppendLine().AppendLine("| Arrived | Request | Offset | Asked for (bytes) | Held back (ms) | Sent until the picture | Sent in all | Ended | How |");
        text.AppendLine("| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |");
        foreach (var (before, after) in shown) {
            var media = after.Name == "media";
            text.AppendLine($"| {At(after.Arrived)} | {after.Name} | {after.Offset} | {after.Length} | {after.Delay} | " +
                $"{(media ? before.Sent : "")} | {(media ? after.Sent : "")} | {(after.Finished is { } finished ? At(finished) : "")} | {after.Outcome} |");
        }
    }
}
