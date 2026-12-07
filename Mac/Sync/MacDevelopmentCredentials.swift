import Foundation
import Security
import CryptoKit

// Local ad-hoc builds have a different Keychain identity after each relink.
// Keep those builds' device credentials in a per-user, backup-excluded directory.
// Signed releases use the normal Keychain code path in SharingSession.
enum MacDevelopmentCredentials {
    static let needed: Bool = {
        #if DEBUG
        if !SyncPreferences.scope.isEmpty { return true }
        #endif
        var code: SecCode?
        var executable: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &executable) == errSecSuccess, let executable,
              SecCodeCopySigningInformation(executable, [], &info) == errSecSuccess,
              let properties = info as? [String: Any] else { return true }
        return properties[kSecCodeInfoTeamIdentifier as String] == nil
    }()

    private static let directory = Result<URL, Error> {
        let files = FileManager.default
        var parent = try files.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        #if DEBUG
        if !SyncPreferences.scope.isEmpty, let path = ProcessInfo.processInfo.environment["OPENNOTES_MAC_QA_ROOT"],
           path.hasPrefix("/") { parent = URL(fileURLWithPath: path, isDirectory: true) }
        #endif
        var root = parent.appendingPathComponent("OpenNotesMac-Credentials" + SyncPreferences.scope, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let attrs = try files.attributesOfItem(atPath: root.path)
        guard attrs[.type] as? FileAttributeType == .typeDirectory,
              (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid(),
              (attrs[.posixPermissions] as? NSNumber)?.intValue == 0o700 else { throw SharingError.credentialStorage }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)
        return root
    }

    private static func path(_ key: String) throws -> URL {
        let root = try directory.get()
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return root.appendingPathComponent(digest)
    }

    static func read(_ key: String) throws -> String? {
        let file = try path(key)
        do { return try String(contentsOf: file, encoding: .utf8) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    static func save(_ value: String, key: String) throws {
        let file = try path(key)
        try Data(value.utf8).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    static func remove(_ key: String) throws {
        let file = try path(key)
        do { try FileManager.default.removeItem(at: file) }
        catch CocoaError.fileNoSuchFile { return }
    }
}
