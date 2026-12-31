import SwiftUI

struct SimilarView: View {
    @EnvironmentObject private var analyzer: PhotoAnalyzer
    @State private var previewItem: MediaItem?

    private let columns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
    ]

    var body: some View {
        Group {
            if analyzer.similarGroups.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "square.stack.3d.up.slash")
                        .font(.system(size: 44))
                        .foregroundStyle(.secondary)
                    Text("Sin ráfagas ni tomas similares")
                        .font(.headline)
                    Text("Si quieres agrupar fotos ligeramente menos parecidas, sube la sensibilidad de similitud en Resumen.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(32)
            } else {
                ScrollView {
                    LazyVStack(spacing: 16) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(analyzer.similarGroups.count) ráfaga(s) detectadas")
                                    .font(.headline)
                                Text("Conservando la mejor liberas \(Formatters.bytes(analyzer.similarReclaimableBytes))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Conservar mejores") {
                                selectAllExceptBest()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.red)
                            .controlSize(.small)
                        }
                        .padding()
                        .background(Color(.secondarySystemGroupedBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 14))

                        ForEach(Array(analyzer.similarGroups.enumerated()), id: \.element.id) { index, group in
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Text("Ráfaga #\(index + 1) (\(group.itemIds.count) fotos)")
                                        .font(.subheadline.bold())
                                    Spacer()
                                    Button("Descartar resto") {
                                        let rest = group.itemIds.filter { $0 != group.bestItemId }
                                        analyzer.stageForTrash(rest, reason: "Toma similar / ráfaga")
                                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    }
                                    .font(.caption.bold())
                                }

                                LazyVGrid(columns: columns, spacing: 10) {
                                    ForEach(group.itemIds, id: \.self) { id in
                                        if let item = analyzer.itemsById[id] {
                                            let isBest = id == group.bestItemId
                                            let isQueued = analyzer.trashQueue.contains(id)
                                            MediaGridTile(
                                                item: item,
                                                badgeText: isBest ? "★ Mejor (\(Int(item.qualityScore)))" : "Calidad \(Int(item.qualityScore))",
                                                badgeColor: isBest ? .green : .gray,
                                                isQueued: isQueued,
                                                onTapPreview: { previewItem = item },
                                                onToggleTrash: {
                                                    analyzer.toggleTrash(id, reason: "Toma similar / ráfaga")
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
            MediaPreviewSheet(item: item, defaultReason: "Toma similar / ráfaga")
        }
    }

    private func selectAllExceptBest() {
        var toTrash: [String] = []
        for g in analyzer.similarGroups {
            for id in g.itemIds where id != g.bestItemId {
                toTrash.append(id)
            }
        }
        analyzer.stageForTrash(toTrash, reason: "Toma similar / ráfaga")
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }
}
