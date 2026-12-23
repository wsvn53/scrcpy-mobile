//
//  NativeMultiWindowVirtualAppTests.swift
//  Scrcpy Remote Tests
//
//  Comprehensive physical-device unit tests for the SDL-free Native Multi-Window
//  Virtual App Engine & iPadOS Drag-to-Create Window experience:
//  1. ADB local daemon socket protocol encoding & status parsing.
//  2. scrcpy v4.0 server launch command builder & virtual display ID log extraction.
//  3. scrcpy v4.0 stream protocol header parsing (64B device meta, 4B codec id,
//     12B session packet with MSB=1, 12B media packet with config/keyframe/PTS).
//  4. Exact scrcpy v4.0 control message binary serialization (`control_msg.c` parity):
//     INJECT_KEYCODE, INJECT_TEXT, INJECT_TOUCH_EVENT, INJECT_SCROLL_EVENT,
//     BACK_OR_SCREEN_ON, SET_CLIPBOARD, ROTATE_DEVICE, START_APP, RESET_VIDEO, RESIZE_DISPLAY.
//  5. Annex-B -> AVCC/HVCC NAL extraction, length-prefixed packing, real H.264
//     `CMVideoFormatDescription` creation, and low-latency `CMSampleBuffer` assembly.
//  6. Multi-instance `scid` & port isolation allocator (zero collisions across concurrent windows).
//  7. `VirtualAppWindowPayload` + `NSUserActivity` drag-and-drop serialization & `Info.plist` checks.
//  8. Multi-touch viewport coordinate mapping & debounced resize threshold checks.
//

import AVFoundation
import CoreMedia
import Foundation
import Testing
import UIKit
@testable import Scrcpy_Remote

@Suite(.serialized)
struct NativeMultiWindowVirtualAppTests {

    // MARK: - 1. ADB Local Daemon Protocol

    @Test func adbSocketProtocol_encodesHexLengthPrefixCorrectly() {
        let cmd = "host:transport:192.168.1.50:5555"
        let encoded = ADBSocketProtocol.encodeCommand(cmd)
        let text = String(decoding: encoded, as: UTF8.self)
        #expect(text == "0020host:transport:192.168.1.50:5555")
    }

    @Test func adbSocketProtocol_parsesOkayAndFailStatuses() {
        #expect(ADBSocketProtocol.parseStatus(from: Data("OKAY".utf8)) == .okay)

        let failPayload = Data("FAIL0010device not found".utf8)
        #expect(ADBSocketProtocol.parseStatus(from: failPayload) == .fail("device not found"))

        #expect(ADBSocketProtocol.parseStatus(from: Data("OK".utf8)) == nil)
    }

    // MARK: - 2. scrcpy v5.2 Server Command Builder & Display ID Log Parser

    @Test func serverCommandBuilder_buildsSafeConcurrentV52Command() {
        let spec = VirtualDisplaySpec(width: 1120, height: 1488, dpi: 220)
        let config = ScrcpyV4ServerLaunchConfig(
            scid: 0x0A1B2C3D,
            displaySpec: spec,
            videoCodec: .h265,
            videoBitRate: 8_000_000,
            maxFPS: 60,
            vdDestroyContent: false,
            keepActive: true
        )

        let cmd = config.buildShellCommand()
        #expect(cmd.contains("CLASSPATH=/data/local/tmp/scrcpy-server-v52.jar"))
        #expect(cmd.contains("com.genymobile.scrcpy.Server 5.2"))
        #expect(cmd.contains("scid=0a1b2c3d"))
        #expect(cmd.contains("video=true"))
        #expect(cmd.contains("audio=false"))
        #expect(cmd.contains("control=true"))
        #expect(cmd.contains("tunnel_forward=true"))
        #expect(cmd.contains("new_display=1120x1488/220"))
        #expect(cmd.contains("flex_display=true"))
        #expect(cmd.contains("display_ime_policy=local"))
        #expect(cmd.contains("vd_destroy_content=false"))
        #expect(cmd.contains("vd_system_decorations=false"))
        #expect(!cmd.contains("vd_desktop_mode=true"))
        #expect(cmd.contains("vd_name=scrcpy_0a1b2c3d"))
        #expect(cmd.contains("power_on=false"))
        #expect(cmd.contains("cleanup=false"))
        #expect(cmd.contains("video_codec=h265"))
        #expect(cmd.contains("video_bit_rate=8000000"))
        #expect(cmd.contains("max_fps=60"))
        #expect(cmd.contains("keep_active=true"))
    }

    @Test func serverCommandBuilder_enforcesV52CompatFlagsAndDesktopModeGuard() {
        let spec = VirtualDisplaySpec(width: 960, height: 1280, dpi: 220)

        // 1. Desktop mode MUST be suppressed when vd_system_decorations is false (v5.2 assertion guard)
        let guarded = ScrcpyV4ServerLaunchConfig(
            scid: 0x0000_0042,
            displaySpec: spec,
            vdDestroyContent: true,
            vdSystemDecorations: false,
            vdDesktopMode: true,
            flexDisplay: false,
            ignoreVideoEncoderConstraints: true,
            vdName: "Win Alpha$1"
        )
        let guardedCmd = guarded.buildShellCommand()
        #expect(guardedCmd.contains("vd_destroy_content=true"))
        #expect(guardedCmd.contains("vd_system_decorations=false"))
        #expect(!guardedCmd.contains("vd_desktop_mode=true"))
        #expect(!guardedCmd.contains("flex_display=true"))
        #expect(guardedCmd.contains("ignore_video_encoder_constraints=true"))
        #expect(guardedCmd.contains("vd_name=WinAlpha1"))

        // 2. Desktop mode IS emitted when vd_system_decorations is explicitly true
        let desktop = ScrcpyV4ServerLaunchConfig(
            scid: 0x0000_0043,
            displaySpec: spec,
            vdSystemDecorations: true,
            vdDesktopMode: true,
            vdName: "scrcpy_desk-01"
        )
        let desktopCmd = desktop.buildShellCommand()
        #expect(desktopCmd.contains("vd_system_decorations=true"))
        #expect(desktopCmd.contains("vd_desktop_mode=true"))
        #expect(desktopCmd.contains("vd_name=scrcpy_desk-01"))

        // 3. Both v5.2 and legacy v4.0 server binaries are bundled cleanly
        #expect(Bundle.main.path(forResource: ScrcpyV4ServerLaunchConfig.bundledResourceName, ofType: "") != nil)
        #expect(Bundle.main.path(forResource: ScrcpyV4ServerLaunchConfig.legacyBundledResourceName, ofType: "") != nil)
    }

    @Test func serverLogParser_extractsVirtualDisplayId() {
        let logLine = "[server] INFO: New display: 1200x1600/220 (id=7)"
        #expect(ScrcpyV4ServerLaunchConfig.parseVirtualDisplayId(fromServerLogLine: logLine) == "7")
        #expect(ScrcpyV4ServerLaunchConfig.parseVirtualDisplayId(fromServerLogLine: "[server] INFO: Device: OnePlus 13T") == nil)
    }

    // MARK: - 3. scrcpy v4.0 Video Stream Framing Parser

    @Test func streamParser_decodesDeviceNameMeta() {
        var meta = Data(repeating: 0, count: 64)
        let nameBytes = Array("OnePlus 13T".utf8)
        meta.replaceSubrange(0..<nameBytes.count, with: nameBytes)
        #expect(ScrcpyV4StreamParser.parseDeviceName(from: meta) == "OnePlus 13T")
        #expect(ScrcpyV4StreamParser.parseDeviceName(from: Data(repeating: 0, count: 16)) == nil)
    }

    @Test func streamParser_decodesCodecIdentifiers() {
        #expect(ScrcpyV4StreamParser.parseCodecId(from: Data([0x68, 0x32, 0x36, 0x34])) == .h264)
        #expect(ScrcpyV4StreamParser.parseCodecId(from: Data([0x68, 0x32, 0x36, 0x35])) == .h265)
        #expect(ScrcpyV4StreamParser.parseCodecId(from: Data([0x00, 0x61, 0x76, 0x31])) == .av1)
        #expect(ScrcpyV4StreamParser.parseCodecId(from: Data([0x00, 0x00, 0x00, 0x00])) == .disabled)
        #expect(ScrcpyV4StreamParser.parseCodecId(from: Data([0x00, 0x00, 0x00, 0x01])) == .configError)
    }

    @Test func streamParser_decodesV4SessionPacketHeader() {
        // MSB=1, client_resized=1, width=1280 (0x00000500), height=960 (0x000003C0)
        let header = Data([
            0x80, 0x00, 0x00, 0x01,
            0x00, 0x00, 0x05, 0x00,
            0x00, 0x00, 0x03, 0xC0
        ])
        let parsed = ScrcpyV4StreamParser.parsePacketHeader(from: header)
        #expect(parsed == .session(width: 1280, height: 960, isClientResized: true))
    }

    @Test func streamParser_decodesV4ConfigAndKeyFrameMediaHeaders() {
        // Config packet: bit 62 set (0x40), packet size = 42 (0x2A)
        let configHeader = Data([
            0x40, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x2A
        ])
        #expect(
            ScrcpyV4StreamParser.parsePacketHeader(from: configHeader)
                == .media(ptsUs: 0, isConfig: true, isKeyFrame: false, packetSize: 42)
        )

        // Keyframe media packet: bit 61 set (0x20), PTS = 0x0000_0000_0001_86A0 (100_000 us), size = 4096 (0x1000)
        let keyFrameHeader = Data([
            0x20, 0x00, 0x00, 0x00, 0x00, 0x01, 0x86, 0xA0,
            0x00, 0x00, 0x10, 0x00
        ])
        #expect(
            ScrcpyV4StreamParser.parsePacketHeader(from: keyFrameHeader)
                == .media(ptsUs: 100_000, isConfig: false, isKeyFrame: true, packetSize: 4096)
        )
    }

    // MARK: - 4. scrcpy v4.0 Control Message Binary Serialization (exact `control_msg.c` parity)

    @Test func controlEncoder_injectKeycodeExactBytes() {
        let data = ScrcpyV4ControlMessageEncoder.injectKeycode(
            action: .down,
            keycode: AndroidKeycode.home.rawValue,
            repeatCount: 0,
            metaState: 0
        )
        #expect(data.count == 14)
        #expect([UInt8](data) == [
            0x00, // SC_CONTROL_MSG_TYPE_INJECT_KEYCODE
            0x00, // ACTION_DOWN
            0x00, 0x00, 0x00, 0x03, // KEYCODE_HOME = 3
            0x00, 0x00, 0x00, 0x00, // repeat = 0
            0x00, 0x00, 0x00, 0x00  // metastate = 0
        ])
    }

    @Test func controlEncoder_injectTouchExact32Bytes() {
        let data = ScrcpyV4ControlMessageEncoder.injectTouch(
            action: .down,
            pointerId: 7,
            x: 540,
            y: 960,
            screenWidth: 1080,
            screenHeight: 1920,
            pressure: 1.0,
            actionButton: 0,
            buttons: 0
        )
        #expect(data.count == 32)
        #expect([UInt8](data) == [
            0x02, // SC_CONTROL_MSG_TYPE_INJECT_TOUCH_EVENT
            0x00, // ACTION_DOWN
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x07, // pointerId = 7
            0x00, 0x00, 0x02, 0x1C, // x = 540
            0x00, 0x00, 0x03, 0xC0, // y = 960
            0x04, 0x38,             // width = 1080
            0x07, 0x80,             // height = 1920
            0xFF, 0xFF,             // pressure = 1.0 -> u16fp 0xFFFF
            0x00, 0x00, 0x00, 0x00, // actionButton = 0
            0x00, 0x00, 0x00, 0x00  // buttons = 0
        ])
    }

    @Test func controlEncoder_injectScrollExact21Bytes() {
        let data = ScrcpyV4ControlMessageEncoder.injectScroll(
            x: 300,
            y: 400,
            screenWidth: 1200,
            screenHeight: 1600,
            hScroll: 0.0,
            vScroll: 16.0,
            buttons: 0
        )
        #expect(data.count == 21)
        #expect([UInt8](data) == [
            0x03,                   // SC_CONTROL_MSG_TYPE_INJECT_SCROLL_EVENT
            0x00, 0x00, 0x01, 0x2C, // x = 300
            0x00, 0x00, 0x01, 0x90, // y = 400
            0x04, 0xB0,             // width = 1200
            0x06, 0x40,             // height = 1600
            0x00, 0x00,             // hscroll = 0
            0x7F, 0xFF,             // vscroll = +16 -> norm +1.0 -> i16fp 0x7FFF
            0x00, 0x00, 0x00, 0x00  // buttons = 0
        ])
    }

    @Test func controlEncoder_resizeDisplayStartAppAndRotateExactBytes() {
        // RESIZE_DISPLAY = type 21 (0x15), 5 bytes total
        let resize = ScrcpyV4ControlMessageEncoder.resizeDisplay(width: 1280, height: 800)
        #expect([UInt8](resize) == [0x15, 0x05, 0x00, 0x03, 0x20])

        // START_APP = type 16 (0x10), 1-byte tiny length prefix + UTF-8 bytes
        let startApp = ScrcpyV4ControlMessageEncoder.startApp(name: "+com.tencent.mm")
        #expect(startApp[0] == 16)
        #expect(startApp[1] == 15)
        #expect(String(decoding: startApp.dropFirst(2), as: UTF8.self) == "+com.tencent.mm")

        // ROTATE_DEVICE = type 11 (0x0B), 1 byte
        #expect([UInt8](ScrcpyV4ControlMessageEncoder.rotateDevice()) == [0x0B])

        // RESET_VIDEO = type 17 (0x11), 1 byte
        #expect([UInt8](ScrcpyV4ControlMessageEncoder.resetVideo()) == [0x11])

        // BACK_OR_SCREEN_ON = type 4 (0x04), 2 bytes
        #expect([UInt8](ScrcpyV4ControlMessageEncoder.backOrScreenOn(action: .down)) == [0x04, 0x00])
    }

    @Test func controlEncoder_truncatesUTF8SafelyWithoutSplittingMultibyteChars() {
        // Each Chinese character is 3 UTF-8 bytes; truncating to 5 bytes should cleanly yield 1 char (3 bytes)
        let truncated = ScrcpyV4ControlMessageEncoder.truncatedUTF8("你好世界", maxBytes: 5)
        #expect(truncated.count == 3)
        #expect(String(data: truncated, encoding: .utf8) == "你")
    }

    // MARK: - 5. Annex-B -> AVCC Conversion & Real CMVideoFormatDescription / CMSampleBuffer

    @Test func annexBAssembler_extractsMixed3And4ByteStartCodesAndPacksAVCC() {
        let annexB = Data([
            0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0x00, 0x1E,
            0x00, 0x00, 0x01, 0x68, 0xCE, 0x38, 0x80
        ])
        let units = NativeAnnexBVideoAssembler.extractAnnexBNALUnits(from: annexB)
        #expect(units.count == 2)
        #expect([UInt8](units[0]) == [0x67, 0x42, 0x00, 0x1E])
        #expect([UInt8](units[1]) == [0x68, 0xCE, 0x38, 0x80])

        let avcc = NativeAnnexBVideoAssembler.packLengthPrefixedNALUnits(units)
        #expect([UInt8](avcc) == [
            0x00, 0x00, 0x00, 0x04, 0x67, 0x42, 0x00, 0x1E,
            0x00, 0x00, 0x00, 0x04, 0x68, 0xCE, 0x38, 0x80
        ])
    }

    @Test func annexBAssembler_createsValidH264FormatDescriptionAndSampleBuffer() {
        let assembler = NativeAnnexBVideoAssembler(codec: .h264)

        // Valid minimal H.264 Baseline Profile SPS (16x16) + PPS
        let validSPS: [UInt8] = [
            0x67, 0x42, 0xC0, 0x0A, 0xDA, 0x0F, 0x0A, 0x68, 0x40, 0x00, 0x00, 0x03, 0x00, 0x40, 0x00, 0x00, 0x0C, 0x83, 0xC4, 0x89, 0x65, 0x80
        ]
        let validPPS: [UInt8] = [0x68, 0xCE, 0x3C, 0x80]

        var configPacket = Data([0x00, 0x00, 0x00, 0x01])
        configPacket.append(contentsOf: validSPS)
        configPacket.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
        configPacket.append(contentsOf: validPPS)

        let configResult = assembler.ingestPacket(configPacket, ptsUs: 0, isConfig: true, isKeyFrame: false)
        #expect(configResult == nil)
        #expect(assembler.formatDescription != nil)

        if let desc = assembler.formatDescription {
            #expect(CMFormatDescriptionGetMediaSubType(desc) == kCMVideoCodecType_H264)
            let dims = CMVideoFormatDescriptionGetDimensions(desc)
            #expect(dims.width > 0 && dims.height > 0)
        }

        // Feed an IDR slice packet and verify CMSampleBuffer output with DisplayImmediately = true
        let idrPacket = Data([0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x84, 0x00, 0x33])
        let sample = assembler.ingestPacket(idrPacket, ptsUs: 33_333, isConfig: false, isKeyFrame: true)
        #expect(sample != nil)

        if let sample {
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            #expect(pts.value == 33_333 && pts.timescale == 1_000_000)

            let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
            let displayImmediately = attachments?.first?[kCMSampleAttachmentKey_DisplayImmediately] as? Bool
            let notSync = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool
            #expect(displayImmediately == true)
            #expect(notSync == nil || notSync == false)
        }

        // Feed a non-IDR P-frame and verify NotSync attachment is marked true
        let pFramePacket = Data([0x00, 0x00, 0x00, 0x01, 0x41, 0x9A, 0x22, 0x11])
        let pSample = assembler.ingestPacket(pFramePacket, ptsUs: 66_666, isConfig: false, isKeyFrame: false)
        #expect(pSample != nil)
        if let pSample {
            let attachments = CMSampleBufferGetSampleAttachmentsArray(pSample, createIfNecessary: false) as? [[CFString: Any]]
            let notSync = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool
            #expect(notSync == true)
        }
    }

    // MARK: - 6. Multi-Instance SCID & Port Isolation Allocator

    @Test func resourceAllocator_isolatesConcurrentSCIDsAndPorts() {
        let allocator = NativeVirtualAppResourceAllocator(portRange: 29100...29105)

        var scids = Set<UInt32>()
        for _ in 0..<24 {
            let id = allocator.allocateSCID()
            #expect(id > 0 && id <= 0x7FFF_FFFE)
            #expect(!scids.contains(id))
            scids.insert(id)
        }
        #expect(allocator.activeSCIDCount() == 24)

        let sockName = NativeVirtualAppResourceAllocator.socketName(forSCID: 0x000012AB)
        #expect(sockName == "scrcpy_000012ab")

        for id in scids {
            allocator.releaseSCID(id)
        }
        #expect(allocator.activeSCIDCount() == 0)

        // Port pool exhaustion & clean release/reuse
        var ports: [UInt16] = []
        while let p = allocator.allocatePort() {
            ports.append(p)
        }
        #expect(ports.count == 6)
        #expect(Set(ports).count == 6)
        #expect(allocator.allocatePort() == nil)

        allocator.releasePort(ports[2])
        #expect(allocator.allocatePort() == ports[2])
    }

    // MARK: - 7. Drag-to-Create Window Payload & NSUserActivity Round-Trip

    @Test func windowPayload_roundTripsThroughNSUserActivityAndPreservesUniqueness() {
        let sessionID = UUID()
        let original = VirtualAppWindowPayload(
            sessionID: sessionID,
            host: "192.168.1.88",
            port: "5555",
            packageName: "com.tencent.mm",
            appLabel: "WeChat · 微信",
            deviceDisplayName: "OnePlus 13T",
            useTailscale: false,
            forceStopBeforeStart: true
        )

        let activity = original.toUserActivity()
        #expect(activity.activityType == VirtualAppWindowPayload.activityType)
        #expect(activity.title == "WeChat · 微信 · OnePlus 13T")
        #expect(activity.targetContentIdentifier == original.targetContentIdentifier)

        let decoded = VirtualAppWindowPayload(userActivity: activity)
        #expect(decoded == original)

        // Fresh window instance produces distinct targetContentIdentifier so iPadOS spawns a separate window
        let secondWindow = original.withFreshWindowInstance()
        #expect(secondWindow.windowInstanceID != original.windowInstanceID)
        #expect(secondWindow.targetContentIdentifier != original.targetContentIdentifier)
        #expect(secondWindow.packageName == original.packageName)

        let itemProvider = original.toItemProvider()
        #expect(itemProvider.suggestedName == "WeChat · 微信")
        #expect(itemProvider.canLoadObject(ofClass: NSUserActivity.self))
    }

    // MARK: - 8. Coordinate Mapping, Resize Calculation & Info.plist Multi-Scene Verification

    @Test func multiWindowViewport_mapsCoordinatesAndResizesIndependently() {
        // Window A: narrow portrait iPad Stage Manager window running WeChat
        let specA = VirtualDisplayResolutionCalculator.calculateSpec(
            forWindowSize: CGSize(width: 460, height: 780),
            scale: 2.0,
            dpiMode: .autoTablet,
            isPad: true
        )
        #expect(specA.width % 16 == 0 && specA.height % 16 == 0)
        #expect(specA.height > specA.width)

        // Window B: wide landscape iPad Stage Manager window running Bilibili
        let specB = VirtualDisplayResolutionCalculator.calculateSpec(
            forWindowSize: CGSize(width: 900, height: 560),
            scale: 2.0,
            dpiMode: .autoTablet,
            isPad: true
        )
        #expect(specB.width % 16 == 0 && specB.height % 16 == 0)
        #expect(specB.width > specB.height)

        // Center touch in Window B maps accurately to center of remote frame
        let mapped = IPadWindowViewportCalculator.mapWindowPointToRemoteFrame(
            point: CGPoint(x: 450, y: 280),
            windowBounds: CGRect(x: 0, y: 0, width: 900, height: 560),
            remoteFrameSize: CGSize(width: specB.width, height: specB.height)
        )
        #expect(mapped != nil)
        if let mapped {
            #expect(abs(mapped.x - CGFloat(specB.width) / 2.0) <= 2.0)
            #expect(abs(mapped.y - CGFloat(specB.height) / 2.0) <= 2.0)
        }
    }

    @Test func infoPlist_declaresMultipleScenesAndVirtualAppUserActivityType() {
        let manifest = Bundle.main.object(forInfoDictionaryKey: "UIApplicationSceneManifest") as? [String: Any]
        let supportsMultiple = manifest?["UIApplicationSupportsMultipleScenes"] as? Bool
        #expect(supportsMultiple == true)

        let activityTypes = Bundle.main.object(forInfoDictionaryKey: "NSUserActivityTypes") as? [String] ?? []
        #expect(activityTypes.contains(VirtualAppWindowPayload.activityType))
    }

    // MARK: - 9. Multi-User / Cloned Apps, Real APK Icon Parser & Customizable Floating Controls

    @Test func multiUserParser_detectsClonedAppsAndDistinctIDs() {
        let pmUsers = """
        Users:
            UserInfo{0:机主:c13} running
            UserInfo{999:MultiApp:4000010} running
            UserInfo{10:Work profile:1030} running
        """
        let users = RemoteAppListParser.parseUsers(pmListUsersOutput: pmUsers)
        #expect(users.count == 3)
        #expect(users[0].userId == 0 && users[0].isPrimaryUser)
        #expect(users[1].userId == 10 && !users[1].isPrimaryUser)
        #expect(users[2].userId == 999 && !users[2].isPrimaryUser)

        let scrcpyLabelsOut = """
         * 微信                            com.tencent.mm
         * 哔哩哔哩                        tv.danmaku.bili
         - 设置                            com.android.settings
        """
        let labels = RemoteAppListParser.parseScrcpyListAppsLabels(scrcpyLabelsOut)
        #expect(labels["com.tencent.mm"] == "微信")
        #expect(labels["tv.danmaku.bili"] == "哔哩哔哩")
        #expect(labels["com.android.settings"] == "设置")

        let primaryApps = RemoteAppListParser.parse(
            launcherActivitiesOutput: "  com.tencent.mm/.ui.LauncherUI\n",
            thirdPartyPackagesOutput: "package:com.tencent.mm\n",
            userId: 0,
            userLabel: nil,
            localizedLabels: labels
        )
        let clonedApps = RemoteAppListParser.parse(
            launcherActivitiesOutput: "  com.tencent.mm/.ui.LauncherUI\n",
            thirdPartyPackagesOutput: "package:com.tencent.mm\n",
            userId: 999,
            userLabel: users[2].localizedBadgeName,
            localizedLabels: labels
        )

        #expect(primaryApps.count == 1 && clonedApps.count == 1)
        #expect(primaryApps[0].id == "com.tencent.mm")
        #expect(clonedApps[0].id == "com.tencent.mm#u999")
        #expect(clonedApps[0].isClonedProfile)
        #expect(clonedApps[0].displayName == "微信")
        #expect(clonedApps[0].launcherActivity == ".ui.LauncherUI")

        // Verify ColorOS clone_app_list & custom cloned-app alias parsing (e.g. "微信 大号")
        let cloneList = RemoteAppListParser.parseCloneAppListSetting("com.tencent.mm;com.tencent.mobileqq")
        #expect(cloneList == Set(["com.tencent.mm", "com.tencent.mobileqq"]))

        let customAliases = RemoteAppListParser.parseClonedAppCustomNames(from: """
        oplus_multiapp_rename_map={"com.tencent.mm":"微信 大号","com.xingin.xhs":"小红书 小号"}
        """)
        #expect(customAliases["com.tencent.mm"] == "微信 大号")
        #expect(customAliases["com.xingin.xhs"] == "小红书 小号")

        let renamedClone = RemoteAppListParser.parse(
            launcherActivitiesOutput: "",
            thirdPartyPackagesOutput: "",
            userId: 999,
            userLabel: "分身",
            localizedLabels: labels,
            extraKnownPackages: cloneList,
            clonedCustomNames: customAliases
        )
        let wechatClone = renamedClone.first { $0.packageName == "com.tencent.mm" }
        #expect(wechatClone?.displayName == "微信 大号")
        #expect(wechatClone?.userId == 999)

        // Verify search matches both custom clone name ("大号") and generic clone keyword ("分身")
        let searchDaHao = RemoteAppListParser.filter(apps: renamedClone, query: "大号", includeSystemApps: false, recentPackageNames: [])
        #expect(searchDaHao.count == 1 && searchDaHao[0].packageName == "com.tencent.mm")

        // Filter toggle can hide or show cloned user apps cleanly
        let combined = primaryApps + clonedApps
        let withClones = RemoteAppListParser.filter(apps: combined, query: "", includeSystemApps: false, recentPackageNames: [], includeClonedUsers: true)
        let withoutClones = RemoteAppListParser.filter(apps: combined, query: "", includeSystemApps: false, recentPackageNames: [], includeClonedUsers: false)
        #expect(withClones.count == 2)
        #expect(withoutClones.count == 1 && withoutClones[0].userId == 0)
    }

    @Test func clonedAppPayloadAndAMLaunchCommand_targetsExactUserAndVirtualDisplay() {
        let payload = VirtualAppWindowPayload(
            sessionID: UUID(),
            host: "192.168.1.50",
            port: "5555",
            packageName: "com.tencent.mm",
            appLabel: "微信",
            deviceDisplayName: "OnePlus 13T",
            useTailscale: false,
            forceStopBeforeStart: true,
            userId: 999,
            userLabel: "分身",
            launcherActivity: ".ui.LauncherUI"
        )

        #expect(payload.isClonedProfile)
        #expect(payload.windowTitle == "微信 (分身) · OnePlus 13T")

        let decoded = VirtualAppWindowPayload(userActivity: payload.toUserActivity())
        #expect(decoded == payload)

        let amCmd = NativeVirtualAppSession.buildClonedAppLaunchShellCommand(
            packageName: "com.tencent.mm",
            userId: 999,
            launcherActivity: ".ui.LauncherUI",
            displayId: "14",
            forceStop: true
        )
        #expect(amCmd.contains("am force-stop --user 999 com.tencent.mm"))
        #expect(amCmd.contains("am start --user 999 --display 14"))
        #expect(amCmd.contains("com.tencent.mm/.ui.LauncherUI"))
    }

    @Test func apkZipParserAndIconSelector_ranksHighestDensityLauncherIconAndExtractsStoredEntry() {
        // Test heuristic scoring prioritizes mipmap-xxxhdpi ic_launcher over hdpi / background / notif
        let entries: [APKZIPEntry] = [
            APKZIPEntry(name: "res/drawable-xxxhdpi/ic_notification.png", compressionMethod: 0, compressedSize: 4000, uncompressedSize: 4000, localHeaderOffset: 0),
            APKZIPEntry(name: "res/mipmap-xxxhdpi-v4/ic_launcher_background.png", compressionMethod: 0, compressedSize: 5000, uncompressedSize: 5000, localHeaderOffset: 100),
            APKZIPEntry(name: "res/mipmap-hdpi-v4/ic_launcher.png", compressionMethod: 0, compressedSize: 3200, uncompressedSize: 3200, localHeaderOffset: 200),
            APKZIPEntry(name: "res/mipmap-xxxhdpi-v4/ic_launcher_round.png", compressionMethod: 0, compressedSize: 9600, uncompressedSize: 9600, localHeaderOffset: 300),
            APKZIPEntry(name: "res/mipmap-xxhdpi-v4/ic_launcher.png", compressionMethod: 0, compressedSize: 7100, uncompressedSize: 7100, localHeaderOffset: 400),
        ]

        let ranked = APKIconSelector.selectBestHeuristicIconEntries(from: entries, limit: 3)
        #expect(ranked.count == 3)
        #expect(ranked[0].name == "res/mipmap-xxxhdpi-v4/ic_launcher_round.png")
        #expect(ranked[1].name == "res/mipmap-xxhdpi-v4/ic_launcher.png")
        #expect(ranked[2].name == "res/mipmap-hdpi-v4/ic_launcher.png")

        // Build a minimal real in-memory ZIP with 1 stored entry and verify EOCD + CD + payload extraction
        let fileName = Data("res/mipmap-xxxhdpi/ic_launcher.png".utf8)
        let payloadBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02, 0x03, 0x04])

        var localHeader = Data()
        localHeader.append(contentsOf: [0x50, 0x4B, 0x03, 0x04]) // signature
        localHeader.append(contentsOf: [0x14, 0x00, 0x00, 0x00, 0x00, 0x00]) // ver, flags, method=0
        localHeader.append(contentsOf: [0x00, 0x00, 0x00, 0x00]) // time/date
        localHeader.append(contentsOf: [0x00, 0x00, 0x00, 0x00]) // crc
        localHeader.append(contentsOf: [UInt8(payloadBytes.count), 0, 0, 0]) // compSize
        localHeader.append(contentsOf: [UInt8(payloadBytes.count), 0, 0, 0]) // uncompSize
        localHeader.append(contentsOf: [UInt8(fileName.count), 0]) // nameLen
        localHeader.append(contentsOf: [0, 0]) // extraLen
        localHeader.append(fileName)
        localHeader.append(payloadBytes)

        let cdOffset = UInt32(localHeader.count)
        var cd = Data()
        cd.append(contentsOf: [0x50, 0x4B, 0x01, 0x02]) // CD signature
        cd.append(contentsOf: [0x14, 0x00, 0x14, 0x00, 0x00, 0x00, 0x00, 0x00]) // ver, flags, method=0
        cd.append(contentsOf: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]) // time/date/crc
        cd.append(contentsOf: [UInt8(payloadBytes.count), 0, 0, 0]) // compSize
        cd.append(contentsOf: [UInt8(payloadBytes.count), 0, 0, 0]) // uncompSize
        cd.append(contentsOf: [UInt8(fileName.count), 0, 0, 0, 0, 0]) // name/extra/comment len
        cd.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 0]) // disk/attrs
        cd.append(contentsOf: [0, 0, 0, 0]) // localHeaderOffset = 0
        cd.append(fileName)

        var eocd = Data()
        eocd.append(contentsOf: [0x50, 0x4B, 0x05, 0x06])
        eocd.append(contentsOf: [0, 0, 0, 0, 1, 0, 1, 0]) // 1 entry
        eocd.append(contentsOf: [UInt8(cd.count), 0, 0, 0])
        eocd.append(contentsOf: [UInt8(cdOffset & 0xFF), UInt8((cdOffset >> 8) & 0xFF), 0, 0])
        eocd.append(contentsOf: [0, 0])

        var fullZip = Data()
        fullZip.append(localHeader)
        fullZip.append(cd)
        fullZip.append(eocd)

        let parsedEOCD = APKZIPParser.parseEOCD(from: fullZip)
        #expect(parsedEOCD?.entryCount == 1)
        #expect(parsedEOCD?.centralDirectoryOffset == cdOffset)

        let parsedCD = APKZIPParser.parseCentralDirectory(from: cd)
        #expect(parsedCD.count == 1)
        #expect(parsedCD[0].name == "res/mipmap-xxxhdpi/ic_launcher.png")

        let extracted = APKZIPParser.extractEntryPayload(fromLocalHeaderSlice: localHeader, entry: parsedCD[0])
        #expect(extracted == payloadBytes)

        // Verify `pm list packages -f` APK path parser
        let pathsOut = "package:/data/app/~~abc==/com.tencent.mm-123==/base.apk=com.tencent.mm\n"
        let pathMap = RemoteAppListParser.parsePackageAPKPaths(pathsOut)
        #expect(pathMap["com.tencent.mm"] == "/data/app/~~abc==/com.tencent.mm-123==/base.apk")
    }

    @Test func multiWindowPreferencesStore_persistsLauncherArrangementVerticalFloatingAndLevelSplit() {
        let suiteName = "com.scrcpy.remote.tests.mwprefs.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = MultiWindowPreferencesStore(userDefaults: defaults)
        store.launcherLayoutStyle = .list
        store.launcherGridDensity = .large
        store.launcherSortOrder = .nameAscending
        store.showClonedUsers = true
        store.floatingExpandDirection = .vertical

        // Customize Level-1 controls and verify Level-2 is exact complement without duplicates
        store.setPrimary(.screenshot, enabled: true)
        store.setPrimary(.rotate, enabled: false)

        let primarySet = Set(store.primaryFloatingControls)
        let secondarySet = Set(store.secondaryFloatingControls)
        #expect(primarySet.contains(.screenshot))
        #expect(!primarySet.contains(.rotate))
        #expect(secondarySet.contains(.rotate))
        #expect(primarySet.isDisjoint(with: secondarySet))
        #expect(primarySet.union(secondarySet) == Set(FloatingControlItem.allCases))

        // Reload from same UserDefaults and confirm persistence
        let reloaded = MultiWindowPreferencesStore(userDefaults: defaults)
        #expect(reloaded.launcherLayoutStyle == .list)
        #expect(reloaded.launcherGridDensity == .large)
        #expect(reloaded.launcherSortOrder == .nameAscending)
        #expect(reloaded.floatingExpandDirection == .vertical)
        #expect(reloaded.primaryFloatingControls == store.primaryFloatingControls)

        // Reset restores defaults cleanly
        reloaded.resetFloatingControlsToDefault()
        #expect(reloaded.floatingExpandDirection == .horizontal)
        #expect(reloaded.primaryFloatingControls == FloatingControlItem.defaultPrimaryItems)

        // Verify icon source mode and custom app alias persistence
        reloaded.iconSourceMode = .customIconPack
        reloaded.selectedIconPackPackage = "com.pure.iconpack"
        reloaded.setCustomAlias("微信 大号", forAppID: "com.tencent.mm#u999")
        let reloaded2 = MultiWindowPreferencesStore(userDefaults: defaults)
        #expect(reloaded2.iconSourceMode == .customIconPack)
        #expect(reloaded2.selectedIconPackPackage == "com.pure.iconpack")
        #expect(reloaded2.customAlias(forAppID: "com.tencent.mm#u999") == "微信 大号")
    }

    @Test func iconPackParserAndJavaMapCloneAliasesAndHardwarePixelBufferWrapper() {
        // 1. Third-party Android icon pack `appfilter.xml` parsing & drawable matching
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <resources>
            <item component="ComponentInfo{com.tencent.mm/com.tencent.mm.ui.LauncherUI}" drawable="wechat_themed" />
            <item drawable="bilibili_themed" component="ComponentInfo{tv.danmaku.bili/tv.danmaku.bili.MainActivityV2}" />
            <item package="com.xingin.xhs" drawable="xiaohongshu_themed" />
        </resources>
        """
        let (pkgMap, compMap) = IconPackAppFilterParser.parsePlainAppFilterXML(xml)
        #expect(pkgMap["com.tencent.mm"] == "wechat_themed")
        #expect(pkgMap["tv.danmaku.bili"] == "bilibili_themed")
        #expect(pkgMap["com.xingin.xhs"] == "xiaohongshu_themed")

        let packEntries = [
            APKZIPEntry(name: "res/drawable-hdpi-v4/wechat_themed.png", compressionMethod: 0, compressedSize: 2000, uncompressedSize: 2000, localHeaderOffset: 0),
            APKZIPEntry(name: "res/drawable-nodpi-v4/wechat_themed.png", compressionMethod: 0, compressedSize: 9000, uncompressedSize: 9000, localHeaderOffset: 100),
            APKZIPEntry(name: "res/drawable-nodpi-v4/xiaohongshu_themed.webp", compressionMethod: 0, compressedSize: 8000, uncompressedSize: 8000, localHeaderOffset: 200),
        ]
        let drawableIdx = IconPackAppFilterParser.buildDrawableEntryIndex(from: packEntries)
        let packIndex = ParsedIconPackIndex(
            packageName: "com.demo.iconpack",
            apkPath: "/data/app/demo/base.apk",
            packageToDrawable: pkgMap,
            componentToDrawable: compMap,
            drawableNameToEntry: drawableIdx
        )
        let matched = packIndex.iconEntry(forPackage: "com.tencent.mm", activity: ".ui.LauncherUI")
        #expect(matched?.name == "res/drawable-nodpi-v4/wechat_themed.png")
        #expect(packIndex.iconEntry(forPackage: "com.xingin.xhs", activity: nil)?.name == "res/drawable-nodpi-v4/xiaohongshu_themed.webp")

        // 2. Java HashMap.toString() custom clone name parsing from ColorOS dumpsys
        let javaMapDump = "mMultiAppAliasMap={com.tencent.mm=微信 大号, com.tencent.mobileqq=QQ 工作}"
        let parsedMap = RemoteAppListParser.parseClonedAppCustomNames(from: javaMapDump)
        #expect(parsedMap["com.tencent.mm"] == "微信 大号")
        #expect(parsedMap["com.tencent.mobileqq"] == "QQ 工作")

        // 3. Low-latency server command includes i-frame-interval=2 and max-bframes=0
        let launchCmd = ScrcpyV4ServerLaunchConfig(
            scid: 0x1234,
            displaySpec: VirtualDisplaySpec(width: 960, height: 1280, dpi: 220)
        ).buildShellCommand()
        #expect(launchCmd.contains("video_codec_options=i-frame-interval=2,max-bframes=0"))
        #expect(launchCmd.contains("video_bit_rate=4000000"))

        // 4. Uncompressed VideoRange CVPixelBuffer sample wrapper attaches DisplayImmediately + invalid PTS
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            64,
            64,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            nil,
            &pixelBuffer
        )
        #expect(status == kCVReturnSuccess)
        if let pixelBuffer {
            let sample = NativeHardwareVideoDecoder.wrapPixelBufferForImmediateDisplay(pixelBuffer)
            #expect(sample != nil)
            if let sample {
                #expect(CMSampleBufferGetPresentationTimeStamp(sample) == .invalid)
                let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
                #expect((attachments?.first?[kCMSampleAttachmentKey_DisplayImmediately] as? Bool) == true)
            }
        }
    }

    @Test func androidAppHelperDEXProtocol_parsesMultiUserCustomAliasesPacksAndIcons() {
        let wechatB64 = Data("微信".utf8).base64EncodedString()
        let cloneAliasB64 = Data("微信 大号".utf8).base64EncodedString()
        let packLabelB64 = Data("Pure 轻雨图标包".utf8).base64EncodedString()
        let fakePng = Data(repeating: 0x89, count: 64)
        let fakePngB64 = fakePng.base64EncodedString()

        let listOut = """
        HELPER_OK\t1
        USER\t0\tOwner
        USER\t999\tMultiApp
        PACK\tcom.pure.iconpack\t\(packLabelB64)\t1
        APP\t0\tcom.tencent.mm\t0\tcom.tencent.mm/.ui.LauncherUI\t\(wechatB64)\t
        APP\t999\tcom.tencent.mm\t0\tcom.tencent.mm/.ui.LauncherUI\t\(wechatB64)\t\(cloneAliasB64)
        HELPER_END
        """

        let parsed = AndroidAppHelperProtocolParser.parseListOutput(listOut)
        #expect(parsed != nil)
        if let parsed {
            #expect(parsed.users.count == 2)
            #expect(parsed.users[1].userId == 999)
            #expect(parsed.iconPacks.count == 1)
            #expect(parsed.activeIconPack?.packageName == "com.pure.iconpack")
            #expect(parsed.activeIconPack?.displayName == "Pure 轻雨图标包")
            #expect(parsed.apps.count == 2)

            let primaryWeChat = parsed.apps.first { $0.userId == 0 && $0.packageName == "com.tencent.mm" }
            let clonedWeChat = parsed.apps.first { $0.userId == 999 && $0.packageName == "com.tencent.mm" }
            #expect(primaryWeChat?.displayName == "微信")
            #expect(clonedWeChat?.displayName == "微信 大号")
            #expect(clonedWeChat?.isClonedProfile == true)
        }

        let begin = AndroidAppHelperProtocolParser.parseIconsBeginLine("HELPER_ICONS_BEGIN\tcom.pure.iconpack\t\(packLabelB64)")
        #expect(begin?.packPackage == "com.pure.iconpack")
        #expect(begin?.packLabel == "Pure 轻雨图标包")

        let iconEvent = AndroidAppHelperProtocolParser.parseIconLine("ICON\t999\tcom.tencent.mm\t\(fakePngB64)")
        #expect(iconEvent?.userId == 999)
        #expect(iconEvent?.packageName == "com.tencent.mm")
        #expect(iconEvent?.pngData == fakePng)

        // Verify the compiled companion DEX & signed Companion APK are both bundled inside the host app
        let bundledJar = Bundle.main.path(forResource: "scrcpy-app-helper", ofType: "")
            ?? Bundle.main.path(forResource: "scrcpy-app-helper", ofType: "jar")
        #expect(bundledJar != nil)

        let bundledAPK = Bundle.main.path(forResource: AndroidCompanionProtocol.bundledResourceName, ofType: "")
            ?? Bundle.main.path(forResource: AndroidCompanionProtocol.bundledResourceName, ofType: "apk")
        #expect(bundledAPK != nil)

        // Companion socket protocol framing tests
        #expect(AndroidCompanionProtocol.expectedVersionCode == 3)
        #expect(AndroidCompanionProtocol.buildListRequest(extraClones: ["com.tencent.mm", "bad pkg"]) == "LIST extra_clones=com.tencent.mm\n")
        #expect(AndroidCompanionProtocol.buildIconsRequest(mode: "auto", iconSize: 112, includeSystemApps: false, extraClones: ["com.tencent.mm"]) == "ICONS mode=auto size=112 system=0 extra_clones=com.tencent.mm\n")
        let pong = AndroidCompanionProtocol.parsePongLine("PONG\t3\tOnePlus\t36\n")
        #expect(pong == AndroidCompanionProtocol.PongInfo(protocolVersion: 3, brand: "OnePlus", sdkInt: 36))

        // Concise clone badges (user 999 / user 998 / Profile N) & deduplicated fullDisplayName
        let p999 = AndroidUserProfile(userId: 999, name: "MultiApp")
        let p998 = AndroidUserProfile(userId: 998, name: "Profile 998")
        let p10 = AndroidUserProfile(userId: 10, name: "Profile 10")
        #expect(!p999.localizedBadgeName.contains("Profile"))
        #expect(!p998.localizedBadgeName.contains("Profile"))
        #expect(p10.localizedBadgeName == "U10")

        let appWithBadgeAlready = RemoteAndroidApp(
            packageName: "com.tencent.mm",
            displayName: "微信 (\(p999.localizedBadgeName))",
            isSystemApp: false,
            userId: 999,
            userLabel: p999.localizedBadgeName
        )
        #expect(appWithBadgeAlready.fullDisplayName == "微信 (\(p999.localizedBadgeName))")

        // Preview icon cache injection & lookup
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32))
        let testImg = renderer.image { ctx in
            UIColor.systemGreen.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        }
        let testPkg = "com.unit.test.previewicon.\(UUID().uuidString.prefix(8))"
        AndroidAppIconCache.shared.injectPreviewIcon(testImg, forPackage: testPkg, userId: 0)
        #expect(AndroidAppIconCache.shared.cachedIcon(forPackage: testPkg, userId: 0) != nil)
        #expect(AndroidAppIconCache.shared.cachedIcon(forPackage: testPkg, userId: 999) != nil)
    }

    @Test func virtualDisplayDPI_audioProtocol_andCompanionHubV3Parser() {
        // 1. Per-app DPI memory & global default priority
        let suiteName = "com.scrcpy.test.dpi.\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suiteName)!
        defer { ud.removePersistentDomain(forName: suiteName) }
        let store = MultiWindowPreferencesStore(userDefaults: ud)

        #expect(store.resolvedPreferredDPI(forPackage: "com.tencent.mm", userId: 0) == nil)
        store.setGlobalDefaultDPI(240)
        #expect(store.resolvedPreferredDPI(forPackage: "com.tencent.mm", userId: 0) == 240)
        store.setCustomDPI(180, forPackage: "com.tencent.mm", userId: 999)
        #expect(store.resolvedPreferredDPI(forPackage: "com.tencent.mm", userId: 999) == 180)
        #expect(store.resolvedPreferredDPI(forPackage: "com.tencent.mm", userId: 0) == 240)
        store.setCustomDPI(nil, forPackage: "com.tencent.mm", userId: 999)
        #expect(store.resolvedPreferredDPI(forPackage: "com.tencent.mm", userId: 999) == 240)

        // 2. Shell wm density -d & am force-stop builders
        let densityCmd = VirtualDisplayShellControlBuilder.buildSetDensityCommand(dpi: 280, displayId: "12")
        #expect(densityCmd.contains("wm density 280 -d 12"))
        #expect(VirtualDisplayShellControlBuilder.didDensityCommandSucceed(output: "Physical density: 220\nOverride density: 280\n", expectedDPI: 280) == true)
        #expect(VirtualDisplayShellControlBuilder.didDensityCommandSucceed(output: "SecurityException: Permission denial", expectedDPI: 280) == false)

        let forceStop0 = VirtualDisplayShellControlBuilder.buildForceStopCommand(packageName: "com.tencent.mm", userId: 0)
        #expect(forceStop0.contains("am force-stop com.tencent.mm"))
        let forceStop999 = VirtualDisplayShellControlBuilder.buildForceStopCommand(packageName: "com.tencent.mm", userId: 999)
        #expect(forceStop999.contains("am force-stop --user 999 com.tencent.mm"))

        // 3. On-demand raw PCM audio protocol & LE16 -> Float32 conversion (v5.2 uses send_stream_meta)
        let audioCmd = ScrcpyRawAudioProtocol.buildAudioServerCommand(scid: 0x0012_3456)
        #expect(audioCmd.contains("CLASSPATH=/data/local/tmp/scrcpy-server-v52.jar"))
        #expect(audioCmd.contains("com.genymobile.scrcpy.Server 5.2"))
        #expect(audioCmd.contains("video=false"))
        #expect(audioCmd.contains("audio=true"))
        #expect(audioCmd.contains("audio_codec=raw"))
        #expect(audioCmd.contains("control=false"))
        #expect(audioCmd.contains("send_stream_meta=true"))
        #expect(!audioCmd.contains("send_codec_meta"))

        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)!
        // 1 stereo frame: Left = +16384 (~0.5), Right = -16384 (~-0.5) in little-endian Int16
        let pcmBytes = Data([0x00, 0x40, 0x00, 0xC0])
        let buf = ScrcpyRawAudioProtocol.makeFloat32PCMBuffer(fromLE16Interleaved: pcmBytes, format: fmt)
        #expect(buf != nil)
        if let buf, let ch = buf.floatChannelData {
            #expect(buf.frameLength == 1)
            #expect(abs(ch[0][0] - 0.5) < 0.001)
            #expect(abs(ch[1][0] + 0.5) < 0.001)
        }

        // 4. Companion v3 JSON-Lines event parsing (telemetry, notifications, media, permissions) & CMD framing
        let telJSON = """
        {"type":"telemetry","battery":{"percentage":82,"charging":true,"plugged":2,"temperature":32.5,"voltage":4.2,"current_ma":900,"battery_saver":false},"states":{"wifi":true,"wifi_name":"Home5G","bluetooth":true,"airplane":false,"mute":false,"rotation_lock":false,"screen_on":true},"volumes":[{"stream":"music","current":9,"max":15}]}
        """
        if case let .telemetry(snap)? = CompanionHubProtocolParser.parseEventLine(telJSON) {
            #expect(snap.battery.percentage == 82)
            #expect(snap.battery.charging == true)
            #expect(snap.states.wifiName == "Home5G")
            #expect(snap.volumes.first?.stream == "music")
            #expect(snap.volumes.first?.current == 9)
        } else {
            Issue.record("Failed to parse telemetry JSON")
        }

        let notifJSON = """
        {"type":"notifications","enabled":true,"items":[{"key":"0|com.tencent.mm|1|null|100","package":"com.tencent.mm","app_name":"微信","title":"Alice","text":"晚上吃啥","post_time":1700000000000,"ongoing":false,"clearable":true}]}
        """
        if case let .notifications(enabled, items)? = CompanionHubProtocolParser.parseEventLine(notifJSON) {
            #expect(enabled == true)
            #expect(items.count == 1)
            #expect(items[0].packageName == "com.tencent.mm")
            #expect(items[0].title == "Alice")
        } else {
            Issue.record("Failed to parse notifications JSON")
        }

        let mediaJSON = """
        {"type":"media","active":true,"package":"com.netease.cloudmusic","app_name":"网易云音乐","title":"晴天","artist":"周杰伦","album":"叶惠美","playing":true,"position_ms":45000,"duration_ms":269000,"artwork_b64":""}
        """
        if case let .media(media)? = CompanionHubProtocolParser.parseEventLine(mediaJSON) {
            #expect(media.active == true)
            #expect(media.title == "晴天")
            #expect(media.isPlaying == true)
        } else {
            Issue.record("Failed to parse media JSON")
        }

        let permsJSON = """
        {"type":"permissions","notification_listener":true,"post_notifications":true,"companion_version":3}
        """
        if case let .permissions(perms)? = CompanionHubProtocolParser.parseEventLine(permsJSON) {
            #expect(perms.notificationListenerEnabled == true)
            #expect(perms.companionVersion == 3)
        } else {
            Issue.record("Failed to parse permissions JSON")
        }

        #expect(CompanionHubProtocolParser.buildAllowNotificationListenerShellCommand().contains("cmd notification allow_listener"))
        let cmdLine = CompanionHubProtocolParser.buildCommandLine(action: "set_volume", extras: ["stream": "music", "value": 10])
        #expect(cmdLine.hasPrefix("CMD {") && cmdLine.contains("set_volume") && cmdLine.hasSuffix("\n"))
    }

    @Test func adbClient_localDaemonLivenessAndRecoveryKeepsADBDevicesWorking() {
        let adb = ADBClient.shared()
        #expect(adb.ensureADBLaunched() == true)
        #expect(adb.listenPort >= 25037)
        #expect(adb.isLocalADBDaemonAlive() == true)
        #expect(adb.recoverLocalADBDaemonIfNeeded() == true)

        var rc: Int32 = -1
        let out = adb.executeADBCommand(["devices"], returnCode: &rc)
        #expect(rc == 0)
        #expect(out.contains("List of devices attached"))
    }

    // MARK: Stability & Teardown Regression Tests

    @Test func sessionManager_asyncSnapshotPersistenceIsConsistentAndNonBlocking() {
        let manager = SessionManager.shared
        let testSession = ScrcpySessionModel(
            host: "adb://192.0.2.99",
            port: "5555",
            sessionName: "StabilityTestDevice"
        )
        let beforeIds = Set(manager.loadSessions().map(\.id))
        let start = CFAbsoluteTimeGetCurrent()
        manager.saveSession(testSession)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        #expect(elapsedMs < 200.0)
        #expect(manager.getSession(id: testSession.id)?.sessionName == "StabilityTestDevice")
        manager.recordConnectionTimestamp(for: testSession.id, date: Date(timeIntervalSince1970: 1_700_000_000))
        #expect(manager.getSession(id: testSession.id)?.lastConnectedAt == Date(timeIntervalSince1970: 1_700_000_000))
        manager.deleteSession(id: testSession.id)
        #expect(manager.getSession(id: testSession.id) == nil)
        #expect(Set(manager.loadSessions().map(\.id)) == beforeIds)
        #expect(manager.flushPersistenceForTesting(timeout: 5.0))
    }

    @Test func companionBridge_failureCircuitBreakerUsesEscalatingCooldowns() {
        #expect(AndroidCompanionBridge.cooldownSeconds(forFailureCount: 0) == 0)
        #expect(AndroidCompanionBridge.cooldownSeconds(forFailureCount: 1) == 15)
        #expect(AndroidCompanionBridge.cooldownSeconds(forFailureCount: 2) == 45)
        #expect(AndroidCompanionBridge.cooldownSeconds(forFailureCount: 3) == 120)
        #expect(AndroidCompanionBridge.cooldownSeconds(forFailureCount: 8) == 300)
    }

    @Test @MainActor func windowTracker_handlesSceneDisconnectAndForceClose() {
        let tracker = NativeVirtualAppWindowTracker.shared
        let existingIDs = Set(tracker.windowRecords.keys)

        let payloadA = VirtualAppWindowPayload(
            sessionID: UUID(),
            host: "192.0.2.10",
            port: "5555",
            packageName: "com.example.a",
            appLabel: "App A",
            deviceDisplayName: "Phone"
        )
        let payloadB = VirtualAppWindowPayload(
            sessionID: UUID(),
            host: "192.0.2.10",
            port: "5555",
            packageName: "com.example.b",
            appLabel: "App B",
            deviceDisplayName: "Phone"
        )
        let sessionA = NativeVirtualAppSession(payload: payloadA)
        let sessionB = NativeVirtualAppSession(payload: payloadB)

        tracker.registerSession(sessionA, scid: 0x00112233, serial: "192.0.2.10:5555", sceneSessionID: "scene-A")
        tracker.registerSession(sessionB, scid: 0x00445566, serial: "192.0.2.10:5555", sceneSessionID: "scene-B")
        tracker.updateWindow(windowInstanceID: sessionA.id, virtualDisplayId: "7", state: .streaming, isAudioActive: true, isBackgrounded: true)

        #expect(tracker.windowRecords[sessionA.id]?.scidHex == "00112233")
        #expect(tracker.windowRecords[sessionA.id]?.virtualDisplayId == "7")
        #expect(tracker.windowRecords[sessionA.id]?.isAudioActive == true)
        #expect(tracker.windowRecords[sessionA.id]?.isBackgrounded == true)

        // Disconnecting scene-A only closes sessionA, leaving sessionB intact
        tracker.handleSceneDisconnected(persistentID: "scene-A")
        #expect(tracker.windowRecords[sessionA.id] == nil)
        #expect(tracker.windowRecords[sessionB.id] != nil)

        tracker.forceClose(windowInstanceID: sessionB.id, destroySceneSession: false)
        #expect(tracker.windowRecords[sessionB.id] == nil)
        #expect(Set(tracker.windowRecords.keys) == existingIDs)
    }

    @Test func adbPosixSocket_enforcesBoundedTimeoutOnClosedPort() {
        let start = CFAbsoluteTimeGetCurrent()
        var threw = false
        do {
            let sock = try ADBPOSIXSocket.connectLocalADB(port: 1, timeoutSeconds: 0.6)
            sock.close()
        } catch {
            threw = true
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        #expect(threw)
        #expect(elapsed < 2.0)
    }

    // MARK: - OpenDeX Hand-Back, Compat Preferences & Decoder Self-Healing Tests

    @Test func openDexHelpers_parseDensityTaskIDAndBuildSafeHandBackCommands() {
        // 1. Physical density parser honors plausible phone override (320...700) and ignores leaked VD DPI
        #expect(VirtualDisplayShellControlBuilder.parsePhysicalDensity(fromWmDensityOutput: "Physical density: 520\nOverride density: 480\n") == 480)
        #expect(VirtualDisplayShellControlBuilder.parsePhysicalDensity(fromWmDensityOutput: "Physical density: 520\nOverride density: 180\n") == 520)
        #expect(VirtualDisplayShellControlBuilder.parsePhysicalDensity(fromWmDensityOutput: "Physical density: 440\n") == 440)
        #expect(VirtualDisplayShellControlBuilder.parsePhysicalDensity(fromWmDensityOutput: "no density here") == nil)

        // 2. Strict display-scoped task ID extraction (must NOT leak across displays)
        let sampleDump = """
        Display #0 (activities from top to bottom):
          * Task{a1b2c3 #100 type=standard A=10123:com.tencent.mm}
            ActivityRecord{1111 u0 com.tencent.mm/.ui.LauncherUI t100}
        Display: mDisplayId=7
          * Task{d4e5f6 #208 type=standard A=10123:com.tencent.mobileqq}
            ActivityRecord{2222 u0 com.tencent.mobileqq/.activity.SplashActivity t208}
        """
        #expect(VirtualDisplayShellControlBuilder.parseTaskID(forPackage: "com.tencent.mm", displayId: "0", fromActivitiesDump: sampleDump) == "100")
        #expect(VirtualDisplayShellControlBuilder.parseTaskID(forPackage: "com.tencent.mm", displayId: "7", fromActivitiesDump: sampleDump) == nil)
        #expect(VirtualDisplayShellControlBuilder.parseTaskID(forPackage: "com.tencent.mobileqq", displayId: "7", fromActivitiesDump: sampleDump) == "208")
        #expect(VirtualDisplayShellControlBuilder.parseTaskID(forPackage: "com.tencent.mobileqq", displayId: "0", fromActivitiesDump: sampleDump) == nil)

        // Task header fallback when ActivityRecord line is absent
        let taskOnlyDump = """
        Display #9 (activities from top to bottom):
          * Task{77ab #305 type=standard I=com.example.reader/.MainActivity}
        """
        #expect(VirtualDisplayShellControlBuilder.parseTaskID(forPackage: "com.example.reader", displayId: "9", fromActivitiesDump: taskOnlyDump) == "305")

        // 3. Hand-back move-stack, explicit component quoting (`$InnerClass`), and cached-process cleanup
        #expect(VirtualDisplayShellControlBuilder.buildMoveTaskToDisplayCommand(taskId: "208", displayId: "0") == "am display move-stack 208 0 2>&1")

        let quotedCmd = VirtualDisplayShellControlBuilder.buildHandBackStartCommand(
            packageName: "com.example.app",
            userId: 999,
            component: "com.example.app/.Main$InnerActivity"
        )
        #expect(quotedCmd.contains("--user 999"))
        #expect(quotedCmd.contains("--display 0"))
        #expect(quotedCmd.contains("-f 0x10020000 --activity-reorder-to-front"))
        #expect(quotedCmd.contains("'com.example.app/.Main$InnerActivity'"))

        let fallbackCmd = VirtualDisplayShellControlBuilder.buildHandBackStartCommand(
            packageName: "com.example.app",
            userId: 0,
            component: nil
        )
        #expect(fallbackCmd.contains("cmd package resolve-activity --brief com.example.app"))
        #expect(fallbackCmd.contains("--display 0"))

        #expect(VirtualDisplayShellControlBuilder.buildKillCachedProcessCommand(packageName: "com.tencent.mm", userId: 0) == "am kill com.tencent.mm 2>&1")
        #expect(VirtualDisplayShellControlBuilder.buildKillCachedProcessCommand(packageName: "com.tencent.mm", userId: 999).contains("am kill --user 999 com.tencent.mm"))
    }

    @Test func multiWindowPreferences_v52CompatDefaultsAndDesktopModeAutoClear() {
        let suiteName = "com.scrcpy.test.v52compat.\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suiteName)!
        defer { ud.removePersistentDomain(forName: suiteName) }
        let store = MultiWindowPreferencesStore(userDefaults: ud)

        #expect(store.vdSystemDecorations == false)
        #expect(store.vdDesktopMode == false)
        #expect(store.vdFlexDisplayEnabled == true)
        #expect(store.vdIgnoreEncoderConstraints == false)
        #expect(store.vdDestroyContentOnClose == true)
        #expect(FloatingControlItem.allCases.contains(.handBack))

        store.vdSystemDecorations = true
        store.vdDesktopMode = true
        store.vdFlexDisplayEnabled = false
        store.vdIgnoreEncoderConstraints = true
        store.vdDestroyContentOnClose = false

        // Turning off system decorations automatically clears desktop mode
        store.vdSystemDecorations = false
        #expect(store.vdDesktopMode == false)

        store.resetVirtualDisplayCompatToDefault()
        #expect(store.vdSystemDecorations == false)
        #expect(store.vdDesktopMode == false)
        #expect(store.vdFlexDisplayEnabled == true)
        #expect(store.vdIgnoreEncoderConstraints == false)
        #expect(store.vdDestroyContentOnClose == true)
    }

    @Test func hardwareVideoDecoder_suspendForBackgroundIsIdempotent() {
        let decoder = NativeHardwareVideoDecoder()
        var resetCallbacks = 0
        decoder.onDecodeErrorNeedsReset = { resetCallbacks += 1 }
        decoder.suspendForBackground()
        decoder.suspendForBackground()
        decoder.invalidate()
        #expect(resetCallbacks == 0)
    }

    @Test func hotDPIWatchdog_validatesVirtualDisplayIdAndDetectsStalledFrames() {
        #expect(VirtualDisplayShellControlBuilder.isValidVirtualDisplayId(nil) == false)
        #expect(VirtualDisplayShellControlBuilder.isValidVirtualDisplayId("") == false)
        #expect(VirtualDisplayShellControlBuilder.isValidVirtualDisplayId("0") == false)
        #expect(VirtualDisplayShellControlBuilder.isValidVirtualDisplayId("7") == true)
        #expect(VirtualDisplayShellControlBuilder.isValidVirtualDisplayId("id=12") == true)

        #expect(VirtualDisplayShellControlBuilder.shouldRecoverAfterHotDPI(framesBefore: 100, framesAfter: 100) == true)
        #expect(VirtualDisplayShellControlBuilder.shouldRecoverAfterHotDPI(framesBefore: 100, framesAfter: 101) == true)
        #expect(VirtualDisplayShellControlBuilder.shouldRecoverAfterHotDPI(framesBefore: 100, framesAfter: 102) == false)
        #expect(VirtualDisplayShellControlBuilder.shouldRecoverAfterHotDPI(framesBefore: 100, framesAfter: 150) == false)
    }

    @Test func virtualDisplayResolutionCap_supportsNativeIPadProM4FullResolution() {
        // iPad Pro 11-inch M4 full-screen (~1210x834pt @2x -> 2416x1664 native aligned)
        let pad11Native = VirtualDisplayResolutionCalculator.calculateSpec(
            forWindowSize: CGSize(width: 1210, height: 834),
            scale: 2.0,
            dpiMode: .autoTablet,
            maxLongEdge: VirtualDisplayResolutionCap.native.maxLongEdge,
            isPad: true
        )
        #expect(pad11Native.width == 2416)
        #expect(pad11Native.height == 1664)
        #expect(pad11Native.dpi >= 360 && pad11Native.dpi <= 420)
        let swDp = Double(min(pad11Native.width, pad11Native.height)) * 160.0 / Double(pad11Native.dpi)
        #expect(swDp >= 600.0)

        // iPad Pro 13-inch M4 (~1376x1032pt @2x -> 2752x2064 native aligned)
        let pad13Native = VirtualDisplayResolutionCalculator.calculateSpec(
            forWindowSize: CGSize(width: 1376, height: 1032),
            scale: 2.0,
            dpiMode: .autoTablet,
            maxLongEdge: VirtualDisplayResolutionCap.native.maxLongEdge,
            isPad: true
        )
        #expect(pad13Native.width == 2752)
        #expect(pad13Native.height == 2064)

        // Smooth 1280 cap keeps previous 1280x880 behavior
        let capped1280 = VirtualDisplayResolutionCalculator.calculateSpec(
            forWindowSize: CGSize(width: 1210, height: 834),
            scale: 2.0,
            dpiMode: .autoTablet,
            maxLongEdge: VirtualDisplayResolutionCap.balanced1280.maxLongEdge,
            isPad: true
        )
        #expect(capped1280.width == 1280)
        #expect(capped1280.height == 880)

        // Recommended minimum bit rate scales up cleanly for 2K / Native
        #expect(VirtualDisplayResolutionCap.recommendedMinimumBitRate(forLongEdge: 1280) == 4_000_000)
        #expect(VirtualDisplayResolutionCap.recommendedMinimumBitRate(forLongEdge: 1920) == 8_000_000)
        #expect(VirtualDisplayResolutionCap.recommendedMinimumBitRate(forLongEdge: 2416) == 12_000_000)
    }

    @Test func telemetryFormatter_bitratePresets_companionVersionParser_andAppListDiskCache() throws {
        // 1. Live telemetry formatters
        #expect(VirtualStreamTelemetryFormatter.formatBitrateShort(kbps: 640) == "640K")
        #expect(VirtualStreamTelemetryFormatter.formatBitrateShort(kbps: 8460) == "8.5M")
        #expect(VirtualStreamTelemetryFormatter.formatBitrateLong(kbps: 12300) == "12.3 Mbps")
        #expect(VirtualStreamTelemetryFormatter.formatCompactHandleMetrics(bitrateKbps: 8400, rttMs: 11.4) == "8.4M · 11ms")

        // 2. Nonlinear bit rate slider steps (never sends 0 to MediaCodec)
        #expect(ADBVideoBitRatePresets.steps.last?.isUnlimited == true)
        #expect(ADBVideoBitRatePresets.steps.last?.valueString == "100M")
        #expect(ADBVideoBitRatePresets.nearestStepIndex(for: "4000K") == 2)
        #expect(ADBVideoBitRatePresets.nearestStepIndex(for: "12M") == 5)
        #expect(ADBVideoBitRatePresets.nearestStepIndex(for: "100M") == ADBVideoBitRatePresets.steps.count - 1)

        // 3. Companion & Cam dumpsys version parser
        let dump = """
            versionCode=3 minSdk=24 targetSdk=34
            versionName=1.2.0
        """
        let parsedVer = AndroidCompanionProtocol.parsePackageVersionInfo(fromDumpsysOutput: dump)
        #expect(parsedVer?.versionCode == 3)
        #expect(parsedVer?.versionName == "1.2.0")
        #expect(AndroidCompanionProtocol.parsePackageVersionInfo(fromDumpsysOutput: "") == nil)

        // 4. Persistent app list disk cache round-trip & TTL freshness
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("AppListCacheTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let cache = RemoteAppListCacheStore(cacheDirectory: tmpDir)
        let sampleApps = [RemoteAndroidApp(packageName: "com.tencent.mm", displayName: "微信", isSystemApp: false)]
        let sampleUsers = [AndroidUserProfile(userId: 0, name: "Owner")]
        let now = Date()
        cache.save(apps: sampleApps, users: sampleUsers, forKey: "serial:test123", date: now)

        // Give async disk write a moment to flush
        Thread.sleep(forTimeInterval: 0.1)
        let freshCache = RemoteAppListCacheStore(cacheDirectory: tmpDir)
        let loaded = freshCache.load(forKey: "serial:test123")
        #expect(loaded?.apps == sampleApps)
        #expect(loaded?.users == sampleUsers)
        if let loaded {
            #expect(freshCache.isFresh(loaded, ttl: 300, now: now.addingTimeInterval(60)) == true)
            #expect(freshCache.isFresh(loaded, ttl: 300, now: now.addingTimeInterval(360)) == false)
        }
    }

    @Test func mainStreamTelemetry_encoderProbeHelpers_andDesktopModeAppLaunchFallback() {
        // 1. Main stream (SDL3) floating bar telemetry formatting
        #expect(ScrcpyMainStreamTelemetryBridge.formatCompactText(
            fps: 60.0, bitrateKbps: 8460.0, rttMs: 11.2, decodeLatencyMs: 3.1
        ) == "60fps · 8.5M · 11ms")
        #expect(ScrcpyMainStreamTelemetryBridge.formatCompactText(
            fps: 30.0, bitrateKbps: 0, rttMs: 0, decodeLatencyMs: 4.2
        ) == "30fps · 4.2ms")
        #expect(ScrcpyMainStreamTelemetryBridge.formatHeaderPrimary(
            width: 1080, height: 2400, fps: 60.0, bitrateKbps: 12000.0, droppedFrames: 0
        ) == "1080×2400 · 60fps · 12.0 Mbps")

        // 2. Encoder probe endpoint normalization & validation
        #expect(ADBMediaEncoderProbeService.normalizeHost("adb://192.168.1.50") == "192.168.1.50")
        #expect(ADBMediaEncoderProbeService.normalizeHost("ADB://192.168.1.50/extra") == "192.168.1.50")
        #expect(ADBMediaEncoderProbeService.normalizeHost("vnc://[fe80::1]") == "fe80::1")
        #expect(ADBMediaEncoderProbeService.formatSerial(host: "adb://192.168.1.50", port: 41234) == "192.168.1.50:41234")
        #expect(ADBMediaEncoderProbeService.formatSerial(host: "fe80::1", port: 5555) == "[fe80::1]:5555")
        #expect(ADBMediaEncoderProbeService.parseValidPort("5555") == 5555)
        #expect(ADBMediaEncoderProbeService.parseValidPort("0") == nil)
        #expect(ADBMediaEncoderProbeService.parseValidPort("70000") == nil)
        #expect(ADBMediaEncoderProbeService.parseValidPort("999999999999") == nil)
        #expect(ADBMediaEncoderProbeService.connectOutputIndicatesFailure("failed to connect to '192.168.1.50:5555': Connection refused") == true)
        #expect(ADBMediaEncoderProbeService.connectOutputIndicatesFailure("connected to 192.168.1.50:5555") == false)
        #expect(ADBMediaEncoderProbeService.connectOutputIndicatesFailure("already connected to 192.168.1.50:5555") == false)

        // 3. Desktop mode app-launch shell quoting, displayId guard, and fallback detection
        let quotedCmd = NativeVirtualAppSession.buildClonedAppLaunchShellCommand(
            packageName: "com.example.app",
            userId: 999,
            launcherActivity: "com.example.app/.Main$InnerActivity",
            displayId: "7",
            forceStop: false
        )
        #expect(quotedCmd.contains("-n 'com.example.app/.Main$InnerActivity'"))
        #expect(quotedCmd.contains("2>&1"))
        #expect(NativeVirtualAppSession.buildClonedAppLaunchShellCommand(
            packageName: "com.example.app",
            userId: 0,
            launcherActivity: nil,
            displayId: "",
            forceStop: false
        ).isEmpty)
        #expect(NativeVirtualAppSession.buildClonedAppLaunchShellCommand(
            packageName: "com.example.app",
            userId: 0,
            launcherActivity: nil,
            displayId: "0",
            forceStop: false
        ).isEmpty)

        #expect(NativeVirtualAppSession.serverLogIndicatesAppLaunchFailure("java.lang.SecurityException: Permission Denial via SafeActivityOptions") == true)
        #expect(NativeVirtualAppSession.serverLogIndicatesAppLaunchFailure("Could not invoke method") == true)
        #expect(NativeVirtualAppSession.serverLogIndicatesAppLaunchFailure("No known display id for start_app") == true)
        #expect(NativeVirtualAppSession.serverLogIndicatesAppLaunchFailure("New display: 1920x1080/240 (id=7)") == false)

        #expect(NativeVirtualAppSession.shellOutputIndicatesAMStartFailure("Error type 3\nError: Activity class does not exist.") == true)
        #expect(NativeVirtualAppSession.shellOutputIndicatesAMStartFailure("Warning: Activity not started, intent has been delivered to currently running top-most instance.") == false)

        #expect(NativeVirtualAppSession.shouldFallbackFromDesktopMode(
            desktopModeActive: true, hasTargetPackage: true, launchErrorObserved: true, taskVisibleOnVirtualDisplay: false
        ) == true)
        #expect(NativeVirtualAppSession.shouldFallbackFromDesktopMode(
            desktopModeActive: true, hasTargetPackage: true, launchErrorObserved: false, taskVisibleOnVirtualDisplay: true
        ) == false)
        #expect(NativeVirtualAppSession.shouldFallbackFromDesktopMode(
            desktopModeActive: false, hasTargetPackage: true, launchErrorObserved: true, taskVisibleOnVirtualDisplay: false
        ) == false)
    }
}
