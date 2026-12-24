//
//  RemoteCameraProtocolTests.swift
//  Scrcpy Remote Tests
//
//  Unit tests for SCAM v1 wire framing, Big-Endian header serialization/deserialization,
//  validation bounds, and H.264 AVCC-to-Annex-B conversion.
//

import Foundation
import UIKit
import Testing
@testable import Scrcpy_Remote

@Suite(.serialized)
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
        #expect(RemoteCameraTransferMode.hevcAllIntra.wireCodec == .hevc)
        #expect(RemoteCameraTransferMode.hevcAllIntra.wireCodec.rawValue == 0x04)
        #expect(RemoteCameraTransferMode.hevcAllIntra.isAllIndependentFrames == true)
        #expect(RemoteCameraTransferMode.hevcAllIntra.shortLabel == "I-265")
        #expect(RemoteCameraTransferMode.hevcAllIntra.targetBitrateBps(for: .p720) == 16_000_000)
        #expect(RemoteCameraTransferMode.hevcAllIntra.targetBitrateBps(for: .p1080) == 22_000_000)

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

    // MARK: - HEVC (H.265, SCAM codec 0x04) HVCC-to-Annex-B

    @Test func hevc_headerAndHvccToAnnexBPrependsVPSSPSPPS() throws {
        // HEVC NAL types: VPS=32 (0x40), SPS=33 (0x42), PPS=34 (0x44), IDR_W_RADL=19 (0x26)
        let vps = Data([0x40, 0x01, 0x0C, 0x01])
        let sps = Data([0x42, 0x01, 0x01, 0x01, 0x60])
        let pps = Data([0x44, 0x01, 0xC1, 0x73])
        let idr = Data([0x26, 0x01, 0xAF, 0x08, 0x11])

        var hvcc = Data()
        var lenBE = UInt32(idr.count).bigEndian
        hvcc.append(Data(bytes: &lenBE, count: 4))
        hvcc.append(idr)

        let converted = try RemoteCameraHEVCConverter.convertHVCCDataToAnnexB(
            hvcc,
            lengthSize: 4,
            vpsList: [vps],
            spsList: [sps],
            ppsList: [pps],
            forceKeyframe: false,
            prependParameterSets: true
        )

        #expect(converted.isKeyframe == true)

        var expected = Data()
        expected.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
        expected.append(vps)
        expected.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
        expected.append(sps)
        expected.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
        expected.append(pps)
        expected.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
        expected.append(idr)
        #expect(converted.annexB == expected)

        // Wrap in SCAM v1 packet with codec 0x04
        let packet = try RemoteCameraHeader.makePacket(
            codec: .hevc,
            flags: [.keyframe],
            rotationQuarters: .deg0,
            width: 1920,
            height: 1080,
            ptsMs: 888,
            payload: converted.annexB
        )
        let header = try RemoteCameraHeader.decode(packet)
        #expect(header.codec == .hevc)
        #expect(header.codec.rawValue == 0x04)
        #expect(header.flags.contains(.keyframe))
        #expect(header.payloadLength == UInt32(converted.annexB.count))
    }

    // MARK: - SCMC v1 Bidirectional Control Protocol

    @Test func scmc_exactByteLayoutAndStreamFraming() throws {
        let subscribe = [UInt8](RemoteCameraControlPacket.makeSubscribePacket())
        #expect(subscribe == [0x53, 0x43, 0x4D, 0x43, 0x01, 0x01, 0x00, 0x00])

        let ping = [UInt8](RemoteCameraControlPacket.makePingPacket())
        #expect(ping == [0x53, 0x43, 0x4D, 0x43, 0x01, 0x02, 0x00, 0x00])

        let pong = [UInt8](RemoteCameraControlPacket.makePongPacket())
        #expect(pong == [0x53, 0x43, 0x4D, 0x43, 0x01, 0x03, 0x00, 0x00])

        let event = RemoteCameraControlEvent(
            state: .frontActive,
            flags: [.filteredApplied],
            targetWidth: 1280,     // 0x0500
            targetHeight: 720,     // 0x02D0
            activeStreams: 2,      // 0x0002
            seq: 0x01020304
        )
        let frame = [UInt8](RemoteCameraControlPacket.makeCameraStatePacket(event))
        #expect(frame.count == 20)
        #expect(Array(frame[0..<4]) == [0x53, 0x43, 0x4D, 0x43])
        #expect(frame[4] == 0x01)
        #expect(frame[5] == 0x10)
        #expect(Array(frame[6..<8]) == [0x00, 0x0C])
        #expect(frame[8] == 0x02) // FRONT_ACTIVE
        #expect(frame[9] == 0x01) // filtered_applied
        #expect(Array(frame[10..<12]) == [0x05, 0x00])
        #expect(Array(frame[12..<14]) == [0x02, 0xD0])
        #expect(Array(frame[14..<16]) == [0x00, 0x02])
        #expect(Array(frame[16..<20]) == [0x01, 0x02, 0x03, 0x04])

        // Test coalesced + byte-by-byte fragmented parsing
        var combined = Data()
        combined.append(contentsOf: pong)
        combined.append(contentsOf: frame)
        combined.append(contentsOf: pong)

        var parser = RemoteCameraControlFrameParser()
        var decoded: [RemoteCameraControlMessage] = []
        for byte in combined {
            decoded.append(contentsOf: try parser.append(Data([byte])))
        }
        #expect(parser.bufferedByteCount == 0)
        #expect(decoded == [.pong, .cameraState(event), .pong])
    }

    @Test func scmc_parserRejectsCorruptedHeader() {
        var parser = RemoteCameraControlFrameParser()
        #expect(throws: RemoteCameraControlProtocolError.invalidMagic([0x00, 0x43, 0x4D, 0x43])) {
            _ = try parser.append(Data([0x00, 0x43, 0x4D, 0x43, 0x01, 0x03, 0x00, 0x00]))
        }

        var parser2 = RemoteCameraControlFrameParser()
        #expect(throws: RemoteCameraControlProtocolError.invalidAndroidCameraState(0x09)) {
            _ = try parser2.append(Data([
                0x53, 0x43, 0x4D, 0x43, 0x01, 0x10, 0x00, 0x0C,
                0x09, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01
            ]))
        }
    }

    // MARK: - SCMC v1 EVT_HAPTIC (0x11) Real Capture Vectors, Bounds & Policy

    @Test func scmcHaptic_realDeviceCaptureVectorsRoundTripAndFragmentedStream() throws {
        // Real PKX110 capture #1: transient click/touch
        let transientHex: [UInt8] = [
            0x53, 0x43, 0x4D, 0x43, 0x01, 0x11, 0x00, 0x0C,
            0x01, 0x80, 0xBF, 0x01, 0x00, 0x0C, 0x00, 0x07,
            0x00, 0x00, 0x00, 0x05
        ]
        let expectedTransient = RemoteHapticEvent(
            kind: .transient,
            intensity: 128,
            sharpness: 191,
            usage: .touch,
            durationMs: 12,
            effectId: 7,
            seq: 5
        )
        #expect([UInt8](RemoteCameraControlPacket.makeHapticPacket(expectedTransient)) == transientHex)

        // Real PKX110 capture #2: continuous notification vibration (signed effect_id = -1)
        let continuousHex: [UInt8] = [
            0x53, 0x43, 0x4D, 0x43, 0x01, 0x11, 0x00, 0x0C,
            0x02, 0xD9, 0x6B, 0x03, 0x00, 0xC8, 0xFF, 0xFF,
            0x00, 0x00, 0x00, 0x0A
        ]
        let expectedContinuous = RemoteHapticEvent(
            kind: .continuous,
            intensity: 217,
            sharpness: 107,
            usage: .notification,
            durationMs: 200,
            effectId: -1,
            seq: 10
        )
        #expect([UInt8](RemoteCameraControlPacket.makeHapticPacket(expectedContinuous)) == continuousHex)

        // Real PKX110 capture #3: stop continuous vibration
        let stopHex: [UInt8] = [
            0x53, 0x43, 0x4D, 0x43, 0x01, 0x11, 0x00, 0x0C,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xFF, 0xFF,
            0x00, 0x00, 0x00, 0x0B
        ]
        let expectedStop = RemoteHapticEvent(
            kind: .stop,
            intensity: 0,
            sharpness: 0,
            usage: .unknown,
            durationMs: 0,
            effectId: -1,
            seq: 11
        )
        #expect([UInt8](RemoteCameraControlPacket.makeHapticPacket(expectedStop)) == stopHex)

        // Multiplexed stream (pong + camera state + 3 haptic frames) fed byte-by-byte
        let camEvent = RemoteCameraControlEvent(state: .backActive, flags: [], targetWidth: 1280, targetHeight: 720, activeStreams: 1, seq: 1)
        var combined = Data()
        combined.append(RemoteCameraControlPacket.makePongPacket())
        combined.append(RemoteCameraControlPacket.makeCameraStatePacket(camEvent))
        combined.append(contentsOf: transientHex)
        combined.append(contentsOf: continuousHex)
        combined.append(contentsOf: stopHex)

        var parser = RemoteCameraControlFrameParser()
        var decoded: [RemoteCameraControlMessage] = []
        for byte in combined {
            decoded.append(contentsOf: try parser.append(Data([byte])))
        }

        #expect(parser.bufferedByteCount == 0)
        #expect(decoded == [
            .pong,
            .cameraState(camEvent),
            .haptic(expectedTransient),
            .haptic(expectedContinuous),
            .haptic(expectedStop)
        ])
    }

    @Test func scmcHaptic_boundsTruncatedInvalidPayloadLengthUnknownKindAndSignedEffectId() throws {
        // Truncated 19-byte haptic frame buffers until final byte arrives
        let validFrame: [UInt8] = [
            0x53, 0x43, 0x4D, 0x43, 0x01, 0x11, 0x00, 0x0C,
            0x01, 0x80, 0xBF, 0x02, 0x00, 0x0F, 0x80, 0x00, // effect_id = -32768 (Int16.min), usage = ime(2)
            0x00, 0x00, 0x00, 0x2A
        ]
        var truncParser = RemoteCameraControlFrameParser()
        let partial = try truncParser.append(Data(validFrame.prefix(19)))
        #expect(partial.isEmpty)
        #expect(truncParser.bufferedByteCount == 19)
        let completed = try truncParser.append(Data(validFrame.suffix(1)))
        #expect(truncParser.bufferedByteCount == 0)
        #expect(completed == [.haptic(RemoteHapticEvent(
            kind: .transient,
            intensity: 0x80,
            sharpness: 0xBF,
            usage: .ime,
            durationMs: 15,
            effectId: Int16.min,
            seq: 42
        ))])

        // Positive signed Int16.max effect_id + unknown future usage falls back to .unknown
        let maxEffectFrame: [UInt8] = [
            0x53, 0x43, 0x4D, 0x43, 0x01, 0x11, 0x00, 0x0C,
            0x01, 0xFF, 0x00, 0x7F, 0x00, 0x14, 0x7F, 0xFF, // usage=0x7F -> .unknown, effect_id=32767
            0x00, 0x00, 0x00, 0x2B
        ]
        var maxParser = RemoteCameraControlFrameParser()
        let maxMsgs = try maxParser.append(Data(maxEffectFrame))
        #expect(maxMsgs == [.haptic(RemoteHapticEvent(
            kind: .transient,
            intensity: 255,
            sharpness: 0,
            usage: .unknown,
            durationMs: 20,
            effectId: Int16.max,
            seq: 43
        ))])

        // Invalid payload_len (11 bytes instead of 12)
        var shortLenParser = RemoteCameraControlFrameParser()
        #expect(throws: RemoteCameraControlProtocolError.invalidHapticPayloadLength(11)) {
            _ = try shortLenParser.append(Data([
                0x53, 0x43, 0x4D, 0x43, 0x01, 0x11, 0x00, 0x0B,
                0x01, 0x80, 0x80, 0x01, 0x00, 0x0C, 0xFF, 0xFF, 0x00, 0x00, 0x00
            ]))
        }

        // Invalid payload_len (13 bytes instead of 12)
        var longLenParser = RemoteCameraControlFrameParser()
        #expect(throws: RemoteCameraControlProtocolError.invalidHapticPayloadLength(13)) {
            _ = try longLenParser.append(Data([
                0x53, 0x43, 0x4D, 0x43, 0x01, 0x11, 0x00, 0x0D,
                0x01, 0x80, 0x80, 0x01, 0x00, 0x0C, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x01, 0x00
            ]))
        }

        // Unknown haptic kind (0x03)
        var badKindParser = RemoteCameraControlFrameParser()
        #expect(throws: RemoteCameraControlProtocolError.invalidHapticKind(0x03)) {
            _ = try badKindParser.append(Data([
                0x53, 0x43, 0x4D, 0x43, 0x01, 0x11, 0x00, 0x0C,
                0x03, 0x80, 0x80, 0x01, 0x00, 0x0C, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x01
            ]))
        }

        // Unsupported protocol version (0x02) on haptic frame
        var badVerParser = RemoteCameraControlFrameParser()
        #expect(throws: RemoteCameraControlProtocolError.unsupportedVersion(0x02)) {
            _ = try badVerParser.append(Data([
                0x53, 0x43, 0x4D, 0x43, 0x02, 0x11, 0x00, 0x0C,
                0x01, 0x80, 0x80, 0x01, 0x00, 0x0C, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x01
            ]))
        }
    }

    @Test func remoteHapticMath_scalingAndClampingBounds() {
        // Real transient vector at 100% scale: intensity=128/255, sharpness=191/255, duration=12ms -> clamped 0.03s
        let p1 = RemoteHapticMath.resolve(intensityByte: 128, sharpnessByte: 191, durationMs: 12, userScale: 1.0)
        #expect(abs(p1.intensity - (128.0 / 255.0)) < 0.0001)
        #expect(abs(p1.sharpness - (191.0 / 255.0)) < 0.0001)
        #expect(abs(p1.duration - 0.03) < 0.0001)

        // Real continuous notification vector at 150% scale: 217/255 * 1.5 = 1.276 -> clamped to 1.0, duration=200ms -> 0.2s
        let p2 = RemoteHapticMath.resolve(intensityByte: 217, sharpnessByte: 107, durationMs: 200, userScale: 1.5)
        #expect(abs(p2.intensity - 1.0) < 0.0001)
        #expect(abs(p2.sharpness - (107.0 / 255.0)) < 0.0001)
        #expect(abs(p2.duration - 0.2) < 0.0001)

        // Lower bound clamping: intensity=0 -> 0.05; duration=0 -> 0.03; out-of-range userScale=0.1 -> clamped to 0.5
        let pLow = RemoteHapticMath.resolve(intensityByte: 0, sharpnessByte: 0, durationMs: 0, userScale: 0.1)
        #expect(abs(pLow.intensity - 0.05) < 0.0001)
        #expect(abs(pLow.sharpness - 0.0) < 0.0001)
        #expect(abs(pLow.duration - 0.03) < 0.0001)

        // 50% scale on mid-high intensity (200/255 * 0.5 = 0.39215)
        let pHalf = RemoteHapticMath.resolve(intensityByte: 200, sharpnessByte: 255, durationMs: 6500, userScale: 0.5)
        #expect(abs(pHalf.intensity - ((200.0 / 255.0) * 0.5)) < 0.0001)
        #expect(abs(pHalf.sharpness - 1.0) < 0.0001)
        #expect(abs(pHalf.duration - 5.0) < 0.0001)

        // User scale clamp boundaries
        #expect(RemoteHapticMath.clampScale(0.2) == 0.5)
        #expect(RemoteHapticMath.clampScale(1.0) == 1.0)
        #expect(RemoteHapticMath.clampScale(2.5) == 1.5)
        #expect(RemoteHapticMath.clampScale(.nan) == 1.0)
    }

    @Test func scmcControlPolicy_allFourFeatureCombinationsAndDisconnectedSession() {
        // Active ADB session: connect whenever EITHER autoFollowCamera OR syncAndroidHaptics is enabled
        #expect(SCMCControlPolicy.shouldConnect(isScrcpySessionConnected: true, autoFollowCamera: false, syncAndroidHaptics: true) == true)
        #expect(SCMCControlPolicy.shouldConnect(isScrcpySessionConnected: true, autoFollowCamera: true, syncAndroidHaptics: false) == true)
        #expect(SCMCControlPolicy.shouldConnect(isScrcpySessionConnected: true, autoFollowCamera: true, syncAndroidHaptics: true) == true)
        #expect(SCMCControlPolicy.shouldConnect(isScrcpySessionConnected: true, autoFollowCamera: false, syncAndroidHaptics: false) == false)

        // Disconnected session: always disconnect regardless of toggles
        #expect(SCMCControlPolicy.shouldConnect(isScrcpySessionConnected: false, autoFollowCamera: true, syncAndroidHaptics: true) == false)
        #expect(SCMCControlPolicy.shouldConnect(isScrcpySessionConnected: false, autoFollowCamera: true, syncAndroidHaptics: false) == false)
        #expect(SCMCControlPolicy.shouldConnect(isScrcpySessionConnected: false, autoFollowCamera: false, syncAndroidHaptics: true) == false)
        #expect(SCMCControlPolicy.shouldConnect(isScrcpySessionConnected: false, autoFollowCamera: false, syncAndroidHaptics: false) == false)
    }

    // MARK: - Auto-Follow State Machine (Option 1)

    @Test func autoFollow_fullAutoStartSwitchStopAndManualOverride() {
        var sm = RemoteCameraAutoFollowStateMachine()
        sm.onControlConnected()

        // 1. Initial IDLE snapshot does nothing
        let c0 = sm.handleEvent(RemoteCameraControlEvent(state: .idle, seq: 1), isStreaming: false, currentLens: .back, isAppActive: true, now: 10)
        #expect(c0 == [.clearBackgroundNotification])

        // 2. Android opens back camera while foreground -> auto-launch collapsed mini pill
        let c1 = sm.handleEvent(RemoteCameraControlEvent(state: .backActive, seq: 2), isStreaming: false, currentLens: .back, isAppActive: true, now: 11)
        #expect(c1 == [.clearBackgroundNotification, .startAutoStream(lens: .back, collapsed: true)])
        #expect(sm.isAutoLaunchedSession == true)

        // 3. Android switches to front camera -> auto-switch lens
        let c2 = sm.handleEvent(RemoteCameraControlEvent(state: .frontActive, seq: 3), isStreaming: true, currentLens: .back, isAppActive: true, now: 12)
        #expect(c2 == [.switchLens(lens: .front)])

        // 4. User manually flips camera on iPhone -> override respected, no bounce-back
        sm.onUserManuallyFlippedCamera()
        #expect(sm.userOverrodeLensThisSession == true)
        let c3 = sm.handleEvent(RemoteCameraControlEvent(state: .backActive, seq: 4), isStreaming: true, currentLens: .front, isAppActive: true, now: 13)
        #expect(c3.isEmpty)

        // 5. Android closes camera (IDLE) -> auto-stop and reset override flag
        let c4 = sm.handleEvent(RemoteCameraControlEvent(state: .idle, seq: 5), isStreaming: true, currentLens: .front, isAppActive: true, now: 14)
        #expect(c4 == [.clearBackgroundNotification, .stopStream])
        #expect(sm.userOverrodeLensThisSession == false)
        #expect(sm.isAutoLaunchedSession == false)
    }

    @Test func autoFollow_manualBoundariesAndSuppression() {
        var sm = RemoteCameraAutoFollowStateMachine()

        // Manual start should NOT be closed by initial IDLE snapshot upon control reconnect.
        sm.onUserManuallyStartedStream()
        sm.onControlConnected()
        let initialIdle = sm.handleEvent(RemoteCameraControlEvent(state: .idle, seq: 1), isStreaming: true, currentLens: .back, isAppActive: true, now: 100)
        #expect(initialIdle == [.clearBackgroundNotification])

        // Auto-launch then user manually stops while Android stays ACTIVE -> suppressed until IDLE
        let autoStart = sm.handleEvent(RemoteCameraControlEvent(state: .backActive, seq: 2), isStreaming: false, currentLens: .back, isAppActive: true, now: 101)
        #expect(autoStart == [.clearBackgroundNotification, .startAutoStream(lens: .back, collapsed: true)])

        sm.onUserManuallyStoppedStream()
        #expect(sm.suppressedActiveState == true)

        let repeatActive = sm.handleEvent(RemoteCameraControlEvent(state: .frontActive, seq: 3), isStreaming: false, currentLens: .back, isAppActive: true, now: 102)
        #expect(repeatActive.isEmpty)

        // Android returns to IDLE -> clears suppression
        _ = sm.handleEvent(RemoteCameraControlEvent(state: .idle, seq: 4), isStreaming: false, currentLens: .back, isAppActive: true, now: 103)
        #expect(sm.suppressedActiveState == false)

        // Next ACTIVE auto-launches again
        let nextActive = sm.handleEvent(RemoteCameraControlEvent(state: .frontActive, seq: 5), isStreaming: false, currentLens: .back, isAppActive: true, now: 104)
        #expect(nextActive == [.clearBackgroundNotification, .startAutoStream(lens: .front, collapsed: true)])
    }

    @Test func autoFollow_backgroundNotificationAndForegroundResume() {
        var sm = RemoteCameraAutoFollowStateMachine()
        sm.onControlConnected()

        // App in background receives FRONT_ACTIVE -> schedule local notification, do not start capture
        let bgCmds = sm.handleEvent(RemoteCameraControlEvent(state: .frontActive, seq: 1), isStreaming: false, currentLens: .back, isAppActive: false, now: 200)
        #expect(bgCmds == [.scheduleBackgroundNotification(lens: .front)])

        // Duplicate FRONT_ACTIVE in background should not spam duplicate notifications
        let dupBg = sm.handleEvent(RemoteCameraControlEvent(state: .frontActive, seq: 2), isStreaming: false, currentLens: .back, isAppActive: false, now: 201)
        #expect(dupBg.isEmpty)

        // User taps notification / foregrounds app while Android is still active -> auto-start collapsed
        let resumeCmds = sm.onAppBecameActive(isStreaming: false, currentLens: .back, now: 205, requestedLens: .front)
        #expect(resumeCmds == [.clearBackgroundNotification, .startAutoStream(lens: .front, collapsed: true)])

        // If Android returns to IDLE before user returns, foregrounding must NOT start stream
        _ = sm.handleEvent(RemoteCameraControlEvent(state: .backActive, seq: 3), isStreaming: false, currentLens: .back, isAppActive: false, now: 300)
        _ = sm.handleEvent(RemoteCameraControlEvent(state: .idle, seq: 4), isStreaming: false, currentLens: .back, isAppActive: false, now: 305)
        let staleResume = sm.onAppBecameActive(isStreaming: false, currentLens: .back, now: 310, requestedLens: .back)
        #expect(staleResume == [.clearBackgroundNotification])
    }

    // MARK: - ADB Video Codec & Encoder Chinese Annotations

    @Test func adbEncoderAnnotations_labelsAndHardwareFirstSorting() {
        #expect(ADBVideoCodec.h264.displayName == "H.264（延迟最短 · 通用稳定）")
        #expect(ADBVideoCodec.h265.displayName == "H.265 / HEVC（同码率画质更高 · 均衡推荐）")

        let hwAvc = ADBVideoEncoderAnnotation.describe(encoderName: "c2.qti.avc.encoder", mediaType: "video/avc")
        #expect(hwAvc.label == "硬件编码 · 延迟最短")
        #expect(hwAvc.isSoftware == false)

        let hwHevc = ADBVideoEncoderAnnotation.describe(encoderName: "c2.qti.hevc.encoder", mediaType: "video/hevc")
        #expect(hwHevc.label == "硬件编码 · 画质与延迟均衡")
        #expect(hwHevc.isSoftware == false)

        let hwCq = ADBVideoEncoderAnnotation.describe(encoderName: "c2.qti.hevc.encoder.cq", mediaType: "video/hevc")
        #expect(hwCq.label == "硬件编码 · 画质最高（恒定质量，码率波动较大）")
        #expect(hwCq.isSoftware == false)

        let swC2 = ADBVideoEncoderAnnotation.describe(encoderName: "c2.android.avc.encoder", mediaType: "video/avc")
        let swGoogle = ADBVideoEncoderAnnotation.describe(encoderName: "c2.google.hevc.encoder", mediaType: "video/hevc")
        let swOmx = ADBVideoEncoderAnnotation.describe(encoderName: "OMX.google.h264.encoder", mediaType: "video/avc")
        for sw in [swC2, swGoogle, swOmx] {
            #expect(sw.label == "软件编码 · 延迟高/耗电（不推荐）")
            #expect(sw.isSoftware == true)
            #expect(sw.sortRank > hwCq.sortRank)
            #expect(sw.sortRank > hwHevc.sortRank)
            #expect(sw.sortRank > hwAvc.sortRank)
        }
    }

    // MARK: - Remote Camera PiP Overlay Preview Layer Regression Guard

    @MainActor
    @Test func remoteCameraPiPView_noGlassOcclusionAndValidPreviewLayerFrame() {
        let streamer = RemoteCameraStreamer()
        let pip = RemoteCameraPiPView(streamer: streamer, initialCollapsed: false)
        pip.setNeedsLayout()
        pip.layoutIfNeeded()

        // Guard against iOS 26/27 UIGlassEffect black-screen regression:
        // no UIVisualEffectView should exist inside cardView around AVCaptureVideoPreviewLayer.
        func containsVisualEffectView(_ view: UIView) -> Bool {
            if view is UIVisualEffectView { return true }
            return view.subviews.contains(where: containsVisualEffectView)
        }
        #expect(containsVisualEffectView(pip.cardView) == false)

        // Expanded PiP must expose a visible, non-zero previewContainer with previewLayer attached & sized.
        #expect(pip.previewContainer.isHidden == false)
        #expect(pip.previewContainer.bounds.width > 100)
        #expect(pip.previewContainer.bounds.height > 100)
        #expect(streamer.previewLayer.superlayer === pip.previewContainer.layer)
        #expect(streamer.previewLayer.frame == pip.previewContainer.bounds)

        // Auto-follow collapsed -> expanded transition must restore non-zero previewContainer & previewLayer frame.
        let collapsedPiP = RemoteCameraPiPView(streamer: streamer, initialCollapsed: true)
        collapsedPiP.setNeedsLayout()
        collapsedPiP.layoutIfNeeded()
        #expect(collapsedPiP.previewContainer.isHidden == true)

        collapsedPiP.setCollapsed(false, animated: false)
        collapsedPiP.setNeedsLayout()
        collapsedPiP.layoutIfNeeded()
        #expect(collapsedPiP.previewContainer.isHidden == false)
        #expect(collapsedPiP.previewContainer.bounds.width > 100)
        #expect(collapsedPiP.previewContainer.bounds.height > 100)
        #expect(streamer.previewLayer.superlayer === collapsedPiP.previewContainer.layer)
        #expect(streamer.previewLayer.frame == collapsedPiP.previewContainer.bounds)
    }
}
