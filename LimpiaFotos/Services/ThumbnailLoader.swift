import AVFoundation
import Photos
import SwiftUI
import UIKit

/// Async SwiftUI thumbnail view backed by PHCachingImageManager.
struct AssetThumbnailView: View {
    let asset: PHAsset
    var targetSize: CGSize = CGSize(width: 320, height: 320)
    var contentMode: ContentMode = .fill

    @State private var image: UIImage?
    @State private var loadedAssetId: String = ""
    @State private var requestID: PHImageRequestID = PHInvalidImageRequestID
    @State private var loadGeneration: Int = 0

    var body: some View {
        ZStack {
            Color(.secondarySystemFill)
            if let image, loadedAssetId == asset.localIdentifier {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else {
                Image(systemName: asset.mediaType == .video ? "video.fill" : "photo")
                    .foregroundStyle(.secondary)
            }
        }
        .onAppear { load(for: asset) }
        .onDisappear { cancel() }
        .onChange(of: asset.localIdentifier) { _ in
            cancel()
            image = nil
            loadedAssetId = ""
            load(for: asset)
        }
    }

    private func load(for targetAsset: PHAsset) {
        let requestedId = targetAsset.localIdentifier
        loadGeneration += 1
        let expectedGen = loadGeneration

        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true

        let scale = UIScreen.main.scale
        let pxSize = CGSize(width: targetSize.width * scale, height: targetSize.height * scale)

        requestID = PHImageManager.default().requestImage(
            for: targetAsset,
            targetSize: pxSize,
            contentMode: contentMode == .fill ? .aspectFill : .aspectFit,
            options: options
        ) { result, info in
            let isCancelled = (info?[PHImageCancelledKey] as? Bool) ?? false
            guard !isCancelled, let result else { return }
            DispatchQueue.main.async {
                guard self.loadGeneration == expectedGen,
                      self.asset.localIdentifier == requestedId else {
                    return
                }
                self.image = result
                self.loadedAssetId = requestedId
            }
        }
    }

    private func cancel() {
        loadGeneration += 1
        if requestID != PHInvalidImageRequestID {
            PHImageManager.default().cancelImageRequest(requestID)
            requestID = PHInvalidImageRequestID
        }
    }
}

enum VideoLoader {
    static func loadPlayerItem(for asset: PHAsset) async -> AVPlayerItem? {
        await withCheckedContinuation { continuation in
            let options = PHVideoRequestOptions()
            options.deliveryMode = .automatic
            options.isNetworkAccessAllowed = true

            let lock = NSLock()
            var resumed = false

            PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { playerItem, _ in
                lock.lock()
                defer { lock.unlock() }
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: playerItem)
            }
        }
    }
}
