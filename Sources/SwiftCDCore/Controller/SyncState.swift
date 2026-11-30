import Foundation

/// Stores the Application definition at sync time too, so the record can be ignored once the definition changes.
struct SyncState: Codable, Equatable {
    var app: Application
    var lastSyncedRevision: String
    var lastSyncedAt: Date

    static func load(from file: URL) -> SyncState? {
        guard let data = try? Data(contentsOf: file) else {
            return nil
        }
        return try? APICoding.decoder.decode(SyncState.self, from: data)
    }

    func save(to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try APICoding.encoder.encode(self).write(to: file, options: .atomic)
    }
}
