import SwiftUI

struct DuplicatesView: View {
    @EnvironmentObject private var analyzer: PhotoAnalyzer
    @State private var previewItem: MediaItem?

    private let columns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
    ]

    var body: some View {
        Group {
            if analyzer.duplicateGroups.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 44))
                        .foregroundStyle(.green)
                    Text("Sin duplicados exactos")
                        .font(.headline)
                    Text("No se encontraron fotos o videos idénticos en tu biblioteca local.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(32)
            } else {
                ScrollView {
                    LazyVStack(spacing: 16) {
                        // Top summary bar
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(analyzer.duplicateGroups.count) grupo(s) idénticos")
                                    .font(.headline)
                                Text("Espacio recuperable: \(Formatters.bytes(analyzer.duplicateWastedBytes)) · Toca para marcar, mantén para ver")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Marcar copias") {
                                selectAllDuplicateCopies()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.red)
                            .controlSize(.small)
                        }
                        .padding()
                        .background(Color(.secondarySystemGroupedBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 14))

                        ForEach(analyzer.duplicateGroups) { group in
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Text("\(group.itemIds.count) copias exactas")
                                        .font(.subheadline.bold())
                                    Spacer()
                                    Text("Libera \(Formatters.bytes(group.wastedBytes))")
                                        .font(.caption.bold().monospacedDigit())
                                        .foregroundStyle(.teal)
                                }

                                LazyVGrid(columns: columns, spacing: 10) {
                                    ForEach(group.itemIds, id: \.self) { id in
                                        if let item = analyzer.itemsById[id] {
                                            let isOriginal = id == group.recommendedKeepId
                                            let isQueued = analyzer.trashQueue.contains(id)
                                            MediaGridTile(
                                                item: item,
                                                badgeText: isOriginal ? "Original" : "Copia",
                                                badgeColor: isOriginal ? .green : .red,
                                                isQueued: isQueued,
                                                onTapPreview: { previewItem = item },
                                                onToggleTrash: {
                                                    analyzer.toggleTrash(id, reason: "Duplicado exacto")
                                                }
                                            )
                                        }
                                    }
                                }
                            }
                            .padding()
                            .background(Color(.secondarySystemGroupedBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                        }
                    }
                    .padding()
                }
                .background(Color(.systemGroupedBackground))
            }
        }
        .sheet(item: $previewItem) { item in
            MediaPreviewSheet(item: item, defaultReason: "Duplicado exacto")
        }
    }

    private func selectAllDuplicateCopies() {
        var toTrash: [String] = []
        for g in analyzer.duplicateGroups {
            for id in g.itemIds where id != g.recommendedKeepId {
                toTrash.append(id)
            }
        }
        analyzer.stageForTrash(toTrash, reason: "Duplicado exacto")
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }
}

/// Reusable grid card for Duplicates, Similar, Categories, and Quality views.
/// Tap anywhere on the card to select/deselect; long-press (or tap the expand/play icon) to preview.
struct MediaGridTile: View {
    let item: MediaItem
    let badgeText: String
    let badgeColor: Color
    let isQueued: Bool
    let onTapPreview: () -> Void
    let onToggleTrash: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Color(.secondarySystemFill)
                .frame(height: 132)
                .overlay {
                    AssetThumbnailView(asset: item.asset, targetSize: CGSize(width: 280, height: 220))
                }
                .clipped()
                .overlay {
                    if isQueued {
                        Color.red.opacity(0.24)
                    }
                }
                .overlay(alignment: .topLeading) {
                    HStack(spacing: 4) {
                        Image(systemName: isQueued ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(isQueued ? .red : .white.opacity(0.92))
                            .background(
                                Circle()
                                    .fill(isQueued ? Color.white : Color.black.opacity(0.35))
                                    .padding(2)
                            )
                        if item.isCloudOnly {
                            Image(systemName: "icloud")
                                .font(.caption2.bold())
                                .padding(5)
                                .background(.black.opacity(0.65))
                                .foregroundStyle(.white)
                                .clipShape(Circle())
                        }
                    }
                    .padding(6)
                }
                .overlay(alignment: .topTrailing) {
                    Text(badgeText)
                        .font(.caption2.bold())
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(badgeColor.opacity(0.92))
                        .foregroundStyle(.white)
                        .clipShape(Capsule())
                        .padding(6)
                }
                .overlay(alignment: .bottom) {
                    HStack {
                        if item.isVideo {
                            Text(Formatters.duration(item.duration))
                                .font(.caption2.bold().monospacedDigit())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.black.opacity(0.75))
                                .foregroundStyle(.white)
                                .clipShape(RoundedRectangle(cornerRadius: 5))
                        }
                        Spacer()
                        Button {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            onTapPreview()
                        } label: {
                            Image(systemName: item.isVideo ? "play.fill" : "arrow.up.left.and.arrow.down.right")
                                .font(.caption2.bold())
                                .padding(6)
                                .background(.black.opacity(0.62))
                                .foregroundStyle(.white)
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(6)
                }
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(isQueued ? Color.red : Color.clear, lineWidth: 3)
                )

            VStack(alignment: .leading, spacing: 2) {
                Text(item.filename)
                    .font(.caption.bold())
                    .lineLimit(1)
                Text("\(Formatters.bytes(item.sizeBytes)) · \(item.resolutionLabel)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            onToggleTrash()
        }
        .onLongPressGesture(minimumDuration: 0.35) {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            onTapPreview()
        }
    }
}
