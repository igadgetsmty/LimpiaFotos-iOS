import AVKit
import SwiftUI

struct MediaPreviewSheet: View {
    let item: MediaItem
    let defaultReason: String

    @EnvironmentObject private var analyzer: PhotoAnalyzer
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?

    private var isQueued: Bool {
        analyzer.trashQueue.contains(item.id)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ZStack {
                    Color.black
                    if item.isVideo {
                        if let player {
                            VideoPlayer(player: player)
                        } else {
                            ProgressView("Cargando video...")
                                .tint(.white)
                                .foregroundStyle(.white)
                        }
                    } else {
                        AssetThumbnailView(
                            asset: item.asset,
                            targetSize: CGSize(width: 1200, height: 1200),
                            contentMode: .fit
                        )
                        .id(item.id)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.filename)
                                .font(.headline)
                                .lineLimit(1)
                            Text(metaLine)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(Formatters.bytes(item.sizeBytes))
                            .font(.headline.monospacedDigit())
                    }

                    if !item.isVideo {
                        HStack(spacing: 12) {
                            Label("Nitidez: \(Int(item.sharpness))", systemImage: "camera.metering.center.weighted")
                            Label("Luz: \(Int(item.brightness))", systemImage: "sun.max")
                            Label("Calidad: \(Int(item.qualityScore))", systemImage: "star.fill")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }

                    Button {
                        analyzer.toggleTrash(item.id, reason: defaultReason)
                        let gen = UIImpactFeedbackGenerator(style: .medium)
                        gen.impactOccurred()
                    } label: {
                        Label(
                            isQueued ? "Quitar de la papelera" : "Enviar a papelera segura",
                            systemImage: isQueued ? "arrow.uturn.backward" : "trash"
                        )
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(isQueued ? .secondary : .red)
                }
                .padding()
                .background(Color(.systemBackground))
            }
            .navigationTitle(item.isVideo ? "Video" : "Foto")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Cerrar") { dismiss() }
                }
            }
            .task {
                if item.isVideo {
                    if let playerItem = await VideoLoader.loadPlayerItem(for: item.asset) {
                        let avPlayer = AVPlayer(playerItem: playerItem)
                        self.player = avPlayer
                        avPlayer.play()
                    }
                }
            }
            .onDisappear {
                player?.pause()
                player = nil
            }
        }
    }

    private var metaLine: String {
        var parts: [String] = []
        if !item.resolutionLabel.isEmpty { parts.append(item.resolutionLabel) }
        if item.isVideo { parts.append(Formatters.duration(item.duration)) }
        if let date = item.creationDate {
            parts.append(date.formatted(date: .abbreviated, time: .shortened))
        }
        return parts.joined(separator: " · ")
    }
}
