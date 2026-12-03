// Ported from AiTerm (app/Sources/AiTermCore/Updates/UpdateStager.swift), GPLv3, Laurens D'Hondt.
import Foundation
import Security

/// Turns a downloaded disk image into an app that is safe to install: copied out of the mounted
/// image into `<directory>/<version>/Shellforge.app`, and accepted only if it is Shellforge, is the
/// version the release named, and is signed by the same certificate as the running app. That last
/// check does the integrity work, so releases carry no checksum. Any failure leaves no staging
/// folder behind and reports `.unverified` — the reason goes nowhere a user could act on it.
///
/// The image must hold one app at its top level. Its name is not checked (the build's product is
/// `iTerm2.app` until the release renames it); its identifier, version and signature are.
///
/// Nothing touches the copy until its signature holds: the quarantine comes off only after, and
/// then without following a symbolic link, so a doctored image cannot reach past its own bundle.
/// The bundle may hold no link that leads out of it, and the app itself may not be one.
public struct UpdateStager: Sendable {
    public let expectedIdentifier: String
    /// The running app's designated requirement, as `codesign -d -r-` prints it.
    public let requirement: String

    public init(expectedIdentifier: String, requirement: String) {
        self.expectedIdentifier = expectedIdentifier; self.requirement = requirement
    }

    public func stage(dmg: URL, version: ReleaseVersion, in directory: URL) throws -> URL {
        let fm = FileManager.default
        let folder = directory.appendingPathComponent(version.description, isDirectory: true)
        try? fm.removeItem(at: folder)
        do {
            // Only this user may look into or change what waits to be installed.
            try Self.makePrivateFolder(directory)
            try Self.makePrivateFolder(folder)
            let app = folder.appendingPathComponent("Shellforge.app")
            try Self.mounted(dmg, at: directory.appendingPathComponent(".mount-\(UUID().uuidString)", isDirectory: true)) { volume in
                let apps = try fm.contentsOfDirectory(atPath: volume.path).filter { $0.hasSuffix(".app") }
                guard apps.count == 1 else { throw UpdateError.unverified }
                let source = volume.appendingPathComponent(apps[0])
                guard !Self.isSymbolicLink(source) else { throw UpdateError.unverified }
                try Self.run("/usr/bin/ditto", [source.path, app.path])
            }
            guard !Self.isSymbolicLink(app), Self.linksStayInside(app) else { throw UpdateError.unverified }
            guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
                  info["CFBundleIdentifier"] as? String == expectedIdentifier,
                  (info["CFBundleShortVersionString"] as? String).flatMap(ReleaseVersion.init) == version
            else { throw UpdateError.unverified }
            try Self.verify(app, against: requirement)
            // Without the quarantine a download carries: the swapped-in app opens as the old one did.
            // The attribute is not part of the signature. `-s`: a link loses it, never its target.
            try Self.run("/usr/bin/xattr", ["-drs", "com.apple.quarantine", app.path])
            return app
        } catch {
            try? fm.removeItem(at: folder)
            throw UpdateError.unverified
        }
    }

    /// Mounts the image read-only, hidden from Finder and the Desktop, runs `body` on its volume
    /// and always detaches it again. `hdiutil attach` checks the image's own checksum first.
    private static func mounted(_ dmg: URL, at mount: URL, _ body: (URL) throws -> Void) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: mount, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: mount) }
        try run("/usr/bin/hdiutil", ["attach", "-quiet", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mount.path, dmg.path])
        defer { _ = try? ChildProcess.run("/usr/bin/hdiutil", ["detach", "-quiet", "-force", mount.path], environment: environment, timeout: 60) }
        try body(mount)
    }

    /// The running process's designated requirement, taken from the code the kernel loaded rather
    /// than from whatever bundle is on disk now, which anything running as this user could have
    /// changed since launch: the running code is checked against it, which holds only while the
    /// signature it was read from is the one the kernel validated at launch. An ad-hoc app's
    /// requirement is its own `cdhash`; a certificate-signed one names the identifier and the
    /// certificate.
    public static func runningRequirement() throws -> String {
        var code: SecCode?
        var requirement: SecRequirement?
        var text: CFString?
        // A running `SecCode` is accepted wherever a `SecStaticCode` is; Swift types them apart.
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyDesignatedRequirement(unsafeBitCast(code, to: SecStaticCode.self), [], &requirement) == errSecSuccess,
              let requirement,
              SecCodeCheckValidity(code, [], requirement) == errSecSuccess,
              SecRequirementCopyString(requirement, [], &text) == errSecSuccess, let text
        else { throw UpdateError.unverified }
        return text as String
    }

    /// The whole bundle, every architecture and every piece of nested code, strictly signed and
    /// meeting `requirement`.
    static func verify(_ app: URL, against requirement: String) throws {
        var code: SecStaticCode?
        var compiled: SecRequirement?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirement as CFString, [], &compiled) == errSecSuccess, let compiled
        else { throw UpdateError.unverified }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        var error: Unmanaged<CFError>?
        let status = SecStaticCodeCheckValidityWithErrors(code, flags, compiled, &error)
        guard status == errSecSuccess else {
            let reason = error.map { String(describing: $0.takeRetainedValue()) } ?? "status \(status)"
            updatesLog.error("The staged update's signature does not hold: \(reason)")
            throw UpdateError.unverified
        }
    }

    static func isSymbolicLink(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeSymbolicLink
    }

    /// Whether every symbolic link in `bundle` resolves to something inside it. A framework's
    /// `Versions/Current` does; a link to the user's home, or one that leads nowhere, does not.
    static func linksStayInside(_ bundle: URL) -> Bool {
        guard let root = realPath(bundle.path),
              let walker = FileManager.default.enumerator(at: bundle, includingPropertiesForKeys: [.isSymbolicLinkKey])
        else { return false }
        for case let item as URL in walker where (try? item.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            guard let target = realPath(item.path), target.hasPrefix(root + "/") else { return false }
        }
        return true
    }

    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func makePrivateFolder(_ url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    /// System tools at absolute paths: the app's own environment, minus its launch identity.
    private static var environment: [String: String] { UpdateInstaller.withoutLaunchIdentity(ProcessInfo.processInfo.environment) }

    private static func run(_ tool: String, _ arguments: [String]) throws {
        let output = try ChildProcess.run(tool, arguments, environment: environment, timeout: 120)
        guard output.status == 0, !output.timedOut else { throw UpdateError.unverified }
    }
}
