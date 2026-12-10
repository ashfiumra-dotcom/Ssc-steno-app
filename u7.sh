#!/usr/bin/env bash
set -e

cat << 'F' > app/src/main/java/com/sscsteno/simulator/ui/ExercisesAndDashboardScreens.kt
package com.sscsteno.simulator.ui

import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.Composable
import androidx.compose.ui.*
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.*
import com.sscsteno.simulator.eval.EvaluationEngine
import com.sscsteno.simulator.model.*
import java.text.SimpleDateFormat
import java.util.*

@Composable
internal fun ExercisesScreen(state: StenoUiState, vm: StenoViewModel) {
    Column(modifier = Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Text("Saved Exercises Library", fontWeight = FontWeight.Bold, fontSize = 18.sp, color = Color(0xFF0F172A))
        SectionCard(if (state.editingExerciseId != null) "Edit Saved Exercise" else "Create New Exercise (Permanent Save)") {
            OutlinedTextField(value = state.exTitleInput, onValueChange = { vm.updateExTitle(it) }, label = { Text("Exercise Title (e.g., Editorial #1)") }, singleLine = true, modifier = Modifier.fillMaxWidth())
            Spacer(Modifier.height(6.dp))
            Row(modifier = Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                listOf("Grade D", "Grade C", "Legal", "Editorial", "Hindi").forEach { cat ->
                    FilterChip(selected = state.exCategoryInput == cat, onClick = { vm.updateExCategory(cat) }, label = { Text(cat) })
                }
            }
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                DictationLanguage.entries.forEach { l -> FilterChip(selected = state.exLangInput == l, onClick = { vm.updateExLang(l) }, label = { Text(l.label) }) }
            }
            OutlinedTextField(value = state.exBodyInput, onValueChange = { vm.updateExBody(it) }, label = { Text("Exercise Text (${EvaluationEngine.countWords(state.exBodyInput)} words)") }, minLines = 3, maxLines = 6, modifier = Modifier.fillMaxWidth())
            Spacer(Modifier.height(8.dp))
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Button(onClick = { vm.saveExerciseFromEditor() }, modifier = Modifier.weight(1f)) {
                    Text(if (state.editingExerciseId != null) "Update Exercise" else "Save Exercise")
                }
                if (state.editingExerciseId != null) {
                    OutlinedButton(onClick = { vm.newExerciseDraft() }) { Text("Cancel") }
                }
            }
        }

        Text("Your Saved Exercises (${state.savedExercises.size})", fontWeight = FontWeight.Bold, fontSize = 15.sp, color = Color(0xFF0F172A))
        if (state.savedExercises.isEmpty()) {
            SectionCard("No Exercises Saved Yet") { Text("Upar koi exercise type karke Save karein, ya Home screen se OCR/Custom text save karein.", fontSize = 13.sp, color = Color.Gray) }
        } else {
            state.savedExercises.forEach { ex ->
                Card(colors = CardDefaults.cardColors(containerColor = Color.White), shape = RoundedCornerShape(12.dp)) {
                    Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                        Text(ex.title, fontWeight = FontWeight.Bold, fontSize = 15.sp, color = Color(0xFF0F172A))
                        Text("${ex.category} • ${ex.language.label} • ${ex.wordCount} words", fontSize = 12.sp, color = Color(0xFF64748B))
                        Text(ex.passageText.take(110) + if (ex.passageText.length > 110) "..." else "", fontSize = 12.sp, color = Color(0xFF475569))
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            Button(onClick = { vm.practiceSavedExercise(ex) }, contentPadding = PaddingValues(horizontal = 12.dp, vertical = 4.dp)) {
                                Icon(Icons.Default.PlayArrow, null, modifier = Modifier.size(16.dp)); Spacer(Modifier.width(4.dp)); Text("Practice", fontSize = 12.sp)
                            }
                            OutlinedButton(onClick = { vm.editExercise(ex) }, contentPadding = PaddingValues(horizontal = 12.dp, vertical = 4.dp)) {
                                Icon(Icons.Default.Edit, null, modifier = Modifier.size(15.dp)); Spacer(Modifier.width(4.dp)); Text("Edit", fontSize = 12.sp)
                            }
                            IconButton(onClick = { vm.deleteExercise(ex.id) }) { Icon(Icons.Default.Delete, "Delete", tint = Color(0xFF94A3B8)) }
                        }
                    }
                }
            }
        }
    }
}

@Composable
internal fun DashboardScreen(state: StenoUiState, vm: StenoViewModel) {
    val filtered = state.history.filter { item ->
        when (state.historyFilter) {
            HistoryFilter.ALL -> true
            HistoryFilter.GRADE_C -> item.preset == ExamPreset.GRADE_C
            HistoryFilter.GRADE_D -> item.preset == ExamPreset.GRADE_D
            HistoryFilter.YOUTUBE -> item.sourceMode == SourceMode.YOUTUBE_LINK
            HistoryFilter.SAVED_EX -> item.sourceMode == SourceMode.SAVED_EXERCISE
        }
    }
    val scored = filtered.filter { it.hasTranscript }
    val avgAcc = if (scored.isNotEmpty()) scored.map { it.accuracyPercentage }.average() else 0.0
    val bestNet = if (scored.isNotEmpty()) scored.maxOf { it.netWpm } else 0.0
    val passCount = scored.count { it.errorPercentage <= it.preset.allowedErrorUrPercent }

    Column(modifier = Modifier.fillMaxSize().padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
        Text("Performance & History", fontWeight = FontWeight.Bold, fontSize = 18.sp, color = Color(0xFF0F172A))
        Row(modifier = Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            HistoryFilter.entries.forEach { f -> FilterChip(selected = state.historyFilter == f, onClick = { vm.selectHistoryFilter(f) }, label = { Text(f.label) }) }
        }
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
            StatTile("Tests", "${filtered.size}", Modifier.weight(1f))
            StatTile("Best Net", "${"%.0f".format(bestNet)}", Modifier.weight(1f))
            StatTile("Avg Acc", "${"%.1f".format(avgAcc)}%", Modifier.weight(1f))
            StatTile("Passed", "$passCount/${scored.size}", Modifier.weight(1f))
        }
        if (scored.isNotEmpty()) {
            SectionCard("Recent Accuracy Trend") {
                Row(modifier = Modifier.fillMaxWidth().height(72.dp), horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.Bottom) {
                    scored.take(7).reversed().forEach { item ->
                        val frac = (item.accuracyPercentage.toFloat() / 100f).coerceIn(0.1f, 1f)
                        val barColor = if (item.errorPercentage <= item.preset.allowedErrorUrPercent) Color(0xFF10B981) else Color(0xFFF59E0B)
                        Column(modifier = Modifier.weight(1f), horizontalAlignment = Alignment.CenterHorizontally) {
                            Box(modifier = Modifier.fillMaxWidth().height((48f * frac).dp).background(barColor, RoundedCornerShape(topStart = 4.dp, topEnd = 4.dp)))
                            Text("${"%.0f".format(item.accuracyPercentage)}%", fontSize = 9.sp, color = Color(0xFF475569))
                        }
                    }
                }
            }
        }
        LazyColumn(verticalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.weight(1f)) {
            items(filtered, key = { it.id }) { item ->
                val d = SimpleDateFormat("dd MMM, HH:mm", Locale.getDefault()).format(Date(item.timestampMillis))
                Card(modifier = Modifier.fillMaxWidth().clickable { vm.openHistoryResult(item) }, colors = CardDefaults.cardColors(containerColor = Color.White)) {
                    Row(modifier = Modifier.padding(12.dp), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
                        Column(modifier = Modifier.weight(1f)) {
                            Text("${item.sourceMode.label} • ${item.preset.title}", fontWeight = FontWeight.Bold, fontSize = 14.sp)
                            val sub = if (item.hasTranscript) "$d • Acc: ${"%.1f".format(item.accuracyPercentage)}% • Net: ${"%.1f".format(item.netWpm)} WPM"
                            else "$d • Audio-Only • Gross: ${"%.1f".format(item.grossWpm)} WPM"
                            Text(sub, fontSize = 12.sp, color = Color(0xFF475569))
                        }
                        IconButton(onClick = { vm.deleteHistoryItem(item.id) }) { Icon(Icons.Default.Delete, "Delete", tint = Color(0xFF94A3B8)) }
                    }
                }
            }
        }
    }
}

@Composable
internal fun StatTile(label: String, value: String, modifier: Modifier = Modifier) {
    Card(modifier = modifier, colors = CardDefaults.cardColors(containerColor = Color.White)) {
        Column(modifier = Modifier.padding(10.dp), horizontalAlignment = Alignment.CenterHorizontally) {
            Text(value, fontWeight = FontWeight.Bold, fontSize = 16.sp, color = Color(0xFF0F172A))
            Text(label, fontSize = 10.sp, color = Color(0xFF64748B))
        }
    }
}

@Composable
internal fun SectionCard(title: String, content: @Composable ColumnScope.() -> Unit) {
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
                val audioPicker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { vm.onAudioFileImported(it) }
                val camPerm = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { ok ->
                    if (ok) camera.launch(vm.createCameraCaptureUri())
                }
                val micPerm = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { ok ->
                    if (ok) vm.startVoiceRecording()
                }
                StenoAppRoot(
                    state = state, vm = vm,
                    onPickGallery = { gallery.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly)) },
                    onCaptureCamera = {
                        if (ContextCompat.checkSelfPermission(this, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
                            camera.launch(vm.createCameraCaptureUri())
                        } else camPerm.launch(Manifest.permission.CAMERA)
                    },
                    onStartRecordingWithPerm = {
                        if (ContextCompat.checkSelfPermission(this, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) {
                            vm.startVoiceRecording()
                        } else micPerm.launch(Manifest.permission.RECORD_AUDIO)
                    },
                    onImportAudio = { audioPicker.launch(arrayOf("audio/*")) }
                )
            }
        }
    }
}
F
echo "U7 DONE!"
