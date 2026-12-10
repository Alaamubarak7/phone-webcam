package com.phonewebcam.phone_webcam

import android.graphics.ImageFormat
import android.graphics.Rect
import android.graphics.YuvImage
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    private var nv21 = ByteArray(0)
    private val worker = Executors.newSingleThreadExecutor()

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "phonewebcam/jpeg")
            .setMethodCallHandler { call, result ->
                if (call.method != "yuvToJpeg") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                try {
                    val w = call.argument<Int>("width")!!
                    val h = call.argument<Int>("height")!!
                    val y = call.argument<ByteArray>("y")!!
                    val u = call.argument<ByteArray>("u")!!
                    val v = call.argument<ByteArray>("v")!!
                    val yRow = call.argument<Int>("yRow")!!
                    val uvRow = call.argument<Int>("uvRow")!!
                    val uvPix = call.argument<Int>("uvPix")!!
                    val q = call.argument<Int>("quality") ?: 90
                    worker.execute {
                        try {
                            val size = w * h * 3 / 2
                            if (nv21.size != size) nv21 = ByteArray(size)
                            var pos = 0
                            for (r in 0 until h) {
                                System.arraycopy(y, r * yRow, nv21, pos, w)
                                pos += w
                            }
                            for (r in 0 until h / 2) {
                                for (c in 0 until w / 2) {
                                    val idx = r * uvRow + c * uvPix
                                    nv21[pos++] = v[idx]
                                    nv21[pos++] = u[idx]
                                }
                            }
                            val out = ByteArrayOutputStream()
                            YuvImage(nv21, ImageFormat.NV21, w, h, null)
                                .compressToJpeg(Rect(0, 0, w, h), q, out)
                            val bytes = out.toByteArray()
                            runOnUiThread { result.success(bytes) }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("jpeg", e.message, null) }
                        }
                    }
                } catch (e: Exception) {
                    result.error("jpeg", e.message, null)
                }
            }
    }
}
