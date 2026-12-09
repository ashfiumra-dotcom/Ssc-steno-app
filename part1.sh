#!/usr/bin/env bash
set -e
mkdir -p app/src/main/res/{drawable,mipmap-anydpi-v26,values,xml}
mkdir -p app/src/main/java/com/sscsteno/simulator/{audio,data,eval,model,ocr,pdf,tts,ui,youtube}

cat << 'F' > settings.gradle.kts
pluginManagement {
    repositories { google(); mavenCentral(); gradlePluginPortal() }
}
dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories { google(); mavenCentral() }
}
rootProject.name = "SSCStenoSimulator"
include(":app")
F

cat << 'F' > build.gradle.kts
plugins {
    id("com.android.application") version "8.7.3" apply false
    id("org.jetbrains.kotlin.android") version "2.0.21" apply false
    id("org.jetbrains.kotlin.plugin.compose") version "2.0.21" apply false
}
F

cat << 'F' > gradle.properties
org.gradle.jvmargs=-Xmx2048m -Dfile.encoding=UTF-8
android.useAndroidX=true
kotlin.code.style=official
android.nonTransitiveRClass=true
F

touch app/proguard-rules.pro

cat << 'F' > app/build.gradle.kts
plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.compose")
}
android {
    namespace = "com.sscsteno.simulator"
    compileSdk = 35
    defaultConfig {
        applicationId = "com.sscsteno.simulator"
        minSdk = 24
        targetSdk = 35
        versionCode = 2
        versionName = "2.1.0"
    }
    buildTypes {
        release {
            isMinifyEnabled = false
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
        }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }
    buildFeatures { compose = true }
}
dependencies {
    val composeBom = platform("androidx.compose:compose-bom:2025.01.00")
    implementation(composeBom)
    implementation("androidx.core:core-ktx:1.15.0")
    implementation("androidx.core:core-splashscreen:1.2.0")
    implementation("androidx.activity:activity-compose:1.10.0")
    implementation("androidx.lifecycle:lifecycle-runtime-ktx:2.8.7")
    implementation("androidx.lifecycle:lifecycle-viewmodel-compose:2.8.7")
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.ui:ui-graphics")
    implementation("androidx.compose.ui:ui-tooling-preview")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-extended")
    implementation("com.google.mlkit:text-recognition:16.0.1")
    implementation("com.google.mlkit:text-recognition-devanagari:16.0.1")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-play-services:1.9.0")
}
F

cat << 'F' > app/src/main/AndroidManifest.xml
<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android">
    <uses-feature android:name="android.hardware.camera" android:required="false" />
    <uses-permission android:name="android.permission.CAMERA" />
    <uses-permission android:name="android.permission.RECORD_AUDIO" />
    <uses-permission android:name="android.permission.INTERNET" />
    <queries>
        <intent><action android:name="android.intent.action.TTS_SERVICE" /></intent>
    </queries>
    <application
        android:allowBackup="true"
        android:icon="@mipmap/ic_launcher"
        android:label="@string/app_name"
        android:roundIcon="@mipmap/ic_launcher"
        android:supportsRtl="true"
        android:theme="@style/Theme.SSCSteno.Splash">
        <activity
            android:name=".MainActivity"
            android:exported="true"
            android:windowSoftInputMode="adjustResize">
            <intent-filter>
                <action android:name="android.intent.action.MAIN" />
                <category android:name="android.intent.category.LAUNCHER" />
            </intent-filter>
        </activity>
        <provider
            android:name="androidx.core.content.FileProvider"
            android:authorities="${applicationId}.fileprovider"
            android:exported="false"
            android:grantUriPermissions="true">
            <meta-data android:name="android.support.FILE_PROVIDER_PATHS" android:resource="@xml/file_paths" />
        </provider>
    </application>
</manifest>
F

cat << 'F' > app/src/main/res/xml/file_paths.xml
<?xml version="1.0" encoding="utf-8"?>
<paths>
    <cache-path name="camera_captures" path="captures/" />
    <files-path name="pdf_exports" path="exports/" />
    <external-files-path name="ext_exports" path="Documents/" />
</paths>
F

cat << 'F' > app/src/main/res/values/strings.xml
<?xml version="1.0" encoding="utf-8"?>
<resources><string name="app_name">SSC Steno Simulator</string></resources>
F

cat << 'F' > app/src/main/res/values/themes.xml
<?xml version="1.0" encoding="utf-8"?>
<resources>
    <style name="Theme.SSCSteno" parent="android:Theme.Material.Light.NoActionBar" />
    <style name="Theme.SSCSteno.Splash" parent="Theme.SplashScreen">
        <item name="windowSplashScreenBackground">#0F172A</item>
        <item name="windowSplashScreenAnimatedIcon">@drawable/ic_launcher_foreground</item>
        <item name="postSplashScreenTheme">@style/Theme.SSCSteno</item>
    </style>
</resources>
F

cat << 'F' > app/src/main/res/drawable/ic_launcher_foreground.xml
<vector xmlns:android="http://schemas.android.com/apk/res/android" android:width="108dp" android:height="108dp" android:viewportWidth="108" android:viewportHeight="108">
    <path android:fillColor="#0F172A" android:pathData="M0,0h108v108h-108z" />
    <path android:fillColor="#38BDF8" android:pathData="M34,30h40c3.3,0 6,2.7 6,6v36c0,3.3 -2.7,6 -6,6H34c-3.3,0 -6,-2.7 -6,-6V36C28,32.7 30.7,30 34,30z" />
    <path android:fillColor="#0F172A" android:pathData="M38,44h32v5H38zM38,53h24v5H38zM38,62h28v5H38z" />
    <path android:fillColor="#F59E0B" android:pathData="M71,59a7,7 0 1,0 0.01,0z" />
</vector>
F

cat << 'F' > app/src/main/res/mipmap-anydpi-v26/ic_launcher.xml
<?xml version="1.0" encoding="utf-8"?>
<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">
    <background android:drawable="@drawable/ic_launcher_foreground" />
    <foreground android:drawable="@drawable/ic_launcher_foreground" />
</adaptive-icon>
F

cat << 'F' > app/src/main/java/com/sscsteno/simulator/model/Models.kt
package com.sscsteno.simulator.model

enum class AppTab { HOME, OCR_PREVIEW, PRACTICE, RESULT, DASHBOARD }

enum class DictationLanguage(val label: String, val localeTag: String) {
    ENGLISH("English (Indian)", "en-IN"),
    HINDI("Hindi (हिन्दी)", "hi-IN")
}

enum class ExamPreset(
    val title: String, val defaultWpm: Int, val dictationMinutes: Int,
    val transcriptionMinutesEn: Int, val transcriptionMinutesHi: Int,
    val allowedErrorUrPercent: Double, val allowedErrorReservedPercent: Double
) {
    CUSTOM("Custom Practice", 80, 10, 0, 0, 7.0, 10.0),
    GRADE_D("SSC Grade D (80 WPM)", 80, 10, 50, 65, 7.0, 10.0),
    GRADE_C("SSC Grade C (100 WPM)", 100, 10, 40, 55, 5.0, 7.0)
}

enum class TimerMode(val label: String) { STOPWATCH("Stopwatch"), COUNTDOWN("Countdown") }

enum class SourceMode(val label: String) {
    IMAGE_OCR("Image to Dictation (OCR)"),
    VOICE_RECORDING("Record / Audio"),
    YOUTUBE_LINK("YouTube Link"),
    CUSTOM_TEXT("Custom Passage"),
    SAMPLE_PASSAGE("SSC Sample Passage")
}

enum class DictationStatus { IDLE, SPEAKING, PAUSED, COMPLETED }

data class OcrPageResult(
    val id: String, val uriString: String, val extractedText: String,
    val paragraphCount: Int, val wordCount: Int
)

data class RecordedAudioItem(
    val id: String, val displayName: String, val filePath: String, val durationSec: Int
)

data class AudioPlaybackState(
    val isPlaying: Boolean = false, val positionMs: Long = 0L,
    val durationMs: Long = 0L, val speed: Float = 1.0f
)

data class VoiceOption(
    val name: String, val displayName: String, val isNetworkRequired: Boolean, val localeTag: String
)

data class SpokenChunk(
    val text: String, val wordCount: Int, val sentenceIndex: Int, val paragraphIndex: Int,
    val isSentenceEnd: Boolean, val isParagraphEnd: Boolean
)

data class DictationProgress(
    val status: DictationStatus = DictationStatus.IDLE,
    val currentChunkIndex: Int = 0, val totalChunks: Int = 0,
    val currentSentenceIndex: Int = 0, val totalSentences: Int = 0,
    val currentParagraphIndex: Int = 0, val totalParagraphs: Int = 0,
    val spokenWordsSoFar: Int = 0, val totalWords: Int = 0,
    val elapsedDictationMs: Long = 0L, val measuredEffectiveWpm: Double = 0.0
)

enum class DiffStatus { CORRECT, WRONG, MISSING, EXTRA }
data class DiffToken(val expected: String?, val actual: String?, val status: DiffStatus)

data class EvaluationResult(
    val id: Long = 0L, val timestampMillis: Long, val preset: ExamPreset,
    val language: DictationLanguage, val sourceMode: SourceMode, val selectedWpm: Int,
    val dictationDurationSec: Int, val typingDurationSec: Int,
    val totalWordsDictated: Int, val totalWordsTyped: Int,
    val correctWords: Int, val wrongWords: Int, val missingWords: Int, val extraWords: Int,
    val errorPercentage: Double, val accuracyPercentage: Double,
    val grossWpm: Double, val netWpm: Double,
    val originalText: String, val typedText: String, val diffTokens: List<DiffToken>,
    val hasTranscript: Boolean = originalText.isNotBlank()
)
F

cat << 'F' > app/src/main/java/com/sscsteno/simulator/ocr/OcrExtractor.kt
package com.sscsteno.simulator.ocr

import android.content.Context
import android.net.Uri
import com.google.mlkit.vision.common.InputImage
import com.google.mlkit.vision.text.Text
import com.google.mlkit.vision.text.TextRecognition
import com.google.mlkit.vision.text.devanagari.DevanagariTextRecognizerOptions
import com.google.mlkit.vision.text.latin.TextRecognizerOptions
import com.sscsteno.simulator.model.DictationLanguage
import com.sscsteno.simulator.model.OcrPageResult
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.tasks.await
import kotlinx.coroutines.withContext
import java.util.UUID

class OcrExtractor(private val context: Context) {
    private val latinRecognizer by lazy { TextRecognition.getClient(TextRecognizerOptions.DEFAULT_OPTIONS) }
    private val devanagariRecognizer by lazy { TextRecognition.getClient(DevanagariTextRecognizerOptions.Builder().build()) }

    suspend fun extractFromUris(uris: List<Uri>, language: DictationLanguage): List<OcrPageResult> =
        withContext(Dispatchers.IO) { uris.map { extractSingleUri(it, language) } }

    private suspend fun extractSingleUri(uri: Uri, language: DictationLanguage): OcrPageResult {
        val image = InputImage.fromFilePath(context, uri)
        val recognizer = if (language == DictationLanguage.ENGLISH) latinRecognizer else devanagariRecognizer
        val visionText: Text = recognizer.process(image).await()
        val orderedParagraphs = orderBlocksIntoParagraphs(visionText)
        val mergedText = orderedParagraphs.joinToString("\n\n").trim()
        val words = mergedText.split(Regex("\\s+")).count { it.isNotBlank() }
        return OcrPageResult(UUID.randomUUID().toString(), uri.toString(), mergedText, orderedParagraphs.size, words)
    }

    private fun orderBlocksIntoParagraphs(visionText: Text): List<String> {
        if (visionText.textBlocks.isEmpty()) return emptyList()
        val sortedBlocks = visionText.textBlocks.sortedWith { a, b ->
            val boxA = a.boundingBox
            val boxB = b.boundingBox
            if (boxA == null || boxB == null) 0 else {
                val verticalDiff = boxA.top - boxB.top
                val lineHeight = minOf(boxA.height(), boxB.height()).coerceAtLeast(12)
                if (kotlin.math.abs(verticalDiff) > lineHeight / 2) verticalDiff else boxA.left - boxB.left
            }
        }
        return sortedBlocks.mapNotNull { block ->
            block.lines.sortedBy { it.boundingBox?.top ?: 0 }
                .joinToString(" ") { it.text.trim() }
                .replace(Regex("\\s+"), " ").trim().ifBlank { null }
        }
    }

    fun close() { latinRecognizer.close(); devanagariRecognizer.close() }
}
F

cat << 'F' > app/src/main/java/com/sscsteno/simulator/eval/EvaluationEngine.kt
package com.sscsteno.simulator.eval

import com.sscsteno.simulator.model.*

object EvaluationEngine {
    fun countWords(text: String): Int = text.trim().split(Regex("\\s+")).count { it.isNotBlank() }

    fun evaluate(
        originalText: String, typedText: String, preset: ExamPreset,
        language: DictationLanguage, sourceMode: SourceMode, selectedWpm: Int,
        dictationDurationSec: Int, typingDurationSec: Int
    ): EvaluationResult {
        val hypTokens = tokenize(typedText)
        val mins = typingDurationSec.coerceAtLeast(1) / 60.0
        if (originalText.isBlank()) {
            return EvaluationResult(
                timestampMillis = System.currentTimeMillis(), preset = preset, language = language,
                sourceMode = sourceMode, selectedWpm = selectedWpm,
                dictationDurationSec = dictationDurationSec, typingDurationSec = typingDurationSec,
                totalWordsDictated = 0, totalWordsTyped = hypTokens.size,
                correctWords = 0, wrongWords = 0, missingWords = 0, extraWords = 0,
                errorPercentage = 0.0, accuracyPercentage = 0.0,
                grossWpm = hypTokens.size / mins, netWpm = 0.0,
                originalText = "", typedText = typedText, diffTokens = emptyList(), hasTranscript = false
            )
        }

        val refTokens = tokenize(originalText)
        val n = refTokens.size; val m = hypTokens.size
        val cols = m + 1
        val dp = IntArray((n + 1) * cols)
        for (i in 0..n) dp[i * cols] = i
        for (j in 0..m) dp[j] = j
        for (i in 1..n) {
            val r = normalizeForMatch(refTokens[i - 1])
            for (j in 1..m) {
                val h = normalizeForMatch(hypTokens[j - 1])
                val cost = if (r == h) 0 else 1
                dp[i * cols + j] = minOf(dp[(i - 1) * cols + j] + 1, dp[i * cols + (j - 1)] + 1, dp[(i - 1) * cols + (j - 1)] + cost)
            }
        }
        val aligned = mutableListOf<DiffToken>()
        var i = n; var j = m; var correct = 0; var wrong = 0; var missing = 0; var extra = 0
        while (i > 0 || j > 0) {
            val cur = dp[i * cols + j]
            if (i > 0 && j > 0) {
                val ro = refTokens[i - 1]; val ho = hypTokens[j - 1]
                val eq = normalizeForMatch(ro) == normalizeForMatch(ho)
                if (cur == dp[(i - 1) * cols + (j - 1)] + if (eq) 0 else 1) {
                    if (eq) { correct++; aligned.add(DiffToken(ro, ho, DiffStatus.CORRECT)) }
                    else { wrong++; aligned.add(DiffToken(ro, ho, DiffStatus.WRONG)) }
                    i--; j--; continue
                }
            }
            if (i > 0 && cur == dp[(i - 1) * cols + j] + 1) {
                missing++; aligned.add(DiffToken(refTokens[i - 1], null, DiffStatus.MISSING)); i--
            } else {
                extra++; aligned.add(DiffToken(null, hypTokens[j - 1], DiffStatus.EXTRA)); j--
            }
        }
        aligned.reverse()
        val totalDictated = refTokens.size; val totalTyped = hypTokens.size
        val totalErrors = wrong + missing + extra
        val errorPct = if (totalDictated > 0) (totalErrors.toDouble() / totalDictated) * 100.0 else 0.0
        val accuracyPct = if (totalDictated > 0) (correct.toDouble() / totalDictated) * 100.0 else 0.0
        return EvaluationResult(
            timestampMillis = System.currentTimeMillis(), preset = preset, language = language,
            sourceMode = sourceMode, selectedWpm = selectedWpm,
            dictationDurationSec = dictationDurationSec, typingDurationSec = typingDurationSec,
            totalWordsDictated = totalDictated, totalWordsTyped = totalTyped,
            correctWords = correct, wrongWords = wrong, missingWords = missing, extraWords = extra,
            errorPercentage = errorPct, accuracyPercentage = accuracyPct,
            grossWpm = totalTyped / mins, netWpm = (totalTyped - totalErrors).coerceAtLeast(0) / mins,
            originalText = originalText, typedText = typedText, diffTokens = aligned, hasTranscript = true
        )
    }

    private fun tokenize(text: String) = text.trim().split(Regex("\\s+")).filter { it.isNotBlank() }
    private fun normalizeForMatch(token: String): String {
        val stripped = token.trim { it in charArrayOf('.', ',', '!', '?', ';', ':', '"', '\'', '(', ')', '[', ']', '।', '—', '-') }
        return stripped.lowercase().ifEmpty { token.lowercase() }
    }
}
F

cat << 'F' > app/src/main/java/com/sscsteno/simulator/data/LocalDatabase.kt
package com.sscsteno.simulator.data

import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import com.sscsteno.simulator.eval.EvaluationEngine
import com.sscsteno.simulator.model.*

class LocalDatabase(context: Context) : SQLiteOpenHelper(context, "ssc_steno.db", null, 1) {
    private val prefs = context.getSharedPreferences("steno_drafts", Context.MODE_PRIVATE)
    override fun onCreate(db: SQLiteDatabase) {
        db.execSQL("""CREATE TABLE test_history (
            id INTEGER PRIMARY KEY AUTOINCREMENT, timestamp_millis INTEGER NOT NULL,
            preset TEXT NOT NULL, language TEXT NOT NULL, source_mode TEXT NOT NULL,
            selected_wpm INTEGER NOT NULL, dictation_sec INTEGER NOT NULL, typing_sec INTEGER NOT NULL,
            total_dictated INTEGER NOT NULL, total_typed INTEGER NOT NULL,
            correct_words INTEGER NOT NULL, wrong_words INTEGER NOT NULL,
            missing_words INTEGER NOT NULL, extra_words INTEGER NOT NULL,
            error_pct REAL NOT NULL, accuracy_pct REAL NOT NULL, gross_wpm REAL NOT NULL, net_wpm REAL NOT NULL,
            original_text TEXT NOT NULL, typed_text TEXT NOT NULL)""")
    }
    override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) = Unit
    fun saveDraft(typedText: String, originalText: String) {
        prefs.edit().putString("draft_typed", typedText).putString("draft_original", originalText).apply()
    }
    fun clearDraft() { prefs.edit().remove("draft_typed").remove("draft_original").apply() }
    fun insertResult(r: EvaluationResult): Long {
        val cv = ContentValues().apply {
            put("timestamp_millis", r.timestampMillis); put("preset", r.preset.name)
            put("language", r.language.name); put("source_mode", r.sourceMode.name)
            put("selected_wpm", r.selectedWpm); put("dictation_sec", r.dictationDurationSec)
            put("typing_sec", r.typingDurationSec); put("total_dictated", r.totalWordsDictated)
            put("total_typed", r.totalWordsTyped); put("correct_words", r.correctWords)
            put("wrong_words", r.wrongWords); put("missing_words", r.missingWords)
            put("extra_words", r.extraWords); put("error_pct", r.errorPercentage)
            put("accuracy_pct", r.accuracyPercentage); put("gross_wpm", r.grossWpm)
            put("net_wpm", r.netWpm); put("original_text", r.originalText); put("typed_text", r.typedText)
        }
        return writableDatabase.insert("test_history", null, cv)
    }
    fun getAllHistory(): List<EvaluationResult> {
        val list = mutableListOf<EvaluationResult>()
        readableDatabase.rawQuery("SELECT * FROM test_history ORDER BY timestamp_millis DESC", null).use { c ->
            while (c.moveToNext()) {
                val orig = c.getString(c.getColumnIndexOrThrow("original_text"))
                val typed = c.getString(c.getColumnIndexOrThrow("typed_text"))
                val preset = runCatching { ExamPreset.valueOf(c.getString(c.getColumnIndexOrThrow("preset"))) }.getOrDefault(ExamPreset.CUSTOM)
                val lang = runCatching { DictationLanguage.valueOf(c.getString(c.getColumnIndexOrThrow("language"))) }.getOrDefault(DictationLanguage.ENGLISH)
                val src = runCatching { SourceMode.valueOf(c.getString(c.getColumnIndexOrThrow("source_mode"))) }.getOrDefault(SourceMode.CUSTOM_TEXT)
                val ev = EvaluationEngine.evaluate(
                    orig, typed, preset, lang, src,
                    c.getInt(c.getColumnIndexOrThrow("selected_wpm")),
                    c.getInt(c.getColumnIndexOrThrow("dictation_sec")),
                    c.getInt(c.getColumnIndexOrThrow("typing_sec"))
                )
                list.add(ev.copy(id = c.getLong(c.getColumnIndexOrThrow("id")), timestampMillis = c.getLong(c.getColumnIndexOrThrow("timestamp_millis"))))
            }
        }
        return list
    }
    fun deleteHistoryItem(id: Long) { writableDatabase.delete("test_history", "id = ?", arrayOf(id.toString())) }
}
F
echo "PART 1 UPDATED!"
