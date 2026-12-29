package app.vokoma

import org.json.JSONObject
import java.io.IOException

// Asks the server for smaller copies and tells it which ones it can forget.
class Copies(private val api: ServerApi) {
    /** Reports what is waiting, then asks about every copy that is not in [asked]. [lock] guards [queue]. */
    fun talk(queue: DownloadQueue, asked: MutableSet<JSONObject>, lock: Any, automatic: Boolean = false, locked: (() -> Unit) -> Unit) {
        while (true) {
            val report = synchronized(lock) { queue.report(automatic) } ?: break
            // Ask for nothing before the server knows this. A cancellation that
            // arrives late would delete a new request for the same copy.
            if (!tell(report)) return
            locked { queue.reported(report) }
        }
        for (row in synchronized(lock) { queue.toPrepare(automatic).filterNot(queue::awaitingReport) }) {
            if (asked.none { it === row }) {
                asked.add(row)
                ask(row, queue, locked)
            }
        }
    }

    /** Asks about [row] and passes the answer to [queue]. Throws only for a lost session or network. */
    fun ask(row: JSONObject, queue: DownloadQueue, locked: (() -> Unit) -> Unit) {
        val copyId = row.optString("copyId")
        val answer = try {
            val known = if (copyId.isEmpty()) null else api.call("GET", "copies", copyId)
            if (known?.status == 404) locked { queue.forgotten(row) }
            if (known == null || known.status == 404) api.call("POST", "files", row.getString("id"), "copy") else known
        } catch (e: IOException) {
            null
        }
        val code = answer?.body?.optJSONObject("error")?.optString("code")
        locked {
            when {
                answer?.status == 200 -> queue.answered(row, answer.body!!, System.currentTimeMillis())
                code == "copies_unavailable" -> queue.unavailable(row, System.currentTimeMillis())
                code == "copy_not_offered" -> queue.refused(row, "No smaller copy can be made of this recording.")
                answer?.status == 404 -> queue.refused(row, "This recording is no longer on the server.")
                answer?.status == 422 -> queue.refused(row, "The server cannot read this recording.")
                else -> queue.answered(row, null, System.currentTimeMillis())
            }
        }
    }

    /** False if the server could not be told. */
    fun tell(report: JSONObject): Boolean {
        val id = report.getString("copyId")
        return try {
            val answer = if (report.getBoolean("saved")) api.call("POST", "copies", id, "saved") else api.call("DELETE", "copies", id)
            // 404: it is gone already.
            answer.status in listOf(200, 204, 404)
        } catch (e: IOException) {
            false
        }
    }
}
