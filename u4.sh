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
    val aiPaceMultiplier: Float = 1.0f,
    val timerMode: TimerMode = TimerMode.COUNTDOWN, val examLockReplay: Boolean = false,
    val selectedVoiceName: String? = null, val availableVoices: List<VoiceOption> = emptyList(),
    val ocrPages: List<OcrPageResult> = emptyList(), val isOcrRunning: Boolean = false, val ocrError: String? = null,
    val passageText: String = "", val typedText: String = "",
    val isDictationTimerRunning: Boolean = false, val dictationElapsedSec: Int = 0,
    val isTypingTimerRunning: Boolean = false, val typingElapsedSec: Int = 0, val countdownRemainingSec: Int = 50 * 60,
    val dictationProgress: DictationProgress = DictationProgress(),
    val isRecordingAudio: Boolean = false, val recordingSeconds: Int = 0,
    val savedRecordings: List<RecordedAudioItem> = emptyList(), val selectedRecording: RecordedAudioItem? = null,
    val audioPlaybackState: AudioPlaybackState = AudioPlaybackState(),
    val mediaPlaybackSpeed: Float = 1.0f,
    val youtubeUrlInput: String = "", val youtubeVideoId: String? = null, val isYoutubeDictationStarted: Boolean = false,
    val savedExercises: List<SavedExercise> = emptyList(),
    val editingExerciseId: Long? = null, val exTitleInput: String = "", val exCategoryInput: String = "Grade D",
    val exBodyInput: String = "", val exLangInput: DictationLanguage = DictationLanguage.ENGLISH,
    val historyFilter: HistoryFilter = HistoryFilter.ALL,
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
    private var dictTimerJob: Job? = null
    private var typingTimerJob: Job? = null
    private var recTimerJob: Job? = null
    private var pendingCameraUri: Uri? = null

    init {
        viewModelScope.launch { dictationEngine.availableVoices.collect { v -> _uiState.update { it.copy(availableVoices = v) } } }
        viewModelScope.launch {
            dictationEngine.progress.collect { p ->
                _uiState.update { it.copy(dictationProgress = p) }
                if (p.status == DictationStatus.SPEAKING) startDictationTimer()
                else pauseDictationTimer()
            }
        }
        viewModelScope.launch { audioPlayer.state.collect { st -> _uiState.update { it.copy(audioPlaybackState = st) } } }
        viewModelScope.launch { dictationEngine.ttsError.collect { e -> if (e != null) _uiState.update { it.copy(statusBanner = e) } } }
        refreshRecordings(); loadExercises(); loadHistory()
    }

    fun selectTab(tab: AppTab) = _uiState.update { it.copy(activeTab = tab, statusBanner = null) }
    fun selectHistoryFilter(f: HistoryFilter) = _uiState.update { it.copy(historyFilter = f) }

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
    fun setAiPaceMultiplier(mult: Float) { dictationEngine.setPaceMultiplier(mult); _uiState.update { it.copy(aiPaceMultiplier = mult) } }

    fun selectSourceMode(mode: SourceMode) {
        val prev = _uiState.value
        val s = when (mode) {
            SourceMode.SAMPLE_PASSAGE -> sampleFor(prev.language)
            SourceMode.YOUTUBE_LINK, SourceMode.VOICE_RECORDING -> ""
            else -> prev.passageText
        }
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
        val ytId = if (text.trim().startsWith("http") && (text.contains("youtu.be") || text.contains("youtube.com"))) YouTubeUrlParser.extractVideoId(text) else null
        if (ytId != null && _uiState.value.sourceMode != SourceMode.YOUTUBE_LINK) {
            _uiState.update { it.copy(sourceMode = SourceMode.YOUTUBE_LINK, youtubeUrlInput = text.trim(), youtubeVideoId = ytId, passageText = "") }
        } else _uiState.update { it.copy(passageText = text) }
    }

    // Saved Exercise Bank
    fun updateExTitle(t: String) = _uiState.update { it.copy(exTitleInput = t) }
    fun updateExCategory(c: String) = _uiState.update { it.copy(exCategoryInput = c) }
    fun updateExBody(b: String) = _uiState.update { it.copy(exBodyInput = b) }
    fun updateExLang(l: DictationLanguage) = _uiState.update { it.copy(exLangInput = l) }
    fun newExerciseDraft() = _uiState.update { it.copy(editingExerciseId = null, exTitleInput = "", exBodyInput = "", exCategoryInput = "Grade D") }
    fun editExercise(ex: SavedExercise) = _uiState.update {
        it.copy(editingExerciseId = ex.id, exTitleInput = ex.title, exCategoryInput = ex.category, exBodyInput = ex.passageText, exLangInput = ex.language)
    }
    fun saveExerciseFromEditor() {
        val s = _uiState.value
        if (s.exTitleInput.isBlank() || s.exBodyInput.isBlank()) {
            _uiState.update { it.copy(statusBanner = "Title aur Exercise text dono likhein.") }; return
        }
        val ex = SavedExercise(
            id = s.editingExerciseId ?: 0L, title = s.exTitleInput.trim(),
            category = s.exCategoryInput.ifBlank { "Custom" }, language = s.exLangInput,
            passageText = s.exBodyInput.trim(), wordCount = EvaluationEngine.countWords(s.exBodyInput),
            updatedAtMillis = System.currentTimeMillis()
        )
        viewModelScope.launch(Dispatchers.IO) {
            db.saveExercise(ex); loadExercises()
            _uiState.update { it.copy(editingExerciseId = null, exTitleInput = "", exBodyInput = "", statusBanner = "Exercise permanently saved!") }
        }
    }
    fun saveCurrentPassageToExercises() {
        val s = _uiState.value
        if (s.passageText.isBlank()) return
        val ex = SavedExercise(
            title = "Practice ${s.language.label.take(3)} (${EvaluationEngine.countWords(s.passageText)}w)",
            category = if (s.preset == ExamPreset.GRADE_C) "Grade C" else "Grade D",
            language = s.language, passageText = s.passageText.trim(),
            wordCount = EvaluationEngine.countWords(s.passageText), updatedAtMillis = System.currentTimeMillis()
        )
        viewModelScope.launch(Dispatchers.IO) {
            db.saveExercise(ex); loadExercises()
            _uiState.update { it.copy(statusBanner = "Passage Exercises Library me save ho gaya!") }
        }
    }
    fun practiceSavedExercise(ex: SavedExercise) {
        selectLanguage(ex.language)
        _uiState.update { it.copy(sourceMode = SourceMode.SAVED_EXERCISE, passageText = ex.passageText, activeTab = AppTab.HOME, statusBanner = "Loaded: ${ex.title}") }
    }
    fun deleteExercise(id: Long) = viewModelScope.launch(Dispatchers.IO) { db.deleteExercise(id); loadExercises() }
    private fun loadExercises() = viewModelScope.launch(Dispatchers.IO) { _uiState.update { it.copy(savedExercises = db.getAllExercises()) } }

    // Voice Recording & Audio
    fun startVoiceRecording() {
        runCatching { voiceRecorder.startRecording() }.onSuccess {
            _uiState.update { it.copy(isRecordingAudio = true, recordingSeconds = 0, statusBanner = null) }
            recTimerJob?.cancel()
            recTimerJob = viewModelScope.launch { while (true) { delay(1000L); _uiState.update { it.copy(recordingSeconds = it.recordingSeconds + 1) } } }
        }.onFailure { e -> _uiState.update { it.copy(statusBanner = "Mic error: ${e.localizedMessage}") } }
    }
    fun stopVoiceRecording() {
        recTimerJob?.cancel(); recTimerJob = null
        val item = voiceRecorder.stopRecording(); refreshRecordings()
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
    fun updateYoutubeUrl(url: String) = _uiState.update { it.copy(youtubeUrlInput = url, youtubeVideoId = YouTubeUrlParser.extractVideoId(url)) }

    fun playOrPauseAudio() {
        if (_uiState.value.audioPlaybackState.isPlaying) { audioPlayer.pause(); pauseDictationTimer() }
        else audioPlayer.playOrResume { startDictationTimer() }
    }
    fun rewindAudio(sec: Int) = audioPlayer.rewindSeconds(sec)
    fun restartAudio() = audioPlayer.restart { startDictationTimer() }
    fun stopAudio() { audioPlayer.stop(); pauseDictationTimer() }

    fun onStartYoutubeDictation() {
        _uiState.update { it.copy(isYoutubeDictationStarted = true) }
        startDictationTimer()
    }
    fun onPauseYoutubeDictation() = pauseDictationTimer()

    // OCR
    fun createCameraCaptureUri(): Uri {
        val dir = File(context.cacheDir, "captures").apply { mkdirs() }
        val uri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", File(dir, "cap_${System.currentTimeMillis()}.jpg"))
        pendingCameraUri = uri; return uri
    }
    fun onCameraImageCaptured(ok: Boolean) { if (ok) pendingCameraUri?.let { processImages(listOf(it)) } }
    fun onGalleryImagesPicked(uris: List<Uri>) { if (uris.isNotEmpty()) processImages(uris) }
    private fun processImages(uris: List<Uri>) {
        viewModelScope.launch {
            _uiState.update { it.copy(isOcrRunning = true, ocrError = null) }
            try {
                val res = ocrExtractor.extractFromUris(uris, _uiState.value.language)
                val pages = _uiState.value.ocrPages + res
                val merged = pages.map { it.extractedText.trim() }.filter { it.isNotEmpty() }.joinToString("\n\n")
                if (merged.isBlank()) _uiState.update { it.copy(isOcrRunning = false, ocrError = "No readable text found.") }
                else _uiState.update { it.copy(isOcrRunning = false, ocrPages = pages, passageText = merged, sourceMode = SourceMode.IMAGE_OCR, activeTab = AppTab.OCR_PREVIEW) }
            } catch (e: Exception) { _uiState.update { it.copy(isOcrRunning = false, ocrError = "OCR error: ${e.localizedMessage}") } }
        }
    }
    fun removeOcrPage(id: String) {
        val pages = _uiState.value.ocrPages.filterNot { it.id == id }
        _uiState.update { it.copy(ocrPages = pages, passageText = pages.map { p -> p.extractedText.trim() }.filter { s -> s.isNotEmpty() }.joinToString("\n\n")) }
    }
    fun clearOcrPages() = _uiState.update { it.copy(ocrPages = emptyList(), passageText = "") }

    // Session & Separate Timers
    fun beginPracticeSession() {
        var s = _uiState.value
        val fallbackYt = if (s.sourceMode != SourceMode.YOUTUBE_LINK && s.passageText.trim().let { it.contains("youtu.be") || it.contains("youtube.com") }) YouTubeUrlParser.extractVideoId(s.passageText) else null
        if (fallbackYt != null) {
            s = s.copy(sourceMode = SourceMode.YOUTUBE_LINK, youtubeUrlInput = s.passageText.trim(), youtubeVideoId = fallbackYt, passageText = "")
            _uiState.value = s
        }
        when (s.sourceMode) {
            SourceMode.VOICE_RECORDING -> {
                val rec = s.selectedRecording ?: run { _uiState.update { it.copy(statusBanner = "Pehle apni voice record karein.") }; return }
                runCatching { audioPlayer.prepare(rec.filePath, s.mediaPlaybackSpeed) }.onFailure { e -> _uiState.update { it.copy(statusBanner = "Audio error: ${e.localizedMessage}") }; return }
            }
            SourceMode.YOUTUBE_LINK -> if (s.youtubeVideoId == null) { _uiState.update { it.copy(statusBanner = "Valid YouTube link paste karein.") }; return }
            else -> {
                if (s.passageText.trim().isEmpty()) { _uiState.update { it.copy(statusBanner = "Please enter or scan a passage.") }; return }
                dictationEngine.configureLanguage(s.language, s.selectedVoiceName)
                dictationEngine.setPaceMultiplier(s.aiPaceMultiplier)
                dictationEngine.preparePassage(s.passageText.trim(), s.selectedWpm)
            }
        }
        dictTimerJob?.cancel(); typingTimerJob?.cancel()
        val cMin = if (s.preset == ExamPreset.CUSTOM) 15 else if (s.language == DictationLanguage.HINDI) s.preset.transcriptionMinutesHi else s.preset.transcriptionMinutesEn
        db.saveDraft("", s.passageText)
        _uiState.update {
            it.copy(
                activeTab = AppTab.PRACTICE, typedText = "",
                isDictationTimerRunning = false, dictationElapsedSec = 0,
                isTypingTimerRunning = false, typingElapsedSec = 0,
                countdownRemainingSec = cMin * 60, isYoutubeDictationStarted = false, statusBanner = null
            )
        }
    }

    fun startOrResumeDictation() = dictationEngine.startOrResume()
    fun pauseDictation() = dictationEngine.pause()
    fun replayPreviousSentence() = dictationEngine.replayPreviousSentence()
    fun repeatPreviousParagraph() = dictationEngine.repeatPreviousParagraph()
    fun restartDictation() = dictationEngine.restart()
    fun stopDictation() = dictationEngine.stop()
    fun onTypedTextChanged(t: String) { _uiState.update { it.copy(typedText = t) }; db.saveDraft(t, _uiState.value.passageText) }

    private fun startDictationTimer() {
        if (dictTimerJob?.isActive == true) return
        _uiState.update { it.copy(isDictationTimerRunning = true) }
        dictTimerJob = viewModelScope.launch {
            while (true) { delay(1000L); _uiState.update { it.copy(dictationElapsedSec = it.dictationElapsedSec + 1) } }
        }
    }
    private fun pauseDictationTimer() { dictTimerJob?.cancel(); dictTimerJob = null; _uiState.update { it.copy(isDictationTimerRunning = false) } }

    fun toggleTypingTimer() {
        if (_uiState.value.isTypingTimerRunning) pauseTypingTimer() else startTypingTimer()
    }
    private fun startTypingTimer() {
        if (typingTimerJob?.isActive == true) return
        _uiState.update { it.copy(isTypingTimerRunning = true) }
        typingTimerJob = viewModelScope.launch {
            while (true) {
                delay(1000L)
                _uiState.update { it.copy(typingElapsedSec = it.typingElapsedSec + 1, countdownRemainingSec = (it.countdownRemainingSec - 1).coerceAtLeast(0)) }
                if (_uiState.value.timerMode == TimerMode.COUNTDOWN && _uiState.value.countdownRemainingSec == 0) { submitTest(); break }
            }
        }
    }
    private fun pauseTypingTimer() { typingTimerJob?.cancel(); typingTimerJob = null; _uiState.update { it.copy(isTypingTimerRunning = false) } }

    fun submitTest() {
        dictationEngine.stop(); audioPlayer.stop(); pauseDictationTimer(); pauseTypingTimer()
        val s = _uiState.value
        val dictSec = s.dictationElapsedSec.coerceAtLeast((s.dictationProgress.elapsedDictationMs / 1000L).toInt())
        val typeSec = if (s.typingElapsedSec > 0) s.typingElapsedSec else dictSec.coerceAtLeast(1)
        viewModelScope.launch {
            val ev = withContext(Dispatchers.Default) {
                EvaluationEngine.evaluate(s.passageText, s.typedText, s.preset, s.language, s.sourceMode, s.selectedWpm, dictSec, typeSec)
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
        "महोदय, मैं आपका ध्यान देश में डिजिटल शिक्षा के बढ़ते महत्व की ओर आकर्षित करना चाहता हूँ। ग्रामीण और शहरी क्षेत्रों के बीच तकनीकी अंतर को समाप्त करने के लिए हमें निरंतर प्रयास करने होंगे।\n\nसरकार द्वारा प्रारंभ की गई विभिन्न योजनाओं से विद्यार्थियों को घर बैठे गुणवत्तापूर्ण अध्ययन सामग्री प्राप्त हो रही है।"
    else "Honourable Speaker Sir, I rise to draw the attention of this House toward the rapid transformation taking place in public administration and digital governance across the nation. Timely delivery of citizen services depends upon transparency, accountability, and continuous skill development among government personnel."

    override fun onCleared() {
        dictTimerJob?.cancel(); typingTimerJob?.cancel(); recTimerJob?.cancel()
        dictationEngine.shutdown(); audioPlayer.release(); ocrExtractor.close(); db.close()
        super.onCleared()
    }
}
F
echo "U4 DONE!"
