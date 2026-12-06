package app.camera.agent.domain

import kotlinx.serialization.Serializable

enum class LensFacing {
    BACK,
    FRONT,
    EXTERNAL,
}

@Serializable
data class CameraConfig(
    val enabled: Boolean = true,
    val facing: LensFacing = LensFacing.BACK,
    val targetWidth: Int = 1280,
    val targetHeight: Int = 720,
    val targetFps: Int = 15,
    val jpegQuality: Int = 80,
    val rotationOffset: Int = 0,
    val retentionGracePeriodSec: Int = 5,
)

/**
 * Per-request camera settings that apply to one snapshot or stream
 * only. Null fields keep the stored [CameraConfig] value; applying an
 * override never changes the stored configuration.
 */
data class CameraConfigOverride(
    val facing: LensFacing? = null,
    val targetWidth: Int? = null,
    val targetHeight: Int? = null,
    val targetFps: Int? = null,
    val jpegQuality: Int? = null,
    val rotationOffset: Int? = null,
) {
    val isEmpty: Boolean
        get() = facing == null && targetWidth == null && targetHeight == null &&
            targetFps == null && jpegQuality == null && rotationOffset == null

    fun applyTo(base: CameraConfig): CameraConfig = base.copy(
        facing = facing ?: base.facing,
        targetWidth = targetWidth ?: base.targetWidth,
        targetHeight = targetHeight ?: base.targetHeight,
        targetFps = targetFps ?: base.targetFps,
        jpegQuality = jpegQuality ?: base.jpegQuality,
        rotationOffset = rotationOffset ?: base.rotationOffset,
    )
}

fun CameraConfig.withOverride(override: CameraConfigOverride?): CameraConfig =
    override?.applyTo(this) ?: this
