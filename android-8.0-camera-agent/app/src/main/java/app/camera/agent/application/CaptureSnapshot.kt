package app.camera.agent.application

import app.camera.agent.domain.CameraConfigOverride
import app.camera.agent.domain.CameraController
import app.camera.agent.domain.Snapshot

class CaptureSnapshot(
    private val cameraController: CameraController,
) {
    suspend operator fun invoke(override: CameraConfigOverride? = null): Snapshot {
        return cameraController.takeSnapshot(override)
    }
}
