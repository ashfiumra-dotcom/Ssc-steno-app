#!/usr/bin/env bash
set -e

cat << 'F' > app/src/main/java/com/sscsteno/simulator/youtube/YouTubeHelper.kt
package com.sscsteno.simulator.youtube

import android.annotation.SuppressLint
import android.os.Handler
import android.os.Looper
import android.view.ViewGroup
import android.webkit.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView

object YouTubeUrlParser {
    private val patterns = listOf(
        Regex("(?:v=|/v/|/embed/|/shorts/|/live/|youtu\\.be/)([A-Za-z0-9_-]{11})"),
        Regex("^([A-Za-z0-9_-]{11})$")
    )
    fun extractVideoId(input: String): String? {
        val trimmed = input.trim()
        for (p in patterns) {
            val m = p.find(trimmed)
            if (m != null) return m.groupValues[1]
        }
        return null
    }
}

@SuppressLint("SetJavaScriptEnabled")
@Composable
fun YouTubeDictationPlayer(
    videoId: String,
    playbackSpeed: Float,
    examLocked: Boolean,
    onStartedPlaying: () -> Unit
) {
    val context = LocalContext.current
    val mainHandler = remember { Handler(Looper.getMainLooper()) }
    var webViewRef by remember { mutableStateOf<WebView?>(null) }
    var playerErrorMsg by remember { mutableStateOf<String?>(null) }
    var isPlaying by remember { mutableStateOf(false) }

    val baseOrigin = "https://${context.packageName}"
    val html = remember(videoId, baseOrigin) {
        """
        <!DOCTYPE html>
        <html>
        <head>
            <meta name="viewport" content="width=device-width, initial-scale=1.0">
            <meta name="referrer" content="strict-origin-when-cross-origin">
            <style>html,body,iframe{margin:0;padding:0;width:100%;height:100%;background:#000;border:0;overflow:hidden;}</style>
        </head>
        <body>
            <iframe id="player"
                src="https://www.youtube.com/embed/$videoId?enablejsapi=1&playsinline=1&rel=0&modestbranding=1&origin=$baseOrigin"
                allow="autoplay; encrypted-media; picture-in-picture"
                referrerpolicy="strict-origin-when-cross-origin"
                allowfullscreen></iframe>
            <script src="https://www.youtube.com/iframe_api"></script>
            <script>
                var player;
                function onYouTubeIframeAPIReady() {
                    player = new YT.Player('player', {
                        events: {
                            onStateChange: function(e) { AndroidYT.onStateChanged(e.data); },
                            onError: function(e) { AndroidYT.onErrorCode(e.data); }
                        }
                    });
                }
                function ytPlay() { if (player && player.playVideo) player.playVideo(); }
                function ytPause() { if (player && player.pauseVideo) player.pauseVideo(); }
                function ytRestart() { if (player && player.seekTo) { player.seekTo(0, true); player.playVideo(); } }
                function ytSeekBy(sec) { if (player && player.getCurrentTime) player.seekTo(Math.max(0, player.getCurrentTime() + sec), true); }
                function ytSetSpeed(spd) { if (player && player.setPlaybackRate) player.setPlaybackRate(spd); }
            </script>
        </body>
        </html>
        """.trimIndent()
    }

    LaunchedEffect(playbackSpeed, webViewRef) {
        webViewRef?.evaluateJavascript("ytSetSpeed($playbackSpeed);", null)
    }

    DisposableEffect(Unit) { onDispose { webViewRef?.destroy() } }

    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        AndroidView(
            modifier = Modifier.fillMaxWidth().height(185.dp).clip(RoundedCornerShape(10.dp)),
            factory = { ctx ->
                WebView(ctx).apply {
                    layoutParams = ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
                    settings.javaScriptEnabled = true
                    settings.domStorageEnabled = true
                    settings.mediaPlaybackRequiresUserGesture = false
                    settings.mixedContentMode = WebSettings.MIXED_CONTENT_COMPATIBILITY_MODE
                    CookieManager.getInstance().setAcceptCookie(true)
                    webChromeClient = WebChromeClient()
                    webViewClient = WebViewClient()
                    addJavascriptInterface(object {
                        @JavascriptInterface
                        fun onStateChanged(state: Int) {
                            mainHandler.post {
                                isPlaying = (state == 1)
                                if (state == 1) {
                                    playerErrorMsg = null
                                    this@apply.evaluateJavascript("ytSetSpeed($playbackSpeed);", null)
                                    onStartedPlaying()
                                }
                            }
                        }
                        @JavascriptInterface
                        fun onErrorCode(code: Int) {
                            mainHandler.post {
                                playerErrorMsg = when (code) {
                                    101, 150, 153 -> "Is video ke owner ne external apps me playback lock (Error $code) kiya hai. Koi aur video link try karein."
                                    else -> "YouTube error ($code). Internet ya link check karein."
                                }
                            }
                        }
                    }, "AndroidYT")
                    loadDataWithBaseURL("$baseOrigin/", html, "text/html", "UTF-8", null)
                    webViewRef = this
                }
            }
        )
        val err = playerErrorMsg
        if (err != null) { Text(err, color = Color(0xFFB91C1C), fontSize = 11.sp) }
        Row(horizontalArrangement = Arrangement.spacedBy(6.dp), modifier = Modifier.fillMaxWidth()) {
            Button(
                onClick = { webViewRef?.evaluateJavascript(if (isPlaying) "ytPause();" else "ytPlay();", null) },
                enabled = !isPlaying || !examLocked,
                modifier = Modifier.weight(1f)
            ) { Text(if (isPlaying) "Pause" else "Play Video Audio") }
            OutlinedButton(onClick = { webViewRef?.evaluateJavascript("ytSeekBy(-5);", null) }, enabled = !examLocked) { Text("-5s") }
            OutlinedButton(onClick = { webViewRef?.evaluateJavascript("ytSeekBy(-15);", null) }, enabled = !examLocked) { Text("-15s") }
            OutlinedButton(onClick = { webViewRef?.evaluateJavascript("ytRestart();", null) }, enabled = !examLocked) { Text("Restart") }
        }
    }
}
F
echo "K2 DONE!"
