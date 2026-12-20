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
                codec: .rawNV12,
                flags: [.keyframe, .mirrorHorizontal],
                rotationQuarters: .deg0,
                width: 1920,
                height: 1080,
                ptsMs: 12_345,
                payloadLength: UInt32(RemoteCameraNV12Packer.expectedPayloadLength(width: 1920, height: 1080))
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

        // Payload length > 16 MiB
        #expect(RemoteCameraHeader.maxPayloadLength >= 16_777_216)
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

    // MARK: - RAW NV12 (0x03) Tight Stride Packing

    @Test func rawNV12_stripsRowStridePaddingExactly() throws {
        let width = 6
        let height = 4
        let yStride = 16 // 10 bytes of trailing padding per Y row
        let uvStride = 16 // 10 bytes of trailing padding per UV row
        let sentinel: UInt8 = 0xEE

        var yPlane = Data(repeating: sentinel, count: height * yStride)
        var expectedY = Data()
        for row in 0..<height {
            for col in 0..<width {
                let val = UInt8(row * 16 + col + 1)
                yPlane[row * yStride + col] = val
                expectedY.append(val)
            }
        }

        let uvHeight = height / 2
        var uvPlane = Data(repeating: sentinel, count: uvHeight * uvStride)
        var expectedUV = Data()
        for row in 0..<uvHeight {
            for col in 0..<width {
                let val = UInt8(0x80 + row * 16 + col)
                uvPlane[row * uvStride + col] = val
                expectedUV.append(val)
            }
        }

        let packed = RemoteCameraNV12Packer.packNV12(
            yPlane: yPlane,
            yBytesPerRow: yStride,
            uvPlane: uvPlane,
            uvBytesPerRow: uvStride,
            width: width,
            height: height
        )

        let expectedLen = width * height * 3 / 2
        #expect(expectedLen == 36)
        #expect(packed?.count == expectedLen)

        var expectedFull = Data()
        expectedFull.append(expectedY)
        expectedFull.append(expectedUV)
        #expect(packed == expectedFull)
        #expect(packed?.contains(sentinel) == false)

        // Wrap in SCAM v1 packet with codec 0x03 + mirror flag
        let packet = try RemoteCameraHeader.makePacket(
            codec: .rawNV12,
            flags: [.keyframe, .mirrorHorizontal],
            rotationQuarters: .deg0,
            width: UInt16(width),
            height: UInt16(height),
            ptsMs: 555,
            payload: try #require(packed)
        )
        let header = try RemoteCameraHeader.decode(packet)
        #expect(header.codec == .rawNV12)
        #expect(header.codec.rawValue == 0x03)
        #expect(header.flags.contains(.mirrorHorizontal))
        #expect(header.payloadLength == UInt32(expectedLen))
    }

    @Test func rawNV12_rejectsOddDimensionsAndInvalidStrides() {
        let dummy = Data(repeating: 0x10, count: 128)
        #expect(RemoteCameraNV12Packer.packNV12(yPlane: dummy, yBytesPerRow: 16, uvPlane: dummy, uvBytesPerRow: 16, width: 5, height: 4) == nil)
        #expect(RemoteCameraNV12Packer.packNV12(yPlane: dummy, yBytesPerRow: 16, uvPlane: dummy, uvBytesPerRow: 16, width: 4, height: 3) == nil)
        #expect(RemoteCameraNV12Packer.packNV12(yPlane: dummy, yBytesPerRow: 2, uvPlane: dummy, uvBytesPerRow: 4, width: 4, height: 4) == nil)
        #expect(RemoteCameraNV12Packer.expectedPayloadLength(width: 1280, height: 720) == 1_382_400)
        #expect(RemoteCameraNV12Packer.expectedPayloadLength(width: 1920, height: 1080) == 3_110_400)
    }

    // MARK: - Transfer Modes & Resolution Metadata

    @Test func transferModes_propertiesAndBitrates() {
        #expect(RemoteCameraTransferMode.h264AllIntra.wireCodec == .h264)
        #expect(RemoteCameraTransferMode.h264AllIntra.isAllIndependentFrames == true)
        #expect(RemoteCameraTransferMode.h264AllIntra.targetBitrateBps(for: .p720) == 20_000_000)

        #expect(RemoteCameraTransferMode.h264HighBitrate.wireCodec == .h264)
        #expect(RemoteCameraTransferMode.h264HighBitrate.isAllIndependentFrames == false)
        #expect(RemoteCameraTransferMode.h264HighBitrate.targetBitrateBps(for: .p720) == 12_000_000)
        #expect(RemoteCameraTransferMode.h264HighBitrate.targetBitrateBps(for: .p1080) == 16_000_000)

        #expect(RemoteCameraTransferMode.rawNV12.wireCodec == .rawNV12)
        #expect(RemoteCameraTransferMode.rawNV12.isAllIndependentFrames == true)

        #expect(RemoteCameraTransferMode.jpeg.wireCodec == .jpeg)
        #expect(RemoteCameraTransferMode.jpeg.isAllIndependentFrames == true)
    }

    // MARK: - Reference-Safe Send Backpressure State Machine

    @Test func backpressureQueue_independentFramesOverwriteSafely() {
        var q = RemoteCameraBackpressureQueue(maxInterFrameQueueDepth: 2)
        let f1 = RemoteCameraQueuedPacket(data: Data([1]), isKeyframe: true, isIndependentFrame: true)
        let f2 = RemoteCameraQueuedPacket(data: Data([2]), isKeyframe: true, isIndependentFrame: true)
        let f3 = RemoteCameraQueuedPacket(data: Data([3]), isKeyframe: true, isIndependentFrame: true)

        let r1 = q.enqueueVideo(f1)
        #expect(r1.packetToSendImmediately == f1)
        #expect(r1.requestImmediateKeyframe == false)

        let r2 = q.enqueueVideo(f2)
        #expect(r2.packetToSendImmediately == nil)
        #expect(q.awaitingKeyframe == false)

        // Overwrites f2 with f3 (drop-oldest) without triggering keyframe wait
        let r3 = q.enqueueVideo(f3)
        #expect(r3.packetToSendImmediately == nil)
        #expect(r3.requestImmediateKeyframe == false)
        #expect(q.awaitingKeyframe == false)

        let next = q.onSendCompleted()
        #expect(next == f3)
        #expect(q.onSendCompleted() == nil)
        #expect(q.isSending == false)
    }

    @Test func backpressureQueue_interFrameCongestionForcesIDRAndBlocksBrokenPFrames() {
        var q = RemoteCameraBackpressureQueue(maxInterFrameQueueDepth: 1)
        let i0 = RemoteCameraQueuedPacket(data: Data([0x10]), isKeyframe: true, isIndependentFrame: false)
        let p1 = RemoteCameraQueuedPacket(data: Data([0x11]), isKeyframe: false, isIndependentFrame: false)
        let p2 = RemoteCameraQueuedPacket(data: Data([0x12]), isKeyframe: false, isIndependentFrame: false)
        let p3 = RemoteCameraQueuedPacket(data: Data([0x13]), isKeyframe: false, isIndependentFrame: false)
        let i1 = RemoteCameraQueuedPacket(data: Data([0x20]), isKeyframe: true, isIndependentFrame: false)
        let p4 = RemoteCameraQueuedPacket(data: Data([0x21]), isKeyframe: false, isIndependentFrame: false)

        // Start sending I0 immediately
        #expect(q.enqueueVideo(i0).packetToSendImmediately == i0)
        // P1 queues cleanly (depth 1, no drop)
        let rp1 = q.enqueueVideo(p1)
        #expect(rp1.packetToSendImmediately == nil)
        #expect(rp1.droppedNonKeyframe == false)
        #expect(rp1.requestImmediateKeyframe == false)

        // P2 hits congestion -> drops queued P1 & incoming P2, enters awaitingKeyframe, requests immediate IDR
        let rp2 = q.enqueueVideo(p2)
        #expect(rp2.packetToSendImmediately == nil)
        #expect(rp2.droppedNonKeyframe == true)
        #expect(rp2.requestImmediateKeyframe == true)
        #expect(q.awaitingKeyframe == true)
        #expect(q.pendingCount == 0)

        // I0 completes sending -> queue is empty, still awaiting IDR
        #expect(q.onSendCompleted() == nil)
        #expect(q.isSending == false)
        #expect(q.awaitingKeyframe == true)

        // Subsequent P3 MUST be dropped silently while awaiting IDR
        let rp3 = q.enqueueVideo(p3)
        #expect(rp3.packetToSendImmediately == nil)
        #expect(rp3.droppedNonKeyframe == true)
        #expect(q.awaitingKeyframe == true)

        // Fresh IDR I1 arrives -> clears awaitingKeyframe and sends immediately
        let ri1 = q.enqueueVideo(i1)
        #expect(ri1.packetToSendImmediately == i1)
        #expect(ri1.droppedNonKeyframe == false)
        #expect(q.awaitingKeyframe == false)

        // Subsequent P4 queues normally on the clean GOP
        let rp4 = q.enqueueVideo(p4)
        #expect(rp4.packetToSendImmediately == nil)
        #expect(rp4.droppedNonKeyframe == false)
        #expect(q.onSendCompleted() == p4)
    }

    @Test func backpressureQueue_encoderDropForcesKeyframeRecovery() {
        var q = RemoteCameraBackpressureQueue(maxInterFrameQueueDepth: 2)
        let p1 = RemoteCameraQueuedPacket(data: Data([1]), isKeyframe: false, isIndependentFrame: false)
        let i1 = RemoteCameraQueuedPacket(data: Data([2]), isKeyframe: true, isIndependentFrame: false)

        #expect(q.noteEncoderDroppedFrame(isIndependentMode: true) == false)
        #expect(q.awaitingKeyframe == false)

        #expect(q.noteEncoderDroppedFrame(isIndependentMode: false) == true)
        #expect(q.awaitingKeyframe == true)

        // P-frame rejected until IDR arrives
        #expect(q.enqueueVideo(p1).droppedNonKeyframe == true)
        #expect(q.enqueueVideo(i1).packetToSendImmediately == i1)
        #expect(q.awaitingKeyframe == false)
    }
}
