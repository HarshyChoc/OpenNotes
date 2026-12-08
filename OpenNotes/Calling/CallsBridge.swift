import Foundation

struct CallsStatus: Decodable {
    let configured: Bool
    let verified_phone: String?
    let service_number: String?
    let fixture: Bool?
}

struct RecordedCall: Decodable, Identifiable {
    let call_id: String
    let title: String
    let started_at: Double
    let status: String
    var id: String { call_id }
}

private struct CallsList: Decodable { let calls: [RecordedCall] }
private struct EmptyReply: Decodable {}
struct VerifiedReply: Decodable { let verified: Bool }
struct StartedCallReply: Decodable { let status: String }
private struct ServiceErrorEnvelope: Decodable {
    struct Detail: Decodable { let message: String }
    let error: Detail
}

struct CallsBridge {
    let baseURL: URL

    init?(address: String) {
        guard let url = URL(string: address), let scheme = url.scheme?.lowercased(), let host = url.host,
              scheme == "https" || (scheme == "http" && ["127.0.0.1", "localhost", "[::1]", "::1"].contains(host)),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { return nil }
        baseURL = url
    }

    func status() async throws -> CallsStatus {
        let url = baseURL.appendingPathComponent("v1/calls/status")
        let (data, response) = try await URLSession.shared.data(from: url)
        if (response as? HTTPURLResponse)?.statusCode == 200 {
            return try JSONDecoder().decode(CallsStatus.self, from: data)
        }
        guard (response as? HTTPURLResponse)?.statusCode == 401 else {
            throw NotebookError.message("The calls service is unavailable.")
        }
        return try await json("v1/calls/status")
    }
    func list() async throws -> [RecordedCall] {
        let reply: CallsList = try await json("v1/calls")
        return reply.calls
    }
    func startVerification(phone: String) async throws {
        let _: EmptyReply = try await json("v1/calls/verification/start", ["phone": phone])
    }
    func checkVerification(phone: String, code: String) async throws -> VerifiedReply {
        try await json("v1/calls/verification/check", ["phone": phone, "code": code])
    }
    func startCall(destination: String, callConsent: Bool, recordingConsent: Bool, attempt: String) async throws -> StartedCallReply {
        try await json("v1/calls/start", ["destination": destination, "call_consent": callConsent,
                                          "recording_consent": recordingConsent], key: attempt)
    }

    func recording(_ call: RecordedCall) async throws -> URL {
        let request = try await makeRequest("v1/calls/\(call.id)/recording")
        let (temporary, response) = try await URLSession.shared.download(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, ["audio/mpeg", "audio/mp4"].contains(http.mimeType ?? "") else {
            throw NotebookError.message("The recording is not available to import yet.")
        }
        let target = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + (http.mimeType == "audio/mp4" ? ".m4a" : ".mp3"))
        try FileManager.default.moveItem(at: temporary, to: target)
        return target
    }

    private func makeRequest(_ path: String) async throws -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.timeoutInterval = 90
        let base = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        for (header, value) in try await SharingSession.shared.authorizationHeaders(base: base) {
            request.setValue(value, forHTTPHeaderField: header)
        }
        return request
    }

    private func json<T: Decodable>(_ path: String, _ body: [String: Any]? = nil, key: String? = nil) async throws -> T {
        var request = try await makeRequest(path)
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        if let key { request.setValue(key, forHTTPHeaderField: "Idempotency-Key") }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let detail = try? JSONDecoder().decode(ServiceErrorEnvelope.self, from: data)
            throw NotebookError.message(detail?.error.message ?? "The calls service rejected the request.")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
}
