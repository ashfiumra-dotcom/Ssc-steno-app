#!/usr/bin/env bash
set -e

cat << 'F' > app/src/main/java/com/sscsteno/simulator/ui/Screens.kt
package com.sscsteno.simulator.ui

import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.*
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.*
import com.sscsteno.simulator.eval.EvaluationEngine
import com.sscsteno.simulator.model.*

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
                        Text("SSC Steno Pro", fontWeight = FontWeight.Bold, fontSize = 18.sp)
                        Text("${state.preset.title} • ${state.sourceMode.label}", fontSize = 12.sp, color = Color(0xFF38BDF8))
                    }
                },
                colors = TopAppBarDefaults.topAppBarColors(containerColor = Color(0xFF0F172A), titleContentColor = Color.White)
            )
        },
        bottomBar = {
            if (state.activeTab != AppTab.PRACTICE) {
                NavigationBar(containerColor = Color.White) {
                    NavigationBarItem(
                        selected = state.activeTab == AppTab.HOME || state.activeTab == AppTab.OCR_PREVIEW || state.activeTab == AppTab.RESULT,
                        onClick = { vm.selectTab(AppTab.HOME) },
                        icon = { Icon(Icons.Default.PlayCircle, null) },
                        label = { Text("Practice") }
                    )
                    NavigationBarItem(
                        selected = state.activeTab == AppTab.EXERCISES,
                        onClick = { vm.selectTab(AppTab.EXERCISES) },
                        icon = { Icon(Icons.Default.LibraryBooks, null) },
                        label = { Text("Exercises (${state.savedExercises.size})") }
                    )
                    NavigationBarItem(
                        selected = state.activeTab == AppTab.DASHBOARD,
                        onClick = { vm.selectTab(AppTab.DASHBOARD) },
                        icon = { Icon(Icons.Default.Assessment, null) },
                        label = { Text("History") }
                    )
                }
            }
        }
    ) { padding ->
        Column(modifier = Modifier.fillMaxSize().padding(padding).background(Color(0xFFF1F5F9))) {
            val banner = state.statusBanner
            if (banner != null) {
                Surface(color = Color(0xFFFEF3C7), modifier = Modifier.fillMaxWidth()) {
                    Text(banner, color = Color(0xFF92400E), fontSize = 13.sp, modifier = Modifier.padding(12.dp))
                }
            }
            when (state.activeTab) {
                AppTab.HOME -> HomeSetupScreen(state, vm, onPickGallery, onCaptureCamera, onStartRecordingWithPerm, onImportAudio)
                AppTab.OCR_PREVIEW -> OcrPreviewScreen(state, vm, onPickGallery, onCaptureCamera)
                AppTab.PRACTICE -> PracticeScreen(state, vm)
                AppTab.RESULT -> ResultAnalysisScreen(state, vm)
                AppTab.EXERCISES -> ExercisesScreen(state, vm)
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
    Column(modifier = Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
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
                            Icon(Icons.Default.AudioFile, null, modifier = Modifier.size(18.dp)); Spacer(Modifier.width(6.dp)); Text("Audio File")
                        }
                    }
                    if (state.savedRecordings.isNotEmpty()) {
                        Spacer(Modifier.height(8.dp))
                        state.savedRecordings.take(5).forEach { rec ->
                            val sel = state.selectedRecording?.id == rec.id
                            Row(
                                modifier = Modifier.fillMaxWidth().padding(vertical = 3.dp).background(if (sel) Color(0xFFE0F2FE) else Color(0xFFF8FAFC), RoundedCornerShape(8.dp)).clickable { vm.selectRecording(rec) }.padding(horizontal = 10.dp, vertical = 6.dp),
                                horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically
                            ) {
                                Text("${if (sel) "✓ " else ""}${rec.displayName} (%02d:%02d)".format(rec.durationSec / 60, rec.durationSec % 60), fontSize = 13.sp, modifier = Modifier.weight(1f))
                                IconButton(onClick = { vm.deleteRecording(rec) }, modifier = Modifier.size(28.dp)) { Icon(Icons.Default.Delete, null, tint = Color.Gray, modifier = Modifier.size(16.dp)) }
                            }
                        }
                    }
                    Spacer(Modifier.height(6.dp))
                    SpeedRow("Audio Speed:", state.mediaPlaybackSpeed) { vm.setMediaPlaybackSpeed(it) }
                    TextButton(onClick = { showOptionalRef = !showOptionalRef }) { Text(if (showOptionalRef) "Hide Reference Text" else "+ Optional Reference Text") }
                    if (showOptionalRef) OutlinedTextField(value = state.passageText, onValueChange = { vm.updatePassageText(it) }, label = { Text("Reference Transcript") }, minLines = 2, maxLines = 4, modifier = Modifier.fillMaxWidth())
                }
            }

            SourceMode.YOUTUBE_LINK -> {
                SectionCard("YouTube Video Dictation (With Start Cue)") {
                    Text("Next screen par aap video aage badha kar intro/preface skip kar sakti hain aur jahan se chaho dictation shuru kar sakti hain.", fontSize = 12.sp, color = Color(0xFF475569))
                    Spacer(Modifier.height(8.dp))
                    OutlinedTextField(value = state.youtubeUrlInput, onValueChange = { vm.updateYoutubeUrl(it) }, label = { Text("YouTube Video Link Paste Karein") }, placeholder = { Text("https://youtu.be/...") }, singleLine = true, modifier = Modifier.fillMaxWidth())
                    Spacer(Modifier.height(6.dp))
                    if (state.youtubeVideoId != null) Text("✓ Ready (ID: ${state.youtubeVideoId})", color = Color(0xFF059669), fontSize = 12.sp, fontWeight = FontWeight.Bold)
                    else if (state.youtubeUrlInput.isNotBlank()) Text("Valid YouTube link paste karein", color = Color(0xFFDC2626), fontSize = 12.sp)
                    Spacer(Modifier.height(6.dp))
                    SpeedRow("YouTube Speed:", state.mediaPlaybackSpeed) { vm.setMediaPlaybackSpeed(it) }
                    TextButton(onClick = { showOptionalRef = !showOptionalRef }) { Text(if (showOptionalRef) "Hide Reference Text" else "+ Optional Reference Text") }
                    if (showOptionalRef) OutlinedTextField(value = state.passageText, onValueChange = { vm.updatePassageText(it) }, label = { Text("Reference Transcript") }, minLines = 2, maxLines = 4, modifier = Modifier.fillMaxWidth())
                }
            }

            else -> {
                Card(colors = CardDefaults.cardColors(containerColor = Color(0xFF0F172A)), shape = RoundedCornerShape(16.dp)) {
                    Column(modifier = Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Icon(Icons.Default.DocumentScanner, null, tint = Color(0xFF38BDF8))
                            Spacer(Modifier.width(8.dp))
                            Text("Image to AI Dictation (OCR)", color = Color.White, fontWeight = FontWeight.Bold, fontSize = 15.sp)
                        }
                        if (state.isOcrRunning) LinearProgressIndicator(modifier = Modifier.fillMaxWidth())
                        val ocrErr = state.ocrError
                        if (ocrErr != null) Text(ocrErr, color = Color(0xFFFCA5A5), fontSize = 12.sp)
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
                            Button(onClick = onCaptureCamera, modifier = Modifier.weight(1f), colors = ButtonDefaults.buttonColors(containerColor = Color(0xFF0284C7))) { Icon(Icons.Default.CameraAlt, null, modifier = Modifier.size(17.dp)); Spacer(Modifier.width(6.dp)); Text("Camera") }
                            Button(onClick = onPickGallery, modifier = Modifier.weight(1f), colors = ButtonDefaults.buttonColors(containerColor = Color(0xFF0EA5E9))) { Icon(Icons.Default.PhotoLibrary, null, modifier = Modifier.size(17.dp)); Spacer(Modifier.width(6.dp)); Text("Gallery") }
                        }
                        if (state.ocrPages.isNotEmpty()) OutlinedButton(onClick = { vm.selectTab(AppTab.OCR_PREVIEW) }, modifier = Modifier.fillMaxWidth()) { Text("OCR Preview (${state.ocrPages.size} page)", color = Color(0xFF38BDF8)) }
                    }
                }
                SectionCard("Passage Text") {
                    Row(modifier = Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        listOf(SourceMode.IMAGE_OCR, SourceMode.CUSTOM_TEXT, SourceMode.SAMPLE_PASSAGE).forEach { m -> FilterChip(selected = state.sourceMode == m, onClick = { vm.selectSourceMode(m) }, label = { Text(m.label) }) }
                    }
                    OutlinedTextField(value = state.passageText, onValueChange = { vm.updatePassageText(it) }, label = { Text("Passage (${EvaluationEngine.countWords(state.passageText)} words)") }, minLines = 4, maxLines = 7, modifier = Modifier.fillMaxWidth())
                    if (state.passageText.isNotBlank()) {
                        TextButton(onClick = { vm.saveCurrentPassageToExercises() }) {
                            Icon(Icons.Default.BookmarkAdd, null, modifier = Modifier.size(16.dp)); Spacer(Modifier.width(6.dp)); Text("Save to Exercises Library")
                        }
                    }
                }
                SectionCard("Language & Steno AI Voice") {
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        DictationLanguage.entries.forEach { lang -> FilterChip(selected = state.language == lang, onClick = { vm.selectLanguage(lang) }, label = { Text(lang.label) }) }
                    }
                    var exp by remember { mutableStateOf(false) }
                    val vLabel = state.availableVoices.firstOrNull { it.name == state.selectedVoiceName }?.displayName ?: state.availableVoices.firstOrNull()?.displayName ?: "Default Voice"
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Box(modifier = Modifier.weight(1f)) {
                            OutlinedButton(onClick = { exp = true }, modifier = Modifier.fillMaxWidth()) { Text(vLabel, maxLines = 1) }
                            DropdownMenu(expanded = exp, onDismissRequest = { exp = false }) { state.availableVoices.forEach { v -> DropdownMenuItem(text = { Text(v.displayName) }, onClick = { vm.selectVoice(v.name); exp = false }) } }
                        }
                        IconButton(onClick = { vm.testVoice() }) { Icon(Icons.Default.VolumeUp, "Test Voice") }
                    }
                    SpeedRow("Voice Pace Fine-Tune:", state.aiPaceMultiplier, listOf(0.90f, 1.0f, 1.10f)) { vm.setAiPaceMultiplier(it) }
                }
            }
        }

        SectionCard("SSC Mode & Timer Settings") {
            Row(modifier = Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                ExamPreset.entries.forEach { p -> FilterChip(selected = state.preset == p, onClick = { vm.selectPreset(p) }, label = { Text(p.title) }) }
            }
            if (state.sourceMode != SourceMode.VOICE_RECORDING && state.sourceMode != SourceMode.YOUTUBE_LINK) {
                Row(modifier = Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    listOf(70, 80, 90, 100).forEach { w -> FilterChip(selected = !state.isCustomWpm && state.selectedWpm == w, onClick = { vm.selectPresetWpm(w) }, label = { Text("$w WPM") }) }
                    FilterChip(selected = state.isCustomWpm, onClick = { vm.enableCustomWpm(state.customWpmInput) }, label = { Text("Custom") })
                }
                if (state.isCustomWpm) OutlinedTextField(value = state.customWpmInput, onValueChange = { vm.enableCustomWpm(it) }, label = { Text("Custom WPM (40-160)") }, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number), singleLine = true, modifier = Modifier.fillMaxWidth())
            }
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.SpaceBetween, modifier = Modifier.fillMaxWidth()) {
                Text("Typing Timer:", fontSize = 13.sp, fontWeight = FontWeight.Medium)
                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) { TimerMode.entries.forEach { tm -> FilterChip(selected = state.timerMode == tm, onClick = { vm.selectTimerMode(tm) }, label = { Text(tm.label) }) } }
            }
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.SpaceBetween, modifier = Modifier.fillMaxWidth()) {
                Text("Exam Mode (Lock Replay)", fontSize = 13.sp, fontWeight = FontWeight.Medium)
                Switch(checked = state.examLockReplay, onCheckedChange = { vm.toggleExamLockReplay(it) })
            }
        }

        val canStart = when (state.sourceMode) {
            SourceMode.VOICE_RECORDING -> state.selectedRecording != null
            SourceMode.YOUTUBE_LINK -> state.youtubeVideoId != null
            else -> state.passageText.isNotBlank()
        }
        Button(onClick = { vm.beginPracticeSession() }, enabled = canStart, modifier = Modifier.fillMaxWidth().height(50.dp), shape = RoundedCornerShape(12.dp)) {
            Icon(Icons.Default.PlayArrow, null); Spacer(Modifier.width(8.dp))
            Text(when (state.sourceMode) { SourceMode.YOUTUBE_LINK -> "Open YouTube Dictation Room"; SourceMode.VOICE_RECORDING -> "Open My Voice Room"; else -> "Start AI Dictation (${state.selectedWpm} WPM)" }, fontWeight = FontWeight.Bold)
        }
    }
}

@Composable
private fun SpeedRow(label: String, current: Float, options: List<Float> = listOf(0.75f, 0.85f, 1.0f, 1.15f, 1.25f), onSelect: (Float) -> Unit) {
    Column {
        Text(label, fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
        Row(modifier = Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            options.forEach { spd -> FilterChip(selected = current == spd, onClick = { onSelect(spd) }, label = { Text("${spd}x") }) }
        }
    }
}
F
echo "U5 DONE!"
