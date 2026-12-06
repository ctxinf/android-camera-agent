package app.camera.agent.application

import app.camera.agent.domain.CameraController
import app.camera.agent.domain.Snapshot

class CaptureSnapshot(
    private val cameraController: CameraController,
) {
    suspend operator fun invoke(): Snapshot {
        return cameraController.takeSnapshot()
    }
}
