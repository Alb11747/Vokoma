using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Net;
using System.Security.Cryptography;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Hosting.Server;
using Microsoft.AspNetCore.Hosting.Server.Features;
using Microsoft.AspNetCore.Http;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;

namespace Acceptance;

/// <summary>
/// The part of the server's API that the player uses, for one generated video.
/// The real server needs Linux. The shapes are those of server/src/schemas.ts.
/// It listens on loopback only and keeps everything in memory.
/// </summary>
/// <remarks>Every request is timed under a general name, never with its content.</remarks>
sealed class Server : IAsyncDisposable {
    public const int DurationSeconds = 3600;
    public const string FileName = "acceptance.ts";
    public const string RootName = "Generated";
    public const string Username = "tester";
    const string FileId = "generated-file", ItemId = "generated-item", RootId = "generated-root", DeviceId = "generated-device";

    /// About ten times the video's rate. Unlimited, the player would have the
    /// whole file before the first seek.
    const int BytesPerSecond = 2_000_000;

    public readonly string Password = Convert.ToHexString(RandomNumberGenerator.GetBytes(12)).ToLowerInvariant();
    readonly HashSet<string> _access = new(), _refresh = new();
    readonly string _media;
    readonly long _size;
    readonly object _lock = new();
    readonly Random _random = new(31);
    WebApplication? _app;

    int _contentRequests, _logins, _rejectedLogins, _rejectedTokens;
    readonly List<int> _delays = new();
    readonly SortedSet<string> _outside = new();
    readonly List<Request> _requests = new();
    readonly Stopwatch _clock = Stopwatch.StartNew();
    long _cursor;
    (long Ms, long At, DateTime Received)? _position;
    readonly List<(long Start, long End, long At)> _ranges = new();

    public Server(string media) {
        _media = media;
        _size = new FileInfo(media).Length;
    }

    public string Address { get; private set; } = "";
    public int ContentRequests { get { lock (_lock) return _contentRequests; } }
    public int Logins { get { lock (_lock) return _logins; } }
    public int RejectedLogins { get { lock (_lock) return _rejectedLogins; } }
    public int RejectedTokens { get { lock (_lock) return _rejectedTokens; } }
    public int[] Delays { get { lock (_lock) return _delays.ToArray(); } }
    public string[] Outside { get { lock (_lock) return _outside.ToArray(); } }
    public (long Ms, long At, DateTime Received)? Position { get { lock (_lock) return _position; } }

    /// Times are milliseconds on [Now]. [Offset] and [Length] are the bytes asked
    /// for, and [Sent] what was handed to Windows; only media has them.
    public sealed record Request(string Name, long Arrived) {
        public long? Finished { get; set; }
        public string Outcome { get; set; } = "open";
        public long? Offset { get; set; }
        public long? Length { get; set; }
        public long? Delay { get; set; }
        public long Sent { get; set; }
    }

    public long Now => _clock.ElapsedMilliseconds;

    /// Copies, in the order of arrival.
    public List<Request> Requests() { lock (_lock) return _requests.Select(r => r with { }).ToList(); }

    static string NameOf(HttpRequest request) => HttpMethods.IsConnect(request.Method) ? "refused connection" : (request.Path.Value ?? "") switch {
        "/api/server" => "server information",
        "/api/auth/login" or "/api/auth/refresh" => "sign-in",
        "/api/roots" => "library",
        $"/api/roots/{RootId}/entries" => "listing",
        $"/api/files/{FileId}" => "metadata",
        $"/api/files/{FileId}/content" => HttpMethods.IsHead(request.Method) ? "media check" : "media",
        $"/api/files/{FileId}/previews" => "previews",
        $"/api/files/{FileId}/chat" => "chat status",
        $"/api/files/{FileId}/chat/messages" => "chat messages",
        "/api/sync" => "sync",
        _ => "other",
    };

    async Task Handle(HttpContext context) {
        var entry = new Request(NameOf(context.Request), Now);
        lock (_lock) _requests.Add(entry);
        var failed = true;
        try {
            await Serve(context, entry);
            failed = false;
        } finally {
            lock (_lock) {
                entry.Finished = Now;
                entry.Outcome = entry.Length is { } length && entry.Sent == length ? "finished"
                    : context.RequestAborted.IsCancellationRequested ? "cancelled"
                    : failed ? "failed"
                    : context.Response.StatusCode >= 400 ? $"HTTP {context.Response.StatusCode}" : "finished";
            }
        }
    }

    public async Task Start() {
        var builder = WebApplication.CreateBuilder();
        builder.Logging.ClearProviders();
        builder.WebHost.ConfigureKestrel(kestrel => {
            kestrel.Listen(IPAddress.Loopback, 0);
            // A player with a full buffer stops reading for a while.
            kestrel.Limits.MinResponseDataRate = null;
        });
        _app = builder.Build();
        _app.Run(Handle);
        await _app.StartAsync();
        Address = _app.Services.GetRequiredService<IServer>().Features.Get<IServerAddressesFeature>()!.Addresses.Single();
    }

    public async ValueTask DisposeAsync() {
        if (_app != null) await _app.DisposeAsync();
    }

    async Task Serve(HttpContext context, Request entry) {
        var request = context.Request;
        if (HttpMethods.IsConnect(request.Method)) {
            // The app's proxy for https; see App.Start. Nothing leaves the runner.
            lock (_lock) _outside.Add(request.Host.Host);
            context.Response.StatusCode = 403;
            return;
        }
        var path = request.Path.Value ?? "";
        switch (path) {
            case "/api/server":
                await Json(context, new JsonObject { ["name"] = "Vokoma", ["version"] = "0.0.0", ["apiVersion"] = 1 });
                return;
            case "/api/auth/login": {
                var body = await Body(request);
                var valid = (string?)body["username"] == Username && (string?)body["password"] == Password;
                lock (_lock) { if (valid) _logins++; else _rejectedLogins++; }
                await (valid ? Json(context, Grant()) : Error(context, 401));
                return;
            }
            case "/api/auth/refresh": {
                var token = (string?)(await Body(request))["refreshToken"] ?? "";
                bool valid;
                lock (_lock) valid = _refresh.Contains(token);
                await (valid ? Json(context, Grant()) : Error(context, 401));
                return;
            }
        }
        var authorization = request.Headers.Authorization.ToString();
        bool authorized;
        lock (_lock) {
            authorized = authorization.StartsWith("Bearer ") && _access.Contains(authorization["Bearer ".Length..]);
            if (!authorized) _rejectedTokens++;
        }
        if (!authorized) {
            await Error(context, 401);
            return;
        }
        switch (path) {
            case "/api/roots":
                await Json(context, new JsonObject {
                    ["roots"] = new JsonArray(new JsonObject { ["id"] = RootId, ["name"] = RootName, ["kind"] = "stream" }),
                });
                break;
            case $"/api/roots/{RootId}/entries":
                await Json(context, new JsonObject {
                    ["path"] = "",
                    ["entries"] = new JsonArray(new JsonObject {
                        ["name"] = FileName, ["type"] = "file", ["fileId"] = FileId, ["itemId"] = ItemId,
                        ["sizeBytes"] = _size, ["durationMs"] = DurationSeconds * 1000,
                    }),
                });
                break;
            case $"/api/files/{FileId}":
                await Json(context, Metadata());
                break;
            case $"/api/files/{FileId}/content":
                await Content(context, entry);
                break;
            case $"/api/files/{FileId}/previews":
                await Json(context, new JsonObject {
                    ["previewId"] = "none", ["state"] = "failed", ["images"] = null, ["loudness"] = null,
                });
                break;
            case $"/api/files/{FileId}/chat": {
                // A message every 2 s in bins of 5 s.
                var heatmap = new JsonArray();
                for (var bin = 0; bin < DurationSeconds / 5; bin++) heatmap.Add(bin % 2 == 0 ? 3 : 2);
                await Json(context, new JsonObject { ["state"] = "ready", ["heatmap"] = heatmap });
                break;
            }
            case $"/api/files/{FileId}/chat/messages":
                await Json(context, Messages(long.Parse(request.Query["fromMs"]!), long.Parse(request.Query["toMs"]!)));
                break;
            case "/api/sync":
                await Json(context, Sync(await Body(request)));
                break;
            default:
                await Error(context, 404);
                break;
        }
    }

    JsonObject Grant() {
        var access = Convert.ToHexString(RandomNumberGenerator.GetBytes(32));
        var refresh = Convert.ToHexString(RandomNumberGenerator.GetBytes(32));
        lock (_lock) {
            _access.Add(access);
            _refresh.Add(refresh);
        }
        return new JsonObject {
            ["accessToken"] = access, ["expiresInSeconds"] = 900, ["refreshToken"] = refresh, ["deviceId"] = DeviceId,
        };
    }

    JsonObject Metadata() => new() {
        ["fileId"] = FileId, ["itemId"] = ItemId, ["rootId"] = RootId, ["folder"] = "", ["name"] = FileName,
        ["sizeBytes"] = _size, ["durationMs"] = DurationSeconds * 1000, ["container"] = "mpegts",
        ["video"] = new JsonObject {
            ["index"] = 0, ["codec"] = "h264", ["width"] = 640, ["height"] = 360,
            ["pixelFormat"] = "yuv420p", ["frameRate"] = "30/1",
        },
        ["audioTracks"] = new JsonArray(new JsonObject {
            ["index"] = 1, ["codec"] = "aac", ["language"] = null, ["title"] = null, ["default"] = false,
            ["forced"] = false, ["channels"] = 1, ["sampleRate"] = 48000,
        }),
        ["subtitleTracks"] = new JsonArray(), ["chapters"] = new JsonArray(), ["smallerCopyBytes"] = null,
    };

    static JsonArray Messages(long from, long to) {
        var result = new JsonArray();
        for (var second = (from + 1999) / 2000 * 2; second * 1000 < to && second <= DurationSeconds; second += 2) {
            result.Add(new JsonObject {
                ["id"] = $"message-{second}", ["positionMs"] = second * 1000, ["login"] = "viewer",
                ["displayName"] = "Viewer", ["colour"] = null, ["badges"] = new JsonArray(),
                ["pieces"] = new JsonArray(new JsonObject { ["text"] = $"mark {second}", ["image"] = null }),
                ["replyParent"] = null, ["deleted"] = false,
            });
        }
        return result;
    }

    JsonObject Sync(JsonNode body) {
        lock (_lock) {
            var ignored = new JsonArray();
            var changes = body["changes"]!.AsArray();
            for (var i = 0; i < changes.Count; i++) {
                var change = changes[i]!;
                var type = (string?)change["type"];
                if ((string?)change["itemId"] != ItemId || type is not ("position" or "range")) {
                    ignored.Add(new JsonObject { ["index"] = i, ["reason"] = "invalid" });
                    continue;
                }
                var at = (long)change["at"]!;
                if (type == "position") {
                    if (_position is { } old && at < old.At) continue;
                    _position = ((long)change["positionMs"]!, at, DateTime.UtcNow);
                } else if ((string?)change["kind"] == "played") {
                    Played((long)change["startMs"]!, (long)change["endMs"]!, at);
                }
                _cursor++;
            }
            var items = new JsonArray();
            if ((long)body["since"]! < _cursor) items.Add(Item());
            return new JsonObject {
                ["serverTime"] = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(), ["cursor"] = _cursor, ["more"] = false,
                ["items"] = items, ["bookmarks"] = new JsonArray(), ["seriesTrackPrefs"] = new JsonArray(),
                ["trackPrefs"] = new JsonArray(), ["ignored"] = ignored,
            };
        }
    }

    /// Keeps the ranges sorted and without overlaps.
    void Played(long start, long end, long at) {
        foreach (var range in _ranges.Where(r => r.Start <= end && r.End >= start).ToList()) {
            _ranges.Remove(range);
            (start, end, at) = (Math.Min(start, range.Start), Math.Max(end, range.End), Math.Max(at, range.At));
        }
        _ranges.Add((start, end, at));
        _ranges.Sort();
    }

    JsonObject Item() {
        var ranges = new JsonArray();
        foreach (var (start, end, at) in _ranges) {
            ranges.Add(new JsonObject { ["startMs"] = start, ["endMs"] = end, ["kind"] = "played", ["at"] = at });
        }
        return new JsonObject {
            ["itemId"] = ItemId, ["name"] = "acceptance", ["rootId"] = RootId, ["folder"] = "", ["kind"] = "stream",
            ["file"] = new JsonObject { ["fileId"] = FileId, ["name"] = FileName, ["sizeBytes"] = _size },
            ["durationMs"] = DurationSeconds * 1000,
            ["position"] = _position is { } p
                ? new JsonObject { ["positionMs"] = p.Ms, ["at"] = p.At, ["deviceId"] = DeviceId }
                : null,
            ["watched"] = false, ["markedWatchedAt"] = null, ["markedUnwatchedAt"] = null, ["ranges"] = ranges,
        };
    }

    async Task Content(HttpContext context, Request entry) {
        var response = context.Response;
        response.Headers.AcceptRanges = "bytes";
        response.Headers.ETag = "\"generated\"";
        response.ContentType = "application/octet-stream";
        long start = 0, end = _size - 1;
        if (HttpMethods.IsHead(context.Request.Method)) {
            response.ContentLength = _size;
            return;
        }
        int delay;
        lock (_lock) {
            _contentRequests++;
            // What a request to the slow storage behind the real server takes.
            delay = _random.Next(500, 1001);
            _delays.Add(delay);
        }
        var match = Regex.Match(context.Request.Headers.Range.ToString(), @"^bytes=(\d+)-(\d*)$");
        lock (_lock) {
            entry.Offset = match.Success ? long.Parse(match.Groups[1].Value) : 0;
            entry.Length = (match.Success && match.Groups[2].Length > 0 ? long.Parse(match.Groups[2].Value) + 1 : _size) - entry.Offset;
        }
        try {
            var held = Stopwatch.StartNew();
            await Task.Delay(delay, context.RequestAborted);
            lock (_lock) entry.Delay = held.ElapsedMilliseconds;
            if (match.Success) {
                start = long.Parse(match.Groups[1].Value);
                if (match.Groups[2].Length > 0) end = Math.Min(end, long.Parse(match.Groups[2].Value));
                if (start >= _size || end < start) {
                    response.Headers.ContentRange = $"bytes */{_size}";
                    await Error(context, 416);
                    return;
                }
                response.StatusCode = 206;
                response.Headers.ContentRange = $"bytes {start}-{end}/{_size}";
            }
            response.ContentLength = end - start + 1;
            await using var file = File.OpenRead(_media);
            file.Position = start;
            var buffer = new byte[64 * 1024];
            var clock = Stopwatch.StartNew();
            for (long sent = 0; sent < response.ContentLength;) {
                var read = await file.ReadAsync(
                    buffer.AsMemory(0, (int)Math.Min(buffer.Length, response.ContentLength.Value - sent)), context.RequestAborted);
                if (read == 0) throw new EndOfStreamException();
                await response.Body.WriteAsync(buffer.AsMemory(0, read), context.RequestAborted);
                sent += read;
                lock (_lock) entry.Sent = sent;
                var ahead = sent * 1000 / BytesPerSecond - clock.ElapsedMilliseconds;
                if (ahead > 0) await Task.Delay((int)ahead, context.RequestAborted);
            }
        } catch (Exception error) when (error is OperationCanceledException or IOException && context.RequestAborted.IsCancellationRequested) {
            // The player hangs up at every seek.
        }
    }

    static async Task<JsonNode> Body(HttpRequest request) =>
        await JsonNode.ParseAsync(request.Body) ?? throw new InvalidDataException("Empty body");

    static Task Json(HttpContext context, JsonNode body) {
        context.Response.ContentType = "application/json; charset=utf-8";
        return context.Response.WriteAsync(body.ToJsonString());
    }

    static Task Error(HttpContext context, int status) {
        context.Response.StatusCode = status;
        return Json(context, new JsonObject {
            ["error"] = new JsonObject { ["code"] = $"http_{status}", ["message"] = "Refused by the stand-in" },
        });
    }
}
