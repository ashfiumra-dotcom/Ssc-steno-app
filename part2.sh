#!/usr/bin/env bash
set -e

cat << 'F' > app/src/main/java/com/sscsteno/simulator/tts/WpmDictationEngine.kt
package com.sscsteno.simulator.tts

import android.content.Context
import android.os.Bundle
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import com.sscsteno.simulator.model.*
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.*
import java.util.Locale
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import kotlin.math.roundToLong

class WpmDictationEngine(context: Context) : TextToSpeech.OnInitListener {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private var tts: TextToSpeech? = null
    private var isTtsReady = false
    private val _availableVoices = MutableStateFlow<List<VoiceOption>>(emptyList())
    val availableVoices: StateFlow<List<VoiceOption>> = _availableVoices.asStateFlow()
    private val _progress = MutableStateFlow(DictationProgress())
    val progress: StateFlow<DictationProgress> = _progress.asStateFlow()
    private val _ttsError = MutableStateFlow<String?>(null)
    val ttsError: StateFlow<String?> = _ttsError.asStateFlow()
    private val pendingUtterances = ConcurrentHashMap<String, CompletableDeferred<Long>>()
    private val utteranceStartTimes = ConcurrentHashMap<String, Long>()
    private var chunks: List<SpokenChunk> = emptyList()
    private var currentChunkIndex = 0
    private var targetWpm = 80
    private var currentLanguage = DictationLanguage.ENGLISH
    private var selectedVoiceName: String? = null
    private var dictationJob: Job? = null
    private var accumulatedElapsedMs = 0L
    private var spokenWordsCount = 0
    private var calibratedSpeechRate = 1.0f

    init { tts = TextToSpeech(context.applicationContext, this) }

    override fun onInit(status: Int) {
        if (status == TextToSpeech.SUCCESS) {
            isTtsReady = true
            tts?.setOnUtteranceProgressListener(object : UtteranceProgressListener() {
                override fun onStart(utteranceId: String?) { utteranceId?.let { utteranceStartTimes[it] = System.currentTimeMillis() } }
                override fun onDone(utteranceId: String?) {
                    utteranceId?.let {
                        val dur = (System.currentTimeMillis() - (utteranceStartTimes.remove(it) ?: System.currentTimeMillis())).coerceAtLeast(50L)
                        pendingUtterances.remove(it)?.complete(dur)
                    }
                }
                @Deprecated("Deprecated in Java")
                override fun onError(utteranceId: String?) { utteranceId?.let { utteranceStartTimes.remove(it); pendingUtterances.remove(it)?.complete(200L) } }
                override fun onError(utteranceId: String?, errorCode: Int) { utteranceId?.let { utteranceStartTimes.remove(it); pendingUtterances.remove(it)?.complete(200L) } }
            })
            configureLanguage(currentLanguage, selectedVoiceName)
        } else { _ttsError.value = "Android TTS failed to initialize ($status)." }
    }

    fun configureLanguage(language: DictationLanguage, voiceName: String? = null) {
        currentLanguage = language; selectedVoiceName = voiceName
        val engine = tts ?: return
        if (!isTtsReady) return
        val desired = Locale.forLanguageTag(language.localeTag)
        val res = engine.setLanguage(desired)
        if (res == TextToSpeech.LANG_MISSING_DATA || res == TextToSpeech.LANG_NOT_SUPPORTED) {
            engine.setLanguage(Locale.forLanguageTag(if (language == DictationLanguage.HINDI) "hi" else "en"))
        }
        val matching = engine.voices?.filter { it.locale.language.equals(desired.language, true) }
            ?.sortedWith(compareByDescending<android.speech.tts.Voice> { it.locale.country.equals("IN", true) }
                .thenBy { it.isNetworkConnectionRequired }.thenBy { it.name }).orEmpty()
        _availableVoices.value = matching.map { v ->
            val reg = v.locale.country.ifBlank { v.locale.language }.uppercase()
            val tag = if (v.isNetworkConnectionRequired) "Online" else "Offline"
            VoiceOption(v.name, "$reg • ${v.name.takeLast(14)} ($tag)", v.isNetworkConnectionRequired, v.locale.toLanguageTag())
        }
        val chosen = matching.firstOrNull { it.name == voiceName } ?: matching.firstOrNull()
        if (chosen != null) { engine.voice = chosen; selectedVoiceName = chosen.name }
    }

    fun testVoice(language: DictationLanguage) {
        if (!isTtsReady) return
        configureLanguage(language, selectedVoiceName)
        val sample = if (language == DictationLanguage.HINDI) "नमस्ते, यह एसएससी स्टेनोग्राफर कौशल परीक्षा अभ्यास की आवाज़ है।"
        else "Hello, this is the Indian English voice for your SSC Stenographer skill test."
        tts?.setSpeechRate(1.0f)
        tts?.speak(sample, TextToSpeech.QUEUE_FLUSH, null, "prev_${System.currentTimeMillis()}")
    }

    fun preparePassage(passage: String, wpm: Int) {
        stopInternal()
        targetWpm = wpm.coerceIn(40, 160)
        chunks = buildSpokenChunks(passage)
        currentChunkIndex = 0; accumulatedElapsedMs = 0L; spokenWordsCount = 0
        calibratedSpeechRate = (targetWpm / 115f).coerceIn(0.80f, 1.22f)
        _progress.value = DictationProgress(
            status = DictationStatus.IDLE, totalChunks = chunks.size,
            totalSentences = (chunks.maxOfOrNull { it.sentenceIndex } ?: -1) + 1,
            totalParagraphs = (chunks.maxOfOrNull { it.paragraphIndex } ?: -1) + 1,
            totalWords = chunks.sumOf { it.wordCount }
        )
    }

    fun startOrResume() {
        if (!isTtsReady) { _ttsError.value = "TTS not ready yet."; return }
        if (chunks.isEmpty() || _progress.value.status == DictationStatus.SPEAKING) return
        if (_progress.value.status == DictationStatus.COMPLETED) { currentChunkIndex = 0; accumulatedElapsedMs = 0L; spokenWordsCount = 0 }
        launchDictationLoop()
    }

    fun pause() {
        if (_progress.value.status != DictationStatus.SPEAKING) return
        scope.launch { cancelActiveLoopAndTts(); _progress.value = _progress.value.copy(status = DictationStatus.PAUSED) }
    }

    fun replayPreviousSentence() {
        if (chunks.isEmpty()) return
        scope.launch {
            val wasSpeaking = _progress.value.status == DictationStatus.SPEAKING
            cancelActiveLoopAndTts()
            val curS = chunks.getOrNull(currentChunkIndex.coerceAtMost(chunks.lastIndex))?.sentenceIndex ?: 0
            currentChunkIndex = chunks.indexOfFirst { it.sentenceIndex == (curS - 1).coerceAtLeast(0) }.coerceAtLeast(0)
            spokenWordsCount = chunks.take(currentChunkIndex).sumOf { it.wordCount }
            if (wasSpeaking) launchDictationLoop() else updateSnapshot(DictationStatus.PAUSED)
        }
    }

    fun repeatPreviousParagraph() {
        if (chunks.isEmpty()) return
        scope.launch {
            val wasSpeaking = _progress.value.status == DictationStatus.SPEAKING
            cancelActiveLoopAndTts()
            val curP = chunks.getOrNull(currentChunkIndex.coerceAtMost(chunks.lastIndex))?.paragraphIndex ?: 0
            val pStart = chunks.indexOfFirst { it.paragraphIndex == curP }.coerceAtLeast(0)
            val targetP = if (currentChunkIndex == pStart) (curP - 1).coerceAtLeast(0) else curP
            currentChunkIndex = chunks.indexOfFirst { it.paragraphIndex == targetP }.coerceAtLeast(0)
            spokenWordsCount = chunks.take(currentChunkIndex).sumOf { it.wordCount }
            if (wasSpeaking) launchDictationLoop() else updateSnapshot(DictationStatus.PAUSED)
        }
    }

    fun restart() {
        if (chunks.isEmpty()) return
        scope.launch { cancelActiveLoopAndTts(); currentChunkIndex = 0; accumulatedElapsedMs = 0L; spokenWordsCount = 0; launchDictationLoop() }
    }

    fun stop() { scope.launch { cancelActiveLoopAndTts(); _progress.value = _progress.value.copy(status = DictationStatus.IDLE) } }

    private fun stopInternal() {
        dictationJob?.cancel(); dictationJob = null; tts?.stop()
        pendingUtterances.values.forEach { it.cancel() }; pendingUtterances.clear(); utteranceStartTimes.clear()
    }

    private suspend fun cancelActiveLoopAndTts() {
        dictationJob?.cancelAndJoin(); dictationJob = null; tts?.stop()
        pendingUtterances.values.forEach { it.cancel() }; pendingUtterances.clear(); utteranceStartTimes.clear()
    }

    private fun launchDictationLoop() {
        dictationJob?.cancel()
        dictationJob = scope.launch {
            val engine = tts ?: return@launch
            var sessionBudgetMs = 0.0
            var sessionActualMs = 0L
            while (currentChunkIndex < chunks.size) {
                val chunk = chunks[currentChunkIndex]
                updateSnapshot(DictationStatus.SPEAKING)
                sessionBudgetMs += (chunk.wordCount.toDouble() / targetWpm) * 60_000.0
                engine.setSpeechRate(calibratedSpeechRate)
                val uid = UUID.randomUUID().toString()
                val def = CompletableDeferred<Long>()
                pendingUtterances[uid] = def
                val params = Bundle().apply { putString(TextToSpeech.Engine.KEY_PARAM_UTTERANCE_ID, uid) }
                val startT = System.currentTimeMillis()
                engine.speak(chunk.text, TextToSpeech.QUEUE_FLUSH, params, uid)
                val speakDur = def.await()
                if (chunk.wordCount >= 4 && speakDur > 300L) {
                    val obsWpm = (chunk.wordCount * 60_000.0) / speakDur
                    val desired = (calibratedSpeechRate * (targetWpm / obsWpm).toFloat()).coerceIn(0.78f, 1.25f)
                    calibratedSpeechRate = (calibratedSpeechRate * 0.75f) + (desired * 0.25f)
                }
                val minPause = when { chunk.isParagraphEnd -> 950L; chunk.isSentenceEnd -> 500L; else -> 120L }
                val elapsed = System.currentTimeMillis() - startT
                val pauseMs = maxOf(minPause, (sessionBudgetMs - (sessionActualMs + elapsed)).roundToLong())
                if (pauseMs > 0L && currentChunkIndex < chunks.lastIndex) delay(pauseMs)
                val stepMs = System.currentTimeMillis() - startT
                sessionActualMs += stepMs; accumulatedElapsedMs += stepMs
                spokenWordsCount += chunk.wordCount; currentChunkIndex++
                val eff = if (accumulatedElapsedMs > 1000L) (spokenWordsCount * 60_000.0) / accumulatedElapsedMs else 0.0
                _progress.value = _progress.value.copy(spokenWordsSoFar = spokenWordsCount, elapsedDictationMs = accumulatedElapsedMs, measuredEffectiveWpm = eff)
            }
            _progress.value = _progress.value.copy(status = DictationStatus.COMPLETED, currentChunkIndex = chunks.size, spokenWordsSoFar = spokenWordsCount)
        }
    }

    private fun updateSnapshot(status: DictationStatus) {
        val c = chunks.getOrNull(currentChunkIndex.coerceAtMost((chunks.size - 1).coerceAtLeast(0)))
        val eff = if (accumulatedElapsedMs > 1000L) (spokenWordsCount * 60_000.0) / accumulatedElapsedMs else 0.0
        _progress.value = _progress.value.copy(
            status = status, currentChunkIndex = currentChunkIndex,
            currentSentenceIndex = c?.sentenceIndex ?: 0, currentParagraphIndex = c?.paragraphIndex ?: 0,
            spokenWordsSoFar = spokenWordsCount, elapsedDictationMs = accumulatedElapsedMs, measuredEffectiveWpm = eff
        )
    }

    private fun buildSpokenChunks(passage: String): List<SpokenChunk> {
        val res = mutableListOf<SpokenChunk>()
        val paras = passage.trim().split(Regex("\\n\\s*\\n+")).map { it.trim() }.filter { it.isNotEmpty() }
        var gSent = 0
        paras.forEachIndexed { pIdx, p ->
            val sents = p.split(Regex("(?<=[.?!।])\\s+")).map { it.trim() }.filter { it.isNotEmpty() }
            sents.forEachIndexed { sIdx, s ->
                val isParaEnd = (sIdx == sents.lastIndex)
                val clauses = mutableListOf<String>()
                for (part in s.split(Regex("(?<=[,;:])\\s+")).filter { it.isNotBlank() }) {
                    val words = part.trim().split(Regex("\\s+")).filter { it.isNotBlank() }
                    if (words.size <= 9) clauses.add(part.trim())
                    else {
                        var i = 0
                        while (i < words.size) {
                            val end = (i + 7).coerceAtMost(words.size)
                            clauses.add(words.subList(i, end).joinToString(" "))
                            i = end
                        }
                    }
                }
                clauses.forEachIndexed { cIdx, cl ->
                    val wc = cl.split(Regex("\\s+")).count { it.isNotBlank() }.coerceAtLeast(1)
                    val isSentEnd = (cIdx == clauses.lastIndex)
                    res.add(SpokenChunk(cl, wc, gSent, pIdx, isSentEnd, isParaEnd && isSentEnd))
                }
                gSent++
            }
        }
        return res
    }

    fun shutdown() { stopInternal(); tts?.shutdown(); tts = null }
}
F

cat << 'F' > app/src/main/java/com/sscsteno/simulator/youtube/YouTubeHelper.kt
package com.sscsteno.simulator.youtube

import android.annotation.SuppressLint
import android.os.Handler
import android.os.Looper
import android.view.ViewGroup
import android.webkit.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView

object YouTubeUrlParser {
    private val patterns = listOf(
        Regex("(?:v=|/v/|/embed/|/shorts/|/live/|youtu\\.be/)([A-Za-z0-9_-]{11})"),
        Regex("^([A-Za-z0-9_-]{11})$")
    )
    fun extractVideoId(input: String): String? {
        val trimmed = input.trim()
        for (p in patterns) {
            val m = p.find(trimmed)
            if (m != null) return m.groupValues[1]
        }
        return null
    }
}

@SuppressLint("SetJavaScriptEnabled")
@Composable
fun YouTubeDictationPlayer(
    videoId: String,
    playbackSpeed: Float,
    examLocked: Boolean,
    onStartedPlaying: () -> Unit
) {
    val context = LocalContext.current
    val mainHandler = remember { Handler(Looper.getMainLooper()) }
    var webViewRef by remember { mutableStateOf<WebView?>(null) }
    var playerErrorMsg by remember { mutableStateOf<String?>(null) }
    var isPlaying by remember { mutableStateOf(false) }

    val baseOrigin = "https://${context.packageName}"
    val html = remember(videoId, baseOrigin) {
        """
        <!DOCTYPE html>
        <html>
        <head>
            <meta name="viewport" content="width=device-width, initial-scale=1.0">
            <meta name="referrer" content="strict-origin-when-cross-origin">
            <style>html,body,iframe{margin:0;padding:0;width:100%;height:100%;background:#000;border:0;overflow:hidden;}</style>
        </head>
        <body>
            <iframe id="player"
                src="https://www.youtube.com/embed/$videoId?enablejsapi=1&playsinline=1&rel=0&modestbranding=1&origin=$baseOrigin"
                allow="autoplay; encrypted-media; picture-in-picture"
                referrerpolicy="strict-origin-when-cross-origin"
                allowfullscreen></iframe>
            <script src="https://www.youtube.com/iframe_api"></script>
            <script>
                var player;
                function onYouTubeIframeAPIReady() {
                    player = new YT.Player('player', {
                        events: {
                            onStateChange: function(e) { AndroidYT.onStateChanged(e.data); },
                            onError: function(e) { AndroidYT.onErrorCode(e.data); }
                        }
                    });
                }
                function ytPlay() { if (player && player.playVideo) player.playVideo(); }
                function ytPause() { if (player && player.pauseVideo) player.pauseVideo(); }
                function ytRestart() { if (player && player.seekTo) { player.seekTo(0, true); player.playVideo(); } }
                function ytSeekBy(sec) { if (player && player.getCurrentTime) player.seekTo(Math.max(0, player.getCurrentTime() + sec), true); }
                function ytSetSpeed(spd) { if (player && player.setPlaybackRate) player.setPlaybackRate(spd); }
            </script>
        </body>
        </html>
        """.trimIndent()
    }

    LaunchedEffect(playbackSpeed, webViewRef) {
        webViewRef?.evaluateJavascript("ytSetSpeed($playbackSpeed);", null)
    }

    DisposableEffect(Unit) { onDispose { webViewRef?.destroy() } }

    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        AndroidView(
            modifier = Modifier.fillMaxWidth().height(185.dp).clip(RoundedCornerShape(10.dp)),
            factory = { ctx ->
                WebView(ctx).apply {
                    layoutParams = ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
                    settings.javaScriptEnabled = true
                    settings.domStorageEnabled = true
                    settings.mediaPlaybackRequiresUserGesture = false
                    settings.mixedContentMode = WebSettings.MIXED_CONTENT_COMPATIBILITY_MODE
                    CookieManager.getInstance().setAcceptCookie(true)
                    webChromeClient = WebChromeClient()
                    webViewClient = WebViewClient()
                    addJavascriptInterface(object {
                        @JavascriptInterface
                        fun onStateChanged(state: Int) {
                            mainHandler.post {
                                isPlaying = (state == 1)
                                if (state == 1) {
                                    playerErrorMsg = null
                                    evaluateJavascript("ytSetSpeed($playbackSpeed);", null)
                                    onStartedPlaying()
                                }
                            }
                        }
                        @JavascriptInterface
                        fun onErrorCode(code: Int) {
                            mainHandler.post {
                                playerErrorMsg = when (code) {
                                    101, 150, 153 -> "Is video ke owner ne external apps me playback lock (Error $code) kiya hai. Koi aur video link try karein."
                                    else -> "YouTube error ($code). Internet ya link check karein."
                                }
                            }
                        }
                    }, "AndroidYT")
                    loadDataWithBaseURL("$baseOrigin/", html, "text/html", "UTF-8", null)
                    webViewRef = this
                }
            }
        )
        playerErrorMsg?.let { Text(it, color = Color(0xFFB91C1C), fontSize = 11.sp) }
        Row(horizontalArrangement = Arrangement.spacedBy(6.dp), modifier = Modifier.fillMaxWidth()) {
            Button(
                onClick = { webViewRef?.evaluateJavascript(if (isPlaying) "ytPause();" else "ytPlay();", null) },
                enabled = !isPlaying || !examLocked,
                modifier = Modifier.weight(1f)
            ) { Text(if (isPlaying) "Pause" else "Play Video Audio") }
            OutlinedButton(onClick = { webViewRef?.evaluateJavascript("ytSeekBy(-5);", null) }, enabled = !examLocked) { Text("-5s") }
            OutlinedButton(onClick = { webViewRef?.evaluateJavascript("ytSeekBy(-15);", null) }, enabled = !examLocked) { Text("-15s") }
            OutlinedButton(onClick = { webViewRef?.evaluateJavascript("ytRestart();", null) }, enabled = !examLocked) { Text("Restart") }
        }
    }
}
F
echo "PART 2 DONE!"
