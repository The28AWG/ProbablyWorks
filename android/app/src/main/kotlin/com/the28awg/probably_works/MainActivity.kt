package com.the28awg.probably_works

import android.content.Intent
import android.os.Build
import android.speech.tts.TextToSpeech
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.util.Locale

class MainActivity : FlutterActivity() {

    private var tts: TextToSpeech? = null
    private var ttsReady = false
    private var pendingSpeech: Pair<String, String?>? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, TTS_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "speak" -> {
                    speak(call.argument<String>("text") ?: "", call.argument<String>("locale"))
                    result.success(null)
                }
                "stop" -> {
                    tts?.stop()
                    pendingSpeech = null
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> {
                    val intent = Intent(this, RunService::class.java)
                        .putExtra(RunService.EXTRA_TITLE, call.argument<String>("title"))
                        .putExtra(RunService.EXTRA_TEXT, call.argument<String>("text"))
                        .putExtra(RunService.EXTRA_CHANNEL, call.argument<String>("channel"))
                    try {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            startForegroundService(intent)
                        } else {
                            startService(intent)
                        }
                        result.success(null)
                    } catch (error: Exception) {
                        // Например, запуск из фона запрещён системой: ход продолжится без сервиса.
                        result.error("start_failed", error.message, null)
                    }
                }
                "stop" -> {
                    stopService(Intent(this, RunService::class.java))
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    // Озвучивает ответ голосового пульта.
    //
    // Инициализация TextToSpeech асинхронная, поэтому первая фраза ждёт
    // готовности движка. Если движка или языка нет, вызов молча завершается:
    // текст ответа уже показан на экране.
    private fun speak(text: String, locale: String?) {
        if (text.isBlank()) return
        val existing = tts
        if (existing == null) {
            pendingSpeech = text to locale
            tts = TextToSpeech(this) { status ->
                ttsReady = status == TextToSpeech.SUCCESS
                val pending = pendingSpeech
                pendingSpeech = null
                if (ttsReady && pending != null) speakNow(pending.first, pending.second)
            }
            return
        }
        if (ttsReady) {
            speakNow(text, locale)
        } else {
            pendingSpeech = text to locale
        }
    }

    private fun speakNow(text: String, locale: String?) {
        val engine = tts ?: return
        if (!locale.isNullOrBlank()) {
            val language = Locale.forLanguageTag(locale)
            val availability = engine.isLanguageAvailable(language)
            if (availability != TextToSpeech.LANG_MISSING_DATA &&
                availability != TextToSpeech.LANG_NOT_SUPPORTED
            ) {
                engine.language = language
            }
        }
        engine.speak(text, TextToSpeech.QUEUE_FLUSH, null, "probably-works-voice")
    }

    override fun onDestroy() {
        tts?.stop()
        tts?.shutdown()
        tts = null
        super.onDestroy()
    }

    companion object {
        private const val CHANNEL = "probably_works/run_service"
        private const val TTS_CHANNEL = "probably_works/tts"
    }
}
