package app.camera.agent.camera

import app.camera.agent.domain.CameraCapabilities
import app.camera.agent.domain.CameraConfig
import kotlinx.coroutines.flow.Flow

interface CameraBackend {
    suspend fun enumerate(): List<CameraCapabilities>

    suspend fun open(
        cameraId: String,
        plan: CaptureSessionPlan,
    )

    suspend fun startRepeating()
    suspend fun stopRepeating()
    suspend fun updateRequest(config: CameraConfig)
    suspend fun close()

    val events: Flow<CameraBackendEvent>
}
