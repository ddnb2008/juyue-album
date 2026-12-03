package com.huyphan.flutter_paddle_ocr.ort

import android.util.Log

/**
 * KV-cache greedy generation loop for LFM decoder (2026-10-28 local-mode B0 Task 10).
 *
 * Real interface (controller onnx-inspected, 25 inputs):
 * - inputs_embeds: float32 [1, seq, 1024]
 * - attention_mask: int64 [1, total_len] (all 1s, length = accumulated seq len)
 * - num_logits_to_keep: int64 scalar (rank 0), always 1
 * - past_conv.{0,1,3,4,6,7,9,11,13,15}: fp16 [1, 1024, 3] (10 conv states, initial zero)
 * - past_key_values.{2,5,8,10,12,14}.key/.value: fp16 [1, 8, past_seq, 64] (6 pairs = 12 KV)
 *
 * 23 outputs: logits [1,1,vocab] + present_conv.{same 10} fp16 + present.{2,5,8,10,12,14}.key/.value fp16
 * State relay: present_conv.N → past_conv.N; present.N.key → past_key_values.N.key (1:1 mapping)
 *
 * fp16 data flows as ShortArray (zero conversion); initial states = zero short[].
 * Vocab size read from logits shape at runtime (never hardcoded).
 */
object GenerateLoop {
    private const val TAG = "GenerateLoop"

    fun interface Logger {
        fun log(line: String)
    }

    // Conv state indices (from brief table)
    private val CONV_INDICES = intArrayOf(0, 1, 3, 4, 6, 7, 9, 11, 13, 15)
    // KV layer indices (from brief table)
    private val KV_INDICES = intArrayOf(2, 5, 8, 10, 12, 14)

    /**
     * Greedy generation with pre-computed embeddings (LFM vision-language chain).
     *
     * @param sessionHandle ORT session handle for decoder
     * @param embedSessionHandle ORT session handle for embedding model
     * @param inputsEmbeds pre-computed embeddings [1, seq_len, 1024] (float32)
     * @param embedsShape shape of inputsEmbeds as List<Int>
     * @param maxNewTokens max tokens to generate
     * @param stopIds token IDs that signal end of generation
     * @param log logger for debug output
     * @return list of generated token IDs (excluding prompt)
     */
    fun generateWithEmbeddings(
        sessionHandle: Long,
        embedSessionHandle: Long,
        inputsEmbeds: FloatArray,
        embedsShape: List<Int>,
        maxNewTokens: Int,
        stopIds: Set<Long>,
        log: Logger
    ): LongArray {
        val startTime = System.nanoTime()

        // Read input/output names from session metadata (runtime, never hardcoded)
        val inputNames = OrtEngine.inputNames(sessionHandle)
        val outputNames = OrtEngine.outputNames(sessionHandle)

        log.log("decoder inputs (${inputNames.size}): $inputNames")
        log.log("decoder outputs (${outputNames.size}): $outputNames")

        // Identify outputs
        val logitsOutput = outputNames.firstOrNull { it == "logits" }
            ?: throw IllegalStateException("no 'logits' output found in $outputNames")

        // Identify conv state outputs: present_conv.{0,1,3,4,6,7,9,11,13,15}
        val presentConvOutputs = CONV_INDICES.map { "present_conv.$it" }
        // Identify KV outputs: present.{2,5,8,10,12,14}.key/.value
        val presentKvOutputs = KV_INDICES.flatMap { listOf("present.$it.key", "present.$it.value") }

        val allOuts = mutableListOf(logitsOutput)
        allOuts.addAll(presentConvOutputs)
        allOuts.addAll(presentKvOutputs)

        log.log("requesting ${allOuts.size} outputs: logits + ${presentConvOutputs.size} conv + ${presentKvOutputs.size} kv")

        // Initial state: past_conv = zero short[1*1024*3], past_kv = zero short[1*8*0*64] (empty)
        // For past_kv, past_seq=0 means shape [1,8,0,64] = zero-length short[]
        val convStateSize = 1 * 1024 * 3
        val convStates = mutableMapOf<String, ShortArray>()
        for (idx in CONV_INDICES) {
            convStates["past_conv.$idx"] = ShortArray(convStateSize)
        }

        // KV states start with past_seq=0 (empty tensors)
        val kvStates = mutableMapOf<String, Pair<ShortArray, List<Int>>>()
        for (idx in KV_INDICES) {
            for (suffix in listOf("key", "value")) {
                kvStates["past_key_values.$idx.$suffix"] = Pair(ShortArray(0), listOf(1, 8, 0, 64))
            }
        }

        val seqLen = embedsShape[1]
        var totalLen = seqLen  // attention_mask length grows each step

        // Prefill: feed full embeddings + all zero states
        log.log("prefill: $seqLen tokens, totalLen=$totalLen")
        val prefillFeeds = buildDecoderFeeds(
            inputsEmbeds = inputsEmbeds,
            embedsShape = embedsShape,
            totalLen = totalLen,
            convStates = convStates,
            kvStates = kvStates,
            inputNames = inputNames
        )

        val prefillResult = OrtEngine.runWithShapeFp16(sessionHandle, prefillFeeds, allOuts)

        // Extract logits and compute argmax
        val logitsMap = prefillResult[logitsOutput]!!
        val vocabSize = readVocabFromLogits(logitsMap)
        val firstToken = argmaxLastPosition(logitsMap, vocabSize)
        log.log("prefill: vocab=$vocabSize, argmax=$firstToken")

        val generated = mutableListOf(firstToken)

        // Relay present_* → past_* for next step
        relayConvStates(prefillResult, convStates)
        relayKvStates(prefillResult, kvStates)
        totalLen += 1

        // Autoregressive stepping
        var lastToken = firstToken
        var step = 1

        while (step < maxNewTokens && lastToken !in stopIds) {
            val stepStart = System.nanoTime()

            // Embed the new token
            val tokenEmbedFeeds = mutableMapOf<String, Any>(
                "input_ids" to mapOf(
                    "data" to longArrayOf(lastToken),
                    "shape" to listOf(1, 1)
                )
            )
            val tokenEmbedResult = OrtEngine.runWithShapeFp16(embedSessionHandle, tokenEmbedFeeds, listOf("inputs_embeds"))
            val tokenEmbedMap = tokenEmbedResult["inputs_embeds"]!!
            val tokenEmbed = tokenEmbedMap["data"] as FloatArray
            val tokenEmbedShapeRaw = tokenEmbedMap["shape"] as List<*>
            val tokenEmbedShape = listOf(1, 1, (tokenEmbedShapeRaw[2] as Long).toInt())

            // Build decoder feeds with updated states
            val stepFeeds = buildDecoderFeeds(
                inputsEmbeds = tokenEmbed,
                embedsShape = tokenEmbedShape,
                totalLen = totalLen,
                convStates = convStates,
                kvStates = kvStates,
                inputNames = inputNames
            )

            val stepResult = OrtEngine.runWithShapeFp16(sessionHandle, stepFeeds, allOuts)

            // Extract logits and argmax
            val stepLogitsMap = stepResult[logitsOutput]!!
            val nextToken = argmaxLastPosition(stepLogitsMap, vocabSize)

            val stepMs = (System.nanoTime() - stepStart) / 1_000_000
            log.log("step $step: argmax=$nextToken (${stepMs}ms)")

            generated.add(nextToken)

            // Relay present_* → past_*
            relayConvStates(stepResult, convStates)
            relayKvStates(stepResult, kvStates)
            totalLen += 1

            lastToken = nextToken
            step++
        }

        val totalMs = (System.nanoTime() - startTime) / 1_000_000
        val tokPerSec = if (totalMs > 0) generated.size * 1000.0 / totalMs else 0.0
        log.log("generation complete: ${generated.size} tokens in ${totalMs}ms (${String.format("%.2f", tokPerSec)} tok/s)")

        return generated.toLongArray()
    }

    /**
     * Build the 25-input feed map for the decoder.
     */
    private fun buildDecoderFeeds(
        inputsEmbeds: FloatArray,
        embedsShape: List<Int>,
        totalLen: Int,
        convStates: Map<String, ShortArray>,
        kvStates: Map<String, Pair<ShortArray, List<Int>>>,
        inputNames: List<String>
    ): Map<String, Any> {
        val feeds = mutableMapOf<String, Any>()

        // inputs_embeds: float32 [1, seq, 1024]
        feeds["inputs_embeds"] = mapOf("data" to inputsEmbeds, "shape" to embedsShape, "dtype" to "float32")

        // attention_mask: int64 [1, totalLen] all 1s
        val maskData = LongArray(totalLen) { 1L }
        feeds["attention_mask"] = mapOf("data" to maskData, "shape" to listOf(1, totalLen), "dtype" to "int64")

        // num_logits_to_keep: int64 scalar (rank 0)
        feeds["num_logits_to_keep"] = mapOf("data" to longArrayOf(1L), "shape" to listOf<Int>(), "dtype" to "int64")

        // past_conv.{0,1,3,4,6,7,9,11,13,15}: fp16 [1, 1024, 3]
        for (idx in CONV_INDICES) {
            val name = "past_conv.$idx"
            val data = convStates[name] ?: ShortArray(1 * 1024 * 3)
            feeds[name] = mapOf("data" to data, "shape" to listOf(1, 1024, 3), "dtype" to "float16")
        }

        // past_key_values.{2,5,8,10,12,14}.key/.value: fp16 [1, 8, past_seq, 64]
        for (idx in KV_INDICES) {
            for (suffix in listOf("key", "value")) {
                val name = "past_key_values.$idx.$suffix"
                val (data, shape) = kvStates[name] ?: Pair(ShortArray(0), listOf(1, 8, 0, 64))
                feeds[name] = mapOf("data" to data, "shape" to shape, "dtype" to "float16")
            }
        }

        return feeds
    }

    /**
     * Relay present_conv.* outputs to past_conv.* inputs for next step.
     */
    private fun relayConvStates(result: Map<String, Map<String, Any>>, convStates: MutableMap<String, ShortArray>) {
        for (idx in CONV_INDICES) {
            val presentName = "present_conv.$idx"
            val pastName = "past_conv.$idx"
            val presentMap = result[presentName] ?: continue
            val data = presentMap["data"]
            if (data is ShortArray) {
                convStates[pastName] = data
            }
        }
    }

    /**
     * Relay present.*.key/.value outputs to past_key_values.*.key/.value inputs for next step.
     */
    private fun relayKvStates(result: Map<String, Map<String, Any>>, kvStates: MutableMap<String, Pair<ShortArray, List<Int>>>) {
        for (idx in KV_INDICES) {
            for (suffix in listOf("key", "value")) {
                val presentName = "present.$idx.$suffix"
                val pastName = "past_key_values.$idx.$suffix"
                val presentMap = result[presentName] ?: continue
                val data = presentMap["data"]
                val shape = presentMap["shape"] as? List<*>
                if (data is ShortArray && shape != null) {
                    kvStates[pastName] = Pair(data, shape.map { (it as Number).toInt() })
                }
            }
        }
    }

    /**
     * Read vocab size from logits shape [batch, seq, vocab].
     */
    private fun readVocabFromLogits(logitsMap: Map<String, Any>): Int {
        val shape = logitsMap["shape"] as List<*>
        return (shape[shape.size - 1] as Number).toInt()
    }

    /**
     * Argmax over logits at the last sequence position.
     * Handles both float32 (FloatArray) and float16 (ShortArray) logits.
     */
    private fun argmaxLastPosition(logitsMap: Map<String, Any>, vocabSize: Int): Long {
        val data = logitsMap["data"]
        val dtype = logitsMap["dtype"] as? String

        // Convert to float32 if needed
        val logits: FloatArray = when {
            data is FloatArray -> data
            data is ShortArray && dtype == "float16" -> {
                // Convert fp16 (ShortArray) to float32 (FloatArray)
                FloatArray(data.size) { i ->
                    val bits = data[i].toInt() and 0xFFFF
                    fp16ToFp32(bits)
                }
            }
            else -> throw IllegalArgumentException("Unsupported logits type: ${data?.javaClass}, dtype=$dtype")
        }

        val offset = logits.size - vocabSize

        var maxIdx = 0
        var maxVal = logits[offset]
        for (i in offset + 1 until logits.size) {
            if (logits[i] > maxVal) {
                maxVal = logits[i]
                maxIdx = i - offset
            }
        }

        return maxIdx.toLong()
    }

    /**
     * Convert IEEE 754 half-precision (fp16) to single-precision (fp32).
     */
    private fun fp16ToFp32(h: Int): Float {
        val sign = (h and 0x8000) shl 16
        val exponent = (h and 0x7C00) shr 10
        val mantissa = h and 0x03FF

        return when {
            exponent == 0 -> {
                // Subnormal or zero
                if (mantissa == 0) {
                    Float.fromBits(sign)
                } else {
                    // Subnormal: convert to normalized float32
                    var m = mantissa
                    var e = -10
                    while ((m and 0x0400) == 0) {
                        m = m shl 1
                        e--
                    }
                    m = m and 0x03FF
                    val exp32 = 127 + e
                    Float.fromBits(sign or (exp32 shl 23) or (m shl 13))
                }
            }
            exponent == 31 -> {
                // Infinity or NaN
                Float.fromBits(sign or 0x7F800000 or (mantissa shl 13))
            }
            else -> {
                // Normalized number
                val exp32 = exponent - 15 + 127
                Float.fromBits(sign or (exp32 shl 23) or (mantissa shl 13))
            }
        }
    }
}
