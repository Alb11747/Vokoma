package app.vokoma

import android.app.job.JobInfo
import android.app.job.JobScheduler
import android.content.ComponentName
import android.content.Context
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import android.os.Environment
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.net.HttpURLConnection
import java.security.MessageDigest
import java.util.concurrent.Executors

object Downloads {
    private const val JOB = 42
    private const val CHECK = 43
    private val commands = Executors.newSingleThreadExecutor()
    private val auth = Executors.newSingleThreadExecutor()
    val worker = Executors.newSingleThreadExecutor()
    private var owner: String? = null
    private var current: DownloadQueue? = null

    fun attach(context: Context, engine: FlutterEngine, askForNotifications: () -> Unit) {
        val messenger = engine.dartExecutor.binaryMessenger
        MethodChannel(messenger, "app.vokoma/downloads").setMethodCallHandler { call, result ->
            if (call.method == "enqueue") {
                askForNotifications()
            }
            val executor = if (call.method in listOf("command", "enqueue", "read")) commands else auth
            executor.execute {
                try {
                    val value = when (call.method) {
                        "read" -> Session.read(context)
                        "save" -> {
                            Session.save(context, call.arguments as String?)
                            synchronized(this) {
                                current = null
                                context.getSystemService(JobScheduler::class.java).run { cancel(JOB); cancel(CHECK) }
                            }
                            null
                        }
                        "token" -> Session.token(context, call.argument<String>("device")!!,
                            call.argument<String>("rejected")) { it.openConnection() as HttpURLConnection }
                        "command", "enqueue" -> synchronized(this) {
                            val args = JSONObject(call.arguments as String)
                            val queue = queue(context, args.getString("server"))
                            val response = queue.command(args)
                            val action = args.getString("action")
                            if (action in listOf("enqueue", "resume", "wifi", "start", "ask", "remove", "original")) {
                                schedule(context, queue, action == "wifi")
                            }
                            response
                        }
                        else -> throw DownloadError("Unknown command")
                    }
                    result.success(value)
                } catch (e: Revoked) {
                    result.error("revoked", "Session expired", null)
                } catch (e: Exception) {
                    // Connection errors may include private URLs. Return only
                    // controlled messages and the exception class.
                    result.error("download", if (e is DownloadError) e.message else e.javaClass.simpleName, null)
                }
            }
        }
    }

    fun queue(context: Context, server: String): DownloadQueue {
        if (owner == server) current?.let { return it }
        val key = MessageDigest.getInstance("SHA-256").digest(server.toByteArray()).joinToString("") { "%02x".format(it) }
        val prefs = context.getSharedPreferences("downloads", Context.MODE_PRIVATE)
        val queue = DownloadQueue(JSONObject(prefs.getString(key, "{}")!!), context.noBackupFilesDir, {
            context.getExternalFilesDirs(null).filterNotNull().firstOrNull {
                Environment.getExternalStorageState(it) == Environment.MEDIA_MOUNTED &&
                    Environment.isExternalStorageRemovable(it)
            }
        }, isCurrent = ::isCurrent) { check(prefs.edit().putString(key, it).commit()) }
        owner = server
        current = queue
        return queue
    }

    fun pending() = current?.next() != null
    fun isCurrent(queue: DownloadQueue) = queue === current

    private fun schedule(context: Context, queue: DownloadQueue, replace: Boolean) {
        val scheduler = context.getSystemService(JobScheduler::class.java)
        // A policy change also invalidates a dormant job with no queued rows.
        if (replace) scheduler.cancel(JOB)
        if (replace) scheduler.cancel(CHECK)
        planCheck(context)
        if (queue.next() == null && !queue.waitsForServer &&
            queue.withoutPreviews(System.currentTimeMillis()).isEmpty()) return
        if (!replace && scheduler.getPendingJob(JOB) != null) return
        submit(context, queue, JobInfo.Builder(JOB, ComponentName(context, DownloadJob::class.java)))
    }

    /** Keeps [CopyCheck] running for as long as the server has something to say. */
    fun planCheck(context: Context, signedOut: Boolean = false) {
        val scheduler = context.getSystemService(JobScheduler::class.java)
        val queue = current
        if (signedOut || queue == null || !queue.waitsForServer) return scheduler.cancel(CHECK)
        if (scheduler.getPendingJob(CHECK) != null) return
        submit(context, queue, JobInfo.Builder(CHECK, ComponentName(context, CopyCheck::class.java))
            .setPeriodic(JobInfo.getMinPeriodMillis()))
    }

    fun wake(context: Context, done: () -> Unit) = commands.execute {
        try {
            Session.read(context)?.let { session ->
                synchronized(this) { schedule(context, queue(context, JSONObject(session).getString("server")), false) }
            }
        } catch (e: Exception) {
            android.util.Log.e("Downloads", "Could not look for copies (${e.javaClass.simpleName})")
        } finally {
            done()
        }
    }

    private fun submit(context: Context, queue: DownloadQueue, job: JobInfo.Builder) {
        job.setPersisted(true)
        if (Build.VERSION.SDK_INT >= 28) {
            val network = NetworkRequest.Builder()
                .removeCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
                .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .addCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
            if (queue.wifi) {
                network.addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                    .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
            }
            job.setRequiredNetwork(network.build())
        } else {
            job.setRequiredNetworkType(if (queue.wifi) JobInfo.NETWORK_TYPE_UNMETERED else JobInfo.NETWORK_TYPE_ANY)
        }
        if (context.getSystemService(JobScheduler::class.java).schedule(job.build()) != JobScheduler.RESULT_SUCCESS) throw DownloadError("Could not schedule downloads")
    }
}
