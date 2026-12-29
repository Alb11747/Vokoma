# Windows acceptance check

Runs one published nightly on a throwaway GitHub-hosted Windows machine and measures playback, chat, saved progress and picture-in-picture. It is a regression check that takes no part in publishing: a failure shows up only here.

It runs after each successful release from `main` and checks the nightly built from that commit. A manual start checks the given nightly or the newest one. A pull request that changes these files checks the nightly named in the workflow, so that timings can be compared, or the newest once that one is gone.

- `select-release.mjs` chooses the nightly from GitHub's public releases.
- `media.sh` makes a one-hour H.264/AAC `.ts` whose picture shows the time in a form that `Desktop.cs` can read from the screen.
- `verify-release.mjs` checks the signature of `update.json` and the hash of the installer package. The portable archive is not signed itself, so `Program.cs` runs only files from it that equal those in the signed package.
- `Server.cs` stands in for the server, which needs Linux. It listens on loopback, holds back every range request by 0.5 to 1 s and keeps a throwaway account in memory.
- `Test.cs` uses real mouse and keyboard input and reports each check as passed, failed, inconclusive or not run. The job is green only if all passed. Nothing recorded from the screen is stored or uploaded. The report also lists when each request of a start, seek or resume arrived, how long it was held back and what was sent, under general names only.

The workflow also blocks every connection of the app except to loopback. Only the three newest nightlies are kept, so repeating an old run fails once its nightly is gone.
