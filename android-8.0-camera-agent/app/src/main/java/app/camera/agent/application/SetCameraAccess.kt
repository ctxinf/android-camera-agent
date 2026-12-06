package app.camera.agent.application

import app.camera.agent.domain.CameraController

class SetCameraAccess(
    private val cameraController: CameraController,
) {
    suspend operator fun invoke(enabled: Boolean) {
        cameraController.setEnabled(enabled)
    }
}
