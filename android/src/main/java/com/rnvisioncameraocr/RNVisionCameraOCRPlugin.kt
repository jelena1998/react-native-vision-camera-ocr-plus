package com.rnvisioncameraocr

import android.graphics.*
import android.os.SystemClock
import android.util.Log

import com.facebook.react.bridge.WritableNativeArray
import com.facebook.react.bridge.WritableNativeMap

import com.google.android.gms.tasks.Tasks

import com.google.mlkit.vision.common.InputImage
import com.google.mlkit.vision.text.Text
import com.google.mlkit.vision.text.TextRecognition
import com.google.mlkit.vision.text.chinese.ChineseTextRecognizerOptions
import com.google.mlkit.vision.text.devanagari.DevanagariTextRecognizerOptions
import com.google.mlkit.vision.text.japanese.JapaneseTextRecognizerOptions
import com.google.mlkit.vision.text.korean.KoreanTextRecognizerOptions
import com.google.mlkit.vision.text.latin.TextRecognizerOptions

import com.mrousavy.camera.frameprocessors.Frame
import com.mrousavy.camera.frameprocessors.FrameProcessorPlugin
import com.mrousavy.camera.frameprocessors.VisionCameraProxy

import java.util.Arrays
import kotlin.math.ceil
import kotlin.math.floor
import kotlin.math.hypot
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * Frame processor plugin that runs ML Kit text recognition on a quadrilateral
 * region of the camera frame.
 *
 * The polygon is sampled from the luminance (Y) plane into an upright grayscale
 * rectangle, which removes any tilt of the tag, and passed to ML Kit as NV21.
 *
 * Init options:
 *  - language:  "latin" (default), "chinese", "devanagari", "japanese", "korean"
 *  - benchmark: true logs per-call timings under the "OCRTiming" logcat tag.
 *
 * Call arguments (frame/sensor coordinates):
 *  - topLeft, topRight, bottomRight, bottomLeft: {x, y} polygon corners in card order
 *    (required); topLeft->topRight becomes the top edge of the image.
 */
class RNVisionCameraOCRPlugin(proxy: VisionCameraProxy, options: Map<String, Any>?) :
    FrameProcessorPlugin() {

    private val recognizer = when (options?.get("language")?.toString()) {
        "chinese" -> TextRecognition.getClient(ChineseTextRecognizerOptions.Builder().build())
        "devanagari" -> TextRecognition.getClient(DevanagariTextRecognizerOptions.Builder().build())
        "japanese" -> TextRecognition.getClient(JapaneseTextRecognizerOptions.Builder().build())
        "korean" -> TextRecognition.getClient(KoreanTextRecognizerOptions.Builder().build())
        else -> TextRecognition.getClient(TextRecognizerOptions.DEFAULT_OPTIONS)
    }

    private val benchmark = options?.get("benchmark") == true

    override fun callback(frame: Frame, arguments: Map<String, Any>?): HashMap<String, Any?>? {
        val polygon = parsePolygon(arguments) ?: return null

        val startNs = SystemClock.elapsedRealtimeNanos()

        val inputImage: InputImage = try {
            uprightInputImage(frame, polygon)
        } catch (e: Exception) {
            Log.e(TAG, "Failed to prepare OCR input: ${e.message}")
            null
        } ?: return null

        val preparedNs = SystemClock.elapsedRealtimeNanos()

        return try {
            val text: Text = Tasks.await(recognizer.process(inputImage))

            if (benchmark) {
                val doneNs = SystemClock.elapsedRealtimeNanos()
                Log.d(
                    TIMING_TAG,
                    "frame=${frame.width}x${frame.height} " +
                        "input=${inputImage.width}x${inputImage.height} " +
                        "prepareMs=${(preparedNs - startNs) / 1_000_000.0} " +
                        "ocrMs=${(doneNs - preparedNs) / 1_000_000.0} " +
                        "totalMs=${(doneNs - startNs) / 1_000_000.0}"
                )
            }

            if (text.text.isEmpty()) {
                return WritableNativeMap().toHashMap()
            }
            val data = WritableNativeMap()
            data.putString("resultText", text.text)
            data.putArray("blocks", getBlocks(text.textBlocks))
            data.toHashMap()
        } catch (e: Exception) {
            e.printStackTrace()
            null
        }
    }

    private fun parsePolygon(arguments: Map<String, Any>?): List<PointF>? {
        val keys = listOf("topLeft", "topRight", "bottomRight", "bottomLeft")
        return try {
            keys.map { key ->
                val point = arguments?.get(key) as? Map<*, *> ?: return null
                PointF((point["x"] as Number).toFloat(), (point["y"] as Number).toFloat())
            }
        } catch (e: Exception) {
            Log.e(TAG, "Error parsing points: ${e.message}")
            null
        }
    }

    /**
     * Builds an upright grayscale NV21 image of the polygon straight from the Y
     * (luminance) plane. The polygon corners are expected in card order
     * (topLeft, topRight, bottomRight, bottomLeft), as produced by the app from the
     * barcode's center line, so sampling the quad into a rectangle removes any tilt
     * of the tag (not just 90-degree steps) and no mask is needed.
     * Returns null when the region is too small.
     */
    private fun uprightInputImage(frame: Frame, polygon: List<PointF>): InputImage? {
        val (topLeft, topRight, bottomRight, bottomLeft) = polygon

        var outWidth = ((distance(topLeft, topRight) + distance(bottomLeft, bottomRight)) / 2f).roundToInt()
        var outHeight = ((distance(topLeft, bottomLeft) + distance(topRight, bottomRight)) / 2f).roundToInt()
        // NV21 requires even dimensions.
        outWidth = outWidth and 1.inv()
        outHeight = outHeight and 1.inv()
        if (outWidth < MIN_CROP_SIZE || outHeight < MIN_CROP_SIZE) return null

        val frameWidth = frame.width
        val frameHeight = frame.height

        // Copy only the rows/columns the quad touches (plus one pixel for interpolation)
        // into a plain array with bulk reads; per-pixel ByteBuffer.get() calls on the
        // camera buffer were the main cost of this step at 1920x1080.
        val srcLeft = floor(polygon.minOf { it.x }).toInt().coerceIn(0, frameWidth - 1)
        val srcTop = floor(polygon.minOf { it.y }).toInt().coerceIn(0, frameHeight - 1)
        val srcRight = (ceil(polygon.maxOf { it.x }).toInt() + 1).coerceIn(srcLeft + 1, frameWidth)
        val srcBottom = (ceil(polygon.maxOf { it.y }).toInt() + 1).coerceIn(srcTop + 1, frameHeight)
        val srcWidth = srcRight - srcLeft
        val srcHeight = srcBottom - srcTop
        val src = copyLumaRegion(frame, srcLeft, srcTop, srcWidth, srcHeight)

        val maxX = (srcWidth - 1).toFloat()
        val maxY = (srcHeight - 1).toFloat()
        // Quad corners relative to the copied region.
        val tlX = topLeft.x - srcLeft
        val tlY = topLeft.y - srcTop
        val trX = topRight.x - srcLeft
        val trY = topRight.y - srcTop
        val brX = bottomRight.x - srcLeft
        val brY = bottomRight.y - srcTop
        val blX = bottomLeft.x - srcLeft
        val blY = bottomLeft.y - srcTop

        val lumaSize = outWidth * outHeight
        val nv21 = ByteArray(lumaSize + lumaSize / 2)

        for (row in 0 until outHeight) {
            // Bilinear interpolation of the quad: walk down the left and right edges,
            // then across the row between them.
            val v = (row + 0.5f) / outHeight
            val leftX = tlX + (blX - tlX) * v
            val leftY = tlY + (blY - tlY) * v
            val rightX = trX + (brX - trX) * v
            val rightY = trY + (brY - trY) * v
            val rowOffset = row * outWidth

            for (col in 0 until outWidth) {
                val u = (col + 0.5f) / outWidth
                val srcX = (leftX + (rightX - leftX) * u).coerceIn(0f, maxX)
                val srcY = (leftY + (rightY - leftY) * u).coerceIn(0f, maxY)

                val x0 = srcX.toInt()
                val y0 = srcY.toInt()
                val x1 = min(x0 + 1, srcWidth - 1)
                val y1 = min(y0 + 1, srcHeight - 1)
                val fx = srcX - x0
                val fy = srcY - y0

                val row0 = y0 * srcWidth
                val row1 = y1 * srcWidth
                val p00 = src[row0 + x0].toInt() and 0xFF
                val p10 = src[row0 + x1].toInt() and 0xFF
                val p01 = src[row1 + x0].toInt() and 0xFF
                val p11 = src[row1 + x1].toInt() and 0xFF
                val top = p00 + (p10 - p00) * fx
                val bottom = p01 + (p11 - p01) * fx
                nv21[rowOffset + col] = (top + (bottom - top) * fy + 0.5f).toInt().toByte()
            }
        }

        // Neutral chroma -> grayscale image.
        Arrays.fill(nv21, lumaSize, nv21.size, NEUTRAL_CHROMA)

        return InputImage.fromByteArray(
            nv21, outWidth, outHeight, 0, InputImage.IMAGE_FORMAT_NV21
        )
    }

    private fun distance(a: PointF, b: PointF): Float = hypot(b.x - a.x, b.y - a.y)

    /** Copies a rectangle of the Y plane into a tightly packed array (row stride = width). */
    private fun copyLumaRegion(frame: Frame, left: Int, top: Int, width: Int, height: Int): ByteArray {
        val yPlane = frame.image.planes[0]
        val buffer = yPlane.buffer.duplicate()
        val rowStride = yPlane.rowStride
        val pixelStride = yPlane.pixelStride
        val out = ByteArray(width * height)

        if (pixelStride == 1) {
            for (row in 0 until height) {
                buffer.position((top + row) * rowStride + left)
                buffer.get(out, row * width, width)
            }
        } else {
            for (row in 0 until height) {
                val srcRow = (top + row) * rowStride + left * pixelStride
                val dstRow = row * width
                for (col in 0 until width) {
                    out[dstRow + col] = buffer.get(srcRow + col * pixelStride)
                }
            }
        }
        return out
    }

    companion object {
        private const val TAG = "OCRPlugin"
        private const val TIMING_TAG = "OCRTiming"
        private const val MIN_CROP_SIZE = 16
        private const val NEUTRAL_CHROMA: Byte = 128.toByte()

        fun getBlocks(blocks: MutableList<Text.TextBlock>): WritableNativeArray {
            val blockArray = WritableNativeArray()
            blocks.forEach { block ->
                val blockMap = WritableNativeMap().apply {
                    putString("blockText", block.text)
                    putArray("blockCornerPoints", block.cornerPoints?.let { getCornerPoints(it) })
                    putMap("blockFrame", getFrame(block.boundingBox))
                    putArray("lines", getLines(block.lines))
                }
                blockArray.pushMap(blockMap)
            }
            return blockArray
        }

        private fun getLines(lines: MutableList<Text.Line>): WritableNativeArray {
            val lineArray = WritableNativeArray()
            lines.forEach { line ->
                val lineMap = WritableNativeMap().apply {
                    putString("lineText", line.text)
                    putArray("lineCornerPoints", line.cornerPoints?.let { getCornerPoints(it) })
                    putMap("lineFrame", getFrame(line.boundingBox))
                    putArray(
                        "lineLanguages",
                        WritableNativeArray().apply { pushString(line.recognizedLanguage) })
                    putArray("elements", getElements(line.elements))
                }
                lineArray.pushMap(lineMap)
            }
            return lineArray
        }

        private fun getElements(elements: MutableList<Text.Element>): WritableNativeArray {
            val elementArray = WritableNativeArray()
            elements.forEach { element ->
                val elementMap = WritableNativeMap().apply {
                    putString("elementText", element.text)
                    putArray(
                        "elementCornerPoints",
                        element.cornerPoints?.let { getCornerPoints(it) })
                    putMap("elementFrame", getFrame(element.boundingBox))
                }
                elementArray.pushMap(elementMap)
            }
            return elementArray
        }

        private fun getCornerPoints(points: Array<Point>): WritableNativeArray {
            val cornerPoints = WritableNativeArray()
            points.forEach { point ->
                cornerPoints.pushMap(WritableNativeMap().apply {
                    putInt("x", point.x)
                    putInt("y", point.y)
                })
            }
            return cornerPoints
        }

        private fun getFrame(boundingBox: Rect?): WritableNativeMap {
            return WritableNativeMap().apply {
                boundingBox?.let {
                    putDouble("x", it.exactCenterX().toDouble())
                    putDouble("y", it.exactCenterY().toDouble())
                    putInt("width", it.width())
                    putInt("height", it.height())
                    putInt("boundingCenterX", it.centerX())
                    putInt("boundingCenterY", it.centerY())
                }
            }
        }
    }
}