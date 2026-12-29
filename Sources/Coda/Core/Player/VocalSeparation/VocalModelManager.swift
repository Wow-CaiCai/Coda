import CoreML
import Foundation

/// Manages importing, downloading, verifying, compiling, and caching the on-device
/// CoreML vocal-separation model under `Application Support/Models/VocalSeparation/`.
@MainActor
final class VocalModelManager: ObservableObject {
    static let shared = VocalModelManager()

    /// Minimum free disk space required before importing or downloading (200 MB).
    nonisolated static let minimumFreeDiskBytes: Int64 = 200 * 1024 * 1024

    /// Fixed GitHub release archive URL for the default vocal-separation model.
    nonisolated static let defaultModelDownloadURLString = "https://github.com/zhay1/Coda-Public/releases/download/sing-model/Coda-Sing-Model.zip"

    enum State: Equatable {
        case notInstalled
        case downloading(progress: Double)
        case verifying
        case extracting
        case compiling
        case ready(spec: VocalModelSpec, compiledURL: URL)
        case failed(String)

        var isBusy: Bool {
            switch self {
            case .downloading, .verifying, .extracting, .compiling:
                return true
            default:
                return false
            }
        }
    }

    enum ModelError: LocalizedError {
        case insufficientDiskSpace(availableMB: Int)
        case invalidURL
        case httpError(statusCode: Int)
        case receivedHTMLPage
        case sha256Mismatch(expected: String, actual: String)
        case modelNotFoundInPackage
        case incompatibleModel(String)
        case cancelled

        var errorDescription: String? {
            switch self {
            case .insufficientDiskSpace(let availableMB):
                return String(localized: "可用存储空间不足（当前约 \(availableMB) MB，至少需要 200 MB）")
            case .invalidURL:
                return String(localized: "请输入有效的 http / https 下载直链")
            case .httpError(let statusCode):
                switch statusCode {
                case 401, 403:
                    return String(localized: "下载被服务器拒绝（HTTP \(statusCode)），链接可能已失效或需要浏览器验证")
                case 404:
                    return String(localized: "未找到模型文件（HTTP 404），请检查直链地址")
                case 429:
                    return String(localized: "请求过于频繁（HTTP 429），请稍后重试")
                default:
                    return String(localized: "下载失败，服务器返回 HTTP \(statusCode)")
                }
            case .receivedHTMLPage:
                return String(localized: "链接返回的是网页而非模型文件，请使用真实文件直链")
            case .sha256Mismatch:
                return String(localized: "文件 SHA-256 校验失败，请确认链接或文件完整")
            case .modelNotFoundInPackage:
                return String(localized: "所选文件或压缩包中未找到 .mlpackage / .mlmodelc 模型")
            case .incompatibleModel(let detail):
                return String(localized: "模型与当前设备系统不兼容或加载失败：\(detail)")
            case .cancelled:
                return String(localized: "已取消操作")
            }
        }
    }

    @Published private(set) var state: State = .notInstalled

    var isReady: Bool {
        if case .ready = state { return true }
        return false
    }

    var installedSpec: VocalModelSpec? {
        if case .ready(let spec, _) = state { return spec }
        return nil
    }

    var compiledModelURL: URL? {
        if case .ready(_, let url) = state { return url }
        return nil
    }

    private let rootDirectory: URL
    private let specFileURL: URL
    private var activeTask: Task<Void, Never>?
    private var activeDownloadDelegate: DownloadSessionBridge?

    init(rootDirectory: URL = CodaPaths.vocalModels) {
        self.rootDirectory = rootDirectory
        self.specFileURL = rootDirectory.appendingPathComponent("spec.json")
        restoreInstalledModel()
    }

    /// Scans `Application Support/Models/VocalSeparation/` on launch.
    func restoreInstalledModel() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: specFileURL.path),
              let data = try? Data(contentsOf: specFileURL),
              let spec = try? JSONDecoder().decode(VocalModelSpec.self, from: data) else {
            state = .notInstalled
            return
        }
        let compiledURL = rootDirectory.appendingPathComponent(spec.modelRelativePath)
        guard fm.fileExists(atPath: compiledURL.path) else {
            state = .notInstalled
            return
        }
        state = .ready(spec: spec, compiledURL: compiledURL)
    }

    private var operationToken: UInt64 = 0

    private func nextOperationToken() -> UInt64 {
        operationToken &+= 1
        return operationToken
    }

    /// Cancels an in-flight download or import.
    func cancelOngoingOperation() {
        operationToken &+= 1
        activeDownloadDelegate?.cancel()
        activeDownloadDelegate = nil
        activeTask?.cancel()
        activeTask = nil
        restoreInstalledModel()
    }

    /// Imports a local `.mlpackage`, `.mlmodelc`, `.zip`, or `.aar` model file/folder.
    func importLocalModel(from pickedURL: URL) {
        cancelOngoingOperation()
        let rootDir = rootDirectory
        let specURL = specFileURL

        activeTask = Task { [weak self] in
            guard let self else { return }
            do {
                try Self.checkFreeDiskSpace(at: rootDir)
                let accessed = pickedURL.startAccessingSecurityScopedResource()
                defer {
                    if accessed { pickedURL.stopAccessingSecurityScopedResource() }
                    #if os(iOS)
                    // Clean up the sandbox Inbox copy created by UIDocumentPicker(asCopy: true).
                    let tmpPath = FileManager.default.temporaryDirectory.standardizedFileURL.path
                    if pickedURL.standardizedFileURL.path.hasPrefix(tmpPath) {
                        try? FileManager.default.removeItem(at: pickedURL)
                    }
                    #endif
                }

                state = .extracting
                let opToken = nextOperationToken()
                let detached = Task.detached(priority: .userInitiated) {
                    try Self.installModelSource(
                        at: pickedURL,
                        expectedSHA256: nil,
                        into: rootDir,
                        specURL: specURL,
                        onStage: { stage in
                            Task { @MainActor [weak self] in
                                guard let self, self.operationToken == opToken else { return }
                                self.state = stage
                            }
                        }
                    )
                }
                let result = try await withTaskCancellationHandler {
                    try await detached.value
                } onCancel: {
                    detached.cancel()
                }

                guard !Task.isCancelled, operationToken == opToken else { return }
                state = .ready(spec: result.spec, compiledURL: result.compiledURL)
                SingModeController.shared.handleModelAvailabilityChanged()
            } catch is CancellationError {
                restoreInstalledModel()
            } catch {
                state = .failed(error.localizedDescription)
            }
            activeTask = nil
        }
    }

    /// Downloads and installs the default vocal-separation model from the fixed GitHub release URL.
    func downloadDefaultModel() {
        downloadModel(from: Self.defaultModelDownloadURLString)
    }

    /// Downloads a model archive (`.zip` / `.aar`) from a user-provided direct URL,
    /// optionally verifies SHA-256, extracts, compiles, and caches it.
    func downloadModel(from urlString: String, expectedSHA256: String? = nil) {
        let trimmed = urlString
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        guard let url = Self.parseDownloadURL(trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            state = .failed(ModelError.invalidURL.localizedDescription)
            return
        }

        let normalizedSHA = expectedSHA256?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let shaToCheck = (normalizedSHA?.isEmpty == false) ? normalizedSHA : nil

        cancelOngoingOperation()
        let rootDir = rootDirectory
        let specURL = specFileURL

        activeTask = Task { [weak self] in
            guard let self else { return }
            do {
                try Self.checkFreeDiskSpace(at: rootDir)
                state = .downloading(progress: 0)

                let downloadedURL = try await downloadFile(from: url)
                defer { try? FileManager.default.removeItem(at: downloadedURL) }
                try Task.checkCancellation()

                if shaToCheck != nil {
                    state = .verifying
                } else {
                    state = .extracting
                }

                let opToken = nextOperationToken()
                let detached = Task.detached(priority: .userInitiated) {
                    try Self.installModelSource(
                        at: downloadedURL,
                        expectedSHA256: shaToCheck,
                        suggestedName: url.deletingPathExtension().lastPathComponent,
                        into: rootDir,
                        specURL: specURL,
                        onStage: { stage in
                            Task { @MainActor [weak self] in
                                guard let self, self.operationToken == opToken else { return }
                                self.state = stage
                            }
                        }
                    )
                }
                let result = try await withTaskCancellationHandler {
                    try await detached.value
                } onCancel: {
                    detached.cancel()
                }

                guard !Task.isCancelled, operationToken == opToken else { return }
                state = .ready(spec: result.spec, compiledURL: result.compiledURL)
                SingModeController.shared.handleModelAvailabilityChanged()
            } catch is CancellationError {
                restoreInstalledModel()
            } catch {
                if (error as NSError).code == NSURLErrorCancelled {
                    restoreInstalledModel()
                } else {
                    state = .failed(error.localizedDescription)
                }
            }
            activeDownloadDelegate = nil
            activeTask = nil
        }
    }

    /// Removes the installed model and switches playback back to bypass if active.
    func removeInstalledModel() {
        cancelOngoingOperation()
        SingModeController.shared.disableForModelRemoval()
        try? FileManager.default.removeItem(at: rootDirectory)
        VocalStemCache.clearAll()
        SettingsManager.shared.vocalSeparationMemoryWarningDismissed = false
        state = .notInstalled
        SingModeController.shared.handleModelAvailabilityChanged()
    }

    // MARK: - Download Bridge

    private func downloadFile(from url: URL) async throws -> URL {
        let bridge = DownloadSessionBridge { [weak self] progress in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if case .downloading = self.state {
                    self.state = .downloading(progress: progress)
                }
            }
        }
        activeDownloadDelegate = bridge
        return try await bridge.download(from: url)
    }

    // MARK: - Off-Main Installation Pipeline

    nonisolated private static func checkFreeDiskSpace(at directory: URL) throws {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        let available = values?.volumeAvailableCapacityForImportantUsage
            ?? values?.volumeAvailableCapacity.map(Int64.init)
            ?? Int64.max
        if available < minimumFreeDiskBytes {
            throw ModelError.insufficientDiskSpace(availableMB: Int(available / (1024 * 1024)))
        }
    }

    nonisolated private static func installModelSource(
        at sourceURL: URL,
        expectedSHA256: String?,
        suggestedName: String? = nil,
        into rootDir: URL,
        specURL: URL,
        onStage: @escaping @Sendable (State) -> Void
    ) throws -> (spec: VocalModelSpec, compiledURL: URL) {
        let fm = FileManager.default
        let stagingDir = fm.temporaryDirectory.appendingPathComponent("coda-vocal-import-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingDir) }

        var isDir: ObjCBool = false
        let exists = fm.fileExists(atPath: sourceURL.path, isDirectory: &isDir)
        guard exists else { throw ModelError.modelNotFoundInPackage }

        // Optional SHA-256 verification for single-file archives
        var computedSHA: String?
        if let expectedSHA256, !isDir.boolValue {
            onStage(.verifying)
            let actual = try VocalModelArchiveExtractor.sha256Hex(of: sourceURL)
            guard actual.lowercased() == expectedSHA256.lowercased() else {
                throw ModelError.sha256Mismatch(expected: expectedSHA256, actual: actual)
            }
            computedSHA = actual
        }

        let workContentDir = stagingDir.appendingPathComponent("unpacked", isDirectory: true)
        try fm.createDirectory(at: workContentDir, withIntermediateDirectories: true)

        let ext = sourceURL.pathExtension.lowercased()
        if ext == "mlpackage" || ext == "mlmodelc" {
            let copied = workContentDir.appendingPathComponent(sourceURL.lastPathComponent)
            try fm.copyItem(at: sourceURL, to: copied)
        } else if isDir.boolValue {
            // User selected a folder containing .mlpackage / .mlmodelc / manifest.json
            let copied = workContentDir.appendingPathComponent(sourceURL.lastPathComponent)
            try fm.copyItem(at: sourceURL, to: copied)
        } else {
            onStage(.extracting)
            try VocalModelArchiveExtractor.extractArchive(at: sourceURL, to: workContentDir)
        }

        try Task.checkCancellation()

        // Locate manifest.json (if any) and model bundle (.mlmodelc preferred, else .mlpackage)
        let manifestURL = findFirst(in: workContentDir) { $0.lastPathComponent.lowercased() == "manifest.json" }
        let manifest: VocalModelSpec.ManifestOverride? = manifestURL.flatMap { url in
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONDecoder().decode(VocalModelSpec.ManifestOverride.self, from: data)
        }

        let compiledSource = findFirst(in: workContentDir) { $0.pathExtension.lowercased() == "mlmodelc" }
        let packageSource = findFirst(in: workContentDir) { $0.pathExtension.lowercased() == "mlpackage" }

        let tempCompiledURL: URL
        let fallbackName: String
        if let compiledSource {
            tempCompiledURL = compiledSource
            fallbackName = suggestedName ?? compiledSource.deletingPathExtension().lastPathComponent
        } else if let packageSource {
            onStage(.compiling)
            do {
                tempCompiledURL = try MLModel.compileModel(at: packageSource)
            } catch {
                throw ModelError.incompatibleModel(error.localizedDescription)
            }
            fallbackName = suggestedName ?? packageSource.deletingPathExtension().lastPathComponent
        } else {
            throw ModelError.modelNotFoundInPackage
        }

        defer {
            if !tempCompiledURL.path.hasPrefix(stagingDir.path) {
                try? fm.removeItem(at: tempCompiledURL)
            }
        }

        try Task.checkCancellation()

        // Validate that the compiled model actually loads with .cpuAndNeuralEngine on this OS
        onStage(.verifying)
        let testConfig = MLModelConfiguration()
        testConfig.computeUnits = .cpuAndNeuralEngine
        let loadedModel: MLModel
        do {
            loadedModel = try MLModel(contentsOf: tempCompiledURL, configuration: testConfig)
        } catch {
            throw ModelError.incompatibleModel(error.localizedDescription)
        }

        let baseVersion = sanitizePathComponent(manifest?.version ?? "v1")
        let versionFolder = "\(baseVersion)-\(UUID().uuidString.prefix(8))"
        let modelFileName = "UVRMDXNet.mlmodelc"
        let relativePath = "\(versionFolder)/\(modelFileName)"

        // Inspect model spec BEFORE modifying rootDir so an invalid model never deletes the existing working model.
        let compiledBytes = directorySize(at: tempCompiledURL)
        let spec = try VocalModelSpec.inspect(
            modelDescription: loadedModel.modelDescription,
            manifest: manifest,
            fallbackName: fallbackName,
            modelRelativePath: relativePath,
            installedSizeBytes: compiledBytes,
            sha256: computedSHA
        )

        try Task.checkCancellation()

        // Prepare destination atomically: write into unique version folder, commit spec.json, then clean old versions.
        try fm.createDirectory(at: rootDir, withIntermediateDirectories: true)
        var rootValues = URLResourceValues()
        rootValues.isExcludedFromBackup = true
        var mutableRoot = rootDir
        try? mutableRoot.setResourceValues(rootValues)

        let versionDir = rootDir.appendingPathComponent(versionFolder, isDirectory: true)
        let finalModelURL = versionDir.appendingPathComponent(modelFileName, isDirectory: true)
        try fm.createDirectory(at: versionDir, withIntermediateDirectories: true)
        try fm.copyItem(at: tempCompiledURL, to: finalModelURL)

        // Exclude compiled model from backup explicitly
        var modelValues = URLResourceValues()
        modelValues.isExcludedFromBackup = true
        var mutableFinal = finalModelURL
        try? mutableFinal.setResourceValues(modelValues)

        let specData = try JSONEncoder().encode(spec)
        try specData.write(to: specURL, options: .atomic)

        // Clean up any stale sibling version directories
        if let contents = try? fm.contentsOfDirectory(at: rootDir, includingPropertiesForKeys: [.isDirectoryKey]) {
            for item in contents {
                if item.lastPathComponent == "spec.json" || item.lastPathComponent == versionFolder {
                    continue
                }
                try? fm.removeItem(at: item)
            }
        }

        return (spec, finalModelURL)
    }

    nonisolated private static func findFirst(in directory: URL, matching predicate: (URL) -> Bool) -> URL? {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        for case let url as URL in enumerator {
            if predicate(url) {
                return url
            }
            // Don't descend inside .mlpackage / .mlmodelc bundles once checked
            let ext = url.pathExtension.lowercased()
            if ext == "mlpackage" || ext == "mlmodelc" {
                enumerator.skipDescendants()
            }
        }
        return nil
    }

    nonisolated private static func directorySize(at url: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey]
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    nonisolated private static func parseDownloadURL(_ raw: String) -> URL? {
        if let direct = URL(string: raw), direct.host != nil {
            return direct
        }
        // Fallback for iOS 16 or pasted links containing unencoded Chinese / spaces.
        // Keep `%` allowed so existing percent-escapes are not double-encoded.
        let allowed = CharacterSet.urlFragmentAllowed.union(CharacterSet(charactersIn: "%"))
        guard let encoded = raw.addingPercentEncoding(withAllowedCharacters: allowed),
              let url = URL(string: encoded),
              url.host != nil else {
            return nil
        }
        return url
    }

    nonisolated private static func sanitizePathComponent(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        let cleaned = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let str = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return str.isEmpty ? "v1" : str
    }
}

// MARK: - URLSessionDownloadDelegate Bridge

private final class DownloadSessionBridge: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private static let browserUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    private let onProgress: @Sendable (Double) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?
    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var isCancelled = false

    init(onProgress: @escaping @Sendable (Double) -> Void) {
        self.onProgress = onProgress
    }

    func download(from url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { cont in
            lock.lock()
            if isCancelled {
                lock.unlock()
                cont.resume(throwing: CancellationError())
                return
            }
            continuation = cont
            let config = URLSessionConfiguration.ephemeral
            config.waitsForConnectivity = true
            config.timeoutIntervalForRequest = 60
            config.timeoutIntervalForResource = 1800
            config.httpAdditionalHeaders = [
                "User-Agent": Self.browserUserAgent,
                "Accept": "*/*",
                "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8"
            ]
            let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
            self.session = session
            var request = URLRequest(url: url)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let task = session.downloadTask(with: request)
            self.task = task
            lock.unlock()
            task.resume()
        }
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        let task = self.task
        let session = self.session
        lock.unlock()
        task?.cancel()
        session?.invalidateAndCancel()
    }

    private func finish(with result: Result<URL, Error>) {
        lock.lock()
        let cont = continuation
        continuation = nil
        let session = self.session
        self.session = nil
        self.task = nil
        let cancelled = isCancelled
        lock.unlock()
        session?.finishTasksAndInvalidate()
        if let cont {
            if cancelled, case .success(let fileURL) = result {
                try? FileManager.default.removeItem(at: fileURL)
                cont.resume(throwing: CancellationError())
            } else {
                cont.resume(with: result)
            }
        } else if case .success(let fileURL) = result {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let progress = min(max(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite), 0), 1)
        onProgress(progress)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse {
            guard (200...299).contains(http.statusCode) else {
                finish(with: .failure(VocalModelManager.ModelError.httpError(statusCode: http.statusCode)))
                return
            }
            let contentType = (http.mimeType ?? http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
            if contentType.contains("text/html") {
                finish(with: .failure(VocalModelManager.ModelError.receivedHTMLPage))
                return
            }
        }
        let suggestedExt = downloadTask.response?.suggestedFilename
            .flatMap { URL(fileURLWithPath: $0).pathExtension }
            .flatMap { $0.isEmpty ? nil : $0 }
            ?? downloadTask.originalRequest?.url?.pathExtension
        let ext = (suggestedExt?.isEmpty == false) ? ".\(suggestedExt!)" : ".download"
        let persisted = FileManager.default.temporaryDirectory
            .appendingPathComponent("coda-vocal-dl-\(UUID().uuidString)\(ext)")
        do {
            try FileManager.default.moveItem(at: location, to: persisted)
            finish(with: .success(persisted))
        } catch {
            finish(with: .failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(with: .failure(error))
        }
    }
}
