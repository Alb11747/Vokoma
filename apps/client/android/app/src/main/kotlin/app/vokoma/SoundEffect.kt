package app.vokoma

import android.content.Context
import android.media.AudioManager
import android.media.audiofx.AudioEffect
import android.media.audiofx.DynamicsProcessing
import android.os.Build
import android.util.Log
import androidx.annotation.RequiresApi
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

// Gain, night mode and a limiter on the sound of one audio session, which the
// player's audio output joins. Dart side: MpvEngine.
class SoundEffect(context: Context, engine: FlutterEngine) {
    private val audio = context.getSystemService(AudioManager::class.java)
    // A new player can start before the last one has stopped.
    private val effects = mutableMapOf<Int, DynamicsProcessing>()

    init {
        MethodChannel(engine.dartExecutor.binaryMessenger, "app.vokoma/sound").setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> result.success(if (Build.VERSION.SDK_INT >= 28) start() else null)
                "set" -> {
                    val effect = effects[call.argument<Int>("session")]
                    result.success(Build.VERSION.SDK_INT >= 28 && effect != null &&
                        set(effect, call.argument<Double>("gain")!!.toFloat(), call.argument<Boolean>("night")!!))
                }
                "stop" -> {
                    effects.remove(call.argument<Int>("session"))?.release()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    // Null if the phone cannot do it. The player then keeps its own output.
    @RequiresApi(28)
    private fun start(): Int? = try {
        val session = audio.generateAudioSessionId()
        // Android itself contains only this variant.
        val config = DynamicsProcessing.Config.Builder(DynamicsProcessing.VARIANT_FAVOR_FREQUENCY_RESOLUTION, 2,
            false, 0, true, 1, false, 0, true).build()
        val effect = DynamicsProcessing(0, session, config)
        if (set(effect, 0f, false)) {
            effects[session] = effect
            session
        } else {
            effect.release()
            null
        }
    } catch (e: RuntimeException) {
        Log.w("SoundEffect", "No effect on the sound", e)
        null
    }

    // False if the effect does not work.
    @RequiresApi(28)
    private fun set(effect: DynamicsProcessing, gain: Float, night: Boolean): Boolean = try {
        // Times in ms, levels in dB. The compressor's one band covers everything.
        effect.setMbcBandAllChannelsTo(0, DynamicsProcessing.MbcBand(night, 20000f, 20f, 250f, 3f, -30f, 6f, -90f, 1f, 0f, 10f))
        effect.setLimiterAllChannelsTo(DynamicsProcessing.Limiter(true, true, 0, 1f, 60f, 20f, -1.5f, 0f))
        effect.setInputGainAllChannelsTo(gain)
        val wanted = gain != 0f || night
        effect.setEnabled(wanted) == AudioEffect.SUCCESS && effect.enabled == wanted
    } catch (e: RuntimeException) {
        // For example when Android's sound service has restarted.
        Log.w("SoundEffect", "Could not change the sound", e)
        false
    }

    fun release() {
        if (Build.VERSION.SDK_INT >= 28) effects.values.forEach { it.release() }
        effects.clear()
    }
}
