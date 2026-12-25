package app.vokoma

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.job.JobParameters
import android.app.job.JobService
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.Uri
import android.os.Build
import android.os.SystemClock
import androidx.core.app.NotificationCompat
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL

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
    @Volatile private var running: JobParameters? = null
    private val notifications by lazy { getSystemService(NotificationManager::class.java) }
    private val connectivity by lazy { getSystemService(ConnectivityManager::class.java) }

    override fun onStartJob(params: JobParameters): Boolean {
        running = params
        Downloads.worker.execute {
            var retry = false
            var signedOut = false
            try {
                val session = JSONObject(Session.read(this) ?: throw Revoked())
                val server = session.getString("server")
                val device = session.getString("deviceId")
                val queue = synchronized(Downloads) { Downloads.queue(this, server) }
                val copies = Copies(server, { url -> connect(params, queue, url) }) { rejected ->
                    Session.token(this, device, rejected) { url -> connect(params, queue, url) }
                }
                val asked = mutableSetOf<JSONObject>()
                while (running === params) {
                    // Ask once in each run; CopyCheck starts the next one.
                    talk(params, queue, copies, asked)
                    val row = synchronized(Downloads) {
                        if (!Downloads.isCurrent(queue)) null else queue.claim()
                    } ?: break
                    try {
                        download(params, queue, row, server, device)
                        synchronized(Downloads) { queue.finish(row) }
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
                    if (running === params) {
                        running = null
                        notifications.cancel(42)
                        jobFinished(params, !signedOut && (retry || Downloads.pending()))
                        Downloads.planCheck(this, signedOut)
                    }
                }
            }
        }
        return true
    }

    override fun onStopJob(params: JobParameters): Boolean {
        running = null
        notifications.cancel(42)
        return true
    }

    private fun network(params: JobParameters) =
        if (Build.VERSION.SDK_INT >= 28) params.network else connectivity.activeNetwork

    private fun eligible(params: JobParameters, queue: DownloadQueue): Boolean {
        val caps = connectivity.getNetworkCapabilities(network(params)) ?: return false
        // Older schedulers only express ANY/UNMETERED. Check the
        // selected network again, including VPN transport changes.
        if (!caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)) return false
        return allowed(queue.wifi, caps)
    }

    private fun guard(params: JobParameters, queue: DownloadQueue, action: () -> Unit) = synchronized(Downloads) {
        if (running !== params || !Downloads.isCurrent(queue)) throw Stopped()
        action()
    }

    private fun connect(params: JobParameters, queue: DownloadQueue, url: URL): HttpURLConnection {
        guard(params, queue) { if (!eligible(params, queue)) throw Stopped() }
        return (network(params) ?: throw Stopped()).openConnection(url) as HttpURLConnection
    }

    private fun talk(params: JobParameters, queue: DownloadQueue, copies: Copies, asked: MutableSet<JSONObject>) {
        while (true) {
            val report = synchronized(Downloads) { queue.report() } ?: break
            if (!copies.tell(report)) break
            guard(params, queue) { queue.reported(report) }
        }
        for (row in synchronized(Downloads) { queue.toPrepare() }) {
            if (asked.none { it === row }) {
                asked.add(row)
                copies.ask(row, queue) { guard(params, queue, it) }
            }
        }
    }

    private fun download(params: JobParameters, queue: DownloadQueue, row: JSONObject, server: String, device: String) {
        val net = network(params) ?: throw Stopped()
        fun guard(action: () -> Unit) = synchronized(Downloads) {
            if (running !== params || !Downloads.isCurrent(queue) || queue.active !== row) throw Stopped()
            action()
        }
        // Bind even DNS and refresh to this network. A default-network
        // handover must never reopen a Wi-Fi transfer on mobile data.
        fun checkNetwork() = guard {
            if (net != network(params) || !eligible(params, queue)) throw Stopped()
        }
        val connect: Connect = {
            checkNetwork()
            net.openConnection(it) as HttpURLConnection
        }
        val dest = synchronized(Downloads) { queue.file(row) }
        val size = row.getLong("size")
        if (dest.length() == size) return
        val source = if (row.optBoolean("copy")) "copies/" + Uri.encode(row.getString("copyId"))
            else "files/" + Uri.encode(row.getString("id"))
        val url = URL(server.trimEnd('/') + "/api/$source/content")
        var last = 0L
        Transfer(url, size, dest, connect, { Session.token(this, device, it, connect) }, ::guard) { bytes ->
            val now = SystemClock.elapsedRealtime()
            if (now - last >= 1000) {
                checkNetwork()
                last = now
                notifyProgress((bytes * 100 / size).toInt())
            }
        }.run()
    }

    private fun notifyProgress(percent: Int) {
        if (Build.VERSION.SDK_INT >= 33 && checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) !=
            android.content.pm.PackageManager.PERMISSION_GRANTED) return
        if (Build.VERSION.SDK_INT >= 26) {
            notifications.createNotificationChannel(NotificationChannel("offline", "Downloads", NotificationManager.IMPORTANCE_LOW))
        }
        notifications.notify(42, NotificationCompat.Builder(this, "offline")
            .setSmallIcon(android.R.drawable.stat_sys_download).setContentTitle("Downloading for offline playback")
            .setProgress(100, percent, false).setOnlyAlertOnce(true).setOngoing(true).build())
    }
}
