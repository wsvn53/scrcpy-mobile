//
//  RemoteCameraProtocolTests.swift
//  Scrcpy Remote Tests
//
//  Unit tests for SCAM v1 wire framing, Big-Endian header serialization/deserialization,
//  validation bounds, and H.264 AVCC-to-Annex-B conversion.
//

import Foundation
import Testing
@testable import Scrcpy_Remote

struct RemoteCameraProtocolTests {

    // MARK: - Header Packing & Endianness

    @Test func headerEncode_exactBigEndianLayout() throws {
        let header = try RemoteCameraHeader(
            codec: .h264,
            flags: [.keyframe, .mirrorHorizontal],
            rotationQuarters: .deg90,
            width: 1280,        // 0x0500
            height: 720,        // 0x02D0
            ptsMs: 0x01020304,
            payloadLength: 0x00010203
        )

        let bytes = [UInt8](header.encode())
        #expect(bytes.count == 20)

        // Bytes 0..3: ASCII "SCAM"
        #expect(Array(bytes[0..<4]) == [0x53, 0x43, 0x41, 0x4D])
        // Byte 4: version = 0x01
        #expect(bytes[4] == 0x01)
        // Byte 5: codec = 0x01 (H.264)
        #expect(bytes[5] == 0x01)
        // Byte 6: flags = 0x01 | 0x04 = 0x05
        #expect(bytes[6] == 0x05)
        // Byte 7: rotation_quarters = 1 (90 deg)
        #expect(bytes[7] == 0x01)
        // Bytes 8..9: width = 1280 (0x05, 0x00)
        #expect(bytes[8] == 0x05)
        #expect(bytes[9] == 0x00)
        // Bytes 10..11: height = 720 (0x02, 0xD0)
        #expect(bytes[10] == 0x02)
        #expect(bytes[11] == 0xD0)
        // Bytes 12..15: pts_ms = 0x01020304
        #expect(Array(bytes[12..<16]) == [0x01, 0x02, 0x03, 0x04])
        // Bytes 16..19: payload_len = 0x00010203
        #expect(Array(bytes[16..<20]) == [0x00, 0x01, 0x02, 0x03])
    }

    @Test func headerRoundTrip_h264AndJpegAndHeartbeat() throws {
        let cases: [RemoteCameraHeader] = [
            try RemoteCameraHeader(
                codec: .h264,
                flags: [.keyframe, .config],
                rotationQuarters: .deg270,
                width: 1920,
                height: 1080,
                ptsMs: UInt32.max,
                payloadLength: RemoteCameraHeader.maxPayloadLength
            ),
            try RemoteCameraHeader(
                codec: .jpeg,
                flags: [.keyframe],
                rotationQuarters: .deg180,
                width: 640,
                height: 480,
                ptsMs: 42_000,
                payloadLength: 65_535
            ),
            try RemoteCameraHeader(
                codec: .heartbeat,
                flags: [],
                rotationQuarters: .deg0,
                width: 0,
                height: 0,
                ptsMs: 1_000,
                payloadLength: 0
            )
        ]

        for expected in cases {
            let encoded = expected.encode()
            let decoded = try RemoteCameraHeader.decode(encoded)
            #expect(decoded == expected)
        }
    }

    @Test func makePacket_andHeartbeatPacket() throws {
        let payload = Data([0xFF, 0xD8, 0xFF, 0xE0, 0xFF, 0xD9])
        let packet = try RemoteCameraHeader.makePacket(
            codec: .jpeg,
            flags: [.keyframe],
            rotationQuarters: .deg0,
            width: 1280,
            height: 720,
            ptsMs: 1234,
            payload: payload
        )

        #expect(packet.count == 20 + payload.count)
        let header = try RemoteCameraHeader.decode(packet)
        #expect(header.codec == .jpeg)
        #expect(header.payloadLength == UInt32(payload.count))
        #expect(packet.subdata(in: 20..<packet.count) == payload)

        let heartbeat = RemoteCameraHeader.makeHeartbeatPacket(ptsMs: 9999)
        #expect(heartbeat.count == 20)
        let hbHeader = try RemoteCameraHeader.decode(heartbeat)
        #expect(hbHeader.codec == .heartbeat)
        #expect(hbHeader.payloadLength == 0)
        #expect(hbHeader.ptsMs == 9999)
    }

    // MARK: - Header Validation & Bounds

    @Test func headerDecode_rejectsInvalidInputs() throws {
        // Truncated header
        #expect(throws: RemoteCameraProtocolError.truncatedHeader(actual: 19)) {
            _ = try RemoteCameraHeader.decode(Data(repeating: 0, count: 19))
        }

        let validBytes = [UInt8](RemoteCameraHeader.makeHeartbeatPacket(ptsMs: 1))

        // Invalid magic
        var badMagic = validBytes
        badMagic[0] = 0x58 // 'X'
        #expect(throws: RemoteCameraProtocolError.invalidMagic([0x58, 0x43, 0x41, 0x4D])) {
            _ = try RemoteCameraHeader.decode(Data(badMagic))
        }

        // Unsupported version
        var badVersion = validBytes
        badVersion[4] = 0x02
        #expect(throws: RemoteCameraProtocolError.unsupportedVersion(0x02)) {
            _ = try RemoteCameraHeader.decode(Data(badVersion))
        }

        // Invalid codec
        var badCodec = validBytes
        badCodec[5] = 0x99
        #expect(throws: RemoteCameraProtocolError.invalidCodec(0x99)) {
            _ = try RemoteCameraHeader.decode(Data(badCodec))
        }

        // Invalid rotation (> 3)
        var badRotation = validBytes
        badRotation[7] = 0x04
        #expect(throws: RemoteCameraProtocolError.invalidRotation(0x04)) {
            _ = try RemoteCameraHeader.decode(Data(badRotation))
        }

        // Payload length > 8_388_608
        var oversized = validBytes
        oversized[5] = RemoteCameraCodec.h264.rawValue
        let overLen: UInt32 = RemoteCameraHeader.maxPayloadLength + 1
        oversized[16] = UInt8((overLen >> 24) & 0xFF)
        oversized[17] = UInt8((overLen >> 16) & 0xFF)
        oversized[18] = UInt8((overLen >> 8) & 0xFF)
        oversized[19] = UInt8(overLen & 0xFF)
        #expect(throws: RemoteCameraProtocolError.payloadTooLarge(overLen)) {
            _ = try RemoteCameraHeader.decode(Data(oversized))
        }

        // Non-empty heartbeat payload
        var badHeartbeat = validBytes
        badHeartbeat[19] = 0x01
        #expect(throws: RemoteCameraProtocolError.nonEmptyHeartbeat(1)) {
            _ = try RemoteCameraHeader.decode(Data(badHeartbeat))
        }
    }

    // MARK: - H.264 AVCC to Annex-B Conversion

    @Test func avccToAnnexB_idrPrependsSPSAndPPS() throws {
        let sps = Data([0x67, 0x42, 0xC0, 0x1F]) // NAL type 7
        let pps = Data([0x68, 0xCE, 0x3C, 0x80]) // NAL type 8
        let idr = Data([0x65, 0x88, 0x84, 0x21, 0xA0]) // NAL type 5 (IDR)

        // Build 4-byte length-prefixed AVCC buffer containing the IDR NALU.
        var avcc = Data()
        var lenBE = UInt32(idr.count).bigEndian
        avcc.append(Data(bytes: &lenBE, count: 4))
        avcc.append(idr)

        let result = try RemoteCameraH264Converter.convertAVCCDataToAnnexB(
            avcc,
            lengthSize: 4,
            spsList: [sps],
            ppsList: [pps],
            forceKeyframe: false,
            prependParameterSets: true
        )

        #expect(result.isKeyframe == true)

        var expected = Data()
        expected.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
        expected.append(sps)
        expected.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
        expected.append(pps)
        expected.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
        expected.append(idr)

        #expect(result.annexB == expected)
    }

    @Test func avccToAnnexB_nonIDRDoesNotPrependParameterSets() throws {
        let sps = Data([0x67, 0x42, 0xC0, 0x1F])
        let pps = Data([0x68, 0xCE, 0x3C, 0x80])
        let slice1 = Data([0x41, 0x9A, 0x22, 0x11]) // NAL type 1 (non-IDR)
        let slice2 = Data([0x41, 0x9B, 0x33])       // NAL type 1 (non-IDR)

        var avcc = Data()
        for nal in [slice1, slice2] {
            var lenBE = UInt32(nal.count).bigEndian
            avcc.append(Data(bytes: &lenBE, count: 4))
            avcc.append(nal)
        }

        let result = try RemoteCameraH264Converter.convertAVCCDataToAnnexB(
            avcc,
            lengthSize: 4,
            spsList: [sps],
            ppsList: [pps],
            forceKeyframe: false,
            prependParameterSets: true
        )

        #expect(result.isKeyframe == false)

        var expected = Data()
        expected.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
        expected.append(slice1)
        expected.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
        expected.append(slice2)

        #expect(result.annexB == expected)
    }

    @Test func avccToAnnexB_supportsTwoByteLengthAndRejectsMalformed() throws {
        let nal = Data([0x41, 0xAA, 0xBB])
        var avcc2 = Data([0x00, 0x03])
        avcc2.append(nal)

        let res = try RemoteCameraH264Converter.convertAVCCDataToAnnexB(avcc2, lengthSize: 2)
        #expect(res.isKeyframe == false)
        #expect(res.annexB == Data([0x00, 0x00, 0x00, 0x01, 0x41, 0xAA, 0xBB]))

        // Invalid lengthSize
        #expect(throws: RemoteCameraProtocolError.invalidAVCCLengthSize(3)) {
            _ = try RemoteCameraH264Converter.convertAVCCDataToAnnexB(avcc2, lengthSize: 3)
        }

        // Truncated NALU payload (claims 10 bytes, only 2 present)
        let truncated = Data([0x00, 0x00, 0x00, 0x0A, 0x65, 0x88])
        #expect(throws: RemoteCameraProtocolError.malformedAVCCData) {
            _ = try RemoteCameraH264Converter.convertAVCCDataToAnnexB(truncated, lengthSize: 4)
        }
    }
}
