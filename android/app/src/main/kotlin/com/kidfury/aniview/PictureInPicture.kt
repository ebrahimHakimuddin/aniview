package com.kidfury.aniview

import android.app.Activity
import android.app.PendingIntent
import android.app.PictureInPictureParams
import android.app.RemoteAction
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.graphics.drawable.Icon
import android.os.Build
import android.util.Rational
import androidx.annotation.RequiresApi
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * The player in a small window over other apps. Dart (lib/pip.dart) says when one is wanted and what plays; leaving
 * the app while it plays then shrinks it, and the window's button plays or pauses.
 */
class PictureInPicture(private val activity: Activity, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "aniview/pip")
    private val supported = Build.VERSION.SDK_INT >= 26 &&
        activity.packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE)
    private var wanted = false
    private var playing = false
    private var shape = Rational(16, 9)
    private var listening = false

    private val toggle = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) = channel.invokeMethod("toggle", null)
    }

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "supported" -> result.success(supported)
                "update" -> {
                    wanted = call.argument<Boolean>("wanted")!!
                    playing = call.argument<Boolean>("playing")!!
                    // Android takes shapes between 1:2.39 and 2.39:1 only.
                    val ratio = call.argument<Double>("ratio")!!.coerceIn(0.42, 2.39)
                    shape = Rational((ratio * 1000).toInt(), 1000)
                    if (supported) activity.setPictureInPictureParams(params())
                    result.success(null)
                }
                "enter" -> result.success(enter())
                else -> result.notImplemented()
            }
        }
    }

    /** The user is leaving the app. Android 12+ shrinks the player by itself (see [params]). */
    fun onLeave() {
        if (wanted && playing && Build.VERSION.SDK_INT < 31) enter()
    }

    /** The window opened, or went away: back to the full app, or [closed]. */
    fun onChanged(shown: Boolean, closed: Boolean) {
        listen(shown)
        channel.invokeMethod("changed", mapOf("shown" to shown, "closed" to closed))
    }

    fun dispose() = listen(false)

    private fun enter(): Boolean = try {
        supported && Build.VERSION.SDK_INT >= 26 && activity.enterPictureInPictureMode(params())
    } catch (_: IllegalStateException) {
        false // switched off for AniView in Android's settings
    }

    @RequiresApi(26)
    private fun params(): PictureInPictureParams {
        val label = if (playing) "Pause" else "Play"
        val icon = if (playing) android.R.drawable.ic_media_pause else android.R.drawable.ic_media_play
        val press = PendingIntent.getBroadcast(
            activity, 0, Intent(TOGGLE).setPackage(activity.packageName), PendingIntent.FLAG_IMMUTABLE,
        )
        val builder = PictureInPictureParams.Builder()
            .setAspectRatio(shape)
            .setActions(listOf(RemoteAction(Icon.createWithResource(activity, icon), label, label, press)))
        if (Build.VERSION.SDK_INT >= 31) builder.setAutoEnterEnabled(wanted && playing)
        return builder.build()
    }

    private fun listen(on: Boolean) {
        if (on == listening) return
        listening = on
        if (!on) return activity.unregisterReceiver(toggle)
        val filter = IntentFilter(TOGGLE)
        if (Build.VERSION.SDK_INT >= 33) {
            activity.registerReceiver(toggle, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("UnspecifiedRegisterReceiverFlag")
            activity.registerReceiver(toggle, filter)
        }
    }

    private companion object {
        const val TOGGLE = "com.kidfury.aniview.PIP_TOGGLE"
    }
}
