import Darwin
import FortiBarCore
import Foundation
import Security

/// The engine copy the helper runs as root. It is trusted only when it and
/// every directory above it are owned by root and writable by nobody else, so
/// no unprivileged process can replace what root executes or loads.
enum Engine {
    static func verify(directory: String = HelperProtocol.engineDirectory) -> String? {
        var ancestor = URL(fileURLWithPath: directory).deletingLastPathComponent()
        while true {
            if let problem = check(ancestor.path, expectDirectory: true) { return problem }
            if ancestor.path == "/" { break }
            ancestor.deleteLastPathComponent()
        }
        if let problem = check(directory, expectDirectory: true) { return problem }
        guard let walker = FileManager.default.enumerator(atPath: directory) else {
            return "\(directory) cannot be read"
        }
        for case let relative as String in walker {
            if let problem = check(directory + "/" + relative, expectDirectory: nil) { return problem }
        }
        guard FileManager.default.isExecutableFile(atPath: HelperProtocol.engineCharon) else {
            return "\(HelperProtocol.engineCharon) is missing"
        }
        return nil
    }

    /// Owned by root, not group/other writable, and no symlinks.
    static func problem(with path: String, expectDirectory: Bool?) -> String? { check(path, expectDirectory: expectDirectory) }

    private static func check(_ path: String, expectDirectory: Bool?) -> String? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return "\(path) is missing" }
        let type = info.st_mode & S_IFMT
        if type == S_IFLNK { return "\(path) is a symlink" }
        if let expectDirectory, expectDirectory != (type == S_IFDIR) { return "\(path) has the wrong type" }
        if info.st_uid != 0 { return "\(path) is not owned by root" }
        if info.st_mode & (S_IWGRP | S_IWOTH) != 0 { return "\(path) is writable by others" }
        return nil
    }

    static var version: String? {
        (try? String(contentsOfFile: HelperProtocol.engineVersionFile, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Decides whether the process at the other end of the socket is the FortiBar
/// app. A UID check alone would let any program of that user drive a root
/// daemon, so the peer must satisfy the designated requirement recorded for
/// the app at install time and run with the hardened runtime (which blocks
/// injecting code into it through DYLD variables or a debugger).
enum ClientTrust {
    private static let csValid: UInt32 = 0x1
    private static let csRuntime: UInt32 = 0x10000
    private static let solLocal: Int32 = 0 // SOL_LOCAL
    private static let localPeerToken: Int32 = 0x006 // LOCAL_PEERTOKEN

    /// The recorded requirement as text, when the file is root-owned and valid.
    static func loadRequirement(path: String = HelperProtocol.clientRequirementFile,
                                requireRootOwned: Bool = true) -> (text: String, requirement: SecRequirement)? {
        if requireRootOwned, Engine.problem(with: path, expectDirectory: false) != nil { return nil }
        guard let text = (try? String(contentsOfFile: path, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, SecCSFlags(), &requirement) == errSecSuccess,
              let requirement else { return nil }
        return (text, requirement)
    }

    /// Read once at startup; installing the helper again restarts it.
    static let installed = loadRequirement()

    /// Nil when the peer is trusted, otherwise why not.
    static func rejection(for socket: Int32, requirement: SecRequirement? = installed?.requirement) -> String? {
        guard let requirement else {
            return "The helper has no FortiBar app on record. Settings → System → Update helper."
        }
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(socket, solLocal, localPeerToken, &token, &length) == 0 else {
            return "Could not identify the calling process."
        }
        let tokenData = withUnsafeBytes(of: &token) { Data($0) }
        var code: SecCode?
        let attributes = [kSecGuestAttributeAudit: tokenData] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, SecCSFlags(), &code) == errSecSuccess, let code else {
            return "Could not read the calling process's signature."
        }
        guard SecCodeCheckValidity(code, SecCSFlags(), requirement) == errSecSuccess else {
            return "This FortiBar build is not the one the helper was installed for (an update changes it). Settings → System → Update helper."
        }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(unsafeBitCast(code, to: SecStaticCode.self),
                                            SecCSFlags(rawValue: kSecCSDynamicInformation), &info) == errSecSuccess,
            let status = (info as? [String: Any])?[kSecCodeInfoStatus as String] as? NSNumber
        else {
            return "Could not read the calling process's code signing status."
        }
        let flags = status.uint32Value
        guard flags & csValid != 0, flags & csRuntime != 0 else {
            return "This FortiBar build lacks the hardened runtime, so the helper refuses it."
        }
        return nil
    }
}
