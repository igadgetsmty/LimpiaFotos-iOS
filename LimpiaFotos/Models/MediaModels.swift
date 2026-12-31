import Foundation
import Photos
import SwiftUI

enum MediaFlag: String, Hashable, CaseIterable {
    case duplicate = "Duplicado"
    case similar = "Similar"
    case blurry = "Borrosa"
    case dark = "Oscura"
    case screenshot = "Captura"
    case heavyVideo = "Video pesado"
}

enum ImageCategory: String, Codable, Hashable, CaseIterable, Identifiable {
    case people = "people"
    case receipts = "receipts"
    case products = "products"
    case screenshots = "screenshots"
    case pets = "pets"
    case food = "food"
    case nature = "nature"
    case sports = "sports"
    case other = "other"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .people: return "Personas / Caras"
        case .receipts: return "Tickets y Recibos"
        case .products: return "Productos"
        case .screenshots: return "Capturas"
        case .pets: return "Mascotas"
        case .food: return "Comida"
        case .nature: return "Paisajes y Viajes"
        case .sports: return "Deportes y Autos"
        case .other: return "Otros"
        }
    }

    var systemImage: String {
        switch self {
        case .people: return "person.2.fill"
        case .receipts: return "doc.text.fill"
        case .products: return "shippingbox.fill"
        case .screenshots: return "iphone"
        case .pets: return "pawprint.fill"
        case .food: return "fork.knife"
        case .nature: return "mountain.2.fill"
        case .sports: return "figure.run"
        case .other: return "photo.on.rectangle"
        }
    }

    var tintColor: Color {
        switch self {
        case .people: return .teal
        case .receipts: return .orange
        case .products: return .purple
        case .screenshots: return .blue
        case .pets: return .brown
        case .food: return .pink
        case .nature: return .green
        case .sports: return .indigo
        case .other: return .gray
        }
    }
}

struct PersonCluster: Identifiable {
    let id: String
    let representativeItemId: String
    let representativeFaceBox: CGRect?
    let displayName: String
    let itemIds: [String]
    let totalBytes: Int64
}

struct MediaItem: Identifiable, Hashable {
    let id: String // PHAsset.localIdentifier
    let asset: PHAsset
    let filename: String
    let isVideo: Bool
    var sizeBytes: Int64
    let pixelWidth: Int
    let pixelHeight: Int
    let duration: TimeInterval
    let creationDate: Date?
    let isScreenshot: Bool
    var isCloudOnly: Bool

    var sharpness: Double = 0
    var brightness: Double = 128
    var darkRatio: Double = 0
    var qualityScore: Double = 50
    var hasQualityAnalyzed: Bool = false
    var isBlurry: Bool = false
    var isDark: Bool = false
    var sha256: String?
    var category: ImageCategory = .other
    var faceCount: Int = 0
    var isFromWhatsApp: Bool = false
    var flags: Set<MediaFlag> = []

    var resolutionLabel: String {
        if pixelWidth == 0 || pixelHeight == 0 { return "" }
        let longSide = max(pixelWidth, pixelHeight)
        if isVideo {
            if longSide >= 3800 { return "4K" }
            if longSide >= 1900 { return "1080p" }
            if longSide >= 1200 { return "720p" }
        }
        return "\(pixelWidth)×\(pixelHeight)"
    }

    static func == (lhs: MediaItem, rhs: MediaItem) -> Bool {
        lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

struct DuplicateGroup: Identifiable {
    let id: String
    let sha256: String
    let isVideo: Bool
    let sizeBytes: Int64
    let wastedBytes: Int64
    let recommendedKeepId: String
    let itemIds: [String]
}

struct SimilarGroup: Identifiable {
    let id: String
    let bestItemId: String
    let reclaimableBytes: Int64
    let itemIds: [String]
}

struct SocialAlbumGroup: Identifiable {
    let id: String
    let title: String
    let itemIds: [String]
    let totalBytes: Int64
    let photosCount: Int
    let videosCount: Int
    let systemImage: String
    let tintColor: Color
}

struct AnalysisSettings {
    /// Vision feature print distance threshold (lower = stricter). Good range: 0.25 ... 0.70
    var similarityThreshold: Float = 0.48
    /// Laplacian variance threshold below which a photo is flagged as blurry
    var blurThreshold: Double = 55.0
    /// Mean luminance (0-255) below which a photo is flagged as dark
    var darkThreshold: Double = 42.0
    /// Minimum video size in MB to highlight as "Video pesado"
    var heavyVideoMinMB: Double = 50.0
    /// FaceNet 128-D L2 distance threshold (range 0.75...1.20; 0.98 = ~96% recall / 0.03% FAR)
    var faceDistanceThreshold: Float = 0.98
}

enum SwipeFilter: String, CaseIterable, Identifiable {
    case suggested = "Sugeridas"
    case icloud = "iCloud"
    case whatsapp = "WhatsApp"
    case all = "Todo"
    case receipts = "Recibos/Docs"
    case blurryDark = "Borrosas/Oscuras"
    case screenshots = "Capturas"
    case videos = "Videos"

    var id: String { rawValue }
}

enum Formatters {
    static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useKB, .useMB, .useGB]
        return f
    }()

    static func bytes(_ value: Int64) -> String {
        byteFormatter.string(fromByteCount: max(0, value))
    }

    static func duration(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00" }
        let total = Int(seconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }
}
