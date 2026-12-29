# Windows acceptance check

Runs one published nightly on a throwaway GitHub-hosted Windows machine and measures playback, chat, saved progress and picture-in-picture. It is a one-off check started by a pull request that changes these files. It takes no part in releases and can be deleted after use.

- `media.sh` makes a one-hour H.264/AAC `.ts` whose picture shows the time in a form that `Desktop.cs` can read from the screen.
- `verify-release.mjs` checks the signature of `update.json` and the hash of the installer package. The portable archive is not signed itself, so `Program.cs` runs only files from it that equal those in the signed package.
- `Server.cs` stands in for the server, which needs Linux. It listens on loopback, holds back every range request by 0.5 to 1 s and keeps a throwaway account in memory.
- `Test.cs` uses real mouse and keyboard input and reports each check as passed, failed, inconclusive or not run. The job is green only if all passed. Nothing recorded from the screen is stored or uploaded.

The published nightly is pinned in the workflow. Only the three newest nightlies are kept, so the download fails once it is pruned.
