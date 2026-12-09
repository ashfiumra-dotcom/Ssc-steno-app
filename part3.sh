#!/usr/bin/env bash
set -e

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
    fun updateYoutubeUrl(url: String) { _uiState.update { it.copy(youtubeUrlInput = url, youtubeVideoId = YouTubeUrlParser.extractVideoId(url)) } }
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
            state.statusBanner?.let
