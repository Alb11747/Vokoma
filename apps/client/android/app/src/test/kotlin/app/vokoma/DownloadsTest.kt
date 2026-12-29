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

    @Test fun mixedPoliciesSurviveRestartAndDoNotBlockManualWork() {
        var saved = """{"wifi":false,"folders":{"legacy":[]}}"""
        fun restore() = DownloadQueue(JSONObject(saved), temp.root, { null }, { true }) { saved = it }
        var queue = restore()
        fun enqueue(id: String, automatic: Boolean) {
            val files = JSONArray()
            for (name in listOf(id, "$id-copy")) {
                val row = JSONObject().put("id", name).put("name", "$name.ts").put("size", 10)
                if (name != id) row.put("copySize", 3)
                files.put(row)
            }
            val command = JSONObject().put("action", "enqueue").put("files", files)
            if (automatic) command.put("automatic", true)
            queue.command(command)
        }
        enqueue("auto", true)
        enqueue("manual", false)
        enqueue("auto", false) // Duplicate commands cannot relax an existing restriction.
        queue = restore()
        assertTrue(queue.data.getJSONObject("folders").has("legacy"))
        assertTrue(queue.wifiOnly(true))
        assertFalse(queue.wifiOnly(false))
        assertEquals("manual", queue.next()!!.getString("id"))
        assertEquals("auto", queue.next(automatic = true)!!.getString("id"))
        for (automatic in listOf(true, false)) {
            val id = if (automatic) "auto" else "manual"
            val now = System.currentTimeMillis()
            assertEquals(listOf(id, "$id-copy"), queue.withoutPreviews(now, automatic).map { it.getString("id") })
            val copy = queue.toPrepare(automatic).single()
            assertEquals("$id-copy", copy.getString("id"))
            queue.answered(copy, answer("ready", id, 3), now)
            queue.finish(queue.claim(automatic = automatic)!!)
            assertSame(copy, queue.claim(automatic = automatic))
            queue.finish(copy)
        }
        queue = restore()
        val manual = queue.report()!!
        assertEquals("manual", manual.getString("copyId"))
        queue.reported(manual)
        assertFalse(queue.waitsForServer(false))
        assertTrue(queue.waitsForServer(true))
        assertEquals("auto", queue.report(true)!!.getString("copyId"))
        assertTrue(queue.awaitingReport(JSONObject().put("id", "auto-copy")))
        assertFalse(queue.awaitingReport(JSONObject().put("id", "manual-copy")))
    }

    @Test fun interruptedAutomaticPreviewWaitsForItsOwnJob() {
        var saved = """{"wifi":false}"""
        fun restore() = DownloadQueue(JSONObject(saved), temp.root, { null }, { true }) { saved = it }
        val queue = restore()
        val files = JSONArray().put(JSONObject().put("id", "a").put("name", "a.ts").put("size", 10))
        queue.command(JSONObject().put("action", "enqueue").put("automatic", true).put("files", files))
        val server = MockWebServer()
        server.start(InetAddress.getByName("127.0.0.1"), 0)
        try {
            val api = ServerApi(server.url("/").toString(), { it.openConnection() as HttpURLConnection }, { "t" })
            val previews = Previews(api) { _, _, _, _ -> throw Stopped() }
            server.enqueue(MockResponse().setBody("""{"state":"ready","previewId":"p","images":{"sizeBytes":4}}"""))
            previews.talk(queue, mutableSetOf(), this, false) { it() }
            assertEquals(0, server.requestCount)
            assertThrows(Stopped::class.java) { previews.talk(queue, mutableSetOf(), this, true) { it() } }
            assertTrue(queue.waitsForServer(true))
            assertFalse(queue.waitsForServer(false))
            assertSame(queue.next(automatic = true), queue.withoutPreviews(System.currentTimeMillis(), true).single())

            // The ready response clears the previous retry. Android then stops
            // the job while fetch is blocked, before the socket reports failure.
            var running = true
            val blocked = Previews(api) { row, _, _, _ ->
                assertFalse(row.optBoolean("previewsWait"))
                running = false
                throw java.io.IOException("connection lost")
            }
            server.enqueue(MockResponse().setBody("""{"state":"ready","previewId":"p","images":{"sizeBytes":4}}"""))
            assertThrows(Stopped::class.java) {
                blocked.talk(queue, mutableSetOf(), this, true) { action ->
                    if (!running) throw Stopped()
                    action()
                }
            }
            val restarted = restore()
            assertTrue(restarted.waitsForServer(true))
            assertEquals("a", restarted.withoutPreviews(System.currentTimeMillis(), true).single().getString("id"))
        } finally {
            server.shutdown()
        }
    }

    @Test fun stopAfterPreviewRenameOnlyCommitsToTheCurrentQueue() {
        val server = MockWebServer()
        server.start(InetAddress.getByName("127.0.0.1"), 0)
        try {
            val api = ServerApi(server.url("/").toString(), { it.openConnection() as HttpURLConnection }, { "t" })
            for (replaceSession in listOf(false, true)) {
                var saved = "{}"
                var current: DownloadQueue? = null
                fun restore() = DownloadQueue(JSONObject(saved), temp.root, { null }, { it === current }) { saved = it }
                val queue = restore()
                current = queue
                val files = JSONArray().put(JSONObject().put("id", "a").put("name", "a.ts").put("size", 10))
                queue.command(JSONObject().put("action", "enqueue").put("files", files))
                var running = true
                val previews = Previews(api) { _, _, _, destination ->
                    val part = File("$destination.part")
                    part.writeText("jpgs")
                    assertTrue(part.renameTo(destination))
                    running = false
                    if (replaceSession) {
                        val replacement = restore()
                        current = replacement
                        replacement.command(JSONObject().put("action", "count").put("value", 7))
                    }
                }
                server.enqueue(MockResponse().setBody("""{"state":"ready","previewId":"p","images":{"sizeBytes":4}}"""))
                assertThrows(Stopped::class.java) {
                    previews.talk(queue, mutableSetOf(), this) { action ->
                        if (!running) throw Stopped()
                        action()
                    }
                }
                val restarted = restore()
                val row = restarted.next()!!
                if (replaceSession) {
                    assertEquals(7, restarted.data.getInt("count"))
                    assertFalse(row.optBoolean("previewsDone"))
                } else {
                    assertTrue(row.getBoolean("previewsDone"))
                    assertEquals(4, row.getJSONObject("previews").getJSONObject("images").getInt("sizeBytes"))
                }
            }
        } finally {
            server.shutdown()
        }
    }

    @Test fun automaticNetworkLossKeepsPartialAndRefusesMeteredReconnect() {
        val queue = DownloadQueue(JSONObject("""{"wifi":false}"""), temp.root, { null }, { true }) {}
        val server = MockWebServer()
        server.start(InetAddress.getByName("127.0.0.1"), 0)
        try {
            val dest = File(temp.root, "automatic.ts")
            val part = File("$dest.part")
            val tag = "\"" + "b".repeat(64) + "\""
            var wifi = true
            fun checkNetwork() {
                if (!allowed(queue.wifiOnly(true), wifi, !wifi, wifi)) throw Stopped()
            }
            fun transfer() = Transfer(server.url("/file").toUrl(), 6, dest,
                { checkNetwork(); it.openConnection() as HttpURLConnection }, { "test" },
                { checkNetwork(); it() }, { wifi = false }).run()
            server.enqueue(MockResponse().setHeader("ETag", tag).setBody("abcdef"))
            assertThrows(Stopped::class.java) { transfer() }
            assertTrue(part.length() > 0)
            val before = part.readText()
            assertThrows(Stopped::class.java) { transfer() }
            assertEquals(1, server.requestCount)
            assertEquals(before, part.readText())
            assertEquals(tag, File("$dest.etag").readText())
            assertTrue(allowed(queue.wifiOnly(false), wifi, !wifi, wifi))
        } finally {
            server.shutdown()
        }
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

    private fun answer(state: String, id: String = "c", size: Long? = null, error: String? = null) = JSONObject()
        .put("copyId", id).put("state", state).put("sizeBytes", size ?: JSONObject.NULL).put("error", error ?: JSONObject.NULL)

    private fun automaticStream(smaller: Boolean? = true): JSONObject {
        val file = JSONObject().put("kind", "stream").put("id", "f").put("name", "f.ts")
            .put("size", 9 * GB).put("copySize", 3 * GB)
        return JSONObject().put("action", "enqueue").put("automatic", true)
            .put("smaller", smaller).put("files", JSONArray().put(file))
    }

    @Test fun automaticStreamCannotSilentlySwitchToOriginalAtEnqueue() {
        for (selected in listOf(true, false, null)) {
            for (current in listOf(true, false)) {
                val queue = DownloadQueue(JSONObject().put("smaller", current), temp.root, { null }, { true }) {}
                queue.command(automaticStream(selected))
                assertEquals(current, queue.data.getBoolean("smaller"))
                if (selected == false && !current) {
                    assertEquals(9 * GB, queue.next(automatic = true)!!.getLong("size"))
                } else {
                    assertNull(queue.next(automatic = true))
                    assertEquals(3 * GB, queue.toPrepare(true).single().getLong("size"))
                }
            }
        }

        // Originals were selected, then a manual action switched back to copies.
        val queue = DownloadQueue(JSONObject(), temp.root, { null }, { true }) {}
        val batch = automaticStream(false)
        batch.getJSONArray("files").put(JSONObject().put("kind", "stream").put("id", "g")
            .put("name", "g.ts").put("size", 9 * GB))
        assertThrows(DownloadError::class.java) { queue.command(batch) }
        assertEquals(0, queue.data.getJSONArray("items").length())
    }

    @Test fun automaticCopyRefusalRequiresExplicitOriginalApproval() {
        var saved = "{}"
        fun restore() = DownloadQueue(JSONObject(saved), temp.root, { null }, { true }) { saved = it }
        val queue = restore()
        queue.command(automaticStream())
        val server = MockWebServer()
        server.start(InetAddress.getByName("127.0.0.1"), 0)
        try {
            val api = ServerApi(server.url("/").toString(), { it.openConnection() as HttpURLConnection }, { "t" })
            // A provisional listing estimate can be wrong after codec probing
            // or a move to overflow storage. Both return the same refusal.
            server.enqueue(MockResponse().setResponseCode(409).setBody("""{"error":{"code":"copy_not_offered"}}"""))
            Copies(api).talk(queue, mutableSetOf(), this, true) { it() }
            assertEquals(1, server.requestCount)
            assertEquals("POST /api/files/f/copy HTTP/1.1", server.takeRequest().requestLine)
            val restarted = restore()
            val row = restarted.data.getJSONArray("items").getJSONObject(0)
            assertEquals("failed", row.getString("status"))
            assertTrue(row.getBoolean("copy"))
            assertEquals(3 * GB, row.getLong("size"))
            assertNull(restarted.next())
            assertNull(restarted.next(automatic = true))
            restarted.command(JSONObject().put("action", "resume").put("id", "f"))
            assertSame(row, restarted.toPrepare(true).single())
            assertNull(restarted.next(automatic = true))
            restarted.command(JSONObject().put("action", "original").put("id", "f"))
            assertSame(row, restarted.next(automatic = true))
            assertFalse(row.optBoolean("copy"))
            assertEquals(9 * GB, row.getLong("size"))
        } finally {
            server.shutdown()
        }
    }

    @Test fun smallerCopies() {
        var saved = "{}"
        fun restore() = DownloadQueue(JSONObject(saved), temp.root, { null }, { true }) { saved = it }
        var queue = restore()
        fun command(action: String, id: String = "a") =
            JSONObject(queue.command(JSONObject().put("id", id).put("action", action)))
        fun row() = command("snapshot").getJSONArray("items").getJSONObject(0)
        fun enqueue(vararg ids: String, smaller: Boolean = true) {
            val files = JSONArray()
            for (id in ids) files.put(JSONObject().put("id", id).put("name", "stream.ts").put("size", 23 * GB).put("copySize", 7 * GB))
            queue.command(JSONObject().put("action", "enqueue").put("files", files).put("smaller", smaller))
        }
        // The budget of 20 GB holds the estimate, not the original.
        enqueue("a", "b")
        assertEquals("preparing", row().getString("status"))
        assertEquals(6 * GB, command("snapshot").getLong("remaining"))
        assertNull(queue.next())
        assertTrue(queue.waitsForServer(false))

        queue.answered(queue.toPrepare()[0], answer("running"), 5)
        queue = restore()
        assertEquals("running", row().getJSONObject("server").getString("state"))
        queue.answered(queue.toPrepare()[0], null, 6)
        assertTrue(row().getBoolean("unreachable"))
        assertEquals(5, row().getLong("askedAt"))

        // Larger than estimated, and too large for the budget.
        queue.answered(queue.toPrepare()[0], answer("ready", size = 14 * GB), 7)
        assertEquals("failed", row().getString("status"))
        command("remove", "b")
        command("resume")
        assertEquals("preparing", row().getString("status"))
        queue.answered(queue.toPrepare()[0], answer("ready", size = 3), 8)
        val copy = queue.claim()!!
        assertEquals("mkv", queue.file(copy).extension)
        queue.file(copy).writeText("abc")
        queue.finish(copy)
        queue = restore()
        assertEquals("completed", row().getString("status"))
        val report = queue.report()!!
        assertEquals("c", report.getString("copyId"))
        assertTrue(report.getBoolean("saved"))
        queue.reported(report)
        assertFalse(queue.waitsForServer(false))
        command("remove")
        assertNull(queue.report())

        // Cancelled while the first question was on its way.
        enqueue("a")
        val cancelled = queue.toPrepare()[0]
        command("remove")
        assertNull(queue.report())
        queue.answered(cancelled, answer("queued", "late"), 9)
        assertEquals("late", queue.report()!!.getString("copyId"))
        assertFalse(queue.report()!!.getBoolean("saved"))
        queue.reported(queue.report()!!)

        // A failure keeps the reason, and a retry asks for a new copy.
        enqueue("a")
        queue.answered(queue.toPrepare()[0], answer("failed", error = "reason"), 10)
        assertEquals("reason", row().getString("error"))
        command("resume")
        assertFalse(queue.toPrepare()[0].has("copyId"))

        // The original instead, which must fit.
        assertThrows(DownloadError::class.java) { command("original") }
        queue.command(JSONObject().put("action", "budget").put("value", 30))
        queue.answered(queue.toPrepare()[0], answer("running", "d"), 11)
        command("original")
        assertEquals("d", queue.report()!!.getString("copyId"))
        assertEquals("ts", queue.file(queue.next()!!).extension)
        assertEquals(7 * GB, command("snapshot").getLong("remaining"))
        queue.reported(queue.report()!!)
        command("remove")

        // The choice is remembered.
        val unsuitable = JSONObject().put("id", "u").put("name", "u.ts").put("size", 9).put("copySize", JSONObject.NULL)
        queue.command(JSONObject().put("action", "enqueue").put("files", JSONArray().put(unsuitable)))
        assertEquals("queued", row().getString("status"))
        command("remove", "u")
        enqueue("a", smaller = false)
        assertEquals("queued", row().getString("status"))
        command("remove")
        queue = restore()
        val files = JSONArray().put(JSONObject().put("id", "z").put("name", "z.ts").put("size", 9).put("copySize", 3))
        queue.command(JSONObject().put("action", "enqueue").put("files", files))
        assertEquals(9, row().getLong("size"))
    }

    @Test fun askingForCopies() {
        val server = MockWebServer()
        server.start(InetAddress.getByName("127.0.0.1"), 0)
        try {
            val queue = DownloadQueue(JSONObject(), temp.root, { null }, { true }) {}
            val files = JSONArray().put(JSONObject().put("id", "f").put("name", "s.ts").put("size", 9).put("copySize", 3))
            queue.command(JSONObject().put("action", "enqueue").put("files", files))
            val row = queue.toPrepare().single()
            val copies = Copies(ServerApi(server.url("/base/").toString(), { it.openConnection() as HttpURLConnection },
                { if (it == null) "old" else "new" }))
            fun ask() = copies.ask(row, queue) { it() }
            fun expect(line: String) = assertEquals(line, server.takeRequest().requestLine.removeSuffix(" HTTP/1.1"))

            server.enqueue(MockResponse().setResponseCode(401))
            server.enqueue(MockResponse().setBody(answer("queued").toString()))
            ask()
            assertEquals("Bearer old", server.takeRequest().getHeader("Authorization"))
            assertEquals("Bearer new", server.takeRequest().getHeader("Authorization"))
            assertEquals("c", row.getString("copyId"))

            server.enqueue(MockResponse().setBody(answer("running").toString()))
            ask()
            expect("GET /base/api/copies/c")
            for (status in listOf(500, 429)) {
                server.enqueue(MockResponse().setResponseCode(status).setBody("<html>"))
                ask()
                expect("GET /base/api/copies/c")
                assertTrue(row.getBoolean("unreachable"))
                assertEquals("queued", row.getString("status"))
            }
            // The server forgot this device's copy, for example after a new login.
            server.enqueue(MockResponse().setResponseCode(404))
            server.enqueue(MockResponse().setBody(answer("queued", "n").toString()))
            ask()
            expect("GET /base/api/copies/c")
            expect("POST /base/api/files/f/copy")
            assertEquals("n", row.getString("copyId"))
            assertFalse(row.has("unreachable"))

            queue.forgotten(row)
            server.enqueue(MockResponse().setResponseCode(409).setBody("""{"error":{"code":"copy_not_offered"}}"""))
            ask()
            expect("POST /base/api/files/f/copy")
            // Not the original without asking the user.
            assertNull(queue.next())
            assertEquals("failed", row.getString("status"))
            assertEquals(3, row.getLong("size"))
            queue.command(JSONObject().put("action", "resume").put("id", "f"))
            server.enqueue(MockResponse().setResponseCode(503).setBody("""{"error":{"code":"copies_unavailable"}}"""))
            ask()
            expect("POST /base/api/files/f/copy")
            assertEquals("encoder", row.getJSONObject("server").getString("waitingFor"))
            assertEquals(listOf(row), queue.toPrepare())

            // A cancelled copy is asked for again only once the server knows.
            server.enqueue(MockResponse().setBody(answer("queued", "x").toString()))
            ask()
            expect("POST /base/api/files/f/copy")
            queue.command(JSONObject().put("action", "remove").put("id", "f"))
            val again = JSONArray().put(JSONObject().put("id", "f").put("name", "s.ts").put("size", 9).put("copySize", 3))
            queue.command(JSONObject().put("action", "enqueue").put("files", again))
            fun talk() = copies.talk(queue, mutableSetOf(), this) { it() }
            server.enqueue(MockResponse().setResponseCode(503))
            talk()
            expect("DELETE /base/api/copies/x")
            assertNotNull(queue.report())
            server.enqueue(MockResponse().setResponseCode(204))
            server.enqueue(MockResponse().setBody(answer("queued", "y").toString()))
            talk()
            expect("DELETE /base/api/copies/x")
            expect("POST /base/api/files/f/copy")
            assertNull(queue.report())
            assertEquals("y", queue.toPrepare().single().getString("copyId"))

            fun tell(saved: Boolean) = copies.tell(JSONObject().put("copyId", "n").put("saved", saved))
            server.enqueue(MockResponse().setResponseCode(204))
            assertTrue(tell(true))
            expect("POST /base/api/copies/n/saved")
            server.enqueue(MockResponse().setResponseCode(404))
            assertTrue(tell(false))
            val delete = server.takeRequest()
            assertEquals("DELETE /base/api/copies/n", delete.requestLine.removeSuffix(" HTTP/1.1"))
            assertEquals("application/json", delete.getHeader("Content-Type"))
            server.enqueue(MockResponse().setResponseCode(503))
            assertFalse(tell(false))
        } finally {
            server.shutdown()
        }
        val gone = Copies(ServerApi("http://127.0.0.1:1", { it.openConnection() as HttpURLConnection }, { "t" }))
        assertFalse(gone.tell(JSONObject().put("copyId", "n").put("saved", true)))
    }

    @Test fun previews() {
        val server = MockWebServer()
        server.start(InetAddress.getByName("127.0.0.1"), 0)
        var saved = "{}"
        fun restore() = DownloadQueue(JSONObject(saved), temp.root, { null }, { true }) { saved = it }
        var queue = restore()
        try {
            val api = ServerApi(server.url("/").toString(), { it.openConnection() as HttpURLConnection }, { "t" })
            var fetch: Fetch = { _, _, _, _ -> fail("nothing to load") }
            fun talk() = Previews(api) { row, url, size, file -> fetch(row, url, size, file) }
                .talk(queue, mutableSetOf(), this) { it() }
            fun row() = JSONObject(queue.command(JSONObject().put("action", "snapshot"))).getJSONArray("items").getJSONObject(0)
            fun answer(state: String, size: Long? = null) = MockResponse().setBody(JSONObject()
                .put("previewId", "p").put("state", state).put("loudness", if (state == "ready") JSONArray("[-20.5]") else JSONObject.NULL)
                .put("images", size?.let { JSONObject().put("sizeBytes", it) } ?: JSONObject.NULL).toString())

            // A download of a version without previews.
            val video = File(temp.root, "old.ts").apply { writeText("abc") }
            saved = JSONObject().put("items", JSONArray().put(JSONObject().put("id", "f").put("name", "s.ts").put("size", 3)
                .put("filename", "old.ts").put("directory", temp.root.path).put("sd", false).put("status", "completed"))).toString()
            queue = restore()
            server.enqueue(MockResponse().setResponseCode(502))
            talk()
            assertFalse(queue.waitsForServer(false))
            server.enqueue(answer("queued"))
            talk()
            assertEquals("POST /api/files/f/previews HTTP/1.1", server.takeRequest().requestLine)
            assertTrue(queue.waitsForServer(false))
            assertTrue(row().isNull("previews"))

            // Too large for the budget: only the loudness, and a new try tomorrow.
            server.enqueue(answer("ready", 30 * GB))
            talk()
            assertEquals(-20.5, row().getJSONObject("previews").getJSONArray("loudness").getDouble(0), 0.0)
            assertFalse(row().has("previewPath"))
            assertFalse(queue.waitsForServer(false))
            val now = System.currentTimeMillis()
            assertTrue(queue.withoutPreviews(now).isEmpty())
            assertEquals(1, queue.withoutPreviews(now + 25 * 3600_000).size)

            // The connection breaks: soon again, and the videos go on.
            queue.withoutPreviews(now + 25 * 3600_000)[0].put("previewsAskedAt", 0)
            fetch = { _, _, _, _ -> throw java.io.IOException() }
            server.enqueue(answer("ready", 4))
            talk()
            assertTrue(queue.waitsForServer(false))
            assertTrue(row().getJSONObject("previews").isNull("images"))

            fetch = { row, url, size, file ->
                assertEquals("/api/previews/p/content", url.path)
                assertEquals(4, size)
                assertTrue(queue.wants(row, file))
                file.writeText("jpgs")
            }
            server.enqueue(answer("ready", 4))
            talk()
            queue = restore()
            assertFalse(queue.waitsForServer(false))
            assertTrue(queue.withoutPreviews(now + 25 * 3600_000).isEmpty())
            val images = File(row().getString("previewPath"))
            assertEquals("old.ts.jpgs", images.name)
            assertEquals(4, row().getJSONObject("previews").getJSONObject("images").getInt("sizeBytes"))
            assertEquals(20 * GB - 7, JSONObject(queue.command(JSONObject().put("action", "snapshot"))).getLong("remaining"))

            queue.command(JSONObject().put("action", "remove").put("id", "f"))
            assertFalse(video.exists())
            assertFalse(images.exists())

            // Deleted while the images were loading.
            fun enqueue() = queue.command(JSONObject().put("action", "enqueue").put("files",
                JSONArray().put(JSONObject().put("id", "g").put("name", "g.ts").put("size", 9))))
            enqueue()
            fetch = { row, _, _, file ->
                queue.command(JSONObject().put("action", "remove").put("id", "g"))
                assertFalse(queue.wants(row, file))
                throw Stopped()
            }
            server.enqueue(answer("ready", 4))
            talk()

            // The server could not read the file. It tries again after days,
            // so it is asked again tomorrow.
            enqueue()
            server.enqueue(answer("queued"))
            talk()
            assertTrue(queue.waitsForServer(false))
            queue.command(JSONObject().put("action", "pause").put("id", "g"))
            assertFalse(queue.waitsForServer(false))
            queue.command(JSONObject().put("action", "resume").put("id", "g"))
            server.enqueue(answer("failed"))
            talk()
            assertFalse(queue.waitsForServer(false))
            assertTrue(queue.withoutPreviews(System.currentTimeMillis()).isEmpty())
            assertEquals(1, queue.withoutPreviews(now + 25 * 3600_000).size)
        } finally {
            server.shutdown()
        }
    }

    @Test fun unavailableRecordingWaitsForTheNextRun() {
        val queue = DownloadQueue(JSONObject(), temp.root, { null }, { true }) {}
        val files = JSONArray()
        for (id in listOf("a", "b")) files.put(JSONObject().put("id", id).put("name", "$id.ts").put("size", 6))
        queue.command(JSONObject().put("action", "enqueue").put("files", files))
        val first = queue.claim()!!
        val part = File("${queue.file(first)}.part")
        part.writeText("abc")
        queue.release(first)
        val deferred = setOf(first)
        val second = queue.claim(deferred)!!
        assertEquals("b", second.getString("id"))
        queue.file(second).writeText("abcdef")
        queue.finish(second)
        assertNull(queue.claim(deferred))
        assertSame(first, queue.next())
        assertSame(first, queue.claim())
        assertEquals("abc", part.readText())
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
            server.enqueue(MockResponse().setResponseCode(503))
            assertThrows(ContentUnavailable::class.java) { run() }
            assertEquals("abc", partial.readText())
            for (status in listOf(502, 429, 401)) {
                server.enqueue(MockResponse().setResponseCode(status))
                if (status == 401) server.enqueue(MockResponse().setResponseCode(status))
                assertFalse(assertThrows(java.io.IOException::class.java) { run() } is ContentUnavailable)
                assertEquals("abc", partial.readText())
                assertFalse(dest.exists())
            }
            server.enqueue(MockResponse().setResponseCode(404))
            assertThrows(Gone::class.java) { run() }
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
