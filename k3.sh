#!/usr/bin/env bash
set -e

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
echo "K3 DONE!"
