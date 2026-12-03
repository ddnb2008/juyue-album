package com.huyphan.flutter_paddle_ocr.ort

import android.graphics.Bitmap
import android.graphics.Color
import android.util.Log
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.max

data class PreprocConfig(
    val patchSize: Int = 16,
    val maxSoftTokens: Int = 280,
    val poolKernelSize: Int = 3,
    val rescaleFactor: Float = 1.0f / 255.0f,
)

/**
 * Pillow 11.1.0 uint8 resize algorithm port.
 *
 * Key differences from float bicubic:
 * - Fixed-point integer arithmetic (PRECISION_BITS = 22)
 * - Two-pass: horizontal then vertical
 * - Precomputed coefficients with boundary handling
 * - clip8 lookup table for final quantization
 *
 * This is a mechanical translation of src/libImaging/Resample.c
 */
object ImagePreprocess {
    // PRECISION_BITS = 32 - 8 - 2 = 22
    private val PRECISION_BITS = 22

    // clip8 lookup table: _clip8_lookups[1280] from Pillow's Resample.c
    // clip8_lookups = &_clip8_lookups[640] (offset pointer)
    // clip8(in) = _clip8_lookups[640 + (in >> PRECISION_BITS)]
    // [0..639] = 0 (underflow saturation)
    // [640..895] = 0..255 (identity)
    // [896..1279] = 255 (overflow saturation)
    private val clip8Lookups: IntArray = IntArray(1280).apply {
        // 0-639: 0 (default for IntArray)
        // 640-895: 0-255
        for (i in 0 until 256) {
            this[640 + i] = i
        }
        // 896-1279: 255
        for (i in 896 until 1280) {
            this[i] = 255
        }
    }

    private fun clip8(value: Int): Int {
        // Shift right by PRECISION_BITS (arithmetic), then lookup
        val shifted = value.div(1 shl PRECISION_BITS)
        // Clamp to lookup table range
        val idx = (shifted + 640).coerceIn(0, 1279)
        return clip8Lookups[idx]
    }

    fun calcTargetSize(
        origH: Int,
        origW: Int,
        cfg: PreprocConfig = PreprocConfig()
    ): Pair<Int, Int> {
        val targetAspect = origW.toFloat() / max(origH, 1).toFloat()
        var bestH = 0
        var bestW = 0
        var bestDiff = Float.MAX_VALUE
        for (nH in 1..cfg.maxSoftTokens) {
            if (cfg.maxSoftTokens % nH == 0) {
                val nW = cfg.maxSoftTokens / nH
                val imgH = nH * cfg.poolKernelSize * cfg.patchSize
                val imgW = nW * cfg.poolKernelSize * cfg.patchSize
                val aspect = imgW.toFloat() / max(imgH, 1).toFloat()
                val diff = abs(aspect - targetAspect)
                if (diff < bestDiff) {
                    bestDiff = diff
                    bestH = imgH
                    bestW = imgW
                }
            }
        }
        return Pair(bestH, bestW)
    }

    /**
     * Bicubic filter kernel (matches PIL's bicubic_filter)
     * a = -0.5
     */
    private fun bicubicFilter(x: Double): Double {
        var ax = abs(x)
        return when {
            ax < 1.0 -> ((-0.5 + 2.0) * ax - (-0.5 + 3.0)) * ax * ax + 1.0
            ax < 2.0 -> (((ax - 5.0) * ax + 8.0) * ax - 4.0) * (-0.5)
            else -> 0.0
        }
    }

    /**
     * Bilinear filter kernel (matches PIL's bilinear_filter)
     * support = 1.0, |x| < 1 → 1 − |x|, else 0
     */
    private fun bilinearFilter(x: Double): Double {
        val ax = abs(x)
        return if (ax < 1.0) 1.0 - ax else 0.0
    }

    /**
     * Precompute filter coefficients (matches PIL's precompute_coeffs)
     * Returns: Triple(ksize, bounds, coeffs)
     * - ksize: max number of coefficients per output pixel
     * - bounds: IntArray of size outSize*2, [xmin, xmax] for each output pixel
     * - coeffs: DoubleArray of size outSize*ksize, filter weights
     */
    private fun precomputeCoeffs(
        inSize: Int,
        in0: Double,
        in1: Double,
        outSize: Int,
        filterSupport: Double,
        filterFunc: (Double) -> Double
    ): Triple<Int, IntArray, DoubleArray> {
        val scale = (in1 - in0) / outSize
        var filterScale = scale
        if (filterScale < 1.0) {
            filterScale = 1.0
        }

        // Determine support size (length of resampling filter)
        val support = filterSupport * filterScale

        // Maximum number of coeffs
        val ksize = ceil(support).toInt() * 2 + 1

        // Allocate coefficient buffer
        val kk = DoubleArray(outSize * ksize)
        val bounds = IntArray(outSize * 2)

        for (xx in 0 until outSize) {
            val center = in0 + (xx + 0.5) * scale
            var ww = 0.0
            val ss = 1.0 / filterScale

            // Round the value
            var xmin = (center - support + 0.5).toInt()
            if (xmin < 0) xmin = 0

            // Round the value
            var xmax = (center + support + 0.5).toInt()
            if (xmax > inSize) xmax = inSize
            xmax -= xmin

            val kOffset = xx * ksize
            for (x in 0 until xmax) {
                val w = filterFunc((x + xmin - center + 0.5) * ss)
                kk[kOffset + x] = w
                ww += w
            }

            // Normalize coefficients
            for (x in 0 until xmax) {
                if (ww != 0.0) {
                    kk[kOffset + x] /= ww
                }
            }

            // Remaining values stay 0
            bounds[xx * 2] = xmin
            bounds[xx * 2 + 1] = xmax
        }

        return Triple(ksize, bounds, kk)
    }

    /**
     * Normalize coefficients to fixed-point integers (matches PIL's normalize_coeffs_8bpc)
     */
    private fun normalizeCoeffs8bpc(outSize: Int, ksize: Int, prekk: DoubleArray): IntArray {
        val kk = IntArray(outSize * ksize)
        for (x in 0 until outSize * ksize) {
            if (prekk[x] < 0) {
                kk[x] = (-0.5 + prekk[x] * (1 shl PRECISION_BITS)).toInt()
            } else {
                kk[x] = (0.5 + prekk[x] * (1 shl PRECISION_BITS)).toInt()
            }
        }
        return kk
    }

    /**
     * Horizontal resampling pass (matches PIL's ImagingResampleHorizontal_8bpc for 3-band RGB)
     */
    private fun resampleHorizontal8bpc(
        srcPixels: IntArray,  // RGB packed as Int (R in low byte)
        srcW: Int,
        srcH: Int,
        dstW: Int,
        dstH: Int,
        ksize: Int,
        bounds: IntArray,
        prekk: DoubleArray
    ): IntArray {
        val kk = normalizeCoeffs8bpc(dstW, ksize, prekk)
        val dstPixels = IntArray(dstW * srcH * 3)

        for (yy in 0 until srcH) {
            for (xx in 0 until dstW) {
                val xmin = bounds[xx * 2]
                val xmax = bounds[xx * 2 + 1]
                val kOffset = xx * ksize

                // Initialize with rounding bias
                var ss0 = 1 shl (PRECISION_BITS - 1)
                var ss1 = 1 shl (PRECISION_BITS - 1)
                var ss2 = 1 shl (PRECISION_BITS - 1)

                for (x in 0 until xmax) {
                    val srcIdx = (yy * srcW + (x + xmin)) * 3
                    val k = kk[kOffset + x]
                    ss0 += (srcPixels[srcIdx] and 0xFF) * k
                    ss1 += (srcPixels[srcIdx + 1] and 0xFF) * k
                    ss2 += (srcPixels[srcIdx + 2] and 0xFF) * k
                }

                val dstIdx = (yy * dstW + xx) * 3
                dstPixels[dstIdx] = clip8(ss0)
                dstPixels[dstIdx + 1] = clip8(ss1)
                dstPixels[dstIdx + 2] = clip8(ss2)
            }
        }

        return dstPixels
    }

    /**
     * Vertical resampling pass (matches PIL's ImagingResampleVertical_8bpc for 3-band RGB)
     */
    private fun resampleVertical8bpc(
        srcPixels: IntArray,  // RGB packed as Int
        srcW: Int,
        srcH: Int,
        dstW: Int,
        dstH: Int,
        ksize: Int,
        bounds: IntArray,
        prekk: DoubleArray
    ): IntArray {
        val kk = normalizeCoeffs8bpc(dstH, ksize, prekk)
        val dstPixels = IntArray(dstW * dstH * 3)

        for (yy in 0 until dstH) {
            val kOffset = yy * ksize
            val ymin = bounds[yy * 2]
            val ymax = bounds[yy * 2 + 1]

            for (xx in 0 until dstW) {
                // Initialize with rounding bias
                var ss0 = 1 shl (PRECISION_BITS - 1)
                var ss1 = 1 shl (PRECISION_BITS - 1)
                var ss2 = 1 shl (PRECISION_BITS - 1)

                for (y in 0 until ymax) {
                    val srcIdx = ((y + ymin) * srcW + xx) * 3
                    val k = kk[kOffset + y]
                    ss0 += (srcPixels[srcIdx] and 0xFF) * k
                    ss1 += (srcPixels[srcIdx + 1] and 0xFF) * k
                    ss2 += (srcPixels[srcIdx + 2] and 0xFF) * k
                }

                val dstIdx = (yy * dstW + xx) * 3
                dstPixels[dstIdx] = clip8(ss0)
                dstPixels[dstIdx + 1] = clip8(ss1)
                dstPixels[dstIdx + 2] = clip8(ss2)
            }
        }

        return dstPixels
    }

    /**
     * Resize bitmap using Pillow's exact uint8 bicubic algorithm
     * Two-pass: horizontal then vertical
     */
    private fun resizeBicubic(src: Bitmap, dstW: Int, dstH: Int): Bitmap {
        val srcW = src.width
        val srcH = src.height

        // Extract pixels as RGB triplets
        val argbPixels = IntArray(srcW * srcH)
        src.getPixels(argbPixels, 0, srcW, 0, 0, srcW, srcH)

        val srcPixels = IntArray(srcW * srcH * 3)
        for (i in 0 until srcW * srcH) {
            val argb = argbPixels[i]
            srcPixels[i * 3] = Color.red(argb)
            srcPixels[i * 3 + 1] = Color.green(argb)
            srcPixels[i * 3 + 2] = Color.blue(argb)
        }

        // Bicubic filter support = 2.0
        val filterSupport = 2.0

        // Horizontal pass
        val (ksizeH, boundsH, coeffsH) = precomputeCoeffs(srcW, 0.0, srcW.toDouble(), dstW, filterSupport, ::bicubicFilter)
        val tempPixels = resampleHorizontal8bpc(srcPixels, srcW, srcH, dstW, srcH, ksizeH, boundsH, coeffsH)

        // Vertical pass
        val (ksizeV, boundsV, coeffsV) = precomputeCoeffs(srcH, 0.0, srcH.toDouble(), dstH, filterSupport, ::bicubicFilter)
        val dstPixels = resampleVertical8bpc(tempPixels, dstW, srcH, dstW, dstH, ksizeV, boundsV, coeffsV)

        // Convert back to Bitmap
        val dst = Bitmap.createBitmap(dstW, dstH, Bitmap.Config.ARGB_8888)
        val argbDst = IntArray(dstW * dstH)
        for (i in 0 until dstW * dstH) {
            val r = dstPixels[i * 3]
            val g = dstPixels[i * 3 + 1]
            val b = dstPixels[i * 3 + 2]
            argbDst[i] = Color.rgb(r, g, b)
        }
        dst.setPixels(argbDst, 0, dstW, 0, 0, dstW, dstH)

        return dst
    }

    /**
     * Resize bitmap using Pillow's exact uint8 bilinear algorithm
     * Two-pass: horizontal then vertical
     * Bilinear filter support = 1.0
     */
    private fun resizeBilinear(src: Bitmap, dstW: Int, dstH: Int): Bitmap {
        val srcW = src.width
        val srcH = src.height

        // Extract pixels as RGB triplets
        val argbPixels = IntArray(srcW * srcH)
        src.getPixels(argbPixels, 0, srcW, 0, 0, srcW, srcH)

        val srcPixels = IntArray(srcW * srcH * 3)
        for (i in 0 until srcW * srcH) {
            val argb = argbPixels[i]
            srcPixels[i * 3] = Color.red(argb)
            srcPixels[i * 3 + 1] = Color.green(argb)
            srcPixels[i * 3 + 2] = Color.blue(argb)
        }

        // Bilinear filter support = 1.0
        val filterSupport = 1.0

        // Horizontal pass
        val (ksizeH, boundsH, coeffsH) = precomputeCoeffs(srcW, 0.0, srcW.toDouble(), dstW, filterSupport, ::bilinearFilter)
        val tempPixels = resampleHorizontal8bpc(srcPixels, srcW, srcH, dstW, srcH, ksizeH, boundsH, coeffsH)

        // Vertical pass
        val (ksizeV, boundsV, coeffsV) = precomputeCoeffs(srcH, 0.0, srcH.toDouble(), dstH, filterSupport, ::bilinearFilter)
        val dstPixels = resampleVertical8bpc(tempPixels, dstW, srcH, dstW, dstH, ksizeV, boundsV, coeffsV)

        // Convert back to Bitmap
        val dst = Bitmap.createBitmap(dstW, dstH, Bitmap.Config.ARGB_8888)
        val argbDst = IntArray(dstW * dstH)
        for (i in 0 until dstW * dstH) {
            val r = dstPixels[i * 3]
            val g = dstPixels[i * 3 + 1]
            val b = dstPixels[i * 3 + 2]
            argbDst[i] = Color.rgb(r, g, b)
        }
        dst.setPixels(argbDst, 0, dstW, 0, 0, dstW, dstH)

        return dst
    }

    fun toTensor(bitmap: Bitmap, cfg: PreprocConfig = PreprocConfig()): FloatArray {
        val origW = bitmap.width
        val origH = bitmap.height

        val (targetH, targetW) = calcTargetSize(origH, origW, cfg)
        Log.d("ImagePreprocess", "Target size: ${targetW}x${targetH}")

        // Use Pillow's exact uint8 bicubic algorithm
        val resized = resizeBicubic(bitmap, targetW, targetH)

        val pixels = FloatArray(targetH * targetW * 3)
        for (y in 0 until targetH) {
            for (x in 0 until targetW) {
                val pixel = resized.getPixel(x, y)
                val r = Color.red(pixel) * cfg.rescaleFactor
                val g = Color.green(pixel) * cfg.rescaleFactor
                val b = Color.blue(pixel) * cfg.rescaleFactor
                val idx = (y * targetW + x) * 3
                pixels[idx] = r
                pixels[idx + 1] = g
                pixels[idx + 2] = b
            }
        }
        resized.recycle()

        val nPatchesH = targetH / cfg.patchSize
        val nPatchesW = targetW / cfg.patchSize
        val nPatches = nPatchesH * nPatchesW
        val patchDim = 3 * cfg.patchSize * cfg.patchSize

        val output = FloatArray(1 * nPatches * patchDim)

        // Patchify: [H, W, C] -> [n_patches, p_h, p_w, 3]
        // Official Gemma4ImageProcessor order: for each patch, iterate py -> px -> c (channel innermost)
        for (ph in 0 until nPatchesH) {
            for (pw in 0 until nPatchesW) {
                val patchIdx = ph * nPatchesW + pw
                for (py in 0 until cfg.patchSize) {
                    for (px in 0 until cfg.patchSize) {
                        for (c in 0 until 3) {
                            val srcY = ph * cfg.patchSize + py
                            val srcX = pw * cfg.patchSize + px
                            val srcIdx = (srcY * targetW + srcX) * 3 + c
                            val dstIdx = patchIdx * patchDim +
                                        py * (cfg.patchSize * 3) +
                                        px * 3 + c
                            output[dstIdx] = pixels[srcIdx]
                        }
                    }
                }
            }
        }

        return output
    }

    /**
     * LFM vision encoder preprocessing.
     *
     * Pipeline (python reference: lfm_preproc.py):
     * 1. Decode PNG → RGB bitmap
     * 2. Pillow BILINEAR resize to 512×512
     * 3. uint8 → fp32 × 1/255 (rescale)
     * 4. Normalize: (x − 0.5) / 0.5 (LFM uses mean=0.5, std=0.5)
     * 5. CHW → 16×16 patchify: [3,H,W]→[nH,nW,3,16,16]→[1024,768]
     * 6. mask=ones(1024) int64; spatialShapes=[32,32] int64
     *
     * Returns: Triple(pixels, mask, spatialShapes)
     * - pixels: FloatArray(1024×768) = [1,1024,768] C-order fp32 little-endian
     * - mask: LongArray(1024) = attention mask (all ones)
     * - spatialShapes: LongArray(2) = [32,32] (grid dimensions in patches)
     */
    fun lfmPreprocess(bytes: ByteArray): Triple<FloatArray, LongArray, LongArray> {
        // Step 1: Decode PNG → RGB bitmap
        val bitmap = android.graphics.BitmapFactory.decodeByteArray(bytes, 0, bytes.size)
            ?: throw IllegalArgumentException("Failed to decode image bytes")

        try {
            val origW = bitmap.width
            val origH = bitmap.height
            Log.d("lfmPreprocess", "Original size: ${origW}x${origH}")

            // Step 2: Pillow BILINEAR resize to 512×512
            val targetSize = 512
            val resized = resizeBilinear(bitmap, targetSize, targetSize)

            // Step 3: uint8 → fp32 × 1/255 (rescale)
            val pixels = FloatArray(targetSize * targetSize * 3)
            for (y in 0 until targetSize) {
                for (x in 0 until targetSize) {
                    val pixel = resized.getPixel(x, y)
                    val r = Color.red(pixel) / 255.0f
                    val g = Color.green(pixel) / 255.0f
                    val b = Color.blue(pixel) / 255.0f
                    val idx = (y * targetSize + x) * 3
                    pixels[idx] = r
                    pixels[idx + 1] = g
                    pixels[idx + 2] = b
                }
            }
            resized.recycle()

            // Step 4: Normalize: (x − 0.5) / 0.5
            for (i in pixels.indices) {
                pixels[i] = (pixels[i] - 0.5f) / 0.5f
            }

            // Step 5: CHW → 16×16 patchify
            val patchSize = 16
            val nPatchesH = targetSize / patchSize  // 32
            val nPatchesW = targetSize / patchSize  // 32
            val nPatches = nPatchesH * nPatchesW    // 1024
            val patchDim = 3 * patchSize * patchSize // 768

            val output = FloatArray(nPatches * patchDim)

            // Patchify: [H, W, C] -> [n_patches, patch_size, patch_size, C]
            // Python reference order: for each patch, iterate py -> px -> c (channel-LAST)
            for (ph in 0 until nPatchesH) {
                for (pw in 0 until nPatchesW) {
                    val patchIdx = ph * nPatchesW + pw
                    for (py in 0 until patchSize) {
                        for (px in 0 until patchSize) {
                            for (c in 0 until 3) {
                                val srcY = ph * patchSize + py
                                val srcX = pw * patchSize + px
                                val srcIdx = (srcY * targetSize + srcX) * 3 + c
                                val dstIdx = patchIdx * patchDim +
                                            (py * patchSize + px) * 3 + c
                                output[dstIdx] = pixels[srcIdx]
                            }
                        }
                    }
                }
            }

            // Step 6: mask=ones(1024) int64; spatialShapes=[32,32] int64
            val mask = LongArray(nPatches) { 1L }
            val spatialShapes = longArrayOf(nPatchesH.toLong(), nPatchesW.toLong())

            Log.d("lfmPreprocess", "Output shape: [1, $nPatches, $patchDim]")
            Log.d("lfmPreprocess", "Mask shape: [${mask.size}]")
            Log.d("lfmPreprocess", "Spatial shapes: [${spatialShapes[0]}, ${spatialShapes[1]}]")

            return Triple(output, mask, spatialShapes)
        } finally {
            if (!bitmap.isRecycled) {
                bitmap.recycle()
            }
        }
    }

    fun sha256(data: FloatArray): String {
        val buf = java.nio.ByteBuffer.allocate(data.size * 4)
        buf.order(java.nio.ByteOrder.LITTLE_ENDIAN)
        for (v in data) {
            buf.putFloat(v)
        }
        val md = java.security.MessageDigest.getInstance("SHA-256")
        val digest = md.digest(buf.array())
        return digest.joinToString("") { "%02x".format(it) }
    }
}
