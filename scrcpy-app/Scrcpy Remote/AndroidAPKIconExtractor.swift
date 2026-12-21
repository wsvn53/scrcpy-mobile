//
//  AndroidAPKIconExtractor.swift
//  Scrcpy Remote
//
//  Zero-root, zero-APK-download Android app icon extractor over independent ADB sockets:
//  - Reads ONLY the APK's ZIP End-Of-Central-Directory & Central Directory (~64 KB) via
//    4 KB-aligned `dd` reads over `ADBPOSIXSocket`.
//  - Selects the crispest launcher icon PNG/WebP via two-tier resolution:
//      1. Fast heuristic scoring on standard `res/mipmap-*` & `res/drawable-*` paths.
//      2. Binary AndroidManifest.xml (AXML) + `resources.arsc` resource-ID resolution for
//         obfuscated APKs (e.g. WeChat / Taobao / Bilibili) & adaptive icon foregrounds.
//  - Fetches ONLY the icon entry's compressed bytes (typically 3–25 KB), decompresses
//    with Apple's native `Compression` framework (`COMPRESSION_ZLIB`), decodes PNG/WebP
//    via `UIImage`, downscales to 128×128, and caches permanently on disk.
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
    private static let eocdSignature: UInt32 = 0x06054B50
    private static let cdHeaderSignature: UInt32 = 0x02014B50
    private static let localHeaderSignature: UInt32 = 0x04034B50

    /// Locates the ZIP End-of-Central-Directory record in a trailing slice of an APK.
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

    /// Parses all entries from a ZIP Central Directory byte buffer.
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

    /// Extracts and decompresses a single ZIP entry given the raw bytes starting at `entry.localHeaderOffset`.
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
        case 0: // Stored (uncompressed)
            return payloadSlice
        case 8: // Raw DEFLATE
            return inflateRawDeflate(payloadSlice, expectedSize: Int(entry.uncompressedSize))
        default:
            return nil
        }
    }

    public static func inflateRawDeflate(_ compressed: Data, expectedSize: Int) -> Data? {
        guard !compressed.isEmpty else { return Data() }
        let safeOutSize = max(expectedSize, compressed.count * 4, 4096)
        // Guard against malformed huge allocations (> 16 MB)
        guard safeOutSize <= 16 * 1024 * 1024 else { return nil }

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
    /// Scores standard APK image entries to find the sharpest launcher icon PNG/WebP
    /// without needing to read a multi-megabyte `resources.arsc`.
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

            // Reject obvious non-launcher assets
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

            // Exact & strong launcher icon filename matches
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

            // Directory / density preference (higher density = crisper icon on iPad Retina)
            if lower.contains("xxxhdpi") { score += 50 }
            else if lower.contains("xxhdpi") { score += 45 }
            else if lower.contains("xhdpi") { score += 35 }
            else if lower.contains("hdpi") && !lower.contains("mdpi") { score += 25 }
            else if lower.contains("anydpi") || lower.contains("nodpi") { score += 30 }
            else if lower.contains("mdpi") { score += 12 }
            else if lower.contains("ldpi") { score += 5 }

            if lower.contains("mipmap") { score += 20 }
            if stem.contains("round") { score += 4 }

            // Mild preference for realistic icon byte sizes (2 KB - 90 KB)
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

    /// Extracts `<application android:icon="@0x7fXXXXXX">` (and `roundIcon`) resource IDs
    /// directly from Android's compiled binary `AndroidManifest.xml` (AXML format).
    public static func parseApplicationIconResourceIDs(fromBinaryManifest data: Data) -> [UInt32] {
        let bytes = [UInt8](data)
        let count = bytes.count
        guard count >= 8 else { return [] }
        // RES_XML_TYPE = 0x0003
        guard APKZIPParser.readUInt16LE(bytes, 0) == 0x0003 else { return [] }

        var stringPool: [String] = []
        var iconResIDs: [UInt32] = []
        var roundIconResIDs: [UInt32] = []

        var offset = Int(APKZIPParser.readUInt16LE(bytes, 2))
        while offset + 8 <= count {
            let chunkType = APKZIPParser.readUInt16LE(bytes, offset)
            let headerSize = Int(APKZIPParser.readUInt16LE(bytes, offset + 2))
            let chunkSize = Int(APKZIPParser.readUInt32LE(bytes, offset + 4))
            guard chunkSize >= 8, offset + chunkSize <= count else { break }

            if chunkType == 0x0001 { // RES_STRING_POOL_TYPE
                stringPool = parseStringPool(bytes: bytes, chunkStart: offset, chunkSize: chunkSize)
            } else if chunkType == 0x0102 { // RES_XML_START_ELEMENT_TYPE
                guard offset + headerSize + 20 <= offset + chunkSize else {
                    offset += chunkSize
                    continue
                }
                let nameIdx = Int(Int32(bitPattern: APKZIPParser.readUInt32LE(bytes, offset + headerSize + 4)))
                let attrStart = Int(APKZIPParser.readUInt16LE(bytes, offset + headerSize + 8))
                let attrSize = Int(APKZIPParser.readUInt16LE(bytes, offset + headerSize + 10))
                let attrCount = Int(APKZIPParser.readUInt16LE(bytes, offset + headerSize + 12))

                let tagName = (nameIdx >= 0 && nameIdx < stringPool.count) ? stringPool[nameIdx] : ""
                if tagName == "application" || tagName == "foreground" {
                    let baseAttr = offset + headerSize + attrStart
                    for a in 0..<attrCount {
                        let pos = baseAttr + a * attrSize
                        guard pos + 20 <= offset + chunkSize else { break }
                        let attrNameIdx = Int(Int32(bitPattern: APKZIPParser.readUInt32LE(bytes, pos + 4)))
                        let valType = bytes[pos + 15]
                        let valData = APKZIPParser.readUInt32LE(bytes, pos + 16)
                        let attrName = (attrNameIdx >= 0 && attrNameIdx < stringPool.count) ? stringPool[attrNameIdx] : ""
                        // TYPE_REFERENCE = 0x01
                        if valType == 0x01 && valData != 0 {
                            if attrName == "icon" || attrName == "drawable" {
                                iconResIDs.append(valData)
                            } else if attrName == "roundIcon" {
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

    /// Scans a compiled `resources.arsc` buffer for file paths (`.png`, `.webp`, `.xml`) matching
    /// any of the requested resource IDs (e.g. `0x7f0e0001`).
    public static func resolveResourceFilePaths(
        forResourceIDs targetIDs: [UInt32],
        inResourcesARSC data: Data
    ) -> [String] {
        guard !targetIDs.isEmpty else { return [] }
        let targetSet = Set(targetIDs)
        let bytes = [UInt8](data)
        let count = bytes.count
        guard count >= 12 else { return [] }
        // RES_TABLE_TYPE = 0x0002
        guard APKZIPParser.readUInt16LE(bytes, 0) == 0x0002 else { return [] }

        var globalStrings: [String] = []
        var matchedPaths: [String] = []

        var offset = Int(APKZIPParser.readUInt16LE(bytes, 2))
        while offset + 8 <= count {
            let chunkType = APKZIPParser.readUInt16LE(bytes, offset)
            let chunkSize = Int(APKZIPParser.readUInt32LE(bytes, offset + 4))
            guard chunkSize >= 8, offset + chunkSize <= count else { break }

            if chunkType == 0x0001 { // Global string pool
                globalStrings = parseStringPool(bytes: bytes, chunkStart: offset, chunkSize: chunkSize)
            } else if chunkType == 0x0200 { // RES_TABLE_PACKAGE_TYPE
                let pkgHeaderSize = Int(APKZIPParser.readUInt16LE(bytes, offset + 2))
                let packageId = APKZIPParser.readUInt32LE(bytes, offset + 8)
                var sub = offset + pkgHeaderSize
                let pkgEnd = offset + chunkSize

                while sub + 8 <= pkgEnd {
                    let subType = APKZIPParser.readUInt16LE(bytes, sub)
                    let subHeaderSize = Int(APKZIPParser.readUInt16LE(bytes, sub + 2))
                    let subSize = Int(APKZIPParser.readUInt32LE(bytes, sub + 4))
                    guard subSize >= 8, sub + subSize <= pkgEnd else { break }

                    if subType == 0x0201 { // RES_TABLE_TYPE_TYPE
                        let typeId = UInt32(bytes[sub + 8])
                        let entryCount = Int(APKZIPParser.readUInt32LE(bytes, sub + 12))
                        let entriesStart = Int(APKZIPParser.readUInt32LE(bytes, sub + 16))
                        let flags = bytes[sub + 9]
                        let isSparse = (flags & 0x01) != 0
                        let isOffset16 = (flags & 0x02) != 0

                        // Check if any target ID belongs to this package & typeId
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
                                guard entryAbs + 16 <= sub + subSize else { continue }
                                let entrySize = Int(APKZIPParser.readUInt16LE(bytes, entryAbs))
                                let entryFlags = APKZIPParser.readUInt16LE(bytes, entryAbs + 2)
                                guard (entryFlags & 0x0001) == 0 else { continue } // skip complex bag entries

                                let valuePos = entryAbs + entrySize
                                guard valuePos + 8 <= sub + subSize else { continue }
                                let valType = bytes[valuePos + 3]
                                let valData = Int(APKZIPParser.readUInt32LE(bytes, valuePos + 4))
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

        // Prefer high-density raster paths (.png / .webp) first, then .xml (for adaptive icon resolution)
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

    private static func parseStringPool(bytes: [UInt8], chunkStart: Int, chunkSize: Int) -> [String] {
        guard chunkStart + 28 <= bytes.count else { return [] }
        let stringCount = Int(APKZIPParser.readUInt32LE(bytes, chunkStart + 8))
        let flags = APKZIPParser.readUInt32LE(bytes, chunkStart + 16)
        let stringsStart = Int(APKZIPParser.readUInt32LE(bytes, chunkStart + 20))
        let isUTF8 = (flags & (1 << 8)) != 0
        guard stringCount > 0 && stringCount < 200_000 else { return [] }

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
                // Skip UTF-16 char count varint (1 or 2 bytes)
                if (bytes[p] & 0x80) != 0 { p += 2 } else { p += 1 }
                guard p < chunkEnd else { result.append(""); continue }
                // Read UTF-8 byte length varint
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

// MARK: - 3. Live Disk + Memory Icon Cache & Remote Extractor

public final class AndroidAppIconCache: ObservableObject {
    public static let shared = AndroidAppIconCache()

    @Published public private(set) var revision: Int = 0

    private let memoryCache = NSCache<NSString, UIImage>()
    private let diskDirectory: URL
    private let stateLock = NSLock()
    private var inFlightPackages = Set<String>()
    private var failedPackages = Set<String>()
    private var apkPathMap: [String: String] = [:] // "serial|pkg" -> "/data/app/.../base.apk"
    private let fetchSemaphore = DispatchSemaphore(value: 4)
    private let fetchQueue = DispatchQueue(label: "com.scrcpy.remote.icon.fetch", qos: .userInitiated, attributes: .concurrent)

    private init() {
        memoryCache.countLimit = 300
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        diskDirectory = caches.appendingPathComponent("AndroidAppIcons", isDirectory: true)
        try? FileManager.default.createDirectory(at: diskDirectory, withIntermediateDirectories: true)
    }

    public func cachedIcon(forPackage packageName: String) -> UIImage? {
        let key = packageName as NSString
        if let mem = memoryCache.object(forKey: key) {
            return mem
        }
        let fileURL = diskURL(forPackage: packageName)
        if let data = try? Data(contentsOf: fileURL),
           let img = UIImage(data: data) {
            memoryCache.setObject(img, forKey: key)
            return img
        }
        return nil
    }

    public func registerAPKPaths(_ map: [String: String], forSerial serial: String) {
        stateLock.lock()
        for (pkg, path) in map {
            apkPathMap["\(serial)|\(pkg)"] = path
        }
        stateLock.unlock()
    }

    public func requestIconIfNeeded(packageName: String, userId: Int, serial: String) {
        guard !packageName.isEmpty, !serial.isEmpty else { return }
        if cachedIcon(forPackage: packageName) != nil {
            return
        }

        stateLock.lock()
        if inFlightPackages.contains(packageName) || failedPackages.contains(packageName) {
            stateLock.unlock()
            return
        }
        inFlightPackages.insert(packageName)
        let knownPath = apkPathMap["\(serial)|\(packageName)"]
        stateLock.unlock()

        fetchQueue.async { [weak self] in
            guard let self else { return }
            self.fetchSemaphore.wait()
            defer {
                self.fetchSemaphore.signal()
                self.stateLock.lock()
                self.inFlightPackages.remove(packageName)
                self.stateLock.unlock()
            }

            let listenPort = Int(ADBClient.shared().listenPort)
            guard listenPort > 0 else { return }

            let apkPath: String?
            if let knownPath, !knownPath.isEmpty {
                apkPath = knownPath
            } else {
                apkPath = Self.resolveAPKPath(packageName: packageName, userId: userId, serial: serial, listenPort: listenPort)
            }

            guard let apkPath, !apkPath.isEmpty,
                  let extracted = Self.extractIconImage(fromRemoteAPK: apkPath, serial: serial, listenPort: listenPort) else {
                self.stateLock.lock()
                self.failedPackages.insert(packageName)
                self.stateLock.unlock()
                return
            }

            let normalized = Self.downscaleIcon(extracted, targetPixels: 128)
            self.memoryCache.setObject(normalized, forKey: packageName as NSString)
            if let png = normalized.pngData() {
                try? png.write(to: self.diskURL(forPackage: packageName), options: .atomic)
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
        failedPackages.removeAll()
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

    private func diskURL(forPackage packageName: String) -> URL {
        let safe = packageName.replacingOccurrences(of: "/", with: "_")
        return diskDirectory.appendingPathComponent("\(safe).png")
    }

    // MARK: - Remote ADB Range Fetch Pipeline

    private static func resolveAPKPath(packageName: String, userId: Int, serial: String, listenPort: Int) -> String? {
        let cmd = userId > 0
            ? "pm path --user \(userId) \(packageName) 2>/dev/null || pm path \(packageName) 2>/dev/null"
            : "pm path \(packageName) 2>/dev/null"
        guard let out = runShellBytes(serial: serial, listenPort: listenPort, command: cmd, maxBytes: 4096) else {
            return nil
        }
        let text = String(decoding: out, as: UTF8.self)
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("package:") {
                let path = String(trimmed.dropFirst("package:".count)).trimmingCharacters(in: .whitespaces)
                if path.hasSuffix("base.apk") || path.hasSuffix(".apk") {
                    return path
                }
            }
        }
        return nil
    }

    private static func extractIconImage(fromRemoteAPK apkPath: String, serial: String, listenPort: Int) -> UIImage? {
        let quotedPath = "'\(apkPath.replacingOccurrences(of: "'", with: "'\\''"))'"

        // 1. Get APK total size in bytes
        guard let sizeData = runShellBytes(
            serial: serial,
            listenPort: listenPort,
            command: "stat -c %s \(quotedPath) 2>/dev/null || wc -c < \(quotedPath) 2>/dev/null",
            maxBytes: 256
        ) else { return nil }
        let sizeText = String(decoding: sizeData, as: UTF8.self)
            .components(separatedBy: CharacterSet.decimalDigits.inverted)
            .first { !$0.isEmpty }
        guard let fileSize = sizeText.flatMap(UInt64.init), fileSize > 256 else { return nil }

        // 2. Read last 64 KB to locate ZIP EOCD & Central Directory
        let tailLen = min(fileSize, 65_536)
        let tailStart = fileSize - tailLen
        guard let tailData = readRemoteFileRange(
            quotedPath: quotedPath,
            offset: tailStart,
            length: Int(tailLen),
            serial: serial,
            listenPort: listenPort
        ),
        let eocd = APKZIPParser.parseEOCD(from: tailData) else {
            return nil
        }

        // 3. Parse Central Directory (reuse tailData if already inside it, otherwise fetch exact CD range)
        let cdOffset = UInt64(eocd.centralDirectoryOffset)
        let cdSize = Int(eocd.centralDirectorySize)
        guard cdSize > 0 && cdSize <= 6 * 1024 * 1024 else { return nil }

        let cdData: Data
        if cdOffset >= tailStart && (cdOffset - tailStart) + UInt64(cdSize) <= UInt64(tailData.count) {
            let start = Int(cdOffset - tailStart)
            cdData = tailData.subdata(in: start..<(start + cdSize))
        } else {
            guard let fetched = readRemoteFileRange(
                quotedPath: quotedPath,
                offset: cdOffset,
                length: cdSize,
                serial: serial,
                listenPort: listenPort
            ) else { return nil }
            cdData = fetched
        }

        let entries = APKZIPParser.parseCentralDirectory(from: cdData)
        guard !entries.isEmpty else { return nil }
        let entryMap = Dictionary(entries.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })

        // 4. Tier 1: Fast heuristic icon extraction (0 extra overhead for 90%+ apps)
        let heuristicCandidates = APKIconSelector.selectBestHeuristicIconEntries(from: entries, limit: 4)
        for candidate in heuristicCandidates {
            if let img = fetchAndDecodeImage(entry: candidate, quotedPath: quotedPath, serial: serial, listenPort: listenPort) {
                return img
            }
        }

        // 5. Tier 2: Binary AndroidManifest.xml (AXML) + resources.arsc exact lookup (obfuscated APKs like WeChat)
        if let manifestEntry = entryMap["AndroidManifest.xml"],
           manifestEntry.uncompressedSize <= 2 * 1024 * 1024,
           let manifestData = fetchAndDecompressEntry(manifestEntry, quotedPath: quotedPath, serial: serial, listenPort: listenPort) {
            let iconIDs = APKIconSelector.parseApplicationIconResourceIDs(fromBinaryManifest: manifestData)
            if !iconIDs.isEmpty,
               let arscEntry = entryMap["resources.arsc"],
               arscEntry.compressedSize <= 6 * 1024 * 1024,
               let arscData = fetchAndDecompressEntry(arscEntry, quotedPath: quotedPath, serial: serial, listenPort: listenPort) {
                let paths = APKIconSelector.resolveResourceFilePaths(forResourceIDs: iconIDs, inResourcesARSC: arscData)
                for path in paths {
                    guard let entry = entryMap[path] else { continue }
                    let lower = path.lowercased()
                    if lower.hasSuffix(".png") || lower.hasSuffix(".webp") {
                        if let img = fetchAndDecodeImage(entry: entry, quotedPath: quotedPath, serial: serial, listenPort: listenPort) {
                            return img
                        }
                    } else if lower.hasSuffix(".xml"),
                              entry.uncompressedSize <= 64 * 1024,
                              let adaptiveXML = fetchAndDecompressEntry(entry, quotedPath: quotedPath, serial: serial, listenPort: listenPort) {
                        // Adaptive icon XML -> resolve `<foreground android:drawable="@0x7f..."/>`
                        let fgIDs = APKIconSelector.parseApplicationIconResourceIDs(fromBinaryManifest: adaptiveXML)
                        let fgPaths = APKIconSelector.resolveResourceFilePaths(forResourceIDs: fgIDs, inResourcesARSC: arscData)
                        for fgPath in fgPaths {
                            let fgLower = fgPath.lowercased()
                            guard fgLower.hasSuffix(".png") || fgLower.hasSuffix(".webp"),
                                  let fgEntry = entryMap[fgPath] else { continue }
                            if let img = fetchAndDecodeImage(entry: fgEntry, quotedPath: quotedPath, serial: serial, listenPort: listenPort) {
                                return img
                            }
                        }
                    }
                }
            }
        }

        return nil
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
        serial: String,
        listenPort: Int
    ) -> Data? {
        // Local file header is 30 bytes + filename + small extra field (usually <= 512 bytes)
        let fetchLen = 30 + entry.name.utf8.count + 512 + Int(entry.compressedSize)
        guard let slice = readRemoteFileRange(
            quotedPath: quotedPath,
            offset: UInt64(entry.localHeaderOffset),
            length: fetchLen,
            serial: serial,
            listenPort: listenPort
        ) else {
            return nil
        }
        return APKZIPParser.extractEntryPayload(fromLocalHeaderSlice: slice, entry: entry)
    }

    /// Reads an exact byte slice from a remote file using 4 KB-aligned `dd` blocks (50x faster than `bs=1`)
    /// via `exec:` service (raw binary stdout without PTY CRLF mangling!).
    private static func readRemoteFileRange(
        quotedPath: String,
        offset: UInt64,
        length: Int,
        serial: String,
        listenPort: Int
    ) -> Data? {
        guard length > 0 else { return Data() }
        let blockSize: UInt64 = 4096
        let startBlock = offset / blockSize
        let leadTrim = Int(offset % blockSize)
        let totalNeeded = leadTrim + length
        let blockCount = (UInt64(totalNeeded) + blockSize - 1) / blockSize

        let cmd = "dd if=\(quotedPath) bs=\(blockSize) skip=\(startBlock) count=\(blockCount) 2>/dev/null"
        guard let raw = runExecBinary(serial: serial, listenPort: listenPort, command: cmd, maxBytes: totalNeeded + 8192),
              raw.count > leadTrim else {
            return nil
        }
        let end = min(raw.count, leadTrim + length)
        return raw.subdata(in: leadTrim..<end)
    }

    /// Uses ADB `exec:` service (raw binary stream, NEVER converts `\n` to `\r\n` like `shell:` PTY!).
    private static func runExecBinary(
        serial: String,
        listenPort: Int,
        command: String,
        maxBytes: Int
    ) -> Data? {
        guard let sock = try? ADBPOSIXSocket.connectLocalADB(port: listenPort, timeoutSeconds: 6.0) else {
            return nil
        }
        defer { sock.close() }
        do {
            try sock.switchTransport(serial: serial)
            try sock.sendADBRequest("exec:\(command)")
            var out = Data()
            while let chunk = sock.readChunk(maxBytes: 16_384) {
                out.append(chunk)
                if out.count >= maxBytes { break }
            }
            return out
        } catch {
            return nil
        }
    }

    private static func runShellBytes(
        serial: String,
        listenPort: Int,
        command: String,
        maxBytes: Int
    ) -> Data? {
        guard let sock = try? ADBPOSIXSocket.connectLocalADB(port: listenPort, timeoutSeconds: 5.0) else {
            return nil
        }
        defer { sock.close() }
        do {
            try sock.switchTransport(serial: serial)
            try sock.sendADBRequest("shell:\(command)")
            var out = Data()
            while let chunk = sock.readChunk(maxBytes: 4096) {
                out.append(chunk)
                if out.count >= maxBytes { break }
            }
            return out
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
