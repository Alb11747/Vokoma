package app.vokoma

import org.json.JSONObject
import java.io.File
import java.io.IOException
import java.net.URL

/** Downloads [url] with a known size to a file, like [Transfer]. */
typealias Fetch = (row: JSONObject, url: URL, size: Long, destination: File) -> Unit

// Gets the images for the seek bar and the loudness of downloads. The server
// makes them when it is asked for the first time, which takes minutes.
class Previews(private val api: ServerApi, private val fetch: Fetch) {
    /**
     * Asks about every download without them that is not in [asked]. [lock] guards
     * [queue]. Throws only if the session is lost or the job has to end.
     */
    fun talk(queue: DownloadQueue, asked: MutableSet<JSONObject>, lock: Any, automatic: Boolean = false, locked: (() -> Unit) -> Unit) {
        while (true) {
            val row = synchronized(lock) {
                queue.withoutPreviews(System.currentTimeMillis(), automatic).firstOrNull { row -> asked.none { it === row } }
            } ?: return
            asked.add(row)
            val answer = try {
                api.call("POST", "files", row.getString("id"), "previews")
            } catch (e: IOException) {
                null
            }
            // Out of reach. Ask in the next run.
            if (answer == null || answer.status >= 500) return
            val images = answer.body?.optJSONObject("images")
            var plan: File? = null
            locked { plan = queue.previews(row, answer.body.takeIf { answer.status == 200 }, System.currentTimeMillis()) }
            val destination = plan ?: continue
            val url = api.url("previews", answer.body!!.getString("previewId"), "content")
            // A blocked read can fail after Android stops the job. Persist the
            // retry before checking the job lease, unless the file is gone.
            fun interrupted(): Boolean = synchronized(lock) {
                if (!queue.wants(row, destination)) return@synchronized false
                queue.previewsInterrupted(row)
                true
            }
            try {
                fetch(row, url, images!!.getLong("sizeBytes"), destination)
            } catch (e: Stopped) {
                if (interrupted()) throw e
                continue
            } catch (e: DownloadError) {
                // For example removed on the server in this moment. Ask tomorrow.
                continue
            } catch (e: IOException) {
                val wanted = interrupted()
                // Propagate cancellation, but let a live job continue with videos.
                locked {}
                if (!wanted) continue
                return
            }
            // The rename already succeeded. Record it even if Android stopped
            // this job, then honor cancellation before asking for another file.
            synchronized(lock) { queue.previewsSaved(row, destination) }
            locked {}
        }
    }
}
