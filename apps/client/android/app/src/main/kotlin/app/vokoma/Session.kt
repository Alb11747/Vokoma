package app.vokoma

import android.content.Context
import com.it_nomads.fluttersecurestorage.FlutterSecureStorage
import com.it_nomads.fluttersecurestorage.FlutterSecureStorageConfig
import com.it_nomads.fluttersecurestorage.SecurePreferencesCallback
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.CompletableFuture

typealias Connect = (URL) -> HttpURLConnection

fun connection(url: URL, connect: Connect) = connect(url).apply {
    instanceFollowRedirects = false
    useCaches = false
    connectTimeout = 15000
    readTimeout = 30000
}

class Revoked : Exception()

// Both Dart and JobService run in this process. Keep exactly one rotation
// authority, including the secure write and logout, even without an Activity.
// The server accepts the previous token only to repeat a lost reply. Never put secrets in jobs.
object Session {
    // Startup reads only local state, even if a job is waiting for the network.
    private val storageLock = Any()
    private lateinit var storage: FlutterSecureStorage
    private val key get() = storage.addPrefixToKey("vokoma.session")
    private var access: String? = null
    private var expires = 0L

    // The existing non-biometric store completes callbacks without UI. All
    // callers are on worker threads. Keep the plugin's original key format.
    private fun <T> awaitResult(start: (SecurePreferencesCallback<T>) -> Unit): T? {
        val result = CompletableFuture<T?>()
        start(object : SecurePreferencesCallback<T> {
            override fun onSuccess(value: T?) { result.complete(value) }
            override fun onError(e: Exception) { result.completeExceptionally(e) }
        })
        return result.get()
    }

    fun read(context: Context): String? = synchronized(storageLock) {
        if (!::storage.isInitialized) {
            val store = FlutterSecureStorage(context.applicationContext)
            awaitResult<Void> { store.initialize(FlutterSecureStorageConfig(mapOf("resetOnError" to "true")), it) }
            storage = store
        }
        awaitResult<String> { storage.read(key, it) }
    }

    @Synchronized fun save(context: Context, value: String?) {
        synchronized(storageLock) {
            if (!::storage.isInitialized) read(context)
            access = null
            if (value == null) storage.delete(key)
            else awaitResult<Void> { storage.write(key, value, it) }
        }
    }

    @Synchronized fun token(context: Context, device: String, rejected: String?, connect: Connect): String {
        val session = JSONObject(read(context) ?: throw Revoked())
        if (session.getString("deviceId") != device) throw Revoked()
        val now = android.os.SystemClock.elapsedRealtime()
        access?.let { if (it != rejected && now < expires) return it }
        val url = URL(session.getString("server").trimEnd('/') + "/api/auth/refresh")
        val request = connection(url, connect)
        try {
            request.requestMethod = "POST"
            request.doOutput = true
            request.setRequestProperty("Content-Type", "application/json")
            val body = JSONObject().put("refreshToken", session.getString("refreshToken"))
            request.outputStream.use { it.write(body.toString().toByteArray()) }
            if (request.responseCode == 401) throw Revoked()
            check(request.responseCode == 200)
            val grant = JSONObject(request.inputStream.bufferedReader().use { it.readText() })
            check(grant.getString("deviceId") == device)
            save(context, session.put("refreshToken", grant.getString("refreshToken")).toString())
            expires = now + (grant.getLong("expiresInSeconds") - 60) * 1000
            return grant.getString("accessToken").also { access = it }
        } finally {
            request.disconnect()
        }
    }
}
