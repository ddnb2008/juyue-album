package com.huyphan.flutter_paddle_ocr

import ai.onnxruntime.OnnxTensor
import ai.onnxruntime.OrtEnvironment
import ai.onnxruntime.OrtSession
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.nio.FloatBuffer
import java.util.concurrent.Executor
import java.util.concurrent.Executors
import kotlin.math.max
import kotlin.math.roundToInt

/**
 * Face lane (2026-10-18): direct ORT Java API for SCRFD det_500m + ArcFace
 * w600k_mbf. Pixels→tensor→run ONLY lives here; all algorithm math (anchor
 * decode / NMS / Umeyama) is on the Dart side. Constants are verbatim ports
 * from insightface scrfd.py / arcface_onnx.py — do not tune here.
 */
class FaceOrtEngine : MethodChannel.MethodCallHandler {
    private val env: OrtEnvironment = OrtEnvironment.getEnvironment()
    private var detSession: OrtSession? = null
    private var recSession: OrtSession? = null
    private val detInputSize = 640
    private val worker: Executor = Executors.newSingleThreadExecutor()
    private val mainHandler = Handler(Looper.getMainLooper())

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        worker.execute {
            val outcome = runCatching {
                when (call.method) {
                    "init" -> handleInit(call)
                    "detect" -> handleDetect(call)
                    "embed" -> handleEmbed(call)
                    "dispose" -> handleDispose()
                    else -> throw IllegalArgumentException("unknown method ${call.method}")
                }
            }
            mainHandler.post {
                outcome
                    .onSuccess { result.success(it) }
                    .onFailure {
                        Log.e(TAG, "face ort call failed", it)
                        result.error("FACE_ORT_ERROR", it.message, it.stackTraceToString())
                    }
            }
        }
    }

    private fun handleInit(call: MethodCall): Any? {
        val detPath = call.argument<String>("detModelPath")
            ?: throw IllegalArgumentException("detModelPath is required")
        val recPath = call.argument<String>("recModelPath")
            ?: throw IllegalArgumentException("recModelPath is required")
        for (p in listOf(detPath, recPath)) {
            if (!File(p).exists()) throw IllegalArgumentException("model not found: $p")
        }
        detSession?.close()
        recSession?.close()
        detSession = env.createSession(detPath, OrtSession.SessionOptions())
        recSession = env.createSession(recPath, OrtSession.SessionOptions())
        return null
    }

    private fun handleDispose(): Any? {
        detSession?.close(); detSession = null
        recSession?.close(); recSession = null
        return null
    }

    /** Deterministic sample size shared by detect+embed (same file → same space). */
    private fun sampleSizeFor(w: Int, h: Int): Int {
        var s = 1
        while (max(w, h) / (s * 2) >= 1600) s *= 2
        return s
    }

    private fun decodeSampled(path: String): Triple<Bitmap, Int, Int> {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(path, bounds)
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0) {
            throw IllegalArgumentException("cannot decode $path")
        }
        val origW = bounds.outWidth
        val origH = bounds.outHeight
        val sample = sampleSizeFor(origW, origH)
        val opts = BitmapFactory.Options().apply { inSampleSize = sample }
        val bmp = BitmapFactory.decodeFile(path, opts)
            ?: throw IllegalArgumentException("cannot decode pixels $path")
        return Triple(bmp, origW, origH)
    }

    /** Letterbox to 640×640 (fit + zero-pad bottom/right); returns (canvas bitmap, detScale). */
    private fun letterbox640(src: Bitmap): Pair<Bitmap, Double> {
        val ratio = src.height.toDouble() / src.width.toDouble()
        val modelRatio = 1.0
        val newW: Int; val newH: Int
        if (ratio > modelRatio) { newH = detInputSize; newW = (newH / ratio).toInt() }
        else { newW = detInputSize; newH = (newW * ratio).toInt() }
        val resized = Bitmap.createScaledBitmap(src, newW, newH, true)
        val out = Bitmap.createBitmap(detInputSize, detInputSize, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(out) // zero-filled (transparent black)
        canvas.drawBitmap(resized, 0f, 0f, null)
        val detScale = newH.toDouble() / src.height.toDouble()
        return Pair(out, detScale)
    }

    /** ARGB bitmap → CHW float RGB tensor, (px - mean) / std. */
    private fun toChwFloat(bmp: Bitmap, mean: Double, std: Double): FloatArray {
        val w = bmp.width; val h = bmp.height
        val px = IntArray(w * h)
        bmp.getPixels(px, 0, w, 0, 0, w, h)
        val n = w * h
        val r = FloatArray(n); val g = FloatArray(n); val b = FloatArray(n)
        for (i in 0 until n) {
            val c = px[i]
            r[i] = (((c shr 16) and 0xFF) - mean).toFloat() / std.toFloat()
            g[i] = (((c shr 8) and 0xFF) - mean).toFloat() / std.toFloat()
            b[i] = (((c) and 0xFF) - mean).toFloat() / std.toFloat()
        }
        val out = FloatArray(3 * n)
        System.arraycopy(r, 0, out, 0, n)
        System.arraycopy(g, 0, out, n, n)
        System.arraycopy(b, 0, out, 2 * n, n)
        return out
    }

    private fun handleDetect(call: MethodCall): Map<String, Any> {
        val session = detSession ?: throw IllegalStateException("face engine not initialized")
        val path = call.argument<String>("imagePath")
            ?: throw IllegalArgumentException("imagePath is required")
        val (decoded, origW, origH) = decodeSampled(path)
        val argb = if (decoded.config == Bitmap.Config.ARGB_8888) decoded
        else decoded.copy(Bitmap.Config.ARGB_8888, false).also { decoded.recycle() }
        try {
            val (det, detScale) = letterbox640(argb)
            try {
                // scrfd.py: input_mean=127.5, input_std=128.0, RGB (swapRB).
                val tensor = toChwFloat(det, 127.5, 128.0)
                val input = OnnxTensor.createTensor(
                    env, FloatBuffer.wrap(tensor), longArrayOf(1, 3, detInputSize.toLong(), detInputSize.toLong())
                )
                val res = session.run(mapOf(session.inputNames.iterator().next() to input))
                try {
                    val names = session.outputNames.toList()
                    check(names.size == 9) {
                        "det outputs ${names.size} != 9: $names"
                    }
                    val outs = ArrayList<FloatArray>(9)
                    for (name in names) {
                        val t = res.get(name).orElse(null) as OnnxTensor
                        val fb = t.floatBuffer
                        val arr = FloatArray(fb.remaining())
                        fb.get(arr)
                        outs.add(arr)
                    }
                    return mapOf(
                        "width" to argb.width,
                        "height" to argb.height,
                        "origWidth" to origW,
                        "origHeight" to origH,
                        "scale" to detScale,
                        "outs" to outs,
                    )
                } finally { res.close() }
            } finally { det.recycle() }
        } finally { argb.recycle() }
    }

    /** Invert 2×3 affine [a b tx; c d ty] (non-degenerate). */
    private fun invert2x3(m: DoubleArray): DoubleArray {
        val a = m[0]; val b = m[1]; val tx = m[2]
        val c = m[3]; val d = m[4]; val ty = m[5]
        val det = a * d - b * c
        if (det == 0.0) throw IllegalArgumentException("singular align matrix")
        val ia = d / det; val ib = -b / det; val ic = -c / det; val id = a / det
        return doubleArrayOf(ia, ib, -(ia * tx + ib * ty), ic, id, -(ic * tx + id * ty))
    }

    private fun handleEmbed(call: MethodCall): FloatArray {
        val session = recSession ?: throw IllegalStateException("face engine not initialized")
        val path = call.argument<String>("imagePath")
            ?: throw IllegalArgumentException("imagePath is required")
        val matrix = (call.argument<List<Double>>("matrix")
            ?: throw IllegalArgumentException("matrix is required"))
            .map { it.toDouble() }.toDoubleArray()
        if (matrix.size != 6) throw IllegalArgumentException("matrix must have 6 entries")
        val savePath = call.argument<String>("saveAlignedPath")
        val (decoded, _, _) = decodeSampled(path)
        val argb = if (decoded.config == Bitmap.Config.ARGB_8888) decoded
        else decoded.copy(Bitmap.Config.ARGB_8888, false).also { decoded.recycle() }
        try {
            val inv = invert2x3(matrix)
            val s = 112
            val px = IntArray(argb.width * argb.height)
            argb.getPixels(px, 0, argb.width, 0, 0, argb.width, argb.height)
            val bmpW = argb.width; val bmpH = argb.height
            val aligned = IntArray(s * s)
            val tensor = FloatArray(3 * s * s)
            for (y in 0 until s) {
                for (x in 0 until s) {
                    val sx = inv[0] * x + inv[1] * y + inv[2]
                    val sy = inv[3] * x + inv[4] * y + inv[5]
                    val (r, g, b) = bilinear(px, bmpW, bmpH, sx, sy)
                    val i = y * s + x
                    aligned[i] = (0xFF shl 24) or (r shl 16) or (g shl 8) or b
                    // arcface_onnx.py: mean=127.5, std=127.5, RGB.
                    tensor[i] = (r - 127.5).toFloat() / 127.5f
                    tensor[s * s + i] = (g - 127.5).toFloat() / 127.5f
                    tensor[2 * s * s + i] = (b - 127.5).toFloat() / 127.5f
                }
            }
            if (savePath != null) {
                val face = Bitmap.createBitmap(aligned, s, s, Bitmap.Config.ARGB_8888)
                File(savePath).outputStream().use { out ->
                    face.compress(Bitmap.CompressFormat.JPEG, 88, out)
                }
                face.recycle()
            }
            val input = OnnxTensor.createTensor(
                env, FloatBuffer.wrap(tensor), longArrayOf(1, 3, s.toLong(), s.toLong())
            )
            val res = session.run(mapOf(session.inputNames.iterator().next() to input))
            try {
                val outNames = session.outputNames.toList()
                check(outNames.size == 1) {
                    "embed outputs ${outNames.size} != 1: $outNames"
                }
                val t = res.get(outNames[0]).orElse(null) as OnnxTensor
                val fb = t.floatBuffer
                val out = FloatArray(fb.remaining())
                fb.get(out)
                return out
            } finally { res.close() }
        } finally { argb.recycle() }
    }

    /** Bilinear RGB sample; out-of-bounds → black (cv2 borderValue=0). */
    private fun bilinear(px: IntArray, w: Int, h: Int, x: Double, y: Double): Triple<Int, Int, Int> {
        if (x < 0 || y < 0 || x > w - 1 || y > h - 1) return Triple(0, 0, 0)
        val x0 = x.toInt().coerceIn(0, w - 1); val y0 = y.toInt().coerceIn(0, h - 1)
        val x1 = (x0 + 1).coerceAtMost(w - 1); val y1 = (y0 + 1).coerceAtMost(h - 1)
        val fx = x - x0; val fy = y - y0
        fun ch(c: Int, shift: Int): Double = ((c shr shift) and 0xFF).toDouble()
        fun mix(c00: Int, c10: Int, c01: Int, c11: Int, shift: Int): Int {
            val top = ch(c00, shift) * (1 - fx) + ch(c10, shift) * fx
            val bot = ch(c01, shift) * (1 - fx) + ch(c11, shift) * fx
            return (top * (1 - fy) + bot * fy).roundToInt().coerceIn(0, 255)
        }
        val c00 = px[y0 * w + x0]; val c10 = px[y0 * w + x1]
        val c01 = px[y1 * w + x0]; val c11 = px[y1 * w + x1]
        return Triple(mix(c00, c10, c01, c11, 16), mix(c00, c10, c01, c11, 8), mix(c00, c10, c01, c11, 0))
    }

    companion object { private const val TAG = "FaceOrtEngine" }
}
