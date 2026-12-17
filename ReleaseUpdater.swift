import AppKit
import Foundation
import CryptoKit
import Darwin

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

// This receipt is local integrity evidence, not publisher authentication. A
// verified result is reveal-only: it never opens, replaces or launches a bundle.
enum UpdateRecovery {
    struct Identity:Codable,Equatable,Sendable {
        let version:String
        let executableDigest:String
    }
    private struct Receipt:Codable {
        let destination:String
        let installed:Identity
        let previous:Identity
    }
    struct Backup:Equatable,Sendable {
        let stage:URL
        let url:URL
        let previousVersion:String
        let installedVersion:String
    }
    private static let prefix=".iPhoneMirror-update-"
    private static let receiptName="recovery.json"
    private static let fm=FileManager.default

    private static func canonical(_ url:URL)->URL {url.standardizedFileURL.resolvingSymlinksInPath()}
    private static func safeDirectory(_ url:URL)->Bool {
        guard url.path==canonical(url).path,
              let attr=try? fm.attributesOfItem(atPath:url.path) else{return false}
        return (attr[.type] as? FileAttributeType) == .typeDirectory
    }
    private static func privateStage(_ stage:URL,active:URL)->Bool {
        let name=stage.lastPathComponent
        guard name.hasPrefix(prefix),UUID(uuidString:String(name.dropFirst(prefix.count))) != nil,
              stage.deletingLastPathComponent().path==active.deletingLastPathComponent().path,
              safeDirectory(stage),let attr=try? fm.attributesOfItem(atPath:stage.path),
              let owner=attr[.ownerAccountID] as? NSNumber,owner.uint32Value==geteuid(),
              let mode=attr[.posixPermissions] as? NSNumber,mode.intValue & 0o077==0 else{return false}
        return true
    }
    private static func boundedFile(_ url:URL,limit:Int)->Data? {
        guard url.path==canonical(url).path,let st=try? url.resourceValues(forKeys:[.isRegularFileKey,.fileSizeKey]),
              st.isRegularFile==true,let size=st.fileSize,size>0,size<=limit,
              let data=try? Data(contentsOf:url),data.count==size else{return nil}
        return data
    }
    private static func older(_ previous:Identity,_ installed:Identity)->Bool {
        guard let old=stableVersion(previous.version),let now=stableVersion(installed.version) else{return false}
        return old.lexicographicallyPrecedes(now)
    }
    static func capture(active source:URL,stage sourceStage:URL,identity:(URL)->Identity?=bundleIdentity) {
        let active=canonical(source),stage=sourceStage.standardizedFileURL
        let previous=stage.appendingPathComponent("previous.app",isDirectory:true)
        guard privateStage(stage,active:active),safeDirectory(active),safeDirectory(previous),
              boundedFile(stage.appendingPathComponent("launch.ready"),limit:32)==Data("ready\n".utf8),
              let installed=identity(active),let old=identity(previous),older(old,installed),
              let data=try? JSONEncoder().encode(Receipt(destination:active.path,installed:installed,previous:old)),
              data.count<=8192 else{return}
        try? data.write(to:stage.appendingPathComponent(receiptName),options:.withoutOverwriting)
    }
    static func verifiedBackup(active source:URL,in choice:URL?=nil,identity:(URL)->Identity?=bundleIdentity)->Backup? {
        let active=canonical(source)
        guard safeDirectory(active),active.pathExtension=="app" else{return nil}
        let parent=active.deletingLastPathComponent()
        let candidates:[URL]
        if let choice=choice {candidates=[choice.standardizedFileURL]}
        else {
            // Enumerate names, then rebuild absolute child URLs from the
            // canonical parent. Foundation may return relative directory URLs.
            let names=(try? fm.contentsOfDirectory(atPath:parent.path)) ?? []
            let listed=names.filter{$0.hasPrefix(prefix)}.map{parent.appendingPathComponent($0,isDirectory:true)}
            candidates=Array(listed.sorted {
                let t0=(try? $0.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let t1=(try? $1.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return t0>t1
            }.prefix(24))
        }
        var installed:Identity?
        for stage in candidates {
            let old=stage.appendingPathComponent("previous.app",isDirectory:true)
            guard privateStage(stage,active:active),safeDirectory(old),
                  let data=boundedFile(stage.appendingPathComponent(receiptName),limit:8192),
                  boundedFile(stage.appendingPathComponent("launch.ready"),limit:32)==Data("ready\n".utf8),
                  let receipt=try? JSONDecoder().decode(Receipt.self,from:data),receipt.destination==active.path,
                  older(receipt.previous,receipt.installed) else{continue}
            if installed==nil {installed=identity(active)}
            guard let current=installed,current==receipt.installed,identity(old)==receipt.previous else{continue}
            return Backup(stage:stage,url:old,previousVersion:receipt.previous.version,installedVersion:current.version)
        }
        return nil
    }
    #if MIRROR_UI_TESTS
    static func smokeChecks()->[(String,Bool)] {
        let tmp=canonical(fm.temporaryDirectory).appendingPathComponent("recovery-tests-"+UUID().uuidString,isDirectory:true)
        defer {try? fm.removeItem(at:tmp)}
        let active=tmp.appendingPathComponent("Unimirror.app",isDirectory:true)
        let other=tmp.appendingPathComponent("Other.app",isDirectory:true)
        let stage=tmp.appendingPathComponent(prefix+UUID().uuidString,isDirectory:true)
        let unlinked=tmp.appendingPathComponent(prefix+UUID().uuidString,isDirectory:true)
        let backup=stage.appendingPathComponent("previous.app",isDirectory:true)
        let marker=stage.appendingPathComponent("launch.ready")
        let receipt=stage.appendingPathComponent(receiptName)
        let current=Identity(version:"2.2.9",executableDigest:"current")
        let old=Identity(version:"2.2.8",executableDigest:"old")
        func valid(_ url:URL)->Identity? {url.lastPathComponent=="previous.app" ? old:current}
        do {
            try fm.createDirectory(at:active,withIntermediateDirectories:true)
            try fm.createDirectory(at:other,withIntermediateDirectories:true)
            for folder in [stage,unlinked] {
                try fm.createDirectory(at:folder,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
                try fm.createDirectory(at:folder.appendingPathComponent("previous.app"),withIntermediateDirectories:false)
            }
            let missing=verifiedBackup(active:active,identity:valid)==nil
            capture(active:active,stage:stage,identity:valid)
            let noAck = !fm.fileExists(atPath:receipt.path)
            try Data("ready\n".utf8).write(to:marker)
            capture(active:active,stage:stage,identity:valid)
            let linked=verifiedBackup(active:active,identity:valid)
            let anyOther=verifiedBackup(active:other,identity:valid)==nil
            let changed=verifiedBackup(active:active,identity:{url in
                url.path==backup.path ? Identity(version:old.version,executableDigest:"tampered"):current
            })==nil
            try fm.setAttributes([.posixPermissions:0o755],ofItemAtPath:stage.path)
            let publicStage=verifiedBackup(active:active,in:stage,identity:valid)==nil
            try fm.setAttributes([.posixPermissions:0o700],ofItemAtPath:stage.path)
            let moved=stage.appendingPathComponent("real-backup",isDirectory:true)
            try fm.moveItem(at:backup,to:moved)
            try fm.createSymbolicLink(at:backup,withDestinationURL:moved)
            let linkRejected=verifiedBackup(active:active,in:stage,identity:valid)==nil
            try fm.removeItem(at:backup);try fm.moveItem(at:moved,to:backup)
            try Data(repeating:0x20,count:9000).write(to:receipt)
            let huge=verifiedBackup(active:active,in:stage,identity:valid)==nil
            return [("recovery-legacy-unlinked",missing),("recovery-requires-observed-launch",noAck),
                    ("recovery-finds-linked-previous",linked?.previousVersion=="2.2.8" && linked?.url.path==backup.path),
                    ("recovery-bound-to-app-copy",anyOther),("recovery-checks-prior-identity-again",changed),
                    ("recovery-rejects-public-stage",publicStage),("recovery-rejects-symlink-backup",linkRejected),
                    ("recovery-bounds-receipt-size",huge),("recovery-never-moves-current-bundle",safeDirectory(active))]
        } catch {return [("recovery-fixture",false)]}
    }
    #endif

    static func bundleIdentity(_ url:URL)->Identity? {
        #if arch(arm64)
        let arch="arm64", cpu=CPU_TYPE_ARM64
        #else
        let arch="x86_64", cpu=CPU_TYPE_X86_64
        #endif
        guard let bundle=Bundle(url:url),bundle.bundleIdentifier=="local.iphonemirror.unified",
              let version=bundle.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String,
              stableVersion(version) != nil,
              bundle.object(forInfoDictionaryKey:"MirrorBuildArchitecture") as? String==arch,
              bundle.executableArchitectures?.contains(NSNumber(value:cpu))==true,
              let executable=bundle.executableURL,let data=boundedFile(executable,limit:80_000_000),
              executable.path.hasPrefix(url.path+"/"),fm.isExecutableFile(atPath:executable.path),
              let files=fm.enumerator(at:url,includingPropertiesForKeys:[.isSymbolicLinkKey]) else{return nil}
        for case let file as URL in files {
            if (try? file.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink)==true,
               !canonical(file).path.hasPrefix(url.path+"/"){return nil}
        }
        do {
            try ReleaseUpdater.command("/usr/bin/codesign",["--verify","--deep","--strict",url.path])
        } catch {return nil}
        let digest=SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined()
        return Identity(version:version,executableDigest:digest)
    }
}

// Only numbered stable releases from this repository can replace the app.
// SHA-256 and codesign check integrity. Ad-hoc signing is not Developer ID.
@MainActor final class ReleaseUpdater {
    private weak var window: NSWindow?
    private var busy = false
    private var findingRecovery = false
    var isCheckingOrInstalling: Bool { busy }
    var onState: ((String, Bool) -> Void)?
    var canInstall: () -> Bool = {true}
    private static let repository = "hungdeniubeo/iphone-mirroring"
    init(window: NSWindow) { self.window = window }

    func showRecovery() {
        guard !busy,!findingRecovery,window?.attachedSheet==nil else{return}
        findingRecovery=true
        let app=Bundle.main.bundleURL
        Task { [weak self] in
            let backup=await Task.detached(priority:.utility){UpdateRecovery.verifiedBackup(active:app)}.value
            guard let self=self else{return}
            self.findingRecovery=false
            guard !self.busy,self.window?.attachedSheet==nil else{return}
            let alert=NSAlert();alert.messageText="Update Recovery"
            if let backup=backup {
                alert.informativeText="Installed: v\(backup.installedVersion)\nVerified previous copy: v\(backup.previousVersion)\n\nShow the saved app bundle in Finder. This does not launch or restore it, change your settings, or touch iPhone data."
            }else {
                alert.informativeText="No verified previous copy is linked to this installation. A backup folder alone is not enough to identify a safe previous version. If an older update left a manual backup, this screen does not modify it."
            }
            alert.addButton(withTitle:"Done")
            if let backup=backup {
                alert.addButton(withTitle:"Show Backup in Finder")
                if await self.sheet(alert) == .alertSecondButtonReturn {
                    self.findingRecovery=true
                    let current=await Task.detached(priority:.utility){UpdateRecovery.verifiedBackup(active:app,in:backup.stage)}.value
                    self.findingRecovery=false
                    guard !self.busy,let current=current,current.url.path==backup.url.path,
                          current.previousVersion==backup.previousVersion,current.installedVersion==backup.installedVersion else {
                        self.notice("Backup not available","The saved copy changed or could not be verified. Nothing was opened.");return
                    }
                    NSWorkspace.shared.activateFileViewerSelecting([backup.url])
                }
            }else { _ = await self.sheet(alert) }
        }
    }

    func check() {
        guard !busy,!findingRecovery else { return }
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
    nonisolated fileprivate static func command(_ tool: String, _ arguments: [String]) throws {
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
