import Foundation

struct CachedMediaRecord: Codable {
    let id: String
    let filename: String
    let sizeBytes: Int64
    let isCloudOnly: Bool
    let sha256: String?
    let sharpness: Double
    let brightness: Double
    let darkRatio: Double
    let qualityScore: Double
    let hasQualityAnalyzed: Bool
    let category: ImageCategory
    let faceCount: Int
}

struct AnalysisCachePayload: Codable {
    let schemaVersion: Int
    let savedAt: Date
    let records: [String: CachedMediaRecord]
    let similarGroupIds: [[String]]
    let personClusterIds: [[String]]?
    let faceDescriptors: [String: [CachedFaceDescriptor]]?
}

enum AnalysisCache {
    static let currentSchemaVersion = 1

    private static var cacheFileURL: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = base.appendingPathComponent("LimpiaFotos", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("analysis_cache_v1.json")
    }

    static func load() -> AnalysisCachePayload? {
        guard let url = cacheFileURL,
              FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let payload = try decoder.decode(AnalysisCachePayload.self, from: data)
            guard payload.schemaVersion == currentSchemaVersion else { return nil }
            return payload
        } catch {
            return nil
        }
    }

    static func save(
        items: [MediaItem],
        similarGroups: [SimilarGroup],
        personClusters: [PersonCluster] = [],
        faceDescriptors: [String: [CachedFaceDescriptor]] = [:]
    ) {
        guard let url = cacheFileURL else { return }
        var records: [String: CachedMediaRecord] = [:]
        records.reserveCapacity(items.count)
        for item in items {
            records[item.id] = CachedMediaRecord(
                id: item.id,
                filename: item.filename,
                sizeBytes: item.sizeBytes,
                isCloudOnly: item.isCloudOnly,
                sha256: item.sha256,
                sharpness: item.sharpness,
                brightness: item.brightness,
                darkRatio: item.darkRatio,
                qualityScore: item.qualityScore,
                hasQualityAnalyzed: item.hasQualityAnalyzed,
                category: item.category,
                faceCount: item.faceCount
            )
        }
        let payload = AnalysisCachePayload(
            schemaVersion: currentSchemaVersion,
            savedAt: Date(),
            records: records,
            similarGroupIds: similarGroups.map(\.itemIds),
            personClusterIds: personClusters.map(\.itemIds),
            faceDescriptors: faceDescriptors.isEmpty ? nil : faceDescriptors
        )
        Task.detached(priority: .utility) {
            do {
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                let data = try encoder.encode(payload)
                try data.write(to: url, options: .atomic)
            } catch {
                // Ignore non-fatal cache write errors
            }
        }
    }

    static func clear() {
        guard let url = cacheFileURL else { return }
        try? FileManager.default.removeItem(at: url)
    }
}
