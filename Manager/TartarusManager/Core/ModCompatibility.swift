import Foundation

enum ModCompatibility: Codable, Sendable, Equatable {
    case nativeProvided
    case managerNotNeeded
    case nativeShim
    case compatible
    case incompatibleWindows([String])
    case unverified
}

enum ModCompatibilityInspector {
    static let windowsBinaryExtensions: Set<String> = [
        "dll", "exe", "bat", "cmd", "ps1", "msi", "sys",
    ]
    static let nativeLoaderPackages: Set<String> = [
        "hell2modding-hell2modding",
        "returnofmodding-returnofmodding",
    ]
    static let managerPackages: Set<String> = [
        "ebkr-r2modman",
    ]
    static let nativeShimmedPackages: Set<String> = [
        "zerp-melskin",
        "zerp-melskinhelper",
    ]

    private static let maxDisplayedBinaries = 10

    static func immediateClassification(for fullName: String) -> ModCompatibility? {
        let key = fullName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if nativeLoaderPackages.contains(key) {
            return .nativeProvided
        }
        if managerPackages.contains(key) {
            return .managerNotNeeded
        }
        if nativeShimmedPackages.contains(key) {
            return .nativeShim
        }
        return nil
    }

    static func classify(filePaths: [String], packageFullName: String? = nil) -> ModCompatibility {
        if let packageFullName, let known = immediateClassification(for: packageFullName) {
            return known
        }

        var unique: Set<String> = []
        for path in filePaths where !path.hasSuffix("/") {
            let ext = (path as NSString).pathExtension.lowercased()
            if windowsBinaryExtensions.contains(ext) {
                unique.insert(path)
            }
        }

        guard !unique.isEmpty else {
            return .compatible
        }

        let sorted = unique.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        return .incompatibleWindows(Array(sorted.prefix(maxDisplayedBinaries)))
    }

    static func scanDirectoryForWindowsBinaries(at directory: URL) -> [String] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path),
              let enumerator = fm.enumerator(
                  at: directory,
                  includingPropertiesForKeys: [.isRegularFileKey],
                  options: [.skipsHiddenFiles]
              ) else {
            return []
        }

        let basePath = directory.standardizedFileURL.path
        var matches: Set<String> = []

        for case let fileURL as URL in enumerator {
            let isRegular = (try? fileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            guard isRegular else { continue }
            let ext = fileURL.pathExtension.lowercased()
            guard windowsBinaryExtensions.contains(ext) else { continue }

            let filePath = fileURL.standardizedFileURL.path
            let relative: String
            if filePath.hasPrefix(basePath + "/") {
                relative = String(filePath.dropFirst(basePath.count + 1))
            } else {
                relative = fileURL.lastPathComponent
            }
            matches.insert(relative)
        }

        let sorted = matches.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        return Array(sorted.prefix(maxDisplayedBinaries))
    }

    static func parseEOCD(from tailData: Data) -> (eocdOffset: Int, cdSize: Int, cdOffset: Int)? {
        guard tailData.count >= 22 else { return nil }
        let minOffset = max(0, tailData.count - 65_557)
        var offset = tailData.count - 22

        while offset >= minOffset {
            if tailData[offset] == 0x50,
               tailData[offset + 1] == 0x4B,
               tailData[offset + 2] == 0x05,
               tailData[offset + 3] == 0x06 {
                let cdSize = readUInt32LE(tailData, at: offset + 12)
                let cdOffset = readUInt32LE(tailData, at: offset + 16)
                if cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF {
                    return nil
                }
                return (offset, Int(cdSize), Int(cdOffset))
            }
            offset -= 1
        }
        return nil
    }

    static func parseZipCentralDirectoryEntries(from tailData: Data) -> [String]? {
        guard let eocd = parseEOCD(from: tailData),
              eocd.cdSize > 0,
              eocd.eocdOffset >= eocd.cdSize else {
            return nil
        }
        let start = eocd.eocdOffset - eocd.cdSize
        return parseCentralDirectorySlice(tailData.subdata(in: start ..< eocd.eocdOffset))
    }

    static func readZipEntryNames(at zipURL: URL, maxCentralDirectoryBytes: Int = 32 * 1024 * 1024) -> [String]? {
        guard let handle = try? FileHandle(forReadingFrom: zipURL) else { return nil }
        defer { try? handle.close() }

        guard let fileSize = try? handle.seekToEnd(), fileSize >= 22 else { return nil }
        let tailLength = min(fileSize, 65_557)
        do {
            try handle.seek(toOffset: fileSize - tailLength)
            guard let tailData = try handle.read(upToCount: Int(tailLength)),
                  let eocd = parseEOCD(from: tailData),
                  eocd.cdSize > 0,
                  eocd.cdSize <= maxCentralDirectoryBytes,
                  UInt64(eocd.cdOffset) + UInt64(eocd.cdSize) <= fileSize else {
                return nil
            }
            try handle.seek(toOffset: UInt64(eocd.cdOffset))
            guard let cdData = try handle.read(upToCount: eocd.cdSize) else {
                return nil
            }
            return parseCentralDirectorySlice(cdData)
        } catch {
            return nil
        }
    }

    static func parseCentralDirectorySlice(_ cdData: Data) -> [String]? {
        var entries: [String] = []
        var pos = 0

        while pos + 46 <= cdData.count {
            guard cdData[pos] == 0x50,
                  cdData[pos + 1] == 0x4B,
                  cdData[pos + 2] == 0x01,
                  cdData[pos + 3] == 0x02 else {
                break
            }

            let fnLen = Int(readUInt16LE(cdData, at: pos + 28))
            let extraLen = Int(readUInt16LE(cdData, at: pos + 30))
            let commentLen = Int(readUInt16LE(cdData, at: pos + 32))
            let nextPos = pos + 46 + fnLen + extraLen + commentLen
            guard nextPos <= cdData.count else { break }

            let nameSlice = cdData.subdata(in: (pos + 46) ..< (pos + 46 + fnLen))
            entries.append(String(decoding: nameSlice, as: UTF8.self))
            pos = nextPos
        }

        return entries.isEmpty ? nil : entries
    }

    private static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }
}
