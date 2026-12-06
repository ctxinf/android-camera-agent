package app.camera.agent.domain

import android.view.Surface
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.StateFlow

interface CameraController {
    val state: StateFlow<CameraState>
    val config: StateFlow<CameraConfig>

    suspend fun takeSnapshot(override: CameraConfigOverride? = null): Snapshot
    suspend fun openStream(token: String, override: CameraConfigOverride? = null): Flow<Frame>
    suspend fun closeStream(token: String)
    suspend fun attachPreview(surface: Surface)
    suspend fun detachPreview(surface: Surface)
    suspend fun updateConfig(config: CameraConfig): CameraConfig
    suspend fun setEnabled(enabled: Boolean)
    suspend fun warmup(durationMs: Long = 5000L)
}
