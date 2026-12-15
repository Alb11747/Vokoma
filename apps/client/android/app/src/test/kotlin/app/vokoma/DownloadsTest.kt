package app.vokoma

import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.MockResponse
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.net.HttpURLConnection
import java.net.InetAddress

class DownloadsTest {
    @get:Rule val temp = TemporaryFolder()

    @Test fun networking() {
        assertTrue(allowed(true, true, false, true))
        assertFalse(allowed(true, true, false, false))
        assertFalse(allowed(true, true, true, true))
        assertFalse(allowed(true, false, true, true))
        assertTrue(allowed(false, false, true, false))
    }

    @Test fun queue() {
        var saved = "{}"
        fun restore() = DownloadQueue(JSONObject(saved), temp.root, { null }, { true }) { saved = it }
        var queue = restore()
        fun command(action: String) = JSONObject(queue.command(JSONObject().put("id", "a").put("action", action)))
        fun row() = command("snapshot").getJSONArray("items").getJSONObject(0)
        assertTrue(queue.wifi)
        val files = JSONArray()
        for (id in listOf("a", "a", "b")) {
            files.put(JSONObject().put("id", id).put("name", "episode.ts").put("size", 11 * GB))
        }
        val result = JSONObject(queue.command(JSONObject().put("action", "enqueue").put("files", files)))
        assertEquals(1, result.getInt("skipped"))
        assertEquals(9 * GB, result.getLong("remaining"))
        assertThrows(DownloadError::class.java) {
            queue.command(JSONObject().put("action", "budget").put("value", 8))
        }
        queue.claim()
        assertEquals("active", row().getString("status"))
        queue = restore()
        assertEquals("queued", row().getString("status"))
        val stale = queue.claim()!!
        command("pause")
        queue.finish(stale)
        queue = restore()
        assertNull(queue.next())
        assertEquals("paused", row().getString("status"))
        command("resume")
        queue.finish(queue.claim()!!, "interrupted")
        assertEquals("failed", row().getString("status"))
        command("resume")
        val part = File("${queue.file(queue.claim()!!)}.part")
        part.writeText("partial")
        command("remove")
        assertFalse(part.exists())
        assertNull(restore().next())
        files.getJSONObject(0).put("size", 3)
        queue.command(JSONObject().put("action", "enqueue").put("files", files))
        val current = queue.claim()!!
        val file = queue.file(current)
        file.writeText("abc")
        queue.finish(current)
        queue = restore()
        assertEquals("completed", row().getString("status"))
        command("remove")
        assertFalse(file.exists())
    }

    @Test fun removedCardAndStaleWorker() {
        var saved = "{}"
        var card: File? = temp.newFolder()
        var current: DownloadQueue? = null
        fun restore() = DownloadQueue(JSONObject(saved), temp.root, { card }, { it === current }) {
            saved = it
        }.also { current = it }
        val old = restore()
        old.command(JSONObject().put("action", "sd").put("value", true))
        val files = JSONArray().put(JSONObject().put("name", "a.ts").put("id", "a").put("size", GB))
        old.command(JSONObject().put("action", "enqueue").put("files", files))
        val row = old.claim()!!
        val fresh = restore()
        card = null
        val removed = JSONObject(fresh.command(JSONObject().put("action", "remove").put("id", "a")))
        assertEquals(20 * GB, removed.getLong("remaining"))
        old.finish(row)
        assertNull(restore().next())
        assertEquals(0, JSONObject(saved).getJSONArray("items").length())
    }

    @Test fun transientHttpFailuresKeepPartials() {
        val server = MockWebServer()
        server.start(InetAddress.getByName("127.0.0.1"), 0)
        try {
            val dest = File(temp.root, "retry.ts")
            val partial = File("$dest.part")
            partial.writeText("abc")
            fun run() = Transfer(server.url("/file").toUrl(), 6, dest,
                { it.openConnection() as HttpURLConnection }, { "test" }, { it() }, {}).run()
            for (status in listOf(503, 429, 401)) {
                server.enqueue(MockResponse().setResponseCode(status))
                if (status == 401) server.enqueue(MockResponse().setResponseCode(status))
                assertThrows(java.io.IOException::class.java) { run() }
                assertEquals("abc", partial.readText())
                assertFalse(dest.exists())
            }
            server.enqueue(MockResponse().setResponseCode(404))
            assertThrows(DownloadError::class.java) { run() }
        } finally {
            server.shutdown()
        }
    }

    @Test fun resume() {
        val server = MockWebServer()
        val tag = "\"" + "a".repeat(64) + "\""
        server.start(InetAddress.getByName("127.0.0.1"), 0)
        try {
            for (code in listOf(206, 200, 416)) {
                server.enqueue(MockResponse().setResponseCode(401))
                val response = MockResponse().setResponseCode(code).setHeader("ETag", tag)
                if (code == 206) response.setHeader("Content-Range", "bytes 3-5/6").setBody("def")
                if (code == 200) response.setBody("uvwxyz")
                server.enqueue(response)
                if (code == 416) server.enqueue(MockResponse().setBody("uvwxyz"))
                val dest = File(temp.root, "$code.ts")
                val part = File("$dest.part")
                part.writeText("abc")
                File("$dest.etag").writeText(tag)
                Transfer(server.url("/$code").toUrl(), 6, dest,
                    { it.openConnection() as HttpURLConnection }, { if (it == null) "old" else "new" },
                    { it() }, {}).run()
                assertEquals("Bearer old", server.takeRequest().getHeader("Authorization"))
                val request = server.takeRequest()
                assertEquals("bytes=3-", request.getHeader("Range"))
                assertEquals(tag, request.getHeader("If-Range"))
                assertEquals("Bearer new", request.getHeader("Authorization"))
                assertEquals("/$code", request.path)
                if (code == 416) assertNull(server.takeRequest().getHeader("Range"))
                assertEquals(if (code == 206) "abcdef" else "uvwxyz", dest.readText())
                assertFalse(part.exists())
            }
            val dest = File(temp.root, "invalid.ts")
            val partial = File("$dest.part")
            partial.writeText("abc")
            File("$dest.etag").writeText(tag)
            for (bad in listOf(
                MockResponse().setResponseCode(206).setHeader("ETag", tag)
                    .setHeader("Content-Range", "bytes 2-4/6").setBody("def"),
                MockResponse().setResponseCode(206).setHeader("ETag", "changed")
                    .setHeader("Content-Range", "bytes 3-5/6").setBody("def"),
                MockResponse().setBody("short"),
            )) {
                server.enqueue(bad)
                assertThrows(DownloadError::class.java) {
                    Transfer(server.url("/bad").toUrl(), 6, dest,
                        { it.openConnection() as HttpURLConnection }, { "test" }, { it() }, {}).run()
                }
                assertFalse(dest.exists())
                assertEquals("abc", partial.readText())
            }
        } finally {
            server.shutdown()
        }
    }
}
