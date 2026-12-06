package app.camera.agent.fake_camera

import app.camera.agent.camera.CameraBackend
import app.camera.agent.camera.CameraBackendEvent
import app.camera.agent.camera.CaptureSessionPlan
import app.camera.agent.domain.CameraCapabilities
import app.camera.agent.domain.CameraConfig
import app.camera.agent.domain.FpsRange
import app.camera.agent.domain.Frame
import app.camera.agent.domain.LensFacing
import app.camera.agent.domain.Size
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.asSharedFlow

class FakeCameraBackend : CameraBackend {
    private val _events = MutableSharedFlow<CameraBackendEvent>(extraBufferCapacity = 64)
    override val events: Flow<CameraBackendEvent> = _events.asSharedFlow()

    var isOpened = false
        private set
    var isRepeating = false
        private set
    var lastOpenedCameraId: String? = null
        private set
    var lastPlan: CaptureSessionPlan? = null
        private set

    var capabilities: List<CameraCapabilities> = listOf(
        CameraCapabilities(
            cameraId = "0",
            facing = LensFacing.BACK,
            sensorOrientation = 90,
            hardwareLevel = "FULL",
            supportedSizes = listOf(
                Size(1920, 1080),
                Size(1280, 720),
                Size(640, 480),
            ),
            supportedFpsRanges = listOf(
                FpsRange(15, 15),
                FpsRange(15, 30),
                FpsRange(30, 30),
            ),
        ),
        CameraCapabilities(
            cameraId = "1",
            facing = LensFacing.FRONT,
            sensorOrientation = 270,
            hardwareLevel = "LIMITED",
            supportedSizes = listOf(
                Size(1280, 720),
                Size(640, 480),
            ),
            supportedFpsRanges = listOf(
                FpsRange(15, 30),
                FpsRange(30, 30),
            ),
        ),
    )

    override suspend fun enumerate(): List<CameraCapabilities> = capabilities

    override suspend fun open(cameraId: String, plan: CaptureSessionPlan) {
        lastOpenedCameraId = cameraId
        lastPlan = plan
        isOpened = true
        _events.emit(CameraBackendEvent.Opened(cameraId))
    }

    override suspend fun startRepeating() {
        isRepeating = true
    }

    override suspend fun stopRepeating() {
        isRepeating = false
    }

    override suspend fun updateRequest(config: CameraConfig) {
        // no-op for fake
    }

    override suspend fun close() {
        isOpened = false
        isRepeating = false
        _events.emit(CameraBackendEvent.Closed)
    }

    suspend fun emitEvent(event: CameraBackendEvent) {
        _events.emit(event)
    }

    suspend fun emitFrame(
        data: ByteArray = byteArrayOf(1, 2, 3, 4),
        width: Int = 1280,
        height: Int = 720,
        rotation: Int = 90,
        timestampNs: Long = System.nanoTime(),
        isAeConverged: Boolean = true,
    ) {
        _events.emit(
            CameraBackendEvent.FrameAvailable(
                Frame(
                    data = data,
                    width = width,
                    height = height,
                    rotation = rotation,
                    timestampNs = timestampNs,
                ),
                isAeConverged = isAeConverged,
            )
        )
    }
}
