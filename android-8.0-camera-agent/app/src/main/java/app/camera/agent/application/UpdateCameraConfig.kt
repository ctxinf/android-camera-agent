package app.camera.agent.application

import app.camera.agent.domain.CameraConfig
import app.camera.agent.domain.CameraController

class UpdateCameraConfig(
    private val cameraController: CameraController,
) {
    suspend operator fun invoke(config: CameraConfig): CameraConfig {
        return cameraController.updateConfig(config)
    }
}
