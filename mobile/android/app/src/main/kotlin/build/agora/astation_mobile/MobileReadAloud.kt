package build.agora.astation_mobile

import android.app.Activity
import android.media.AudioManager
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import android.view.WindowManager
import io.flutter.plugin.common.MethodChannel
import java.util.Locale
import java.util.UUID

/** "Listen" in a chat: says one sentence at a time with the phone's own voice. */
internal class MobileReadAloud(private val activity: Activity) {
    private class Sentence(val text: String, val language: String, val speed: Float, val result: MethodChannel.Result) {
        val id = UUID.randomUUID().toString()
    }

    private val main = Handler(Looper.getMainLooper())
    private var engine: TextToSpeech? = null
    private var ready = false
    private var current: Sentence? = null
    private val audio by lazy { activity.getSystemService(AudioManager::class.java) }
    private val focus = AudioManager.OnAudioFocusChangeListener { change ->
        if (change == AudioManager.AUDIOFOCUS_LOSS || change == AudioManager.AUDIOFOCUS_LOSS_TRANSIENT) {
            end(finished = false)
            engine?.stop()
        }
    }

    fun speak(text: String, language: String, speed: Float, result: MethodChannel.Result) {
        end(finished = false)
        current = Sentence(text, language, speed, result)
        if (ready) return say()
        if (engine == null) engine = TextToSpeech(activity) { status ->
            // Without an engine this comes before the constructor has returned.
            main.post {
                ready = engine != null && status == TextToSpeech.SUCCESS
                if (ready) say() else { fail("no_voice"); close() }
            }
        }
    }

    fun stop() {
        end(finished = false)
        engine?.stop()
        activity.window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        @Suppress("DEPRECATION")
        audio.abandonAudioFocus(focus)
    }

    fun close() {
        end(finished = false)
        engine?.shutdown()
        engine = null
        ready = false
    }

    private fun say() {
        val sentence = current ?: return
        val engine = engine ?: return
        engine.setOnUtteranceProgressListener(progress)
        if (!hasVoice(engine, Locale.forLanguageTag(sentence.language))) return fail("no_voice")
        engine.setSpeechRate(sentence.speed)
        // Other sound waits meanwhile. The new request form needs Android 8.
        @Suppress("DEPRECATION")
        audio.requestAudioFocus(focus, AudioManager.STREAM_MUSIC, AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
        // Leaving the app ends the reading, and so would the phone locking itself.
        activity.window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        if (engine.speak(sentence.text, TextToSpeech.QUEUE_FLUSH, Bundle(), sentence.id) != TextToSpeech.SUCCESS) fail("unavailable")
    }

    /** Only a voice on the phone: some engines also have voices that send the text to a server. */
    private fun hasVoice(engine: TextToSpeech, locale: Locale): Boolean {
        if (engine.setLanguage(locale) < TextToSpeech.LANG_AVAILABLE) return false
        if (engine.voice?.isNetworkConnectionRequired != true) return true
        val local = engine.voices.orEmpty().filter {
            it.locale.language == locale.language && !it.isNetworkConnectionRequired &&
                TextToSpeech.Engine.KEY_FEATURE_NOT_INSTALLED !in it.features.orEmpty()
        }.maxByOrNull { it.locale.country == locale.country } ?: return false
        return engine.setVoice(local) == TextToSpeech.SUCCESS
    }

    private fun end(finished: Boolean) {
        val sentence = current
        current = null
        sentence?.result?.success(finished)
    }

    private fun fail(code: String) {
        val sentence = current
        current = null
        sentence?.result?.error(code, null, null)
    }

    /** Called on a thread of the engine's. A sentence that was stopped has its answer already. */
    private val progress = object : UtteranceProgressListener() {
        private fun ended(id: String?, answer: () -> Unit) { main.post { if (current?.id == id) answer() } }
        override fun onStart(id: String?) {}
        override fun onDone(id: String?) = ended(id) { end(finished = true) }
        override fun onStop(id: String?, interrupted: Boolean) = ended(id) { end(finished = false) }
        @Deprecated("Deprecated in Java")
        override fun onError(id: String?) = ended(id) { fail("unavailable") }
    }
}
