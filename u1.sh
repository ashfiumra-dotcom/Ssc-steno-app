#!/usr/bin/env bash
set -e

cat << 'F' > app/src/main/java/com/sscsteno/simulator/model/Models.kt
package com.sscsteno.simulator.model

enum class AppTab { HOME, OCR_PREVIEW, PRACTICE, RESULT, EXERCISES, DASHBOARD }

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
    IMAGE_OCR("Image OCR"),
    SAVED_EXERCISE("Saved Exercise"),
    VOICE_RECORDING("My Voice / Audio"),
    YOUTUBE_LINK("YouTube Link"),
    CUSTOM_TEXT("Custom Passage"),
    SAMPLE_PASSAGE("SSC Sample")
}

enum class HistoryFilter(val label: String) {
    ALL("All"), GRADE_C("Grade C"), GRADE_D("Grade D"), YOUTUBE("YouTube"), SAVED_EX("Exercises")
}

enum class DictationStatus { IDLE, SPEAKING, PAUSED, COMPLETED }

data class OcrPageResult(
    val id: String, val uriString: String, val extractedText: String,
    val paragraphCount: Int, val wordCount: Int
)

data class SavedExercise(
    val id: Long = 0L, val title: String, val category: String,
    val language: DictationLanguage, val passageText: String,
    val wordCount: Int, val updatedAtMillis: Long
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

cat << 'F' > app/src/main/java/com/sscsteno/simulator/data/LocalDatabase.kt
package com.sscsteno.simulator.data

import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import com.sscsteno.simulator.eval.EvaluationEngine
import com.sscsteno.simulator.model.*

class LocalDatabase(context: Context) : SQLiteOpenHelper(context, "ssc_steno.db", null, 2) {
    private val prefs = context.getSharedPreferences("steno_drafts", Context.MODE_PRIVATE)

    override fun onCreate(db: SQLiteDatabase) {
        db.execSQL("""CREATE TABLE IF NOT EXISTS test_history (
            id INTEGER PRIMARY KEY AUTOINCREMENT, timestamp_millis INTEGER NOT NULL,
            preset TEXT NOT NULL, language TEXT NOT NULL, source_mode TEXT NOT NULL,
            selected_wpm INTEGER NOT NULL, dictation_sec INTEGER NOT NULL, typing_sec INTEGER NOT NULL,
            total_dictated INTEGER NOT NULL, total_typed INTEGER NOT NULL,
            correct_words INTEGER NOT NULL, wrong_words INTEGER NOT NULL,
            missing_words INTEGER NOT NULL, extra_words INTEGER NOT NULL,
            error_pct REAL NOT NULL, accuracy_pct REAL NOT NULL, gross_wpm REAL NOT NULL, net_wpm REAL NOT NULL,
            original_text TEXT NOT NULL, typed_text TEXT NOT NULL)""")
        createExercisesTable(db)
    }

    override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) {
        if (oldVersion < 2) createExercisesTable(db)
    }

    private fun createExercisesTable(db: SQLiteDatabase) {
        db.execSQL("""CREATE TABLE IF NOT EXISTS saved_exercises (
            id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT NOT NULL, category TEXT NOT NULL,
            language TEXT NOT NULL, passage_text TEXT NOT NULL, word_count INTEGER NOT NULL,
            updated_at INTEGER NOT NULL)""")
    }

    fun saveDraft(typedText: String, originalText: String) {
        prefs.edit().putString("draft_typed", typedText).putString("draft_original", originalText).apply()
    }
    fun clearDraft() { prefs.edit().remove("draft_typed").remove("draft_original").apply() }

    fun saveExercise(ex: SavedExercise): Long {
        val cv = ContentValues().apply {
            put("title", ex.title); put("category", ex.category)
            put("language", ex.language.name); put("passage_text", ex.passageText)
            put("word_count", ex.wordCount); put("updated_at", ex.updatedAtMillis)
        }
        return if (ex.id > 0L) {
            writableDatabase.update("saved_exercises", cv, "id = ?", arrayOf(ex.id.toString()))
            ex.id
        } else writableDatabase.insert("saved_exercises", null, cv)
    }

    fun getAllExercises(): List<SavedExercise> {
        val list = mutableListOf<SavedExercise>()
        readableDatabase.rawQuery("SELECT * FROM saved_exercises ORDER BY updated_at DESC", null).use { c ->
            while (c.moveToNext()) {
                val lang = runCatching { DictationLanguage.valueOf(c.getString(c.getColumnIndexOrThrow("language"))) }.getOrDefault(DictationLanguage.ENGLISH)
                list.add(SavedExercise(
                    id = c.getLong(c.getColumnIndexOrThrow("id")),
                    title = c.getString(c.getColumnIndexOrThrow("title")),
                    category = c.getString(c.getColumnIndexOrThrow("category")),
                    language = lang,
                    passageText = c.getString(c.getColumnIndexOrThrow("passage_text")),
                    wordCount = c.getInt(c.getColumnIndexOrThrow("word_count")),
                    updatedAtMillis = c.getLong(c.getColumnIndexOrThrow("updated_at"))
                ))
            }
        }
        return list
    }

    fun deleteExercise(id: Long) { writableDatabase.delete("saved_exercises", "id = ?", arrayOf(id.toString())) }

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
echo "U1 DONE!"
