package app.camera.agent.camera

import android.graphics.ImageFormat
import android.view.Surface
import app.camera.agent.domain.FpsRange
import app.camera.agent.domain.Size

data class CaptureSessionPlan(
    val cameraId: String,
    val outputSize: Size,
    val imageFormat: Int = ImageFormat.YUV_420_888,
    val fpsRange: FpsRange,
    val rotation: Int,
    val previewSurface: Surface? = null,
)
