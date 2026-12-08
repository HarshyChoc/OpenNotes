import Foundation

/// A locally installed development gateway may be restarted by the Mac app.
/// A hosted origin always belongs to the operator of that server.
@MainActor enum MacLocalGateway {
    private struct Installation: Decodable {
        let directory: URL
        let interpreter: URL
        enum CodingKeys: CodingKey { case directory, interpreter }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            directory = URL(fileURLWithPath: try c.decode(String.self, forKey: .directory), isDirectory: true)
            interpreter = URL(fileURLWithPath: try c.decode(String.self, forKey: .interpreter))
        }
    }
    private static var runner: Process?
    private static var launching = false

    static func connect(_ store: NotesStore) async {
        guard !launching else { return }
        let origin = store.gatewayURL
        guard origin == "http://127.0.0.1:8765", SyncPreferences.scope.isEmpty,
              ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
              let gateway = try? OpenAIGateway(baseURL: origin) else {
            await store.checkConnection()
            return
        }
        launching = true
        defer { launching = false }
        do {
            let status = try await gateway.status()
            if store.gatewayURL == origin { store.gatewayStatus = status }
            return
        } catch let error as URLError where error.code == .cannotConnectToHost {
            // Only a refused loopback connection calls for a local process.
        } catch {
            if store.gatewayURL == origin { store.gatewayStatus = error.localizedDescription }
            return
        }
        guard store.gatewayURL == origin else { return }
        if runner?.isRunning != true {
            do { runner = try launchInstalledServer() }
            catch {
                store.gatewayStatus = "Local gateway offline. Start it from the OpenNotes project using scripts/run-mac."
                return
            }
        }
        for _ in 0..<16 {
            if Task.isCancelled || store.gatewayURL != origin { return }
            try? await Task.sleep(for: .milliseconds(250))
            if let status = try? await gateway.status() {
                if store.gatewayURL == origin { store.gatewayStatus = status }
                return
            }
        }
        store.gatewayStatus = "The local gateway could not start. Check its Python installation and retry."
    }

    private static func launchInstalledServer() throws -> Process {
        let files = FileManager.default
        let config = files.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/OpenNotesGateway/local.json")
        let attrs = try files.attributesOfItem(atPath: config.path)
        guard (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              (attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600, attrs[.type] as? FileAttributeType == .typeRegular else {
            throw CocoaError(.fileReadNoPermission)
        }
        let entry = try JSONDecoder().decode(Installation.self, from: Data(contentsOf: config))
        guard files.isExecutableFile(atPath: entry.interpreter.path),
              files.fileExists(atPath: entry.directory.appendingPathComponent("opennotes_server/__main__.py").path) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let process = Process()
        process.executableURL = entry.interpreter
        process.arguments = ["-m", "opennotes_server"]
        process.currentDirectoryURL = entry.directory
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }
}
