package app.vokoma

import java.io.File
import java.io.IOException
import java.io.RandomAccessFile
import java.net.URL

class Stopped : Exception()
class ContentUnavailable : IOException("Content temporarily unavailable")
open class DownloadError(message: String) : Exception(message)
class Gone : DownloadError("No longer on the server")

// The sidecar describes the bytes on disk, not a possibly stale progress
// checkpoint. Discard unvalidated partials from older servers on reconnect.
class Transfer(
    private val url: URL,
    private val total: Long,
    private val destination: File,
    private val connect: Connect,
    private val authorize: (String?) -> String,
    private val guard: (() -> Unit) -> Unit,
    private val progress: (Long) -> Unit,
) {
    fun run() {
        val part = File("$destination.part")
        val validator = File("$destination.etag")
        var offset = part.length()
        val saved = if (validator.exists()) validator.readText() else ""
        if (!saved.matches(Regex("\"[a-f0-9]{64}\"")) || offset >= total) offset = 0
        var token = authorize(null)
        var refreshed = false
        while (true) {
            val request = connection(url, connect)
            try {
                request.setRequestProperty("Authorization", "Bearer $token")
                request.setRequestProperty("Accept-Encoding", "identity")
                if (offset > 0) {
                    request.setRequestProperty("Range", "bytes=$offset-")
                    request.setRequestProperty("If-Range", saved)
                }
                val status = request.responseCode
                val tag = request.getHeaderField("ETag").orEmpty()
                when {
                    status == 401 && !refreshed -> {
                        refreshed = true
                        token = authorize(token)
                        continue
                    }
                    status == 416 && offset > 0 -> {
                        offset = 0
                        continue
                    }
                    status == 200 -> offset = 0
                    status == 206 && offset > 0 -> {
                        if (tag != saved || request.getHeaderField("Content-Range") !=
                            "bytes $offset-${total - 1}/$total") throw DownloadError("Invalid resume response")
                    }
                    status == 404 -> throw Gone()
                    status == 503 -> throw ContentUnavailable()
                    status in 400..499 && status !in listOf(401, 408, 429) ->
                        throw DownloadError("Server returned HTTP $status")
                    else -> throw IOException("Temporary HTTP failure ($status)")
                }
                if (request.getHeaderField("Content-Length")?.toLongOrNull() != total - offset) throw DownloadError("Size changed. Queue again")
                request.inputStream.use { input ->
                    // Opening a file can create it. Serialize that with removal
                    // so cancelling cannot leave an orphaned partial.
                    lateinit var handle: RandomAccessFile
                    guard { handle = RandomAccessFile(part, "rw") }
                    handle.use { output ->
                        guard {
                            if (offset == 0L) {
                                output.setLength(0)
                                validator.writeText(tag)
                            }
                        }
                        output.seek(offset)
                        val buffer = ByteArray(128 * 1024)
                        while (true) {
                            guard {}
                            val n = input.read(buffer)
                            if (n == -1) break
                            if (offset + n > total) throw DownloadError("Unexpected file length")
                            guard { output.write(buffer, 0, n) }
                            offset += n
                            progress(offset)
                        }
                        if (output.length() != total || offset != total) throw IOException("Incomplete response")
                        output.fd.sync()
                    }
                }
                guard {
                    if (validator.exists() && !validator.delete()) throw IOException("Cannot clear validator")
                    check(part.renameTo(destination))
                }
                return
            } finally {
                request.disconnect()
            }
        }
    }
}
