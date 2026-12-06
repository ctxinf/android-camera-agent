package app.camera.agent.application

import app.camera.agent.domain.CameraConfigOverride
import app.camera.agent.domain.CameraController
import app.camera.agent.domain.Frame
import kotlinx.coroutines.flow.Flow

class OpenFrameStream(
    private val cameraController: CameraController,
) {
    suspend operator fun invoke(token: String, override: CameraConfigOverride? = null): Flow<Frame> {
        return cameraController.openStream(token, override)
    }

    suspend fun close(token: String) {
        cameraController.closeStream(token)
    }
}
