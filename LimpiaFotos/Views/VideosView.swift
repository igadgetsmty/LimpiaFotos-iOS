import SwiftUI

struct VideosView: View {
    @EnvironmentObject private var analyzer: PhotoAnalyzer
    @State private var previewItem: MediaItem?

    var body: some View {
        NavigationStack {
            Group {
                if analyzer.heavyVideos.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "video.slash")
                            .font(.system(size: 44))
                            .foregroundStyle(.secondary)
                        Text("No hay videos")
                            .font(.headline)
                        Text("No se encontraron videos en tu fototeca.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(32)
                } else {
                    List {
                        Section {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(analyzer.heavyVideos.count) videos en total")
                                        .font(.headline)
                                    Text("Ordenados del más pesado al más ligero")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(Formatters.bytes(analyzer.totalVideoBytes))
                                    .font(.headline.monospacedDigit())
                                    .foregroundStyle(.teal)
                            }
                        }

                        Section("Videos más pesados") {
                            ForEach(Array(analyzer.heavyVideos.enumerated()), id: \.element.id) { idx, video in
                                let isQueued = analyzer.trashQueue.contains(video.id)
                                HStack(spacing: 12) {
                                    Button {
                                        analyzer.toggleTrash(video.id, reason: "Video pesado")
                                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    } label: {
                                        Image(systemName: isQueued ? "checkmark.circle.fill" : "circle")
                                            .font(.title3)
                                            .foregroundStyle(isQueued ? .red : .secondary)
                                    }
                                    .buttonStyle(.plain)

                                    Color(.secondarySystemFill)
                                        .frame(width: 84, height: 56)
                                        .overlay {
                                            AssetThumbnailView(asset: video.asset, targetSize: CGSize(width: 180, height: 120))
                                        }
                                        .clipped()
                                        .overlay(alignment: .bottomTrailing) {
                                            Text(Formatters.duration(video.duration))
                                                .font(.caption2.bold().monospacedDigit())
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 2)
                                                .background(.black.opacity(0.75))
                                                .foregroundStyle(.white)
                                                .clipShape(RoundedRectangle(cornerRadius: 4))
                                                .padding(4)
                                        }
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                        .contentShape(Rectangle())
                                        .onTapGesture { previewItem = video }

                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("#\(idx + 1) · \(video.filename)")
                                            .font(.subheadline.bold())
                                            .lineLimit(1)
                                        HStack(spacing: 6) {
                                            if video.isCloudOnly {
                                                Image(systemName: "icloud")
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                            if !video.resolutionLabel.isEmpty {
                                                Text(video.resolutionLabel)
                                                    .font(.caption2.bold())
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 1)
                                                    .background(Color(.tertiarySystemFill))
                                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                                            }
                                            if let date = video.creationDate {
                                                Text(date.formatted(date: .abbreviated, time: .omitted))
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                    }
                                    .onTapGesture { previewItem = video }

                                    Spacer()

                                    Text(Formatters.bytes(video.sizeBytes))
                                        .font(.subheadline.bold().monospacedDigit())
                                        .foregroundStyle(isQueued ? .red : .primary)
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Videos pesados")
            .sheet(item: $previewItem) { item in
                MediaPreviewSheet(item: item, defaultReason: "Video pesado")
            }
        }
    }
}
