package com.ddnb2008.juyue

import android.content.Intent
import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * S2.0 test infra entry: debug commands ride the LAUNCH INTENT extras, because
 * LineageOS 13 blocks shell broadcasts to cached processes ("Background
 * execution not allowed") even with FLAG_RECEIVER_FOREGROUND.
 *
 * Usage (works cold and warm; singleTop keeps the instance):
 *   adb shell am start -n com.ddnb2008.juyue/.MainActivity \
 *     --es debug_cmd scan
 *   adb shell am start -n com.ddnb2008.juyue/.MainActivity \
 *     --es debug_cmd vectorize --es debug_key <KEY>
 *   adb shell am start -n com.ddnb2008.juyue/.MainActivity \
 *     --es debug_cmd search --es debug_query "<Q>" --es debug_key <KEY>
 */
class MainActivity : FlutterActivity() {
    private var pendingCmd: String? = null
    private var pendingKey: String? = null
    private var pendingQuery: String? = null
    private var pendingLimit: Int? = null

    // LOG-GUARD：release 日志不携带用户文件路径/URI，debug 保持原样。
    private fun pathForLog(p: String): String = if (BuildConfig.DEBUG) p else "<path>"

    // 温度监听（B3 T5）：持有引用供 onDestroy 反注册（PowerManager 不会自动解绑）。
    private var thermalListener: android.os.PowerManager.OnThermalStatusChangedListener? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        readDebugExtras(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        readDebugExtras(intent)
    }

    override fun onDestroy() {
        // CRACK-m4main（A2）：反注册自管的 PowerManager 温度监听（不反注册=Activity 重建后
        // 旧 listener 仍持有已失效 channel，泄漏+向死通道 invokeMethod）。其余 MethodChannel
        // （全文件共 6 条）的 handler 挂在 engine 上，由 engine 生命周期托管，无需反注册。
        thermalListener?.let { listener ->
            (getSystemService(android.content.Context.POWER_SERVICE) as? android.os.PowerManager)
                ?.removeThermalStatusListener(listener)
        }
        thermalListener = null
        super.onDestroy()
    }

    private fun readDebugExtras(intent: Intent?) {
        // #60：本 Activity 是 android:exported="true" 的启动入口，任何已安装应用
        // 都能 startActivity 带上 debug_* extras。release 构建里这些指令（清表/
        // 全库重跑/换 key）一律不受理——与 Dart 侧 `if (!kDebugMode) return` 同门，
        // 但必须在原生侧也拦一道：Dart 侧那行只保护 release，拦不住 debug 包被
        // 第三方应用伪造意图。debug 包维持原行为（开发与验收载体）。
        if (!BuildConfig.DEBUG) return
        intent?.getStringExtra("debug_cmd")?.let { pendingCmd = it }
        intent?.getStringExtra("debug_key")?.let { pendingKey = it }
        intent?.getStringExtra("debug_query")?.let { pendingQuery = it }
        intent?.getIntExtra("localenrich_limit", -1)?.let {
            if (it >= 0) pendingLimit = it
        }
        dispatchPending()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // 照片分享（P5）：path → content URI → 系统分享面板。
        // B3 U1：+shareImages（多图 ACTION_SEND_MULTIPLE，FileProvider 逐
        // 文件+GRANT flag+ClipData 逐 URI）；早退闸改 if/else 分支派发（i2）。
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "app/share")
            .setMethodCallHandler { call, result ->
                if (call.method == "shareImages") {
                    val paths = (call.arguments as? List<*>)
                        ?.filterIsInstance<String>()
                        ?.filter { it.isNotEmpty() }
                    if (paths.isNullOrEmpty()) {
                        result.error("EINVAL", "paths is empty", null)
                        return@setMethodCallHandler
                    }
                    try {
                        val uris = ArrayList<android.net.Uri>()
                        for (p in paths) {
                            val f = java.io.File(p)
                            if (!f.exists()) continue
                            uris.add(androidx.core.content.FileProvider.getUriForFile(
                                this, "$packageName.fileprovider", f))
                        }
                        if (uris.isEmpty()) {
                            result.error("ENOENT", "no readable files", null)
                            return@setMethodCallHandler
                        }
                        val send = Intent(Intent.ACTION_SEND_MULTIPLE).apply {
                            type = "image/*"
                            putParcelableArrayListExtra(Intent.EXTRA_STREAM, uris)
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            val clip = android.content.ClipData.newRawUri("", uris[0])
                            for (u in uris.drop(1)) {
                                clip.addItem(android.content.ClipData.Item(u))
                            }
                            clipData = clip
                        }
                        startActivity(Intent.createChooser(send, "分享照片"))
                        android.util.Log.i(TAG, "share ok: ${uris.size} files")
                        result.success(true)
                    } catch (e: Exception) {
                        android.util.Log.e(TAG, "share fail: ${paths.size} files", e)
                        result.error("ESHARE", e.message, null)
                    }
                } else if (call.method == "shareImage") {
                    val path = call.arguments as? String
                    if (path.isNullOrEmpty()) {
                        result.error("EINVAL", "path is empty", null)
                        return@setMethodCallHandler
                    }
                    try {
                        val file = java.io.File(path)
                        if (!file.exists()) {
                            result.error("ENOENT", "file not found: $path", null)
                            return@setMethodCallHandler
                        }
                        val uri = androidx.core.content.FileProvider.getUriForFile(
                            this, "$packageName.fileprovider", file)
                        val send = Intent(Intent.ACTION_SEND).apply {
                            type = "image/*"
                            putExtra(Intent.EXTRA_STREAM, uri)
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            clipData = android.content.ClipData.newRawUri("", uri)
                        }
                        startActivity(Intent.createChooser(send, "分享照片"))
                        android.util.Log.i(TAG, "share ok: ${pathForLog(path)}")
                        result.success(true)
                    } catch (e: Exception) {
                        android.util.Log.e(TAG, "share fail: ${pathForLog(path)}", e)
                        result.error("ESHARE", e.message, null)
                    }
                } else {
                    result.notImplemented()
                }
            }

        // 视频关键帧提取（F3-2）：MediaMetadataRetriever 抽帧 → JPEG 字节列表。
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "app/video_keyframes")
            .setMethodCallHandler { call, result ->
                if (call.method != "extractVideoKeyframes") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val uri = call.argument<String>("uri")
                val maxK = call.argument<Int>("maxK") ?: 8
                if (uri.isNullOrEmpty()) {
                    result.error("EINVAL", "uri is empty", null)
                    return@setMethodCallHandler
                }

                try {
                    val retriever = android.media.MediaMetadataRetriever()
                    try {
                        retriever.setDataSource(this, android.net.Uri.parse(uri))

                        val duration = retriever.extractMetadata(
                            android.media.MediaMetadataRetriever.METADATA_KEY_DURATION
                        )?.toLongOrNull() ?: 0L

                        val keyframes = mutableListOf<ByteArray>()
                        val intervalMs = 1000L // 1fps

                        var timeMs = 0L
                        while (timeMs < duration && keyframes.size < maxK) {
                            val frame = retriever.getFrameAtTime(
                                timeMs * 1000, // microseconds
                                android.media.MediaMetadataRetriever.OPTION_CLOSEST_SYNC
                            )
                            if (frame != null) {
                                // 缩到小尺寸（节省内存+传输）
                                val scaled = android.graphics.Bitmap.createScaledBitmap(
                                    frame, 256, 256, true
                                )
                                val out = java.io.ByteArrayOutputStream()
                                scaled.compress(android.graphics.Bitmap.CompressFormat.JPEG, 85, out)
                                keyframes.add(out.toByteArray())
                                frame.recycle()
                                scaled.recycle()
                            }
                            timeMs += intervalMs
                        }

                        result.success(keyframes)
                    } finally {
                        // CRACK-m4main：release 挪入 finally——getFrameAtTime/createScaledBitmap/
                        // compress 任一抛出不再泄漏 retriever（原 release 在 try 体内可被跳过）。
                        retriever.release()
                    }
                } catch (e: Exception) {
                    android.util.Log.e(TAG, "extractVideoKeyframes fail: ${pathForLog(uri.toString())}", e)
                    result.error("EEXTRACT", e.message, null)
                }
            }

        // 视频播放（F3-5）：系统播放器 ACTION_VIEW intent。
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "app/video_player")
            .setMethodCallHandler { call, result ->
                if (call.method != "playVideo") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val path = call.argument<String>("path")
                if (path.isNullOrEmpty()) {
                    result.error("EINVAL", "path is empty", null)
                    return@setMethodCallHandler
                }

                try {
                    val file = java.io.File(path)
                    if (!file.exists()) {
                        result.error("ENOENT", "file not found: $path", null)
                        return@setMethodCallHandler
                    }
                    val uri = androidx.core.content.FileProvider.getUriForFile(
                        this, "$packageName.fileprovider", file)
                    val view = Intent(Intent.ACTION_VIEW).apply {
                        setDataAndType(uri, "video/*")
                        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    }
                    startActivity(Intent.createChooser(view, "播放视频"))
                    android.util.Log.i(TAG, "playVideo ok: ${pathForLog(path)}")
                    result.success(true)
                } catch (e: Exception) {
                    android.util.Log.e(TAG, "playVideo fail: ${pathForLog(path)}", e)
                    result.error("EPLAY", e.message, null)
                }
            }

        // 温度监听（B3 T5）：PowerManager.addThermalStatusListener (API 29+)。
        // 低版本 no-op；状态变化→Dart 侧 ThermalMonitor.updateStatus()。
        if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.Q) {
            val thermalChannel = MethodChannel(
                flutterEngine.dartExecutor.binaryMessenger, "album/thermal"
            )
            val pm = getSystemService(android.content.Context.POWER_SERVICE) as android.os.PowerManager
            // 持引用注册（onDestroy 反注册前提）：匿名 lambda 无法被 removeThermalStatusListener 定位。
            val listener = android.os.PowerManager.OnThermalStatusChangedListener { status ->
                val statusName = when (status) {
                    android.os.PowerManager.THERMAL_STATUS_NONE -> "normal"
                    android.os.PowerManager.THERMAL_STATUS_LIGHT -> "warm"
                    android.os.PowerManager.THERMAL_STATUS_MODERATE -> "warm"
                    android.os.PowerManager.THERMAL_STATUS_SEVERE -> "hot"
                    android.os.PowerManager.THERMAL_STATUS_CRITICAL -> "emergency"
                    else -> "normal"
                }
                thermalChannel.invokeMethod("thermalStatusChanged", statusName)
                android.util.Log.i(TAG, "thermal status=$statusName")
            }
            thermalListener = listener
            pm.addThermalStatusListener(listener)
        }

        // enrich 门控（T7）：charging/wifi 检查。
        // 冷启本地 enrich 前调用，不满足条件则跳过（省电省流量）。
        val gateChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger, "album/gate"
        )
        gateChannel.setMethodCallHandler { call, result ->
            if (call.method != "check") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            // T13（2026-10-31）：debug 构建旁路 enrich 门——测试模拟器唯一网络=假 LTE（TRANSPORT_CELLULAR），
            // wifi/ethernet 传输永不可得，门恒 false 会永久堵死本地 enrich（真机验收实证 gate tripped）。
            // 门只为护真实用户的电量/流量；debug=开发与验收载体，release 行为零变化。
            if (BuildConfig.DEBUG) {
                result.success(mapOf("charging" to true, "wifi" to true))
                android.util.Log.i(TAG, "gate check: DEBUG build bypass (charging=true wifi=true)")
                return@setMethodCallHandler
            }
            val bm = getSystemService(android.content.Context.BATTERY_SERVICE) as android.os.BatteryManager
            val charging = bm.isCharging
            val cm = getSystemService(android.content.Context.CONNECTIVITY_SERVICE) as android.net.ConnectivityManager
            val activeNetwork = cm.activeNetwork
            val networkCaps = activeNetwork?.let { cm.getNetworkCapabilities(it) }
            val wifi = networkCaps?.hasTransport(android.net.NetworkCapabilities.TRANSPORT_WIFI) == true ||
                       networkCaps?.hasTransport(android.net.NetworkCapabilities.TRANSPORT_ETHERNET) == true
            result.success(mapOf("charging" to charging, "wifi" to wifi))
            android.util.Log.i(TAG, "gate check: charging=$charging wifi=$wifi")
        }

        // T3：二次返回退出+忙碌收后台——原生侧 moveTaskToBack 通道。
        // T4：+startDataSync/stopDataSync 前台服务通道（同一 channel，不新建）。
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "app/task")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "moveTaskToBack" -> {
                        val moved = moveTaskToBack(true)
                        android.util.Log.i(TAG, "moveTaskToBack: $moved")
                        result.success(moved)
                    }
                    "startDataSync" -> {
                        try {
                            val intent = android.content.Intent(this, DataSyncService::class.java)
                            if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.O) {
                                startForegroundService(intent)
                            } else {
                                startService(intent)
                            }
                            android.util.Log.i(TAG, "[dataSync-service] startDataSync called")
                            result.success(true)
                        } catch (e: Exception) {
                            // 降级不崩：服务启动失败只记日志，不阻塞扫描。
                            android.util.Log.w(TAG, "[dataSync-service] start failed: ${e.message}")
                            result.success(false)
                        }
                    }
                    "stopDataSync" -> {
                        try {
                            val intent = android.content.Intent(this, DataSyncService::class.java)
                            stopService(intent)
                            android.util.Log.i(TAG, "[dataSync-service] stopDataSync called")
                            result.success(true)
                        } catch (e: Exception) {
                            android.util.Log.w(TAG, "[dataSync-service] stop failed: ${e.message}")
                            result.success(false)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun dispatchPending() {
        val cmd = pendingCmd ?: return
        val engine: FlutterEngine = flutterEngine ?: run {
            // Engine not ready yet: retry on next frame-ish tick.
            android.os.Handler(android.os.Looper.getMainLooper())
                .postDelayed({ dispatchPending() }, 1500)
            return
        }
        val channel = MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL)
        when (cmd) {
            "agentprobe" -> channel.invokeMethod("debugAgentProbe", pendingQuery)
            "disambig" -> channel.invokeMethod("debugDisambig", pendingQuery)
            "vectorize" -> channel.invokeMethod("debugVectorize", pendingKey)
            "ocr" -> {
                val args = hashMapOf(
                    "limit" to pendingQuery, // reuse query extra as limit for ocr
                )
                channel.invokeMethod("debugOcr", args)
            }
            "ocrreset" -> channel.invokeMethod("debugOcrReset", null)
            "ocrvec" -> {
                val args = hashMapOf(
                    "key" to pendingKey,
                    "limit" to pendingQuery, // reuse debug_query as limit
                )
                channel.invokeMethod("debugOcrVec", args)
            }
            "cluster" -> channel.invokeMethod("debugCluster",
                hashMapOf("budget" to (pendingQuery == "budget")))
            "modality" -> channel.invokeMethod("debugModality", null)
            "naming" -> channel.invokeMethod("debugNaming", null)
            "pipeline" -> channel.invokeMethod("debugPipeline", null)
            "reenrich" -> channel.invokeMethod("debugReenrich", null)
            "reface" -> channel.invokeMethod("debugReface", null)
            "ocrdens" -> channel.invokeMethod("debugOcrDens", null)
            "dedupscan" -> channel.invokeMethod("debugDedup", null)
            "events" -> channel.invokeMethod("debugEvents", null)
            "evtidx" -> channel.invokeMethod("debugEvtidx", pendingKey)
            "evtquery" -> {
                val args = hashMapOf(
                    "query" to pendingQuery,
                    "key" to pendingKey,
                )
                channel.invokeMethod("debugEvtQuery", args)
            }
            "search" -> {
                val args = hashMapOf(
                    "query" to pendingQuery,
                    "key" to pendingKey,
                )
                channel.invokeMethod("debugSearch", args)
            }
            "diagnose" -> channel.invokeMethod("debugDiagnose", null)
            "ortpre" -> channel.invokeMethod("debugOrtPreproc", null)
            "ortload" -> channel.invokeMethod("debugOrtLoad", pendingQuery)
            "localdbinit" -> channel.invokeMethod("debugLocalDbInit", null)
            "eggtxt" -> channel.invokeMethod("debugEggTextEmbed", pendingQuery)
            "eggvis" -> channel.invokeMethod("debugEggVisionEmbed", pendingQuery)
            "localenrich" -> {
                val args = hashMapOf(
                    "limit" to pendingLimit
                )
                channel.invokeMethod("debugLocalEnrich", args)
            }
            "localocr" -> {
                val args = hashMapOf(
                    "limit" to pendingLimit
                )
                channel.invokeMethod("debugLocalOcr", args)
            }
            "localvecpurge" -> channel.invokeMethod("localvecpurge", null)
            "ortface" -> channel.invokeMethod("debugOrtFace", hashMapOf("query" to pendingQuery))
            "eyefix" -> channel.invokeMethod("debugEyefix", hashMapOf("before" to pendingQuery))
            "deduppre" -> channel.invokeMethod("debugDedupPre", null)
            "scan" -> channel.invokeMethod("debugScan", null)
            else -> {
                // 未知命令只告警：清掉待派发字段后直接返回，不落公共尾的「已派发」行
                android.util.Log.w(TAG, "unknown debug_cmd: $cmd")
                pendingCmd = null
                pendingKey = null
                pendingQuery = null
                return
            }
        }
        android.util.Log.i(TAG, "$cmd dispatched via launch intent")
        pendingCmd = null
        pendingKey = null
        pendingQuery = null
    }

    companion object {
        const val TAG = "album-debug"
        const val CHANNEL = "album/debug"
    }
}
