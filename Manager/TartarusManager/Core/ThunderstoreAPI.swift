import Foundation

enum ThunderstoreError: LocalizedError {
    case invalidURL(String)
    case httpError(Int)
    case emptyArchive
    case archiveTooLarge

    var errorDescription: String? {
        switch self {
        case let .invalidURL(url): return "Invalid URL: \(url)"
        case let .httpError(code): return "Thunderstore returned HTTP \(code)"
        case .emptyArchive: return "Downloaded archive was empty"
        case .archiveTooLarge: return "Downloaded archive exceeds maximum allowed size"
        }
    }
}

actor ThunderstoreAPI {
    private struct CacheMetadata: Codable {
        let etag: String?
        let fetchedAt: Date
    }

    private struct ReadmeResponse: Decodable {
        let markdown: String?
    }

    private static let indexEndpoint = URL(string: "https://thunderstore.io/c/hades-ii/api/v1/package/")!
    private static let cacheFreshnessInterval: TimeInterval = 15 * 60
    nonisolated static let maxArchiveBytes: Int64 = Int64(4) * 1024 * 1024 * 1024
    nonisolated static let nativeProvidedPackages: Set<String> = [
        "hell2modding-hell2modding",
        "returnofmodding-returnofmodding",
        "ebkr-r2modman",
    ]

    nonisolated static func validatedDownloadURL(from raw: String) -> URL? {
        guard let url = URL(string: raw),
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              host == "thunderstore.io" || host.hasSuffix(".thunderstore.io") else {
            return nil
        }
        return url
    }

    private let cacheDirectory: URL
    private let session: URLSession
    private var compatibilityMemoryCache: [String: ModCompatibility]?
    private var compatibilityCacheDirty = false

    init(
        cacheDirectory: URL = SystemCommand.appSupportDirectory.appendingPathComponent("Cache", isDirectory: true),
        session: URLSession = .shared
    ) {
        self.cacheDirectory = cacheDirectory
        self.session = session
    }

    private var indexCacheURL: URL {
        cacheDirectory.appendingPathComponent("packages.json")
    }

    private var metaCacheURL: URL {
        cacheDirectory.appendingPathComponent("packages.meta.json")
    }

    private var downloadsDirectory: URL {
        cacheDirectory.appendingPathComponent("Downloads", isDirectory: true)
    }

    private var compatibilityCacheURL: URL {
        cacheDirectory.appendingPathComponent("compatibility.json")
    }

    static func compatibilityKey(fullName: String, version: String) -> String {
        "\(fullName)@\(version)".lowercased()
    }

    func fetchPackages(forceRefresh: Bool = false) async throws -> [ThunderstorePackage] {
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)

        let existingMeta = loadMetadata()
        if !forceRefresh,
           let meta = existingMeta,
           Date().timeIntervalSince(meta.fetchedAt) < Self.cacheFreshnessInterval,
           let cached = loadCachedPackages() {
            return cached
        }

        var request = URLRequest(url: Self.indexEndpoint)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 20
        if !forceRefresh, let etag = existingMeta?.etag {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                if let cached = loadCachedPackages() { return cached }
                throw ThunderstoreError.httpError(-1)
            }

            if http.statusCode == 304, let cached = loadCachedPackages() {
                saveMetadata(CacheMetadata(etag: existingMeta?.etag, fetchedAt: Date()))
                return cached
            }

            guard (200 ..< 300).contains(http.statusCode) else {
                if let cached = loadCachedPackages() { return cached }
                throw ThunderstoreError.httpError(http.statusCode)
            }

            let decoded = try JSONDecoder().decode([ThunderstorePackage].self, from: data)
            try data.write(to: indexCacheURL, options: .atomic)
            let etag = http.value(forHTTPHeaderField: "ETag")
            saveMetadata(CacheMetadata(etag: etag, fetchedAt: Date()))
            return decoded
        } catch {
            if let cached = loadCachedPackages() {
                return cached
            }
            throw error
        }
    }

    func fetchReadme(owner: String, name: String, version: String) async -> String? {
        let escapedOwner = owner.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? owner
        let escapedName = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
        let escapedVersion = version.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? version
        let urlString = "https://thunderstore.io/api/experimental/package/\(escapedOwner)/\(escapedName)/\(escapedVersion)/readme/"
        guard let url = URL(string: urlString) else { return nil }

        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200 ..< 300).contains(http.statusCode),
              let payload = try? JSONDecoder().decode(ReadmeResponse.self, from: data) else {
            return nil
        }
        return payload.markdown
    }

    func downloadPackage(_ item: ResolvedInstallItem) async throws -> URL {
        try FileManager.default.createDirectory(at: downloadsDirectory, withIntermediateDirectories: true)
        let safeStem = ProfileManager.sanitizePathComponent("\(item.package.fullName)-\(item.version.versionNumber)")
        let safeFileName = "\(safeStem).zip"
        let destination = downloadsDirectory.appendingPathComponent(safeFileName)
        try ProfileManager.assertContained(destination, inside: downloadsDirectory)

        if let attrs = try? FileManager.default.attributesOfItem(atPath: destination.path),
           let size = attrs[.size] as? NSNumber,
           size.int64Value > 0,
           size.int64Value <= Self.maxArchiveBytes {
            return destination
        }

        guard let url = Self.validatedDownloadURL(from: item.version.downloadURL) else {
            throw ThunderstoreError.invalidURL(item.version.downloadURL)
        }
        if item.version.fileSize > 0, Int64(item.version.fileSize) > Self.maxArchiveBytes {
            throw ThunderstoreError.archiveTooLarge
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        let (tempURL, response) = try await session.download(for: request)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
            throw ThunderstoreError.httpError(http.statusCode)
        }

        let attrs = try FileManager.default.attributesOfItem(atPath: tempURL.path)
        if let size = attrs[.size] as? NSNumber {
            if size.int64Value == 0 {
                throw ThunderstoreError.emptyArchive
            }
            if size.int64Value > Self.maxArchiveBytes {
                throw ThunderstoreError.archiveTooLarge
            }
        }

        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.moveItem(at: tempURL, to: destination)
        return destination
    }

    @discardableResult
    func clearDownloadCache() -> Int {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: downloadsDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var removed = 0
        for file in entries where file.pathExtension.lowercased() == "zip" {
            if (try? fm.removeItem(at: file)) != nil {
                removed += 1
            }
        }
        return removed
    }

    /// Recursively resolves dependencies in topological order (dependencies before dependents), skipping Windows-only loaders.
    static func resolveDependencies(
        for target: ThunderstorePackage,
        version: ThunderstoreVersion? = nil,
        catalog: [ThunderstorePackage]
    ) -> [ResolvedInstallItem] {
        var lookup: [String: ThunderstorePackage] = [:]
        for pkg in catalog {
            lookup[pkg.fullName.lowercased()] = pkg
        }

        var result: [ResolvedInstallItem] = []
        var visited: Set<String> = []
        var visiting: Set<String> = []

        func visit(package: ThunderstorePackage, chosenVersion: ThunderstoreVersion?) {
            let key = package.fullName.lowercased()
            if nativeProvidedPackages.contains(key) || visited.contains(key) || visiting.contains(key) {
                return
            }
            guard let resolvedVersion = chosenVersion ?? package.latestVersion else { return }

            visiting.insert(key)
            for depRaw in resolvedVersion.dependencies {
                guard let spec = DependencySpec.parse(depRaw) else { continue }
                let depKey = spec.fullName.lowercased()
                guard !nativeProvidedPackages.contains(depKey),
                      let depPkg = lookup[depKey] else {
                    continue
                }
                // Thunderstore dependency strings specify minimum versions, so always install the latest compatible release.
                visit(package: depPkg, chosenVersion: depPkg.latestVersion)
            }
            visiting.remove(key)
            visited.insert(key)
            result.append(ResolvedInstallItem(package: package, version: resolvedVersion))
        }

        visit(package: target, chosenVersion: version)
        return result
    }

    private func loadCachedPackages() -> [ThunderstorePackage]? {
        guard let data = try? Data(contentsOf: indexCacheURL) else { return nil }
        return try? JSONDecoder().decode([ThunderstorePackage].self, from: data)
    }

    private func loadMetadata() -> CacheMetadata? {
        guard let data = try? Data(contentsOf: metaCacheURL) else { return nil }
        return try? JSONDecoder().decode(CacheMetadata.self, from: data)
    }

    private func saveMetadata(_ meta: CacheMetadata) {
        guard let data = try? JSONEncoder().encode(meta) else { return }
        try? data.write(to: metaCacheURL, options: .atomic)
    }

    func loadCachedCompatibility() -> [String: ModCompatibility] {
        if let compatibilityMemoryCache {
            return compatibilityMemoryCache
        }
        guard let data = try? Data(contentsOf: compatibilityCacheURL),
              let decoded = try? JSONDecoder().decode([String: ModCompatibility].self, from: data) else {
            compatibilityMemoryCache = [:]
            return [:]
        }
        compatibilityMemoryCache = decoded
        return decoded
    }

    func inspectCompatibility(for package: ThunderstorePackage, persistImmediately: Bool = true) async -> ModCompatibility {
        if let known = ModCompatibilityInspector.immediateClassification(for: package.fullName) {
            return known
        }
        guard let latest = package.latestVersion,
              let url = Self.validatedDownloadURL(from: latest.downloadURL) else {
            return .unverified
        }

        let key = Self.compatibilityKey(fullName: package.fullName, version: latest.versionNumber)
        var cache = loadCachedCompatibility()
        if let hit = cache[key] {
            return hit
        }

        let probed = await probeRemoteArchiveCompatibility(
            url: url,
            fileSize: latest.fileSize,
            packageFullName: package.fullName
        )
        cache[key] = probed
        compatibilityMemoryCache = cache
        compatibilityCacheDirty = true
        if persistImmediately {
            saveCompatibilityCache(cache)
            compatibilityCacheDirty = false
        }
        return probed
    }

    func flushCompatibilityCache() {
        guard compatibilityCacheDirty, let cache = compatibilityMemoryCache else { return }
        saveCompatibilityCache(cache)
        compatibilityCacheDirty = false
    }

    private func probeRemoteArchiveCompatibility(
        url: URL,
        fileSize: Int,
        packageFullName: String
    ) async -> ModCompatibility {
        let maxProbeBytes = 262_144
        let tailSize = 65_536

        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue("TartarusManager/0.1.5", forHTTPHeaderField: "User-Agent")
        if fileSize > 0 {
            let start = max(0, fileSize - tailSize)
            let end = max(0, fileSize - 1)
            request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        } else {
            request.setValue("bytes=0-\(tailSize - 1)", forHTTPHeaderField: "Range")
        }

        guard let tailData = await fetchBoundedProbeBytes(
            request: request,
            declaredFileSize: fileSize,
            maxBytes: maxProbeBytes
        ) else {
            return .unverified
        }

        if let entries = ModCompatibilityInspector.parseZipCentralDirectoryEntries(from: tailData) {
            return ModCompatibilityInspector.classify(filePaths: entries, packageFullName: packageFullName)
        }

        guard let eocd = ModCompatibilityInspector.parseEOCD(from: tailData),
              eocd.cdSize > 0,
              eocd.cdSize <= maxProbeBytes else {
            return .unverified
        }

        var cdRequest = URLRequest(url: url)
        cdRequest.timeoutInterval = 12
        cdRequest.setValue("TartarusManager/0.1.5", forHTTPHeaderField: "User-Agent")
        cdRequest.setValue("bytes=\(eocd.cdOffset)-\(eocd.cdOffset + eocd.cdSize - 1)", forHTTPHeaderField: "Range")

        guard let cdData = await fetchBoundedProbeBytes(
            request: cdRequest,
            declaredFileSize: eocd.cdSize,
            maxBytes: maxProbeBytes
        ),
              let entries = ModCompatibilityInspector.parseCentralDirectorySlice(cdData) else {
            return .unverified
        }

        return ModCompatibilityInspector.classify(filePaths: entries, packageFullName: packageFullName)
    }

    private func fetchBoundedProbeBytes(
        request: URLRequest,
        declaredFileSize: Int,
        maxBytes: Int
    ) async -> Data? {
        let delegate = BoundedProbeDelegate(declaredFileSize: declaredFileSize, maxBytes: maxBytes)
        let dataTask = session.dataTask(with: request)
        dataTask.delegate = delegate

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                delegate.start(task: dataTask, continuation: continuation)
            }
        } onCancel: {
            dataTask.cancel()
            delegate.finish(nil)
        }
    }

    private func saveCompatibilityCache(_ cache: [String: ModCompatibility]) {
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(cache) else { return }
        try? data.write(to: compatibilityCacheURL, options: .atomic)
    }
}

private final class BoundedProbeDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let declaredFileSize: Int
    private let maxBytes: Int
    private var buffer = Data()
    private var continuation: CheckedContinuation<Data?, Never>?
    private var finished = false
    private var pendingResult: Data?
    private var hasPendingResult = false

    init(declaredFileSize: Int, maxBytes: Int) {
        self.declaredFileSize = declaredFileSize
        self.maxBytes = maxBytes
    }

    func start(task: URLSessionDataTask, continuation: CheckedContinuation<Data?, Never>) {
        var immediateResult: Data?
        var shouldResumeContinuation = false

        lock.lock()
        if hasPendingResult || finished {
            immediateResult = pendingResult
            pendingResult = nil
            shouldResumeContinuation = true
        } else {
            self.continuation = continuation
        }
        lock.unlock()

        if shouldResumeContinuation {
            continuation.resume(returning: immediateResult)
        } else {
            task.resume()
        }
    }

    func finish(_ result: Data?) {
        let continuationToResume: CheckedContinuation<Data?, Never>?
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        if let cont = continuation {
            continuation = nil
            continuationToResume = cont
        } else {
            pendingResult = result
            hasPendingResult = true
            continuationToResume = nil
        }
        lock.unlock()

        continuationToResume?.resume(returning: result)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            finish(nil)
            completionHandler(.cancel)
            return
        }
        let allowFullSmallResponse = http.statusCode == 200 && declaredFileSize > 0 && declaredFileSize <= maxBytes
        guard http.statusCode == 206 || allowFullSmallResponse else {
            finish(nil)
            completionHandler(.cancel)
            return
        }
        lock.lock()
        if !finished {
            buffer.reserveCapacity(min(maxBytes, 65_536))
        }
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        var exceeded = false
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        if buffer.count + data.count > maxBytes {
            exceeded = true
        } else {
            buffer.append(data)
        }
        lock.unlock()

        if exceeded {
            finish(nil)
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let result: Data?
        lock.lock()
        result = error == nil ? buffer : nil
        lock.unlock()
        finish(result)
    }
}
