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
    @State private var requestID: PHImageRequestID = PHInvalidImageRequestID

    var body: some View {
        ZStack {
            Color(.secondarySystemFill)
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else {
                Image(systemName: asset.mediaType == .video ? "video.fill" : "photo")
                    .foregroundStyle(.secondary)
            }
        }
        .onAppear { load() }
        .onDisappear { cancel() }
        .onChange(of: asset.localIdentifier) { _ in
            cancel()
            image = nil
            load()
        }
    }

    private func load() {
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true

        let scale = UIScreen.main.scale
        let pxSize = CGSize(width: targetSize.width * scale, height: targetSize.height * scale)

        requestID = PHImageManager.default().requestImage(
            for: asset,
            targetSize: pxSize,
            contentMode: contentMode == .fill ? .aspectFill : .aspectFit,
            options: options
        ) { result, _ in
            if let result {
                DispatchQueue.main.async {
                    self.image = result
                }
            }
        }
    }

    private func cancel() {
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
