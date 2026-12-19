//
//  RemoteCameraProtocol.swift
//  Scrcpy Remote
//
//  SCAM v1 binary wire protocol serializer/deserializer and H.264 AVCC-to-Annex-B converter.
//

import Foundation
import CoreMedia

// MARK: - Protocol Types

public enum RemoteCameraCodec: UInt8, Codable, CaseIterable, Equatable {
    case h264 = 0x01
    case jpeg = 0x02
    case heartbeat = 0x7F

    public var displayName: String {
        switch self {
        case .h264: return "H.264"
        case .jpeg: return "JPEG"
        case .heartbeat: return "Heartbeat"
        }
    }

    public static var selectableVideoCodecs: [RemoteCameraCodec] {
        [.h264, .jpeg]
    }
}

public struct RemoteCameraFlags: OptionSet, Equatable, Hashable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let keyframe         = RemoteCameraFlags(rawValue: 1 << 0) // 0x01
    public static let config           = RemoteCameraFlags(rawValue: 1 << 1) // 0x02
    public static let mirrorHorizontal = RemoteCameraFlags(rawValue: 1 << 2) // 0x04
}

public enum RemoteCameraRotation: UInt8, Codable, CaseIterable, Equatable {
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

public enum RemoteCameraProtocolError: Error, Equatable, LocalizedError {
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

public struct RemoteCameraHeader: Equatable {
    public static let magic: [UInt8] = [0x53, 0x43, 0x41, 0x4D] // "SCAM"
    public static let currentVersion: UInt8 = 0x01
    public static let byteCount: Int = 20
    public static let maxPayloadLength: UInt32 = 8_388_608 // 8 MiB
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

public struct RemoteCameraAnnexBFrame: Equatable {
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
