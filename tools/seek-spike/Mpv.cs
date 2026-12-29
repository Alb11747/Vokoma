using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;

namespace SeekSpike;

/// <summary>The few calls of libmpv's client API that the spike needs.</summary>
sealed class Mpv : IDisposable {
    const string Library = "libmpv-2";
    public const int EndFile = 7, FileLoaded = 8, Seek = 20, PlaybackRestart = 21;
    const int LogMessage = 2;

    [StructLayout(LayoutKind.Sequential)]
    struct Event { public int Id; public int Error; public ulong Reply; public IntPtr Data; }

    [StructLayout(LayoutKind.Sequential)]
    struct Log { public IntPtr Prefix, Level, Text; public int Number; }

    [DllImport(Library)] static extern uint mpv_client_api_version();
    [DllImport(Library)] static extern IntPtr mpv_create();
    [DllImport(Library)] static extern int mpv_initialize(IntPtr mpv);
    [DllImport(Library)] static extern void mpv_terminate_destroy(IntPtr mpv);
    [DllImport(Library)] static extern void mpv_free(IntPtr data);
    [DllImport(Library)] static extern int mpv_set_property_string(IntPtr mpv, [MarshalAs(UnmanagedType.LPUTF8Str)] string name, [MarshalAs(UnmanagedType.LPUTF8Str)] string value);
    [DllImport(Library)] static extern IntPtr mpv_get_property_string(IntPtr mpv, [MarshalAs(UnmanagedType.LPUTF8Str)] string name);
    [DllImport(Library)] static extern int mpv_command(IntPtr mpv, IntPtr[] arguments);
    [DllImport(Library)] static extern IntPtr mpv_wait_event(IntPtr mpv, double seconds);
    [DllImport(Library)] static extern int mpv_request_log_messages(IntPtr mpv, [MarshalAs(UnmanagedType.LPUTF8Str)] string level);

    public static void Use(string folder) => NativeLibrary.SetDllImportResolver(typeof(Mpv).Assembly, (name, _, _) =>
        name == Library ? NativeLibrary.Load(Path.Combine(folder, "libmpv-2.dll")) : IntPtr.Zero);

    public static string ApiVersion { get { var v = mpv_client_api_version(); return $"{v >> 16}.{v & 0xffff}"; } }

    readonly IntPtr _mpv;

    /// How often mpv said that it seeks inside its cache.
    public int CacheSeeks { get; private set; }

    /// The settings of media_kit 1.2.6 that matter here, without output devices.
    public Mpv(string cacheFolder) {
        _mpv = mpv_create();
        if (_mpv == IntPtr.Zero) throw new InvalidOperationException("mpv_create failed");
        foreach (var (name, value) in new Dictionary<string, string> {
            ["vo"] = "null", ["ao"] = "null", ["idle"] = "yes", ["pause"] = "yes", ["keep-open"] = "yes",
            ["network-timeout"] = "5", ["cache"] = "yes", ["cache-on-disk"] = "yes", ["demuxer-cache-dir"] = cacheFolder,
            ["demuxer-max-bytes"] = "33554432", ["demuxer-max-back-bytes"] = "33554432",
            ["hr-seek"] = "yes", ["hr-seek-framedrop"] = "no", ["screenshot-format"] = "png",
        }) Set(name, value);
        Check(mpv_initialize(_mpv), "initialize");
        Check(mpv_request_log_messages(_mpv, "v"), "log");
    }

    public void Dispose() => mpv_terminate_destroy(_mpv);

    static void Check(int result, string what) {
        if (result < 0) throw new InvalidOperationException($"mpv refused {what} ({result})");
    }

    public void Set(string name, string value) => Check(mpv_set_property_string(_mpv, name, value), name);

    public string? Get(string name) {
        var text = mpv_get_property_string(_mpv, name);
        if (text == IntPtr.Zero) return null;
        try {
            return Marshal.PtrToStringUTF8(text);
        } finally {
            mpv_free(text);
        }
    }

    public void Command(params string[] arguments) {
        var native = new IntPtr[arguments.Length + 1];
        try {
            for (var i = 0; i < arguments.Length; i++) native[i] = Marshal.StringToCoTaskMemUTF8(arguments[i]);
            Check(mpv_command(_mpv, native), arguments[0]);
        } finally {
            foreach (var text in native) Marshal.FreeCoTaskMem(text);
        }
    }

    /// Waits for an event; the ones before it are dropped.
    public void Wait(int id, double seconds = 90) {
        var clock = Stopwatch.StartNew();
        while (clock.Elapsed.TotalSeconds < seconds) {
            var got = Next(0.05);
            if (got == id) return;
            if (got == EndFile) throw new InvalidOperationException("The file ended or could not be opened");
        }
        throw new TimeoutException($"mpv event {id} did not come");
    }

    public void Drain() {
        while (Next(0) != 0) { }
    }

    int Next(double seconds) {
        var e = Marshal.PtrToStructure<Event>(mpv_wait_event(_mpv, seconds));
        if (e.Id == LogMessage) {
            // Only counted. Other lines can hold request headers.
            var text = Marshal.PtrToStringUTF8(Marshal.PtrToStructure<Log>(e.Data).Text) ?? "";
            if (text.Contains("using this range for in-cache seek")) CacheSeeks++;
        }
        return e.Id;
    }
}
