package app.vokoma

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.job.JobParameters
import android.app.job.JobService
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.Uri
import android.os.Build
import android.os.SystemClock
import androidx.core.app.NotificationCompat
import org.json.JSONObject
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.ConcurrentHashMap

// The one test for both downloads and streaming (PlayerHost.kt).
fun allowed(wifiOnly: Boolean, caps: NetworkCapabilities) =
    allowed(wifiOnly, caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI),
        caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR),
        caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED))

// Wakes the download job now and then while the server prepares copies, which
// takes hours. 15 minutes is the shortest interval that Android allows.
class CopyCheck : JobService() {
    override fun onStartJob(params: JobParameters): Boolean {
        Downloads.wake(this) { jobFinished(params, false) }
        return true
    }

    override fun onStopJob(params: JobParameters) = false
}

// JobScheduler owns the wake lock, network constraint and rescheduling on
// preemption. No Activity, Flutter engine or foreground-service launch needed.
class DownloadJob : JobService() {
    // JobScheduler may start both policies together. The shared worker still
    // serializes transfers, but stopping one job must not revoke the other.
    private val running = ConcurrentHashMap<Int, JobParameters>()
    private fun automatic(params: JobParameters) = params.jobId == Downloads.AUTOMATIC_JOB
    private val notifications by lazy { getSystemService(NotificationManager::class.java) }
    private val connectivity by lazy { getSystemService(ConnectivityManager::class.java) }

    override fun onStartJob(params: JobParameters): Boolean {
        val automatic = automatic(params)
        running[params.jobId] = params
        Downloads.worker.execute {
            var retry = false
            var signedOut = false
            try {
                val session = JSONObject(Session.read(this) ?: throw Revoked())
                val server = session.getString("server")
                val device = session.getString("deviceId")
                val queue = synchronized(Downloads) { Downloads.queue(this, server) }
                val api = ServerApi(server, { url -> connect(params, queue, url) }) { rejected ->
                    Session.token(this, device, rejected) { url -> connect(params, queue, url) }
                }
                val copies = Copies(api)
                val previews = Previews(api) { row, url, size, destination ->
                    transfer(params, queue, url, size, destination, device, { queue.wants(row, destination) }) {}
                }
                val asked = mutableSetOf<JSONObject>()
                val deferred = mutableSetOf<JSONObject>()
                val askedForPreviews = mutableSetOf<JSONObject>()
                while (running[params.jobId] === params) {
                    // Yield between files if a manual job is waiting on our
                    // single worker. JobScheduler will resume the remaining work.
                    if (automatic && running.containsKey(Downloads.JOB)) throw Stopped()
                    // Ask once in each run; CopyCheck starts the next one.
                    copies.talk(queue, asked, Downloads, automatic) { guard(params, queue, it) }
                    // First, so the server can make them during a long transfer.
                    previews.talk(queue, askedForPreviews, Downloads, automatic) { guard(params, queue, it) }
                    val row = synchronized(Downloads) {
                        if (!Downloads.isCurrent(queue)) null else queue.claim(deferred, automatic)
                    } ?: break
                    try {
                        download(params, queue, row, server, device)
                        synchronized(Downloads) { queue.finish(row) }
                        askedForPreviews.clear()
                    } catch (e: Stopped) {
                        val interrupted = synchronized(Downloads) {
                            val lostNetwork = queue.active === row
                            queue.release(row)
                            lostNetwork
                        }
                        // A user pause or cancellation should not put the
                        // rest of the queue through scheduler backoff.
                        if (interrupted) {
                            retry = true
                            break
                        }
                    } catch (e: ContentUnavailable) {
                        // A recording may be unavailable while others still work.
                        // Keep it queued for pending() to reschedule after this run.
                        synchronized(Downloads) { queue.release(row) }
                        deferred.add(row)
                    } catch (e: Gone) {
                        // The server deletes copies after a week. Ask for a new one.
                        synchronized(Downloads) {
                            if (row.optBoolean("copy")) {
                                queue.release(row)
                                queue.forgotten(row)
                            } else {
                                queue.finish(row, e.message!!)
                            }
                        }
                        asked.remove(row)
                    } catch (e: DownloadError) {
                        synchronized(Downloads) { queue.finish(row, e.message!!) }
                    } catch (e: Exception) {
                        // Authentication and transport are shared by the
                        // whole queue. Leave every partial in place and stop.
                        synchronized(Downloads) { queue.release(row) }
                        throw e
                    }
                }
            } catch (e: Revoked) {
                // A new login starts the queue again. Do not reschedule a
                // revoked grant just because outstanding rows still exist.
                signedOut = true
            } catch (e: Stopped) {
                // The network changed while asking.
                retry = true
            } catch (e: Exception) {
                android.util.Log.e("Downloads", "Queue unavailable (${e.javaClass.simpleName})")
                retry = true
            } finally {
                synchronized(Downloads) {
                    if (running.remove(params.jobId, params)) {
                        notifications.cancel(params.jobId)
                        jobFinished(params, !signedOut && (retry || Downloads.pending(automatic)))
                        Downloads.planCheck(this, signedOut)
                    }
                }
            }
        }
        return true
    }

    override fun onStopJob(params: JobParameters): Boolean {
        // Android can deliver a fresh JobParameters instance for this stop.
        running.remove(params.jobId)
        notifications.cancel(params.jobId)
        return true
    }

    private fun network(params: JobParameters) =
        if (Build.VERSION.SDK_INT >= 28) params.network else connectivity.activeNetwork

    private fun eligible(params: JobParameters, queue: DownloadQueue, net: Network): Boolean {
        val caps = connectivity.getNetworkCapabilities(net) ?: return false
        // Older schedulers only express ANY/UNMETERED. Check the
        // selected network again, including VPN transport changes.
        if (!caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)) return false
        return allowed(queue.wifiOnly(automatic(params)), caps)
    }

    private fun guard(params: JobParameters, queue: DownloadQueue, action: () -> Unit) = synchronized(Downloads) {
        if (running[params.jobId] !== params || !Downloads.isCurrent(queue)) throw Stopped()
        action()
    }

    private fun connect(params: JobParameters, queue: DownloadQueue, url: URL): HttpURLConnection {
        val net = network(params) ?: throw Stopped()
        guard(params, queue) { if (!eligible(params, queue, net)) throw Stopped() }
        return net.openConnection(url) as HttpURLConnection
    }

    private fun download(params: JobParameters, queue: DownloadQueue, row: JSONObject, server: String, device: String) {
        val dest = synchronized(Downloads) { queue.file(row) }
        val size = row.getLong("size")
        if (dest.length() == size) return
        val source = if (row.optBoolean("copy")) "copies/" + Uri.encode(row.getString("copyId"))
            else "files/" + Uri.encode(row.getString("id"))
        val url = URL(server.trimEnd('/') + "/api/$source/content")
        transfer(params, queue, url, size, dest, device, { queue.active === row }) { bytes ->
            notifyProgress(params.jobId, (bytes * 100 / size).toInt())
        }
    }

    /** Loads [url] on the job's network for as long as it is [wanted]. */
    private fun transfer(
        params: JobParameters, queue: DownloadQueue, url: URL, size: Long, dest: File, device: String,
        wanted: () -> Boolean, progress: (Long) -> Unit,
    ) {
        val net = network(params) ?: throw Stopped()
        fun guard(action: () -> Unit) = synchronized(Downloads) {
            if (running[params.jobId] !== params || !Downloads.isCurrent(queue) || !wanted()) throw Stopped()
            action()
        }
        // Bind even DNS and refresh to this network. A default-network
        // handover must never reopen a Wi-Fi transfer on mobile data.
        fun checkNetwork() = guard {
            if (net != network(params) || !eligible(params, queue, net)) throw Stopped()
        }
        val connect: Connect = {
            checkNetwork()
            net.openConnection(it) as HttpURLConnection
        }
        // Recheck automatic transfers before each read and checkpoint, including
        // preview images. A VPN can become metered without changing network id.
        fun checkpoint(action: () -> Unit) = guard {
            if (automatic(params) && (net != network(params) || !eligible(params, queue, net))) throw Stopped()
            action()
        }
        var last = 0L
        Transfer(url, size, dest, connect, { Session.token(this, device, it, connect) }, ::checkpoint) { bytes ->
            val now = SystemClock.elapsedRealtime()
            if (now - last >= 1000) {
                checkNetwork()
                // A long automatic transfer may outlive the manual job's
                // scheduler slot. Yield with its resumable partial intact.
                if (automatic(params) && running.containsKey(Downloads.JOB) &&
                    synchronized(Downloads) { queue.next() != null }) throw Stopped()
                last = now
                progress(bytes)
            }
        }.run()
    }

    private fun notifyProgress(id: Int, percent: Int) {
        if (Build.VERSION.SDK_INT >= 33 && checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) !=
            android.content.pm.PackageManager.PERMISSION_GRANTED) return
        if (Build.VERSION.SDK_INT >= 26) {
            notifications.createNotificationChannel(NotificationChannel("offline", "Downloads", NotificationManager.IMPORTANCE_LOW))
        }
        notifications.notify(id, NotificationCompat.Builder(this, "offline")
            .setSmallIcon(android.R.drawable.stat_sys_download).setContentTitle("Downloading for offline playback")
            .setProgress(100, percent, false).setOnlyAlertOnce(true).setOngoing(true).build())
    }
}
