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

cat << 'F' > app/src/main/java/com/sscsteno/simulator/audio/VoiceRecorderAndPlayer.kt
package com.sscsteno.simulator.audio

import android.content.Context
import android.media.MediaMetadataRetriever
import android.media.MediaPlayer
import android.media.MediaRecorder
import android.net.Uri
import android.os.Build
import android.provider.OpenableColumns
import com.sscsteno.simulator.model.AudioPlaybackState
import com.sscsteno.simulator.model.RecordedAudioItem
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.*
import java.io.File
import java.text.SimpleDateFormat
import java.util.*

class VoiceRecorderManager(private val context: Context) {
    private val recDir = File(context.filesDir, "recordings").apply { mkdirs() }
    private var recorder: MediaRecorder? = null
    private var activeFile: File? = null

    fun startRecording() {
        stopRecording()
        val stamp = SimpleDateFormat("ddMMM_HHmmss", Locale.getDefault()).format(Date())
        val file = File(recDir, "Voice_$stamp.m4a")
        activeFile = file
        val rec = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) MediaRecorder(context) else @Suppress("DEPRECATION") MediaRecorder()
        rec.apply {
            setAudioSource(MediaRecorder.AudioSource.MIC)
            setOutputFormat(MediaRecorder.OutputFormat.MPEG_4)
            setAudioEncoder(MediaRecorder.AudioEncoder.AAC)
            setAudioEncodingBitRate(128_000)
            setAudioSamplingRate(44_100)
            setOutputFile(file.absolutePath)
            prepare()
            start()
        }
        recorder = rec
    }

    fun stopRecording(): RecordedAudioItem? {
        val rec = recorder ?: return null
        val file = activeFile
        recorder = null; activeFile = null
        try { rec.stop() } catch (_: Exception) { file?.delete(); return null } finally {
            try { rec.reset() } catch (_: Exception) {}
            try { rec.release() } catch (_: Exception) {}
        }
        return file?.takeIf { it.exists() && it.length() > 0 }?.let {
            RecordedAudioItem(it.name, it.nameWithoutExtension, it.absolutePath, getDurationSec(it.absolutePath))
        }
    }

    fun importAudioUri(uri: Uri): RecordedAudioItem? {
        val name = queryName(uri).replace(Regex("[^A-Za-z0-9._-]"), "_")
        val dest = File(recDir, "Imp_${System.currentTimeMillis()}_$name")
        context.contentResolver.openInputStream(uri)?.use { input -> dest.outputStream().use { input.copyTo(it) } } ?: return null
        if (!dest.exists() || dest.length() == 0L) return null
        return RecordedAudioItem(dest.name, dest.nameWithoutExtension, dest.absolutePath, getDurationSec(dest.absolutePath))
    }

    fun loadRecordings(): List<RecordedAudioItem> =
        recDir.listFiles()?.filter { it.isFile && it.length() > 0 }?.sortedByDescending { it.lastModified() }
            ?.map { RecordedAudioItem(it.name, it.nameWithoutExtension, it.absolutePath, getDurationSec(it.absolutePath)) }.orEmpty()

    fun deleteRecording(path: String) { runCatching { File(path).delete() } }

    private fun queryName(uri: Uri): String {
        context.contentResolver.query(uri, null, null, null, null)?.use { c ->
            val idx = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
            if (idx >= 0 && c.moveToFirst()) return c.getString(idx) ?: "audio.m4a"
        }
        return "audio.m4a"
    }

    private fun getDurationSec(path: String): Int {
        val mmr = MediaMetadataRetriever()
        return try {
            mmr.setDataSource(path)
            ((mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: 0L) / 1000L).toInt()
        } catch (_: Exception) { 0 } finally { try { mmr.release() } catch (_: Exception) {} }
    }
}

class AudioFileDictationPlayer {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private var mediaPlayer: MediaPlayer? = null
    private var tickerJob: Job? = null
    private var speed = 1.0f
    private val _state = MutableStateFlow(AudioPlaybackState())
    val state: StateFlow<AudioPlaybackState> = _state.asStateFlow()

    fun prepare(filePath: String, initialSpeed: Float) {
        release(); speed = initialSpeed
        val mp = MediaPlayer().apply {
            setDataSource(filePath); prepare()
            setOnCompletionListener { tickerJob?.cancel(); _state.update { it.copy(isPlaying = false, positionMs = duration.toLong()) } }
        }
        mediaPlayer = mp
        _state.value = AudioPlaybackState(false, 0L, mp.duration.toLong(), speed)
    }

    fun playOrResume(onStarted: () -> Unit) {
        val mp = mediaPlayer ?: return
        if (mp.isPlaying) return
        applySpeed(mp, speed); mp.start(); onStarted(); startTicker()
    }

    fun pause() {
        val mp = mediaPlayer ?: return
        if (mp.isPlaying) mp.pause()
        tickerJob?.cancel()
        _state.update { it.copy(isPlaying = false, positionMs = mp.currentPosition.toLong()) }
    }

    fun rewindSeconds(sec: Int) {
        val mp = mediaPlayer ?: return
        val target = (mp.currentPosition - sec * 1000).coerceAtLeast(0)
        mp.seekTo(target); _state.update { it.copy(positionMs = target.toLong()) }
    }

    fun restart(onStarted: () -> Unit) {
        val mp = mediaPlayer ?: return
        mp.seekTo(0); applySpeed(mp, speed); mp.start(); onStarted(); startTicker()
    }

    fun stop() {
        val mp = mediaPlayer ?: return
        if (mp.isPlaying) mp.pause()
        mp.seekTo(0); tickerJob?.cancel()
        _state.update { it.copy(isPlaying = false, positionMs = 0L) }
    }

    fun setSpeed(newSpeed: Float) {
        speed = newSpeed; mediaPlayer?.let { if (it.isPlaying) applySpeed(it, speed) }
        _state.update { it.copy(speed = speed) }
    }

    private fun applySpeed(mp: MediaPlayer, spd: Float) { runCatching { mp.playbackParams = mp.playbackParams.setSpeed(spd) } }

    private fun startTicker() {
        tickerJob?.cancel()
        tickerJob = scope.launch {
            while (true) {
                val mp = mediaPlayer ?: break
                _state.update { it.copy(isPlaying = mp.isPlaying, positionMs = mp.currentPosition.toLong(), durationMs = mp.duration.toLong()) }
                if (!mp.isPlaying) break
                delay(250L)
            }
        }
    }

    fun release() { tickerJob?.cancel(); tickerJob = null; mediaPlayer?.runCatching { stop(); release() }; mediaPlayer = null }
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

cat << 'F' > app/src/main/java/com/sscsteno/simulator/pdf/PdfExporter.kt
package com.sscsteno.simulator.pdf

import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.graphics.*
import android.graphics.pdf.PdfDocument
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.text.*
import android.text.style.*
import androidx.core.content.FileProvider
import com.sscsteno.simulator.model.DiffStatus
import com.sscsteno.simulator.model.EvaluationResult
import java.io.*
import java.text.SimpleDateFormat
import java.util.*

class PdfExporter(private val context: Context) {
    private val pageW = 595; private val pageH = 842; private val margin = 36f
    private val contentW = (pageW - margin * 2).toInt()

    fun exportDetailedReport(result: EvaluationResult): Uri {
        val doc = PdfDocument()
        try {
            var pageNum = 1
            var page = doc.startPage(PdfDocument.PageInfo.Builder(pageW, pageH, pageNum).create())
            val canvas = page.canvas; var y = margin
            val titleP = TextPaint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.parseColor("#0F172A"); textSize = 18f; typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD) }
            val subP = TextPaint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.parseColor("#475569"); textSize = 10f }
            val secP = TextPaint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.parseColor("#1E293B"); textSize = 13f; typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD) }
            val bodyP = TextPaint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.parseColor("#1E293B"); textSize = 10.5f }
            val dateStr = SimpleDateFormat("dd MMM yyyy, hh:mm a", Locale.getDefault()).format(Date(result.timestampMillis))
            canvas.drawText("SSC Stenographer Skill Test - Evaluation Report", margin, y + 18f, titleP); y += 28f
            canvas.drawText("Date: $dateStr  |  ${result.sourceMode.label}  |  ${result.language.label}", margin, y + 10f, subP); y += 24f
            canvas.drawText("Performance Summary", margin, y + 13f, secP); y += 20f

            val summaryPairs = if (!result.hasTranscript) listOf(
                "Mode: Audio-Only Practice" to "Typing Duration: ${fmt(result.typingDurationSec)}",
                "Total Words Typed: ${result.totalWordsTyped}" to "Gross WPM: ${"%.1f".format(result.grossWpm)} WPM"
            ) else listOf(
                "Selected Speed: ${result.selectedWpm} WPM" to "Dictation Duration: ${fmt(result.dictationDurationSec)}",
                "Typing Duration: ${fmt(result.typingDurationSec)}" to "Total Words Dictated: ${result.totalWordsDictated}",
                "Total Words Typed: ${result.totalWordsTyped}" to "Correct Words: ${result.correctWords}",
                "Wrong Words: ${result.wrongWords}" to "Missing Words: ${result.missingWords}",
                "Extra Words: ${result.extraWords}" to "Error %: ${"%.2f".format(result.errorPercentage)}%",
                "Accuracy %: ${"%.2f".format(result.accuracyPercentage)}%" to "Gross: ${"%.1f".format(result.grossWpm)} | Net: ${"%.1f".format(result.netWpm)} WPM"
            )
            summaryPairs.forEach { (l, r) ->
                canvas.drawText(l, margin, y + 11f, bodyP); canvas.drawText(r, margin + contentW / 2f, y + 11f, bodyP); y += 16f
            }
            y += 14f
            val bodySb = SpannableStringBuilder()
            if (!result.hasTranscript) {
                canvas.drawText("Typed Transcription", margin, y + 13f, secP); y += 20f
                bodySb.append(result.typedText.ifBlank { "(No text typed)" })
            } else {
                canvas.drawText("Highlighted Mistake Analysis", margin, y + 13f, secP); y += 18f
                canvas.drawText("Red = Wrong [typed != expected] | Amber = Missing | Purple = Extra", margin, y + 10f, subP); y += 18f
                result.diffTokens.forEach { t ->
                    val s = bodySb.length
                    when (t.status) {
                        DiffStatus.CORRECT -> bodySb.append(t.actual ?: t.expected ?: "")
                        DiffStatus.WRONG -> {
                            val txt = "[${t.actual} ≠ ${t.expected}]"; bodySb.append(txt)
                            bodySb.setSpan(ForegroundColorSpan(Color.parseColor("#B91C1C")), s, s + txt.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                            bodySb.setSpan(BackgroundColorSpan(Color.parseColor("#FEE2E2")), s, s + txt.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                        }
                        DiffStatus.MISSING -> {
                            val txt = "[missing: ${t.expected}]"; bodySb.append(txt)
                            bodySb.setSpan(ForegroundColorSpan(Color.parseColor("#B45309")), s, s + txt.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                            bodySb.setSpan(UnderlineSpan(), s, s + txt.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                        }
                        DiffStatus.EXTRA -> {
                            val txt = t.actual ?: ""; bodySb.append(txt)
                            bodySb.setSpan(ForegroundColorSpan(Color.parseColor("#7E22CE")), s, s + txt.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                            bodySb.setSpan(StrikethroughSpan(), s, s + txt.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                        }
                    }
                    bodySb.append(" ")
                }
            }
            val layout = StaticLayout.Builder.obtain(bodySb, 0, bodySb.length, bodyP, contentW).setLineSpacing(4f, 1.15f).build()
            drawPaginated(layout, page, y) {
                doc.finishPage(page); pageNum++
                page = doc.startPage(PdfDocument.PageInfo.Builder(pageW, pageH, pageNum).create()); page.canvas
            }
            doc.finishPage(page)
            return savePdf("SSC_Steno_Report_${result.timestampMillis}.pdf") { doc.writeTo(it) }
        } finally { doc.close() }
    }

    fun exportTypedPassagePdf(result: EvaluationResult): Uri {
        val doc = PdfDocument()
        try {
            var pageNum = 1
            var page = doc.startPage(PdfDocument.PageInfo.Builder(pageW, pageH, pageNum).create())
            val titleP = TextPaint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.parseColor("#0F172A"); textSize = 16f; typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD) }
            val bodyP = TextPaint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.parseColor("#1E293B"); textSize = 11f }
            page.canvas.drawText("Typed Transcription Passage (${result.selectedWpm} WPM)", margin, margin + 16f, titleP)
            val txt = result.typedText.ifBlank { "(No text typed)" }
            val layout = StaticLayout.Builder.obtain(txt, 0, txt.length, bodyP, contentW).setLineSpacing(4f, 1.2f).build()
            drawPaginated(layout, page, margin + 30f) {
                doc.finishPage(page); pageNum++
                page = doc.startPage(PdfDocument.PageInfo.Builder(pageW, pageH, pageNum).create()); page.canvas
            }
            doc.finishPage(page)
            return savePdf("SSC_Steno_Typed_${result.timestampMillis}.pdf") { doc.writeTo(it) }
        } finally { doc.close() }
    }

    private fun drawPaginated(layout: StaticLayout, initPage: PdfDocument.Page, startY: Float, onNew: () -> Canvas) {
        var canvas = initPage.canvas; var y = startY
        for (line in 0 until layout.lineCount) {
            val top = layout.getLineTop(line); val bot = layout.getLineBottom(line); val h = (bot - top).toFloat()
            if (y + h > pageH - margin) { canvas = onNew(); y = margin }
            canvas.save(); canvas.translate(margin, y - top); canvas.clipRect(0f, top.toFloat(), contentW.toFloat(), bot.toFloat())
            layout.draw(canvas); canvas.restore(); y += h
        }
    }

    private fun savePdf(name: String, writer: (OutputStream) -> Unit): Uri {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val cv = ContentValues().apply {
                put(MediaStore.Downloads.DISPLAY_NAME, name); put(MediaStore.Downloads.MIME_TYPE, "application/pdf")
                put(MediaStore.Downloads.RELATIVE_PATH, "${Environment.DIRECTORY_DOWNLOADS}/SSCSteno")
            }
            val uri = context.contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, cv)!!
            context.contentResolver.openOutputStream(uri)!!.use(writer); uri
        } else {
            val dir = File(context.getExternalFilesDir(Environment.DIRECTORY_DOCUMENTS), "SSCSteno").apply { mkdirs() }
            val f = File(dir, name); FileOutputStream(f).use(writer)
            FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", f)
        }
    }

    fun openPdfUri(uri: Uri) {
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, "application/pdf")
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        context.startActivity(Intent.createChooser(intent, "Open PDF").apply { addFlags(Intent.FLAG_ACTIVITY_NEW_TASK) })
    }

    private fun fmt(sec: Int) = "%02d:%02d".format(sec / 60, sec % 60)
}
F

cat << 'F' > app/src/main/java/com/sscsteno/simulator/ui/StenoViewModel.kt
package com.sscsteno.simulator.ui

import android.app.Application
import android.net.Uri
import androidx.core.content.FileProvider
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.sscsteno.simulator.audio.AudioFileDictationPlayer
import com.sscsteno.simulator.audio.VoiceRecorderManager
import com.sscsteno.simulator.data.LocalDatabase
import com.sscsteno.simulator.eval.EvaluationEngine
import com.sscsteno.simulator.model.*
import com.sscsteno.simulator.ocr.OcrExtractor
import com.sscsteno.simulator.pdf.PdfExporter
import com.sscsteno.simulator.tts.WpmDictationEngine
import com.sscsteno.simulator.youtube.YouTubeUrlParser
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.*
import java.io.File

data class StenoUiState(
    val activeTab: AppTab = AppTab.HOME,
    val preset: ExamPreset = ExamPreset.GRADE_D,
    val language: DictationLanguage = DictationLanguage.ENGLISH,
    val sourceMode: SourceMode = SourceMode.IMAGE_OCR,
    val selectedWpm: Int = 80, val isCustomWpm: Boolean = false, val customWpmInput: String = "85",
    val timerMode: TimerMode = TimerMode.COUNTDOWN, val examLockReplay: Boolean = false,
    val selectedVoiceName: String? = null, val availableVoices: List<VoiceOption> = emptyList(),
    val ocrPages: List<OcrPageResult> = emptyList(), val isOcrRunning: Boolean = false, val ocrError: String? = null,
    val passageText: String = "", val typedText: String = "",
    val isTimerRunning: Boolean = false, val elapsedTypingSec: Int = 0, val countdownRemainingSec: Int = 50 * 60,
    val dictationProgress: DictationProgress = DictationProgress(),
    val isRecordingAudio: Boolean = false, val recordingSeconds: Int = 0,
    val savedRecordings: List<RecordedAudioItem> = emptyList(),
    val selectedRecording: RecordedAudioItem? = null,
    val audioPlaybackState: AudioPlaybackState = AudioPlaybackState(),
    val mediaPlaybackSpeed: Float = 1.0f,
    val youtubeUrlInput: String = "", val youtubeVideoId: String? = null,
    val lastResult: EvaluationResult? = null, val history: List<EvaluationResult> = emptyList(),
    val statusBanner: String? = null
)

class StenoViewModel(application: Application) : AndroidViewModel(application) {
    private val context = application.applicationContext
    private val db = LocalDatabase(context)
    private val ocrExtractor = OcrExtractor(context)
    private val dictationEngine = WpmDictationEngine(context)
    private val voiceRecorder = VoiceRecorderManager(context)
    private val audioPlayer = AudioFileDictationPlayer()
    private val pdfExporter = PdfExporter(context)
    private val _uiState = MutableStateFlow(StenoUiState())
    val uiState: StateFlow<StenoUiState> = _uiState.asStateFlow()
    private var timerJob: Job? = null
    private var recTimerJob: Job? = null
    private var pendingCameraUri: Uri? = null

    init {
        viewModelScope.launch { dictationEngine.availableVoices.collect { v -> _uiState.update { it.copy(availableVoices = v) } } }
        viewModelScope.launch {
            dictationEngine.progress.collect { p ->
                val startT = p.status == DictationStatus.SPEAKING && !_uiState.value.isTimerRunning
                _uiState.update { it.copy(dictationProgress = p) }
                if (startT) startTypingTimer()
            }
        }
        viewModelScope.launch { audioPlayer.state.collect { st -> _uiState.update { it.copy(audioPlaybackState = st) } } }
        viewModelScope.launch { dictationEngine.ttsError.collect { e -> if (e != null) _uiState.update { it.copy(statusBanner = e) } } }
        refreshRecordings(); loadHistory()
    }

    fun selectTab(tab: AppTab) = _uiState.update { it.copy(activeTab = tab, statusBanner = null) }
    fun selectPreset(preset: ExamPreset) {
        val lang = _uiState.value.language
        val cMin = if (preset == ExamPreset.CUSTOM) 15 else if (lang == DictationLanguage.HINDI) preset.transcriptionMinutesHi else preset.transcriptionMinutesEn
        _uiState.update { it.copy(preset = preset, selectedWpm = preset.defaultWpm, isCustomWpm = false,
            timerMode = if (preset == ExamPreset.CUSTOM) TimerMode.STOPWATCH else TimerMode.COUNTDOWN, countdownRemainingSec = cMin * 60) }
    }
    fun selectLanguage(language: DictationLanguage) {
        dictationEngine.configureLanguage(language, null)
        val p = _uiState.value.preset
        val cMin = if (p == ExamPreset.CUSTOM) 15 else if (language == DictationLanguage.HINDI) p.transcriptionMinutesHi else p.transcriptionMinutesEn
        _uiState.update { it.copy(language = language, selectedVoiceName = null, countdownRemainingSec = cMin * 60) }
    }
    fun selectVoice(name: String) { dictationEngine.configureLanguage(_uiState.value.language, name); _uiState.update { it.copy(selectedVoiceName = name) } }
    fun testVoice() = dictationEngine.testVoice(_uiState.value.language)

    fun selectSourceMode(mode: SourceMode) {
        val prev = _uiState.value
        val s = if (mode == SourceMode.SAMPLE_PASSAGE) sampleFor(prev.language)
        else if (mode == SourceMode.YOUTUBE_LINK || mode == SourceMode.VOICE_RECORDING) ""
        else prev.passageText
        _uiState.update { it.copy(sourceMode = mode, passageText = s, statusBanner = null) }
    }

    fun selectPresetWpm(wpm: Int) = _uiState.update { it.copy(selectedWpm = wpm, isCustomWpm = false) }
    fun enableCustomWpm(input: String) {
        val d = input.filter { it.isDigit() }.take(3)
        _uiState.update { it.copy(isCustomWpm = true, customWpmInput = d, selectedWpm = d.toIntOrNull()?.coerceIn(40, 160) ?: it.selectedWpm) }
    }
    fun selectTimerMode(mode: TimerMode) = _uiState.update { it.copy(timerMode = mode) }
    fun toggleExamLockReplay(enabled: Boolean) = _uiState.update { it.copy(examLockReplay = enabled) }

    fun updatePassageText(text: String) {
        val ytId = if (text.trim().startsWith("http") && (text.contains("youtu.be") || text.contains("youtube.com"))) {
            YouTubeUrlParser.extractVideoId(text)
        } else null
        if (ytId != null && _uiState.value.sourceMode != SourceMode.YOUTUBE_LINK) {
            _uiState.update { it.copy(sourceMode = SourceMode.YOUTUBE_LINK, youtubeUrlInput = text.trim(), youtubeVideoId = ytId, passageText = "") }
        } else {
            _uiState.update { it.copy(passageText = text) }
        }
    }

    fun startVoiceRecording() {
        runCatching { voiceRecorder.startRecording() }.onSuccess {
            _uiState.update { it.copy(isRecordingAudio = true, recordingSeconds = 0, statusBanner = null) }
            recTimerJob?.cancel()
            recTimerJob = viewModelScope.launch { while (true) { delay(1000L); _uiState.update { it.copy(recordingSeconds = it.recordingSeconds + 1) } } }
        }.onFailure { e -> _uiState.update { it.copy(statusBanner = "Mic error: ${e.localizedMessage}") } }
    }

    fun stopVoiceRecording() {
        recTimerJob?.cancel(); recTimerJob = null
        val item = voiceRecorder.stopRecording()
        refreshRecordings()
        _uiState.update { it.copy(isRecordingAudio = false, selectedRecording = item ?: it.selectedRecording) }
    }

    fun selectRecording(item: RecordedAudioItem) = _uiState.update { it.copy(selectedRecording = item) }
    fun deleteRecording(item: RecordedAudioItem) {
        voiceRecorder.deleteRecording(item.filePath); refreshRecordings()
        if (_uiState.value.selectedRecording?.id == item.id) _uiState.update { it.copy(selectedRecording = null) }
    }

    fun onAudioFileImported(uri: Uri?) {
        if (uri == null) return
        viewModelScope.launch {
            val item = withContext(Dispatchers.IO) { voiceRecorder.importAudioUri(uri) }
            refreshRecordings()
            if (item != null) _uiState.update { it.copy(selectedRecording = item, sourceMode = SourceMode.VOICE_RECORDING, statusBanner = "Audio imported: ${item.displayName}") }
            else _uiState.update { it.copy(statusBanner = "Could not read selected audio file.") }
        }
    }

    private fun refreshRecordings() {
        val list = voiceRecorder.loadRecordings()
        _uiState.update { it.copy(savedRecordings = list, selectedRecording = it.selectedRecording ?: list.firstOrNull()) }
    }

    fun setMediaPlaybackSpeed(spd: Float) { audioPlayer.setSpeed(spd); _uiState.update { it.copy(mediaPlaybackSpeed = spd) } }

    fun updateYoutubeUrl(url: String) {
        _uiState.update { it.copy(youtubeUrlInput = url, youtubeVideoId = YouTubeUrlParser.extractVideoId(url)) }
    }

    fun playOrPauseAudio() {
        if (_uiState.value.audioPlaybackState.isPlaying) { audioPlayer.pause(); pauseTypingTimer() }
        else audioPlayer.playOrResume { startTypingTimer() }
    }
    fun rewindAudio(sec: Int) = audioPlayer.rewindSeconds(sec)
    fun restartAudio() = audioPlayer.restart { startTypingTimer() }
    fun stopAudio() = audioPlayer.stop()
    fun onYoutubePlaybackStarted() = startTypingTimer()

    fun createCameraCaptureUri(): Uri {
        val dir = File(context.cacheDir, "captures").apply { mkdirs() }
        val uri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", File(dir, "cap_${System.currentTimeMillis()}.jpg"))
        pendingCameraUri = uri; return uri
    }
    fun onCameraImageCaptured(ok: Boolean) { if (ok) pendingCameraUri?.let { processImages(listOf(it), true) } }
    fun onGalleryImagesPicked(uris: List<Uri>) { if (uris.isNotEmpty()) processImages(uris, true) }

    private fun processImages(uris: List<Uri>, append: Boolean) {
        viewModelScope.launch {
            _uiState.update { it.copy(isOcrRunning = true, ocrError = null) }
            try {
                val res = ocrExtractor.extractFromUris(uris, _uiState.value.language)
                val pages = if (append) _uiState.value.ocrPages + res else res
                val merged = pages.map { it.extractedText.trim() }.filter { it.isNotEmpty() }.joinToString("\n\n")
                if (merged.isBlank()) _uiState.update { it.copy(isOcrRunning = false, ocrError = "No readable text found. Try a clearer photo.") }
                else _uiState.update { it.copy(isOcrRunning = false, ocrPages = pages, passageText = merged, sourceMode = SourceMode.IMAGE_OCR, activeTab = AppTab.OCR_PREVIEW) }
            } catch (e: Exception) { _uiState.update { it.copy(isOcrRunning = false, ocrError = "OCR error: ${e.localizedMessage}") } }
        }
    }

    fun removeOcrPage(id: String) {
        val pages = _uiState.value.ocrPages.filterNot { it.id == id }
        _uiState.update { it.copy(ocrPages = pages, passageText = pages.map { p -> p.extractedText.trim() }.filter { s -> s.isNotEmpty() }.joinToString("\n\n")) }
    }
    fun clearOcrPages() = _uiState.update { it.copy(ocrPages = emptyList(), passageText = "") }

    fun beginPracticeSession() {
        var s = _uiState.value
        val fallbackYt = if (s.sourceMode != SourceMode.YOUTUBE_LINK && s.passageText.trim().let { it.contains("youtu.be") || it.contains("youtube.com") }) {
            YouTubeUrlParser.extractVideoId(s.passageText)
        } else null
        if (fallbackYt != null) {
            s = s.copy(sourceMode = SourceMode.YOUTUBE_LINK, youtubeUrlInput = s.passageText.trim(), youtubeVideoId = fallbackYt, passageText = "")
            _uiState.value = s
        }

        when (s.sourceMode) {
            SourceMode.VOICE_RECORDING -> {
                val rec = s.selectedRecording
                if (rec == null) { _uiState.update { it.copy(statusBanner = "Pehle apni voice record karein ya audio file select karein.") }; return }
                runCatching { audioPlayer.prepare(rec.filePath, s.mediaPlaybackSpeed) }.onFailure { e ->
                    _uiState.update { it.copy(statusBanner = "Audio load error: ${e.localizedMessage}") }; return
                }
            }
            SourceMode.YOUTUBE_LINK -> {
                if (s.youtubeVideoId == null) { _uiState.update { it.copy(statusBanner = "Valid YouTube video link paste karein.") }; return }
            }
            else -> {
                if (s.passageText.trim().isEmpty()) { _uiState.update { it.copy(statusBanner = "Please scan or enter a passage first.") }; return }
                dictationEngine.configureLanguage(s.language, s.selectedVoiceName)
                dictationEngine.preparePassage(s.passageText.trim(), s.selectedWpm)
            }
        }
        timerJob?.cancel()
        val cMin = if (s.preset == ExamPreset.CUSTOM) 15 else if (s.language == DictationLanguage.HINDI) s.preset.transcriptionMinutesHi else s.preset.transcriptionMinutesEn
        db.saveDraft("", s.passageText)
        _uiState.update { it.copy(activeTab = AppTab.PRACTICE, typedText = "", isTimerRunning = false, elapsedTypingSec = 0, countdownRemainingSec = cMin * 60, statusBanner = null) }
    }

    fun startOrResumeDictation() = dictationEngine.startOrResume()
    fun pauseDictation() { dictationEngine.pause(); pauseTypingTimer() }
    fun replayPreviousSentence() = dictationEngine.replayPreviousSentence()
    fun repeatPreviousParagraph() = dictationEngine.repeatPreviousParagraph()
    fun restartDictation() = dictationEngine.restart()
    fun stopDictation() = dictationEngine.stop()
    fun onTypedTextChanged(t: String) { _uiState.update { it.copy(typedText = t) }; db.saveDraft(t, _uiState.value.passageText) }

    private fun startTypingTimer() {
        if (timerJob?.isActive == true) return
        _uiState.update { it.copy(isTimerRunning = true) }
        timerJob = viewModelScope.launch {
            while (true) {
                delay(1000L)
                _uiState.update { it.copy(elapsedTypingSec = it.elapsedTypingSec + 1, countdownRemainingSec = (it.countdownRemainingSec - 1).coerceAtLeast(0)) }
                if (_uiState.value.timerMode == TimerMode.COUNTDOWN && _uiState.value.countdownRemainingSec == 0) { submitTest(); break }
            }
        }
    }
    private fun pauseTypingTimer() { timerJob?.cancel(); timerJob = null; _uiState.update { it.copy(isTimerRunning = false) } }

    fun submitTest() {
        dictationEngine.stop(); audioPlayer.stop(); pauseTypingTimer()
        val s = _uiState.value
        val dictSec = when (s.sourceMode) {
            SourceMode.VOICE_RECORDING -> (s.audioPlaybackState.positionMs / 1000L).toInt()
            SourceMode.YOUTUBE_LINK -> s.elapsedTypingSec
            else -> (s.dictationProgress.elapsedDictationMs / 1000L).toInt()
        }
        viewModelScope.launch {
            val ev = withContext(Dispatchers.Default) {
                EvaluationEngine.evaluate(s.passageText, s.typedText, s.preset, s.language, s.sourceMode, s.selectedWpm, dictSec, s.elapsedTypingSec.coerceAtLeast(1))
            }
            val id = withContext(Dispatchers.IO) { db.clearDraft(); db.insertResult(ev) }
            loadHistory()
            _uiState.update { it.copy(lastResult = ev.copy(id = id), activeTab = AppTab.RESULT) }
        }
    }

    fun openHistoryResult(r: EvaluationResult) = _uiState.update { it.copy(lastResult = r, activeTab = AppTab.RESULT) }
    fun deleteHistoryItem(id: Long) = viewModelScope.launch(Dispatchers.IO) { db.deleteHistoryItem(id); loadHistory() }

    fun exportReportPdf(r: EvaluationResult) = viewModelScope.launch {
        runCatching { withContext(Dispatchers.IO) { pdfExporter.exportDetailedReport(r) } }
            .onSuccess { _uiState.update { it.copy(statusBanner = "Saved PDF Report to Downloads/SSCSteno") }; pdfExporter.openPdfUri(it) }
            .onFailure { e -> _uiState.update { it.copy(statusBanner = "PDF error: ${e.localizedMessage}") } }
    }

    fun exportTypedPdf(r: EvaluationResult) = viewModelScope.launch {
        runCatching { withContext(Dispatchers.IO) { pdfExporter.exportTypedPassagePdf(r) } }
            .onSuccess { _uiState.update { it.copy(statusBanner = "Saved Typed PDF to Downloads/SSCSteno") }; pdfExporter.openPdfUri(it) }
            .onFailure { e -> _uiState.update { it.copy(statusBanner = "PDF error: ${e.localizedMessage}") } }
    }

    private fun loadHistory() = viewModelScope.launch(Dispatchers.IO) { _uiState.update { it.copy(history = db.getAllHistory()) } }

    private fun sampleFor(lang: DictationLanguage) = if (lang == DictationLanguage.HINDI)
        "महोदय, मैं आपका ध्यान देश में डिजिटल शिक्षा के बढ़ते महत्व की ओर आकर्षित करना चाहता हूँ। ग्रामीण और शहरी क्षेत्रों के बीच तकनीकी अंतर को समाप्त करने के लिए हमें निरंतर प्रयास करने होंगे।\n\nसरकार द्वारा प्रारंभ की गई विभिन्न योजनाओं से विद्यार्थियों को घर बैठे गुणवत्तापूर्ण अध्ययन सामग्री प्राप्त हो रही है। यदि हम सभी मिलकर इस दिशा में कार्य करें, तो आने वाले वर्षों में भारत ज्ञान आधारित अर्थव्यवस्था के रूप में और अधिक सशक्त होगा।"
    else "Honourable Speaker Sir, I rise to draw the attention of this House toward the rapid transformation taking place in public administration and digital governance across the nation. Timely delivery of citizen services depends upon transparency, accountability, and continuous skill development among government personnel.\n\nIn recent years, structured recruitment and rigorous proficiency examinations have strengthened institutional efficiency. It is imperative that aspiring stenographers cultivate both accuracy and composure so that official records remain faithful, clear, and free from ambiguity."

    override fun onCleared() {
        timerJob?.cancel(); recTimerJob?.cancel()
        dictationEngine.shutdown(); audioPlayer.release(); ocrExtractor.close(); db.close()
        super.onCleared()
    }
}
F

cat << 'F' > app/src/main/java/com/sscsteno/simulator/ui/Screens.kt
package com.sscsteno.simulator.ui

import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.*
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.*
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.unit.*
import com.sscsteno.simulator.eval.EvaluationEngine
import com.sscsteno.simulator.model.*
import com.sscsteno.simulator.youtube.YouTubeDictationPlayer
import java.text.SimpleDateFormat
import java.util.*

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun StenoAppRoot(
    state: StenoUiState, vm: StenoViewModel,
    onPickGallery: () -> Unit, onCaptureCamera: () -> Unit,
    onStartRecordingWithPerm: () -> Unit, onImportAudio: () -> Unit
) {
    Scaffold(
        topBar = {
            TopAppBar(
                title = {
                    Column {
                        Text("SSC Steno Simulator", fontWeight = FontWeight.Bold, fontSize = 18.sp)
                        Text("${state.preset.title} • ${state.sourceMode.label}", fontSize = 12.sp, color = Color(0xFFCBD5E1))
                    }
                },
                colors = TopAppBarDefaults.topAppBarColors(containerColor = Color(0xFF0F172A), titleContentColor = Color.White, actionIconContentColor = Color.White),
                actions = {
                    if (state.activeTab != AppTab.PRACTICE) {
                        IconButton(onClick = { vm.selectTab(AppTab.HOME) }) { Icon(Icons.Default.Home, "Setup") }
                        IconButton(onClick = { vm.selectTab(AppTab.DASHBOARD) }) { Icon(Icons.Default.Dashboard, "Dashboard") }
                    }
                }
            )
        }
    ) { padding ->
        Column(modifier = Modifier.fillMaxSize().padding(padding).background(Color(0xFFF8FAFC))) {
            state.statusBanner?.let { msg ->
                Surface(color = Color(0xFFFEF3C7), modifier = Modifier.fillMaxWidth()) {
                    Text(msg, color = Color(0xFF92400E), fontSize = 13.sp, modifier = Modifier.padding(12.dp))
                }
            }
            when (state.activeTab) {
                AppTab.HOME -> HomeSetupScreen(state, vm, onPickGallery, onCaptureCamera, onStartRecordingWithPerm, onImportAudio)
                AppTab.OCR_PREVIEW -> OcrPreviewScreen(state, vm, onPickGallery, onCaptureCamera)
                AppTab.PRACTICE -> PracticeScreen(state, vm)
                AppTab.RESULT -> ResultAnalysisScreen(state, vm)
                AppTab.DASHBOARD -> DashboardScreen(state, vm)
            }
        }
    }
}

@Composable
private fun HomeSetupScreen(
    state: StenoUiState, vm: StenoViewModel,
    onPickGallery: () -> Unit, onCaptureCamera: () -> Unit,
    onStartRecordingWithPerm: () -> Unit, onImportAudio: () -> Unit
) {
    var showOptionalRef by remember { mutableStateOf(false) }

    Column(modifier = Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(16.dp), verticalArrangement = Arrangement.spacedBy(14.dp)) {
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
            val isAi = state.sourceMode != SourceMode.VOICE_RECORDING && state.sourceMode != SourceMode.YOUTUBE_LINK
            Button(
                onClick = { if (!isAi) vm.selectSourceMode(SourceMode.IMAGE_OCR) },
                colors = ButtonDefaults.buttonColors(containerColor = if (isAi) Color(0xFF0F172A) else Color(0xFFE2E8F0), contentColor = if (isAi) Color.White else Color(0xFF334155)),
                contentPadding = PaddingValues(6.dp), modifier = Modifier.weight(1f)
            ) { Text("AI / OCR", fontSize = 12.sp, fontWeight = FontWeight.Bold) }

            Button(
                onClick = { vm.selectSourceMode(SourceMode.VOICE_RECORDING) },
                colors = ButtonDefaults.buttonColors(containerColor = if (state.sourceMode == SourceMode.VOICE_RECORDING) Color(0xFF0284C7) else Color(0xFFE2E8F0), contentColor = if (state.sourceMode == SourceMode.VOICE_RECORDING) Color.White else Color(0xFF334155)),
                contentPadding = PaddingValues(6.dp), modifier = Modifier.weight(1f)
            ) { Text("My Voice", fontSize = 12.sp, fontWeight = FontWeight.Bold) }

            Button(
                onClick = { vm.selectSourceMode(SourceMode.YOUTUBE_LINK) },
                colors = ButtonDefaults.buttonColors(containerColor = if (state.sourceMode == SourceMode.YOUTUBE_LINK) Color(0xFFDC2626) else Color(0xFFE2E8F0), contentColor = if (state.sourceMode == SourceMode.YOUTUBE_LINK) Color.White else Color(0xFF334155)),
                contentPadding = PaddingValues(6.dp), modifier = Modifier.weight(1f)
            ) { Text("YouTube", fontSize = 12.sp, fontWeight = FontWeight.Bold) }
        }

        when (state.sourceMode) {
            SourceMode.VOICE_RECORDING -> {
                SectionCard("Apni Voice Record Karein ya Audio File Chunein") {
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
                        Button(
                            onClick = { if (state.isRecordingAudio) vm.stopVoiceRecording() else onStartRecordingWithPerm() },
                            colors = ButtonDefaults.buttonColors(containerColor = if (state.isRecordingAudio) Color(0xFFDC2626) else Color(0xFF0F172A)),
                            modifier = Modifier.weight(1f)
                        ) {
                            Icon(if (state.isRecordingAudio) Icons.Default.Stop else Icons.Default.Mic, null, modifier = Modifier.size(18.dp))
                            Spacer(Modifier.width(6.dp))
                            Text(if (state.isRecordingAudio) "Stop (%02d:%02d)".format(state.recordingSeconds / 60, state.recordingSeconds % 60) else "Record Voice")
                        }
                        OutlinedButton(onClick = onImportAudio, modifier = Modifier.weight(1f)) {
                            Icon(Icons.Default.AudioFile, null, modifier = Modifier.size(18.dp))
                            Spacer(Modifier.width(6.dp)); Text("Audio File")
                        }
                    }
                    if (state.savedRecordings.isNotEmpty()) {
                        Spacer(Modifier.height(10.dp))
                        Text("Saved Voice / Audio Files:", fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
                        state.savedRecordings.take(6).forEach { rec ->
                            val sel = state.selectedRecording?.id == rec.id
                            Row(
                                modifier = Modifier.fillMaxWidth().padding(vertical = 3.dp)
                                    .background(if (sel) Color(0xFFE0F2FE) else Color(0xFFF8FAFC), RoundedCornerShape(8.dp))
                                    .clickable { vm.selectRecording(rec) }.padding(horizontal = 10.dp, vertical = 6.dp),
                                horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically
                            ) {
                                Text("${if (sel) "✓ " else ""}${rec.displayName} (%02d:%02d)".format(rec.durationSec / 60, rec.durationSec % 60), fontSize = 13.sp, modifier = Modifier.weight(1f))
                                IconButton(onClick = { vm.deleteRecording(rec) }, modifier = Modifier.size(28.dp)) { Icon(Icons.Default.Delete, null, tint = Color.Gray, modifier = Modifier.size(16.dp)) }
                            }
                        }
                    }
                    Spacer(Modifier.height(8.dp))
                    SpeedRow(state.mediaPlaybackSpeed) { vm.setMediaPlaybackSpeed(it) }
                    TextButton(onClick = { showOptionalRef = !showOptionalRef }) {
                        Text(if (showOptionalRef) "Hide Reference Text" else "+ Optional Reference Text (Accuracy check ke liye)")
                    }
                    if (showOptionalRef) {
                        OutlinedTextField(value = state.passageText, onValueChange = { vm.updatePassageText(it) }, label = { Text("Reference Transcript") }, minLines = 2, maxLines = 4, modifier = Modifier.fillMaxWidth())
                    }
                }
            }

            SourceMode.YOUTUBE_LINK -> {
                SectionCard("YouTube Video ki Asli Audio se Dictation") {
                    Text("Neeche YouTube link paste karein — next screen par asli YouTube video ki audio hi chalegi (AI voice nahi bolegi).", fontSize = 12.sp, color = Color(0xFF475569))
                    Spacer(Modifier.height(8.dp))
                    OutlinedTextField(
                        value = state.youtubeUrlInput, onValueChange = { vm.updateYoutubeUrl(it) },
                        label = { Text("YouTube Video Link Yahan Paste Karein") },
                        placeholder = { Text("https://youtu.be/... ya https://youtube.com/watch?v=...") },
                        singleLine = true, modifier = Modifier.fillMaxWidth()
                    )
                    Spacer(Modifier.height(6.dp))
                    if (state.youtubeVideoId != null) {
                        Text("✓ YouTube Video Ready (ID: ${state.youtubeVideoId})", color = Color(0xFF059669), fontSize = 12.sp, fontWeight = FontWeight.Bold)
                    } else if (state.youtubeUrlInput.isNotBlank()) {
                        Text("Valid YouTube link paste karein", color = Color(0xFFDC2626), fontSize = 12.sp)
                    }
                    Spacer(Modifier.height(8.dp))
                    SpeedRow(state.mediaPlaybackSpeed) { vm.setMediaPlaybackSpeed(it) }
                    TextButton(onClick = { showOptionalRef = !showOptionalRef }) {
                        Text(if (showOptionalRef) "Hide Reference Text" else "+ Optional Reference Text (Accuracy check ke liye)")
                    }
                    if (showOptionalRef) {
                        OutlinedTextField(value = state.passageText, onValueChange = { vm.updatePassageText(it) }, label = { Text("Reference Transcript") }, minLines = 2, maxLines = 4, modifier = Modifier.fillMaxWidth())
                    }
                }
            }

            else -> {
                Card(colors = CardDefaults.cardColors(containerColor = Color(0xFF0F172A)), shape = RoundedCornerShape(16.dp)) {
                    Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Icon(Icons.Default.DocumentScanner, null, tint = Color(0xFF38BDF8))
                            Spacer(Modifier.width(8.dp))
                            Text("Image to AI Dictation (OCR)", color = Color.White, fontWeight = FontWeight.Bold, fontSize = 16.sp)
                        }
                        Text("Scan printed English/Hindi passages (Camera or Gallery).", color = Color(0xFFCBD5E1), fontSize = 13.sp)
                        if (state.isOcrRunning) LinearProgressIndicator(modifier = Modifier.fillMaxWidth())
                        state.ocrError?.let { Text(it, color = Color(0xFFFCA5A5), fontSize = 12.sp) }
                        Row(horizontalArrangement = Arrangement.spacedBy(10.dp), modifier = Modifier.fillMaxWidth()) {
                            Button(onClick = onCaptureCamera, modifier = Modifier.weight(1f), colors = ButtonDefaults.buttonColors(containerColor = Color(0xFF0284C7))) {
                                Icon(Icons.Default.CameraAlt, null, modifier = Modifier.size(18.dp)); Spacer(Modifier.width(6.dp)); Text("Camera")
                            }
                            Button(onClick = onPickGallery, modifier = Modifier.weight(1f), colors = ButtonDefaults.buttonColors(containerColor = Color(0xFF0EA5E9))) {
                                Icon(Icons.Default.PhotoLibrary, null, modifier = Modifier.size(18.dp)); Spacer(Modifier.width(6.dp)); Text("Gallery")
                            }
                        }
                        if (state.ocrPages.isNotEmpty()) {
                            OutlinedButton(onClick = { vm.selectTab(AppTab.OCR_PREVIEW) }, modifier = Modifier.fillMaxWidth()) {
                                Text("Preview Scanned Text (${state.ocrPages.size} page(s))", color = Color(0xFF38BDF8))
                            }
                        }
                    }
                }

                SectionCard("Passage Text") {
                    Row(modifier = Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        listOf(SourceMode.IMAGE_OCR, SourceMode.CUSTOM_TEXT, SourceMode.SAMPLE_PASSAGE).forEach { m ->
                            FilterChip(selected = state.sourceMode == m, onClick = { vm.selectSourceMode(m) }, label = { Text(m.label) })
                        }
                    }
                    Spacer(Modifier.height(8.dp))
                    OutlinedTextField(
                        value = state.passageText, onValueChange = { vm.updatePassageText(it) },
                        label = { Text("Passage (${EvaluationEngine.countWords(state.passageText)} words)") },
                        minLines = 4, maxLines = 8, modifier = Modifier.fillMaxWidth()
                    )
                }

                SectionCard("Language & AI Voice") {
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        DictationLanguage.entries.forEach { lang -> FilterChip(selected = state.language == lang, onClick = { vm.selectLanguage(lang) }, label = { Text(lang.label) }) }
                    }
                    Spacer(Modifier.height(8.dp))
                    var exp by remember { mutableStateOf(false) }
                    val vLabel = state.availableVoices.firstOrNull { it.name == state.selectedVoiceName }?.displayName ?: state.availableVoices.firstOrNull()?.displayName ?: "Default Voice"
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Box(modifier = Modifier.weight(1f)) {
                            OutlinedButton(onClick = { exp = true }, modifier = Modifier.fillMaxWidth()) { Text(vLabel, maxLines = 1) }
                            DropdownMenu(expanded = exp, onDismissRequest = { exp = false }) {
                                state.availableVoices.forEach { v -> DropdownMenuItem(text = { Text(v.displayName) }, onClick = { vm.selectVoice(v.name); exp = false }) }
                            }
                        }
                        IconButton(onClick = { vm.testVoice() }) { Icon(Icons.Default.VolumeUp, "Test Voice") }
                    }
                }
            }
        }

        SectionCard("SSC Mode & Timer Settings") {
            Row(modifier = Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                ExamPreset.entries.forEach { p -> FilterChip(selected = state.preset == p, onClick = { vm.selectPreset(p) }, label = { Text(p.title) }) }
            }
            if (state.sourceMode != SourceMode.VOICE_RECORDING && state.sourceMode != SourceMode.YOUTUBE_LINK) {
                Spacer(Modifier.height(8.dp))
                Text("AI Dictation Speed (Word-Paced):", fontWeight = FontWeight.Medium, fontSize = 13.sp)
                Row(modifier = Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    listOf(70, 80, 90, 100).forEach { w -> FilterChip(selected = !state.isCustomWpm && state.selectedWpm == w, onClick = { vm.selectPresetWpm(w) }, label = { Text("$w WPM") }) }
                    FilterChip(selected = state.isCustomWpm, onClick = { vm.enableCustomWpm(state.customWpmInput) }, label = { Text("Custom") })
                }
                if (state.isCustomWpm) {
                    OutlinedTextField(value = state.customWpmInput, onValueChange = { vm.enableCustomWpm(it) }, label = { Text("Custom WPM (40-160)") }, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number), singleLine = true, modifier = Modifier.fillMaxWidth())
                }
            }
            Spacer(Modifier.height(8.dp))
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.SpaceBetween, modifier = Modifier.fillMaxWidth()) {
                Text("Timer:", fontSize = 13.sp, fontWeight = FontWeight.Medium)
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    TimerMode.entries.forEach { tm -> FilterChip(selected = state.timerMode == tm, onClick = { vm.selectTimerMode(tm) }, label = { Text(tm.label) }) }
                }
            }
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.
