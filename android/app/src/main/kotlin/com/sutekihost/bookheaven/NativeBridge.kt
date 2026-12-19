package com.sutekihost.bookheaven

import android.Manifest
import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.net.Uri
import android.os.BatteryManager
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import android.provider.Settings
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import android.view.WindowManager
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.lang.ref.WeakReference
import java.security.KeyStore
import java.util.concurrent.Executors
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** All platform calls the Dart side needs, on one MethodChannel. */
object NativeBridge {
    private const val CHANNEL = "bookheaven/native"
    private const val REQ_PICK_FILES = 7101
    private const val REQ_PICK_FOLDER = 7102
    private const val REQ_SAVE_FILE = 7103
    private const val REQ_PERMS = 7104

    private var channel: MethodChannel? = null
    private var activityRef: WeakReference<Activity>? = null
    private lateinit var appContext: Context
    private val io = Executors.newFixedThreadPool(2)
    private val encoderPool = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())

    private var pendingResult: MethodChannel.Result? = null
    private var pendingSaveSource: String? = null
    private var pendingAllFilesCheck: MethodChannel.Result? = null
    private var pendingBatteryCheck: MethodChannel.Result? = null
    private var pendingPermResult: MethodChannel.Result? = null
    private var pendingShare: Map<String, Any?>? = null

    fun attach(activity: Activity, engine: FlutterEngine) {
        appContext = activity.applicationContext
        activityRef = WeakReference(activity)
        val ch = MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL)
        ch.setMethodCallHandler { call, result -> onCall(call, result) }
        channel = ch
        GenerationService.onTimeoutCallback = {
            main.post { channel?.invokeMethod("generationTimeout", null) }
        }
    }

    fun detach(activity: Activity) {
        if (activityRef?.get() === activity) activityRef = null
    }

    private fun activity(): Activity? = activityRef?.get()

    // ---------------------------------------------------------------- intents

    fun handleIntent(activity: Activity, intent: Intent?) {
        if (intent == null) return
        val action = intent.action ?: return
        if (action != Intent.ACTION_SEND && action != Intent.ACTION_SEND_MULTIPLE &&
            action != Intent.ACTION_VIEW) return
        val text = intent.getStringExtra(Intent.EXTRA_TEXT)
        val uris = mutableListOf<Uri>()
        if (action == Intent.ACTION_VIEW) intent.data?.let { uris.add(it) }
        if (action == Intent.ACTION_SEND) {
            @Suppress("DEPRECATION")
            (intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM))?.let { uris.add(it) }
        }
        if (action == Intent.ACTION_SEND_MULTIPLE) {
            @Suppress("DEPRECATION")
            intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)?.let { uris.addAll(it) }
        }
        // Mark consumed so a config change does not re-import.
        intent.action = "bookheaven.CONSUMED"
        if (uris.isEmpty() && text != null) {
            deliverShare(mapOf("type" to "text", "text" to text))
            return
        }
        if (uris.isEmpty()) return
        val ctx = activity.applicationContext
        io.execute {
            val paths = uris.mapNotNull { copyToCache(ctx, it) }
            main.post { deliverShare(mapOf("type" to "files", "paths" to paths, "text" to text)) }
        }
    }

    private fun deliverShare(payload: Map<String, Any?>) {
        val ch = channel
        if (ch == null) {
            pendingShare = payload
            return
        }
        // Keep it until Dart asks for it at start-up, and also push it for a running app.
        pendingShare = payload
        ch.invokeMethod("share", payload)
    }

    // ------------------------------------------------------------ dispatcher

    private fun onCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "getInitialShare" -> {
                    result.success(pendingShare); pendingShare = null
                }
                "clearShare" -> { pendingShare = null; result.success(null) }
                "pickFiles" -> pickFiles(call, result)
                "pickFolder" -> pickFolder(result)
                "saveFile" -> saveFile(call, result)
                "hasAllFilesAccess" -> result.success(hasAllFilesAccess())
                "requestAllFilesAccess" -> requestAllFilesAccess(result)
                "requestNotificationPermission" -> requestNotificationPermission(result)
                "isIgnoringBatteryOptimizations" -> result.success(isIgnoringBattery())
                "requestIgnoreBatteryOptimizations" -> requestIgnoreBattery(result)
                "secureSet" -> {
                    secureSet(call.argument<String>("key")!!, call.argument<String>("value"))
                    result.success(null)
                }
                "secureGet" -> result.success(secureGet(call.argument<String>("key")!!))
                "encodeAac" -> encodeAac(call, result)
                "decodeAudio" -> decodeAudio(call, result)
                "startGenerationService" -> {
                    GenerationService.start(
                        appContext,
                        call.argument<String>("title") ?: "Kikiyomu",
                        call.argument<String>("text") ?: ""
                    )
                    result.success(null)
                }
                "updateGenerationService" -> {
                    GenerationService.update(
                        appContext,
                        call.argument<String>("title") ?: "Kikiyomu",
                        call.argument<String>("text") ?: "",
                        call.argument<Int>("progress") ?: 0,
                        call.argument<Int>("max") ?: 0
                    )
                    result.success(null)
                }
                "stopGenerationService" -> {
                    GenerationService.stop(appContext); result.success(null)
                }
                "notify" -> {
                    GenerationService.notifyDone(
                        appContext,
                        call.argument<String>("title") ?: "Kikiyomu",
                        call.argument<String>("text") ?: ""
                    )
                    result.success(null)
                }
                "deviceStatus" -> result.success(deviceStatus())
                "processText" -> {
                    val i = Intent(Intent.ACTION_PROCESS_TEXT).apply {
                        type = "text/plain"
                        putExtra(Intent.EXTRA_PROCESS_TEXT, call.argument<String>("text"))
                        putExtra(Intent.EXTRA_PROCESS_TEXT_READONLY, true)
                    }
                    startActivitySafe(Intent.createChooser(i, "Look up with"), result)
                }
                "openUrl" -> {
                    val i = Intent(Intent.ACTION_VIEW, Uri.parse(call.argument<String>("url")))
                    startActivitySafe(i, result)
                }
                "setBrightness" -> {
                    val v = (call.argument<Double>("value") ?: -1.0).toFloat()
                    activity()?.let { a ->
                        a.runOnUiThread {
                            val lp = a.window.attributes
                            lp.screenBrightness = if (v < 0) WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE else v.coerceIn(0.02f, 1f)
                            a.window.attributes = lp
                        }
                    }
                    result.success(null)
                }
                "storageRoot" -> result.success(storageRoot())
                else -> result.notImplemented()
            }
        } catch (e: Exception) {
            result.error("native_error", e.message, null)
        }
    }

    /** Shared storage, or the app's own folder in the Google Play build (no all-files permission). */
    private fun storageRoot(): String {
        val declared = appContext.packageManager
            .getPackageInfo(appContext.packageName, PackageManager.GET_PERMISSIONS)
            .requestedPermissions?.contains(Manifest.permission.MANAGE_EXTERNAL_STORAGE) == true
        val own = if (declared) null else appContext.getExternalFilesDir(null)
        return (own ?: Environment.getExternalStorageDirectory()).absolutePath
    }

    private fun startActivitySafe(i: Intent, result: MethodChannel.Result) {
        val a = activity()
        if (a == null) {
            result.success(false); return
        }
        try {
            a.startActivity(i); result.success(true)
        } catch (e: ActivityNotFoundException) {
            result.success(false)
        }
    }

    // ---------------------------------------------------------------- pickers

    private fun pickFiles(call: MethodCall, result: MethodChannel.Result) {
        val a = activity() ?: return result.error("no_activity", "No activity", null)
        val multiple = call.argument<Boolean>("multiple") ?: true
        val mimes = call.argument<List<String>>("mimeTypes") ?: listOf("*/*")
        val i = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
            putExtra(Intent.EXTRA_MIME_TYPES, mimes.toTypedArray())
            putExtra(Intent.EXTRA_ALLOW_MULTIPLE, multiple)
        }
        pendingResult?.success(null)
        pendingResult = result
        @Suppress("DEPRECATION")
        a.startActivityForResult(i, REQ_PICK_FILES)
    }

    private fun pickFolder(result: MethodChannel.Result) {
        val a = activity() ?: return result.error("no_activity", "No activity", null)
        val i = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
            addFlags(
                Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION
            )
        }
        pendingResult?.success(null)
        pendingResult = result
        @Suppress("DEPRECATION")
        a.startActivityForResult(i, REQ_PICK_FOLDER)
    }

    private fun saveFile(call: MethodCall, result: MethodChannel.Result) {
        val a = activity() ?: return result.error("no_activity", "No activity", null)
        val i = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = call.argument<String>("mimeType") ?: "application/octet-stream"
            putExtra(Intent.EXTRA_TITLE, call.argument<String>("name") ?: "export")
        }
        pendingSaveSource = call.argument<String>("sourcePath")
        pendingResult?.success(null)
        pendingResult = result
        @Suppress("DEPRECATION")
        a.startActivityForResult(i, REQ_SAVE_FILE)
    }

    fun onActivityResult(activity: Activity, requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQ_PICK_FILES && requestCode != REQ_PICK_FOLDER && requestCode != REQ_SAVE_FILE) {
            return false
        }
        val result = pendingResult
        pendingResult = null
        if (result == null) return true
        if (resultCode != Activity.RESULT_OK || data == null) {
            result.success(null); return true
        }
        val ctx = activity.applicationContext
        when (requestCode) {
            REQ_PICK_FILES -> {
                val uris = mutableListOf<Uri>()
                data.clipData?.let { clip -> for (k in 0 until clip.itemCount) uris.add(clip.getItemAt(k).uri) }
                if (uris.isEmpty()) data.data?.let { uris.add(it) }
                io.execute {
                    val paths = uris.mapNotNull { copyToCache(ctx, it) }
                    main.post { result.success(paths) }
                }
            }
            REQ_PICK_FOLDER -> {
                val uri = data.data
                if (uri == null) {
                    result.success(null)
                } else {
                    try {
                        ctx.contentResolver.takePersistableUriPermission(
                            uri,
                            Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
                        )
                    } catch (_: Exception) {
                    }
                    result.success(mapOf("uri" to uri.toString(), "path" to treeUriToPath(uri)))
                }
            }
            REQ_SAVE_FILE -> {
                val uri = data.data
                val src = pendingSaveSource
                pendingSaveSource = null
                if (uri == null || src == null) {
                    result.success(false)
                } else {
                    io.execute {
                        val ok = try {
                            ctx.contentResolver.openOutputStream(uri, "w")?.use { out ->
                                FileInputStream(File(src)).use { it.copyTo(out, 1 shl 16) }
                            }
                            true
                        } catch (e: Exception) {
                            false
                        }
                        main.post { result.success(ok) }
                    }
                }
            }
        }
        return true
    }

    private fun treeUriToPath(uri: Uri): String? {
        if (uri.authority != "com.android.externalstorage.documents") return null
        val docId = try {
            DocumentsContract.getTreeDocumentId(uri)
        } catch (e: Exception) {
            return null
        }
        val parts = docId.split(":", limit = 2)
        val volume = parts[0]
        val rel = if (parts.size > 1) parts[1] else ""
        val base = if (volume.equals("primary", ignoreCase = true))
            Environment.getExternalStorageDirectory().absolutePath
        else
            "/storage/$volume"
        return if (rel.isEmpty()) base else "$base/$rel"
    }

    private fun displayName(ctx: Context, uri: Uri): String {
        var name: String? = null
        if (uri.scheme == "content") {
            try {
                ctx.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
                    ?.use { c -> if (c.moveToFirst()) name = c.getString(0) }
            } catch (_: Exception) {
            }
        }
        if (name == null) name = uri.lastPathSegment?.substringAfterLast('/')
        return (name ?: "file").replace(Regex("[\\\\/:*?\"<>|]"), "_")
    }

    private fun copyToCache(ctx: Context, uri: Uri): String? {
        return try {
            if (uri.scheme == "file") return uri.path
            val dir = File(ctx.cacheDir, "incoming").apply { mkdirs() }
            val out = File(dir, "${System.currentTimeMillis()}_${displayName(ctx, uri)}")
            ctx.contentResolver.openInputStream(uri)?.use { input ->
                out.outputStream().use { input.copyTo(it, 1 shl 16) }
            } ?: return null
            out.absolutePath
        } catch (e: Exception) {
            null
        }
    }

    // ------------------------------------------------------------ permissions

    private fun hasAllFilesAccess(): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            Environment.isExternalStorageManager()
        } else {
            appContext.checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) ==
                PackageManager.PERMISSION_GRANTED
        }
    }

    private fun requestAllFilesAccess(result: MethodChannel.Result) {
        if (hasAllFilesAccess()) return result.success(true)
        val a = activity() ?: return result.success(false)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            pendingAllFilesCheck?.success(hasAllFilesAccess())
            pendingAllFilesCheck = result
            try {
                a.startActivity(
                    Intent(
                        Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                        Uri.parse("package:${a.packageName}")
                    )
                )
            } catch (e: Exception) {
                a.startActivity(Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION))
            }
        } else {
            pendingPermResult?.success(false)
            pendingPermResult = result
            a.requestPermissions(
                arrayOf(Manifest.permission.READ_EXTERNAL_STORAGE, Manifest.permission.WRITE_EXTERNAL_STORAGE),
                REQ_PERMS
            )
        }
    }

    private fun requestNotificationPermission(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < 33) return result.success(true)
        if (appContext.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED) return result.success(true)
        val a = activity() ?: return result.success(false)
        pendingPermResult?.success(false)
        pendingPermResult = result
        a.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), REQ_PERMS)
    }

    fun onPermissionsResult(requestCode: Int, grantResults: IntArray) {
        if (requestCode != REQ_PERMS) return
        val r = pendingPermResult
        pendingPermResult = null
        r?.success(grantResults.isNotEmpty() && grantResults.all { it == PackageManager.PERMISSION_GRANTED })
    }

    private fun isIgnoringBattery(): Boolean {
        val pm = appContext.getSystemService(Context.POWER_SERVICE) as PowerManager
        return pm.isIgnoringBatteryOptimizations(appContext.packageName)
    }

    private fun requestIgnoreBattery(result: MethodChannel.Result) {
        if (isIgnoringBattery()) return result.success(true)
        val a = activity() ?: return result.success(false)
        pendingBatteryCheck?.success(isIgnoringBattery())
        pendingBatteryCheck = result
        try {
            @Suppress("BatteryLife")
            a.startActivity(
                Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, Uri.parse("package:${a.packageName}"))
            )
        } catch (e: Exception) {
            pendingBatteryCheck = null
            result.success(false)
        }
    }

    fun onResume(activity: Activity) {
        activityRef = WeakReference(activity)
        pendingAllFilesCheck?.let { it.success(hasAllFilesAccess()); pendingAllFilesCheck = null }
        pendingBatteryCheck?.let { it.success(isIgnoringBattery()); pendingBatteryCheck = null }
    }

    // ---------------------------------------------------------- secure store

    private const val KEY_ALIAS = "bookheaven_secrets"
    private const val PREFS = "bh_secure"

    private fun secretKey(): SecretKey {
        val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (ks.getEntry(KEY_ALIAS, null) as? KeyStore.SecretKeyEntry)?.let { return it.secretKey }
        val gen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        gen.init(
            KeyGenParameterSpec.Builder(
                KEY_ALIAS,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build()
        )
        return gen.generateKey()
    }

    private fun secureSet(key: String, value: String?) {
        val prefs = appContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        if (value == null) {
            prefs.edit().remove(key).apply(); return
        }
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, secretKey())
        val iv = cipher.iv
        val ct = cipher.doFinal(value.toByteArray(Charsets.UTF_8))
        val blob = ByteArray(1 + iv.size + ct.size)
        blob[0] = iv.size.toByte()
        System.arraycopy(iv, 0, blob, 1, iv.size)
        System.arraycopy(ct, 0, blob, 1 + iv.size, ct.size)
        prefs.edit().putString(key, Base64.encodeToString(blob, Base64.NO_WRAP)).apply()
    }

    private fun secureGet(key: String): String? {
        val prefs = appContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val s = prefs.getString(key, null) ?: return null
        return try {
            val blob = Base64.decode(s, Base64.NO_WRAP)
            val ivLen = blob[0].toInt()
            val iv = blob.copyOfRange(1, 1 + ivLen)
            val ct = blob.copyOfRange(1 + ivLen, blob.size)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, secretKey(), GCMParameterSpec(128, iv))
            String(cipher.doFinal(ct), Charsets.UTF_8)
        } catch (e: Exception) {
            null
        }
    }

    // ---------------------------------------------------------------- encoder

    private fun encodeAac(call: MethodCall, result: MethodChannel.Result) {
        val pcm = call.argument<String>("pcmPath")!!
        val out = call.argument<String>("outPath")!!
        val rate = call.argument<Int>("sampleRate") ?: 24000
        val channels = call.argument<Int>("channels") ?: 1
        val bitrate = call.argument<Int>("bitrate") ?: 64000
        encoderPool.execute {
            try {
                val r = AacEncoder.encodeFile(pcm, out, rate, channels, bitrate)
                main.post { result.success(mapOf("frames" to r.first, "durationMs" to r.second)) }
            } catch (e: Exception) {
                main.post { result.error("encode_failed", e.message, null) }
            }
        }
    }

    // ---------------------------------------------------------------- decoder

    /** MP3/Opus/AAC from a TTS provider to 16-bit PCM (see AudioDecoder). */
    private fun decodeAudio(call: MethodCall, result: MethodChannel.Result) {
        val input = call.argument<String>("inPath")!!
        val out = call.argument<String>("outPath")!!
        io.execute {
            try {
                val r = AudioDecoder.decodeFile(input, out)
                main.post { result.success(mapOf("sampleRate" to r.first, "channels" to r.second)) }
            } catch (e: Exception) {
                main.post { result.error("decode_failed", e.message, null) }
            }
        }
    }

    // ----------------------------------------------------------- device state

    private fun deviceStatus(): Map<String, Any> {
        val pm = appContext.getSystemService(Context.POWER_SERVICE) as PowerManager
        val thermal = if (Build.VERSION.SDK_INT >= 29) pm.currentThermalStatus else 0
        val bm = appContext.getSystemService(Context.BATTERY_SERVICE) as BatteryManager
        val level = bm.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY)
        val sticky = appContext.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        val status = sticky?.getIntExtra(BatteryManager.EXTRA_STATUS, -1) ?: -1
        val charging = status == BatteryManager.BATTERY_STATUS_CHARGING ||
            status == BatteryManager.BATTERY_STATUS_FULL
        return mapOf("thermal" to thermal, "battery" to level, "charging" to charging)
    }
}
