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
            try {
                val session = Session.read(this)?.let { JSONObject(it) } ?: return@execute
                val server = session.getString("server")
                val device = session.getString("deviceId")
                val queue = synchronized(Downloads) { Downloads.queue(this, server) }
                while (running === params) {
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
                    } catch (e: Exception) {
                        synchronized(Downloads) {
                            if (running !== params || !eligible(params, queue)) {
                                queue.release(row)
                                retry = true
                            } else {
                                val error = when (e) {
                                    is DownloadError -> e.message!!
                                    is Revoked -> "Sign in again"
                                    else -> "Transfer failed (${e.javaClass.simpleName})"
                                }
                                queue.finish(row, error)
                            }
                        }
                        if (retry) break
                    }
                }
            } catch (e: Exception) {
                android.util.Log.e("Downloads", "Queue unavailable (${e.javaClass.simpleName})")
                retry = true
            } finally {
                synchronized(Downloads) {
                    if (running === params) {
                        running = null
                        notifications.cancel(42)
                        jobFinished(params, retry || Downloads.pending())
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
        return allowed(queue.wifi, caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI),
            caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR),
            caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED))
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
        val url = URL(server.trimEnd('/') + "/api/files/" + Uri.encode(row.getString("id")) + "/content")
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
