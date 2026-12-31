import SwiftUI

enum VideoSourceFilter: String, CaseIterable, Identifiable {
    case all = "Todos"
    case local = "En iPhone"
    case icloud = "Solo iCloud"

    var id: String { rawValue }
}

struct VideosView: View {
    @EnvironmentObject private var analyzer: PhotoAnalyzer
    @State private var sourceFilter: VideoSourceFilter = .all
    @State private var previewItem: MediaItem?

    private var filteredVideos: [MediaItem] {
        switch sourceFilter {
        case .all:
            return analyzer.heavyVideos
        case .local:
            return analyzer.heavyVideos.filter { !$0.isCloudOnly }
        case .icloud:
            return analyzer.heavyVideos.filter { $0.isCloudOnly }
        }
    }

    private var filteredBytes: Int64 {
        filteredVideos.reduce(0) { $0 + $1.sizeBytes }
    }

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
                            Picker("Origen", selection: $sourceFilter) {
                                ForEach(VideoSourceFilter.allCases) { f in
                                    Text(f.rawValue).tag(f)
                                }
                            }
                            .pickerStyle(.segmented)

                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(filteredVideos.count) videos (\(sourceFilter.rawValue.lowercased()))")
                                        .font(.headline)
                                    Text("Toca un video para marcarlo · Mantén presionado (o ▶) para reproducirlo")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(Formatters.bytes(filteredBytes))
                                    .font(.headline.monospacedDigit())
                                    .foregroundStyle(sourceFilter == .icloud ? .cyan : .teal)
                            }
                        }

                        Section("Videos más pesados") {
                            ForEach(Array(filteredVideos.enumerated()), id: \.element.id) { idx, video in
                                let isQueued = analyzer.trashQueue.contains(video.id)
                                HStack(spacing: 12) {
                                    Image(systemName: isQueued ? "checkmark.circle.fill" : "circle")
                                        .font(.title3)
                                        .foregroundStyle(isQueued ? .red : .secondary)

                                    Color(.secondarySystemFill)
                                        .frame(width: 84, height: 56)
                                        .overlay {
                                            AssetThumbnailView(asset: video.asset, targetSize: CGSize(width: 180, height: 120))
                                        }
                                        .clipped()
                                        .overlay {
                                            Button {
                                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                                previewItem = video
                                            } label: {
                                                Image(systemName: "play.circle.fill")
                                                    .font(.title3)
                                                    .foregroundStyle(.white.opacity(0.92))
                                                    .shadow(radius: 3)
                                            }
                                            .buttonStyle(.plain)
                                        }
                                        .overlay(alignment: .bottomTrailing) {
                                            Text(Formatters.duration(video.duration))
                                                .font(.caption2.bold().monospacedDigit())
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 2)
                                                .background(.black.opacity(0.75))
                                                .foregroundStyle(.white)
                                                .clipShape(RoundedRectangle(cornerRadius: 4))
                                                .padding(3)
                                        }
                                        .clipShape(RoundedRectangle(cornerRadius: 8))

                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("#\(idx + 1) · \(video.filename)")
                                            .font(.subheadline.bold())
                                            .lineLimit(1)
                                        HStack(spacing: 6) {
                                            if analyzer.backedUpIds.contains(video.id) {
                                                Text("Drive ✓")
                                                    .font(.caption2.bold())
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 1)
                                                    .background(Color.green.opacity(0.18))
                                                    .foregroundStyle(.green)
                                                    .clipShape(Capsule())
                                            }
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

                                    Spacer()

                                    Text(Formatters.bytes(video.sizeBytes))
                                        .font(.subheadline.bold().monospacedDigit())
                                        .foregroundStyle(isQueued ? .red : .primary)
                                }
                                .padding(.vertical, 2)
                                .contentShape(Rectangle())
                                .listRowBackground(isQueued ? Color.red.opacity(0.08) : nil)
                                .onTapGesture {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    analyzer.toggleTrash(video.id, reason: "Video pesado")
                                }
                                .onLongPressGesture(minimumDuration: 0.35) {
                                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                    previewItem = video
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Videos pesados")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    NavigationLink {
                        BackupToDriveView()
                    } label: {
                        Label("Drive", systemImage: "externaldrive.badge.icloud")
                    }
                }
            }
            .sheet(item: $previewItem) { item in
                MediaPreviewSheet(item: item, defaultReason: "Video pesado")
            }
        }
    }
}
