//
//  RemoteCameraProtocol.swift
//  Scrcpy Remote
//
//  SCAM v1 binary wire protocol serializer/deserializer and H.264 AVCC-to-Annex-B converter.
//

import Foundation
import CoreMedia
import CoreVideo

// MARK: - Protocol Types

public enum RemoteCameraCodec: UInt8, Codable, CaseIterable, Equatable, Sendable {
    case h264 = 0x01
    case jpeg = 0x02
    case rawNV12 = 0x03
    case heartbeat = 0x7F

    public var displayName: String {
        switch self {
        case .h264: return "H.264"
        case .jpeg: return "JPEG"
        case .rawNV12: return "RAW NV12"
        case .heartbeat: return "Heartbeat"
        }
    }

    public static var selectableVideoCodecs: [RemoteCameraCodec] {
        [.h264, .rawNV12, .jpeg]
    }
}

public enum RemoteCameraResolution: String, Codable, CaseIterable, Equatable, Sendable {
    case p720 = "720p"
    case p1080 = "1080p"

    public var displayName: String {
        switch self {
        case .p720: return "720p (1280×720)"
        case .p1080: return "1080p (1920×1080)"
        }
    }

    public var shortLabel: String {
        switch self {
        case .p720: return "720p"
        case .p1080: return "1080p"
        }
    }

    public var width: Int32 {
        switch self {
        case .p720: return 1280
        case .p1080: return 1920
        }
    }

    public var height: Int32 {
        switch self {
        case .p720: return 720
        case .p1080: return 1080
        }
    }

    public func toggled() -> RemoteCameraResolution {
        switch self {
        case .p720: return .p1080
        case .p1080: return .p720
        }
    }
}

public enum RemoteCameraTransferMode: String, Codable, CaseIterable, Equatable, Sendable {
    /// Default: H.264 All-Intra (~20 Mbps @ 720p, ~28 Mbps @ 1080p), every frame is an IDR keyframe.
    case h264AllIntra = "h264_all_intra"
    /// High-bitrate low-latency H.264 (12-16 Mbps, short 15-frame GOP, no B-frames).
    case h264HighBitrate = "h264_high_bitrate"
    /// Uncompressed tightly-packed RAW NV12 (SCAM codec 0x03).
    case rawNV12 = "raw_nv12"
    /// Legacy JPEG fallback (SCAM codec 0x02).
    case jpeg = "jpeg"

    public static var primaryModes: [RemoteCameraTransferMode] {
        [.h264AllIntra, .h264HighBitrate, .rawNV12]
    }

    public var wireCodec: RemoteCameraCodec {
        switch self {
        case .h264AllIntra, .h264HighBitrate: return .h264
        case .rawNV12: return .rawNV12
        case .jpeg: return .jpeg
        }
    }

    /// True when every transmitted frame is self-contained with no inter-frame reference chain.
    public var isAllIndependentFrames: Bool {
        switch self {
        case .h264AllIntra, .rawNV12, .jpeg: return true
        case .h264HighBitrate: return false
        }
    }

    public var displayName: String {
        switch self {
        case .h264AllIntra: return "H.264 All-Intra (~20 Mbps)"
        case .h264HighBitrate: return "H.264 HD Low-Latency (12–16 Mbps)"
        case .rawNV12: return "RAW NV12 (Uncompressed)"
        case .jpeg: return "JPEG (Legacy)"
        }
    }

    public var shortLabel: String {
        switch self {
        case .h264AllIntra: return "I-264"
        case .h264HighBitrate: return "H264"
        case .rawNV12: return "NV12"
        case .jpeg: return "JPEG"
        }
    }

    public var detailDescription: String {
        switch self {
        case .h264AllIntra:
            return "Every frame is an IDR keyframe (~20 Mbps). Visually near-lossless with zero P-frame drag."
        case .h264HighBitrate:
            return "High-bitrate H.264 (12–16 Mbps, 15-frame GOP, no B-frames) with clean IDR recovery."
        case .rawNV12:
            return "Uncompressed tightly-packed NV12 (codec 0x03). Zero encoding artifacts on fast LAN."
        case .jpeg:
            return "Legacy ~15 fps JPEG fallback for maximum compatibility."
        }
    }

    /// Recommended H.264 target bitrate in bits per second, scaled for resolution.
    public func targetBitrateBps(for resolution: RemoteCameraResolution) -> Int? {
        switch self {
        case .h264AllIntra:
            return (resolution == .p1080) ? 28_000_000 : 20_000_000
        case .h264HighBitrate:
            return (resolution == .p1080) ? 16_000_000 : 12_000_000
        case .rawNV12, .jpeg:
            return nil
        }
    }
}

public struct RemoteCameraFlags: OptionSet, Equatable, Hashable, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let keyframe         = RemoteCameraFlags(rawValue: 1 << 0) // 0x01
    public static let config           = RemoteCameraFlags(rawValue: 1 << 1) // 0x02
    public static let mirrorHorizontal = RemoteCameraFlags(rawValue: 1 << 2) // 0x04
}

public enum RemoteCameraRotation: UInt8, Codable, CaseIterable, Equatable, Sendable {
    case deg0 = 0
    case deg90 = 1
    case deg180 = 2
    case deg270 = 3

    public var degrees: Int {
        Int(rawValue) * 90
    }

    public var label: String {
        "\(degrees)°"
    }

    public func next() -> RemoteCameraRotation {
        RemoteCameraRotation(rawValue: (rawValue + 1) % 4) ?? .deg0
    }
}

public enum RemoteCameraProtocolError: Error, Equatable, LocalizedError, Sendable {
    case truncatedHeader(actual: Int)
    case invalidMagic([UInt8])
    case unsupportedVersion(UInt8)
    case invalidCodec(UInt8)
    case invalidRotation(UInt8)
    case payloadTooLarge(UInt32)
    case nonEmptyHeartbeat(UInt32)
    case invalidAVCCLengthSize(Int)
    case malformedAVCCData

    public var errorDescription: String? {
        switch self {
        case .truncatedHeader(let actual):
            return "SCAM header requires 20 bytes, got \(actual)"
        case .invalidMagic:
            return "Invalid SCAM magic bytes"
        case .unsupportedVersion(let version):
            return "Unsupported SCAM protocol version: \(version)"
        case .invalidCodec(let raw):
            return "Unknown SCAM codec: 0x\(String(raw, radix: 16))"
        case .invalidRotation(let raw):
            return "Invalid rotation quarters: \(raw)"
        case .payloadTooLarge(let length):
            return "Payload length \(length) exceeds maximum \(RemoteCameraHeader.maxPayloadLength)"
        case .nonEmptyHeartbeat(let length):
            return "Heartbeat packet must have payload_len == 0, got \(length)"
        case .invalidAVCCLengthSize(let size):
            return "Unsupported AVCC NAL length size: \(size)"
        case .malformedAVCCData:
            return "Malformed AVCC NAL unit buffer"
        }
    }
}

// MARK: - SCAM v1 Header

public struct RemoteCameraHeader: Equatable, Sendable {
    public static let magic: [UInt8] = [0x53, 0x43, 0x41, 0x4D] // "SCAM"
    public static let currentVersion: UInt8 = 0x01
    public static let byteCount: Int = 20
    public static let maxPayloadLength: UInt32 = 16_777_216 // 16 MiB (supports 1080p/4K RAW NV12)
    public static let defaultPort: UInt16 = 19527

    public let version: UInt8
    public let codec: RemoteCameraCodec
    public let flags: RemoteCameraFlags
    public let rotationQuarters: RemoteCameraRotation
    public let width: UInt16
    public let height: UInt16
    public let ptsMs: UInt32
    public let payloadLength: UInt32

    public init(
        version: UInt8 = RemoteCameraHeader.currentVersion,
        codec: RemoteCameraCodec,
        flags: RemoteCameraFlags = [],
        rotationQuarters: RemoteCameraRotation = .deg0,
        width: UInt16,
        height: UInt16,
        ptsMs: UInt32,
        payloadLength: UInt32
    ) throws {
        guard version == RemoteCameraHeader.currentVersion else {
            throw RemoteCameraProtocolError.unsupportedVersion(version)
        }
        guard payloadLength <= RemoteCameraHeader.maxPayloadLength else {
            throw RemoteCameraProtocolError.payloadTooLarge(payloadLength)
        }
        if codec == .heartbeat && payloadLength != 0 {
            throw RemoteCameraProtocolError.nonEmptyHeartbeat(payloadLength)
        }

        self.version = version
        self.codec = codec
        self.flags = flags
        self.rotationQuarters = rotationQuarters
        self.width = width
        self.height = height
        self.ptsMs = ptsMs
        self.payloadLength = payloadLength
    }

    /// Serializes the header into an exact 20-byte Big-Endian buffer.
    public func encode() -> Data {
        var bytes = [UInt8](repeating: 0, count: Self.byteCount)
        bytes[0] = Self.magic[0]
        bytes[1] = Self.magic[1]
        bytes[2] = Self.magic[2]
        bytes[3] = Self.magic[3]
        bytes[4] = version
        bytes[5] = codec.rawValue
        bytes[6] = flags.rawValue
        bytes[7] = rotationQuarters.rawValue

        bytes[8]  = UInt8((width >> 8) & 0xFF)
        bytes[9]  = UInt8(width & 0xFF)
        bytes[10] = UInt8((height >> 8) & 0xFF)
        bytes[11] = UInt8(height & 0xFF)

        bytes[12] = UInt8((ptsMs >> 24) & 0xFF)
        bytes[13] = UInt8((ptsMs >> 16) & 0xFF)
        bytes[14] = UInt8((ptsMs >> 8) & 0xFF)
        bytes[15] = UInt8(ptsMs & 0xFF)

        bytes[16] = UInt8((payloadLength >> 24) & 0xFF)
        bytes[17] = UInt8((payloadLength >> 16) & 0xFF)
        bytes[18] = UInt8((payloadLength >> 8) & 0xFF)
        bytes[19] = UInt8(payloadLength & 0xFF)

        return Data(bytes)
    }

    /// Decodes a 20-byte Big-Endian SCAM v1 header from the leading bytes of `data`.
    public static func decode(_ data: Data) throws -> RemoteCameraHeader {
        guard data.count >= Self.byteCount else {
            throw RemoteCameraProtocolError.truncatedHeader(actual: data.count)
        }

        return try data.withUnsafeBytes { rawBuffer -> RemoteCameraHeader in
            guard let ptr = rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                throw RemoteCameraProtocolError.truncatedHeader(actual: 0)
            }

            let actualMagic = [ptr[0], ptr[1], ptr[2], ptr[3]]
            guard actualMagic == Self.magic else {
                throw RemoteCameraProtocolError.invalidMagic(actualMagic)
            }

            let version = ptr[4]
            guard version == Self.currentVersion else {
                throw RemoteCameraProtocolError.unsupportedVersion(version)
            }

            let rawCodec = ptr[5]
            guard let codec = RemoteCameraCodec(rawValue: rawCodec) else {
                throw RemoteCameraProtocolError.invalidCodec(rawCodec)
            }

            let flags = RemoteCameraFlags(rawValue: ptr[6])

            let rawRotation = ptr[7]
            guard let rotation = RemoteCameraRotation(rawValue: rawRotation) else {
                throw RemoteCameraProtocolError.invalidRotation(rawRotation)
            }

            let width = (UInt16(ptr[8]) << 8) | UInt16(ptr[9])
            let height = (UInt16(ptr[10]) << 8) | UInt16(ptr[11])

            let ptsMs =
                (UInt32(ptr[12]) << 24) |
                (UInt32(ptr[13]) << 16) |
                (UInt32(ptr[14]) << 8)  |
                UInt32(ptr[15])

            let payloadLength =
                (UInt32(ptr[16]) << 24) |
                (UInt32(ptr[17]) << 16) |
                (UInt32(ptr[18]) << 8)  |
                UInt32(ptr[19])

            return try RemoteCameraHeader(
                version: version,
                codec: codec,
                flags: flags,
                rotationQuarters: rotation,
                width: width,
                height: height,
                ptsMs: ptsMs,
                payloadLength: payloadLength
            )
        }
    }

    /// Builds a complete framed packet (`20-byte header + payload`).
    public static func makePacket(
        codec: RemoteCameraCodec,
        flags: RemoteCameraFlags = [],
        rotationQuarters: RemoteCameraRotation = .deg0,
        width: UInt16,
        height: UInt16,
        ptsMs: UInt32,
        payload: Data
    ) throws -> Data {
        guard payload.count <= Int(Self.maxPayloadLength) else {
            throw RemoteCameraProtocolError.payloadTooLarge(UInt32(min(payload.count, Int(UInt32.max))))
        }
        let header = try RemoteCameraHeader(
            codec: codec,
            flags: flags,
            rotationQuarters: rotationQuarters,
            width: width,
            height: height,
            ptsMs: ptsMs,
            payloadLength: UInt32(payload.count)
        )
        var packet = Data(capacity: Self.byteCount + payload.count)
        packet.append(header.encode())
        packet.append(payload)
        return packet
    }

    /// Builds a 20-byte `0x7F` heartbeat packet with `payload_len = 0`.
    public static func makeHeartbeatPacket(ptsMs: UInt32) -> Data {
        // Safe because heartbeat with payloadLength 0 always satisfies invariants.
        let header = try! RemoteCameraHeader(
            codec: .heartbeat,
            flags: [],
            rotationQuarters: .deg0,
            width: 0,
            height: 0,
            ptsMs: ptsMs,
            payloadLength: 0
        )
        return header.encode()
    }
}

// MARK: - H.264 AVCC to Annex-B Converter

public struct RemoteCameraAnnexBFrame: Equatable, Sendable {
    public let data: Data
    public let isKeyframe: Bool
    public let width: UInt16
    public let height: UInt16

    public init(data: Data, isKeyframe: Bool, width: UInt16, height: UInt16) {
        self.data = data
        self.isKeyframe = isKeyframe
        self.width = width
        self.height = height
    }
}

public enum RemoteCameraH264Converter {
    public static let annexBStartCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]

    /// Converts an AVCC length-prefixed NALU buffer to Annex-B (`00 00 00 01` start codes).
    /// When the frame is an IDR keyframe (detected via NAL type 5 or `forceKeyframe == true`)
    /// and `prependParameterSets == true`, SPS and PPS NAL units are prepended before the frame
    /// NAL units so a receiver can join or recover mid-stream.
    public static func convertAVCCDataToAnnexB(
        _ avccData: Data,
        lengthSize: Int = 4,
        spsList: [Data] = [],
        ppsList: [Data] = [],
        forceKeyframe: Bool = false,
        prependParameterSets: Bool = true
    ) throws -> (annexB: Data, isKeyframe: Bool) {
        guard lengthSize == 1 || lengthSize == 2 || lengthSize == 4 else {
            throw RemoteCameraProtocolError.invalidAVCCLengthSize(lengthSize)
        }

        var nalUnits: [Data] = []
        var containsIDR = false
        var containsSPS = false
        var containsPPS = false

        try avccData.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                if !avccData.isEmpty {
                    throw RemoteCameraProtocolError.malformedAVCCData
                }
                return
            }

            let totalLength = avccData.count
            var offset = 0

            while offset < totalLength {
                guard offset + lengthSize <= totalLength else {
                    throw RemoteCameraProtocolError.malformedAVCCData
                }

                var nalLength = 0
                for idx in 0..<lengthSize {
                    nalLength = (nalLength << 8) | Int(base[offset + idx])
                }
                offset += lengthSize

                guard nalLength > 0, offset + nalLength <= totalLength else {
                    throw RemoteCameraProtocolError.malformedAVCCData
                }

                let nalType = base[offset] & 0x1F
                if nalType == 5 {
                    containsIDR = true
                } else if nalType == 7 {
                    containsSPS = true
                } else if nalType == 8 {
                    containsPPS = true
                }

                nalUnits.append(Data(bytes: base + offset, count: nalLength))
                offset += nalLength
            }
        }

        let isKeyframe = forceKeyframe || containsIDR

        var estimatedSize = avccData.count + nalUnits.count * 4
        if isKeyframe && prependParameterSets {
            for sps in spsList { estimatedSize += 4 + sps.count }
            for pps in ppsList { estimatedSize += 4 + pps.count }
        }

        var output = Data(capacity: estimatedSize)

        if isKeyframe && prependParameterSets {
            if !containsSPS {
                for sps in spsList where !sps.isEmpty {
                    output.append(contentsOf: annexBStartCode)
                    output.append(sps)
                }
            }
            if !containsPPS {
                for pps in ppsList where !pps.isEmpty {
                    output.append(contentsOf: annexBStartCode)
                    output.append(pps)
                }
            }
        }

        for nal in nalUnits {
            output.append(contentsOf: annexBStartCode)
            output.append(nal)
        }

        return (output, isKeyframe)
    }

    /// Extracts an Annex-B H.264 frame from a VideoToolbox `CMSampleBuffer`.
    public static func extractAnnexB(from sampleBuffer: CMSampleBuffer) -> RemoteCameraAnnexBFrame? {
        guard CMSampleBufferDataIsReady(sampleBuffer),
              let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            return nil
        }

        let dimensions = CMVideoFormatDescriptionGetDimensions(formatDesc)
        let width = UInt16(clamping: max(0, Int(dimensions.width)))
        let height = UInt16(clamping: max(0, Int(dimensions.height)))

        // Determine keyframe flag from sample attachments.
        var isSyncFrame = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first,
           let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            isSyncFrame = !notSync
        }

        // Extract NAL unit header length & parameter set count.
        var parameterSetCount: Int = 0
        var nalUnitHeaderLength: Int32 = 4
        let countStatus = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            formatDesc,
            parameterSetIndex: 0,
            parameterSetPointerOut: nil,
            parameterSetSizeOut: nil,
            parameterSetCountOut: &parameterSetCount,
            nalUnitHeaderLengthOut: &nalUnitHeaderLength
        )

        var spsList: [Data] = []
        var ppsList: [Data] = []
        if countStatus == noErr && parameterSetCount > 0 {
            for index in 0..<parameterSetCount {
                var paramPtr: UnsafePointer<UInt8>?
                var paramSize: Int = 0
                let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    formatDesc,
                    parameterSetIndex: index,
                    parameterSetPointerOut: &paramPtr,
                    parameterSetSizeOut: &paramSize,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                )
                guard status == noErr, let ptr = paramPtr, paramSize > 0 else { continue }
                let paramData = Data(bytes: ptr, count: paramSize)
                let nalType = ptr[0] & 0x1F
                if nalType == 7 {
                    spsList.append(paramData)
                } else if nalType == 8 {
                    ppsList.append(paramData)
                } else if index == 0 {
                    spsList.append(paramData)
                } else {
                    ppsList.append(paramData)
                }
            }
        }

        // Copy raw AVCC bytes from CMBlockBuffer safely (handles non-contiguous buffers).
        let totalLength = CMBlockBufferGetDataLength(blockBuffer)
        guard totalLength > 0 else { return nil }

        var avccData = Data(count: totalLength)
        let copyStatus: OSStatus = avccData.withUnsafeMutableBytes { dstBuffer in
            guard let dstPtr = dstBuffer.baseAddress else { return kCMBlockBufferBadCustomBlockSourceErr }
            return CMBlockBufferCopyDataBytes(
                blockBuffer,
                atOffset: 0,
                dataLength: totalLength,
                destination: dstPtr
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        let lengthSize = Int(nalUnitHeaderLength > 0 ? nalUnitHeaderLength : 4)
        guard let converted = try? convertAVCCDataToAnnexB(
            avccData,
            lengthSize: lengthSize,
            spsList: spsList,
            ppsList: ppsList,
            forceKeyframe: isSyncFrame,
            prependParameterSets: true
        ) else {
            return nil
        }

        return RemoteCameraAnnexBFrame(
            data: converted.annexB,
            isKeyframe: converted.isKeyframe,
            width: width,
            height: height
        )
    }
}

// MARK: - RAW NV12 Tight Packer (SCAM codec 0x03)

public enum RemoteCameraNV12Packer {
    /// Exact payload byte count for tightly packed NV12: `W * H` (Y) + `W * (H / 2)` (interleaved UV).
    public static func expectedPayloadLength(width: Int, height: Int) -> Int {
        guard width > 0, height > 0, width % 2 == 0, height % 2 == 0 else { return 0 }
        return (width * height * 3) / 2
    }

    /// Strips per-row stride padding from Y and interleaved UV planes to produce an exact `W * H * 3 / 2` NV12 buffer.
    public static func packNV12(
        yBase: UnsafePointer<UInt8>,
        yBytesPerRow: Int,
        uvBase: UnsafePointer<UInt8>,
        uvBytesPerRow: Int,
        width: Int,
        height: Int
    ) -> Data? {
        guard width > 0, height > 0, width % 2 == 0, height % 2 == 0 else { return nil }
        guard yBytesPerRow >= width, uvBytesPerRow >= width else { return nil }

        let yPlaneSize = width * height
        let uvHeight = height / 2
        let uvPlaneSize = width * uvHeight
        let totalSize = yPlaneSize + uvPlaneSize

        var output = Data(count: totalSize)
        output.withUnsafeMutableBytes { dstBuffer in
            guard let dstBase = dstBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }

            // Copy Y plane (height rows, width bytes per row)
            if yBytesPerRow == width {
                memcpy(dstBase, yBase, yPlaneSize)
            } else {
                for row in 0..<height {
                    memcpy(dstBase + row * width, yBase + row * yBytesPerRow, width)
                }
            }

            // Copy interleaved UV (CbCr) plane (height / 2 rows, width bytes per row)
            let dstUV = dstBase + yPlaneSize
            if uvBytesPerRow == width {
                memcpy(dstUV, uvBase, uvPlaneSize)
            } else {
                for row in 0..<uvHeight {
                    memcpy(dstUV + row * width, uvBase + row * uvBytesPerRow, width)
                }
            }
        }

        return output
    }

    /// Convenience wrapper accepting `Data` planes (primarily for unit testing stride stripping).
    public static func packNV12(
        yPlane: Data,
        yBytesPerRow: Int,
        uvPlane: Data,
        uvBytesPerRow: Int,
        width: Int,
        height: Int
    ) -> Data? {
        guard width > 0, height > 0, width % 2 == 0, height % 2 == 0 else { return nil }
        let uvHeight = height / 2
        guard yBytesPerRow >= width, uvBytesPerRow >= width else { return nil }
        let minYBytes = (height - 1) * yBytesPerRow + width
        let minUVBytes = (uvHeight - 1) * uvBytesPerRow + width
        guard yPlane.count >= minYBytes, uvPlane.count >= minUVBytes else { return nil }

        return yPlane.withUnsafeBytes { yRaw in
            uvPlane.withUnsafeBytes { uvRaw in
                guard let yPtr = yRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let uvPtr = uvRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return nil
                }
                return packNV12(
                    yBase: yPtr,
                    yBytesPerRow: yBytesPerRow,
                    uvBase: uvPtr,
                    uvBytesPerRow: uvBytesPerRow,
                    width: width,
                    height: height
                )
            }
        }
    }

    /// Locks a bi-planar NV12 `CVPixelBuffer` and strips row-end stride padding to produce a tight SCAM `0x03` payload.
    public static func extractTightNV12(from pixelBuffer: CVPixelBuffer) -> (data: Data, width: UInt16, height: UInt16)? {
        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
              format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange else {
            return nil
        }
        guard CVPixelBufferIsPlanar(pixelBuffer), CVPixelBufferGetPlaneCount(pixelBuffer) >= 2 else {
            return nil
        }

        let rawWidth = CVPixelBufferGetWidth(pixelBuffer)
        let rawHeight = CVPixelBufferGetHeight(pixelBuffer)
        let width = rawWidth & ~1
        let height = rawHeight & ~1
        guard width > 0, height > 0, width <= Int(UInt16.max), height <= Int(UInt16.max) else {
            return nil
        }

        let lockStatus = CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        guard lockStatus == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let yRaw = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
              let uvRaw = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) else {
            return nil
        }

        let yBytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let uvBytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)

        guard let packed = packNV12(
            yBase: yRaw.assumingMemoryBound(to: UInt8.self),
            yBytesPerRow: yBytesPerRow,
            uvBase: uvRaw.assumingMemoryBound(to: UInt8.self),
            uvBytesPerRow: uvBytesPerRow,
            width: width,
            height: height
        ) else {
            return nil
        }

        return (packed, UInt16(width), UInt16(height))
    }
}

// MARK: - Reference-Safe Send Backpressure State Machine

public struct RemoteCameraQueuedPacket: Equatable, Sendable {
    public let data: Data
    public let isKeyframe: Bool
    public let isIndependentFrame: Bool
    public let isHeartbeat: Bool

    public init(data: Data, isKeyframe: Bool, isIndependentFrame: Bool, isHeartbeat: Bool = false) {
        self.data = data
        self.isKeyframe = isKeyframe
        self.isIndependentFrame = isIndependentFrame
        self.isHeartbeat = isHeartbeat
    }
}

public struct RemoteCameraEnqueueResult: Equatable, Sendable {
    public let packetToSendImmediately: RemoteCameraQueuedPacket?
    public let requestImmediateKeyframe: Bool
    public let droppedNonKeyframe: Bool

    public init(
        packetToSendImmediately: RemoteCameraQueuedPacket?,
        requestImmediateKeyframe: Bool,
        droppedNonKeyframe: Bool
    ) {
        self.packetToSendImmediately = packetToSendImmediately
        self.requestImmediateKeyframe = requestImmediateKeyframe
        self.droppedNonKeyframe = droppedNonKeyframe
    }
}

/// Manages TCP send backpressure while strictly preserving H.264 P-frame reference chains:
/// - Independent frames (All-Intra H.264, RAW NV12, JPEG): drop-oldest overwrite for minimum latency.
/// - Inter-frame streams (P-frame H.264): never silently drop a single P-frame and send subsequent P-frames.
///   On congestion, drops queued/incoming P-frames, sets `awaitingKeyframe = true`, and requests an immediate IDR.
public struct RemoteCameraBackpressureQueue: Sendable {
    public let maxInterFrameQueueDepth: Int
    public private(set) var isSending: Bool = false
    public private(set) var awaitingKeyframe: Bool = false
    private var queue: [RemoteCameraQueuedPacket] = []

    public init(maxInterFrameQueueDepth: Int = 2) {
        self.maxInterFrameQueueDepth = max(1, maxInterFrameQueueDepth)
    }

    public var pendingCount: Int {
        queue.count
    }

    public mutating func reset(awaitingKeyframe: Bool) {
        isSending = false
        self.awaitingKeyframe = awaitingKeyframe
        queue.removeAll(keepingCapacity: true)
    }

    public mutating func clearPending(awaitingKeyframe: Bool) {
        self.awaitingKeyframe = awaitingKeyframe
        queue.removeAll(keepingCapacity: true)
    }

    /// Called when the encoder drops a frame before it reaches the network queue.
    /// Returns `true` if the caller should force an immediate IDR keyframe.
    @discardableResult
    public mutating func noteEncoderDroppedFrame(isIndependentMode: Bool) -> Bool {
        guard !isIndependentMode else { return false }
        awaitingKeyframe = true
        queue.removeAll(keepingCapacity: true)
        return true
    }

    public mutating func enqueueVideo(_ packet: RemoteCameraQueuedPacket) -> RemoteCameraEnqueueResult {
        if packet.isIndependentFrame {
            awaitingKeyframe = false
            if !isSending {
                isSending = true
                return RemoteCameraEnqueueResult(
                    packetToSendImmediately: packet,
                    requestImmediateKeyframe: false,
                    droppedNonKeyframe: false
                )
            }
            // Drop-oldest: safe because every frame is self-contained.
            queue = [packet]
            return RemoteCameraEnqueueResult(
                packetToSendImmediately: nil,
                requestImmediateKeyframe: false,
                droppedNonKeyframe: false
            )
        }

        // Inter-frame (P-frame) mode: enforce strict GOP continuity.
        if awaitingKeyframe {
            guard packet.isKeyframe else {
                return RemoteCameraEnqueueResult(
                    packetToSendImmediately: nil,
                    requestImmediateKeyframe: false,
                    droppedNonKeyframe: true
                )
            }
            awaitingKeyframe = false
            if !isSending {
                isSending = true
                return RemoteCameraEnqueueResult(
                    packetToSendImmediately: packet,
                    requestImmediateKeyframe: false,
                    droppedNonKeyframe: false
                )
            }
            queue = [packet]
            return RemoteCameraEnqueueResult(
                packetToSendImmediately: nil,
                requestImmediateKeyframe: false,
                droppedNonKeyframe: false
            )
        }

        if !isSending {
            isSending = true
            return RemoteCameraEnqueueResult(
                packetToSendImmediately: packet,
                requestImmediateKeyframe: false,
                droppedNonKeyframe: false
            )
        }

        if packet.isKeyframe {
            // A fresh IDR supersedes any queued stale frames cleanly without breaking reference state.
            queue = [packet]
            return RemoteCameraEnqueueResult(
                packetToSendImmediately: nil,
                requestImmediateKeyframe: false,
                droppedNonKeyframe: false
            )
        }

        if queue.count < maxInterFrameQueueDepth {
            queue.append(packet)
            return RemoteCameraEnqueueResult(
                packetToSendImmediately: nil,
                requestImmediateKeyframe: false,
                droppedNonKeyframe: false
            )
        }

        // Congestion while trying to enqueue a non-keyframe: drop the rest of the GOP and force an IDR immediately.
        queue.removeAll(keepingCapacity: true)
        awaitingKeyframe = true
        return RemoteCameraEnqueueResult(
            packetToSendImmediately: nil,
            requestImmediateKeyframe: true,
            droppedNonKeyframe: true
        )
    }

    public mutating func enqueueHeartbeat(_ packet: RemoteCameraQueuedPacket) -> RemoteCameraQueuedPacket? {
        guard !isSending, queue.isEmpty else { return nil }
        isSending = true
        return packet
    }

    public mutating func onSendCompleted() -> RemoteCameraQueuedPacket? {
        if !queue.isEmpty {
            isSending = true
            return queue.removeFirst()
        }
        isSending = false
        return nil
    }
}
