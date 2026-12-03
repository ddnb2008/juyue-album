package com.huyphan.flutter_paddle_ocr

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.os.Handler
import android.os.Looper
import android.util.Log
import com.baidu.paddle.lite.demo.ocr.OcrResultModel
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
import io.flutter.plugin.common.MethodChannel.Result
import java.io.File
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executor
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger

import com.huyphan.flutter_paddle_ocr.ort.OrtEngine

class FlutterPaddleOcrPlugin : FlutterPlugin, MethodCallHandler {
    /** Decode bitmap with bounds-probe + inSampleSize downsample (long edge ≤2560px).
     *  Mirrors FaceOrtEngine.decodeSampled idiom to prevent OOM on large images.
     *  Returns Triple<Bitmap, origW, origH> where origW/origH are the ORIGINAL dimensions.
     */
    private fun decodeSampledForVision(path: String): Triple<Bitmap, Int, Int> {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(path, bounds)
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0) {
            throw IllegalArgumentException("cannot decode $path")
        }
        val origW = bounds.outWidth
        val origH = bounds.outHeight
        // Compute power-of-2 sample size so long edge ≤ 2560px
        var sample = 1
        while (maxOf(origW, origH) / sample > 2560) sample *= 2
        val opts = BitmapFactory.Options().apply { inSampleSize = sample }
        val bmp = BitmapFactory.decodeFile(path, opts)
            ?: throw IllegalArgumentException("cannot decode pixels $path")
        return Triple(bmp, origW, origH)
    }

    // Helper: embed a single bitmap (or band) → 768-dim sentence_embedding
    // Extracted from eggVisionEmbed to support K-band slicing for long images.
    private fun embedBitmap(
        bitmap: Bitmap,
        visionHandle: Long,
        textHandle: Long,
        cfg: com.huyphan.flutter_paddle_ocr.ort.PreprocConfig
    ): FloatArray {
        val pixelValues = com.huyphan.flutter_paddle_ocr.ort.ImagePreprocess.toTensor(bitmap, cfg)
        val nPatches = pixelValues.size / 768

        val (targetH, targetW) = com.huyphan.flutter_paddle_ocr.ort.ImagePreprocess.calcTargetSize(bitmap.height, bitmap.width, cfg)
        val nH_input = targetH / cfg.patchSize
        val nW_input = targetW / cfg.patchSize
        val positionIds = LongArray(nPatches * 2)
        for (i in 0 until nPatches) {
            val row = i / nW_input
            val col = i % nW_input
            positionIds[i * 2] = col.toLong()
            positionIds[i * 2 + 1] = row.toLong()
        }

        // Vision encoder
        val visionFeeds = mapOf(
            "pixel_values" to mapOf(
                "data" to pixelValues.toList(),
                "shape" to listOf(1, nPatches, 768)
            ),
            "pixel_position_ids" to mapOf(
                "data" to positionIds.toList(),
                "shape" to listOf(1, nPatches, 2)
            )
        )
        val visionOutNames = OrtEngine.outputNames(visionHandle)
        val visionResult = OrtEngine.run(visionHandle, visionFeeds, visionOutNames)
        val rawFeatures = visionResult[visionOutNames.first()] as FloatArray
        val imageFeatures = rawFeatures.toList()
        val nOutputPatches = imageFeatures.size / 512

        // Text model
        val seqLen = 2 + nOutputPatches
        val inputIds = LongArray(seqLen).also { arr ->
            arr[0] = 2L
            for (p in 0 until nOutputPatches) arr[1 + p] = 258880L
            arr[seqLen - 1] = 1L
        }
        val attentionMask = LongArray(seqLen) { 1L }
        val textFeeds = mapOf(
            "input_ids" to mapOf(
                "data" to inputIds.toList(),
                "shape" to listOf(1, seqLen)
            ),
            "attention_mask" to mapOf(
                "data" to attentionMask.toList(),
                "shape" to listOf(1, seqLen)
            ),
            "image_features" to mapOf(
                "data" to imageFeatures,
                "shape" to listOf(nOutputPatches, 512)
            ),
            "video_features" to mapOf(
                "data" to emptyList<Float>(),
                "shape" to listOf(0, 512)
            ),
            "audio_features" to mapOf(
                "data" to emptyList<Float>(),
                "shape" to listOf(0, 512)
            )
        )
        val textOutNames = OrtEngine.outputNames(textHandle)
        val textResult = OrtEngine.run(textHandle, textFeeds, textOutNames)
        val sentenceEmbedding = textResult["sentence_embedding"] as FloatArray
        return sentenceEmbedding
    }

    private lateinit var channel: MethodChannel
    private lateinit var faceChannel: MethodChannel
    private lateinit var ortChannel: MethodChannel
    private val faceEngine = FaceOrtEngine()

    private val instances = ConcurrentHashMap<Int, PaddleOcrEngine>()
    private val nextId = AtomicInteger(1)
    // Cached ORT sessions for eggVisionEmbed (vision + text towers).
    // Lazy init on first call; invalidated when model path changes (space switch).
    // MethodChannel handlers run on Android main thread — calls are serialized, plain fields safe.
    private var cachedVisionHandle: Long? = null
    private var cachedVisionModelPath: String? = null
    private var cachedTextHandle: Long? = null
    private var cachedTextModelPath: String? = null
    // Fork 2026-09-11: upstream used a single-thread executor, serializing ALL
    // recognize calls across every engine instance — multi-instance pools gained
    // nothing (measured 3.6x SLOWER than one serial engine: double model memory
    // + queueing). Fixed pool sized to cores (>=4 cores -> 2 workers) lets
    // independent ORT sessions run truly concurrently.
    private val worker: Executor = Executors.newFixedThreadPool(
        if (Runtime.getRuntime().availableProcessors() >= 4) 2 else 1
    )
    private val mainHandler = Handler(Looper.getMainLooper())

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel = MethodChannel(binding.binaryMessenger, "flutter_paddle_ocr")
        channel.setMethodCallHandler(this)
        faceChannel = MethodChannel(binding.binaryMessenger, "flutter_paddle_ocr/ort")
        faceChannel.setMethodCallHandler(faceEngine)
        ortChannel = MethodChannel(binding.binaryMessenger, "flutter_paddle_ocr/ort_generic")
        ortChannel.setMethodCallHandler { call, result ->
            worker.execute {
                val outcome = runCatching {
                    when (call.method) {
                        "createSession" -> {
                            val path = call.requireArg<String>("modelPath")
                            OrtEngine.createSession(path, OrtEngine.Logger { line ->
                                android.util.Log.i("OrtEngine", line)
                            })
                        }
                        "inputNames" -> {
                            val handle = call.requireArg<Long>("handle")
                            OrtEngine.inputNames(handle)
                        }
                        "outputNames" -> {
                            val handle = call.requireArg<Long>("handle")
                            OrtEngine.outputNames(handle)
                        }
                        "run" -> {
                            val handle = call.requireArg<Long>("handle")
                            val feeds = call.requireArg<Map<String, Any>>("feeds")
                            val outNames = call.requireArg<List<String>>("outputNames")
                            OrtEngine.run(handle, feeds, outNames)
                        }
                        "runWithShapeFp16" -> {
                            val handle = call.requireArg<Long>("handle")
                            val feeds = call.requireArg<Map<String, Any>>("feeds")
                            val outNames = call.requireArg<List<String>>("outputNames")
                            OrtEngine.runWithShapeFp16(handle, feeds, outNames)
                        }
                        "close" -> {
                            val handle = call.requireArg<Long>("handle")
                            OrtEngine.close(handle)
                            null
                        }
                        "preprocessImage" -> {
                            val imagePath = call.requireArg<String>("imagePath")
                            val bitmap = decodeSampledForVision(imagePath).first
                            try {
                                android.util.Log.d("ortpre", "bitmap size=${bitmap.width}x${bitmap.height} config=${bitmap.config}")
                                val p0 = bitmap.getPixel(0, 0)
                                android.util.Log.d("ortpre", "pixel(0,0)=${android.graphics.Color.red(p0)},${android.graphics.Color.green(p0)},${android.graphics.Color.blue(p0)}")
                                val cfg = com.huyphan.flutter_paddle_ocr.ort.PreprocConfig()
                                val tensor = com.huyphan.flutter_paddle_ocr.ort.ImagePreprocess.toTensor(bitmap, cfg)
                                val checksum = com.huyphan.flutter_paddle_ocr.ort.ImagePreprocess.sha256(tensor)
                                val first16 = tensor.take(16)
                                // Task 9: return full tensor for vision encoder (not just first16)
                                mapOf(
                                    "shape" to listOf(1, tensor.size / 768, 768),
                                    "checksum" to checksum,
                                    "first16" to first16,
                                    "fullTensor" to tensor.toList(),
                                )
                            } finally {
                                bitmap.recycle()
                            }
                        }
                        "generateWithEmbeddings" -> {
                            val handle = call.requireArg<Long>("handle")
                            val embedHandle = call.requireArg<Long>("embedHandle")
                            val inputsEmbeds = call.requireArg<List<Number>>("inputsEmbeds")
                            val embedsShape = call.requireArg<List<Int>>("embedsShape")
                            val maxNewTokens = call.requireArg<Int>("maxNewTokens")
                            val stopIds = call.requireArg<List<Number>>("stopIds").map { it.toLong() }.toSet()

                            val embedsArray = inputsEmbeds.map { it.toFloat() }.toFloatArray()
                            val generated = com.huyphan.flutter_paddle_ocr.ort.GenerateLoop.generateWithEmbeddings(
                                sessionHandle = handle,
                                embedSessionHandle = embedHandle,
                                inputsEmbeds = embedsArray,
                                embedsShape = embedsShape,
                                maxNewTokens = maxNewTokens,
                                stopIds = stopIds,
                                log = com.huyphan.flutter_paddle_ocr.ort.GenerateLoop.Logger { line ->
                                    android.util.Log.i("GenerateLoop", line)
                                }
                            )
                            generated.toList()
                        }
                        "lfmPreprocess" -> {
                            val imagePath = call.requireArg<String>("imagePath")
                            val file = java.io.File(imagePath)
                            if (!file.exists()) {
                                throw IllegalArgumentException("Image not found: $imagePath")
                            }
                            val bytes = file.readBytes()
                            android.util.Log.d("ortlfmpre", "Loaded ${bytes.size} bytes from $imagePath")
                            val (pixels, mask, spatialShapes) = com.huyphan.flutter_paddle_ocr.ort.ImagePreprocess.lfmPreprocess(bytes)
                            val checksum = com.huyphan.flutter_paddle_ocr.ort.ImagePreprocess.sha256(pixels)
                            android.util.Log.d("ortlfmpre", "output shape=[1, ${pixels.size / 768}, 768] checksum=$checksum")
                            android.util.Log.d("ortlfmpre", "mask shape=[${mask.size}]")
                            android.util.Log.d("ortlfmpre", "spatialShapes=[${spatialShapes[0]}, ${spatialShapes[1]}]")
                            mapOf(
                                "pixels" to pixels.toList(),
                                "mask" to mask.toList(),
                                "spatialShapes" to spatialShapes.toList(),
                                "checksum" to checksum,
                                "shape" to listOf(1, pixels.size / 768, 768),
                            )
                        }
                        "eggVisionEmbed" -> {
                            val imagePath = call.requireArg<String>("imagePath")
                            val visionModelPath = call.requireArg<String>("visionModelPath")
                            val textModelPath = call.requireArg<String>("textModelPath")
                            val file = java.io.File(imagePath)
                            if (!file.exists()) {
                                throw IllegalArgumentException("Image not found: $imagePath")
                            }
                            val (bitmap, origW, origH) = decodeSampledForVision(imagePath)
                            try {
                                android.util.Log.d("eggvis", "bitmap size=${bitmap.width}x${bitmap.height} orig=${origW}x${origH}")
                                val cfg = com.huyphan.flutter_paddle_ocr.ort.PreprocConfig()

                                // Compute K for long-image slicing (K=ceil(long/short/2))
                                val longEdge = maxOf(bitmap.width, bitmap.height)
                                val shortEdge = minOf(bitmap.width, bitmap.height)
                                val k = if (shortEdge > 0) {
                                    kotlin.math.ceil(longEdge.toDouble() / shortEdge / 2.0).toInt()
                                } else 1
                                val kSafe = maxOf(1, k) // guard degenerate

                                // Diagnostic: log K and band dimensions for every call
                                val bandW = if (kSafe == 1) bitmap.width else if (bitmap.height > bitmap.width) bitmap.width else bitmap.width / kSafe
                                val bandH = if (kSafe == 1) bitmap.height else if (bitmap.height > bitmap.width) bitmap.height / kSafe else bitmap.height
                                android.util.Log.d("eggvis", "K=$kSafe band=${bandW}x${bandH} bitmap=${bitmap.width}x${bitmap.height}")

                                // Get or create cached sessions
                                val visionHandle = if (cachedVisionHandle != null && cachedVisionModelPath == visionModelPath) {
                                    cachedVisionHandle!!
                                } else {
                                    cachedVisionHandle?.let { OrtEngine.close(it) }
                                    cachedVisionHandle = null
                                    cachedVisionModelPath = null
                                    val newHandle = OrtEngine.createSession(visionModelPath, OrtEngine.Logger { line ->
                                        android.util.Log.i("OrtEngine", "vision: $line")
                                    })
                                    cachedVisionHandle = newHandle
                                    cachedVisionModelPath = visionModelPath
                                    newHandle
                                }
                                val textHandle = if (cachedTextHandle != null && cachedTextModelPath == textModelPath) {
                                    cachedTextHandle!!
                                } else {
                                    cachedTextHandle?.let { OrtEngine.close(it) }
                                    cachedTextHandle = null
                                    cachedTextModelPath = null
                                    val newHandle = OrtEngine.createSession(textModelPath, OrtEngine.Logger { line ->
                                        android.util.Log.i("OrtEngine", "text: $line")
                                    })
                                    cachedTextHandle = newHandle
                                    cachedTextModelPath = textModelPath
                                    newHandle
                                }

                                val sentenceEmbedding = if (kSafe == 1) {
                                    // K=1: single-pass, existing code path (口径不变锚)
                                    embedBitmap(bitmap, visionHandle, textHandle, cfg)
                                } else {
                                    // K>1: slice into K bands, embed each, mean + L2-normalize
                                    android.util.Log.d("eggvis", "slicing: ${bitmap.width}x${bitmap.height} K=$kSafe")
                                    val isTall = bitmap.height > bitmap.width
                                    val bandEmbeddings = mutableListOf<FloatArray>()

                                    for (i in 0 until kSafe) {
                                        val band = if (isTall) {
                                            // Tall image: horizontal bands stacked vertically
                                            val bandHeight = bitmap.height / kSafe
                                            val y = i * bandHeight
                                            val h = if (i == kSafe - 1) bitmap.height - y else bandHeight // last band gets remainder
                                            if (h <= 0) break // degenerate guard
                                            Bitmap.createBitmap(bitmap, 0, y, bitmap.width, h)
                                        } else {
                                            // Wide image: vertical strips side by side
                                            val bandWidth = bitmap.width / kSafe
                                            val x = i * bandWidth
                                            val w = if (i == kSafe - 1) bitmap.width - x else bandWidth // last band gets remainder
                                            if (w <= 0) break // degenerate guard
                                            Bitmap.createBitmap(bitmap, x, 0, w, bitmap.height)
                                        }
                                        try {
                                            val emb = embedBitmap(band, visionHandle, textHandle, cfg)
                                            bandEmbeddings.add(emb)
                                        } finally {
                                            band.recycle()
                                        }
                                    }

                                    // Mean of K embeddings
                                    val dim = bandEmbeddings[0].size
                                    val mean = FloatArray(dim)
                                    for (emb in bandEmbeddings) {
                                        for (d in 0 until dim) {
                                            mean[d] += emb[d]
                                        }
                                    }
                                    for (d in 0 until dim) {
                                        mean[d] /= bandEmbeddings.size
                                    }

                                    // L2-normalize
                                    var norm = 0.0f
                                    for (d in 0 until dim) {
                                        norm += mean[d] * mean[d]
                                    }
                                    norm = kotlin.math.sqrt(norm)
                                    if (norm > 0) {
                                        for (d in 0 until dim) {
                                            mean[d] /= norm
                                        }
                                    }
                                    mean
                                }

                                android.util.Log.d("eggvis", "sentence_embedding dim=${sentenceEmbedding.size}")
                                sentenceEmbedding.toList()
                            } finally {
                                bitmap.recycle()
                            }
                        }
                        else -> throw IllegalArgumentException("unknown method ${call.method}")
                    }
                }
                mainHandler.post {
                    outcome
                        .onSuccess { result.success(it) }
                        .onFailure { t ->
                            android.util.Log.e("OrtEngine", "ort call failed", t)
                            result.error("ORT_ERROR", t.message, t.stackTraceToString())
                        }
                }
            }
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        faceChannel.setMethodCallHandler(null)
        ortChannel.setMethodCallHandler(null)
        instances.values.forEach { it.dispose() }
        instances.clear()
        // Close cached vision/text sessions
        cachedVisionHandle?.let { OrtEngine.close(it) }
        cachedTextHandle?.let { OrtEngine.close(it) }
        cachedVisionHandle = null
        cachedTextHandle = null
    }

    override fun onMethodCall(call: MethodCall, result: Result) {
        when (call.method) {
            "create" -> runOnWorker(result) { handleCreate(call) }
            "recognize" -> runOnWorker(result) { handleRecognize(call) }
            "dispose" -> runOnWorker(result) { handleDispose(call) }
            else -> result.notImplemented()
        }
    }

    private fun handleCreate(call: MethodCall): Int {
        val detPath = call.requireArg<String>("detModelPath")
        val recPath = call.requireArg<String>("recModelPath")
        val clsPath = call.argument<String>("clsModelPath").orEmpty()
        val labelPath = call.requireArg<String>("labelPath")
        val cpuThreadNum = call.argument<Int>("cpuThreadNum") ?: 4
        val cpuPower = call.argument<String>("cpuPower") ?: "LITE_POWER_HIGH"
        val useOpenCL = call.argument<Boolean>("useOpenCL") == true
        val useSpaceChar = call.argument<Boolean>("useSpaceChar") != false
        val useDilation = call.argument<Boolean>("useDilation") == true
        val detDbThresh = call.argument<Double>("detDbThresh") ?: 0.3
        val detDbBoxThresh = call.argument<Double>("detDbBoxThresh") ?: 0.6
        val detDbUnclipRatio = call.argument<Double>("detDbUnclipRatio") ?: 1.5

        requireFile(detPath, "detModelPath")
        requireFile(recPath, "recModelPath")
        if (clsPath.isNotEmpty()) requireFile(clsPath, "clsModelPath")
        requireFile(labelPath, "labelPath")

        val engine = PaddleOcrEngine(
            detPath = detPath,
            recPath = recPath,
            clsPath = clsPath,
            labelPath = labelPath,
            cpuThreadNum = cpuThreadNum,
            cpuPower = cpuPower,
            useOpenCL = if (useOpenCL) 1 else 0,
            useSpaceChar = useSpaceChar,
            useDilation = if (useDilation) 1 else 0,
            detDbThresh = detDbThresh.toFloat(),
            detDbBoxThresh = detDbBoxThresh.toFloat(),
            detDbUnclipRatio = detDbUnclipRatio.toFloat(),
        )
        val id = nextId.getAndIncrement()
        instances[id] = engine
        return id
    }

    private fun handleRecognize(call: MethodCall): List<Map<String, Any?>> {
        val id = call.requireArg<Int>("instanceId")
        val engine = instances[id]
            ?: throw IllegalStateException("No engine for id=$id (was it disposed?)")
        val bytes = call.requireArg<ByteArray>("imageBytes")
        val maxSideLen = call.argument<Int>("maxSideLen") ?: 960
        val runDet = call.argument<Boolean>("runDetection") != false
        val runCls = call.argument<Boolean>("runClassification") == true
        val runRec = call.argument<Boolean>("runRecognition") != false

        val decoded = BitmapFactory.decodeByteArray(bytes, 0, bytes.size)
            ?: throw IllegalArgumentException("Failed to decode image bytes")
        // OCRPredictorNative reads via AndroidBitmap_lockPixels and expects ARGB_8888.
        // BitmapFactory usually returns exactly that, so the copy is only needed for
        // oddball sources (e.g. hardware bitmaps in HARDWARE config).
        val argb = if (decoded.config == Bitmap.Config.ARGB_8888) decoded
        else decoded.copy(Bitmap.Config.ARGB_8888, false).also { decoded.recycle() }

        try {
            return engine.recognize(argb, maxSideLen, runDet, runCls, runRec)
                .map { it.toMap() }
        } finally {
            argb.recycle()
        }
    }

    private fun handleDispose(call: MethodCall): Any? {
        val id = call.requireArg<Int>("instanceId")
        instances.remove(id)?.dispose()
        // 2026-09-11 fork 修复：显式返回 null——函数体隐式 Unit 会被
        // StandardMessageCodec 当Unsupported value 直接 FATAL（autotune
        // 高频 dispose 首次触发；上游同样有此雷）。
        return null
    }

    private fun runOnWorker(result: Result, block: () -> Any?) {
        worker.execute {
            val outcome = runCatching(block)
            mainHandler.post {
                outcome
                    .onSuccess { result.success(it) }
                    .onFailure { t ->
                        Log.e(TAG, "method call failed", t)
                        result.error(t.errorCode(), t.message, t.stackTraceToString())
                    }
            }
        }
    }

    private fun Throwable.errorCode(): String = when (this) {
        is IllegalArgumentException -> "ARG"
        is IllegalStateException -> "STATE"
        else -> "PADDLE_OCR_ERROR"
    }

    private inline fun <reified T> MethodCall.requireArg(name: String): T =
        argument<T>(name) ?: throw IllegalArgumentException("$name is required")

    private fun requireFile(path: String, name: String) {
        if (!File(path).exists()) {
            throw IllegalArgumentException("$name not found: $path")
        }
    }

    private fun OcrResultModel.toMap(): Map<String, Any?> = mapOf(
        "text" to (label ?: ""),
        "confidence" to confidence.toDouble(),
        "points" to points.map { listOf(it.x, it.y) },
        // cls_idx from native is -1 when classification was skipped.
        "isUpsideDown" to if (clsIdx < 0) null else (clsIdx.toInt() == 1),
        "angleConfidence" to if (clsIdx < 0) null else clsConfidence.toDouble(),
    )

    companion object {
        private const val TAG = "FlutterPaddleOcr"
    }
}
