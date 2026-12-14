package com.kidfury.aniview

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.UiModeManager
import android.content.ActivityNotFoundException
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.net.Uri
import android.media.AudioManager
import android.os.Build
import android.os.Parcelable
import android.speech.RecognizerIntent
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

@androidx.media3.common.util.UnstableApi
class MainActivity : FlutterActivity() {
    private var notifications: MethodChannel? = null
    private var externalResult: MethodChannel.Result? = null
    private var tv: MethodChannel? = null
    private var voiceResult: MethodChannel.Result? = null
    private var folderResult: MethodChannel.Result? = null
    private var pendingApk: java.io.File? = null
    private var pip: PictureInPicture? = null

    override fun onResume() {
        super.onResume()
        val apk = pendingApk ?: return
        if (Build.VERSION.SDK_INT >= 26 && !packageManager.canRequestPackageInstalls()) return
        pendingApk = null
        install(apk) { error -> error?.let { android.widget.Toast.makeText(this, it, android.widget.Toast.LENGTH_LONG).show() } }
    }

    /** Hands [apk] to Android's installer off the main thread; [done] gets the error, or null. */
    private fun install(apk: java.io.File, done: (String?) -> Unit) = Thread {
        val error = try {
            AppUpdate.install(this, apk)
            null
        } catch (e: Exception) {
            e.message ?: "Couldn't install the update"
        }
        runOnUiThread { done(error) }
    }.start()


    /** A new-episode notification, or a show in the TV launcher's Continue watching row, opened while the app runs. */
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        val id = intent.getIntExtra(EpisodeJob.EXTRA_MEDIA_ID, 0)
        if (id != 0) notifications?.invokeMethod("open", id)
        val resume = intent.getIntExtra(WatchNext.EXTRA_RESUME_ID, 0)
        if (resume != 0) tv?.invokeMethod("resume", resume)
    }

    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        pip?.onLeave()
    }

    override fun onPictureInPictureModeChanged(isInPictureInPictureMode: Boolean, newConfig: Configuration) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        // Closed rather than opened up again: the activity has already stopped.
        val closed = !isInPictureInPictureMode && lifecycle.currentState == androidx.lifecycle.Lifecycle.State.CREATED
        pip?.onChanged(isInPictureInPictureMode, closed)
    }

    override fun onDestroy() {
        pip?.dispose()
        super.onDestroy()
    }

    /** The remote's search key, when Flutter leaves it unhandled: search in the app, not the system. */
    override fun onSearchRequested(): Boolean {
        tv?.invokeMethod("search", null)
        return tv != null
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        ExoPlayers(this, flutterEngine)
        // Media3's audio focus, headphones pause and wake locks, for a video that plays through mpv to upscale.
        MpvSession(this, flutterEngine.dartExecutor.binaryMessenger)
        Extensions(this, flutterEngine)
        pip = PictureInPicture(this, flutterEngine.dartExecutor.binaryMessenger)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "aniview/downloads")
            .setMethodCallHandler { call, result ->
                showDownload(
                    call.method,
                    call.argument<String>("title") ?: "",
                    call.argument<String>("text"),
                    call.argument<Int>("percent") ?: 0,
                )
                result.success(null)
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "aniview/app")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "version" -> result.success(packageManager.getPackageInfo(packageName, 0).versionName)
                    "tv" -> result.success(
                        (getSystemService(UI_MODE_SERVICE) as UiModeManager).currentModeType ==
                            Configuration.UI_MODE_TYPE_TELEVISION,
                    )
                    "touch" -> result.success(packageManager.hasSystemFeature(PackageManager.FEATURE_TOUCHSCREEN))
                    "abi" -> result.success(Build.SUPPORTED_ABIS.first())
                    // 0 is the three-button bar, 1 two-button, 2 gestures; phones from before the setting have buttons.
                    "navigationMode" -> result.success(
                        android.provider.Settings.Secure.getInt(contentResolver, "navigation_mode", 0),
                    )
                    // The wallpaper accent Android 12+ themes its own apps from; null before Material You.
                    "accent" -> result.success(
                        if (Build.VERSION.SDK_INT >= 31) getColor(android.R.color.system_accent1_500) else null,
                    )
                    // For the analytics user agent, e.g. "Android 14; Pixel 7".
                    "device" -> result.success("Android ${Build.VERSION.RELEASE}; ${Build.MODEL}")
                    // False when Android first needs "Install unknown apps" allowed: its page opens, and the
                    // install carries on once you're back (see onResume).
                    "install" -> {
                        val apk = java.io.File(call.argument<String>("path")!!)
                        if (Build.VERSION.SDK_INT >= 26 && !packageManager.canRequestPackageInstalls()) {
                            pendingApk = apk
                            startActivity(
                                Intent(
                                    android.provider.Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                    Uri.parse("package:$packageName"),
                                ),
                            )
                            return@setMethodCallHandler result.success(false)
                        }
                        install(apk) { error ->
                            if (error == null) result.success(true) else result.error("install", error, null)
                        }
                    }
                    "external" -> playExternal(call.arguments as Map<*, *>, result)
                    "mp4" -> GalleryExport.toMp4(
                        this,
                        java.io.File(call.argument<String>("dir")!!),
                        java.io.File(call.argument<String>("out")!!),
                    ) { error -> if (error == null) result.success(null) else result.error("mp4", error, null) }
                    "gallery", "ungallery" -> Thread {
                        try {
                            val saved = if (call.method == "gallery") {
                                GalleryExport.save(this, java.io.File(call.argument<String>("video")!!), call.argument<String>("name")!!)
                            } else {
                                GalleryExport.delete(this, call.arguments as String)
                                null
                            }
                            runOnUiThread { result.success(saved) }
                        } catch (e: Exception) {
                            runOnUiThread { result.error(call.method, e.message ?: "Couldn't save to the gallery", null) }
                        }
                    }.start()
                    "open" -> {
                        startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(call.arguments as String)))
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "aniview/folder")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "pick" -> {
                        if (folderResult != null) return@setMethodCallHandler result.error("busy", "Folder picker is open", null)
                        folderResult = result
                        startActivityForResult(
                            Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).addFlags(
                                Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION,
                            ),
                            FOLDER_REQUEST,
                        )
                    }
                    "export", "read", "uri", "delete" -> Thread {
                        try {
                            val tree = call.argument<String>("tree")!!
                            val id = call.argument<String>("id")!!
                            val answer: Any? = when (call.method) {
                                "export" -> {
                                    DownloadFolder.export(this, tree, id, call.argument<String>("path")!!)
                                    null
                                }
                                "read" -> DownloadFolder.read(this, tree, id, call.argument<String>("file")!!)
                                "uri" -> DownloadFolder.find(this, tree, id, call.argument<String>("file")!!).uri.toString()
                                else -> {
                                    DownloadFolder.delete(this, tree, id)
                                    null
                                }
                            }
                            runOnUiThread { result.success(answer) }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("folder", e.message ?: "Folder is unavailable", null) }
                        }
                    }.start()
                    else -> result.notImplemented()
                }
            }
        tv = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "aniview/tv").apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "watchNext" -> Thread {
                        try {
                            WatchNext.sync(this@MainActivity, call.arguments as List<*>)
                        } catch (_: Exception) {} // no TV provider on this device
                        runOnUiThread { result.success(null) }
                    }.start()
                    "voice" -> {
                        val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH)
                            .putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
                            .putExtra(RecognizerIntent.EXTRA_PROMPT, "Search anime")
                        try {
                            startActivityForResult(intent, VOICE_REQUEST)
                            voiceResult?.success(null)
                            voiceResult = result
                        } catch (_: Exception) {
                            // Not only a missing recognizer: some TVs' ones refuse the intent outright.
                            result.error("no_voice", "Voice search isn't available on this device", null)
                        }
                    }
                    // The show of the Continue watching card that launched the app, handed out once.
                    "launchResume" -> {
                        val id = intent.getIntExtra(WatchNext.EXTRA_RESUME_ID, 0)
                        intent.removeExtra(WatchNext.EXTRA_RESUME_ID)
                        result.success(if (id == 0) null else id)
                    }
                    else -> result.notImplemented()
                }
            }
        }
        notifications = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "aniview/notifications").apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "configure" -> EpisodeJob.configure(this@MainActivity, call.arguments as String)
                    "permission" -> if (Build.VERSION.SDK_INT >= 33 &&
                        checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
                    ) {
                        requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 0)
                    }
                    // The show of the notification that launched the app, handed out once.
                    "launchMedia" -> {
                        val id = intent.getIntExtra(EpisodeJob.EXTRA_MEDIA_ID, 0)
                        intent.removeExtra(EpisodeJob.EXTRA_MEDIA_ID)
                        return@setMethodCallHandler result.success(if (id == 0) null else id)
                    }
                    else -> return@setMethodCallHandler result.notImplemented()
                }
                result.success(null)
            }
        }
        // The player's brightness/volume swipe drives the phone's media volume, not mpv's.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "aniview/volume")
            .setMethodCallHandler { call, result ->
                val audio = getSystemService(AUDIO_SERVICE) as AudioManager
                val max = audio.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
                if (call.method == "set") {
                    val level = Math.round((call.arguments as Double) * max).toInt()
                    audio.setStreamVolume(AudioManager.STREAM_MUSIC, level, 0)
                }
                result.success(audio.getStreamVolume(AudioManager.STREAM_MUSIC).toDouble() / max)
            }
    }

    /**
     * Hands a stream to another video app. MX Player and VLC take the title, start position and subtitles, and
     * report where playback stopped, which comes back as {position, duration, completed} (empty from other apps).
     */
    private fun playExternal(args: Map<*, *>, result: MethodChannel.Result) {
        val subtitles = args["subtitles"] as List<*>
        val intent = Intent(Intent.ACTION_VIEW)
            .setDataAndType(Uri.parse(args["url"] as String), "video/*")
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION) // a download in a picked folder is a content:// file
            .putExtra("title", args["title"] as String)
            .putExtra("position", (args["position"] as Number).toInt())
            .putExtra("return_result", true)
        @Suppress("UNCHECKED_CAST")
        (args["headers"] as Map<String, String>?)?.let { headers ->
            intent.putExtra("headers", headers.flatMap { listOf(it.key, it.value) }.toTypedArray())
        }
        if (subtitles.isNotEmpty()) {
            // Parcelable[], not Array<Uri>, which would be sent as a Serializable that MX Player ignores.
            val uris = subtitles.map<Any?, Parcelable> { Uri.parse((it as Map<*, *>)["url"] as String) }
            intent.putExtra("subs", uris.toTypedArray())
                .putExtra("subs.name", subtitles.map { (it as Map<*, *>)["label"] as String }.toTypedArray())
                .putExtra("subs.enable", arrayOf<Parcelable>(uris.first()))
                .putExtra("subtitles_location", uris.first().toString())
        }
        try {
            startActivityForResult(intent, EXTERNAL_REQUEST)
            externalResult?.success(emptyMap<String, Any>())
            externalResult = result
        } catch (_: ActivityNotFoundException) {
            result.error("no_player", "No video player app is installed", null)
        }
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == FOLDER_REQUEST) {
            val uri = data?.data
            if (resultCode == RESULT_OK && uri != null) {
                contentResolver.takePersistableUriPermission(
                    uri,
                    Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION,
                )
                folderResult?.success(uri.toString())
            } else folderResult?.success(null)
            folderResult = null
            return
        }
        if (requestCode == VOICE_REQUEST) {
            voiceResult?.success(data?.getStringArrayListExtra(RecognizerIntent.EXTRA_RESULTS)?.firstOrNull())
            voiceResult = null
            return
        }
        if (requestCode != EXTERNAL_REQUEST) return
        val extras = data?.extras
        // MX Player: position/duration as Int ms; VLC: extra_position/extra_duration as Long ms.
        fun ms(vararg keys: String) = keys.firstNotNullOfOrNull { key ->
            (extras?.get(key) as? Number)?.toLong()
        }
        externalResult?.success(
            mapOf(
                "position" to ms("position", "extra_position"),
                "duration" to ms("duration", "extra_duration"),
                "completed" to (extras?.getString("end_by") == "playback_completion"),
            ),
        )
        externalResult = null
    }

    /**
     * One ongoing notification while an episode downloads, then a dismissable one saying how it ended. The first
     * progress starts [DownloadService], which keeps the queue going in the background until "idle".
     */
    private fun showDownload(state: String, title: String, text: String?, percent: Int) {
        if (state == "idle") return DownloadService.stop(this)
        val manager = getSystemService(NOTIFICATION_SERVICE) as NotificationManager
        if (state != "progress") manager.cancel(PROGRESS_ID)
        if (state == "cancel") return
        val allowed = Build.VERSION.SDK_INT < 33 ||
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
        if (!allowed && state == "progress" && percent == 0) {
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 0)
        }
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            manager.createNotificationChannel(
                NotificationChannel(CHANNEL, "Downloads", NotificationManager.IMPORTANCE_LOW),
            )
            Notification.Builder(this, CHANNEL)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        builder.setContentTitle(title).setContentIntent(
            PendingIntent.getActivity(
                this, 0, packageManager.getLaunchIntentForPackage(packageName), PendingIntent.FLAG_IMMUTABLE,
            ),
        )
        if (state == "progress") {
            builder.setSmallIcon(android.R.drawable.stat_sys_download)
                .setContentText("Downloading · $percent%")
                .setProgress(100, percent, percent == 0)
                .setOngoing(true)
            val notification = builder.build()
            // The service runs without the notification permission too; it just isn't shown.
            if (!DownloadService.start(this, notification) && allowed) manager.notify(PROGRESS_ID, notification)
        } else if (allowed) {
            builder.setSmallIcon(
                if (state == "done") android.R.drawable.stat_sys_download_done else android.R.drawable.stat_notify_error,
            )
                .setContentText(text ?: if (state == "done") "Downloaded" else "Download failed")
                .setAutoCancel(true)
            manager.notify(title.hashCode(), builder.build())
        }
    }

    private companion object {
        const val CHANNEL = "downloads"
        const val PROGRESS_ID = DownloadService.PROGRESS_ID
        const val EXTERNAL_REQUEST = 1
        const val VOICE_REQUEST = 2
        const val FOLDER_REQUEST = 3
    }
}
