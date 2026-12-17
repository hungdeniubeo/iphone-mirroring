import AppKit
import Foundation
import CryptoKit

private struct ReleaseInfo: Decodable {
    struct Asset: Decodable {
        let name: String
        let browser_download_url: URL
        let digest: String?
        let size: Int64
    }
    let tag_name: String
    let draft: Bool
    let prerelease: Bool
    let assets: [Asset]
}

// Only numbered stable releases from this repository can replace the app.
// SHA-256 and codesign check integrity. Ad-hoc signing is not Developer ID.
@MainActor final class ReleaseUpdater {
    private weak var window: NSWindow?
    private var busy = false
    var isCheckingOrInstalling: Bool { busy }
    var onState: ((String, Bool) -> Void)?
    var canInstall: () -> Bool = {true}
    private static let repository = "hungdeniubeo/iphone-mirroring"
    init(window: NSWindow) { self.window = window }

    func check() {
        guard !busy else { return }
        busy = true; onState?("Checking…", false)
        Task { [weak self] in
            guard let self = self else { return }
            defer { self.busy = false; self.onState?("Update", true) }
            do { try await self.checkAndInstall() }
            catch { self.notice("Update unavailable", error.localizedDescription) }
        }
    }
    private func checkAndInstall() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 600
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(Self.repository)/releases/latest")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("iPhoneMirrorUnified", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw APIError(message: "Invalid GitHub response.") }
        if http.statusCode == 404 { notice("No release yet", "A downloadable release has not been published. Try again after the macOS build succeeds."); return }
        guard http.statusCode == 200 else { throw APIError(message: "GitHub returned HTTP \(http.statusCode).") }
        let release = try JSONDecoder().decode(ReleaseInfo.self, from: data)
        let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
        guard !release.draft, !release.prerelease, let latest = stableVersion(release.tag_name), let installed = stableVersion(current) else {
            throw APIError(message: "Invalid stable release version.")
        }
        guard installed.lexicographicallyPrecedes(latest) else { notice("You're up to date", "Unimirror \(current) is the latest available version."); return }
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        let name = "Unimirror-macos-\(arch).zip"
        guard let asset = release.assets.first(where: { $0.name == name }), let digest = asset.digest,
              digest.hasPrefix("sha256:"), digest.count == 71, digest.dropFirst(7).allSatisfy({ $0.isHexDigit }),
              asset.size > 0, asset.size < 1_500_000_000,
              asset.browser_download_url.absoluteString == "https://github.com/\(Self.repository)/releases/download/\(release.tag_name)/\(name)" else {
            throw APIError(message: "This release has no matching verified macOS download.")
        }
        let app = Bundle.main.bundleURL.standardizedFileURL
        let parent = app.deletingLastPathComponent()
        guard app.pathExtension == "app", FileManager.default.isWritableFile(atPath: parent.path), !app.path.contains("/AppTranslocation/") else {
            throw APIError(message: "Move Unimirror to a writable Applications folder, reopen it, then try Update again.")
        }
        let answer = NSAlert(); answer.messageText = "Update to \(release.tag_name)?"
        answer.informativeText = "Download the official GitHub release (\(asset.size / 1_000_000) MB), verify its integrity, replace the app and relaunch. USB mirroring will briefly disconnect. Releases are ad-hoc signed unless a Developer ID is configured."
        answer.addButton(withTitle: "Download & Install"); answer.addButton(withTitle: "Cancel")
        guard await sheet(answer) == .alertFirstButtonReturn else { return }
        onState?("Updating…", false)
        let (download, downloadResponse) = try await session.download(from: asset.browser_download_url)
        guard let http = downloadResponse as? HTTPURLResponse, http.statusCode == 200, http.url?.scheme == "https" else {
            throw APIError(message: "Download failed.")
        }
        // Move the session's temporary file before any further suspension.
        let stage = parent.appendingPathComponent(".iPhoneMirror-update-\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var handedOff = false
        defer { if !handedOff { try? fm.removeItem(at: stage) } }
        let archive = stage.appendingPathComponent("release.zip")
        try fm.moveItem(at: download, to: archive)
        let expectedVersion = latest.map(String.init).joined(separator: ".")
        let prepared = try await Task.detached(priority: .utility) {
            try Self.prepare(archive: archive, stage: stage, digest: String(digest.dropFirst(7)).lowercased(), size: asset.size, version: expectedVersion, arch: arch)
        }.value
        guard canInstall() else {throw APIError(message:"Finish the active device operation or recording before updating.")}
        guard let installer = Bundle.main.url(forResource: "install-update", withExtension: "sh") else { throw APIError(message: "Missing update installer.") }
        let log = stage.appendingPathComponent("install.log")
        try Data().write(to: log)
        let handle = try FileHandle(forWritingTo: log)
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [installer.path, String(ProcessInfo.processInfo.processIdentifier), app.path, prepared.path, stage.path]
        process.standardOutput = handle; process.standardError = handle
        try process.run(); try? handle.close()
        handedOff = true
        NSApp.terminate(nil)
    }
    private func sheet(_ alert: NSAlert) async -> NSApplication.ModalResponse {
        guard let window = window else { return alert.runModal() }
        return await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { result in continuation.resume(returning: result) }
        }
    }
    private func notice(_ title: String, _ detail: String) {
        let alert = NSAlert(); alert.messageText = title; alert.informativeText = detail
        alert.addButton(withTitle: "OK")
        if let window = window { alert.beginSheetModal(for: window, completionHandler: nil) }
        else { _ = alert.runModal() }
    }
    nonisolated private static func command(_ tool: String, _ arguments: [String]) throws {
        let p = Process(); p.executableURL = URL(fileURLWithPath: tool); p.arguments = arguments
        let sink = FileHandle.nullDevice; p.standardOutput = sink; p.standardError = sink
        let finished=DispatchSemaphore(value:0)
        p.terminationHandler={_ in finished.signal()}
        try p.run()
        guard finished.wait(timeout:.now()+60) == .success else {
            if p.isRunning {p.terminate()}
            throw APIError(message:"Update preflight timed out. Nothing was installed.")
        }
        guard p.terminationStatus == 0 else { throw APIError(message: "Update verification failed (\(URL(fileURLWithPath: tool).lastPathComponent)).") }
    }
    nonisolated private static func prepare(archive: URL, stage: URL, digest: String, size: Int64, version: String, arch: String) throws -> URL {
        let fm = FileManager.default
        let actual = try archive.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1
        guard Int64(actual) == size else { throw APIError(message: "Download size does not match the release.") }
        let h = try FileHandle(forReadingFrom: archive); defer { try? h.close() }
        var hash = SHA256()
        while let data = try h.read(upToCount: 1024 * 1024), !data.isEmpty { hash.update(data: data) }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == digest else { throw APIError(message: "SHA-256 mismatch. Nothing was installed.") }
        // A verified repository artifact is extracted only into a private stage.
        let extracted = stage.appendingPathComponent("extracted", isDirectory: true)
        try fm.createDirectory(at: extracted, withIntermediateDirectories: false)
        try command("/usr/bin/ditto", ["-x", "-k", archive.path, extracted.path])
        let bundleURL = extracted.appendingPathComponent("Unimirror.app", isDirectory: true)
        guard let b = Bundle(url: bundleURL), b.bundleIdentifier == "local.iphonemirror.unified",
              b.infoDictionary?["CFBundleShortVersionString"] as? String == version, let exe = b.executableURL else {
            throw APIError(message: "The release contains the wrong app or version.")
        }
        let prefix = bundleURL.resolvingSymlinksInPath().path + "/"
        guard prefix.hasPrefix(extracted.resolvingSymlinksInPath().path + "/") else { throw APIError(message: "Invalid bundle path.") }
        if let files = fm.enumerator(at: bundleURL, includingPropertiesForKeys: [.isSymbolicLinkKey]) {
            for case let file as URL in files {
                if try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true,
                   !file.resolvingSymlinksInPath().path.hasPrefix(prefix) {
                    throw APIError(message: "Invalid external link in app bundle.")
                }
            }
        }
        guard exe.resolvingSymlinksInPath().path.hasPrefix(prefix) else { throw APIError(message: "Invalid executable path.") }
        try command("/usr/bin/codesign", ["--verify", "--deep", "--strict", bundleURL.path])
        guard b.infoDictionary?["MirrorBuildArchitecture"] as? String == arch else { throw APIError(message: "The app is built for a different architecture.") }
        let resources=bundleURL.appendingPathComponent("Contents/Resources",isDirectory:true)
        let python=resources.appendingPathComponent("runtime/bin/python3.13")
        for (script,flag) in [("bridge.py","--check"),("device_tools.py","check")] {
            try command(python.path,["-I","-B",resources.appendingPathComponent(script).path,flag])
        }
        return bundleURL
    }
}
