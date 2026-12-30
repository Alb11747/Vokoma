using System;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Security.Cryptography;

namespace Acceptance;

static class Program {
    static int Main(string[] args) {
        // The test signs in, moves the mouse and types. The app keeps its session
        // in the Windows account that runs it.
        if (Environment.GetEnvironmentVariable("GITHUB_ACTIONS") != "true" ||
            Environment.GetEnvironmentVariable("RUNNER_ENVIRONMENT") != "github-hosted") {
            Console.Error.WriteLine("This runs only on a disposable GitHub-hosted runner.");
            return 2;
        }
        switch (args) {
            case ["extract", var portable, var package, var target]:
                Extract(portable, package, target);
                return 0;
            case ["run", var app, var media]:
                return new Test(app, media).Run();
            default:
                Console.Error.WriteLine("extract <portable.zip> <package.nupkg> <target> | run <app> <media>");
                return 2;
        }
    }

    /// The release signs only the installer package. The portable archive holds the
    /// same files, so each one must equal its twin there before any is written.
    /// The stubs around them have no twin and are left out.
    static void Extract(string portable, string package, string target) {
        const string app = "current/", twin = "lib/app/";
        using var zip = ZipFile.OpenRead(portable);
        using var signed = ZipFile.OpenRead(package);
        var files = zip.Entries.Where(e => e.FullName.StartsWith(app) && !e.FullName.EndsWith('/')).ToList();
        if (files.All(e => e.FullName != app + "vokoma.exe")) throw new InvalidDataException("No app in the archive");
        foreach (var file in files) {
            var original = signed.GetEntry(twin + file.FullName[app.Length..]);
            if (original == null || !Hash(original).SequenceEqual(Hash(file))) {
                throw new InvalidDataException($"{file.FullName} is not the file of the signed package");
            }
        }
        var root = Path.GetFullPath(target) + Path.DirectorySeparatorChar;
        foreach (var file in files) {
            var path = Path.GetFullPath(Path.Combine(root, file.FullName[app.Length..]));
            if (!path.StartsWith(root)) throw new InvalidDataException("Path outside the target");
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            file.ExtractToFile(path);
        }
        Console.WriteLine($"{files.Count} files equal the signed package and were extracted");
    }

    static byte[] Hash(ZipArchiveEntry entry) {
        using var stream = entry.Open();
        return SHA256.HashData(stream);
    }
}
