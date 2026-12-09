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
            val canvas = page.canvas
            var y = margin
            val titleP = TextPaint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.parseColor("#0F172A"); textSize = 18f; typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD) }
            val subP = TextPaint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.parseColor("#475569"); textSize = 10f }
            val secP = TextPaint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.parseColor("#1E293B"); textSize = 13f; typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD) }
            val bodyP = TextPaint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.parseColor("#1E293B"); textSize = 10.5f }
            val dateStr = SimpleDateFormat("dd MMM yyyy, hh:mm a", Locale.getDefault()).format(Date(result.timestampMillis))
            canvas.drawText("SSC Stenographer Skill Test - Evaluation Report", margin, y + 18f, titleP); y += 28f
            canvas.drawText("Date: $dateStr  |  Preset: ${result.preset.title}  |  ${result.language.label}", margin, y + 10f, subP); y += 24f
            canvas.drawText("Performance Summary", margin, y + 13f, secP); y += 20f
            listOf(
                "Selected Speed: ${result.selectedWpm} WPM" to "Dictation Duration: ${fmt(result.dictationDurationSec)}",
                "Typing Duration: ${fmt(result.typingDurationSec)}" to "Total Words Dictated: ${result.totalWordsDictated}",
                "Total Words Typed: ${result.totalWordsTyped}" to "Correct Words: ${result.correctWords}",
                "Wrong Words: ${result.wrongWords}" to "Missing Words: ${result.missingWords}",
                "Extra Words: ${result.extraWords}" to "Error %: ${"%.2f".format(result.errorPercentage)}%",
                "Accuracy %: ${"%.2f".format(result.accuracyPercentage)}%" to "Gross: ${"%.1f".format(result.grossWpm)} | Net: ${"%.1f".format(result.netWpm)} WPM"
            ).forEach { (l, r) ->
                canvas.drawText(l, margin, y + 11f, bodyP)
                canvas.drawText(r, margin + contentW / 2f, y + 11f, bodyP); y += 16f
            }
            y += 14f
            canvas.drawText("Highlighted Mistake Analysis", margin, y + 13f, secP); y += 18f
            canvas.drawText("Red = Wrong [typed != expected] | Amber = Missing | Purple = Extra", margin, y + 10f, subP); y += 18f

            val sb = SpannableStringBuilder()
            result.diffTokens.forEach { t ->
                val s = sb.length
                when (t.status) {
                    DiffStatus.CORRECT -> sb.append(t.actual ?: t.expected ?: "")
                    DiffStatus.WRONG -> {
                        val txt = "[${t.actual} ≠ ${t.expected}]"; sb.append(txt)
                        sb.setSpan(ForegroundColorSpan(Color.parseColor("#B91C1C")), s, s + txt.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                        sb.setSpan(BackgroundColorSpan(Color.parseColor("#FEE2E2")), s, s + txt.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                    }
                    DiffStatus.MISSING -> {
                        val txt = "[missing: ${t.expected}]"; sb.append(txt)
                        sb.setSpan(ForegroundColorSpan(Color.parseColor("#B45309")), s, s + txt.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                        sb.setSpan(UnderlineSpan(), s, s + txt.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                    }
                    DiffStatus.EXTRA -> {
                        val txt = t.actual ?: ""; sb.append(txt)
                        sb.setSpan(ForegroundColorSpan(Color.parseColor("#7E22CE")), s, s + txt.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                        sb.setSpan(StrikethroughSpan(), s, s + txt.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                    }
                }
                sb.append(" ")
            }
            val layout = StaticLayout.Builder.obtain(sb, 0, sb.length, bodyP, contentW).setLineSpacing(4f, 1.15f).build()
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
import com.sscsteno.simulator.data.LocalDatabase
import com.sscsteno.simulator.eval.EvaluationEngine
import com.sscsteno.simulator.model.*
import com.sscsteno.simulator.ocr.OcrExtractor
import com.sscsteno.simulator.pdf.PdfExporter
import com.sscsteno.simulator.tts.WpmDictationEngine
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
    val lastResult: EvaluationResult? = null, val history: List<EvaluationResult> = emptyList(),
    val statusBanner: String? = null
)

class StenoViewModel(application: Application) : AndroidViewModel(application) {
    private val context = application.applicationContext
    private val db = LocalDatabase(context)
    private val ocrExtractor = OcrExtractor(context)
    private val dictationEngine = WpmDictationEngine(context)
    private val pdfExporter = PdfExporter(context)
    private val _uiState = MutableStateFlow(StenoUiState())
    val uiState: StateFlow<StenoUiState> = _uiState.asStateFlow()
    private var timerJob: Job? = null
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
        viewModelScope.launch { dictationEngine.ttsError.collect { e -> if (e != null) _uiState.update { it.copy(statusBanner = e) } } }
        loadHistory()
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
        val s = if (mode == SourceMode.SAMPLE_PASSAGE) sampleFor(_uiState.value.language) else _uiState.value.passageText
        _uiState.update { it.copy(sourceMode = mode, passageText = s) }
    }
    fun selectPresetWpm(wpm: Int) = _uiState.update { it.copy(selectedWpm = wpm, isCustomWpm = false) }
    fun enableCustomWpm(input: String) {
        val d = input.filter { it.isDigit() }.take(3)
        _uiState.update { it.copy(isCustomWpm = true, customWpmInput = d, selectedWpm = d.toIntOrNull()?.coerceIn(40, 160) ?: it.selectedWpm) }
    }
    fun selectTimerMode(mode: TimerMode) = _uiState.update { it.copy(timerMode = mode) }
    fun toggleExamLockReplay(enabled: Boolean) = _uiState.update { it.copy(examLockReplay = enabled) }
    fun updatePassageText(text: String) = _uiState.update { it.copy(passageText = text) }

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
        val text = _uiState.value.passageText.trim()
        if (text.isEmpty()) { _uiState.update { it.copy(statusBanner = "Please scan or enter a passage first.") }; return }
        timerJob?.cancel()
        val s = _uiState.value
        val cMin = if (s.preset == ExamPreset.CUSTOM) 15 else if (s.language == DictationLanguage.HINDI) s.preset.transcriptionMinutesHi else s.preset.transcriptionMinutesEn
        dictationEngine.configureLanguage(s.language, s.selectedVoiceName)
        dictationEngine.preparePassage(text, s.selectedWpm)
        db.saveDraft("", text)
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
        dictationEngine.stop(); pauseTypingTimer()
        val s = _uiState.value
        val dictSec = (s.dictationProgress.elapsedDictationMs / 1000L).toInt()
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

    override fun onCleared() { timerJob?.cancel(); dictationEngine.shutdown(); ocrExtractor.close(); db.close(); super.onCleared() }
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
import java.text.SimpleDateFormat
import java.util.*

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun StenoAppRoot(state: StenoUiState, vm: StenoViewModel, onPickGallery: () -> Unit, onCaptureCamera: () -> Unit) {
    Scaffold(
        topBar = {
            TopAppBar(
                title = {
                    Column {
                        Text("SSC Steno Simulator", fontWeight = FontWeight.Bold, fontSize = 18.sp)
                        Text("${state.preset.title} • ${state.selectedWpm} WPM", fontSize = 12.sp, color = Color(0xFFCBD5E1))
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
                AppTab.HOME -> HomeSetupScreen(state, vm, onPickGallery, onCaptureCamera)
                AppTab.OCR_PREVIEW -> OcrPreviewScreen(state, vm, onPickGallery, onCaptureCamera)
                AppTab.PRACTICE -> PracticeScreen(state, vm)
                AppTab.RESULT -> ResultAnalysisScreen(state, vm)
                AppTab.DASHBOARD -> DashboardScreen(state, vm)
            }
        }
    }
}

@Composable
private fun HomeSetupScreen(state: StenoUiState, vm: StenoViewModel, onPickGallery: () -> Unit, onCaptureCamera: () -> Unit) {
    Column(modifier = Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(16.dp), verticalArrangement = Arrangement.spacedBy(14.dp)) {
        Card(colors = CardDefaults.cardColors(containerColor = Color(0xFF0F172A)), shape = RoundedCornerShape(16.dp)) {
            Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Icon(Icons.Default.DocumentScanner, null, tint = Color(0xFF38BDF8))
                    Spacer(Modifier.width(8.dp))
                    Text("Image to AI Dictation (OCR)", color = Color.White, fontWeight = FontWeight.Bold, fontSize = 16.sp)
                }
                Text("Scan printed English or Hindi passages using camera or gallery (multi-page supported).", color = Color(0xFFCBD5E1), fontSize = 13.sp)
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
        SectionCard("Language & Voice") {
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
        SectionCard("SSC Mode & True WPM Speed") {
            Row(modifier = Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                ExamPreset.entries.forEach { p -> FilterChip(selected = state.preset == p, onClick = { vm.selectPreset(p) }, label = { Text(p.title) }) }
            }
            Spacer(Modifier.height(8.dp))
            Text("Dictation Speed (Word-Paced):", fontWeight = FontWeight.Medium, fontSize = 13.sp)
            Row(modifier = Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                listOf(70, 80, 90, 100).forEach { w -> FilterChip(selected = !state.isCustomWpm && state.selectedWpm == w, onClick = { vm.selectPresetWpm(w) }, label = { Text("$w WPM") }) }
                FilterChip(selected = state.isCustomWpm, onClick = { vm.enableCustomWpm(state.customWpmInput) }, label = { Text("Custom") })
            }
            if (state.isCustomWpm) {
                OutlinedTextField(value = state.customWpmInput, onValueChange = { vm.enableCustomWpm(it) }, label = { Text("Custom WPM (40-160)") }, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number), singleLine = true, modifier = Modifier.fillMaxWidth())
            }
            Spacer(Modifier.height(8.dp))
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.SpaceBetween, modifier = Modifier.fillMaxWidth()) {
                Text("Timer:", fontSize = 13.sp, fontWeight = FontWeight.Medium)
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    TimerMode.entries.forEach { tm -> FilterChip(selected = state.timerMode == tm, onClick = { vm.selectTimerMode(tm) }, label = { Text(tm.label) }) }
                }
            }
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.SpaceBetween, modifier = Modifier.fillMaxWidth()) {
                Column(modifier = Modifier.weight(1f)) {
                    Text("Exam Simulation (Disable Replay)", fontSize = 13.sp, fontWeight = FontWeight.Medium)
                    Text("Locks Pause, Sentence & Paragraph Replay", fontSize = 11.sp, color = Color.Gray)
                }
                Switch(checked = state.examLockReplay, onCheckedChange = { vm.toggleExamLockReplay(it) })
            }
        }
        SectionCard("Passage Source") {
            Row(modifier = Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                SourceMode.entries.forEach { m -> FilterChip(selected = state.sourceMode == m, onClick = { vm.selectSourceMode(m) }, label = { Text(m.label) }) }
            }
            Spacer(Modifier.height(8.dp))
            OutlinedTextField(
                value = state.passageText, onValueChange = { vm.updatePassageText(it) },
                label = { Text("Passage (${EvaluationEngine.countWords(state.passageText)} words)") },
                minLines = 4, maxLines = 8, modifier = Modifier.fillMaxWidth()
            )
        }
        Button(onClick = { vm.beginPracticeSession() }, enabled = state.passageText.isNotBlank(), modifier = Modifier.fillMaxWidth().height(52.dp), shape = RoundedCornerShape(12.dp)) {
            Icon(Icons.Default.PlayArrow, null); Spacer(Modifier.width(8.dp)); Text("Start Skill Test (${state.selectedWpm} WPM)", fontWeight = FontWeight.Bold)
        }
    }
}

@Composable
private fun OcrPreviewScreen(state: StenoUiState, vm: StenoViewModel, onPickGallery: () -> Unit, onCaptureCamera: () -> Unit) {
    Column(modifier = Modifier.fillMaxSize().padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Text("OCR Text Preview (${state.ocrPages.size} page(s), ${EvaluationEngine.countWords(state.passageText)} words)", fontWeight = FontWeight.Bold, fontSize = 17.sp)
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            OutlinedButton(onClick = onCaptureCamera, modifier = Modifier.weight(1f)) { Text("Add Camera Page") }
            OutlinedButton(onClick = onPickGallery, modifier = Modifier.weight(1f)) { Text("Add Gallery") }
        }
        if (state.ocrPages.isNotEmpty()) {
            Row(modifier = Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                state.ocrPages.forEachIndexed { i, p -> InputChip(selected = false, onClick = { vm.removeOcrPage(p.id) }, label = { Text("Page ${i + 1} (${p.wordCount}w) ✕") }) }
                TextButton(onClick = { vm.clearOcrPages() }) { Text("Clear") }
            }
        }
        OutlinedTextField(value = state.passageText, onValueChange = { vm.updatePassageText(it) }, label = { Text("Extracted Passage (Verify Before Start)") }, modifier = Modifier.fillMaxWidth().weight(1f))
        Button(onClick = { vm.beginPracticeSession() }, enabled = state.passageText.isNotBlank(), modifier = Modifier.fillMaxWidth().height(50.dp)) {
            Text("Hide Passage & Start Dictation (${state.selectedWpm} WPM)")
        }
    }
}

@Composable
private fun PracticeScreen(state: StenoUiState, vm: StenoViewModel) {
    val prog = state.dictationProgress
    val sec = if (state.timerMode == TimerMode.COUNTDOWN) state.countdownRemainingSec else state.elapsedTypingSec
    Column(modifier = Modifier.fillMaxSize().padding(12.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
        Card(colors = CardDefaults.cardColors(containerColor = Color(0xFF0F172A))) {
            Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                    Text("Original Passage Hidden", color = Color(0xFF38BDF8), fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
                    Text("${state.timerMode.label}: %02d:%02d".format(sec / 60, sec % 60), color = Color.White, fontWeight = FontWeight.Bold)
                }
                LinearProgressIndicator(progress = { if (prog.totalWords > 0) (prog.spokenWordsSoFar.toFloat() / prog.totalWords).coerceIn(0f, 1f) else 0f }, modifier = Modifier.fillMaxWidth())
                Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                    Text("${prog.status.name} • ${prog.spokenWordsSoFar}/${prog.totalWords} words", color = Color(0xFFCBD5E1), fontSize = 11.sp)
                    Text("Target: ${state.selectedWpm} | Live: ${"%.0f".format(prog.measuredEffectiveWpm)} WPM", color = Color(0xFFCBD5E1), fontSize = 11.sp)
                }
            }
        }
        Row(modifier = Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            val speaking = prog.status == DictationStatus.SPEAKING
            Button(onClick = { if (speaking) vm.pauseDictation() else vm.startOrResumeDictation() }, enabled = !speaking || !state.examLockReplay) {
                Text(if (speaking) "Pause" else if (prog.status == DictationStatus.PAUSED) "Resume" else "Start Dictation")
            }
            OutlinedButton(onClick = { vm.replayPreviousSentence() }, enabled = !state.examLockReplay) { Text("Prev Sentence") }
            OutlinedButton(onClick = { vm.repeatPreviousParagraph() }, enabled = !state.examLockReplay) { Text("Prev Paragraph") }
            OutlinedButton(onClick = { vm.restartDictation() }, enabled = !state.examLockReplay) { Text("Restart") }
            OutlinedButton(onClick = { vm.stopDictation() }) { Text("Stop") }
        }
        OutlinedTextField(
            value = state.typedText, onValueChange = { vm.onTypedTextChanged(it) },
            label = { Text("Type while listening (Auto-saved • ${EvaluationEngine.countWords(state.typedText)} words)") },
            placeholder = { Text("Start typing everything you hear...") }, modifier = Modifier.fillMaxWidth().weight(1f)
        )
        Button(onClick = { vm.submitTest() }, modifier = Modifier.fillMaxWidth().height(48.dp), colors = ButtonDefaults.buttonColors(containerColor = Color(0xFF059669))) {
            Text("Submit & Evaluate Transcription", fontWeight = FontWeight.Bold)
        }
    }
}

@Composable
private fun ResultAnalysisScreen(state: StenoUiState, vm: StenoViewModel) {
    val r = state.lastResult ?: return
    val ok = r.errorPercentage <= r.preset.allowedErrorUrPercent
    Column(modifier = Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Card(colors = CardDefaults.cardColors(containerColor = if (ok) Color(0xFFECFDF5) else Color(0xFFFEF2F2))) {
            Column(modifier = Modifier.padding(16.dp)) {
                Text(if (ok) "Qualifying Accuracy (${r.preset.title})" else "Above ${r.preset.allowedErrorUrPercent}% Error Limit", fontWeight = FontWeight.Bold, color = if (ok) Color(0xFF065F46) else Color(0xFF991B1B))
                Text("Accuracy: ${"%.2f".format(r.accuracyPercentage)}% | Error: ${"%.2f".format(r.errorPercentage)}% | Net: ${"%.1f".format(r.netWpm)} WPM", fontSize = 13.sp)
            }
        }
        SectionCard("Detailed Statistics") {
            listOf(
                "Selected Speed" to "${r.selectedWpm} WPM",
                "Dictation Duration" to "%02d:%02d".format(r.dictationDurationSec / 60, r.dictationDurationSec % 60),
                "Typing Duration" to "%02d:%02d".format(r.typingDurationSec / 60, r.typingDurationSec % 60),
                "Words Dictated" to "${r.totalWordsDictated}", "Words Typed" to "${r.totalWordsTyped}",
                "Correct Words" to "${r.correctWords}", "Wrong Words" to "${r.wrongWords}",
                "Missing Words" to "${r.missingWords}", "Extra Words" to "${r.extraWords}",
                "Error %" to "${"%.2f".format(r.errorPercentage)}%", "Accuracy %" to "${"%.2f".format(r.accuracyPercentage)}%",
                "Gross WPM" to "${"%.1f".format(r.grossWpm)} WPM", "Net WPM" to "${"%.1f".format(r.netWpm)} WPM"
            ).forEach { (k, v) ->
                Row(modifier = Modifier.fillMaxWidth().padding(vertical = 4.dp), horizontalArrangement = Arrangement.SpaceBetween) {
                    Text(k, fontSize = 13.sp, color = Color(0xFF475569)); Text(v, fontSize = 13.sp, fontWeight = FontWeight.SemiBold)
                }
                HorizontalDivider(color = Color(0xFFE2E8F0))
            }
        }
        Row(horizontalArrangement = Arrangement.spacedBy(10.dp), modifier = Modifier.fillMaxWidth()) {
            Button(onClick = { vm.exportReportPdf(r) }, modifier = Modifier.weight(1f)) { Text("Report PDF") }
            OutlinedButton(onClick = { vm.exportTypedPdf(r) }, modifier = Modifier.weight(1f)) { Text("Typed PDF") }
        }
        SectionCard("Mistake Highlighting") {
            val ann = buildAnnotatedString {
                r.diffTokens.forEach { t ->
                    when (t.status) {
                        DiffStatus.CORRECT -> append(t.actual ?: t.expected ?: "")
                        DiffStatus.WRONG -> withStyle(SpanStyle(color = Color(0xFFB91C1C), background = Color(0xFFFEE2E2), fontWeight = FontWeight.Bold)) { append("[${t.actual} ≠ ${t.expected}]") }
                        DiffStatus.MISSING -> withStyle(SpanStyle(color = Color(0xFFB45309), background = Color(0xFFFEF3C7), textDecoration = TextDecoration.Underline)) { append("[missing: ${t.expected}]") }
                        DiffStatus.EXTRA -> withStyle(SpanStyle(color = Color(0xFF7E22CE), textDecoration = TextDecoration.LineThrough)) { append(t.actual ?: "") }
                    }
                    append(" ")
                }
            }
            Text(ann, fontSize = 14.sp, lineHeight = 22.sp)
        }
    }
}

@Composable
private fun DashboardScreen(state: StenoUiState, vm: StenoViewModel) {
    val h = state.history
    val avgAcc = if (h.isNotEmpty()) h.map { it.accuracyPercentage }.average() else 0.0
    val avgNet = if (h.isNotEmpty()) h.map { it.netWpm }.average() else 0.0
    Column(modifier = Modifier.fillMaxSize().padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Text("Performance Dashboard (Offline Saved)", fontWeight = FontWeight.Bold, fontSize = 18.sp)
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
            StatTile("Tests", "${h.size}", Modifier.weight(1f))
            StatTile("Avg Acc", "${"%.1f".format(avgAcc)}%", Modifier.weight(1f))
            StatTile("Avg Net WPM", "${"%.1f".format(avgNet)}", Modifier.weight(1f))
        }
        LazyColumn(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            items(h, key = { it.id }) { item ->
                val d = SimpleDateFormat("dd MMM, HH:mm", Locale.getDefault()).format(Date(item.timestampMillis))
                Card(modifier = Modifier.fillMaxWidth().clickable { vm.openHistoryResult(item) }, colors = CardDefaults.cardColors(containerColor = Color.White)) {
                    Row(modifier = Modifier.padding(12.dp), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
                        Column(modifier = Modifier.weight(1f)) {
                            Text("${item.preset.title} • ${item.selectedWpm} WPM", fontWeight = FontWeight.Bold, fontSize = 14.sp)
                            Text("$d • Acc: ${"%.1f".format(item.accuracyPercentage)}% • Net: ${"%.1f".format(item.netWpm)} WPM", fontSize = 12.sp, color = Color(0xFF475569))
                        }
                        IconButton(onClick = { vm.deleteHistoryItem(item.id) }) { Icon(Icons.Default.Delete, "Delete", tint = Color(0xFF94A3B8)) }
                    }
                }
            }
        }
    }
}

@Composable
private fun StatTile(label: String, value: String, modifier: Modifier = Modifier) {
    Card(modifier = modifier, colors = CardDefaults.cardColors(containerColor = Color.White)) {
        Column(modifier = Modifier.padding(12.dp), horizontalAlignment = Alignment.CenterHorizontally) {
            Text(value, fontWeight = FontWeight.Bold, fontSize = 18.sp, color = Color(0xFF0F172A))
            Text(label, fontSize = 11.sp, color = Color(0xFF64748B))
        }
    }
}

@Composable
private fun SectionCard(title: String, content: @Composable ColumnScope.() -> Unit) {
    Card(colors = CardDefaults.cardColors(containerColor = Color.White), shape = RoundedCornerShape(14.dp)) {
        Column(modifier = Modifier.padding(14.dp)) {
            Text(title, fontWeight = FontWeight.Bold, fontSize = 15.sp, color = Color(0xFF0F172A))
            Spacer(Modifier.height(8.dp)); content()
        }
    }
}
F

cat << 'F' > app/src/main/java/com/sscsteno/simulator/MainActivity.kt
package com.sscsteno.simulator

import android.Manifest
import android.content.pm.PackageManager
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.core.content.ContextCompat
import androidx.core.splashscreen.SplashScreen.Companion.installSplashScreen
import androidx.lifecycle.viewmodel.compose.viewModel
import com.sscsteno.simulator.ui.StenoAppRoot
import com.sscsteno.simulator.ui.StenoViewModel

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        installSplashScreen()
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        setContent {
            MaterialTheme {
                val vm: StenoViewModel = viewModel()
                val state by vm.uiState.collectAsState()
                val gallery = rememberLauncherForActivityResult(ActivityResultContracts.PickMultipleVisualMedia(10)) { vm.onGalleryImagesPicked(it) }
                val camera = rememberLauncherForActivityResult(ActivityResultContracts.TakePicture()) { vm.onCameraImageCaptured(it) }
                val camPerm = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { ok ->
                    if (ok) camera.launch(vm.createCameraCaptureUri())
                }
                StenoAppRoot(
                    state = state, vm = vm,
                    onPickGallery = { gallery.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly)) },
                    onCaptureCamera = {
                        if (ContextCompat.checkSelfPermission(this, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
                            camera.launch(vm.createCameraCaptureUri())
                        } else camPerm.launch(Manifest.permission.CAMERA)
                    }
                )
            }
        }
    }
}
F

echo "PART 2 DONE!"
