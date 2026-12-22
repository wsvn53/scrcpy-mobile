//
//  AndroidAPKIconExtractor.swift
//  Scrcpy Remote
//
//  Zero-root, zero-APK-download Android app icon extractor over standard ADB `shell:` sockets:
//  - Uses 100% universally compatible `shell:dd bs=4096 ... | base64` (never relies on `exec:`
//    which fails or truncates on some Android OEMs / adb-mobile transports).
//  - Handles base APKs AND Split APKs (`split_config.xxxhdpi.apk`, `split_config.xxhdpi.apk`, etc.).
//  - Three-tier icon resolution:
//      1. Fast heuristic scoring on standard `res/mipmap-*` & `res/drawable-*` launcher icons.
//      2. Binary `AndroidManifest.xml` (AXML) + gzip-compressed `resources.arsc` lookup for
//         resource-obfuscated APKs (WeChat, Douyin, Taobao, Alipay, etc.) & Adaptive Icons.
//      3. Square raster fallback scan inside `res/` / `r/` when resource tables are stripped.
//  - Caches decoded 128×128 PNG icons permanently on disk (`Caches/AndroidAppIcons/`).
//

import Compression
import Foundation
import UIKit

// MARK: - 1. Pure ZIP Central Directory Parser (Testable)

public struct APKZIPEntry: Equatable {
    public let name: String
    public let compressionMethod: UInt16 // 0 = stored, 8 = deflate
    public let compressedSize: UInt32
    public let uncompressedSize: UInt32
    public let localHeaderOffset: UInt32

    public init(
        name: String,
        compressionMethod: UInt16,
        compressedSize: UInt32,
        uncompressedSize: UInt32,
        localHeaderOffset: UInt32
    ) {
        self.name = name
        self.compressionMethod = compressionMethod
        self.compressedSize = compressedSize
        self.uncompressedSize = uncompressedSize
        self.localHeaderOffset = localHeaderOffset
    }
}

public struct APKZIPEOCD: Equatable {
    public let entryCount: UInt16
    public let centralDirectorySize: UInt32
    public let centralDirectoryOffset: UInt32
}

public enum APKZIPParser {
    private static let cdHeaderSignature: UInt32 = 0x02014B50
    private static let localHeaderSignature: UInt32 = 0x04034B50

    public static func parseEOCD(from tailData: Data) -> APKZIPEOCD? {
        let count = tailData.count
        guard count >= 22 else { return nil }
        let bytes = [UInt8](tailData)
        let minIdx = max(0, count - 65557)

        var i = count - 22
        while i >= minIdx {
            if bytes[i] == 0x50 && bytes[i + 1] == 0x4B && bytes[i + 2] == 0x05 && bytes[i + 3] == 0x06 {
                let entryCount = readUInt16LE(bytes, i + 10)
                let cdSize = readUInt32LE(bytes, i + 12)
                let cdOffset = readUInt32LE(bytes, i + 16)
                return APKZIPEOCD(
                    entryCount: entryCount,
                    centralDirectorySize: cdSize,
                    centralDirectoryOffset: cdOffset
                )
            }
            if i == 0 { break }
            i -= 1
        }
        return nil
    }

    public static func parseCentralDirectory(from data: Data) -> [APKZIPEntry] {
        let bytes = [UInt8](data)
        let count = bytes.count
        var entries: [APKZIPEntry] = []
        var offset = 0

        while offset + 46 <= count {
            let sig = readUInt32LE(bytes, offset)
            guard sig == cdHeaderSignature else { break }

            let method = readUInt16LE(bytes, offset + 10)
            let compSize = readUInt32LE(bytes, offset + 20)
            let uncompSize = readUInt32LE(bytes, offset + 24)
            let nameLen = Int(readUInt16LE(bytes, offset + 28))
            let extraLen = Int(readUInt16LE(bytes, offset + 30))
            let commentLen = Int(readUInt16LE(bytes, offset + 32))
            let localOffset = readUInt32LE(bytes, offset + 42)

            let nameStart = offset + 46
            let nextOffset = nameStart + nameLen + extraLen + commentLen
            guard nextOffset <= count else { break }

            let name = String(decoding: bytes[nameStart..<(nameStart + nameLen)], as: UTF8.self)
            entries.append(
                APKZIPEntry(
                    name: name,
                    compressionMethod: method,
                    compressedSize: compSize,
                    uncompressedSize: uncompSize,
                    localHeaderOffset: localOffset
                )
            )
            offset = nextOffset
        }

        return entries
    }

    public static func extractEntryPayload(
        fromLocalHeaderSlice slice: Data,
        entry: APKZIPEntry
    ) -> Data? {
        guard slice.count >= 30 else { return nil }
        let bytes = [UInt8](slice)
        guard readUInt32LE(bytes, 0) == localHeaderSignature else { return nil }

        let nameLen = Int(readUInt16LE(bytes, 26))
        let extraLen = Int(readUInt16LE(bytes, 28))
        let payloadStart = 30 + nameLen + extraLen
        let compSize = Int(entry.compressedSize)
        guard payloadStart + compSize <= bytes.count else { return nil }

        let payloadSlice = Data(bytes[payloadStart..<(payloadStart + compSize)])
        switch entry.compressionMethod {
        case 0:
            return payloadSlice
        case 8:
            return inflateRawDeflate(payloadSlice, expectedSize: Int(entry.uncompressedSize))
        default:
            return nil
        }
    }

    public static func inflateRawDeflate(_ compressed: Data, expectedSize: Int) -> Data? {
        guard !compressed.isEmpty else { return Data() }
        let safeOutSize = max(expectedSize, compressed.count * 4, 4096)
        guard safeOutSize <= 40 * 1024 * 1024 else { return nil }

        var output = Data(count: safeOutSize)
        let decodedCount: Int = compressed.withUnsafeBytes { srcRaw in
            guard let srcPtr = srcRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return output.withUnsafeMutableBytes { dstRaw in
                guard let dstPtr = dstRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(
                    dstPtr,
                    safeOutSize,
                    srcPtr,
                    compressed.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }
        guard decodedCount > 0 else { return nil }
        output.count = decodedCount
        return output
    }

    /// Decompresses a standard RFC 1952 gzip stream (10-byte header + optional FEXTRA/FNAME/FCOMMENT/FHCRC + raw deflate + 8-byte trailer).
    public static func gunzipIfNeeded(_ data: Data, expectedSize: Int) -> Data? {
        guard data.count >= 18 else { return data }
        let bytes = [UInt8](data)
        guard bytes[0] == 0x1F && bytes[1] == 0x8B && bytes[2] == 0x08 else {
            return data // Not gzip — already plain bytes
        }
        let flg = bytes[3]
        var pos = 10
        if (flg & 0x04) != 0 { // FEXTRA
            guard pos + 2 <= bytes.count else { return nil }
            let xlen = Int(readUInt16LE(bytes, pos))
            pos += 2 + xlen
        }
        if (flg & 0x08) != 0 { // FNAME
            while pos < bytes.count && bytes[pos] != 0 { pos += 1 }
            pos += 1
        }
        if (flg & 0x10) != 0 { // FCOMMENT
            while pos < bytes.count && bytes[pos] != 0 { pos += 1 }
            pos += 1
        }
        if (flg & 0x02) != 0 { // FHCRC
            pos += 2
        }
        guard pos < bytes.count - 8 else { return nil }
        let rawDeflate = Data(bytes[pos..<(bytes.count - 8)])
        return inflateRawDeflate(rawDeflate, expectedSize: max(expectedSize, rawDeflate.count * 6))
    }

    @inline(__always)
    static func readUInt16LE(_ b: [UInt8], _ o: Int) -> UInt16 {
        UInt16(b[o]) | (UInt16(b[o + 1]) << 8)
    }

    @inline(__always)
    static func readUInt32LE(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o])
            | (UInt32(b[o + 1]) << 8)
            | (UInt32(b[o + 2]) << 16)
            | (UInt32(b[o + 3]) << 24)
    }
}

// MARK: - 2. AXML & Heuristic Icon Candidate Selector (Testable)

public enum APKIconSelector {
    public static func selectBestHeuristicIconEntries(from entries: [APKZIPEntry], limit: Int = 5) -> [APKZIPEntry] {
        var scored: [(entry: APKZIPEntry, score: Int)] = []

        for entry in entries {
            guard entry.compressedSize > 64 && entry.compressedSize < 800_000 else { continue }
            let lower = entry.name.lowercased()
            guard lower.hasSuffix(".png") || lower.hasSuffix(".webp") else { continue }
            guard !lower.hasSuffix(".9.png") else { continue }
            guard lower.hasPrefix("res/") || lower.hasPrefix("r/") else { continue }

            let filename = (lower as NSString).lastPathComponent
            let stem = (filename as NSString).deletingPathExtension

            if stem.contains("background")
                || stem.contains("monochrome")
                || stem.contains("notif")
                || stem.contains("stat_")
                || stem.contains("splash")
                || stem.contains("banner")
                || stem.contains("shortcut")
                || stem.contains("widget")
                || stem.contains("badge")
                || stem.contains("watermark")
                || stem.hasPrefix("bg_") {
                continue
            }

            var score = 0

            if stem == "ic_launcher" || stem == "ic_launcher_round" {
                score += 120
            } else if stem == "app_icon" || stem == "ic_app" || stem == "icon" || stem == "appicon" {
                score += 105
            } else if stem == "ic_launcher_foreground" {
                score += 92
            } else if stem.contains("ic_launcher") {
                score += 95
            } else if stem.contains("launcher") && stem.contains("icon") {
                score += 88
            } else if stem.contains("app_icon") || stem.contains("logo_icon") || stem.hasPrefix("ic_app") {
                score += 80
            } else if lower.contains("mipmap") && (stem.contains("icon") || stem.contains("logo") || stem.contains("launcher")) {
                score += 75
            } else {
                continue
            }

            if lower.contains("xxxhdpi") { score += 50 }
            else if lower.contains("xxhdpi") { score += 45 }
            else if lower.contains("xhdpi") { score += 35 }
            else if lower.contains("hdpi") && !lower.contains("mdpi") { score += 25 }
            else if lower.contains("anydpi") || lower.contains("nodpi") { score += 30 }
            else if lower.contains("mdpi") { score += 12 }
            else if lower.contains("ldpi") { score += 5 }

            if lower.contains("mipmap") { score += 20 }
            if stem.contains("round") { score += 4 }

            if entry.uncompressedSize >= 2000 && entry.uncompressedSize <= 90_000 {
                score += 8
            }

            scored.append((entry, score))
        }

        return scored
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.entry.uncompressedSize > rhs.entry.uncompressedSize
            }
            .prefix(limit)
            .map(\.entry)
    }

    public static func parseApplicationIconResourceIDs(fromBinaryManifest data: Data) -> [UInt32] {
        let bytes = [UInt8](data)
        let count = bytes.count
        guard count >= 8 else { return [] }
        guard APKZIPParser.readUInt16LE(bytes, 0) == 0x0003 else { return [] }

        // Standard Android framework attribute resource IDs (work even when AAPT2/AndResGuard strips attr names)
        let attrIdAndroidIcon: UInt32 = 0x01010002
        let attrIdAndroidRoundIcon: UInt32 = 0x0101052c
        let attrIdAndroidDrawable: UInt32 = 0x01010199

        var stringPool: [String] = []
        var resourceMap: [UInt32] = []
        var iconResIDs: [UInt32] = []
        var roundIconResIDs: [UInt32] = []

        var offset = Int(APKZIPParser.readUInt16LE(bytes, 2))
        while offset + 8 <= count {
            let chunkType = APKZIPParser.readUInt16LE(bytes, offset)
            let headerSize = Int(APKZIPParser.readUInt16LE(bytes, offset + 2))
            let chunkSize = Int(APKZIPParser.readUInt32LE(bytes, offset + 4))
            guard chunkSize >= 8, offset + chunkSize <= count else { break }

            if chunkType == 0x0001 {
                stringPool = parseStringPool(bytes: bytes, chunkStart: offset, chunkSize: chunkSize)
            } else if chunkType == 0x0180 { // RES_XML_RESOURCE_MAP_TYPE
                let bodyStart = offset + headerSize
                let bodyCount = max(0, (chunkSize - headerSize) / 4)
                resourceMap.reserveCapacity(bodyCount)
                for idx in 0..<bodyCount {
                    resourceMap.append(APKZIPParser.readUInt32LE(bytes, bodyStart + idx * 4))
                }
            } else if chunkType == 0x0102 {
                guard offset + headerSize + 20 <= offset + chunkSize else {
                    offset += chunkSize
                    continue
                }
                let nameIdx = Int(Int32(bitPattern: APKZIPParser.readUInt32LE(bytes, offset + headerSize + 4)))
                let attrStart = Int(APKZIPParser.readUInt16LE(bytes, offset + headerSize + 8))
                let attrSize = Int(APKZIPParser.readUInt16LE(bytes, offset + headerSize + 10))
                let attrCount = Int(APKZIPParser.readUInt16LE(bytes, offset + headerSize + 12))

                let tagName = (nameIdx >= 0 && nameIdx < stringPool.count) ? stringPool[nameIdx] : ""
                if tagName == "application" || tagName == "foreground" || tagName == "monochrome" {
                    let baseAttr = offset + headerSize + attrStart
                    for a in 0..<attrCount {
                        let pos = baseAttr + a * attrSize
                        guard pos + 20 <= offset + chunkSize else { break }
                        let attrNameIdx = Int(Int32(bitPattern: APKZIPParser.readUInt32LE(bytes, pos + 4)))
                        let valType = bytes[pos + 15]
                        let valData = APKZIPParser.readUInt32LE(bytes, pos + 16)
                        let attrName = (attrNameIdx >= 0 && attrNameIdx < stringPool.count) ? stringPool[attrNameIdx] : ""
                        let attrResId: UInt32 = (attrNameIdx >= 0 && attrNameIdx < resourceMap.count) ? resourceMap[attrNameIdx] : 0
                        if valType == 0x01 && valData != 0 {
                            if attrResId == attrIdAndroidIcon || attrResId == attrIdAndroidDrawable || attrName == "icon" || attrName == "drawable" {
                                iconResIDs.append(valData)
                            } else if attrResId == attrIdAndroidRoundIcon || attrName == "roundIcon" {
                                roundIconResIDs.append(valData)
                            }
                        }
                    }
                }
            }

            offset += chunkSize
        }

        return iconResIDs + roundIconResIDs
    }

    public static func resolveResourceFilePaths(
        forResourceIDs targetIDs: [UInt32],
        inResourcesARSC data: Data
    ) -> [String] {
        guard !targetIDs.isEmpty else { return [] }
        let targetSet = Set(targetIDs)
        let bytes = [UInt8](data)
        let count = bytes.count
        guard count >= 12 else { return [] }
        guard APKZIPParser.readUInt16LE(bytes, 0) == 0x0002 else { return [] }

        var globalStrings: [String] = []
        var matchedPaths: [String] = []

        var offset = Int(APKZIPParser.readUInt16LE(bytes, 2))
        while offset + 8 <= count {
            let chunkType = APKZIPParser.readUInt16LE(bytes, offset)
            let chunkSize = Int(APKZIPParser.readUInt32LE(bytes, offset + 4))
            guard chunkSize >= 8, offset + chunkSize <= count else { break }

            if chunkType == 0x0001 {
                globalStrings = parseStringPool(bytes: bytes, chunkStart: offset, chunkSize: chunkSize)
            } else if chunkType == 0x0200 {
                let pkgHeaderSize = Int(APKZIPParser.readUInt16LE(bytes, offset + 2))
                let packageId = APKZIPParser.readUInt32LE(bytes, offset + 8)
                var sub = offset + pkgHeaderSize
                let pkgEnd = offset + chunkSize

                while sub + 8 <= pkgEnd {
                    let subType = APKZIPParser.readUInt16LE(bytes, sub)
                    let subHeaderSize = Int(APKZIPParser.readUInt16LE(bytes, sub + 2))
                    let subSize = Int(APKZIPParser.readUInt32LE(bytes, sub + 4))
                    guard subSize >= 8, sub + subSize <= pkgEnd else { break }

                    if subType == 0x0201 {
                        let typeId = UInt32(bytes[sub + 8])
                        let entryCount = Int(APKZIPParser.readUInt32LE(bytes, sub + 12))
                        let entriesStart = Int(APKZIPParser.readUInt32LE(bytes, sub + 16))
                        let flags = bytes[sub + 9]
                        let isSparse = (flags & 0x01) != 0
                        let isOffset16 = (flags & 0x02) != 0

                        let relevantTargets = targetSet.filter {
                            (($0 >> 24) & 0xFF) == (packageId & 0xFF) && (($0 >> 16) & 0xFF) == typeId
                        }

                        if !relevantTargets.isEmpty && !isSparse {
                            let offsetsTableStart = sub + subHeaderSize
                            for targetID in relevantTargets {
                                let entryIdx = Int(targetID & 0xFFFF)
                                guard entryIdx < entryCount else { continue }

                                let relEntryOffset: Int
                                if isOffset16 {
                                    let pos = offsetsTableStart + entryIdx * 2
                                    guard pos + 2 <= sub + subSize else { continue }
                                    let raw = APKZIPParser.readUInt16LE(bytes, pos)
                                    guard raw != 0xFFFF else { continue }
                                    relEntryOffset = Int(raw) * 4
                                } else {
                                    let pos = offsetsTableStart + entryIdx * 4
                                    guard pos + 4 <= sub + subSize else { continue }
                                    let raw = APKZIPParser.readUInt32LE(bytes, pos)
                                    guard raw != 0xFFFF_FFFF else { continue }
                                    relEntryOffset = Int(raw)
                                }

                                let entryAbs = sub + entriesStart + relEntryOffset
                                guard entryAbs + 8 <= sub + subSize else { continue }
                                let entryFlags = APKZIPParser.readUInt16LE(bytes, entryAbs + 2)
                                let isCompact = (entryFlags & 0x0008) != 0 // AAPT2 FLAG_COMPACT (8-byte entry)
                                let isComplex = (entryFlags & 0x0001) != 0

                                let valType: UInt8
                                let valData: Int
                                if isCompact {
                                    // Compact ResTable_entry: [key: 2B][flags: 2B (high byte = dataType)][data: 4B]
                                    valType = UInt8((entryFlags >> 8) & 0xFF)
                                    valData = Int(APKZIPParser.readUInt32LE(bytes, entryAbs + 4))
                                } else {
                                    guard !isComplex, entryAbs + 16 <= sub + subSize else { continue }
                                    let entrySize = Int(APKZIPParser.readUInt16LE(bytes, entryAbs))
                                    let valuePos = entryAbs + entrySize
                                    guard valuePos + 8 <= sub + subSize else { continue }
                                    valType = bytes[valuePos + 3]
                                    valData = Int(APKZIPParser.readUInt32LE(bytes, valuePos + 4))
                                }

                                if valType == 0x03 && valData >= 0 && valData < globalStrings.count {
                                    let path = globalStrings[valData]
                                    if !path.isEmpty && !matchedPaths.contains(path) {
                                        matchedPaths.append(path)
                                    }
                                }
                            }
                        }
                    }

                    sub += subSize
                }
            }

            offset += chunkSize
        }

        return matchedPaths.sorted { lhs, rhs in
            let lRaster = lhs.lowercased().hasSuffix(".png") || lhs.lowercased().hasSuffix(".webp")
            let rRaster = rhs.lowercased().hasSuffix(".png") || rhs.lowercased().hasSuffix(".webp")
            if lRaster != rRaster { return lRaster }
            return densityWeight(lhs) > densityWeight(rhs)
        }
    }

    private static func densityWeight(_ path: String) -> Int {
        let lower = path.lowercased()
        if lower.contains("xxxhdpi") { return 6 }
        if lower.contains("xxhdpi") { return 5 }
        if lower.contains("xhdpi") { return 4 }
        if lower.contains("hdpi") && !lower.contains("mdpi") { return 3 }
        if lower.contains("anydpi") || lower.contains("nodpi") { return 2 }
        return 1
    }

    static func parseStringPoolPublic(bytes: [UInt8], chunkStart: Int, chunkSize: Int) -> [String] {
        parseStringPool(bytes: bytes, chunkStart: chunkStart, chunkSize: chunkSize)
    }

    private static func parseStringPool(bytes: [UInt8], chunkStart: Int, chunkSize: Int) -> [String] {
        guard chunkStart + 28 <= bytes.count else { return [] }
        let stringCount = Int(APKZIPParser.readUInt32LE(bytes, chunkStart + 8))
        let flags = APKZIPParser.readUInt32LE(bytes, chunkStart + 16)
        let stringsStart = Int(APKZIPParser.readUInt32LE(bytes, chunkStart + 20))
        let isUTF8 = (flags & (1 << 8)) != 0
        guard stringCount > 0 && stringCount < 350_000 else { return [] }

        let offsetsBase = chunkStart + 28
        let dataBase = chunkStart + stringsStart
        let chunkEnd = chunkStart + chunkSize

        var result: [String] = []
        result.reserveCapacity(stringCount)

        for i in 0..<stringCount {
            let offPos = offsetsBase + i * 4
            guard offPos + 4 <= chunkEnd else { break }
            let rel = Int(APKZIPParser.readUInt32LE(bytes, offPos))
            var p = dataBase + rel
            guard p < chunkEnd else {
                result.append("")
                continue
            }

            if isUTF8 {
                if (bytes[p] & 0x80) != 0 { p += 2 } else { p += 1 }
                guard p < chunkEnd else { result.append(""); continue }
                let byteLen: Int
                if (bytes[p] & 0x80) != 0, p + 1 < chunkEnd {
                    byteLen = (Int(bytes[p] & 0x7F) << 8) | Int(bytes[p + 1])
                    p += 2
                } else {
                    byteLen = Int(bytes[p])
                    p += 1
                }
                guard byteLen >= 0 && p + byteLen <= chunkEnd else { result.append(""); continue }
                result.append(String(decoding: bytes[p..<(p + byteLen)], as: UTF8.self))
            } else {
                guard p + 2 <= chunkEnd else { result.append(""); continue }
                let first = Int(APKZIPParser.readUInt16LE(bytes, p))
                let charLen: Int
                if (first & 0x8000) != 0, p + 4 <= chunkEnd {
                    let second = Int(APKZIPParser.readUInt16LE(bytes, p + 2))
                    charLen = ((first & 0x7FFF) << 16) | second
                    p += 4
                } else {
                    charLen = first
                    p += 2
                }
                guard charLen >= 0 && p + charLen * 2 <= chunkEnd else { result.append(""); continue }
                var utf16Units: [UInt16] = []
                utf16Units.reserveCapacity(charLen)
                for c in 0..<charLen {
                    utf16Units.append(APKZIPParser.readUInt16LE(bytes, p + c * 2))
                }
                result.append(String(decoding: utf16Units, as: UTF16.self))
            }
        }

        return result
    }
}

// MARK: - 2.5 Third-Party Android Icon Pack Parser (`appfilter.xml`)

public struct AndroidIconPackInfo: Identifiable, Codable, Equatable, Hashable {
    public var id: String { packageName }
    public let packageName: String
    public let displayName: String
    public let apkPath: String

    public init(packageName: String, displayName: String, apkPath: String) {
        self.packageName = packageName
        self.displayName = displayName
        self.apkPath = apkPath
    }
}

public struct ParsedIconPackIndex: Equatable {
    public let packageName: String
    public let apkPath: String
    public let packageToDrawable: [String: String]
    public let componentToDrawable: [String: String]
    public let drawableNameToEntry: [String: APKZIPEntry]

    public func iconEntry(forPackage pkg: String, activity: String?) -> APKZIPEntry? {
        if let act = activity, !act.isEmpty {
            let fullComp = act.hasPrefix(".") ? "\(pkg)/\(pkg)\(act)" : (act.contains("/") ? act : "\(pkg)/\(act)")
            if let drawable = componentToDrawable[fullComp.lowercased()],
               let entry = drawableNameToEntry[drawable.lowercased()] {
                return entry
            }
        }
        if let drawable = packageToDrawable[pkg.lowercased()],
           let entry = drawableNameToEntry[drawable.lowercased()] {
            return entry
        }
        // Fallback: some packs name icons directly after the package with underscores
        let underscored = pkg.lowercased().replacingOccurrences(of: ".", with: "_")
        return drawableNameToEntry[underscored]
    }
}

public enum IconPackAppFilterParser {
    /// Parses standard Android icon pack `appfilter.xml` (plain UTF-8 XML text) into
    /// `(packageToDrawable, componentToDrawable)` lookup tables.
    public static func parsePlainAppFilterXML(_ xmlText: String) -> (packageMap: [String: String], componentMap: [String: String]) {
        var pkgMap: [String: String] = [:]
        var compMap: [String: String] = [:]

        // Match `<item ... component="ComponentInfo{pkg/act}" ... drawable="name" .../>` in either attribute order
        let itemPattern = #"<item\b[^>]*>"#
        guard let itemRegex = try? NSRegularExpression(pattern: itemPattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
            return (pkgMap, compMap)
        }
        let compAttrRegex = try? NSRegularExpression(pattern: #"component\s*=\s*"([^"]+)""#, options: .caseInsensitive)
        let pkgAttrRegex = try? NSRegularExpression(pattern: #"package\s*=\s*"([^"]+)""#, options: .caseInsensitive)
        let drawAttrRegex = try? NSRegularExpression(pattern: #"drawable\s*=\s*"([^"]+)""#, options: .caseInsensitive)

        let nsText = xmlText as NSString
        let matches = itemRegex.matches(in: xmlText, range: NSRange(location: 0, length: nsText.length))
        for m in matches {
            let tag = nsText.substring(with: m.range)
            let nsTag = tag as NSString
            let tagRange = NSRange(location: 0, length: nsTag.length)

            guard let dMatch = drawAttrRegex?.firstMatch(in: tag, range: tagRange),
                  dMatch.numberOfRanges >= 2 else { continue }
            let drawable = nsTag.substring(with: dMatch.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !drawable.isEmpty else { continue }

            if let cMatch = compAttrRegex?.firstMatch(in: tag, range: tagRange),
               cMatch.numberOfRanges >= 2 {
                var comp = nsTag.substring(with: cMatch.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                if comp.hasPrefix("ComponentInfo{"), comp.hasSuffix("}") {
                    comp = String(comp.dropFirst("ComponentInfo{".count).dropLast())
                }
                let lowerComp = comp.lowercased()
                compMap[lowerComp] = drawable
                if let slash = lowerComp.firstIndex(of: "/") {
                    let pkg = String(lowerComp[..<slash])
                    if pkgMap[pkg] == nil {
                        pkgMap[pkg] = drawable
                    }
                }
            } else if let pMatch = pkgAttrRegex?.firstMatch(in: tag, range: tagRange),
                      pMatch.numberOfRanges >= 2 {
                let pkg = nsTag.substring(with: pMatch.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !pkg.isEmpty && pkgMap[pkg] == nil {
                    pkgMap[pkg] = drawable
                }
            }
        }

        return (pkgMap, compMap)
    }

    /// Parses compiled binary AXML `res/xml/appfilter.xml` when an icon pack stores it in `res/xml/`.
    public static func parseBinaryAppFilterXML(_ data: Data) -> (packageMap: [String: String], componentMap: [String: String]) {
        let bytes = [UInt8](data)
        let count = bytes.count
        guard count >= 8, APKZIPParser.readUInt16LE(bytes, 0) == 0x0003 else {
            return ([:], [:])
        }

        var stringPool: [String] = []
        var pkgMap: [String: String] = [:]
        var compMap: [String: String] = [:]

        var offset = Int(APKZIPParser.readUInt16LE(bytes, 2))
        while offset + 8 <= count {
            let chunkType = APKZIPParser.readUInt16LE(bytes, offset)
            let headerSize = Int(APKZIPParser.readUInt16LE(bytes, offset + 2))
            let chunkSize = Int(APKZIPParser.readUInt32LE(bytes, offset + 4))
            guard chunkSize >= 8, offset + chunkSize <= count else { break }

            if chunkType == 0x0001 {
                stringPool = APKIconSelector.parseStringPoolPublic(bytes: bytes, chunkStart: offset, chunkSize: chunkSize)
            } else if chunkType == 0x0102 {
                guard offset + headerSize + 20 <= offset + chunkSize else {
                    offset += chunkSize
                    continue
                }
                let nameIdx = Int(Int32(bitPattern: APKZIPParser.readUInt32LE(bytes, offset + headerSize + 4)))
                let attrStart = Int(APKZIPParser.readUInt16LE(bytes, offset + headerSize + 8))
                let attrSize = Int(APKZIPParser.readUInt16LE(bytes, offset + headerSize + 10))
                let attrCount = Int(APKZIPParser.readUInt16LE(bytes, offset + headerSize + 12))
                let tagName = (nameIdx >= 0 && nameIdx < stringPool.count) ? stringPool[nameIdx] : ""

                if tagName == "item" {
                    var compVal = ""
                    var pkgVal = ""
                    var drawVal = ""
                    let baseAttr = offset + headerSize + attrStart
                    for a in 0..<attrCount {
                        let pos = baseAttr + a * attrSize
                        guard pos + 20 <= offset + chunkSize else { break }
                        let attrNameIdx = Int(Int32(bitPattern: APKZIPParser.readUInt32LE(bytes, pos + 4)))
                        let rawValIdx = Int(Int32(bitPattern: APKZIPParser.readUInt32LE(bytes, pos + 8)))
                        let valType = bytes[pos + 15]
                        let valData = Int(Int32(bitPattern: APKZIPParser.readUInt32LE(bytes, pos + 16)))

                        let attrName = (attrNameIdx >= 0 && attrNameIdx < stringPool.count) ? stringPool[attrNameIdx] : ""
                        let strValue: String
                        if rawValIdx >= 0 && rawValIdx < stringPool.count {
                            strValue = stringPool[rawValIdx]
                        } else if valType == 0x03 && valData >= 0 && valData < stringPool.count {
                            strValue = stringPool[valData]
                        } else {
                            strValue = ""
                        }

                        if attrName == "component" { compVal = strValue }
                        else if attrName == "package" { pkgVal = strValue }
                        else if attrName == "drawable" { drawVal = strValue }
                    }

                    if !drawVal.isEmpty {
                        if !compVal.isEmpty {
                            var comp = compVal
                            if comp.hasPrefix("ComponentInfo{"), comp.hasSuffix("}") {
                                comp = String(comp.dropFirst("ComponentInfo{".count).dropLast())
                            }
                            let lowerComp = comp.lowercased()
                            compMap[lowerComp] = drawVal
                            if let slash = lowerComp.firstIndex(of: "/") {
                                let pkg = String(lowerComp[..<slash])
                                if pkgMap[pkg] == nil { pkgMap[pkg] = drawVal }
                            }
                        } else if !pkgVal.isEmpty {
                            let lowerPkg = pkgVal.lowercased()
                            if pkgMap[lowerPkg] == nil { pkgMap[lowerPkg] = drawVal }
                        }
                    }
                }
            }
            offset += chunkSize
        }

        return (pkgMap, compMap)
    }

    public static func buildDrawableEntryIndex(from entries: [APKZIPEntry]) -> [String: APKZIPEntry] {
        var best: [String: (entry: APKZIPEntry, weight: Int)] = [:]
        for entry in entries {
            let lower = entry.name.lowercased()
            guard (lower.hasSuffix(".png") || lower.hasSuffix(".webp")),
                  !lower.hasSuffix(".9.png"),
                  (lower.hasPrefix("res/drawable") || lower.hasPrefix("res/mipmap")) else { continue }
            let stem = ((lower as NSString).lastPathComponent as NSString).deletingPathExtension
            guard !stem.isEmpty else { continue }

            var weight = 1
            if lower.contains("nodpi") { weight = 6 }
            else if lower.contains("xxxhdpi") { weight = 5 }
            else if lower.contains("xxhdpi") { weight = 4 }
            else if lower.contains("xhdpi") { weight = 3 }
            else if lower.contains("hdpi") && !lower.contains("mdpi") { weight = 2 }

            if let existing = best[stem], existing.weight >= weight {
                continue
            }
            best[stem] = (entry, weight)
        }
        return best.mapValues(\.entry)
    }
}

// MARK: - 3. Live Disk + Memory Icon Cache & Remote Extractor (`shell: ... | base64`)

public final class AndroidAppIconCache: ObservableObject {
    public static let shared = AndroidAppIconCache()

    @Published public private(set) var revision: Int = 0
    @Published public private(set) var discoveredIconPacks: [AndroidIconPackInfo] = []
    @Published public private(set) var activeIconPackName: String? = nil
    @Published public private(set) var helperDiagnosticSummary: String = ""

    private let memoryCache = NSCache<NSString, UIImage>()
    private let diskDirectory: URL
    private let stateLock = NSLock()
    private var inFlightKeys = Set<String>()
    private var failedKeys = Set<String>()
    private var apkPathMap: [String: String] = [:]
    private var activeIconPackIndex: ParsedIconPackIndex? = nil
    private var helperNamespace: String = "comp1_auto"
    private var isHelperStreaming: Bool = false
    private let helperStreamQueue = DispatchQueue(label: "com.scrcpy.remote.icon.helperstream", qos: .userInitiated)
    private let fetchSemaphore = DispatchSemaphore(value: 4)
    private let fetchQueue = DispatchQueue(label: "com.scrcpy.remote.icon.fetch", qos: .userInitiated, attributes: .concurrent)

    private init() {
        memoryCache.countLimit = 400
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        diskDirectory = caches.appendingPathComponent("AndroidAppIcons", isDirectory: true)
        try? FileManager.default.createDirectory(at: diskDirectory, withIntermediateDirectories: true)
    }

    private func activePackPrefix() -> String {
        stateLock.lock()
        let prefix = activeIconPackIndex?.packageName ?? helperNamespace
        stateLock.unlock()
        return prefix
    }

    public func cachedIcon(forPackage packageName: String, userId: Int = 0) -> UIImage? {
        let prefix = activePackPrefix()
        // 1. Exact per-user icon in active namespace (preserves native Android clone badge!)
        if userId != 0 {
            let userCacheKey = "\(prefix)__u\(userId)__\(packageName)"
            if let img = lookupCachedImage(cacheKey: userCacheKey) {
                return img
            }
        }
        // 2. Primary user icon in active namespace
        let primaryKey = "\(prefix)__\(packageName)"
        if let img = lookupCachedImage(cacheKey: primaryKey) {
            return img
        }
        // 3. Graceful fallback while new pack stream is still arriving: reuse previously cached
        //    real Android icon so tiles never flash misleading letter placeholders mid-refresh.
        for fallbackPrefix in ["comp1_auto", "dex2_auto", "orig"] where fallbackPrefix != prefix {
            if userId != 0, let img = lookupCachedImage(cacheKey: "\(fallbackPrefix)__u\(userId)__\(packageName)") {
                return img
            }
            if let img = lookupCachedImage(cacheKey: "\(fallbackPrefix)__\(packageName)") {
                return img
            }
        }
        return nil
    }

    /// Injects an in-memory icon directly (used by unit tests & simulator UI preview).
    public func injectPreviewIcon(_ image: UIImage, forPackage packageName: String, userId: Int = 0) {
        let prefix = activePackPrefix()
        let key = userId == 0 ? "\(prefix)__\(packageName)" : "\(prefix)__u\(userId)__\(packageName)"
        memoryCache.setObject(image, forKey: key as NSString)
        DispatchQueue.main.async {
            self.revision &+= 1
        }
    }

    /// Sets preview icon pack badge & diagnostic text (used by simulator UI preview & unit tests).
    public func injectPreviewMetadata(activePackName: String?, diagnosticSummary: String? = nil) {
        DispatchQueue.main.async {
            self.activeIconPackName = activePackName
            if let diagnosticSummary {
                self.helperDiagnosticSummary = diagnosticSummary
            }
            self.revision &+= 1
        }
    }

    private func lookupCachedImage(cacheKey: String) -> UIImage? {
        let key = cacheKey as NSString
        if let mem = memoryCache.object(forKey: key) {
            return mem
        }
        let fileURL = diskURL(forCacheKey: cacheKey)
        if let data = try? Data(contentsOf: fileURL),
           let img = UIImage(data: data) {
            memoryCache.setObject(img, forKey: key)
            return img
        }
        return nil
    }

    public func updateHelperDiagnostic(_ summary: String) {
        DispatchQueue.main.async {
            self.helperDiagnosticSummary = summary
        }
    }

    /// Streams authentic home-screen / icon-pack / badged icons rendered natively on Android.
    /// Prefers the Companion APK (`localabstract:scrcpy_companion` running in a real Android
    /// Application context), falling back automatically to the `app_process` DEX helper.
    public func startHelperIconStream(
        serial: String,
        listenPort: Int,
        discoveredPacks: [AndroidIconPackInfo],
        detectedActivePack: AndroidIconPackInfo?,
        includeSystemApps: Bool,
        useCompanionAPK: Bool = true,
        extraClones: [String] = []
    ) {
        let prefs = MultiWindowPreferencesStore.shared
        let helperMode: String
        let prefixTag = useCompanionAPK ? "comp1" : "dex2"
        let namespace: String
        let initialPackLabel: String?

        switch prefs.iconSourceMode {
        case .originalAppIcons:
            helperMode = "orig"
            namespace = "\(prefixTag)_orig"
            initialPackLabel = nil
        case .customIconPack:
            let chosen = discoveredPacks.first { $0.packageName == prefs.selectedIconPackPackage } ?? discoveredPacks.first
            if let chosen {
                helperMode = "custom:\(chosen.packageName)"
                namespace = "\(prefixTag)_\(chosen.packageName)"
                initialPackLabel = chosen.displayName
            } else {
                helperMode = "auto"
                namespace = "\(prefixTag)_auto"
                initialPackLabel = nil
            }
        case .autoIconPack:
            helperMode = "auto"
            if let active = detectedActivePack {
                namespace = "\(prefixTag)_\(active.packageName)"
                initialPackLabel = active.displayName
            } else if let firstPack = discoveredPacks.first {
                namespace = "\(prefixTag)_\(firstPack.packageName)"
                initialPackLabel = firstPack.displayName
            } else {
                namespace = "\(prefixTag)_auto"
                initialPackLabel = NSLocalizedString("System Theme", comment: "System desktop icon theme badge")
            }
        }

        stateLock.lock()
        activeIconPackIndex = nil
        helperNamespace = namespace
        isHelperStreaming = true
        failedKeys.removeAll()
        stateLock.unlock()

        let engineLabel = useCompanionAPK ? "Companion APK" : "DEX Helper"
        DispatchQueue.main.async {
            self.discoveredIconPacks = discoveredPacks
            self.activeIconPackName = initialPackLabel
            self.helperDiagnosticSummary = "\(engineLabel) · Streaming icons (\(discoveredPacks.count) packs)..."
            self.revision &+= 1
        }

        helperStreamQueue.async { [weak self] in
            guard let self else { return }
            var pendingUIUpdates = 0
            var activeNS = namespace

            let onBeginBlock: (String, String) -> Void = { packPkg, packLabel in
                if !packPkg.isEmpty {
                    activeNS = "\(prefixTag)_\(packPkg)"
                    self.stateLock.lock()
                    self.helperNamespace = activeNS
                    self.stateLock.unlock()
                    DispatchQueue.main.async {
                        self.activeIconPackName = packLabel.isEmpty ? packPkg : packLabel
                        self.revision &+= 1
                    }
                } else {
                    // Android side rendered system theme / original icons (no 3rd-party pack active):
                    // align namespace and badge strictly with what Android actually rendered.
                    activeNS = (helperMode == "orig") ? "\(prefixTag)_orig" : "\(prefixTag)_auto"
                    self.stateLock.lock()
                    self.helperNamespace = activeNS
                    self.stateLock.unlock()
                    DispatchQueue.main.async {
                        self.activeIconPackName = (helperMode == "orig")
                            ? nil
                            : NSLocalizedString("System Theme", comment: "System desktop icon theme badge")
                        self.revision &+= 1
                    }
                }
            }

            var totalReceived = 0
            let onIconBlock: (AndroidAppHelperIconEvent) -> Void = { event in
                guard let image = UIImage(data: event.pngData) else { return }
                let cacheKey = event.userId == 0
                    ? "\(activeNS)__\(event.packageName)"
                    : "\(activeNS)__u\(event.userId)__\(event.packageName)"
                self.memoryCache.setObject(image, forKey: cacheKey as NSString)
                try? event.pngData.write(to: self.diskURL(forCacheKey: cacheKey), options: .atomic)

                totalReceived += 1
                pendingUIUpdates += 1
                let batchThreshold = totalReceived <= 24 ? 2 : 8
                if pendingUIUpdates >= batchThreshold {
                    pendingUIUpdates = 0
                    DispatchQueue.main.async {
                        self.revision &+= 1
                    }
                }
            }

            let streamedCount: Int
            if useCompanionAPK {
                streamedCount = AndroidCompanionBridge.shared.streamRenderedIcons(
                    serial: serial,
                    listenPort: listenPort,
                    mode: helperMode,
                    iconSize: 112,
                    includeSystemApps: includeSystemApps,
                    extraClones: extraClones,
                    onBegin: onBeginBlock,
                    onIcon: onIconBlock
                )
            } else {
                streamedCount = AndroidAppHelperBridge.shared.streamRenderedIcons(
                    serial: serial,
                    listenPort: listenPort,
                    mode: helperMode,
                    iconSize: 112,
                    includeSystemApps: includeSystemApps,
                    onBegin: onBeginBlock,
                    onIcon: onIconBlock
                )
            }

            self.stateLock.lock()
            self.isHelperStreaming = false
            self.stateLock.unlock()

            DispatchQueue.main.async {
                let packDesc = self.activeIconPackName ?? "Original"
                self.helperDiagnosticSummary = "\(engineLabel) OK · \(streamedCount) icons · \(discoveredPacks.count) packs · \(packDesc)"
                if streamedCount > 0 {
                    self.revision &+= 1
                }
            }
        }
    }

    public func registerAPKPaths(_ map: [String: String], forSerial serial: String) {
        stateLock.lock()
        for (pkg, path) in map {
            apkPathMap["\(serial)|\(pkg)"] = path
        }
        stateLock.unlock()
    }

    /// Discovers installed third-party Android icon packs on the device and loads the active
    /// pack's `appfilter.xml` index according to the user's `iconSourceMode` preference.
    public func discoverAndLoadIconPacks(
        serial: String,
        listenPort: Int,
        localizedLabels: [String: String],
        apkPathMap: [String: String]
    ) {
        let queryCmd = """
        (cmd package query-activities --brief -a org.adw.launcher.THEMES 2>/dev/null; \
         cmd package query-activities --brief -a com.novalauncher.THEME 2>/dev/null; \
         cmd package query-activities --brief -a com.gau.go.launcherex.theme 2>/dev/null; \
         cmd package query-activities --brief -a com.anddoes.launcher.THEME 2>/dev/null)
        """
        let queryOut = Self.runShellText(serial: serial, listenPort: listenPort, command: queryCmd, maxBytes: 65_536) ?? ""

        var foundPkgs = Set<String>()
        for line in queryOut.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if let slash = trimmed.firstIndex(of: "/") {
                let pkg = String(trimmed[..<slash]).trimmingCharacters(in: .whitespaces)
                if RemoteAppListParser.isValidAndroidPackageName(pkg) {
                    foundPkgs.insert(pkg)
                }
            }
        }

        // Also detect OEM settings referencing the currently active launcher icon pack
        let themeSettingsOut = Self.runShellText(
            serial: serial,
            listenPort: listenPort,
            command: "(settings list system 2>/dev/null; settings list secure 2>/dev/null) | grep -iE 'icon_pack|iconpack|launcher_icon|theme_icon' | head -n 30",
            maxBytes: 16_384
        ) ?? ""

        var packs: [AndroidIconPackInfo] = []
        for pkg in foundPkgs.sorted() {
            let path = apkPathMap[pkg] ?? Self.resolveAllAPKPaths(packageName: pkg, userId: 0, serial: serial, listenPort: listenPort).first ?? ""
            guard !path.isEmpty else { continue }
            let name = localizedLabels[pkg] ?? RemoteAppListParser.friendlyDisplayName(for: pkg)
            packs.append(AndroidIconPackInfo(packageName: pkg, displayName: name, apkPath: path))
        }

        let prefs = MultiWindowPreferencesStore.shared
        let mode = prefs.iconSourceMode
        let preferredPkg = prefs.selectedIconPackPackage

        var chosenPack: AndroidIconPackInfo? = nil
        switch mode {
        case .originalAppIcons:
            chosenPack = nil
        case .customIconPack:
            chosenPack = packs.first { $0.packageName == preferredPkg } ?? packs.first
        case .autoIconPack:
            // Prefer whichever installed icon pack is mentioned in device settings, else first installed pack
            chosenPack = packs.first { themeSettingsOut.contains($0.packageName) } ?? packs.first
        }

        var parsedIndex: ParsedIconPackIndex? = nil
        if let pack = chosenPack {
            parsedIndex = Self.loadIconPackIndex(pack: pack, serial: serial, listenPort: listenPort)
        }

        stateLock.lock()
        let prevPackPkg = activeIconPackIndex?.packageName
        activeIconPackIndex = parsedIndex
        if prevPackPkg != parsedIndex?.packageName {
            failedKeys.removeAll()
        }
        stateLock.unlock()

        DispatchQueue.main.async {
            self.discoveredIconPacks = packs
            self.activeIconPackName = parsedIndex != nil ? chosenPack?.displayName : nil
            self.revision &+= 1
        }
    }

    public func deactivateIconPackIndex() {
        stateLock.lock()
        activeIconPackIndex = nil
        failedKeys.removeAll()
        stateLock.unlock()
        DispatchQueue.main.async {
            self.activeIconPackName = nil
            self.revision &+= 1
        }
    }

    private static func loadIconPackIndex(pack: AndroidIconPackInfo, serial: String, listenPort: Int) -> ParsedIconPackIndex? {
        let quotedPath = "'\(pack.apkPath.replacingOccurrences(of: "'", with: "'\\''"))'"
        guard let sizeText = runShellText(
            serial: serial,
            listenPort: listenPort,
            command: "stat -c %s \(quotedPath) 2>/dev/null || wc -c < \(quotedPath) 2>/dev/null",
            maxBytes: 256
        ),
        let digits = sizeText.components(separatedBy: CharacterSet.decimalDigits.inverted).first(where: { !$0.isEmpty }),
        let fileSize = UInt64(digits), fileSize > 256 else {
            return nil
        }

        let tailLen = min(fileSize, 65_536)
        let tailStart = fileSize - tailLen
        guard let tailData = readRemoteFileRange(
            quotedPath: quotedPath,
            offset: tailStart,
            length: Int(tailLen),
            useGzip: false,
            serial: serial,
            listenPort: listenPort
        ),
        let eocd = APKZIPParser.parseEOCD(from: tailData) else {
            return nil
        }

        let cdOffset = UInt64(eocd.centralDirectoryOffset)
        let cdSize = Int(eocd.centralDirectorySize)
        guard cdSize > 0 && cdSize <= 12 * 1024 * 1024 else { return nil }

        let cdData: Data
        if cdOffset >= tailStart && (cdOffset - tailStart) + UInt64(cdSize) <= UInt64(tailData.count) {
            let start = Int(cdOffset - tailStart)
            cdData = tailData.subdata(in: start..<(start + cdSize))
        } else {
            guard let fetched = readRemoteFileRange(
                quotedPath: quotedPath,
                offset: cdOffset,
                length: cdSize,
                useGzip: cdSize > 96_000,
                serial: serial,
                listenPort: listenPort
            ) else { return nil }
            cdData = fetched
        }

        let entries = APKZIPParser.parseCentralDirectory(from: cdData)
        guard !entries.isEmpty else { return nil }

        let drawableIndex = IconPackAppFilterParser.buildDrawableEntryIndex(from: entries)
        guard !drawableIndex.isEmpty else { return nil }

        // Locate `assets/appfilter.xml` (plain XML) or `res/xml/appfilter.xml` (compiled AXML)
        let filterCandidates = entries.filter {
            let l = $0.name.lowercased()
            return l == "assets/appfilter.xml" || l == "res/xml/appfilter.xml" || l.hasSuffix("/appfilter.xml")
        }

        var pkgMap: [String: String] = [:]
        var compMap: [String: String] = [:]

        for candidate in filterCandidates {
            guard candidate.uncompressedSize > 16 && candidate.uncompressedSize <= 12 * 1024 * 1024,
                  let filterBytes = fetchAndDecompressEntry(
                    candidate,
                    quotedPath: quotedPath,
                    useGzip: candidate.compressedSize > 96_000,
                    serial: serial,
                    listenPort: listenPort
                  ) else { continue }

            let parsed: (packageMap: [String: String], componentMap: [String: String])
            if filterBytes.count >= 2 && filterBytes[0] == 0x03 && filterBytes[1] == 0x00 {
                parsed = IconPackAppFilterParser.parseBinaryAppFilterXML(filterBytes)
            } else {
                let text = String(decoding: filterBytes, as: UTF8.self)
                parsed = IconPackAppFilterParser.parsePlainAppFilterXML(text)
            }
            if !parsed.packageMap.isEmpty {
                pkgMap = parsed.packageMap
                compMap = parsed.componentMap
                break
            }
        }

        return ParsedIconPackIndex(
            packageName: pack.packageName,
            apkPath: pack.apkPath,
            packageToDrawable: pkgMap,
            componentToDrawable: compMap,
            drawableNameToEntry: drawableIndex
        )
    }

    /// Clears transient failure memory on user-initiated refresh so icons can be retried.
    public func resetTransientFailures() {
        stateLock.lock()
        failedKeys.removeAll()
        stateLock.unlock()
    }

    public func requestIconIfNeeded(packageName: String, userId: Int, serial: String, launcherActivity: String? = nil) {
        guard !packageName.isEmpty, !serial.isEmpty else { return }
        if cachedIcon(forPackage: packageName, userId: userId) != nil {
            return
        }

        let packPrefix = activePackPrefix()
        let cacheKey = "\(packPrefix)__\(packageName)"

        stateLock.lock()
        // While the fast Android-side DEX helper is actively streaming all native icons,
        // avoid saturating ADB with slow per-APK `dd | base64` fallback requests.
        if isHelperStreaming || inFlightKeys.contains(cacheKey) || failedKeys.contains(cacheKey) {
            stateLock.unlock()
            return
        }
        inFlightKeys.insert(cacheKey)
        let knownPath = apkPathMap["\(serial)|\(packageName)"]
        let packIndex = activeIconPackIndex
        stateLock.unlock()

        fetchQueue.async { [weak self] in
            guard let self else { return }
            self.fetchSemaphore.wait()
            defer {
                self.fetchSemaphore.signal()
                self.stateLock.lock()
                self.inFlightKeys.remove(cacheKey)
                self.stateLock.unlock()
            }

            let listenPort = Int(ADBClient.shared().listenPort)
            guard listenPort > 0 else { return }

            var extracted: UIImage? = nil

            // Priority 1: Active phone third-party Icon Pack themed icon!
            if let packIndex,
               let themedEntry = packIndex.iconEntry(forPackage: packageName, activity: launcherActivity) {
                let quotedPack = "'\(packIndex.apkPath.replacingOccurrences(of: "'", with: "'\\''"))'"
                extracted = Self.fetchAndDecodeImage(
                    entry: themedEntry,
                    quotedPath: quotedPack,
                    serial: serial,
                    listenPort: listenPort
                )
            }

            // Priority 2: Fallback to the app's own APK (base + split density APKs)
            if extracted == nil {
                var candidateAPKs: [String] = []
                if let knownPath, !knownPath.isEmpty {
                    candidateAPKs.append(knownPath)
                }
                if candidateAPKs.isEmpty {
                    candidateAPKs = Self.resolveAllAPKPaths(packageName: packageName, userId: userId, serial: serial, listenPort: listenPort)
                }

                var parsedBaseManifestIconIDs: [UInt32] = []
                var parsedBaseARSC: Data? = nil

                for apkPath in candidateAPKs {
                    let result = Self.extractIconImage(
                        fromRemoteAPK: apkPath,
                        externalIconResIDs: parsedBaseManifestIconIDs,
                        externalARSC: parsedBaseARSC,
                        serial: serial,
                        listenPort: listenPort
                    )
                    if let img = result.image {
                        extracted = img
                        break
                    }
                    if !result.iconResIDs.isEmpty {
                        parsedBaseManifestIconIDs = result.iconResIDs
                    }
                    if let arsc = result.arscData {
                        parsedBaseARSC = arsc
                    }
                }

                if extracted == nil, let knownPath, !knownPath.isEmpty {
                    let allPaths = Self.resolveAllAPKPaths(packageName: packageName, userId: userId, serial: serial, listenPort: listenPort)
                    for splitPath in allPaths where splitPath != knownPath {
                        let result = Self.extractIconImage(
                            fromRemoteAPK: splitPath,
                            externalIconResIDs: parsedBaseManifestIconIDs,
                            externalARSC: parsedBaseARSC,
                            serial: serial,
                            listenPort: listenPort
                        )
                        if let img = result.image {
                            extracted = img
                            break
                        }
                    }
                }
            }

            guard let finalImage = extracted else {
                self.stateLock.lock()
                self.failedKeys.insert(cacheKey)
                self.stateLock.unlock()
                return
            }

            let normalized = Self.downscaleIcon(finalImage, targetPixels: 128)
            self.memoryCache.setObject(normalized, forKey: cacheKey as NSString)
            if let png = normalized.pngData() {
                try? png.write(to: self.diskURL(forCacheKey: cacheKey), options: .atomic)
            }

            DispatchQueue.main.async {
                self.revision &+= 1
            }
        }
    }

    public func cachedDiskIconCount() -> Int {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: diskDirectory.path)) ?? []
        return files.filter { $0.hasSuffix(".png") }.count
    }

    public func clearAllCachedIcons() {
        memoryCache.removeAllObjects()
        stateLock.lock()
        failedKeys.removeAll()
        apkPathMap.removeAll()
        stateLock.unlock()
        if let files = try? FileManager.default.contentsOfDirectory(at: diskDirectory, includingPropertiesForKeys: nil) {
            for url in files {
                try? FileManager.default.removeItem(at: url)
            }
        }
        DispatchQueue.main.async {
            self.revision &+= 1
        }
    }

    private func diskURL(forCacheKey cacheKey: String) -> URL {
        let safe = cacheKey.replacingOccurrences(of: "/", with: "_")
        return diskDirectory.appendingPathComponent("\(safe).png")
    }

    // MARK: - Remote ADB `shell: ... | base64` Range Fetch Pipeline

    private static func resolveAllAPKPaths(packageName: String, userId: Int, serial: String, listenPort: Int) -> [String] {
        let cmd = userId > 0
            ? "pm path --user \(userId) \(packageName) 2>/dev/null || pm path \(packageName) 2>/dev/null"
            : "pm path \(packageName) 2>/dev/null"
        guard let text = runShellText(serial: serial, listenPort: listenPort, command: cmd, maxBytes: 8192) else {
            return []
        }
        var paths: [String] = []
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("package:") {
                let path = String(trimmed.dropFirst("package:".count)).trimmingCharacters(in: .whitespaces)
                if path.hasSuffix(".apk") {
                    paths.append(path)
                }
            }
        }
        // Prioritize base.apk, then xxxhdpi/xxhdpi split APKs
        return paths.sorted { lhs, rhs in
            let lBase = lhs.hasSuffix("base.apk")
            let rBase = rhs.hasSuffix("base.apk")
            if lBase != rBase { return lBase }
            let lDpi = lhs.contains("xxxhdpi") || lhs.contains("xxhdpi") || lhs.contains("xhdpi")
            let rDpi = rhs.contains("xxxhdpi") || rhs.contains("xxhdpi") || rhs.contains("xhdpi")
            if lDpi != rDpi { return lDpi }
            return lhs < rhs
        }
    }

    private struct APKExtractionAttempt {
        let image: UIImage?
        let iconResIDs: [UInt32]
        let arscData: Data?
    }

    private static func extractIconImage(
        fromRemoteAPK apkPath: String,
        externalIconResIDs: [UInt32],
        externalARSC: Data?,
        serial: String,
        listenPort: Int
    ) -> APKExtractionAttempt {
        let quotedPath = "'\(apkPath.replacingOccurrences(of: "'", with: "'\\''"))'"

        // 1. Get APK file size in bytes
        guard let sizeText = runShellText(
            serial: serial,
            listenPort: listenPort,
            command: "stat -c %s \(quotedPath) 2>/dev/null || wc -c < \(quotedPath) 2>/dev/null",
            maxBytes: 256
        ) else {
            return APKExtractionAttempt(image: nil, iconResIDs: externalIconResIDs, arscData: externalARSC)
        }
        let digits = sizeText.components(separatedBy: CharacterSet.decimalDigits.inverted).first { !$0.isEmpty }
        guard let fileSize = digits.flatMap(UInt64.init), fileSize > 256 else {
            return APKExtractionAttempt(image: nil, iconResIDs: externalIconResIDs, arscData: externalARSC)
        }

        // 2. Read last 64 KB (EOCD + Central Directory) via 100%-compatible `shell:dd | base64`
        let tailLen = min(fileSize, 65_536)
        let tailStart = fileSize - tailLen
        guard let tailData = readRemoteFileRange(
            quotedPath: quotedPath,
            offset: tailStart,
            length: Int(tailLen),
            useGzip: false,
            serial: serial,
            listenPort: listenPort
        ),
        let eocd = APKZIPParser.parseEOCD(from: tailData) else {
            return APKExtractionAttempt(image: nil, iconResIDs: externalIconResIDs, arscData: externalARSC)
        }

        // 3. Parse Central Directory
        let cdOffset = UInt64(eocd.centralDirectoryOffset)
        let cdSize = Int(eocd.centralDirectorySize)
        guard cdSize > 0 && cdSize <= 8 * 1024 * 1024 else {
            return APKExtractionAttempt(image: nil, iconResIDs: externalIconResIDs, arscData: externalARSC)
        }

        let cdData: Data
        if cdOffset >= tailStart && (cdOffset - tailStart) + UInt64(cdSize) <= UInt64(tailData.count) {
            let start = Int(cdOffset - tailStart)
            cdData = tailData.subdata(in: start..<(start + cdSize))
        } else {
            guard let fetched = readRemoteFileRange(
                quotedPath: quotedPath,
                offset: cdOffset,
                length: cdSize,
                useGzip: cdSize > 96_000,
                serial: serial,
                listenPort: listenPort
            ) else {
                return APKExtractionAttempt(image: nil, iconResIDs: externalIconResIDs, arscData: externalARSC)
            }
            cdData = fetched
        }

        let entries = APKZIPParser.parseCentralDirectory(from: cdData)
        guard !entries.isEmpty else {
            return APKExtractionAttempt(image: nil, iconResIDs: externalIconResIDs, arscData: externalARSC)
        }
        let entryMap = Dictionary(entries.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })

        // 4. Tier 1: Fast heuristic launcher icon match
        let heuristicCandidates = APKIconSelector.selectBestHeuristicIconEntries(from: entries, limit: 4)
        for candidate in heuristicCandidates {
            if let img = fetchAndDecodeImage(entry: candidate, quotedPath: quotedPath, serial: serial, listenPort: listenPort) {
                return APKExtractionAttempt(image: img, iconResIDs: externalIconResIDs, arscData: externalARSC)
            }
        }

        // 5. Tier 2: Binary AndroidManifest.xml (AXML) + resources.arsc exact lookup (obfuscated & Adaptive Icon APKs)
        var iconIDs = externalIconResIDs
        if iconIDs.isEmpty,
           let manifestEntry = entryMap["AndroidManifest.xml"],
           manifestEntry.uncompressedSize <= 2 * 1024 * 1024,
           let manifestData = fetchAndDecompressEntry(manifestEntry, quotedPath: quotedPath, serial: serial, listenPort: listenPort) {
            iconIDs = APKIconSelector.parseApplicationIconResourceIDs(fromBinaryManifest: manifestData)
        }

        var arscData = externalARSC
        if !iconIDs.isEmpty {
            if arscData == nil,
               let arscEntry = entryMap["resources.arsc"],
               arscEntry.compressedSize <= 32 * 1024 * 1024 {
                arscData = fetchAndDecompressEntry(
                    arscEntry,
                    quotedPath: quotedPath,
                    useGzip: arscEntry.compressionMethod == 0 && arscEntry.compressedSize > 128_000,
                    serial: serial,
                    listenPort: listenPort
                )
            }

            if let arscData {
                let paths = APKIconSelector.resolveResourceFilePaths(forResourceIDs: iconIDs, inResourcesARSC: arscData)
                for path in paths {
                    guard let entry = entryMap[path] else { continue }
                    let lower = path.lowercased()
                    if lower.hasSuffix(".png") || lower.hasSuffix(".webp") {
                        if let img = fetchAndDecodeImage(entry: entry, quotedPath: quotedPath, serial: serial, listenPort: listenPort) {
                            return APKExtractionAttempt(image: img, iconResIDs: iconIDs, arscData: arscData)
                        }
                    } else if lower.hasSuffix(".xml"),
                              entry.uncompressedSize <= 64 * 1024,
                              let adaptiveXML = fetchAndDecompressEntry(entry, quotedPath: quotedPath, serial: serial, listenPort: listenPort) {
                        let fgIDs = APKIconSelector.parseApplicationIconResourceIDs(fromBinaryManifest: adaptiveXML)
                        let fgPaths = APKIconSelector.resolveResourceFilePaths(forResourceIDs: fgIDs, inResourcesARSC: arscData)
                        for fgPath in fgPaths {
                            let fgLower = fgPath.lowercased()
                            guard fgLower.hasSuffix(".png") || fgLower.hasSuffix(".webp"),
                                  let fgEntry = entryMap[fgPath] else { continue }
                            if let img = fetchAndDecodeImage(entry: fgEntry, quotedPath: quotedPath, serial: serial, listenPort: listenPort) {
                                return APKExtractionAttempt(image: img, iconResIDs: iconIDs, arscData: arscData)
                            }
                        }
                    }
                }
            }
        }

        return APKExtractionAttempt(image: nil, iconResIDs: iconIDs, arscData: arscData)
    }

    private static func fetchAndDecodeImage(
        entry: APKZIPEntry,
        quotedPath: String,
        serial: String,
        listenPort: Int
    ) -> UIImage? {
        guard let raw = fetchAndDecompressEntry(entry, quotedPath: quotedPath, serial: serial, listenPort: listenPort),
              let image = UIImage(data: raw),
              image.size.width >= 24 && image.size.height >= 24 else {
            return nil
        }
        return image
    }

    private static func fetchAndDecompressEntry(
        _ entry: APKZIPEntry,
        quotedPath: String,
        useGzip: Bool = false,
        serial: String,
        listenPort: Int
    ) -> Data? {
        let fetchLen = 30 + entry.name.utf8.count + 512 + Int(entry.compressedSize)
        guard let slice = readRemoteFileRange(
            quotedPath: quotedPath,
            offset: UInt64(entry.localHeaderOffset),
            length: fetchLen,
            useGzip: useGzip,
            serial: serial,
            listenPort: listenPort
        ) else {
            return nil
        }
        return APKZIPParser.extractEntryPayload(fromLocalHeaderSlice: slice, entry: entry)
    }

    /// Reads an exact byte slice from a remote APK using 4 KB-aligned `dd` piped through `base64`
    /// over standard ADB `shell:` — 100% immune to PTY `\r\n` mangling and compatible with every
    /// Android 8–16 device & adb-mobile version.
    private static func readRemoteFileRange(
        quotedPath: String,
        offset: UInt64,
        length: Int,
        useGzip: Bool,
        serial: String,
        listenPort: Int
    ) -> Data? {
        guard length > 0 else { return Data() }
        let blockSize: UInt64 = 4096
        let startBlock = offset / blockSize
        let leadTrim = Int(offset % blockSize)
        let totalNeeded = leadTrim + length
        let blockCount = (UInt64(totalNeeded) + blockSize - 1) / blockSize

        let cmd: String
        if useGzip {
            cmd = "dd if=\(quotedPath) bs=\(blockSize) skip=\(startBlock) count=\(blockCount) 2>/dev/null | (gzip -1 -c 2>/dev/null || cat) | base64"
        } else {
            cmd = "dd if=\(quotedPath) bs=\(blockSize) skip=\(startBlock) count=\(blockCount) 2>/dev/null | base64"
        }

        let maxBase64Bytes = Int(Double(totalNeeded) * 1.45) + 65_536
        guard let b64Text = runShellText(
            serial: serial,
            listenPort: listenPort,
            command: cmd,
            maxBytes: min(maxBase64Bytes, 48 * 1024 * 1024),
            timeoutSeconds: useGzip ? 14.0 : 8.0
        ),
        let decoded = Data(base64Encoded: b64Text, options: .ignoreUnknownCharacters) else {
            return nil
        }

        let raw: Data
        if useGzip {
            guard let inflated = APKZIPParser.gunzipIfNeeded(decoded, expectedSize: totalNeeded) else {
                return nil
            }
            raw = inflated
        } else {
            raw = decoded
        }

        guard raw.count > leadTrim else { return nil }
        let end = min(raw.count, leadTrim + length)
        return raw.subdata(in: leadTrim..<end)
    }

    private static func runShellText(
        serial: String,
        listenPort: Int,
        command: String,
        maxBytes: Int,
        timeoutSeconds: Double = 6.0
    ) -> String? {
        guard let sock = try? ADBPOSIXSocket.connectLocalADB(port: listenPort, timeoutSeconds: timeoutSeconds) else {
            return nil
        }
        defer { sock.close() }
        do {
            try sock.switchTransport(serial: serial)
            try sock.sendADBRequest("shell:\(command)")
            var out = Data()
            while let chunk = sock.readChunk(maxBytes: 16_384) {
                out.append(chunk)
                if out.count >= maxBytes { break }
            }
            return String(decoding: out, as: UTF8.self)
        } catch {
            return nil
        }
    }

    private static func downscaleIcon(_ image: UIImage, targetPixels: CGFloat) -> UIImage {
        let maxSide = max(image.size.width * image.scale, image.size.height * image.scale)
        guard maxSide > targetPixels else { return image }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: targetPixels, height: targetPixels), format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(x: 0, y: 0, width: targetPixels, height: targetPixels))
        }
    }
}
