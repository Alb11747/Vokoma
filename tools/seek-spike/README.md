# Direct seek spike

A temporary experiment, not part of the app. It asks whether the libmpv in a published nightly can jump to a byte position in a remote `.ts` file and then seek exactly inside its own cache, without the many reads of FFmpeg's time search.

`media.sh` generates three files whose picture shows the frame number. `Spike.cs` plays them through the stand-in server of the Windows acceptance check, with the same delays, and compares both ways of seeking by the frame shown, the cached range and the requests that arrived. Delete this folder and its workflow once the decision is made.
