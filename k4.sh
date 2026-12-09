#!/usr/bin/env bash
set -e

cat << 'F' > app/src/main/java/com/sscsteno/simulator/pdf/PdfExporter.kt
package com.sscsteno.simulator.pdf

import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.graphics.*
import android.graphics.pdf.PdfDocument
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.text.*
import android.text.style.*
import androidx.core.content.FileProvider
import com.sscsteno.simulator.model.DiffStatus
import com.sscsteno.simulator.model.EvaluationResult
import java.io.*
import java.text.SimpleDateFormat
import java.util.*

class PdfExporter(private val context: Context) {
    private val pageW = 595; private val pageH = 842; private val margin = 36f
    private val contentW = (pageW - margin * 2).toInt()

    fun exportDetailedReport(result: EvaluationResult): Uri {
        val doc = PdfDocument()
        try {
            var pageNum = 1
            var page = doc.startPage(PdfDocument.PageInfo.Builder(pageW, pageH, pageNum).create())
            val canvas = page.canvas; var y = margin
            val titleP = TextPaint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.parseColor("#0F172A"); textSize = 18f; typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD) }
            val subP = TextPaint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.parseColor("#475569"); textSize = 10f }
            val secP = TextPaint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.parseColor("#1E293B"); textSize = 13f; typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD) }
            val bodyP = TextPaint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.parseColor("#1E293B"); textSize = 10.5f }
            val dateStr = SimpleDateFormat("dd MMM yyyy, hh:mm a", Locale.getDefault()).format(Date(result.timestampMillis))
            canvas.drawText("SSC Stenographer Skill Test - Evaluation Report", margin, y + 18f, titleP); y += 28f
            canvas.drawText("Date: $dateStr  |  ${result.sourceMode.label}  |  ${result.language.label}", margin, y + 10f, subP); y += 24f
            canvas.drawText("Performance Summary", margin, y + 13f, secP); y += 20f

            val summaryPairs = if (!result.hasTranscript) listOf(
                "Mode: Audio-Only Practice" to "Typing Duration: ${fmt(result.typingDurationSec)}",
                "Total Words Typed: ${result.totalWordsTyped}" to "Gross WPM: ${"%.1f".format(result.grossWpm)} WPM"
            ) else listOf(
                "Selected Speed: ${result.selectedWpm} WPM" to "Dictation Duration: ${fmt(result.dictationDurationSec)}",
                "Typing Duration: ${fmt(result.typingDurationSec)}" to "Total Words Dictated: ${result.totalWordsDictated}",
                "Total Words Typed: ${result.totalWordsTyped}" to "Correct Words: ${result.correctWords}",
                "Wrong Words: ${result.wrongWords}" to "Missing Words: ${result.missingWords}",
                "Extra Words: ${result.extraWords}" to "Error %: ${"%.2f".format(result.errorPercentage)}%",
                "Accuracy %: ${"%.2f".format(result.accuracyPercentage)}%" to "Gross: ${"%.1f".format(result.grossWpm)} | Net: ${"%.1f".format(result.netWpm)} WPM"
            )
            summaryPairs.forEach { (l, r) ->
                canvas.drawText(l, margin, y + 11f, bodyP); canvas.drawText(r, margin + contentW / 2f, y + 11f, bodyP); y += 16f
            }
            y += 14f
            val bodySb = SpannableStringBuilder()
            if (!result.hasTranscript) {
                canvas.drawText("Typed Transcription", margin, y + 13f, secP); y += 20f
                bodySb.append(result.typedText.ifBlank { "(No text typed)" })
            } else {
                canvas.drawText("Highlighted Mistake Analysis", margin, y + 13f, secP); y += 18f
                canvas.drawText("Red = Wrong [typed != expected] | Amber = Missing | Purple = Extra", margin, y + 10f, subP); y += 18f
                result.diffTokens.forEach { t ->
                    val s = bodySb.length
                    when (t.status) {
                        DiffStatus.CORRECT -> bodySb.append(t.actual ?: t.expected ?: "")
                        DiffStatus.WRONG -> {
                            val txt = "[${t.actual} ≠ ${t.expected}]"; bodySb.append(txt)
                            bodySb.setSpan(ForegroundColorSpan(Color.parseColor("#B91C1C")), s, s + txt.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                            bodySb.setSpan(BackgroundColorSpan(Color.parseColor("#FEE2E2")), s, s + txt.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                        }
                        DiffStatus.MISSING -> {
                            val txt = "[missing: ${t.expected}]"; bodySb.append(txt)
                            bodySb.setSpan(ForegroundColorSpan(Color.parseColor("#B45309")), s, s + txt.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                            bodySb.setSpan(UnderlineSpan(), s, s + txt.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                        }
                        DiffStatus.EXTRA -> {
                            val txt = t.actual ?: ""; bodySb.append(txt)
                            bodySb.setSpan(ForegroundColorSpan(Color.parseColor("#7E22CE")), s, s + txt.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                            bodySb.setSpan(StrikethroughSpan(), s, s + txt.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                        }
                    }
                    bodySb.append(" ")
                }
            }
            val layout = StaticLayout.Builder.obtain(bodySb, 0, bodySb.length, bodyP, contentW).setLineSpacing(4f, 1.15f).build()
            drawPaginated(layout, page, y) {
                doc.finishPage(page); pageNum++
                page = doc.startPage(PdfDocument.PageInfo.Builder(pageW, pageH, pageNum).create()); page.canvas
            }
            doc.finishPage(page)
            return savePdf("SSC_Steno_Report_${result.timestampMillis}.pdf") { doc.writeTo(it) }
        } finally { doc.close() }
    }

    fun exportTypedPassagePdf(result: EvaluationResult): Uri {
        val doc = PdfDocument()
        try {
            var pageNum = 1
            var page = doc.startPage(PdfDocument.PageInfo.Builder(pageW, pageH, pageNum).create())
            val titleP = TextPaint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.parseColor("#0F172A"); textSize = 16f; typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD) }
            val bodyP = TextPaint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.parseColor("#1E293B"); textSize = 11f }
            page.canvas.drawText("Typed Transcription Passage (${result.selectedWpm} WPM)", margin, margin + 16f, titleP)
            val txt = result.typedText.ifBlank { "(No text typed)" }
            val layout = StaticLayout.Builder.obtain(txt, 0, txt.length, bodyP, contentW).setLineSpacing(4f, 1.2f).build()
            drawPaginated(layout, page, margin + 30f) {
                doc.finishPage(page); pageNum++
                page = doc.startPage(PdfDocument.PageInfo.Builder(pageW, pageH, pageNum).create()); page.canvas
            }
            doc.finishPage(page)
            return savePdf("SSC_Steno_Typed_${result.timestampMillis}.pdf") { doc.writeTo(it) }
        } finally { doc.close() }
    }

    private fun drawPaginated(layout: StaticLayout, initPage: PdfDocument.Page, startY: Float, onNew: () -> Canvas) {
        var canvas = initPage.canvas; var y = startY
        for (line in 0 until layout.lineCount) {
            val top = layout.getLineTop(line); val bot = layout.getLineBottom(line); val h = (bot - top).toFloat()
            if (y + h > pageH - margin) { canvas = onNew(); y = margin }
            canvas.save(); canvas.translate(margin, y - top); canvas.clipRect(0f, top.toFloat(), contentW.toFloat(), bot.toFloat())
            layout.draw(canvas); canvas.restore(); y += h
        }
    }

    private fun savePdf(name: String, writer: (OutputStream) -> Unit): Uri {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val cv = ContentValues().apply {
                put(MediaStore.Downloads.DISPLAY_NAME, name); put(MediaStore.Downloads.MIME_TYPE, "application/pdf")
                put(MediaStore.Downloads.RELATIVE_PATH, "${Environment.DIRECTORY_DOWNLOADS}/SSCSteno")
            }
            val uri = context.contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, cv)!!
            context.contentResolver.openOutputStream(uri)!!.use(writer); uri
        } else {
            val dir = File(context.getExternalFilesDir(Environment.DIRECTORY_DOCUMENTS), "SSCSteno").apply { mkdirs() }
            val f = File(dir, name); FileOutputStream(f).use(writer)
            FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", f)
        }
    }

    fun openPdfUri(uri: Uri) {
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, "application/pdf")
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        context.startActivity(Intent.createChooser(intent, "Open PDF").apply { addFlags(Intent.FLAG_ACTIVITY_NEW_TASK) })
    }

    private fun fmt(sec: Int) = "%02d:%02d".format(sec / 60, sec % 60)
}
F
echo "K4 DONE!"
