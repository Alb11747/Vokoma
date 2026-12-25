package app.vokoma

import android.app.PendingIntent
import android.app.PictureInPictureParams
import android.app.RemoteAction
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ActivityInfo
import android.content.pm.PackageManager
import android.graphics.drawable.Icon
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.Build
import android.provider.Settings
import android.util.Log
import android.util.Rational
import android.view.OrientationEventListener
import androidx.annotation.RequiresApi
import androidx.core.content.ContextCompat
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

private const val TOGGLE = "app.vokoma.PLAYER_TOGGLE"
private const val REWIND = "app.vokoma.PLAYER_REWIND"
private const val FORWARD = "app.vokoma.PLAYER_FORWARD"

// What the player screen needs from Android: picture-in-picture, audio focus,
// headphone unplugging, rotation and the network test. Dart side:
// lib/platform/player_host.dart. Everything here runs on the main thread and
// is active only between "start" and "stop".
class PlayerHost(private val activity: MainActivity, engine: FlutterEngine) {
    private val channel = MethodChannel(engine.dartExecutor.binaryMessenger, "app.vokoma/player")
    private val audio = activity.getSystemService(AudioManager::class.java)
    private val connectivity = activity.getSystemService(ConnectivityManager::class.java)
    private val pip = Build.VERSION.SDK_INT >= 26 &&
        activity.packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE)
    private var active = false
    private var playing = false
    private var width = 16
    private var height = 9

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> {
                    start()
                    result.success(mapOf("pip" to pip, "unmetered" to unmetered(connectivity.activeNetwork)))
                }
                "unmetered" -> result.success(unmetered(connectivity.activeNetwork))
                "stop" -> { stop(); result.success(null) }
                "playback" -> {
                    width = call.argument<Int>("width") ?: 16
                    height = call.argument<Int>("height") ?: 9
                    result.success(playback(call.argument<Boolean>("playing")!!))
                }
                "enterPip" -> result.success(enterPip())
                "rotation" -> { rotation(call.arguments as String); result.success(null) }
                else -> result.notImplemented()
            }
        }
    }

    private fun start() {
        if (active) return
        active = true
        val filter = IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY)
        for (action in listOf(TOGGLE, REWIND, FORWARD)) filter.addAction(action)
        ContextCompat.registerReceiver(activity, receiver, filter, ContextCompat.RECEIVER_NOT_EXPORTED)
        connectivity.registerDefaultNetworkCallback(network)
    }

    fun stop() {
        if (!active) return
        playback(false)
        active = false
        activity.unregisterReceiver(receiver)
        connectivity.unregisterNetworkCallback(network)
        rotation("follow")
    }

    private fun send(event: String, value: Any? = null) {
        if (active) channel.invokeMethod(event, value)
    }

    private val receiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) = when (intent.action) {
            AudioManager.ACTION_AUDIO_BECOMING_NOISY -> send("pause")
            TOGGLE -> send("toggle")
            REWIND -> send("seek", false)
            FORWARD -> send("seek", true)
            else -> Unit
        }
    }

    // Network

    private val network = object : ConnectivityManager.NetworkCallback() {
        override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) = report(allowed(true, caps))
        override fun onLost(network: Network) = report(null)
        private fun report(unmetered: Boolean?) = activity.runOnUiThread { send("network", unmetered) }
    }

    // Null without a network.
    private fun unmetered(network: Network?) = connectivity.getNetworkCapabilities(network)?.let { allowed(true, it) }

    // Audio focus. A call, an alarm or another player takes it; notifications
    // only make Android lower the volume and are not reported here.

    private val focusListener = AudioManager.OnAudioFocusChangeListener { change ->
        if (change == AudioManager.AUDIOFOCUS_LOSS || change == AudioManager.AUDIOFOCUS_LOSS_TRANSIENT) send("pause")
    }
    @get:RequiresApi(26)
    private val focusRequest by lazy {
        AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
            .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_MOVIE).build())
            .setOnAudioFocusChangeListener(focusListener).build()
    }

    // False when Android refuses the sound, which it does during a call.
    private fun playback(now: Boolean): Boolean {
        if (!active) return true
        val changed = now != playing
        playing = now
        if (pip) activity.setPictureInPictureParams(pipParams())
        if (!changed) return true
        @Suppress("DEPRECATION")
        return if (now) {
            AudioManager.AUDIOFOCUS_REQUEST_GRANTED ==
                if (Build.VERSION.SDK_INT >= 26) audio.requestAudioFocus(focusRequest)
                else audio.requestAudioFocus(focusListener, AudioManager.STREAM_MUSIC, AudioManager.AUDIOFOCUS_GAIN)
        } else {
            if (Build.VERSION.SDK_INT >= 26) audio.abandonAudioFocusRequest(focusRequest)
            else audio.abandonAudioFocus(focusListener)
            true
        }
    }

    // Picture-in-picture

    @RequiresApi(26)
    private fun pipParams(): PictureInPictureParams {
        fun action(name: String, icon: Int, title: String) = RemoteAction(Icon.createWithResource(activity, icon), title, title,
            PendingIntent.getBroadcast(activity, 0, Intent(name).setPackage(activity.packageName), PendingIntent.FLAG_IMMUTABLE))
        // Android rejects shapes beyond 2.39:1 either way.
        val ratio = (width.toDouble() / height).coerceIn(1 / 2.35, 2.35)
        val params = PictureInPictureParams.Builder().setAspectRatio(Rational((ratio * 1000).toInt(), 1000)).setActions(listOf(
            action(REWIND, android.R.drawable.ic_media_rew, "Back"),
            if (playing) action(TOGGLE, android.R.drawable.ic_media_pause, "Pause")
            else action(TOGGLE, android.R.drawable.ic_media_play, "Play"),
            action(FORWARD, android.R.drawable.ic_media_ff, "Forward"),
        ))
        // Enters by itself when the user leaves, also with the swipe gesture.
        if (Build.VERSION.SDK_INT >= 31) params.setAutoEnterEnabled(playing)
        return params.build()
    }

    // False when the user has turned picture-in-picture off for the app, or
    // when Android refuses it in the activity's current state.
    private fun enterPip() = try {
        pip && activity.enterPictureInPictureMode(pipParams())
    } catch (e: IllegalStateException) {
        Log.w("PlayerHost", "Picture-in-picture refused", e)
        false
    }

    // Before Android 12 there is no automatic entry.
    fun onUserLeaveHint() {
        if (active && playing && Build.VERSION.SDK_INT < 31) enterPip()
    }

    fun onPictureInPictureChanged(inside: Boolean) = send("pip", inside)

    // Rotation

    private var locked = false
    private var wanted: String? = null
    private val sensor = object : OrientationEventListener(activity) {
        override fun onOrientationChanged(degrees: Int) {
            if (degrees < 0) return
            // Degrees between the sides belong to neither.
            val held = when (degrees % 180) {
                in 0..30, in 150..179 -> "portrait"
                in 60..120 -> "landscape"
                else -> return
            }
            if (held == wanted) release()
        }
    }

    // The fullscreen button turns the screen although the phone is still held
    // the other way. Once the phone is turned to match, the screen follows it
    // again. With auto-rotate off the choice stays, because following would
    // turn the screen straight back.
    private fun release() {
        if (Settings.System.getInt(activity.contentResolver, Settings.System.ACCELEROMETER_ROTATION, 0) != 1) return
        sensor.disable()
        wanted = null
        activity.requestedOrientation = ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED
    }

    private fun rotation(mode: String) {
        sensor.disable()
        wanted = null
        when (mode) {
            "lock" -> locked = true
            "follow" -> locked = false
        }
        activity.requestedOrientation = when (mode) {
            "landscape" -> ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
            "portrait" -> ActivityInfo.SCREEN_ORIENTATION_PORTRAIT
            "lock" -> ActivityInfo.SCREEN_ORIENTATION_LOCKED
            else -> ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED
        }
        if (!locked && (mode == "landscape" || mode == "portrait")) {
            wanted = mode
            sensor.enable()
        }
    }
}
