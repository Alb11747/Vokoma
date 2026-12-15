package app.vokoma

import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.UUID

const val GB = 1000000000L

fun allowed(wifiOnly: Boolean, wifi: Boolean, cellular: Boolean, unmetered: Boolean) =
    !wifiOnly || (wifi && !cellular && unmetered)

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
    private val budget get() = data.optLong("budget", 20) * GB
    private val items = data.optJSONArray("items") ?: JSONArray().also { data.put("items", it) }
    private val rows get() = (0 until items.length()).map { items.getJSONObject(it) }
    private val reserved get() = rows.sumOf { it.getLong("size") }
    private val location get() = if (data.optBoolean("sd")) card() else internal
    var active: JSONObject? = null
        private set

    fun next() = rows.firstOrNull { it.getString("status") == "queued" }
    fun claim() = next()?.also { active = it }
    fun release(row: JSONObject) { if (active === row) active = null }
    fun finish(row: JSONObject, error: String? = null) {
        if (active !== row || !isCurrent(this)) return
        active = null
        row.put("status", if (error == null) "completed" else "failed").put("error", error)
        persist(data.toString())
    }

    fun file(row: JSONObject): File = availableFile(row) ?: throw DownloadError("Reinsert the original SD card")

    private fun availableFile(row: JSONObject): File? {
        val dir = if (row.getBoolean("sd")) card() else internal
        if (dir == null || dir.path != row.getString("directory")) return null
        return File(dir, row.getString("filename"))
    }

    fun command(args: JSONObject): String {
        var skipped = 0
        when (args.getString("action")) {
            "start", "snapshot" -> return snapshot()
            "wifi" -> {
                data.put("wifi", args.getBoolean("value"))
                active = null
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
                val dir = location ?: throw DownloadError("Insert SD card or select internal storage")
                val files = args.getJSONArray("files")
                val ids = rows.map { it.getString("id") }.toMutableSet()
                var remaining = budget - reserved
                for (i in 0 until files.length()) {
                    val row = files.getJSONObject(i)
                    if (!ids.add(row.getString("id"))) continue
                    val size = row.getLong("size")
                    if (size !in 1..remaining) {
                        skipped++
                        continue
                    }
                    remaining -= size
                    val ext = row.getString("name").substringAfterLast('.').takeIf { it.matches(Regex("[A-Za-z0-9]+")) } ?: "media"
                    items.put(row.put("filename", "${UUID.randomUUID()}.$ext")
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
                        availableFile(row)?.let { dest ->
                            for (f in listOf(dest, File("$dest.part"), File("$dest.etag"))) {
                                if (f.exists() && !f.delete()) throw DownloadError("Could not remove local copy")
                            }
                        }
                        items.remove(index)
                    }
                    "pause", "resume" -> {
                        if (row.getString("status") != "completed") {
                            row.put("status", if (args.getString("action") == "pause") "paused" else "queued")
                            row.remove("error")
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
                } else {
                    if (active === row) copy.put("status", "active")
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
