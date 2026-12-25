package app.vokoma

import org.json.JSONObject
import java.net.URL

// Small JSON requests to the server from the background job.
class ServerApi(private val server: String, private val connect: Connect, private val authorize: (String?) -> String) {
    class Answer(val status: Int, val body: JSONObject?)

    // The ids are the server's own and need no encoding.
    fun url(vararg path: String) = URL(server.trimEnd('/') + "/api/" + path.joinToString("/"))

    /** Throws only for a lost session or network. */
    fun call(method: String, vararg path: String): Answer {
        val url = url(*path)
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
