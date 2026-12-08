package app.camera.agent.adapters.mqtt

import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.BatteryManager
import android.os.Build
import app.camera.agent.domain.CameraController
import app.camera.agent.domain.CameraState
import app.camera.agent.infrastructure.logging.AppLog
import app.camera.agent.infrastructure.preferences.SettingsRepository
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.serialization.json.*
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.CancellationException
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import java.net.Inet4Address
import java.net.NetworkInterface
import java.util.Collections

class MqttManager(
    private val context: Context,
    private val cameraController: CameraController,
    private val settingsRepository: SettingsRepository,
    private val applyCommand: suspend (JsonObject) -> Unit = {},
    private val scope: CoroutineScope = CoroutineScope(Dispatchers.IO + Job()),
) {

    private val _status = MutableStateFlow<MqttStatus>(
        if ((settingsRepository.mqttEnabled && !settingsRepository.manuallyExited && app.camera.agent.bootstrap.AgentService.isRunning)) MqttStatus.Connecting else MqttStatus.Disabled
    )
    val status: StateFlow<MqttStatus> = _status.asStateFlow()

    private var client: MqttClient? = null
    private var loopJob: Job? = null

    @Synchronized
    fun start() {
        if (!(settingsRepository.mqttEnabled && !settingsRepository.manuallyExited && app.camera.agent.bootstrap.AgentService.isRunning)) {
            _status.value = MqttStatus.Disabled
            return
        }
        if (loopJob?.isActive == true) return

        loopJob = scope.launch {
            runMqttLoop()
        }
    }

    @Synchronized
    fun stop() {
        loopJob?.cancel()
        loopJob = null
        client?.disconnect()
        client = null
        _status.value = if ((settingsRepository.mqttEnabled && !settingsRepository.manuallyExited && app.camera.agent.bootstrap.AgentService.isRunning)) MqttStatus.Disconnected("Stopped") else MqttStatus.Disabled
    }

    @Synchronized
    fun restart() {
        stop()
        if ((settingsRepository.mqttEnabled && !settingsRepository.manuallyExited && app.camera.agent.bootstrap.AgentService.isRunning)) {
            start()
        }
    }

    private suspend fun runMqttLoop() {
        while (scope.isActive && (settingsRepository.mqttEnabled && !settingsRepository.manuallyExited && app.camera.agent.bootstrap.AgentService.isRunning)) {
            val host = settingsRepository.mqttHost.trim()
            val port = settingsRepository.mqttPort
            val clientId = settingsRepository.mqttClientId.ifBlank { "camera-agent-${Build.MODEL.take(6)}" }
            val username = settingsRepository.mqttUsername.ifBlank { null }
            val password = settingsRepository.mqttPassword.ifBlank { null }

            if (host.isEmpty()) {
                _status.value = MqttStatus.Disconnected("Broker Host 未配置")
                delay(5000)
                continue
            }

            _status.value = MqttStatus.Connecting
            val c = MqttClient(host, port, clientId, username, password, keepAliveSec = 60)
            client = c

            try {
                c.connect(timeoutMs = 8000)
                _status.value = MqttStatus.Connected("$host:$port")
                AppLog.i("MqttManager: Successfully connected to MQTT Broker $host:$port")

                // Publish HA discovery once connected
                publishHomeAssistantDiscovery(c)
                // Publish initial status
                publishStatus(c)

                val prefix = settingsRepository.mqttTopicPrefix.ifBlank { "camera_agent" }
                val commandTopic = "$prefix/${settingsRepository.mqttClientId}/set"
                c.subscribe(commandTopic)
                c.subscribe("homeassistant/status")
                coroutineScope {
                    val heartbeat = launch {
                        while (isActive) {
                            delay(25_000)
                            c.sendPing()
                            publishStatus(c)
                        }
                    }
                    try {
                        while (isActive && c.isConnected) {
                            val message = c.receive() ?: continue
                            if (message.topic == commandTopic) {
                                try {
                                    applyCommand(Json.parseToJsonElement(message.payload).jsonObject)
                                    c.publish("$commandTopic/result", "{\"success\":true}")
                                } catch (e: CancellationException) { throw e
                                } catch (e: Exception) {
                                    c.publish("$commandTopic/result", buildJsonObject {
                                        put("success", false); put("error", e.message ?: "Invalid command")
                                    }.toString())
                                }
                                publishStatus(c)
                            } else if (message.topic == "homeassistant/status" && message.payload.trim() == "online") {
                                publishHomeAssistantDiscovery(c)
                                publishStatus(c)
                            }
                        }
                    } finally { heartbeat.cancelAndJoin() }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                AppLog.w("MqttManager connection error: ${e.message}")
                _status.value = MqttStatus.Disconnected(e.message ?: "Connection error")
            } finally {
                c.disconnect()
            }

            if ((settingsRepository.mqttEnabled && !settingsRepository.manuallyExited && app.camera.agent.bootstrap.AgentService.isRunning)) {
                delay(10_000) // Reconnect delay
            }
        }

        if (!(settingsRepository.mqttEnabled && !settingsRepository.manuallyExited && app.camera.agent.bootstrap.AgentService.isRunning)) {
            _status.value = MqttStatus.Disabled
        }
    }

    suspend fun publishStatus(c: MqttClient? = client) {
        val currentClient = c ?: client ?: return
        if (!currentClient.isConnected) return

        try {
            val prefix = settingsRepository.mqttTopicPrefix.ifBlank { "camera_agent" }
            val topic = "$prefix/${settingsRepository.mqttClientId}/status"

            val state = cameraController.state.value
            val config = cameraController.config.value
            val ip = getIpAddress() ?: "127.0.0.1"
            val port = settingsRepository.httpPort
            val battery = getBatteryPercentage()

            val stateStr = when (state) {
                is CameraState.Disabled -> "Disabled"
                is CameraState.Closed -> "Closed"
                is CameraState.Opening -> "Opening"
                is CameraState.Active -> "Active"
                is CameraState.Retained -> "Retained"
                is CameraState.Closing -> "Closing"
                is CameraState.Failed -> "Failed"
            }

            val payload = buildJsonObject {
                put("http_enabled", settingsRepository.httpEnabled)
                put("mcp_enabled", settingsRepository.mcpEnabled)
                put("camera_mode", if (!config.enabled) "disabled" else config.facing.name.lowercase())
                put("rotation", config.rotationOffset)
                put("screen_brightness", (context.applicationContext as app.camera.agent.bootstrap.CameraAgentApp).currentScreenBrightness())
                put("camera_state", stateStr)
                put("facing", config.facing.name)
                put("width", if (state is CameraState.Active) state.width else config.targetWidth)
                put("height", if (state is CameraState.Active) state.height else config.targetHeight)
                put("fps", config.targetFps)
                put("active_streams", if (state is CameraState.Active) state.activeStreams else 0)
                put("battery", battery)
                put("ip", ip)
                put("http_port", port)
                put("camera_enabled", config.enabled)
                put("photo_url", "http://$ip:$port${settingsRepository.httpPathPrefix}/photo.jpg")
                // Kept for existing attribute consumers; same value as photo_url.
                put("snapshot_url", "http://$ip:$port${settingsRepository.httpPathPrefix}/photo.jpg")
                put("stream_url", "http://$ip:$port${settingsRepository.httpPathPrefix}/video.mjpeg")
            }.toString()

            currentClient.publish(topic, payload, retain = true)
        } catch (e: Exception) {
            AppLog.w("MqttManager: Failed to publish status: ${e.message}")
        }
    }

    private suspend fun publishHomeAssistantDiscovery(c: MqttClient) {
        try {
            val prefix = settingsRepository.mqttTopicPrefix.ifBlank { "camera_agent" }
            val clientId = settingsRepository.mqttClientId.ifBlank { "camera_agent" }
            val stateTopic = "$prefix/$clientId/status"

            val deviceObj = buildJsonObject {
                put("identifiers", clientId)
                put("name", "Android Camera Agent (${Build.MODEL})")
                put("manufacturer", Build.MANUFACTURER)
                put("model", Build.MODEL)
                put("sw_version", "1.0.0")
            }

            // 1. Camera State Sensor
            val stateDiscoveryTopic = "homeassistant/sensor/${clientId}_state/config"
            val stateDiscoveryPayload = buildJsonObject {
                put("name", "Camera State")
                put("unique_id", "${clientId}_camera_state")
                put("state_topic", stateTopic)
                put("value_template", "{{ value_json.camera_state }}")
                put("icon", "mdi:camera")
                put("device", deviceObj)
            }.toString()
            c.publish(stateDiscoveryTopic, stateDiscoveryPayload, retain = true)

            // 2. Battery Sensor
            val batteryDiscoveryTopic = "homeassistant/sensor/${clientId}_battery/config"
            val batteryDiscoveryPayload = buildJsonObject {
                put("name", "Battery Level")
                put("unique_id", "${clientId}_battery")
                put("state_topic", stateTopic)
                put("value_template", "{{ value_json.battery }}")
                put("unit_of_measurement", "%")
                put("device_class", "battery")
                put("device", deviceObj)
            }.toString()
            c.publish(batteryDiscoveryTopic, batteryDiscoveryPayload, retain = true)

            // 3. Active Streams Sensor
            val streamsDiscoveryTopic = "homeassistant/sensor/${clientId}_streams/config"
            val streamsDiscoveryPayload = buildJsonObject {
                put("name", "Active Streams")
                put("unique_id", "${clientId}_streams")
                put("state_topic", stateTopic)
                put("value_template", "{{ value_json.active_streams }}")
                put("state_class", "measurement")
                put("suggested_display_precision", 0)
                put("icon", "mdi:video-wireless")
                put("device", deviceObj)
            }.toString()
            c.publish(streamsDiscoveryTopic, streamsDiscoveryPayload, retain = true)

            val commandTopic = "$prefix/$clientId/set"
            suspend fun control(key: String, type: String, title: String, options: List<String> = emptyList()) {
                c.publish("homeassistant/$type/${clientId}_$key/config", buildJsonObject {
                    put("name", title); put("unique_id", "${clientId}_$key")
                    put("device", deviceObj); put("state_topic", stateTopic)
                    put("command_topic", commandTopic)
                    put("value_template", "{{ value_json.$key }}")
                    when (type) {
                        "switch" -> {
                            put("payload_on", "{\"$key\":true}"); put("payload_off", "{\"$key\":false}")
                            put("state_on", "True"); put("state_off", "False")
                        }
                        "select" -> {
                            put("options", JsonArray(options.map { JsonPrimitive(it) }))
                            put("command_template", "{\"$key\":\"{{ value }}\"}")
                        }
                        "number" -> {
                            put("min", 0); put("max", 100); put("step", 1)
                            put("unit_of_measurement", "%")
                            put("command_template", "{\"$key\":{{ value }}}")
                        }
                    }
                }.toString(), retain = true)
            }
            control("http_enabled", "switch", "HTTP")
            control("mcp_enabled", "switch", "MCP")
            control("camera_mode", "select", "Camera", listOf("back", "front", "disabled"))
            control("rotation", "select", "Rotation", listOf("0", "90", "180", "270"))
            control("screen_brightness", "number", "Screen brightness")

            AppLog.i("MqttManager: Published Home Assistant MQTT Discovery topics")
        } catch (e: Exception) {
            AppLog.w("MqttManager: Failed to publish HA discovery: ${e.message}")
        }
    }

    private fun getBatteryPercentage(): Int {
        return try {
            val intent = context.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
            val level = intent?.getIntExtra(BatteryManager.EXTRA_LEVEL, -1) ?: -1
            val scale = intent?.getIntExtra(BatteryManager.EXTRA_SCALE, -1) ?: -1
            if (level >= 0 && scale > 0) (level * 100) / scale else -1
        } catch (ignored: Exception) {
            -1
        }
    }

    private fun getIpAddress(): String? {
        if (settingsRepository.httpBindAddress != "0.0.0.0") return settingsRepository.httpBindAddress
        try {
            val interfaces = Collections.list(NetworkInterface.getNetworkInterfaces())
            for (itf in interfaces) {
                if (!itf.isUp || itf.isLoopback) continue
                val addrs = Collections.list(itf.inetAddresses)
                for (addr in addrs) {
                    if (!addr.isLoopbackAddress && addr is Inet4Address) {
                        return addr.hostAddress
                    }
                }
            }
        } catch (ignored: Exception) {}
        return null
    }
}
