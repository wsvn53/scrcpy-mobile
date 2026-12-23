//
//  NativeVirtualAppAudioPlayer.swift
//  Scrcpy Remote
//
//  On-demand, per-window independent Android audio stream player for native
//  multi-window virtual apps.
//  - Spawns a lightweight audio-only `scrcpy-server` v5.2 session
//    (`video=false audio=true audio_codec=raw control=false`) over its own
//    isolated `scid` and ADB localabstract socket, so toggling audio on/off
//    NEVER interrupts or restarts the window's live video stream!
//  - Decodes raw 48 kHz stereo 16-bit LE PCM frames directly into
//    `AVAudioEngine` + `AVAudioPlayerNode` with bounded low-latency buffering
//    (<= 85 ms) and `.mixWithOthers` so multiple phones / windows can play
//    independently without interrupting each other.
//

import AVFoundation
import Foundation

public enum VirtualAppAudioState: Equatable {
    case muted
    case connecting
    case streaming
    case error(String)

    public var isActive: Bool {
        switch self {
        case .connecting, .streaming: return true
        default: return false
        }
    }
}

public enum ScrcpyRawAudioProtocol {
    public static let rawCodecID: UInt32 = 0x0072_6177 // "raw"
    public static let disabledCodecID: UInt32 = 0x0000_0000
    public static let errorCodecID: UInt32 = 0x0000_0001
    public static let sampleRate: Double = 48_000.0
    public static let channels: UInt32 = 2

    /// Builds the lightweight audio-only `scrcpy-server` v5.2 shell command.
    public static func buildAudioServerCommand(scid: UInt32) -> String {
        let scidHex = String(format: "%08x", scid & 0x7FFF_FFFF)
        let args = [
            "CLASSPATH=\(ScrcpyV4ServerLaunchConfig.deviceJarPath)",
            "app_process",
            "/",
            "com.genymobile.scrcpy.Server",
            ScrcpyV4ServerLaunchConfig.serverVersion,
            "scid=\(scidHex)",
            "log_level=info",
            "tunnel_forward=true",
            "video=false",
            "audio=true",
            "audio_codec=raw",
            "control=false",
            "cleanup=false",
            "send_device_meta=true",
            "send_stream_meta=true",
            "send_frame_meta=true"
        ]
        return args.joined(separator: " ")
    }

    /// Converts 16-bit Little-Endian interleaved stereo PCM bytes into a non-interleaved
    /// Float32 `AVAudioPCMBuffer` ready for `AVAudioPlayerNode.scheduleBuffer`.
    public static func makeFloat32PCMBuffer(fromLE16Interleaved data: Data, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let bytesPerStereoFrame = 4 // 2 channels * 2 bytes (Int16)
        let frameCount = data.count / bytesPerStereoFrame
        guard frameCount > 0 else { return nil }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)) else {
            return nil
        }
        buffer.frameLength = AVAudioFrameCount(frameCount)
        guard let chData = buffer.floatChannelData else { return nil }
        let left = chData[0]
        let right = chData[1]
        let scale: Float = 1.0 / 32768.0

        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for i in 0..<frameCount {
                let offset = i * 4
                let lRaw = Int16(bitPattern: UInt16(base[offset]) | (UInt16(base[offset + 1]) << 8))
                let rRaw = Int16(bitPattern: UInt16(base[offset + 2]) | (UInt16(base[offset + 3]) << 8))
                left[i] = Float(lRaw) * scale
                right[i] = Float(rRaw) * scale
            }
        }
        return buffer
    }
}

public final class NativeVirtualAppAudioPlayer {
    public var onStateChanged: ((VirtualAppAudioState) -> Void)?

    private let stateLock = NSLock()
    private var isStopped = true
    private var generation: UInt64 = 0
    private var scid: UInt32?
    private var serverShellSocket: ADBPOSIXSocket?
    private var audioSocket: ADBPOSIXSocket?
    private var activeSerial: String = ""

    private var audioEngine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private let pcmFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: ScrcpyRawAudioProtocol.sampleRate,
        channels: ScrcpyRawAudioProtocol.channels,
        interleaved: false
    )!

    private let pendingBuffersLock = NSLock()
    private var queuedBufferCount: Int = 0
    private let maxQueuedBuffers: Int = 5 // ~100ms hard latency cap

    private let ioQueue = DispatchQueue(label: "com.scrcpy.remote.virtualapp.audio", qos: .userInteractive)
    private let teardownQueue = DispatchQueue(label: "com.scrcpy.remote.virtualapp.audio.teardown", qos: .utility)

    public init() {}

    deinit {
        stop()
    }

    public func start(serial: String, listenPort: Int) {
        stop(emitMuted: false)
        stateLock.lock()
        isStopped = false
        generation &+= 1
        let activeGen = generation
        activeSerial = serial
        stateLock.unlock()

        emit(.connecting)

        ioQueue.async { [weak self] in
            self?.runAudioPipeline(serial: serial, listenPort: listenPort, generation: activeGen)
        }
    }

    public func stop(emitMuted: Bool = true) {
        stateLock.lock()
        let wasStopped = isStopped
        isStopped = true
        generation &+= 1
        let sShell = serverShellSocket
        let sAudio = audioSocket
        let ownedSCID = scid
        let serial = activeSerial
        let node = playerNode
        let engine = audioEngine
        serverShellSocket = nil
        audioSocket = nil
        scid = nil
        playerNode = nil
        audioEngine = nil
        stateLock.unlock()

        pendingBuffersLock.lock()
        queuedBufferCount = 0
        pendingBuffersLock.unlock()

        // Close sockets and stop AVAudioEngine off the main thread to avoid UI stalls.
        teardownQueue.async {
            sAudio?.close()
            sShell?.close()
            node?.stop()
            engine?.stop()
        }

        if let ownedSCID {
            NativeVirtualAppResourceAllocator.shared.releaseSCID(ownedSCID)
            if !serial.isEmpty {
                let scidHex = String(format: "%08x", ownedSCID & 0x7FFF_FFFF)
                let listenPort = Int(ADBClient.shared().listenPort)
                DispatchQueue.global(qos: .utility).async {
                    guard let killer = try? ADBPOSIXSocket.connectLocalADB(port: listenPort, timeoutSeconds: 2.0) else { return }
                    defer { killer.close() }
                    try? killer.switchTransport(serial: serial)
                    try? killer.sendADBRequest("shell:pkill -f 'scid=\(scidHex)' >/dev/null 2>&1 || true")
                    _ = killer.readChunk(maxBytes: 256)
                }
            }
        }

        if emitMuted && !wasStopped {
            emit(.muted)
        }
    }

    private func isCancelled(generation expected: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isStopped || generation != expected
    }

    private func emit(_ state: VirtualAppAudioState) {
        DispatchQueue.main.async { [weak self] in
            self?.onStateChanged?(state)
        }
    }

    private func setupAudioEngine(generation: UInt64) throws {
        guard !isCancelled(generation: generation) else { return }
        let session = AVAudioSession.sharedInstance()
        if session.category != .playback {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        }
        try session.setPreferredIOBufferDuration(0.010)
        try session.setActive(true)

        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: pcmFormat)
        try engine.start()
        node.play()

        stateLock.lock()
        let stillValid = (!isStopped && self.generation == generation)
        if stillValid {
            audioEngine = engine
            playerNode = node
        }
        stateLock.unlock()
        if !stillValid {
            node.stop()
            engine.stop()
        }
    }

    private func runAudioPipeline(serial: String, listenPort: Int, generation: UInt64) {
        do {
            try NativeScrcpyServerDeployer.shared.ensureDeviceReadyAndServerDeployed(
                serial: serial,
                listenPort: listenPort
            )
            guard !isCancelled(generation: generation) else { return }

            let allocatedSCID = NativeVirtualAppResourceAllocator.shared.allocateSCID()
            stateLock.lock()
            if isStopped || self.generation != generation {
                stateLock.unlock()
                NativeVirtualAppResourceAllocator.shared.releaseSCID(allocatedSCID)
                return
            }
            scid = allocatedSCID
            stateLock.unlock()

            let scidHex = String(format: "%08x", allocatedSCID & 0x7FFF_FFFF)
            let cmd = ScrcpyRawAudioProtocol.buildAudioServerCommand(scid: allocatedSCID)

            let shellSock = try ADBPOSIXSocket.connectLocalADB(port: listenPort, timeoutSeconds: 8.0)
            try shellSock.switchTransport(serial: serial)
            try shellSock.sendADBRequest("shell:\(cmd)")
            stateLock.lock()
            let shellAccepted = (!isStopped && self.generation == generation)
            if shellAccepted {
                serverShellSocket = shellSock
            }
            stateLock.unlock()
            if !shellAccepted {
                shellSock.close()
                return
            }

            // Drain server stdout in background so pipe never stalls
            DispatchQueue.global(qos: .utility).async { [weak self] in
                while self?.isCancelled(generation: generation) == false {
                    guard shellSock.readChunk(maxBytes: 1024) != nil else { break }
                }
            }

            // Connect to `localabstract:scrcpy_<scid>` with brief retry while server binds
            let abstractName = "localabstract:scrcpy_\(scidHex)"
            var connectedAudioSock: ADBPOSIXSocket? = nil
            for _ in 0..<45 {
                if isCancelled(generation: generation) { return }
                if let candidate = try? ADBPOSIXSocket.connectLocalADB(port: listenPort, timeoutSeconds: 3.0) {
                    if (try? candidate.switchTransport(serial: serial)) != nil,
                       (try? candidate.sendADBRequest(abstractName)) != nil {
                        connectedAudioSock = candidate
                        break
                    }
                    candidate.close()
                }
                usleep(90_000)
            }

            guard let aSock = connectedAudioSock else {
                throw NSError(
                    domain: "NativeVirtualAppAudio",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: NSLocalizedString("Unable to connect Android audio stream.", comment: "Virtual audio connect error")]
                )
            }

            stateLock.lock()
            let audioAccepted = (!isStopped && self.generation == generation)
            if audioAccepted {
                audioSocket = aSock
            }
            stateLock.unlock()
            if !audioAccepted {
                aSock.close()
                return
            }

            // Handshake: 1B dummy + 64B device meta + 4B audio codec ID
            _ = try aSock.readExact(1)
            _ = try aSock.readExact(64)
            let codecData = try aSock.readExact(4)
            let codecID = codecData.withUnsafeBytes { ptr -> UInt32 in
                let b = ptr.bindMemory(to: UInt8.self)
                return (UInt32(b[0]) << 24) | (UInt32(b[1]) << 16) | (UInt32(b[2]) << 8) | UInt32(b[3])
            }

            if codecID == ScrcpyRawAudioProtocol.disabledCodecID || codecID == ScrcpyRawAudioProtocol.errorCodecID {
                throw NSError(
                    domain: "NativeVirtualAppAudio",
                    code: -2,
                    userInfo: [NSLocalizedDescriptionKey: NSLocalizedString("Android audio capture requires Android 11+ and active media permission.", comment: "Virtual audio unsupported error")]
                )
            }
            guard codecID == ScrcpyRawAudioProtocol.rawCodecID else {
                throw NSError(
                    domain: "NativeVirtualAppAudio",
                    code: -3,
                    userInfo: [NSLocalizedDescriptionKey: "Unexpected audio codec id: 0x\(String(format: "%08x", codecID))"]
                )
            }

            try setupAudioEngine(generation: generation)
            if isCancelled(generation: generation) { return }
            emit(.streaming)

            // Continuous 12-byte frame header + raw PCM payload loop
            while !isCancelled(generation: generation) {
                let header = try aSock.readExact(12)
                let ptsAndFlags = header.withUnsafeBytes { ptr -> UInt64 in
                    let b = ptr.bindMemory(to: UInt8.self)
                    var v: UInt64 = 0
                    for i in 0..<8 { v = (v << 8) | UInt64(b[i]) }
                    return v
                }
                let packetSize = header.withUnsafeBytes { ptr -> UInt32 in
                    let b = ptr.bindMemory(to: UInt8.self)
                    return (UInt32(b[8]) << 24) | (UInt32(b[9]) << 16) | (UInt32(b[10]) << 8) | UInt32(b[11])
                }

                guard packetSize > 0 && packetSize <= 512 * 1024 else {
                    if packetSize == 0 { continue }
                    break
                }

                let payload = try aSock.readExact(Int(packetSize))

                // Skip config packet bit if ever sent
                let isConfig = (ptsAndFlags & (1 << 63)) != 0
                if isConfig { continue }

                schedulePCM(payload)
            }
        } catch {
            if !isCancelled(generation: generation) {
                emit(.error(error.localizedDescription))
                stop(emitMuted: false)
            }
        }
    }

    private func schedulePCM(_ data: Data) {
        pendingBuffersLock.lock()
        let currentQueued = queuedBufferCount
        pendingBuffersLock.unlock()

        // Drop oldest buildup if audio playback stalls to keep latency ultra-low
        if currentQueued >= maxQueuedBuffers {
            return
        }

        guard let buffer = ScrcpyRawAudioProtocol.makeFloat32PCMBuffer(fromLE16Interleaved: data, format: pcmFormat) else {
            return
        }

        stateLock.lock()
        let node = playerNode
        let engine = audioEngine
        stateLock.unlock()

        guard let node, let engine else { return }
        if !engine.isRunning {
            try? engine.start()
        }
        if !node.isPlaying {
            node.play()
        }

        pendingBuffersLock.lock()
        queuedBufferCount += 1
        pendingBuffersLock.unlock()

        node.scheduleBuffer(buffer) { [weak self] in
            guard let self else { return }
            self.pendingBuffersLock.lock()
            self.queuedBufferCount = max(0, self.queuedBufferCount - 1)
            self.pendingBuffersLock.unlock()
        }
    }
}
