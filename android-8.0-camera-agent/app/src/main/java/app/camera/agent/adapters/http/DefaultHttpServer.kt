package app.camera.agent.adapters.http

import android.os.Build
import android.os.SystemClock
import app.camera.agent.camera.FrameEncoder
import app.camera.agent.domain.CameraConfigOverride
import app.camera.agent.domain.CameraController
import app.camera.agent.domain.withOverride
import app.camera.agent.domain.CameraState
import app.camera.agent.domain.DeviceStatus
import app.camera.agent.domain.LensFacing
import app.camera.agent.domain.Snapshot
import app.camera.agent.infrastructure.logging.AppLog
import app.camera.agent.infrastructure.preferences.SettingsRepository
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.withTimeoutOrNull
import app.camera.agent.domain.Frame
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import app.camera.agent.adapters.mcp.McpHandler
import java.io.BufferedOutputStream
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketException
import java.util.Base64
import java.util.UUID
import java.util.concurrent.Executors
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit

class DefaultHttpServer(
    private val cameraController: CameraController,
    private val frameEncoder: FrameEncoder,
    private val settingsRepository: SettingsRepository,
    private val getHardwareLevel: () -> String? = { null },
    private val cliAssetProvider: (String) -> ByteArray? = { null },
    private val panelAssetProvider: () -> ByteArray? = { null },
    private val dummyFrameProvider: (() -> ByteArray)? = null,
    private val serverScope: CoroutineScope = CoroutineScope(Dispatchers.IO + Job()),
    private val mcpHandler: McpHandler = McpHandler(
        cameraController = cameraController,
        settingsRepository = settingsRepository,
        getHardwareLevel = getHardwareLevel,
        dummyFrameProvider = dummyFrameProvider,
    ),
) : HttpServer {

    companion object {
        private const val MAX_WORKERS = 8
        private const val SOCKET_TIMEOUT_MS = 10_000
        private const val BOUNDARY = "frameboundary"
        private const val DELIMITER = "--$BOUNDARY"
    }

    private val json = Json {
        ignoreUnknownKeys = true
        encodeDefaults = true
        prettyPrint = false
    }

    @Volatile
    private var _isRunning: Boolean = false
    override val isRunning: Boolean
        get() = _isRunning

    private var serverSocket: ServerSocket? = null
    private var executor: ThreadPoolExecutor? = null
    private var acceptJob: Job? = null

    private val lock = Any()
    private val sockets = java.util.concurrent.ConcurrentHashMap.newKeySet<Socket>()
    private val clients = java.util.concurrent.ConcurrentHashMap<Socket, Boolean>()
    override fun closeDisabledConnections() {
        clients.forEach { (socket, mcp) ->
            if (settingsRepository.manuallyExited ||
                (if (mcp) !settingsRepository.mcpEnabled else !settingsRepository.httpEnabled)) {
                try { socket.close() } catch (_: Exception) {}
            }
        }
    }
    override val httpConnections get() = clients.values.count { !it }
    override val mcpConnections get() = clients.values.count { it }

    override suspend fun start(port: Int) {
        synchronized(lock) {
            if (_isRunning) {
                AppLog.i("HttpServer is already running")
                return
            }

            try {
                val socket = ServerSocket()
                socket.reuseAddress = true
                socket.bind(InetSocketAddress(settingsRepository.httpBindAddress, port))
                serverSocket = socket

                executor = Executors.newFixedThreadPool(MAX_WORKERS) as ThreadPoolExecutor
                _isRunning = true
                AppLog.i("HttpServer started listening on port $port")

                acceptJob = serverScope.launch {
                    acceptLoop(socket)
                }
            } catch (e: Exception) {
                AppLog.e("HttpServer failed to bind to port $port", e)
                _isRunning = false
                throw e
            }
        }
    }

    override suspend fun stop() {
        val toCloseSocket: ServerSocket?
        val toCancelJob: Job?
        val toShutdownExecutor: ThreadPoolExecutor?

        synchronized(lock) {
            if (!_isRunning) return
            _isRunning = false
            AppLog.i("Stopping HttpServer...")

            toCloseSocket = serverSocket
            serverSocket = null

            toCancelJob = acceptJob
            acceptJob = null

            toShutdownExecutor = executor
            executor = null
        }

        try {
            toCloseSocket?.close()
        } catch (ignored: Exception) {}

        toCancelJob?.cancel()

        sockets.forEach { try { it.close() } catch (_: Exception) {} }
        sockets.clear()

        toShutdownExecutor?.shutdownNow()
        try {
            toShutdownExecutor?.awaitTermination(1, TimeUnit.SECONDS)
        } catch (ignored: Exception) {}

        AppLog.i("HttpServer stopped")
    }

    private fun acceptLoop(server: ServerSocket) {
        while (_isRunning && !server.isClosed) {
            try {
                val client = server.accept()
                sockets.add(client)
                val pool = executor
                try {
                    if (!_isRunning || pool == null) {
                        sockets.remove(client)
                        client.close()
                    } else pool.execute { handleClient(client) }
                } catch (_: java.util.concurrent.RejectedExecutionException) {
                    sockets.remove(client)
                    client.close()
                }
            } catch (e: IOException) {
                if (_isRunning) {
                    AppLog.w("HttpServer accept error: ${e.message}")
                }
            }
        }
    }

    private fun handleClient(client: Socket) {
        try {
            client.soTimeout = SOCKET_TIMEOUT_MS
            client.tcpNoDelay = true

            val input = client.getInputStream()
            val output = BufferedOutputStream(client.getOutputStream(), 16 * 1024)

            val requestLine = readLine(input) ?: return
            val parts = requestLine.split(" ")
            if (parts.size < 2) {
                sendError(output, 400, "Bad Request")
                return
            }

            val method = parts[0].uppercase()
            var path = parts[1]
            var rawQuery: String? = null
            val queryIdx = path.indexOf('?')
            if (queryIdx >= 0) {
                rawQuery = path.substring(queryIdx + 1)
                path = path.substring(0, queryIdx)
            }

            path = app.camera.agent.domain.HttpPathPrefix.strip(path, settingsRepository.httpPathPrefix)
                ?: run {
                    sendError(output, 404, "Not Found")
                    return
                }

            val isMcp = path in setOf("/mcp", "/api/mcp", "/api/v1/mcp")
            if (settingsRepository.manuallyExited || if (isMcp) !settingsRepository.mcpEnabled else !settingsRepository.httpEnabled) {
                sendError(output, 404, "Not Found")
                return
            }
            clients[client] = isMcp

            // Parse headers
            var contentLength = 0
            var authHeader: String? = null
            while (true) {
                val line = readLine(input) ?: break
                if (line.isEmpty()) break
                if (line.startsWith("Content-Length:", ignoreCase = true)) {
                    contentLength = line.substring("Content-Length:".length).trim().toIntOrNull() ?: 0
                } else if (line.startsWith("Authorization:", ignoreCase = true)) {
                    authHeader = line.substring("Authorization:".length).trim()
                }
            }

            // Enforce Basic Auth if enabled (exempt health and the panel
            // page itself: the panel loads unauthenticated, probes
            // /api/status, and signs in with Basic Auth from its login view)
            if (settingsRepository.authEnabled && path != "/health" && path != "/panel.html") {
                if (!checkAuth(authHeader)) {
                    sendUnauthorized(output)
                    return
                }
            }

            when {
                path == "/health" -> {
                    sendJson(output, 200, """{"status":"ok"}""")
                }

                path == "/photo.jpg" || path == "/api/v1/photo" -> {
                    val parsed = parseCameraOverride(output, rawQuery)
                    if (parsed.failed) return
                    handlePhoto(output, isHead = (method == "HEAD"), override = parsed.override)
                }

                path == "/snapshot.jpg" || path == "/api/v1/snapshot" -> {
                    sendError(output, 404, "Renamed in v3.0.0: use /photo.jpg")
                }

                path == "/panel.html" -> {
                    handlePanel(output, isHead = (method == "HEAD"))
                }

                path == "/video.mjpeg" || path == "/api/v1/stream.mjpeg" -> {
                    val parsed = parseCameraOverride(output, rawQuery)
                    if (parsed.failed) return
                    handleMjpegStream(client, output, isHead = (method == "HEAD"), override = parsed.override)
                }

                path == "/cli" -> {
                    handleCliIndex(output, isHead = (method == "HEAD"))
                }

                path.startsWith("/cli/") -> {
                    handleCliAsset(output, path.substring("/cli/".length), isHead = (method == "HEAD"))
                }

                path == "/mcp" || path == "/api/mcp" || path == "/api/v1/mcp" -> {
                    if (method == "POST") {
                        val body = readBody(input, contentLength)
                        val response = mcpHandler.handleRequest(body)
                        if (response.isNotEmpty()) {
                            sendJson(output, 200, response)
                        } else {
                            val header = "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n"
                            output.write(header.toByteArray(Charsets.US_ASCII))
                            output.flush()
                        }
                    } else if (method == "GET") {
                        val response = mcpHandler.handleRequest("""{"jsonrpc":"2.0","id":1,"method":"server/discover"}""")
                        sendJson(output, 200, response)
                    } else {
                        sendError(output, 405, "Method Not Allowed")
                    }
                }

                path == "/api/status" || path == "/api/v1/status" -> {
                    handleStatus(output)
                }

                path == "/api/camera" || path == "/api/v1/config" -> {
                    if (method == "GET" || method == "HEAD") {
                        handleGetConfig(output)
                    } else if (method == "POST" || method == "PATCH") {
                        val body = readBody(input, contentLength)
                        handleUpdateConfig(output, body)
                    } else {
                        sendError(output, 405, "Method Not Allowed")
                    }
                }

                path == "/api/v1/warmup" || path == "/api/v1/activate" || path == "/api/warmup" || path == "/api/activate" -> {
                    val body = if (method == "POST" || method == "PATCH") readBody(input, contentLength) else ""
                    handleWarmup(output, body)
                }

                else -> {
                    sendError(output, 404, "Not Found")
                }
            }
        } catch (e: SocketException) {
            // Client hung up or connection reset, normal for MJPEG streaming
        } catch (e: Exception) {
            AppLog.w("Error processing HTTP request: ${e.message}")
        } finally {
            clients.remove(client)
            sockets.remove(client)
            try {
                client.close()
            } catch (ignored: Exception) {}
        }
    }

    private fun checkAuth(authHeader: String?): Boolean {
        if (authHeader == null || !authHeader.startsWith("Basic ", ignoreCase = true)) {
            return false
        }
        val b64 = authHeader.substring(6).trim()
        return try {
            val decoded = String(Base64.getDecoder().decode(b64), Charsets.UTF_8)
            val colonIdx = decoded.indexOf(':')
            if (colonIdx == -1) return false
            val user = decoded.substring(0, colonIdx)
            val pass = decoded.substring(colonIdx + 1)
            user == settingsRepository.authUsername && pass == settingsRepository.authPassword
        } catch (e: Exception) {
            false
        }
    }

    private fun sendUnauthorized(out: OutputStream) {
        val body = """{"error":"Unauthorized"}"""
        val bytes = body.toByteArray(Charsets.UTF_8)
        val header = "HTTP/1.1 401 Unauthorized\r\n" +
                "WWW-Authenticate: Basic realm=\"CameraAgent\"\r\n" +
                "Content-Type: application/json; charset=utf-8\r\n" +
                "Content-Length: ${bytes.size}\r\n" +
                "Cache-Control: no-cache, no-store\r\n" +
                "Connection: close\r\n\r\n"
        out.write(header.toByteArray(Charsets.US_ASCII))
        out.write(bytes)
        out.flush()
    }

    private fun handlePanel(out: OutputStream, isHead: Boolean = false) {
        val bytes = panelAssetProvider()
        if (bytes == null) {
            sendError(out, 404, "Panel is not embedded in this build")
            return
        }
        val header = "HTTP/1.1 200 OK\r\n" +
                "Content-Type: text/html; charset=utf-8\r\n" +
                "Content-Length: ${bytes.size}\r\n" +
                "Cache-Control: no-cache, no-store\r\n" +
                "Connection: close\r\n\r\n"
        out.write(header.toByteArray(Charsets.US_ASCII))
        if (!isHead) out.write(bytes)
        out.flush()
    }

    private fun handlePhoto(out: OutputStream, isHead: Boolean = false, override: CameraConfigOverride? = null) {
        if (!cameraController.config.value.enabled) {
            val dummyBytes = dummyFrameProvider?.invoke() ?: DummyFrameGenerator.createDummyJpeg()
            val header = "HTTP/1.1 200 OK\r\n" +
                    "Content-Type: image/jpeg\r\n" +
                    "Content-Length: ${dummyBytes.size}\r\n" +
                    "Cache-Control: no-cache, no-store, must-revalidate\r\n" +
                    "Connection: close\r\n\r\n"

            out.write(header.toByteArray(Charsets.US_ASCII))
            if (!isHead) {
                out.write(dummyBytes)
            }
            out.flush()
            return
        }

        if (isHead) {
            val header = "HTTP/1.1 200 OK\r\n" +
                    "Content-Type: image/jpeg\r\n" +
                    "Cache-Control: no-cache, no-store, must-revalidate\r\n" +
                    "Connection: close\r\n\r\n"
            out.write(header.toByteArray(Charsets.US_ASCII))
            out.flush()
            return
        }

        try {
            val snapshot: Snapshot = runBlocking {
                cameraController.takeSnapshot(override)
            }

            val header = "HTTP/1.1 200 OK\r\n" +
                    "Content-Type: image/jpeg\r\n" +
                    "Content-Length: ${snapshot.jpegBytes.size}\r\n" +
                    "Cache-Control: no-cache, no-store, must-revalidate\r\n" +
                    "Connection: close\r\n\r\n"

            out.write(header.toByteArray(Charsets.US_ASCII))
            out.write(snapshot.jpegBytes)
            out.flush()
        } catch (e: SecurityException) {
            sendError(out, 403, e.message ?: "Camera access denied")
        } catch (e: Exception) {
            AppLog.e("Failed to capture snapshot for HTTP request: ${e.message}", e)
            sendError(out, 503, "Camera Unavailable: ${e.message}")
        }
    }

    private fun handleMjpegStream(client: Socket, out: OutputStream, isHead: Boolean = false, override: CameraConfigOverride? = null) {
        if (override?.facing == LensFacing.FRONT && settingsRepository.frontCameraDisabled) {
            sendError(out, 403, "Front camera is disabled on the device")
            return
        }
        val header = "HTTP/1.1 200 OK\r\n" +
                "Content-Type: multipart/x-mixed-replace; boundary=$BOUNDARY\r\n" +
                "Cache-Control: no-cache, no-store, must-revalidate\r\n" +
                "Connection: close\r\n\r\n"
        out.write(header.toByteArray(Charsets.US_ASCII))
        out.flush()
        if (isHead) return
        client.soTimeout = 0
        val token = "mjpeg_${UUID.randomUUID().toString().take(8)}"
        var lastSentTime = 0L
        var lastFrameAt = SystemClock.elapsedRealtime()
        try {
            runBlocking {
                val frames = Channel<Frame>(Channel.CONFLATED)
                var collector: Job? = null
                try {
                    while (_isRunning && !client.isClosed) {
                        val jpegBytes: ByteArray
                        if (!cameraController.config.value.enabled) {
                            collector?.cancelAndJoin()
                            collector = null
                            while (frames.tryReceive().isSuccess) { /* discard old real frames */ }
                            jpegBytes = dummyFrameProvider?.invoke() ?: DummyFrameGenerator.createDummyJpeg()
                        } else {
                            if (collector == null) {
                                val flow = try { cameraController.openStream(token, override) }
                                catch (e: app.camera.agent.domain.CameraDisabledException) { continue }
                                collector = launch { flow.collect { frames.trySend(it) } }
                            }
                            val frame = withTimeoutOrNull(500) { frames.receive() }
                            if (frame == null) {
                                // A local privacy transition may invalidate the coordinator's old stream.
                                if (SystemClock.elapsedRealtime() - lastFrameAt > 5000) {
                                    collector?.cancelAndJoin()
                                    collector = null
                                    lastFrameAt = SystemClock.elapsedRealtime()
                                }
                                continue
                            }
                            lastFrameAt = SystemClock.elapsedRealtime()
                            if (!cameraController.config.value.enabled) continue
                            val now = SystemClock.elapsedRealtime()
                            val effective = cameraController.config.value.withOverride(override)
                            val interval = 1000L / effective.targetFps.coerceIn(1, 30)
                            if (now - lastSentTime < interval - 8) continue
                            lastSentTime = now
                            jpegBytes = frameEncoder.encodeToJpeg(frame, effective.jpegQuality)
                            if (!cameraController.config.value.enabled) continue
                        }
                        val partHeader = "$DELIMITER\r\nContent-Type: image/jpeg\r\n" +
                                "Content-Length: ${jpegBytes.size}\r\n\r\n"
                        out.write(partHeader.toByteArray(Charsets.US_ASCII))
                        out.write(jpegBytes)
                        out.write("\r\n".toByteArray(Charsets.US_ASCII))
                        out.flush()
                        if (!cameraController.config.value.enabled) delay(500)
                    }
                } finally {
                    collector?.cancelAndJoin()
                    frames.close()
                    cameraController.closeStream(token)
                }
            }
        } catch (e: Exception) {
            AppLog.d("MJPEG stream closed: ${e.message}")
        }
    }

    /**
     * Parse temporary camera settings from a query string, e.g.
     * `?facing=front&targetWidth=1920&jpegQuality=90`. They apply to
     * this request only and never change the stored configuration.
     * The result's override is null when no camera parameter is
     * present; `failed` is set after sending a 400 for an invalid
     * value.
     */
    private class OverrideParse(val override: CameraConfigOverride?, val failed: Boolean)

    private fun parseCameraOverride(out: OutputStream, rawQuery: String?): OverrideParse {
        var parseFailed = false
        if (rawQuery.isNullOrEmpty()) return OverrideParse(null, false)
        val params = mutableMapOf<String, String>()
        for (pair in rawQuery.split('&')) {
            if (pair.isEmpty()) continue
            val eq = pair.indexOf('=')
            val key = if (eq >= 0) pair.substring(0, eq) else pair
            val value = if (eq >= 0) pair.substring(eq + 1) else ""
            params[urlDecode(key)] = urlDecode(value)
        }

        fun intParam(name: String, min: Int, max: Int): Int? {
            val raw = params[name] ?: return null
            val v = raw.toIntOrNull()
            if (v == null || v < min || v > max) {
                parseFailed = true
                sendError(out, 400, "Invalid $name '$raw' (want an integer $min..$max)")
                return null
            }
            return v
        }

        var facing: LensFacing? = null
        params["facing"]?.let { raw ->
            facing = try {
                LensFacing.valueOf(raw.uppercase())
            } catch (e: Exception) {
                sendError(out, 400, "Invalid facing '$raw' (want back, front or external)")
                return OverrideParse(null, true)
            }
        }
        val override = CameraConfigOverride(
            facing = facing,
            targetWidth = intParam("targetWidth", 16, 16384),
            targetHeight = intParam("targetHeight", 16, 16384),
            targetFps = intParam("targetFps", 1, 240),
            jpegQuality = intParam("jpegQuality", 10, 100),
            rotationOffset = intParam("rotationOffset", -360, 360),
        )
        if (parseFailed) return OverrideParse(null, true)
        return OverrideParse(if (override.isEmpty) null else override, false)
    }

    private fun urlDecode(s: String): String =
        try {
            java.net.URLDecoder.decode(s, "UTF-8")
        } catch (e: Exception) {
            s
        }

    // --- CLI downloads -------------------------------------------------------

    private val cliAssets = listOf(
        "camera-agent-cli-linux-x86_64.tar.gz",
        "camera-agent-cli-linux-aarch64.tar.gz",
        "camera-agent-cli-macos-x86_64.tar.gz",
        "camera-agent-cli-macos-aarch64.tar.gz",
        "camera-agent-cli-windows-x86_64.zip",
        "SHA256SUMS.txt",
        "install-cli.sh",
    )

    private fun handleCliIndex(out: OutputStream, isHead: Boolean = false) {
        val embedded = cliAssetProvider("SHA256SUMS.txt") != null
        val links = cliAssets.joinToString("\n") { name ->
            "<li><a href=\"cli/$name\">$name</a></li>"
        }
        val body = """
            <!DOCTYPE html>
            <html><head><meta charset="utf-8"><title>camera-agent CLI</title></head>
            <body>
            <h1>camera-agent CLI</h1>
            <p>Download the command-line client for your computer, then control
            this camera from a terminal or script. Start with
            <code>camera-agent guide</code>.</p>
            ${if (embedded) "<ul>\n$links\n</ul>" else "<p>CLI binaries are not embedded in this build.</p>"}
            <p>Install from this device (Linux/macOS):</p>
            <pre id="install">curl -fsSL <span class="base"></span>/install-cli.sh | CAMERA_AGENT_CLI_BASE=<span class="base"></span> sh</pre>
            <script>
            document.querySelectorAll('.base').forEach(function(el){ el.textContent = location.origin + location.pathname.replace(/\/$/,''); });
            </script>
            </body></html>
            """.trimIndent()
        val bytes = body.toByteArray(Charsets.UTF_8)
        val header = "HTTP/1.1 200 OK\r\n" +
                "Content-Type: text/html; charset=utf-8\r\n" +
                "Content-Length: ${bytes.size}\r\n" +
                "Cache-Control: no-cache, no-store\r\n" +
                "Connection: close\r\n\r\n"
        out.write(header.toByteArray(Charsets.US_ASCII))
        if (!isHead) out.write(bytes)
        out.flush()
    }

    private fun handleCliAsset(out: OutputStream, name: String, isHead: Boolean = false) {
        if (name !in cliAssets) {
            sendError(out, 404, "Not Found")
            return
        }
        val bytes = cliAssetProvider(name)
        if (bytes == null) {
            sendError(out, 404, "CLI assets are not embedded in this build")
            return
        }
        val contentType = when {
            name.endsWith(".tar.gz") -> "application/gzip"
            name.endsWith(".zip") -> "application/zip"
            name.endsWith(".sh") -> "text/x-shellscript; charset=utf-8"
            else -> "text/plain; charset=utf-8"
        }
        val header = "HTTP/1.1 200 OK\r\n" +
                "Content-Type: $contentType\r\n" +
                "Content-Disposition: attachment; filename=\"$name\"\r\n" +
                "Content-Length: ${bytes.size}\r\n" +
                "Cache-Control: no-cache, no-store\r\n" +
                "Connection: close\r\n\r\n"
        out.write(header.toByteArray(Charsets.US_ASCII))
        if (!isHead) out.write(bytes)
        out.flush()
    }

    private fun handleStatus(out: OutputStream) {
        val state = cameraController.state.value
        val config = cameraController.config.value

        val deviceStatus = DeviceStatus(
            cameraState = when (state) {
                is CameraState.Disabled -> "Disabled"
                is CameraState.Closed -> "Closed"
                is CameraState.Opening -> "Opening"
                is CameraState.Active -> "Active"
                is CameraState.Retained -> "Retained"
                is CameraState.Closing -> "Closing"
                is CameraState.Failed -> "Failed"
            },
            cameraId = (state as? CameraState.Active)?.cameraId ?: (state as? CameraState.Retained)?.cameraId,
            facing = config.facing,
            width = (state as? CameraState.Active)?.width ?: config.targetWidth,
            height = (state as? CameraState.Active)?.height ?: config.targetHeight,
            fps = config.targetFps,
            jpegQuality = config.jpegQuality,
            activeStreams = (state as? CameraState.Active)?.activeStreams ?: 0,
            lastFrameTimestampNs = null,
            lastError = (state as? CameraState.Failed)?.reason,
            cameraEnabled = config.enabled,
            androidSdk = Build.VERSION.SDK_INT,
            hardwareLevel = getHardwareLevel(),
        )

        val jsonStr = json.encodeToString(DeviceStatus.serializer(), deviceStatus)
        sendJson(out, 200, jsonStr)
    }

    private fun handleGetConfig(out: OutputStream) {
        val config = cameraController.config.value
        val jsonStr = json.encodeToString(app.camera.agent.domain.CameraConfig.serializer(), config)
        sendJson(out, 200, jsonStr)
    }

    private fun handleUpdateConfig(out: OutputStream, body: String) {
        try {
            val jsonElement = json.parseToJsonElement(body).jsonObject
            var current = cameraController.config.value

            if ("enabled" in jsonElement) {
                sendError(out, 403, "Camera enable/disable is device-only")
                return
            }
            // Validate every field before applying any of them, mirroring the
            // Legacy app and the temporary capture parameters: a present but
            // out-of-range or non-integer value is a 400, never a silent clamp
            // or ignore. targetFps within 1..240 is accepted and stored at
            // this app's effective pace cap (60), like Legacy stores at 30;
            // the response reports the effective value.
            var validationError: String? = null

            var facing: LensFacing? = null
            jsonElement["facing"]?.let { el ->
                val prim = el as? JsonPrimitive
                val parsed = prim?.takeIf { it.isString }?.content?.uppercase()?.let {
                    try { LensFacing.valueOf(it) } catch (e: IllegalArgumentException) { null }
                }
                if (parsed == null) {
                    validationError = "facing must be back, front or external"
                } else {
                    facing = parsed
                }
            }

            fun intField(name: String, range: IntRange): Int? {
                val el = jsonElement[name] ?: return null
                val prim = el as? JsonPrimitive
                val value = prim?.takeIf { !it.isString }?.intOrNull
                if (value == null || value !in range) {
                    if (validationError == null) {
                        validationError = "$name must be an integer between ${range.first} and ${range.last}"
                    }
                    return null
                }
                return value
            }

            val targetWidth = intField("targetWidth", 16..16384)
            val targetHeight = intField("targetHeight", 16..16384)
            val targetFps = intField("targetFps", 1..240)
            val jpegQuality = intField("jpegQuality", 10..100)
            val rotationOffset = intField("rotationOffset", -360..360)
            val retentionGrace = intField("retentionGracePeriodSec", 0..3600)
                ?: intField("retention_grace_sec", 0..3600)

            if (validationError != null) {
                sendError(out, 400, validationError!!)
                return
            }

            facing?.let { current = current.copy(facing = it) }
            targetWidth?.let { current = current.copy(targetWidth = it) }
            targetHeight?.let { current = current.copy(targetHeight = it) }
            targetFps?.let { current = current.copy(targetFps = it.coerceIn(1, 60)) }
            jpegQuality?.let { current = current.copy(jpegQuality = it) }
            rotationOffset?.let { current = current.copy(rotationOffset = it) }
            retentionGrace?.let { current = current.copy(retentionGracePeriodSec = it) }

            val updated = runBlocking {
                val res = cameraController.updateConfig(current)
                res
            }

            val jsonStr = json.encodeToString(app.camera.agent.domain.CameraConfig.serializer(), updated)
            sendJson(out, 200, jsonStr)
        } catch (e: SecurityException) {
            sendError(out, 403, e.message ?: "Camera access denied")
        } catch (e: Exception) {
            sendError(out, 400, "Invalid JSON: ${e.message}")
        }
    }

    private fun handleWarmup(out: OutputStream, body: String) {
        if (!cameraController.config.value.enabled) {
            sendError(out, 503, "Camera service is suspended")
            return
        }

        var durationMs = 5000L
        if (body.isNotEmpty()) {
            try {
                val jsonElement = json.parseToJsonElement(body).jsonObject
                val durationSec = jsonElement["durationSec"]?.jsonPrimitive?.intOrNull
                    ?: jsonElement["duration"]?.jsonPrimitive?.intOrNull
                if (durationSec != null && durationSec > 0) {
                    durationMs = (durationSec * 1000L).coerceIn(1000L, 60_000L)
                }
            } catch (ignored: Exception) {}
        }

        try {
            runBlocking {
                cameraController.warmup(durationMs)
            }
            val response = """{"status":"ok","cameraState":"Active","warmupDurationMs":$durationMs,"message":"Camera activated and warming up"}"""
            sendJson(out, 200, response)
        } catch (e: Exception) {
            AppLog.e("Failed to warmup camera: ${e.message}", e)
            sendError(out, 503, "Failed to activate camera: ${e.message}")
        }
    }

    private fun sendJson(out: OutputStream, status: Int, json: String) {
        val bytes = json.toByteArray(Charsets.UTF_8)
        val statusText = when (status) {
            200 -> "OK"
            400 -> "Bad Request"
            404 -> "Not Found"
            405 -> "Method Not Allowed"
            503 -> "Service Unavailable"
            else -> "Response"
        }
        val header = "HTTP/1.1 $status $statusText\r\n" +
                "Content-Type: application/json; charset=utf-8\r\n" +
                "Content-Length: ${bytes.size}\r\n" +
                "Cache-Control: no-cache, no-store\r\n" +
                "Connection: close\r\n\r\n"
        out.write(header.toByteArray(Charsets.US_ASCII))
        out.write(bytes)
        out.flush()
    }

    private fun sendError(out: OutputStream, status: Int, message: String) {
        val body = """{"error":"$message"}"""
        sendJson(out, status, body)
    }

    private fun readLine(input: InputStream): String? {
        val baos = ByteArrayOutputStream()
        var b: Int
        while (input.read().also { b = it } != -1) {
            if (b == '\n'.code) {
                val str = baos.toString("US-ASCII")
                return if (str.endsWith("\r")) str.substring(0, str.length - 1) else str
            }
            baos.write(b)
        }
        return if (baos.size() == 0) null else baos.toString("US-ASCII")
    }

    private fun readBody(input: InputStream, length: Int): String {
        if (length <= 0) return ""
        val bytes = ByteArray(length)
        var totalRead = 0
        while (totalRead < length) {
            val r = input.read(bytes, totalRead, length - totalRead)
            if (r == -1) break
            totalRead += r
        }
        return String(bytes, 0, totalRead, Charsets.UTF_8)
    }
}
