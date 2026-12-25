package app.vokoma

import org.json.JSONObject
import java.io.IOException
import java.net.URL

// Asks the server for smaller copies and tells it which ones it can forget.
class Copies(private val server: String, private val connect: Connect, private val authorize: (String?) -> String) {
    private class Answer(val status: Int, val body: JSONObject?)

    /** Reports what is waiting, then asks about every copy that is not in [asked]. [lock] guards [queue]. */
    fun talk(queue: DownloadQueue, asked: MutableSet<JSONObject>, lock: Any, locked: (() -> Unit) -> Unit) {
        while (true) {
            val report = synchronized(lock) { queue.report() } ?: break
            // Ask for nothing before the server knows this. A cancellation that
            // arrives late would delete a new request for the same copy.
            if (!tell(report)) return
            locked { queue.reported(report) }
        }
        for (row in synchronized(lock) { queue.toPrepare() }) {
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
            val known = if (copyId.isEmpty()) null else call("GET", "copies", copyId)
            if (known?.status == 404) locked { queue.forgotten(row) }
            if (known == null || known.status == 404) call("POST", "files", row.getString("id"), "copy") else known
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
            val answer = if (report.getBoolean("saved")) call("POST", "copies", id, "saved") else call("DELETE", "copies", id)
            // 404: it is gone already.
            answer.status in listOf(200, 204, 404)
        } catch (e: IOException) {
            false
        }
    }

    // The ids are the server's own and need no encoding.
    private fun call(method: String, vararg path: String): Answer {
        val url = URL(server.trimEnd('/') + "/api/" + path.joinToString("/"))
        var rejected: String? = null
        while (true) {
            val token = authorize(rejected)
            val request = connection(url, connect)
            try {
                request.requestMethod = method
                request.setRequestProperty("Authorization", "Bearer $token")
                // Without a body, Android would label a DELETE as a form, which
                // the server refuses.
                if (method != "GET") {
                    request.doOutput = true
                    request.setRequestProperty("Content-Type", "application/json")
                    request.outputStream.use { it.write("{}".toByteArray()) }
                }
                val status = request.responseCode
                if (status == 401 && rejected == null) {
                    rejected = token
                    continue
                }
                val stream = if (status < 400) request.inputStream else request.errorStream
                val text = stream?.bufferedReader()?.use { it.readText() }.orEmpty()
                // A proxy in front of the server can answer with a page.
                return Answer(status, runCatching { JSONObject(text) }.getOrNull())
            } finally {
                request.disconnect()
            }
        }
    }
}
