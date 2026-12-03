package com.huyphan.flutter_paddle_ocr.ort

import ai.onnxruntime.OnnxTensor
import ai.onnxruntime.OrtEnvironment
import ai.onnxruntime.OrtSession
import ai.onnxruntime.OnnxJavaType
import android.util.Log
import java.io.File
import java.nio.FloatBuffer
import java.nio.IntBuffer
import java.nio.LongBuffer
import java.nio.ShortBuffer

/**
 * Generic ORT engine (2026-10-28 local-mode B0): multi-model session management.
 * Unlike FaceOrtEngine (fixed det+rec pair), this manages arbitrary models by handle.
 *
 * Contract: handle = session identity (Long); caller owns lifecycle (create→run→close).
 * Input/output names read at runtime from session metadata (never hardcode, 10-18 anchor).
 * Tensor data: LongArray/FloatArray/IntArray/ShortArray by dtype; shape encoded in calling convention.
 *
 * fp16 support (Task 10): float16 tensors flow as ShortArray/ShortBuffer.
 * Map feeds can specify "dtype" = "float16"|"float32"|"int64"|"int32" to disambiguate.
 */
object OrtEngine {
    private const val TAG = "OrtEngine"

    fun interface Logger {
        fun log(line: String)
    }

    private val env: OrtEnvironment = OrtEnvironment.getEnvironment()
    private val sessions = mutableMapOf<Long, OrtSession>()
    private var nextHandle = 1L

    @Synchronized
    fun createSession(modelPath: String, log: Logger): Long {
        val file = File(modelPath)
        if (!file.exists()) {
            throw IllegalArgumentException("model not found: $modelPath")
        }
        log.log("creating session for $modelPath")
        val opts = OrtSession.SessionOptions()
        // ORT 1.27 optimizer creates a broken ScatterElements node (node_scatter_add) for this graph; also arm64 lacks fp16 FastGelu kernels at higher opt levels
        opts.setOptimizationLevel(OrtSession.SessionOptions.OptLevel.BASIC_OPT)
        val session = env.createSession(modelPath, opts)
        val handle = nextHandle++
        sessions[handle] = session
        log.log("session created: handle=$handle, inputs=${session.inputNames}, outputs=${session.outputNames}")
        return handle
    }

    @Synchronized
    fun inputNames(handle: Long): List<String> {
        val session = sessions[handle]
            ?: throw IllegalStateException("no session for handle=$handle")
        return session.inputNames.toList()
    }

    @Synchronized
    fun outputNames(handle: Long): List<String> {
        val session = sessions[handle]
            ?: throw IllegalStateException("no session for handle=$handle")
        return session.outputNames.toList()
    }

    @Synchronized
    fun run(handle: Long, feeds: Map<String, Any>, outNames: List<String>): Map<String, Any> {
        val session = sessions[handle]
            ?: throw IllegalStateException("no session for handle=$handle")

        val tensorFeeds = feeds.mapValues { (name, value) ->
            toTensor(name, value)
        }

        val result = session.run(tensorFeeds, outNames.toSet())
        val output = mutableMapOf<String, Any>()

        for (name in outNames) {
            val tensor = result[name].orElseThrow {
                IllegalStateException("output '$name' not in result")
            } as OnnxTensor
            output[name] = fromTensor(tensor)
            tensor.close()
        }

        tensorFeeds.values.forEach { it.close() }
        result.close()

        return output
    }

    @Synchronized
    fun runWithShape(handle: Long, feeds: Map<String, Any>, outNames: List<String>): Map<String, Map<String, Any>> {
        val session = sessions[handle]
            ?: throw IllegalStateException("no session for handle=$handle")

        val tensorFeeds = feeds.mapValues { (name, value) ->
            toTensor(name, value)
        }

        val result = session.run(tensorFeeds, outNames.toSet())
        val output = mutableMapOf<String, Map<String, Any>>()

        for (name in outNames) {
            val tensor = result[name].orElseThrow {
                IllegalStateException("output '$name' not in result")
            } as OnnxTensor
            output[name] = fromTensorWithShape(tensor)
            tensor.close()
        }

        tensorFeeds.values.forEach { it.close() }
        result.close()

        return output
    }

    /**
     * Run with shape info, supporting fp16 tensors (Task 10).
     * fp16 inputs/outputs flow as ShortArray; float32 as FloatArray.
     * The dtype is detected from the ONNX tensor metadata for outputs,
     * and from the "dtype" field in Map feeds for inputs.
     */
    @Synchronized
    fun runWithShapeFp16(handle: Long, feeds: Map<String, Any>, outNames: List<String>): Map<String, Map<String, Any>> {
        val session = sessions[handle]
            ?: throw IllegalStateException("no session for handle=$handle")

        val tensorFeeds = feeds.mapValues { (name, value) ->
            toTensor(name, value)
        }

        val result = session.run(tensorFeeds, outNames.toSet())
        val output = mutableMapOf<String, Map<String, Any>>()

        for (name in outNames) {
            val tensor = result[name].orElseThrow {
                IllegalStateException("output '$name' not in result")
            } as OnnxTensor
            output[name] = fromTensorWithShapeTyped(tensor)
            tensor.close()
        }

        tensorFeeds.values.forEach { it.close() }
        result.close()

        return output
    }

    @Synchronized
    fun close(handle: Long) {
        sessions.remove(handle)?.close()
    }

    private fun toTensor(name: String, value: Any): OnnxTensor {
        return when (value) {
            is FloatArray -> {
                val buffer = FloatBuffer.wrap(value)
                val shape = longArrayOf(value.size.toLong())
                OnnxTensor.createTensor(env, buffer, shape)
            }
            is IntArray -> {
                val buffer = IntBuffer.wrap(value)
                val shape = longArrayOf(value.size.toLong())
                OnnxTensor.createTensor(env, buffer, shape)
            }
            is LongArray -> {
                val buffer = LongBuffer.wrap(value)
                val shape = longArrayOf(value.size.toLong())
                OnnxTensor.createTensor(env, buffer, shape)
            }
            is ShortArray -> {
                val buffer = ShortBuffer.wrap(value)
                val shape = longArrayOf(value.size.toLong())
                OnnxTensor.createTensor(env, buffer, shape)
            }
            is Map<*, *> -> {
                val data = value["data"]
                    ?: throw IllegalArgumentException("missing 'data' for '$name'")
                val shapeList = value["shape"] as? List<*>
                    ?: throw IllegalArgumentException("missing 'shape' for '$name'")
                val dtype = value["dtype"] as? String

                val shape = LongArray(shapeList.size) { (shapeList[it] as Number).toLong() }

                when (data) {
                    is FloatArray -> {
                        val buffer = FloatBuffer.wrap(data)
                        OnnxTensor.createTensor(env, buffer, shape)
                    }
                    is IntArray -> {
                        val buffer = IntBuffer.wrap(data)
                        OnnxTensor.createTensor(env, buffer, shape)
                    }
                    is LongArray -> {
                        val buffer = LongBuffer.wrap(data)
                        OnnxTensor.createTensor(env, buffer, shape)
                    }
                    is ShortArray -> {
                        // fp16 tensor (Task 10): ShortArray → fp16 OnnxTensor
                        // Must explicitly specify FLOAT16 type, otherwise it defaults to int16
                        val buffer = ShortBuffer.wrap(data)
                        OnnxTensor.createTensor(env, buffer, shape, OnnxJavaType.FLOAT16)
                    }
                    is List<*> -> {
                        // Handle empty tensors (e.g., video_features with shape [0, 512])
                        if (data.isEmpty()) {
                            if (shape.isNotEmpty() && shape[0] == 0L) {
                                // Create empty tensor with specified shape
                                val floatArray = FloatArray(0)
                                val buffer = FloatBuffer.wrap(floatArray)
                                return OnnxTensor.createTensor(env, buffer, shape)
                            }
                            throw IllegalArgumentException("empty data for '$name'")
                        }
                        // Check dtype field first to override type detection
                        when (dtype) {
                            "int64" -> {
                                val longArray = LongArray(data.size) { (data[it] as Number).toLong() }
                                val buffer = LongBuffer.wrap(longArray)
                                OnnxTensor.createTensor(env, buffer, shape)
                            }
                            "int32" -> {
                                val intArray = IntArray(data.size) { (data[it] as Number).toInt() }
                                val buffer = IntBuffer.wrap(intArray)
                                OnnxTensor.createTensor(env, buffer, shape)
                            }
                            "float32" -> {
                                val floatArray = FloatArray(data.size) { (data[it] as Number).toFloat() }
                                val buffer = FloatBuffer.wrap(floatArray)
                                OnnxTensor.createTensor(env, buffer, shape)
                            }
                            else -> {
                                // Auto-detect from element type
                                when (data[0]) {
                                    is Double, is Float -> {
                                        val floatArray = FloatArray(data.size) { (data[it] as Number).toFloat() }
                                        val buffer = FloatBuffer.wrap(floatArray)
                                        OnnxTensor.createTensor(env, buffer, shape)
                                    }
                                    is Int -> {
                                        val intArray = IntArray(data.size) { (data[it] as Number).toInt() }
                                        val buffer = IntBuffer.wrap(intArray)
                                        OnnxTensor.createTensor(env, buffer, shape)
                                    }
                                    is Long -> {
                                        val longArray = LongArray(data.size) { (data[it] as Number).toLong() }
                                        val buffer = LongBuffer.wrap(longArray)
                                        OnnxTensor.createTensor(env, buffer, shape)
                                    }
                                    else -> throw IllegalArgumentException("unsupported element type for '$name': ${data[0]!!::class}")
                                }
                            }
                        }
                    }
                    else -> throw IllegalArgumentException("unsupported data type for '$name': ${data::class}")
                }
            }
            is ArrayList<*> -> {
                if (value.isEmpty()) {
                    throw IllegalArgumentException("empty list for '$name'")
                }

                if (value[0] is ArrayList<*>) {
                    val flat = mutableListOf<Number>()
                    val shape = mutableListOf<Long>()
                    flattenNestedList(value, flat, shape)

                    if (flat.isEmpty()) {
                        throw IllegalArgumentException("empty nested list for '$name'")
                    }

                    when (flat[0]) {
                        is Double, is Float -> {
                            val floatArray = FloatArray(flat.size) { flat[it].toFloat() }
                            val buffer = FloatBuffer.wrap(floatArray)
                            OnnxTensor.createTensor(env, buffer, shape.toLongArray())
                        }
                        is Int -> {
                            val intArray = IntArray(flat.size) { flat[it].toInt() }
                            val buffer = IntBuffer.wrap(intArray)
                            OnnxTensor.createTensor(env, buffer, shape.toLongArray())
                        }
                        is Long -> {
                            val longArray = LongArray(flat.size) { flat[it].toLong() }
                            val buffer = LongBuffer.wrap(longArray)
                            OnnxTensor.createTensor(env, buffer, shape.toLongArray())
                        }
                        else -> throw IllegalArgumentException("unsupported element type for '$name': ${flat[0]!!::class}")
                    }
                } else {
                    when (value[0]) {
                        is Double, is Float -> {
                            val floatArray = FloatArray(value.size) { (value[it] as Number).toFloat() }
                            val buffer = FloatBuffer.wrap(floatArray)
                            val shape = longArrayOf(value.size.toLong())
                            OnnxTensor.createTensor(env, buffer, shape)
                        }
                        is Int -> {
                            val intArray = IntArray(value.size) { (value[it] as Number).toInt() }
                            val buffer = IntBuffer.wrap(intArray)
                            val shape = longArrayOf(value.size.toLong())
                            OnnxTensor.createTensor(env, buffer, shape)
                        }
                        is Long -> {
                            val longArray = LongArray(value.size) { (value[it] as Number).toLong() }
                            val buffer = LongBuffer.wrap(longArray)
                            val shape = longArrayOf(value.size.toLong())
                            OnnxTensor.createTensor(env, buffer, shape)
                        }
                        else -> throw IllegalArgumentException("unsupported element type for '$name': ${value[0]!!::class}")
                    }
                }
            }
            else -> throw IllegalArgumentException("unsupported type for '$name': ${value::class}")
        }
    }

    private fun flattenNestedList(list: List<*>, flat: MutableList<Number>, shape: MutableList<Long>) {
        if (list.isEmpty()) return

        shape.add(list.size.toLong())

        for (item in list) {
            if (item is ArrayList<*>) {
                flattenNestedList(item, flat, shape)
            } else if (item is Number) {
                flat.add(item)
            }
        }
    }

    private fun fromTensor(tensor: OnnxTensor): Any {
        val buffer = tensor.floatBuffer
        val flat = FloatArray(buffer.remaining())
        buffer.get(flat)
        return flat
    }

    private fun fromTensorWithShape(tensor: OnnxTensor): Map<String, Any> {
        val buffer = tensor.floatBuffer
        val flat = FloatArray(buffer.remaining())
        buffer.get(flat)
        val shape = tensor.info.shape.map { it }
        return mapOf("data" to flat, "shape" to shape)
    }

    /**
     * Extract tensor data with shape and type awareness (Task 10 fp16 support).
     * fp16 tensors → ShortArray; float32 → FloatArray; int64 → LongArray.
     */
    private fun fromTensorWithShapeTyped(tensor: OnnxTensor): Map<String, Any> {
        val shape = tensor.info.shape.map { it }
        val javaType = tensor.info.type

        return when (javaType) {
            OnnxJavaType.FLOAT16 -> {
                // For fp16, use shortBuffer to get the raw 16-bit values
                val shortBuffer = tensor.shortBuffer
                val flat = ShortArray(shortBuffer.remaining())
                shortBuffer.get(flat)
                mapOf("data" to flat, "shape" to shape, "dtype" to "float16")
            }
            OnnxJavaType.FLOAT -> {
                val buffer = tensor.floatBuffer
                val flat = FloatArray(buffer.remaining())
                buffer.get(flat)
                mapOf("data" to flat, "shape" to shape, "dtype" to "float32")
            }
            OnnxJavaType.INT64 -> {
                val buffer = tensor.longBuffer
                val flat = LongArray(buffer.remaining())
                buffer.get(flat)
                mapOf("data" to flat, "shape" to shape, "dtype" to "int64")
            }
            OnnxJavaType.INT32 -> {
                val buffer = tensor.intBuffer
                val flat = IntArray(buffer.remaining())
                buffer.get(flat)
                mapOf("data" to flat, "shape" to shape, "dtype" to "int32")
            }
            else -> {
                // Fallback: try float
                val buffer = tensor.floatBuffer
                val flat = FloatArray(buffer.remaining())
                buffer.get(flat)
                mapOf("data" to flat, "shape" to shape, "dtype" to "float32")
            }
        }
    }
}
