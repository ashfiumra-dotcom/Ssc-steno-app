#!/usr/bin/env bash
set -e

cat << 'F' > app/src/main/java/com/sscsteno/simulator/ui/PracticeAndResultScreens.kt
package com.sscsteno.simulator.ui

import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.*
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.*
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.unit.*
import com.sscsteno.simulator.eval.EvaluationEngine
import com.sscsteno.simulator.model.*
import com.sscsteno.simulator.youtube.YouTubeDictationPlayer

@Composable
internal fun OcrPreviewScreen(state: StenoUiState, vm: StenoViewModel, onPickGallery: () -> Unit, onCaptureCamera: () -> Unit) {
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
internal fun PracticeScreen(state: StenoUiState, vm: StenoViewModel) {
    val typeClockSec = if (state.timerMode == TimerMode.COUNTDOWN) state.countdownRemainingSec else state.typingElapsedSec
    Column(modifier = Modifier.fillMaxSize().padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Card(colors = CardDefaults.cardColors(containerColor = Color(0xFF0F172A)), shape = RoundedCornerShape(14.dp)) {
            Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
                    Column {
                        Text("DICTATION TIMER", color = Color(0xFF94A3B8), fontSize = 10.sp, fontWeight = FontWeight.Bold)
                        Text(
                            "%02d:%02d".format(state.dictationElapsedSec / 60, state.dictationElapsedSec % 60) + if (state.isDictationTimerRunning) " ●" else "",
                            color = if (state.isDictationTimerRunning) Color(0xFF38BDF8) else Color.White,
                            fontWeight = FontWeight.Bold, fontSize = 17.sp
                        )
                    }
                    Column(horizontalAlignment = Alignment.CenterHorizontally) {
                        Text("TYPING (${state.timerMode.label.uppercase()})", color = Color(0xFF94A3B8), fontSize = 10.sp, fontWeight = FontWeight.Bold)
                        Text(
                            "%02d:%02d".format(typeClockSec / 60, typeClockSec % 60) + if (state.isTypingTimerRunning) " ●" else "",
                            color = if (state.isTypingTimerRunning) Color(0xFF34D399) else Color.White,
                            fontWeight = FontWeight.Bold, fontSize = 17.sp
                        )
                    }
                    FilledTonalButton(
                        onClick = { vm.toggleTypingTimer() },
                        contentPadding = PaddingValues(horizontal = 10.dp, vertical = 4.dp),
                        colors = ButtonDefaults.filledTonalButtonColors(
                            containerColor = if (state.isTypingTimerRunning) Color(0xFFD97706) else Color(0xFF059669),
                            contentColor = Color.White
                        )
                    ) { Text(if (state.isTypingTimerRunning) "Pause Typing" else "Start Typing", fontSize = 11.sp, fontWeight = FontWeight.Bold) }
                }
                Text(if (state.passageText.isNotBlank()) "Reference Passage Hidden • Shorthand sunne ke baad 'Start Typing' dabakar transcribe karein" else "Audio-Only Practice • Separate Dictation & Typing Timers", color = Color(0xFFCBD5E1), fontSize = 11.sp)
            }
        }

        when (state.sourceMode) {
            SourceMode.VOICE_RECORDING -> {
                val ap = state.audioPlaybackState
                val posSec = (ap.positionMs / 1000L).toInt(); val durSec = (ap.durationMs / 1000L).toInt()
                LinearProgressIndicator(progress = { if (ap.durationMs > 0) (ap.positionMs.toFloat() / ap.durationMs).coerceIn(0f, 1f) else 0f }, modifier = Modifier.fillMaxWidth())
                Text("Audio: %02d:%02d / %02d:%02d  •  Speed: ${ap.speed}x".format(posSec / 60, posSec % 60, durSec / 60, durSec % 60), fontSize = 12.sp, color = Color(0xFF475569))
                Row(modifier = Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    Button(onClick = { vm.playOrPauseAudio() }, enabled = !ap.isPlaying || !state.examLockReplay) {
                        Text(if (ap.isPlaying) "Pause" else if (ap.positionMs > 0L) "Resume" else "Start Audio")
                    }
                    OutlinedButton(onClick = { vm.rewindAudio(5) }, enabled = !state.examLockReplay) { Text("-5s") }
                    OutlinedButton(onClick = { vm.rewindAudio(20) }, enabled = !state.examLockReplay) { Text("-20s") }
                    OutlinedButton(onClick = { vm.restartAudio() }, enabled = !state.examLockReplay) { Text("Restart") }
                    OutlinedButton(onClick = { vm.stopAudio() }) { Text("Stop") }
                }
            }
            SourceMode.YOUTUBE_LINK -> {
                val vid = state.youtubeVideoId ?: ""
                YouTubeDictationPlayer(
                    videoId = vid, playbackSpeed = state.mediaPlaybackSpeed,
                    examLocked = state.examLockReplay, isDictationStarted = state.isYoutubeDictationStarted,
                    onStartDictation = { vm.onStartYoutubeDictation() }, onPauseDictation = { vm.onPauseYoutubeDictation() }
                )
            }
            else -> {
                val prog = state.dictationProgress
                LinearProgressIndicator(progress = { if (prog.totalWords > 0) (prog.spokenWordsSoFar.toFloat() / prog.totalWords).coerceIn(0f, 1f) else 0f }, modifier = Modifier.fillMaxWidth())
                Text("${prog.status.name} • ${prog.spokenWordsSoFar}/${prog.totalWords} words • Target: ${state.selectedWpm} | Live: ${"%.0f".format(prog.measuredEffectiveWpm)} WPM", fontSize = 11.sp, color = Color(0xFF475569))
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
            }
        }

        OutlinedTextField(
            value = state.typedText, onValueChange = { vm.onTypedTextChanged(it) },
            label = { Text("Transcription Box (Auto-saved • ${EvaluationEngine.countWords(state.typedText)} words)") },
            placeholder = { Text("Yahan type karein... (Alag typing time track karne ke liye upar 'Start Typing' dabayein)") },
            modifier = Modifier.fillMaxWidth().weight(1f)
        )
        Button(onClick = { vm.submitTest() }, modifier = Modifier.fillMaxWidth().height(48.dp), colors = ButtonDefaults.buttonColors(containerColor = Color(0xFF059669))) {
            Icon(Icons.Default.CheckCircle, null); Spacer(Modifier.width(8.dp))
            Text("Submit & Evaluate Transcription", fontWeight = FontWeight.Bold)
        }
    }
}

@Composable
internal fun ResultAnalysisScreen(state: StenoUiState, vm: StenoViewModel) {
    val r = state.lastResult ?: return
    val ok = r.hasTranscript && r.errorPercentage <= r.preset.allowedErrorUrPercent
    Column(modifier = Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Card(colors = CardDefaults.cardColors(containerColor = if (!r.hasTranscript) Color(0xFFEFF6FF) else if (ok) Color(0xFFECFDF5) else Color(0xFFFEF2F2))) {
            Column(modifier = Modifier.padding(16.dp)) {
                if (!r.hasTranscript) {
                    Text("Audio-Only Practice Completed (${r.sourceMode.label})", fontWeight = FontWeight.Bold, color = Color(0xFF1E3A8A))
                    Text("Words Typed: ${r.totalWordsTyped} | Gross Speed: ${"%.1f".format(r.grossWpm)} WPM", fontSize = 13.sp)
                } else {
                    Text(if (ok) "Qualifying Accuracy (${r.preset.title})" else "Above ${r.preset.allowedErrorUrPercent}% Error Limit", fontWeight = FontWeight.Bold, color = if (ok) Color(0xFF065F46) else Color(0xFF991B1B))
                    Text("Accuracy: ${"%.2f".format(r.accuracyPercentage)}% | Error: ${"%.2f".format(r.errorPercentage)}% | Net: ${"%.1f".format(r.netWpm)} WPM", fontSize = 13.sp)
                }
            }
        }
        SectionCard("Detailed Statistics") {
            val rows = if (!r.hasTranscript) listOf(
                "Source Mode" to r.sourceMode.label,
                "Dictation Duration" to "%02d:%02d".format(r.dictationDurationSec / 60, r.dictationDurationSec % 60),
                "Typing Duration" to "%02d:%02d".format(r.typingDurationSec / 60, r.typingDurationSec % 60),
                "Total Words Typed" to "${r.totalWordsTyped}", "Gross WPM" to "${"%.1f".format(r.grossWpm)} WPM"
            ) else listOf(
                "Selected Speed" to "${r.selectedWpm} WPM",
                "Dictation Duration" to "%02d:%02d".format(r.dictationDurationSec / 60, r.dictationDurationSec % 60),
                "Typing Duration" to "%02d:%02d".format(r.typingDurationSec / 60, r.typingDurationSec % 60),
                "Words Dictated" to "${r.totalWordsDictated}", "Words Typed" to "${r.totalWordsTyped}",
                "Correct Words" to "${r.correctWords}", "Wrong Words" to "${r.wrongWords}",
                "Missing Words" to "${r.missingWords}", "Extra Words" to "${r.extraWords}",
                "Error %" to "${"%.2f".format(r.errorPercentage)}%", "Accuracy %" to "${"%.2f".format(r.accuracyPercentage)}%",
                "Gross WPM" to "${"%.1f".format(r.grossWpm)} WPM", "Net WPM" to "${"%.1f".format(r.netWpm)} WPM"
            )
            rows.forEach { (k, v) ->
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
        if (r.hasTranscript) {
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
}
F
echo "U6 DONE!"
