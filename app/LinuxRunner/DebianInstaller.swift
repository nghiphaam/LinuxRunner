import Foundation
import CryptoKit
import SwiftUI

struct DebianPackage: Decodable {
    let Package: String
    let Version: String
    let Architecture: String
    let Filename: String
    let Size: String
    let SHA256: String
}
struct DebianManifest: Decodable {
    let schema: Int
    let id: String
    let name: String
    let version: String
    let architecture: String
    let repository: String
    /// Debian's snapshot archive at this release. The live mirror deletes a
    /// package file as soon as a point release replaces it; this keeps it.
    let snapshot: String
    let downloadBytes: Int64
    let installedBytes: Int64
    let packages: [DebianPackage]
    static func load() throws -> Self {
        guard let bundle = Bundle.main.url(forResource: "DebianSupport", withExtension: "bundle") else { throw DebianInstallError.failure("Bundled authenticated Debian manifest is missing.") }
        let data = try Data(contentsOf: bundle.appendingPathComponent("manifest.json"))
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let pin = try String(contentsOf: bundle.appendingPathComponent("manifest.sha256")).trimmingCharacters(in: .whitespacesAndNewlines)
        guard digest == pin else { throw DebianInstallError.failure("Debian manifest integrity mismatch.") }
        let manifest = try JSONDecoder().decode(Self.self, from: data)
        guard manifest.schema == 1, manifest.architecture == "arm64", manifest.repository == "https://deb.debian.org/debian/",
              manifest.snapshot.range(of: "^https://snapshot\\.debian\\.org/archive/debian/[0-9]{8}T[0-9]{6}Z/$", options: .regularExpression) != nil, !manifest.packages.isEmpty,
              manifest.packages.allSatisfy({ $0.Filename.hasPrefix("pool/") && !$0.Filename.split(separator: "/").contains("..") && ["arm64", "all"].contains($0.Architecture) && $0.SHA256.count == 64 && Int64($0.Size) != nil && $0.Package.range(of: "^[a-z0-9][a-z0-9+.-]+$", options: .regularExpression) != nil }) else { throw DebianInstallError.failure("Unsupported Debian manifest.") }
        return manifest
    }
}
enum DebianInstallError: LocalizedError {
    case failure(String)
    var errorDescription: String? { switch self { case .failure(let text): return text } }
}
/// Downloads the pinned packages, several at a time. Every file must match the
/// size and SHA-256 in the authenticated manifest, so it does not matter which
/// server delivered it.
enum DebianDownload {
    static let parallel = 6
    typealias Log = @Sendable (Int, String) -> Void

    /// Returns the cached package files in manifest order.
    static func fetch(_ manifest: DebianManifest, into cache: URL, log: @escaping Log,
                      progress: @escaping @MainActor (_ finished: Int, _ package: String) -> Void) async throws -> [String] {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = parallel
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 600
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let packages = manifest.packages
        try await withThrowingTaskGroup(of: Int.self) { group in
            var next = 0, finished = 0
            func start() {
                guard next < packages.count else { return }
                let index = next; next += 1
                group.addTask {
                    try await fetch(packages[index], sources: [manifest.repository, manifest.snapshot], into: cache, using: session, log: log)
                    return index
                }
            }
            for _ in 0..<parallel { start() }
            while let index = try await group.next() {
                finished += 1
                await progress(finished, packages[index].Package)
                start()
            }
        }
        return packages.map { file($0, in: cache).path }
    }

    private static func file(_ package: DebianPackage, in cache: URL) -> URL { cache.appendingPathComponent(package.Package + ".deb") }

    private static func fetch(_ package: DebianPackage, sources: [String], into cache: URL, using session: URLSession, log: Log) async throws {
        let destination = file(package, in: cache), name = package.Package
        if (try? DebianInstaller.verification(destination, package: package))?.valid == true {
            log(2, "stage=cache package=\(name) valid=true"); return
        }
        var failure: Error = DebianInstallError.failure("Download failed for \(name).")
        for source in sources {
            let url = URL(string: source + package.Filename)!
            for attempt in 0..<3 {
                try Task.checkCancellation()
                if attempt > 0 { try await Task.sleep(nanoseconds: UInt64(1 << attempt) * 500_000_000) }
                do {
                    let (download, response) = try await session.download(from: url)
                    defer { try? FileManager.default.removeItem(at: download) }
                    let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                    log(status == 200 ? 2 : 1, "stage=http package=\(name) URL=\(url.absoluteString) attempt=\(attempt + 1) status=\(status)")
                    guard status == 200 else {
                        failure = DebianInstallError.failure("Download failed for \(name): HTTP \(status).")
                        // Gone from this server for good: ask the next one now.
                        if [403, 404, 410].contains(status) { break }
                        continue
                    }
                    let checked = try DebianInstaller.verification(download, package: package)
                    log(checked.valid ? 2 : 0, "stage=verification package=\(name) expected_size=\(package.Size) actual_size=\(checked.size) expected_sha256=\(package.SHA256) actual_sha256=\(checked.sha) result=\(checked.valid ? "PASS" : "FAIL")")
                    guard checked.valid else {
                        failure = DebianInstallError.failure("Integrity verification failed for \(name): expected \(package.Size) bytes, received \(checked.size).")
                        break
                    }
                    try? FileManager.default.removeItem(at: destination)
                    try FileManager.default.moveItem(at: download, to: destination)
                    return
                } catch let error as URLError {
                    try Task.checkCancellation()
                    log(1, "stage=download package=\(name) URL=\(url.absoluteString) attempt=\(attempt + 1) error=\(error.localizedDescription)")
                    failure = error
                }
            }
        }
        log(0, "stage=download package=\(name) result=FAIL reason=\(failure.localizedDescription)")
        throw failure
    }
}
private final class InstallCancellation: @unchecked Sendable {
    private let lock = NSLock(); private var stopped = false
    func cancel() { lock.lock(); stopped = true; lock.unlock() }
    func check() -> Bool { lock.lock(); defer { lock.unlock() }; return stopped }
}
@MainActor final class DebianInstaller: ObservableObject {
    @Published var message = "Debian 13 ARM64 · authenticated official packages"
    @Published var fraction = 0.0 { didSet { if let longTask { LongTaskCenter.shared.update(longTask, detail: message, fraction: fraction) } } }
    private var longTask: String?
    private func trackLongTask(_ title: String) {
        if running { longTask = LongTaskCenter.shared.begin(title: title, detail: message, userStarted: true) }
        else if let token = longTask { longTask = nil; LongTaskCenter.shared.end(token, success: failure == nil, message: failure ?? message) }
    }
    @Published var running = false { didSet { if running != oldValue { running ? LRRuntimeBridge.beginAwake("debian-install") : LRRuntimeBridge.endAwake("debian-install"); trackLongTask("Installing Debian") } } }
    @Published var failure: String?
    private var operation: Task<Void, Never>?
    private var cancellation = InstallCancellation()
    func cancel() { cancellation.cancel(); operation?.cancel() }
    func install(completion: @escaping (LinuxEnvironment) -> Void) {
        guard !running else { return }; running = true; failure = nil; cancellation = InstallCancellation()
        let token = cancellation
        UserDefaults.standard.set(true, forKey: "InstallerActive")
        operation = Task {
            defer { running = false; UserDefaults.standard.set(false, forKey: "InstallerActive") }
            do {
                let manifest = try DebianManifest.load()
                let base = LRRuntimeBridge.managedStorageURL()
                let available = try base.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage ?? 0
                let required = max(Int64(1024 * 1024 * 1024), manifest.downloadBytes + manifest.installedBytes * 4)
                DiagnosticCenter.installer(2, message: "stage=space_check available_bytes=\(available) required_bytes=\(required) host_page=\(getpagesize()) guest_page=4096 cancelled=\(token.check())")
                guard available >= required else { throw DebianInstallError.failure("At least \(ByteCountFormatter.string(fromByteCount: required, countStyle: .file)) of available storage is required.") }
                let cache = base.appendingPathComponent("downloads/debian-trixie-arm64", isDirectory: true)
                let temporary = base.appendingPathComponent("installer-temporary", isDirectory: true)
                try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
                let caseSensitive = try? temporary.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames
                DiagnosticCenter.installer(2, message: "stage=paths cache=\(cache.path) output_directory=\(temporary.path) host_case_sensitive=\(String(describing: caseSensitive)) extraction=guest_tar_not_host_paths")
                let root = UUID().uuidString.lowercased()
                let archive = temporary.appendingPathComponent("\(root).tar.gz")
                defer { try? FileManager.default.removeItem(at: archive) }
                message = "Downloading Debian \(manifest.version)"
                let count = manifest.packages.count
                let paths = try await DebianDownload.fetch(manifest, into: cache, log: { DiagnosticCenter.installer($0, message: $1) }) { finished, package in
                    guard self.running, !token.check() else { return }
                    self.message = "Downloaded and verified \(package) (\(finished)/\(count))"
                    self.fraction = Double(finished) / Double(count) * 0.55
                }
                if token.check() { throw CancellationError() }
                message = "Assembling verified Debian packages"
                let assemblySpace = try temporary.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage ?? 0
                DiagnosticCenter.installer(2, message: "stage=assemble package_count=\(paths.count) output=\(archive.path) available_bytes=\(assemblySpace) cancelled=\(token.check())")
                try await Task.detached(priority: .utility) {
                    try LRRuntimeBridge.assembleDebianPackages(paths, toArchive: archive, progress: { value in Task { @MainActor in self.fraction = 0.55 + value * 0.2 } }, cancel: { token.check() })
                }.value
                if token.check() { throw CancellationError() }
                message = "Importing isolated Debian filesystem"
                DiagnosticCenter.installer(2, message: "stage=fakefs_import root=\(root) output=\(archive.path) cancelled=\(token.check())")
                let metadata = ["distributionID": "debian", "distribution": "Debian GNU/Linux", "version": manifest.version,
                                "packageManager": "apt", "defaultShell": "/bin/bash"]
                try await Task.detached(priority: .utility) {
                    let sha = try Self.sha256(archive)
                    try LRRuntimeBridge.importVerifiedEnvironment(archive, root: root, sha256: sha, metadata: metadata, progress: { value, _ in Task { @MainActor in self.fraction = 0.75 + value * 0.25 } }, cancel: { token.check() })
                }.value
                // Root remains isolated; the running Alpine environment is untouched.
                var environment = LinuxEnvironment(name: "Debian GNU/Linux", rootfsName: root)
                environment.distribution = "Debian GNU/Linux"; environment.distributionID = "debian"; environment.packageManager = "apt"
                environment.rootfsVersion = manifest.version; environment.defaultShell = "/bin/bash"
                environment.installationState = "Imported; package configuration runs on first boot"
                environment.guiAvailability = "Not installed"; environment.desktopAvailability = "Not installed"
                completion(environment)
                message = "Imported. Select Debian for the next launch; package configuration runs automatically."
                fraction = 1
                // Only authenticated, completed installer downloads are removed.
                try? FileManager.default.removeItem(at: cache)
                LRRuntimeBridge.logCategory("INSTALL", event: "Debian verified package import completed")
            } catch {
                failure = error is CancellationError || token.check() ? "Installation cancelled. Verified downloads are retained for retry." : error.localizedDescription
                let ns = error as NSError
                DiagnosticCenter.installer(0, message: "stage=installer_failure domain=\(ns.domain) code=\(ns.code) cancelled=\(token.check()) reason=\(failure ?? error.localizedDescription)")
                DiagnosticCenter.flush()
                LRRuntimeBridge.logCategory("INSTALL", event: failure ?? "Installation failed")
            }
        }
    }
    nonisolated static func sha256(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 1 << 20), !data.isEmpty { hash.update(data: data) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    nonisolated static func verification(_ url: URL, package: DebianPackage) throws -> (valid: Bool, size: Int64, sha: String) {
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        let size = Int64(info.fileSize ?? -1)
        guard info.isRegularFile == true, info.isSymbolicLink != true else { return (false, size, "not-regular-file") }
        let hash = try sha256(url)
        return (size == Int64(package.Size) && hash == package.SHA256, size, hash)
    }
}
struct DebianInstallerView: View {
    @StateObject private var installer = DebianInstaller()
    let completion: (LinuxEnvironment) -> Void
    var body: some View {
        List {
            Text("Debian GNU/Linux 13 (trixie) · ARM64")
            Text("Downloads official Debian packages from a bundled manifest authenticated against Debian's signed release and SHA-256 package index. Requires at least 1 GB free space. Alpine remains installed.").font(.footnote)
            Text(installer.message)
            if installer.running { ProgressView(value: installer.fraction); Button("Cancel Installation") { installer.cancel() } }
            else { Button("Install Debian ARM64") { installer.install(completion: completion) } }
            if let failure = installer.failure { Text(failure).foregroundColor(.red) }
            NavigationLink("Export Installer Diagnostics", destination: DeveloperDiagnosticsView())
            Text("Choose Export Full Diagnostic Bundle in diagnostics. It includes a bounded Debian installer log. DEBUG enables per-entry archive tracing.").font(.footnote)
        }.navigationTitle("Install Debian")
    }
}
