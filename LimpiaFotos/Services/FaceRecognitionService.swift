import CoreGraphics
import CoreImage
import CoreML
import FaceKit
import Photos
import SwiftUI
import UIKit

/// Persisted 128-D L2-normalized FaceNet embedding + normalized top-left bounding box.
struct CachedFaceDescriptor: Codable, Hashable {
    let embedding: [Float]
    let boxX: Double
    let boxY: Double
    let boxW: Double
    let boxH: Double

    var boxTopLeft: CGRect {
        CGRect(x: boxX, y: boxY, width: boxW, height: boxH)
    }

    init(embedding: [Float], boxTopLeft: CGRect) {
        self.embedding = embedding
        self.boxX = Double(boxTopLeft.origin.x)
        self.boxY = Double(boxTopLeft.origin.y)
        self.boxW = Double(boxTopLeft.size.width)
        self.boxH = Double(boxTopLeft.size.height)
    }
}

/// On-device FaceNet (InceptionResNetV1 fp16 Core ML) face alignment + 128-D embedding extractor.
final class FaceRecognitionService {
    static let shared = FaceRecognitionService()

    private let lock = NSLock()
    private let detector = FaceDetector()
    private let aligner = FaceAligner(outputSize: 160, margin: 0.12, correctsRoll: true)
    private let renderer = FaceRenderer()
    private var embedder: FaceEmbedder?
    private var didFailInit = false

    private init() {}

    private func getEmbedder() -> FaceEmbedder? {
        lock.lock()
        defer { lock.unlock() }
        if let embedder { return embedder }
        if didFailInit { return nil }
        do {
            let config = MLModelConfiguration()
            config.computeUnits = .all
            let loaded = try FaceEmbedder(configuration: config)
            self.embedder = loaded
            return loaded
        } catch {
            didFailInit = true
            return nil
        }
    }

    /// Detects up to `maxFaces` usable faces in an upright CGImage, aligns each by eye landmarks,
    /// and returns 128-D L2-normalized FaceNet embeddings alongside top-left normalized face boxes.
    func extractFaces(from cgImage: CGImage, maxFaces: Int = 5) -> [CachedFaceDescriptor] {
        guard let embedder = getEmbedder() else { return [] }
        let ciImage = CIImage(cgImage: cgImage)
        guard let detected = try? detector.detect(in: ciImage), !detected.isEmpty else {
            return []
        }

        // Keep usable faces (filter tiny noisy detections), largest faces first
        let usable = detected
            .filter { face in
                let area = face.boundingBox.width * face.boundingBox.height
                return area >= 0.0035 && face.confidence >= 0.45
            }
            .sorted { a, b in
                (a.boundingBox.width * a.boundingBox.height) > (b.boundingBox.width * b.boundingBox.height)
            }
            .prefix(maxFaces)

        var results: [CachedFaceDescriptor] = []
        results.reserveCapacity(usable.count)

        for face in usable {
            autoreleasepool {
                let aligned = aligner.align(face, in: ciImage)
                guard let crop = renderer.cgImage(from: aligned),
                      let emb = try? embedder.embedding(for: crop) else {
                    return
                }
                results.append(CachedFaceDescriptor(
                    embedding: emb.values,
                    boxTopLeft: face.boundingBoxTopLeft
                ))
            }
        }
        return results
    }

    /// Euclidean L2 distance between two 128-D L2-normalized embeddings (range 0...2; lower = same person).
    static func l2Distance(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 2.0 }
        var sum: Float = 0
        for i in 0..<a.count {
            let d = a[i] - b[i]
            sum += d * d
        }
        return sum.squareRoot()
    }

    /// L2-normalized mean centroid of a set of face embeddings.
    static func normalizedMean(_ vectors: [[Float]]) -> [Float] {
        guard let first = vectors.first, !first.isEmpty else { return [] }
        let dim = first.count
        var acc = [Float](repeating: 0, count: dim)
        for v in vectors where v.count == dim {
            for i in 0..<dim {
                acc[i] += v[i]
            }
        }
        var normSq: Float = 0
        for i in 0..<dim { normSq += acc[i] * acc[i] }
        let norm = normSq.squareRoot()
        guard norm > 0 else { return first }
        for i in 0..<dim { acc[i] /= norm }
        return acc
    }
}

/// Circular SwiftUI avatar that crops tightly around a detected face box (just like Apple Photos People).
struct FaceAvatarView: View {
    let asset: PHAsset
    let faceBoxTopLeft: CGRect?
    var size: CGFloat = 86

    @State private var croppedImage: UIImage?
    @State private var loadedKey: String = ""
    @State private var requestID: PHImageRequestID = PHInvalidImageRequestID

    private var currentKey: String {
        let boxStr = faceBoxTopLeft.map {
            String(format: "%.3f_%.3f_%.3f_%.3f", $0.origin.x, $0.origin.y, $0.size.width, $0.size.height)
        } ?? "full"
        return "\(asset.localIdentifier)_\(boxStr)"
    }

    var body: some View {
        ZStack {
            Color(.secondarySystemFill)
            if let croppedImage, loadedKey == currentKey {
                Image(uiImage: croppedImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "person.fill")
                    .font(.title2)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .clipped()
        .clipShape(Circle())
        .onAppear { load() }
        .onDisappear { cancel() }
        .onChange(of: currentKey) { _ in
            cancel()
            croppedImage = nil
            loadedKey = ""
            load()
        }
    }

    private func load() {
        let expectedKey = currentKey
        let targetBox = faceBoxTopLeft

        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true

        requestID = PHImageManager.default().requestImage(
            for: asset,
            targetSize: CGSize(width: 480, height: 480),
            contentMode: .aspectFit,
            options: options
        ) { image, info in
            let isCancelled = (info?[PHImageCancelledKey] as? Bool) ?? false
            guard !isCancelled, let image else { return }

            let finalImg: UIImage
            if let box = targetBox, let cropped = Self.cropFacePortrait(from: image, boxTopLeft: box) {
                finalImg = cropped
            } else {
                finalImg = image
            }

            DispatchQueue.main.async {
                guard self.currentKey == expectedKey else { return }
                self.croppedImage = finalImg
                self.loadedKey = expectedKey
            }
        }
    }

    private func cancel() {
        if requestID != PHInvalidImageRequestID {
            PHImageManager.default().cancelImageRequest(requestID)
            requestID = PHInvalidImageRequestID
        }
    }

    private static func cropFacePortrait(from image: UIImage, boxTopLeft: CGRect) -> UIImage? {
        let uprightCG: CGImage?
        if image.imageOrientation == .up {
            uprightCG = image.cgImage
        } else {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let r = UIGraphicsImageRenderer(size: image.size, format: format)
            uprightCG = r.image { _ in
                image.draw(in: CGRect(origin: .zero, size: image.size))
            }.cgImage
        }
        guard let cg = uprightCG else { return nil }
        let imgW = CGFloat(cg.width)
        let imgH = CGFloat(cg.height)
        guard imgW > 0, imgH > 0 else { return nil }

        let faceW = boxTopLeft.width * imgW
        let faceH = boxTopLeft.height * imgH
        let cx = (boxTopLeft.origin.x + boxTopLeft.width * 0.5) * imgW
        let cy = (boxTopLeft.origin.y + boxTopLeft.height * 0.48) * imgH
        let side = max(faceW, faceH) * 1.65

        let x = max(0, min(imgW - 1, cx - side * 0.5))
        let y = max(0, min(imgH - 1, cy - side * 0.5))
        let w = min(imgW - x, side)
        let h = min(imgH - y, side)
        guard w >= 16, h >= 16 else { return nil }

        guard let cropped = cg.cropping(to: CGRect(x: x, y: y, width: w, height: h).integral) else {
            return nil
        }
        return UIImage(cgImage: cropped, scale: image.scale, orientation: .up)
    }
}
