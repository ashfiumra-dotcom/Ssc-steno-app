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
                                modifier = Modifier.fillMaxWidth().padding(vertical = 3.dp).background(if (sel) Color(0xFFE0F2FE) else Color(0xFFF8FAFC), RoundedCornerShape(8.dp)).clickable { vm.selectRecording(rec) }.padding(horizontal = 10.dp, vertical = 6.dp),
                                horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically
                            ) {
                                Text("${if (sel) "✓ " else ""}${rec.displayName} (%02d:%02d)".format(rec.durationSec / 60, rec.durationSec % 60), fontSize = 13.sp, modifier = Modifier.weight(1f))
                                IconButton(onClick = { vm.deleteRecording(rec) }, modifier = Modifier.size(28.dp)) { Icon(Icons.Default.Delete, null, tint = Color.Gray, modifier = Modifier.size(16.dp)) }
                            }
                        }
                    }
                    Spacer(Modifier.height(8.dp))
                    SpeedRow(state.mediaPlaybackSpeed) { vm.setMediaPlaybackSpeed(it) }
                    TextButton(onClick = { showOptionalRef = !showOptionalRef }) { Text(if (showOptionalRef) "Hide Reference Text" else "+ Optional Reference Text (Accuracy check ke liye)") }
                    if (showOptionalRef) OutlinedTextField(value = state.passageText, onValueChange = { vm.updatePassageText(it) }, label = { Text("Reference Transcript") }, minLines = 2, maxLines = 4, modifier = Modifier.fillMaxWidth())
                }
            }

            SourceMode.YOUTUBE_LINK -> {
                SectionCard("YouTube Video ki Asli Audio se Dictation") {
                    Text("Neeche YouTube link paste karein — next screen par asli YouTube video ki audio hi chalegi.", fontSize = 12.sp, color = Color(0xFF475569))
                    Spacer(Modifier.height(8.dp))
                    OutlinedTextField(value = state.youtubeUrlInput, onValueChange = { vm.updateYoutubeUrl(it) }, label = { Text("YouTube Video Link Yahan Paste Karein") }, placeholder = { Text("https://youtu.be/... ya https://youtube.com/watch?v=...") }, singleLine = true, modifier = Modifier.fillMaxWidth())
                    Spacer(Modifier.height(6.dp))
                    if (state.youtubeVideoId != null) Text("✓ YouTube Video Ready (ID: ${state.youtubeVideoId})", color = Color(0xFF059669), fontSize = 12.sp, fontWeight = FontWeight.Bold)
                    else if (state.youtubeUrlInput.isNotBlank()) Text("Valid YouTube link paste karein", color = Color(0xFFDC2626), fontSize = 12.sp)
                    Spacer(Modifier.height(8.dp))
                    SpeedRow(state.mediaPlaybackSpeed) { vm.setMediaPlaybackSpeed(it) }
                    TextButton(onClick = { showOptionalRef = !showOptionalRef }) { Text(if (showOptionalRef) "Hide Reference Text" else "+ Optional Reference Text (Accuracy check ke liye)") }
                    if (showOptionalRef) OutlinedTextField(value = state.passageText, onValueChange = { vm.updatePassageText(it) }, label = { Text("Reference Transcript") }, minLines = 2, maxLines = 4, modifier = Modifier.fillMaxWidth())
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
                        val ocrErr = state.ocrError
                        if (ocrErr != null) Text(ocrErr, color = Color(0xFFFCA5A5), fontSize = 12.sp)
                        Row(horizontalArrangement = Arrangement.spacedBy(10.dp), modifier = Modifier.fillMaxWidth()) {
                            Button(onClick = onCaptureCamera, modifier = Modifier.weight(1f), colors = ButtonDefaults.buttonColors(containerColor = Color(0xFF0284C7))) { Icon(Icons.Default.CameraAlt, null, modifier = Modifier.size(18.dp)); Spacer(Modifier.width(6.dp)); Text("Camera") }
                            Button(onClick = onPickGallery, modifier = Modifier.weight(1f), colors = ButtonDefaults.buttonColors(containerColor = Color(0xFF0EA5E9))) { Icon(Icons.Default.PhotoLibrary, null, modifier = Modifier.size(18.dp)); Spacer(Modifier.width(6.dp)); Text("Gallery") }
                        }
                        if (state.ocrPages.isNotEmpty()) OutlinedButton(onClick = { vm.selectTab(AppTab.OCR_PREVIEW) }, modifier = Modifier.fillMaxWidth()) { Text("Preview Scanned Text (${state.ocrPages.size} page(s))", color = Color(0xFF38BDF8)) }
                    }
                }
                SectionCard("Passage Text") {
                    Row(modifier = Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        listOf(SourceMode.IMAGE_OCR, SourceMode.CUSTOM_TEXT, SourceMode.SAMPLE_PASSAGE).forEach { m -> FilterChip(selected = state.sourceMode == m, onClick = { vm.selectSourceMode(m) }, label = { Text(m.label) }) }
                    }
                    Spacer(Modifier.height(8.dp))
                    OutlinedTextField(value = state.passageText, onValueChange = { vm.updatePassageText(it) }, label = { Text("Passage (${EvaluationEngine.countWords(state.passageText)} words)") }, minLines = 4, maxLines = 8, modifier = Modifier.fillMaxWidth())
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
                            DropdownMenu(expanded = exp, onDismissRequest = { exp = false }) { state.availableVoices.forEach { v -> DropdownMenuItem(text = { Text(v.displayName) }, onClick = { vm.selectVoice(v.name); exp = false }) } }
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
                if (state.isCustomWpm) OutlinedTextField(value = state.customWpmInput, onValueChange = { vm.enableCustomWpm(it) }, label = { Text("Custom WPM (40-160)") }, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number), singleLine = true, modifier = Modifier.fillMaxWidth())
            }
            Spacer(Modifier.height(8.dp))
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.SpaceBetween, modifier = Modifier.fillMaxWidth()) {
                Text("Timer:", fontSize = 13.sp, fontWeight = FontWeight.Medium)
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) { TimerMode.entries.forEach { tm -> FilterChip(selected = state.timerMode == tm, onClick = { vm.selectTimerMode(tm) }, label = { Text(tm.label) }) } }
            }
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.SpaceBetween, modifier = Modifier.fillMaxWidth()) {
                Column(modifier = Modifier.weight(1f)) {
                    Text("Exam Simulation (Disable Replay)", fontSize = 13.sp, fontWeight = FontWeight.Medium)
                    Text("Locks Pause & Replay Controls", fontSize = 11.sp, color = Color.Gray)
                }
                Switch(checked = state.examLockReplay, onCheckedChange = { vm.toggleExamLockReplay(it) })
            }
        }

        val canStart = when (state.sourceMode) {
            SourceMode.VOICE_RECORDING -> state.selectedRecording != null
            SourceMode.YOUTUBE_LINK -> state.youtubeVideoId != null
            else -> state.passageText.isNotBlank()
        }
        Button(onClick = { vm.beginPracticeSession() }, enabled = canStart, modifier = Modifier.fillMaxWidth().height(52.dp), shape = RoundedCornerShape(12.dp)) {
            Icon(Icons.Default.PlayArrow, null); Spacer(Modifier.width(8.dp))
            Text(when (state.sourceMode) { SourceMode.YOUTUBE_LINK -> "Start YouTube Audio Dictation"; SourceMode.VOICE_RECORDING -> "Start My Voice Dictation"; else -> "Start AI Dictation (${state.selectedWpm} WPM)" }, fontWeight = FontWeight.Bold)
        }
    }
}

@Composable
private fun SpeedRow(current: Float, onSelect: (Float) -> Unit) {
    Column {
        Text("Playback Speed:", fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
        Row(modifier = Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            listOf(0.75f, 0.85f, 1.0f, 1.15f, 1.25f).forEach { spd -> FilterChip(selected = current == spd, onClick = { onSelect(spd) }, label = { Text("${spd}x") }) }
        }
    }
}
F
echo "K6B DONE!"
