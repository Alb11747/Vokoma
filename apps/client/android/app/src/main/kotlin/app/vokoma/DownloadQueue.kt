package app.vokoma

import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.UUID

const val GB = 1000000000L
private const val DAY = 24 * 60 * 60 * 1000L

fun allowed(wifiOnly: Boolean, wifi: Boolean, cellular: Boolean, unmetered: Boolean) =
    !wifiOnly || (wifi && !cellular && unmetered)

// A row with "copy" is a smaller copy that the server makes first. Until it is
// "ready", its size is an estimate and "server" is the server's last answer.
//
// "previews" is the server's answer about the images for the seek bar and the
// loudness, without the images if they are not saved. The images are beside the
// video with ".jpgs" added to its name, and "previewBytes" long. Without
// "previewsDone", the server is asked again: soon while "previewsWait" is set,
// otherwise after a day. Downloads of older versions get theirs that way, too.
//
// Commands and worker checkpoints share one monitor. "Active" is a lease,
// never durable state. After process death the next job finds queued work.
class DownloadQueue(
    val data: JSONObject,
    private val internal: File,
    private val card: () -> File?,
    private val isCurrent: (DownloadQueue) -> Boolean,
    private val persist: (String) -> Unit,
) {
    val wifi get() = data.optBoolean("wifi", true)
    // Rows from older clients, including folder opt-ins, retain the global policy.
    fun wifiOnly(automatic: Boolean) = automatic || wifi
    private val budget get() = data.optLong("budget", 20) * GB
    private val items = data.optJSONArray("items") ?: JSONArray().also { data.put("items", it) }
    // What the server has yet to hear about copies: saved here, or not wanted
    // any more. It can be out of reach when that happens.
    private val reports = data.optJSONArray("reports") ?: JSONArray().also { data.put("reports", it) }
    private val rows get() = (0 until items.length()).map { items.getJSONObject(it) }
    private val reserved get() = rows.sumOf { it.getLong("size") + it.optLong("previewBytes") }
    private val location get() = if (data.optBoolean("sd")) card() else internal
    var active: JSONObject? = null
        private set

    fun next(deferred: Set<JSONObject> = emptySet(), automatic: Boolean = false) = rows.firstOrNull {
        it.optBoolean("automatic") == automatic && it !in deferred && it.getString("status") == "queued" && !unprepared(it)
    }
    private fun unprepared(row: JSONObject) = row.optBoolean("copy") && !row.optBoolean("ready")
    fun toPrepare(automatic: Boolean = false) = rows.filter {
        it.optBoolean("automatic") == automatic && it.getString("status") == "queued" && unprepared(it)
    }

    private val pendingReports get() = (0 until reports.length()).map { reports.getJSONObject(it) }
    fun report(automatic: Boolean = false) = pendingReports.firstOrNull { it.optBoolean("automatic") == automatic }
    // Don't let a late cancellation delete a fresh request for the same file
    // from the other job. Older reports have no file id, so drain them first.
    fun awaitingReport(row: JSONObject) = pendingReports.any {
        !it.has("fileId") || it.getString("fileId") == row.getString("id")
    }
    fun reported(report: JSONObject) {
        val index = pendingReports.indexOfFirst { it === report }
        if (index < 0) return
        reports.remove(index)
        persist(data.toString())
    }
    private fun tell(row: JSONObject, saved: Boolean, copyId: String? = null) {
        if (copyId == null && !row.has("copyId")) return
        reports.put(JSONObject().put("copyId", copyId ?: row.getString("copyId")).put("saved", saved)
            .put("fileId", row.getString("id")).put("automatic", row.optBoolean("automatic")))
    }
    /** Something the server must be asked or told, now or later. */
    fun waitsForServer(automatic: Boolean) = report(automatic) != null || toPrepare(automatic).isNotEmpty() ||
        rows.any { it.optBoolean("automatic") == automatic && lacksPreviews(it) && it.optBoolean("previewsWait") }

    private fun lacksPreviews(row: JSONObject) = !row.optBoolean("previewsDone") &&
        row.getString("status") !in listOf("paused", "failed") && availableFile(row) != null
    fun withoutPreviews(now: Long, automatic: Boolean = false) = rows.filter {
        it.optBoolean("automatic") == automatic && lacksPreviews(it) &&
            (it.optBoolean("previewsWait") || now - it.optLong("previewsAskedAt") !in 0 until DAY)
    }

    /**
     * Keeps the server's answer about the previews of [row], or null if it has
     * none. Returns where to save the images, if there are any.
     */
    fun previews(row: JSONObject, answer: JSONObject?, now: Long): File? {
        if (rows.none { it === row }) return null
        row.put("previewsAskedAt", now)
        val state = answer?.optString("state")
        row.put("previewsWait", state == "queued" || state == "running")
        var destination: File? = null
        if (state == "ready") {
            val images = answer.optJSONObject("images")
            // The loudness counts in any case, the images once they are here.
            row.put("previews", JSONObject(answer.toString()).put("images", JSONObject.NULL))
            if (images == null) {
                row.put("previewsDone", true)
            } else if (reserved - row.optLong("previewBytes") + images.getLong("sizeBytes") <= budget) {
                row.put("previewBytes", images.getLong("sizeBytes")).put("images", images)
                destination = availableFile(row)?.let(::imagesOf)
            }
        }
        persist(data.toString())
        return destination
    }

    fun previewsSaved(row: JSONObject, destination: File) {
        if (!isCurrent(this) || !wants(row, destination) || !row.has("images")) return
        row.getJSONObject("previews").put("images", row.remove("images"))
        row.put("previewsDone", true)
        persist(data.toString())
    }

    fun previewsInterrupted(row: JSONObject) {
        if (!isCurrent(this)) return
        row.put("previewsWait", true)
        persist(data.toString())
    }

    /** Whether [row] still wants what is loaded to [destination]. */
    fun wants(row: JSONObject, destination: File) =
        rows.any { it === row } && availableFile(row)?.let(::imagesOf) == destination

    fun claim(deferred: Set<JSONObject> = emptySet(), automatic: Boolean = false) =
        next(deferred, automatic)?.also { active = it }
    fun release(row: JSONObject) { if (active === row) active = null }
    fun finish(row: JSONObject, error: String? = null) {
        if (active !== row || !isCurrent(this)) return
        active = null
        row.put("status", if (error == null) "completed" else "failed").put("error", error)
        if (error == null) tell(row, saved = true)
        persist(data.toString())
    }

    /** The server's answer about the copy of [row], or null if it could not be asked. */
    fun answered(row: JSONObject, answer: JSONObject?, now: Long) {
        if (!isCurrent(this)) return
        // Cancelled, paused or exchanged for the original in the meantime.
        if (rows.none { it === row } || row.getString("status") != "queued" || !unprepared(row)) {
            if (answer != null && row.optString("copyId") != answer.getString("copyId")) {
                tell(row, saved = false, copyId = answer.getString("copyId"))
                persist(data.toString())
            }
            return
        }
        if (answer == null) {
            row.put("unreachable", true)
        } else {
            row.remove("unreachable")
            row.put("copyId", answer.getString("copyId")).put("server", answer).put("askedAt", now)
            when (answer.getString("state")) {
                "ready" -> {
                    val size = answer.getLong("sizeBytes")
                    val others = reserved - row.getLong("size")
                    row.put("size", size)
                    if (others + size > budget) {
                        fail(row, "The smaller copy is ready, but does not fit your budget. Raise the budget, then retry.")
                    } else {
                        row.put("ready", true)
                    }
                }
                "failed" -> {
                    // A retry must ask for a new copy.
                    row.remove("copyId")
                    fail(row, answer.optString("error"))
                }
            }
        }
        persist(data.toString())
    }

    /** The server does not know the copy (any more). */
    fun forgotten(row: JSONObject) {
        row.remove("copyId")
        row.remove("server")
        row.put("ready", false)
        persist(data.toString())
    }

    /** No smaller copy can be made of [row]. The original waits for the user's yes: it is much larger. */
    fun refused(row: JSONObject, error: String) {
        if (rows.none { it === row } || !unprepared(row)) return
        fail(row, error)
        persist(data.toString())
    }

    /** The server cannot make any copies now, for example without its graphics chip. */
    fun unavailable(row: JSONObject, now: Long) {
        if (rows.none { it === row } || !unprepared(row)) return
        row.remove("unreachable")
        row.put("server", JSONObject().put("state", "queued").put("ahead", 0).put("waitingFor", "encoder")).put("askedAt", now)
        persist(data.toString())
    }

    private fun fail(row: JSONObject, error: String) = row.put("status", "failed").put("error", error)
    private fun fitsAsOriginal(row: JSONObject) = reserved - row.getLong("size") + row.getLong("original") <= budget
    private fun useOriginal(row: JSONObject) {
        val dest = file(row)
        delete(dest)
        for (key in listOf("copy", "ready", "copyId", "server", "askedAt", "unreachable", "error",
            "previews", "previewsDone", "previewsWait", "previewsAskedAt", "previewBytes", "images")) row.remove(key)
        row.put("size", row.getLong("original")).put("status", "queued")
            .put("filename", dest.nameWithoutExtension + "." + extension(row))
    }

    private fun extension(row: JSONObject) = if (row.optBoolean("copy")) "mkv"
        else row.getString("name").substringAfterLast('.').takeIf { it.matches(Regex("[A-Za-z0-9]+")) } ?: "media"

    private fun delete(dest: File) {
        val files = listOf(dest, imagesOf(dest)).flatMap { listOf(it, File("$it.part"), File("$it.etag")) }
        for (f in files) {
            if (f.exists() && !f.delete()) throw DownloadError("Could not remove local copy")
        }
    }

    private fun imagesOf(video: File) = File("$video.jpgs")

    fun file(row: JSONObject): File = availableFile(row) ?: throw DownloadError("Reinsert the original SD card")

    private fun availableFile(row: JSONObject): File? {
        val dir = if (row.getBoolean("sd")) card() else internal
        if (dir == null || dir.path != row.getString("directory")) return null
        return File(dir, row.getString("filename"))
    }

    fun command(args: JSONObject): String {
        var skipped = 0
        when (args.getString("action")) {
            "start", "ask", "snapshot" -> return snapshot()
            "wifi" -> {
                data.put("wifi", args.getBoolean("value"))
                if (active?.optBoolean("automatic") != true) active = null
            }
            "sd" -> {
                if (args.getBoolean("value") && card() == null) throw DownloadError("No SD card available")
                data.put("sd", args.getBoolean("value"))
            }
            "budget" -> {
                val value = args.getInt("value")
                if (value !in 1..10000 || value * GB < reserved) throw DownloadError("Budget must cover all queued and saved files")
                data.put("budget", value)
            }
            "count" -> data.put("count", args.getInt("value").coerceIn(1, 100))
            "folders" -> data.put("folders", args.getJSONObject("value"))
            "enqueue" -> {
                val automatic = args.opt("automatic") == true
                if (!automatic && args.has("smaller")) data.put("smaller", args.getBoolean("smaller"))
                // A manual choice can race a scoped batch. Only use originals
                // when both selection and the current preference allow them.
                val smaller = data.optBoolean("smaller", true) || (automatic && args.opt("smaller") != false)
                val dir = location ?: throw DownloadError("Insert SD card or select internal storage")
                val files = args.getJSONArray("files")
                val ids = rows.map { it.getString("id") }.toMutableSet()
                // Check the whole batch before changing the in-memory queue.
                if (automatic && smaller) {
                    for (i in 0 until files.length()) {
                        val row = files.getJSONObject(i)
                        if (row.getString("id") !in ids && row.optString("kind") == "stream" && row.optLong("copySize") <= 0) {
                            throw DownloadError("Cannot queue automatic streams without a smaller copy estimate.")
                        }
                    }
                }
                var remaining = budget - reserved
                for (i in 0 until files.length()) {
                    val row = files.getJSONObject(i)
                    if (!ids.add(row.getString("id"))) continue
                    // Only what the server says it can make has an estimated size.
                    if (smaller && !row.isNull("copySize")) {
                        row.put("copy", true).put("original", row.getLong("size")).put("size", row.getLong("copySize"))
                    }
                    val size = row.getLong("size")
                    if (size !in 1..remaining) {
                        skipped++
                        continue
                    }
                    remaining -= size
                    row.put("automatic", automatic)
                    items.put(row.put("filename", "${UUID.randomUUID()}.${extension(row)}")
                        .put("directory", dir.path).put("sd", data.optBoolean("sd")).put("status", "queued"))
                }
            }
            else -> {
                val index = rows.indexOfFirst { it.getString("id") == args.getString("id") }
                if (index < 0) throw DownloadError("Download no longer exists")
                val row = items.getJSONObject(index)
                when (args.getString("action")) {
                    "remove" -> {
                        // An absent volume can only be forgotten. Never try
                        // to delete the same path on a replacement card.
                        availableFile(row)?.let(::delete)
                        items.remove(index)
                        // A saved copy was reported when it was complete.
                        if (row.getString("status") != "completed") tell(row, saved = false)
                    }
                    "original" -> {
                        if (row.getString("status") == "completed" || !row.optBoolean("copy")) throw DownloadError("Already saved")
                        if (!fitsAsOriginal(row)) throw DownloadError("The original does not fit your budget")
                        val copy = JSONObject(row.toString())
                        useOriginal(row)
                        tell(copy, saved = false)
                    }
                    "pause", "resume" -> {
                        if (row.getString("status") != "completed") {
                            row.put("status", if (args.getString("action") == "pause") "paused" else "queued")
                            row.remove("error")
                            // It can have been deleted on the server since.
                            if (row.optBoolean("copy")) row.put("ready", false)
                        }
                    }
                    else -> throw DownloadError("Unknown download action")
                }
                if (active === row) active = null
            }
        }
        persist(data.toString())
        return snapshot(skipped)
    }

    private fun snapshot(skipped: Int = 0): String {
        val result = JSONObject(data.toString())
        val copies = result.getJSONArray("items")
        rows.forEachIndexed { i, row ->
            val copy = copies.getJSONObject(i)
            try {
                val dest = file(row)
                if (dest.length() == row.getLong("size")) {
                    copy.put("status", "completed").put("path", dest.path).put("bytes", dest.length())
                    val images = imagesOf(dest)
                    if (row.optBoolean("previewsDone") && row.has("previewBytes")) {
                        if (images.length() == row.getLong("previewBytes")) copy.put("previewPath", images.path)
                        else copy.getJSONObject("previews").put("images", JSONObject.NULL)
                    }
                } else {
                    if (active === row) copy.put("status", "active")
                    if (row.getString("status") == "queued" && unprepared(row)) copy.put("status", "preparing")
                    if (row.getString("status") == "completed") copy.put("status", "missing")
                    copy.put("bytes", File("$dest.part").length())
                }
            } catch (e: DownloadError) {
                copy.put("status", "unavailable").put("error", e.message)
            }
        }
        return result.put("hasCard", card() != null).put("free", location?.usableSpace ?: 0)
            .put("remaining", budget - reserved).put("skipped", skipped).toString()
    }
}
