using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json.Nodes;
using System.Threading;
using Acceptance;

namespace SeekSpike;

static class Spike {
    const int Fps = 30;

    /// Seconds before the target at which the jump aims.
    static readonly double[] Prerolls = { 2, 3, 4, 5 };

    static readonly StringBuilder Report = new();
    static int _wrong;

    /// What the time seeks showed, by file and target.
    static readonly Dictionary<(string, double), int> Shown = new();

    static int Main(string[] args) {
        if (Environment.GetEnvironmentVariable("RUNNER_ENVIRONMENT") != "github-hosted") {
            Console.Error.WriteLine("This runs only on a disposable GitHub-hosted runner.");
            return 2;
        }
        CultureInfo.DefaultThreadCurrentCulture = CultureInfo.CurrentCulture = CultureInfo.InvariantCulture;
        var (app, media, scratch) = (args[0], args[1], args[2]);
        Directory.CreateDirectory(scratch);
        Mpv.Use(app);
        try {
            Versions(app, scratch);
            foreach (var file in Directory.GetFiles(media, "*.ts").Order()) {
                Try(file, "time seeks as now", () => Baseline(file, scratch));
                Try(file, "direct seeks", () => Direct(file, scratch));
            }
        } finally {
            Line($"\n{(_wrong == 0 ? "Every direct seek that landed before its target showed the right frame without another request." : $"**{_wrong} direct checks went wrong.**")}");
            Console.WriteLine(Report);
            if (Environment.GetEnvironmentVariable("GITHUB_STEP_SUMMARY") is { Length: > 0 } summary) File.AppendAllText(summary, Report.ToString());
        }
        return _wrong == 0 ? 0 : 1;
    }

    static void Line(string text) => Report.AppendLine(text);

    static void Try(string file, string what, Action run) {
        try {
            run();
        } catch (Exception error) {
            _wrong++;
            Line($"\n**{Path.GetFileName(file)}, {what}: stopped, {error.GetType().Name}: {error.Message}**");
        }
    }

    static void Versions(string app, string scratch) {
        using var mpv = new Mpv(scratch);
        var library = Path.Combine(app, "libmpv-2.dll");
        Line($"## Library\n\n{mpv.Get("mpv-version")}, FFmpeg {mpv.Get("ffmpeg-version")}, client API {Mpv.ApiVersion}, " +
             $"SHA-256 {Convert.ToHexString(SHA256.HashData(File.ReadAllBytes(library))).ToLowerInvariant()}");
    }

    /// Targets just before a frame, like saved positions, and some between frames.
    static double[] Targets(string file) {
        var seconds = Path.GetFileName(file).StartsWith("cbr-1500k") ? 3600 : 600;
        // Far apart, so no target is in the cache of another.
        double[] places = { 0.603, 0.112, 0.871, 0.357, 0.739, 0.234, 0.951, 0.485 };
        return places.Select((place, i) => {
            var frame = (int)(place * seconds * Fps);
            return i % 4 == 3 ? (frame + 0.5) / Fps : Math.Floor(frame * 1000.0 / Fps) / 1000;
        }).ToArray();
    }

    /// The first frame that is not before the target.
    static int Expected(double target) => (int)Math.Ceiling(target * Fps - 0.05);

    static void Baseline(string file, string scratch) {
        using var session = new Session(file, scratch);
        var mpv = session.Mpv;
        mpv.Set("hr-seek-demuxer-offset", "3");
        Line($"\n## {Path.GetFileName(file)}: time seeks as now\n\n| Target | Way | Requests | Frame shown after | Frame (expected) |\n| ---: | --- | ---: | ---: | ---: |");
        var first = true;
        foreach (var target in Targets(file)) {
            var (before, clock) = (session.Requests, Stopwatch.StartNew());
            if (first) {
                mpv.Set("start", $"{target:0.000}");
                session.Load();
            } else {
                mpv.Drain();
                mpv.Command("seek", $"{target:0.000000}", "absolute+exact");
                mpv.Wait(Mpv.Seek);
            }
            mpv.Wait(Mpv.PlaybackRestart);
            var took = clock.ElapsedMilliseconds;
            var requests = session.Requests - before;
            var frame = Shown[(file, target)] = session.Frame();
            Line($"| {target:0.000} | {(first ? "open there" : "seek")} | {requests} | {took / 1000.0:0.00} s | {frame} ({Expected(target)}) |");
            first = false;
        }
    }

    static void Direct(string file, string scratch) {
        using var session = new Session(file, scratch);
        var mpv = session.Mpv;
        // The cache has an index of its own, so nothing has to be made up for.
        mpv.Set("hr-seek-demuxer-offset", "0");
        var opening = Stopwatch.StartNew();
        session.Load();
        var opened = opening.ElapsedMilliseconds;
        var openRequests = session.Requests;
        var duration = double.Parse(mpv.Get("duration")!);
        Line($"\n## {Path.GetFileName(file)}: direct seeks\n\nOpened after {opened / 1000.0:0.00} s with {openRequests} requests, duration {duration:0.000} s, average {session.Size * 8 / duration / 1e6:0.00} Mb/s.\n");
        Line("| Target | Aimed before | Jumps | Requests | Range starts before the target by | Target cached after | Sent by then (KiB) | Exact seek | More requests | Cache seeks | Frame (with a time seek) | Position |");
        Line("| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |");
        var places = Targets(file);
        for (var i = 0; i < places.Length; i++) Jump(session, file, places[i], Prerolls[i % Prerolls.Length], duration);
    }

    static void Jump(Session session, string file, double target, double preroll, double duration) {
        var mpv = session.Mpv;
        var requests = session.Requests;
        var sent = session.Sent;
        var clock = Stopwatch.StartNew();
        (double Time, double Place) low = (0, 0), high = (duration, 1);
        var landings = new List<double>();
        while (true) {
            var aim = Math.Max(0, target - preroll);
            var place = low.Place + (aim - low.Time) * (high.Place - low.Place) / (high.Time - low.Time);
            var old = Ranges(mpv);
            mpv.Drain();
            // "keyframes" matters: hr-seek=yes would make it a time seek.
            mpv.Command("seek", $"{place * 100:0.0000000000}", "absolute-percent+keyframes");
            mpv.Wait(Mpv.Seek);
            var start = Landing(mpv, old, target, clock);
            landings.Add(target - start);
            if (start <= target && target - start <= 12) break;
            if (Covered(mpv, target) || landings.Count == 4) break;
            if (start < aim) low = (start, place); else high = (start, place);
        }
        var landed = landings[^1];
        var jumps = $"{landings.Count}";
        var before = string.Join(", ", landings.Select(l => $"{l:0.00} s"));
        if ((landed < 0 || landed > 12) && !Covered(mpv, target)) {
            Line($"| {target:0.000} | {preroll} s | {jumps} | {session.Requests - requests} | {before} | not cached | | | | | | |");
            return;
        }
        while (!Covered(mpv, target)) {
            if (clock.Elapsed.TotalSeconds > 60) throw new TimeoutException("The target did not get into the cache");
            Thread.Sleep(10);
        }
        var cached = clock.ElapsedMilliseconds;
        var needed = session.Sent - sent;
        var jumpRequests = session.Requests - requests;
        mpv.Drain();
        var (seeksBefore, requestsBefore) = (mpv.CacheSeeks, session.Requests);
        var exact = Stopwatch.StartNew();
        mpv.Command("seek", $"{target:0.000000}", "absolute+exact");
        mpv.Wait(Mpv.Seek);
        mpv.Wait(Mpv.PlaybackRestart);
        var exactTook = exact.ElapsedMilliseconds;
        // A late request would still belong to this seek.
        Thread.Sleep(300);
        var more = session.Requests - requestsBefore;
        var cacheSeeks = mpv.CacheSeeks - seeksBefore;
        var frame = session.Frame();
        // The same picture as now, and by its own number the right one. The time of
        // the first picture can be off by the start of the sound, less than a frame.
        var known = Shown.TryGetValue((file, target), out var usual);
        if (more != 0 || cacheSeeks < 1 || !known || frame != usual || Math.Abs(frame - Expected(target)) > 1) _wrong++;
        Line($"| {target:0.000} | {preroll} s | {jumps} | {jumpRequests} | {before} | {cached / 1000.0:0.00} s | {needed / 1024} | " +
             $"{exactTook} ms | {more} | {cacheSeeks} | {frame} ({(known ? usual.ToString() : "unknown")}) | {mpv.Get("time-pos/full")} |");
    }

    record struct Range(double Start, double End);

    static List<Range> Ranges(Mpv mpv) {
        if (mpv.Get("demuxer-cache-state") is not { Length: > 0 } text) return new();
        return JsonNode.Parse(text)!["seekable-ranges"]?.AsArray().Select(r => new Range((double)r!["start"]!, (double)r["end"]!)).ToList() ?? new();
    }

    /// By mpv's own account, with a margin for the last pictures.
    static bool Covered(Mpv mpv, double target) => Ranges(mpv).Any(r => r.Start <= target && r.End >= target + 0.2);

    /// Where the range begins that was not there before the jump. A jump into an
    /// older range counts once the target is in it.
    static double Landing(Mpv mpv, List<Range> old, double target, Stopwatch clock) {
        while (clock.Elapsed.TotalSeconds < 60) {
            foreach (var range in Ranges(mpv)) {
                if (!old.Any(o => range.Start >= o.Start - 0.001 && range.Start <= o.End)) return range.Start;
                if (range.Start <= target && range.End >= target + 0.2) return range.Start;
            }
            Thread.Sleep(10);
        }
        throw new TimeoutException("No new range after the jump");
    }

    /// One file on a stand-in of its own, and one mpv.
    sealed class Session : IDisposable {
        readonly Server _server;
        readonly string _scratch;
        public readonly Mpv Mpv;
        public readonly long Size;
        int _pictures;

        public Session(string file, string scratch) {
            _scratch = scratch;
            Size = new FileInfo(file).Length;
            _server = new Server(file);
            _server.Start().GetAwaiter().GetResult();
            Mpv = new Mpv(scratch);
        }

        IEnumerable<Server.Request> Media => _server.Requests().Where(r => r.Name == "media");
        public int Requests => Media.Count();
        public long Sent => Media.Sum(r => r.Sent);

        public void Load() {
            using var http = new HttpClient();
            var login = new JsonObject {
                ["username"] = Server.Username, ["password"] = _server.Password, ["deviceName"] = "spike", ["platform"] = "windows",
            };
            using var answer = http.PostAsync($"{_server.Address}/api/auth/login",
                new StringContent(login.ToJsonString(), Encoding.UTF8, "application/json")).GetAwaiter().GetResult();
            var token = (string)JsonNode.Parse(answer.Content.ReadAsStringAsync().GetAwaiter().GetResult())!["accessToken"]!;
            Mpv.Set("http-header-fields", $"Authorization: Bearer {token}");
            Mpv.Command("loadfile", $"{_server.Address}/api/files/generated-file/content");
            Mpv.Wait(Mpv.FileLoaded);
        }

        /// The number in the picture that mpv shows, or -1 if it cannot be read.
        public int Frame() {
            var path = Path.Combine(_scratch, $"{Environment.ProcessId}-{_pictures++}.png");
            Mpv.Command("screenshot-to-file", path, "video");
            try {
                using var picture = new Bitmap(path);
                bool Light(int cell) => picture.GetPixel(cell * 32 + 16, 135).GetBrightness() > 0.5;
                int value = 0, ones = 0;
                for (var cell = 2; cell < 20; cell++) {
                    if (!Light(cell)) continue;
                    ones++;
                    if (cell < 19) value |= 1 << (cell - 2);
                }
                return Light(0) && !Light(1) && ones % 2 == 1 ? value : -1;
            } finally {
                File.Delete(path);
            }
        }

        public void Dispose() {
            Mpv.Dispose();
            _server.DisposeAsync().AsTask().Wait(TimeSpan.FromSeconds(10));
        }
    }
}
