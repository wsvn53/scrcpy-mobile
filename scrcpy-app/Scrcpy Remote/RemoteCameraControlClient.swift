//
//  RemoteCameraControlClient.swift
//  Scrcpy Remote
//
//  Lightweight SCMC v1 TCP control client (multiplexed on Android port 19527).
//  Maintains a low-overhead subscription connection for EVT_CAMERA_STATE updates
//  with zero AVCaptureSession usage while idle.
//

import Foundation
import Network

public final class RemoteCameraControlClient {
    public var onConnected: (() -> Void)?
    public var onDisconnected: (() -> Void)?
    public var onCameraStateEvent: ((RemoteCameraControlEvent) -> Void)?
    public var onHapticEvent: ((RemoteHapticEvent) -> Void)?

    private let queue = DispatchQueue(label: "com.scrcpy.remote.camera.control", qos: .userInteractive)

    private var isDesired = false
    private var targetHost: String = ""
    private var targetPort: UInt16 = RemoteCameraHeader.defaultPort
    private var connection: NWConnection?
    private var isConnectionReady = false
    private var parser = RemoteCameraControlFrameParser()

    private var reconnectAttempt: Int = 0
    private var reconnectWorkItem: DispatchWorkItem?
    private var pingTimer: DispatchSourceTimer?
    private var lastReceiveUptimeNs: UInt64 = 0
    private var lastPingSentUptimeNs: UInt64 = 0

    // Progressive reconnect backoff schedule: avoids hammering ports when Android SCMC receiver isn't running.
    private let reconnectDelays: [TimeInterval] = [1.0, 2.0, 5.0, 10.0, 20.0, 30.0, 60.0]
    private let pingIntervalSeconds: TimeInterval = 15.0
    private let staleTimeoutNs: UInt64 = 48_000_000_000 // > 3 missed 15s pings
    private var isPausedForBackground = false
    private var lastLoggedFailureKey: String = ""
    private var lifecycleObservers: [NSObjectProtocol] = []

    public init() {
        let bg = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.pauseForBackground()
        }
        let fg = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.resumeFromBackground()
        }
        lifecycleObservers = [bg, fg]
    }

    deinit {
        for observer in lifecycleObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        stop()
    }

    private func pauseForBackground() {
        queue.async { [weak self] in
            guard let self, self.isDesired, !self.isPausedForBackground else { return }
            self.isPausedForBackground = true
            self.reconnectWorkItem?.cancel()
            self.reconnectWorkItem = nil
            self.stopPingTimerLocked()
            self.teardownConnectionOnly(notifyDisconnect: false)
        }
    }

    private func resumeFromBackground() {
        queue.async { [weak self] in
            guard let self, self.isDesired, self.isPausedForBackground else { return }
            self.isPausedForBackground = false
            self.reconnectAttempt = 0
            self.lastLoggedFailureKey = ""
            if self.connection == nil {
                self.openConnectionLocked()
            }
        }
    }

    /// Starts or updates the lightweight SCMC control connection.
    /// If already running for the exact same `host:port`, this is a no-op.
    public func start(host: String, port: UInt16) {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty, port > 0 else {
            stop()
            return
        }

        queue.async { [weak self] in
            guard let self = self else { return }
            if self.isDesired && self.targetHost == trimmedHost && self.targetPort == port && self.connection != nil {
                return
            }

            print("📡 [RemoteCameraControl] Starting SCMC control client -> \(trimmedHost):\(port)")
            self.targetHost = trimmedHost
            self.targetPort = port
            self.isDesired = true
            self.reconnectAttempt = 0
            self.reconnectWorkItem?.cancel()
            self.reconnectWorkItem = nil
            self.teardownConnectionOnly(notifyDisconnect: false)
            self.openConnectionLocked()
        }
    }

    /// Immediately disconnects and cancels all timers/retries.
    public func stop() {
        queue.async { [weak self] in
            guard let self = self else { return }
            let wasDesired = self.isDesired
            self.isDesired = false
            self.targetHost = ""
            self.reconnectAttempt = 0
            self.reconnectWorkItem?.cancel()
            self.reconnectWorkItem = nil
            self.stopPingTimerLocked()
            self.teardownConnectionOnly(notifyDisconnect: wasDesired)
            if wasDesired {
                print("📡 [RemoteCameraControl] Stopped SCMC control client")
            }
        }
    }

    // MARK: - Connection Lifecycle (queue only)

    private func openConnectionLocked() {
        guard isDesired, !targetHost.isEmpty, let nwPort = NWEndpoint.Port(rawValue: targetPort) else {
            return
        }

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.connectionTimeout = 5

        let parameters = NWParameters(tls: nil, tcp: tcpOptions)
        parameters.prohibitedInterfaceTypes = []

        let newConnection = NWConnection(host: NWEndpoint.Host(targetHost), port: nwPort, using: parameters)
        self.connection = newConnection
        self.isConnectionReady = false
        self.parser.reset()

        newConnection.stateUpdateHandler = { [weak self, weak newConnection] state in
            guard let self = self, let conn = newConnection, self.connection === conn else { return }
            self.handleConnectionStateLocked(state, for: conn)
        }

        newConnection.start(queue: queue)
    }

    private func handleConnectionStateLocked(_ state: NWConnection.State, for conn: NWConnection) {
        switch state {
        case .ready:
            isConnectionReady = true
            reconnectAttempt = 0
            reconnectWorkItem?.cancel()
            reconnectWorkItem = nil
            parser.reset()
            let nowNs = DispatchTime.now().uptimeNanoseconds
            lastReceiveUptimeNs = nowNs
            lastPingSentUptimeNs = 0

            print("✅ [RemoteCameraControl] Connected to \(targetHost):\(targetPort), sending CMD_SUBSCRIBE")

            DispatchQueue.main.async { [weak self] in
                self?.onConnected?()
            }

            // Send 8-byte SCMC CMD_SUBSCRIBE handshake immediately.
            sendControlPacketLocked(RemoteCameraControlPacket.makeSubscribePacket(), on: conn, label: "CMD_SUBSCRIBE")
            startPingTimerLocked()
            receiveNextChunkLocked(on: conn)

        case .waiting(let error):
            let key = "waiting:\(error.localizedDescription)"
            if key != lastLoggedFailureKey || reconnectAttempt <= 2 {
                lastLoggedFailureKey = key
                print("⏳ [RemoteCameraControl] Waiting (\(error.localizedDescription)); backing off reconnect")
            }
            handleTransientFailureLocked()

        case .failed(let error):
            let key = "failed:\(error.localizedDescription)"
            if key != lastLoggedFailureKey || reconnectAttempt <= 2 {
                lastLoggedFailureKey = key
                print("⚠️ [RemoteCameraControl] Failed (\(error.localizedDescription)); backing off reconnect")
            }
            handleTransientFailureLocked()

        case .cancelled:
            isConnectionReady = false

        default:
            break
        }
    }

    private func handleTransientFailureLocked() {
        let wasReady = isConnectionReady
        stopPingTimerLocked()
        teardownConnectionOnly(notifyDisconnect: wasReady)
        scheduleReconnectLocked()
    }

    private func scheduleReconnectLocked() {
        guard isDesired, !isPausedForBackground else { return }

        let delay = reconnectDelays[min(reconnectAttempt, reconnectDelays.count - 1)]
        reconnectAttempt += 1

        reconnectWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isDesired, !self.isPausedForBackground else { return }
            self.openConnectionLocked()
        }
        reconnectWorkItem = item
        if reconnectAttempt <= 3 || reconnectAttempt % 5 == 0 {
            print("🔄 [RemoteCameraControl] Reconnecting in \(delay)s (attempt #\(reconnectAttempt))")
        }
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func teardownConnectionOnly(notifyDisconnect: Bool) {
        isConnectionReady = false
        parser.reset()
        if let conn = connection {
            conn.stateUpdateHandler = nil
            conn.cancel()
            connection = nil
        }
        if notifyDisconnect {
            DispatchQueue.main.async { [weak self] in
                self?.onDisconnected?()
            }
        }
    }

    // MARK: - Send / Heartbeat / Receive (queue only)

    private func sendControlPacketLocked(_ data: Data, on conn: NWConnection, label: String) {
        guard isDesired, isConnectionReady, connection === conn else { return }
        conn.send(content: data, completion: .contentProcessed { [weak self, weak conn] error in
            guard let self = self, let conn = conn, self.connection === conn else { return }
            if let error = error {
                print("⚠️ [RemoteCameraControl] Send \(label) failed: \(error.localizedDescription)")
                self.handleTransientFailureLocked()
            }
        })
    }

    private func startPingTimerLocked() {
        stopPingTimerLocked()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + pingIntervalSeconds, repeating: pingIntervalSeconds)
        timer.setEventHandler { [weak self] in
            guard let self = self,
                  self.isDesired,
                  self.isConnectionReady,
                  let conn = self.connection else { return }

            let nowNs = DispatchTime.now().uptimeNanoseconds
            if self.lastPingSentUptimeNs > 0 && nowNs >= self.lastReceiveUptimeNs {
                let silentDuration = nowNs - self.lastReceiveUptimeNs
                if silentDuration >= self.staleTimeoutNs {
                    print("⚠️ [RemoteCameraControl] Ping timeout (silent \(silentDuration / 1_000_000_000)s); reconnecting")
                    self.handleTransientFailureLocked()
                    return
                }
            }

            self.lastPingSentUptimeNs = nowNs
            self.sendControlPacketLocked(RemoteCameraControlPacket.makePingPacket(), on: conn, label: "CMD_PING")
        }
        pingTimer = timer
        timer.resume()
    }

    private func stopPingTimerLocked() {
        pingTimer?.cancel()
        pingTimer = nil
    }

    private func receiveNextChunkLocked(on conn: NWConnection) {
        guard isDesired, isConnectionReady, connection === conn else { return }

        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self, weak conn] content, _, isComplete, error in
            guard let self = self, let conn = conn, self.connection === conn else { return }

            if let data = content, !data.isEmpty {
                self.lastReceiveUptimeNs = DispatchTime.now().uptimeNanoseconds
                do {
                    let messages = try self.parser.append(data)
                    for message in messages {
                        self.handleParsedMessageLocked(message)
                    }
                } catch {
                    print("❌ [RemoteCameraControl] Protocol parse error: \(error.localizedDescription); reconnecting")
                    self.handleTransientFailureLocked()
                    return
                }
            }

            if let error = error {
                print("⚠️ [RemoteCameraControl] Receive error: \(error.localizedDescription)")
                self.handleTransientFailureLocked()
                return
            }

            if isComplete {
                print("ℹ️ [RemoteCameraControl] Server closed SCMC control stream; reconnecting")
                self.handleTransientFailureLocked()
                return
            }

            self.receiveNextChunkLocked(on: conn)
        }
    }

    private func handleParsedMessageLocked(_ message: RemoteCameraControlMessage) {
        switch message {
        case .pong:
            break
        case .cameraState(let event):
            print("📷 [RemoteCameraControl] EVT_CAMERA_STATE state=\(event.state) flags=0x\(String(event.flags.rawValue, radix: 16)) size=\(event.targetWidth)x\(event.targetHeight) streams=\(event.activeStreams) seq=\(event.seq)")
            DispatchQueue.main.async { [weak self] in
                self?.onCameraStateEvent?(event)
            }
        case .haptic(let event):
            DispatchQueue.main.async { [weak self] in
                self?.onHapticEvent?(event)
            }
        case .unknown(let type, let payload):
            print("ℹ️ [RemoteCameraControl] Ignoring unknown SCMC message type=0x\(String(type, radix: 16)) len=\(payload.count)")
        }
    }
}
