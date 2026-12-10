#!/usr/bin/env bash
set -e

cat << 'F' > app/src/main/java/com/sscsteno/simulator/ui/DashboardAndMain.kt
package com.sscsteno.simulator.ui

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material3.*
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import java.text.SimpleDateFormat
import java.util.*

@Composable
internal fun DashboardScreen(state: StenoUiState, vm: StenoViewModel) {
    val h = state.history
    val scored = h.filter { it.hasTranscript }
    val avgAcc = if (scored.isNotEmpty()) scored.map { it.accuracyPercentage }.average() else 0.0
    val avgNet = if (scored.isNotEmpty()) scored.map { it.netWpm }.average() else 0.0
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
        Column(modifier = Modifier.padding(12.dp), horizontalAlignment = Alignment.CenterHorizontally) {
            Text(value, fontWeight = FontWeight.Bold, fontSize = 18.sp, color = Color(0xFF0F172A))
            Text(label, fontSize = 11.sp, color = Color(0xFF64748B))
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
echo "K8 DONE!"
