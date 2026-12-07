import AVFoundation
import Foundation

/// A durable audio segment plus its position in the complete recording timeline.
struct AudioChunk: Codable, Identifiable, Equatable {
    let id: UUID
    let url: URL
    let startOffset: TimeInterval
    let duration: TimeInterval
    let byteCount: Int64

    init(id: UUID = UUID(), url: URL, startOffset: TimeInterval, duration: TimeInterval, byteCount: Int64? = nil) {
        self.id = id
        self.url = url
        self.startOffset = startOffset
        self.duration = duration
        self.byteCount = byteCount ?? ((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0)
    }
}

enum AudioChunkError: LocalizedError {
    case missingFile(URL)
    case exportFailed(String)
    case invalidAudio
    case cannotSplit

    var errorDescription: String? {
        switch self {
        case .missingFile(let url): return "Recording audio is missing: \(url.lastPathComponent)"
        case .exportFailed(let reason): return "Could not prepare an audio upload: \(reason)"
        case .invalidAudio: return "The recording contains no readable audio. Your original file has been retained."
        case .cannotSplit: return "The recording contains a section that is too large to upload."
        }
    }
}

/// Prepares sequential, independently decodable M4A files below the server's 25 MB limit.
/// The default 24 MB ceiling leaves room for multipart framing and filename metadata.
enum AudioChunks {
    static let defaultMaximumBytes = 24 * 1_000_000

    static func duration(of url: URL) async -> Double {
        guard let duration = try? await AVURLAsset(url: url).load(.duration).seconds, duration.isFinite else { return 0 }
        return duration
    }

    static func prepare(url: URL, directory: URL) async throws -> [URL] {
        let info = try url.resourceValues(forKeys: [.fileSizeKey])
        let seconds = await duration(of: url)
        guard let size = info.fileSize, size > 0, seconds > 0 else { throw AudioChunkError.invalidAudio }
        if url.pathExtension.lowercased() == "m4a", size <= defaultMaximumBytes { return [url] }

        // This directory belongs to one immutable, imported source. Keep completed exports for retry.
        let manifestURL = directory.appendingPathComponent("uploads.json")
        if let data = try? Data(contentsOf: manifestURL),
           let names = try? JSONDecoder().decode([String].self, from: data), !names.isEmpty {
            let files = names.map { directory.appendingPathComponent($0) }
            if zip(names, files).allSatisfy({ name, file in
                name == file.lastPathComponent && FileManager.default.fileExists(atPath: file.path)
            }) { return files }
        }
        let source = AudioChunk(url: url, startOffset: 0, duration: seconds)
        let files = try await makeChunks(from: [source], in: directory).map(\.url)
        try JSONEncoder().encode(files.map(\.lastPathComponent)).write(to: manifestURL, options: .atomic)
        return files
    }

    static func makeChunks(from segments: [AudioChunk], in directory: URL, maximumBytes: Int = defaultMaximumBytes) async throws -> [AudioChunk] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var result: [AudioChunk] = []
        for segment in segments.sorted(by: { $0.startOffset < $1.startOffset }) {
            guard FileManager.default.fileExists(atPath: segment.url.path) else { throw AudioChunkError.missingFile(segment.url) }
            let asset = AVURLAsset(url: segment.url)
            let duration = try await asset.load(.duration).seconds
            let expanded = try await exportFitting(asset: asset, sourceOffset: 0, duration: duration, in: directory, maximumBytes: maximumBytes)
            var offset = segment.startOffset
            for item in expanded { result.append(AudioChunk(url: item.url, startOffset: offset, duration: item.duration)); offset += item.duration }
        }
        return result
    }

    private static func exportFitting(asset: AVAsset, sourceOffset: TimeInterval, duration: TimeInterval, in directory: URL, maximumBytes: Int) async throws -> [(url: URL, duration: TimeInterval)] {
        guard duration.isFinite, duration > 0 else { throw AudioChunkError.invalidAudio }
        let output = directory.appendingPathComponent("chunk-\(UUID().uuidString).m4a")
        try await export(asset: asset, range: CMTimeRange(start: CMTime(seconds: sourceOffset, preferredTimescale: 600), duration: CMTime(seconds: duration, preferredTimescale: 600)), to: output)
        let size = (try output.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if size <= maximumBytes { return [(output, duration)] }
        try? FileManager.default.removeItem(at: output)
        guard duration > 0.25 else { throw AudioChunkError.cannotSplit }
        let half = duration / 2
        let first = try await exportFitting(asset: asset, sourceOffset: sourceOffset, duration: half, in: directory, maximumBytes: maximumBytes)
        let second = try await exportFitting(asset: asset, sourceOffset: sourceOffset + half, duration: duration - half, in: directory, maximumBytes: maximumBytes)
        return first + second
    }

    private static func export(asset: AVAsset, range: CMTimeRange, to url: URL) async throws {
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else { throw AudioChunkError.exportFailed("M4A export is unavailable.") }
        session.timeRange = range
        do { try await session.export(to: url, as: .m4a) }
        catch {
            try? FileManager.default.removeItem(at: url)
            throw AudioChunkError.exportFailed(error.localizedDescription)
        }
    }
}
