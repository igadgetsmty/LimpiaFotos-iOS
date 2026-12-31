import SwiftUI

struct CategoriesView: View {
    @EnvironmentObject private var analyzer: PhotoAnalyzer
    @State private var selectedCategory: ImageCategory?
    @State private var sortBySize: Bool = false
    @State private var previewItem: MediaItem?

    private let summaryColumns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
    ]

    private let gridColumns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
    ]

    var body: some View {
        Group {
            if let category = selectedCategory {
                categoryDetailView(for: category)
            } else {
                categoryOverviewGrid
            }
        }
        .background(Color(.systemGroupedBackground))
        .sheet(item: $previewItem) { item in
            MediaPreviewSheet(item: item, defaultReason: item.category.title)
        }
    }

    private var categoryOverviewGrid: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Clasificación automática con Apple Vision (caras, recibos, capturas, comida, mascotas y más).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 2)

                LazyVGrid(columns: summaryColumns, spacing: 12) {
                    ForEach(ImageCategory.allCases) { cat in
                        let items = analyzer.itemsByCategory[cat] ?? []
                        let totalBytes = items.reduce(Int64(0)) { $0 + $1.sizeBytes }

                        Button {
                            selectedCategory = cat
                        } label: {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Image(systemName: cat.systemImage)
                                        .font(.title3)
                                        .foregroundStyle(.white)
                                        .frame(width: 38, height: 38)
                                        .background(cat.tintColor)
                                        .clipShape(RoundedRectangle(cornerRadius: 10))
                                    Spacer()
                                    Text("\(items.count)")
                                        .font(.headline.monospacedDigit())
                                        .foregroundStyle(.primary)
                                }

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(cat.title)
                                        .font(.subheadline.bold())
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(Formatters.bytes(totalBytes))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(.secondarySystemGroupedBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding()
        }
    }

    @ViewBuilder
    private func categoryDetailView(for category: ImageCategory) -> some View {
        let rawItems = analyzer.itemsByCategory[category] ?? []
        let items = sortBySize
            ? rawItems.sorted { $0.sizeBytes > $1.sizeBytes }
            : rawItems
        let totalBytes = items.reduce(Int64(0)) { $0 + $1.sizeBytes }

        VStack(spacing: 0) {
            // Sub-header with Back + Sort + Mark all
            HStack(spacing: 10) {
                Button {
                    selectedCategory = nil
                } label: {
                    Label("Tipos", systemImage: "chevron.left")
                        .font(.subheadline.bold())
                }

                Spacer()

                Button {
                    sortBySize.toggle()
                } label: {
                    Label(sortBySize ? "Más pesadas" : "Recientes", systemImage: "arrow.up.arrow.down")
                        .font(.caption.bold())
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if !items.isEmpty {
                    Button("Marcar todas") {
                        analyzer.stageForTrash(items.map(\.id), reason: category.title)
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 10)
            .background(Color(.secondarySystemGroupedBackground))

            if items.isEmpty {
                Spacer()
                VStack(spacing: 10) {
                    Image(systemName: category.systemImage)
                        .font(.system(size: 42))
                        .foregroundStyle(category.tintColor)
                    Text("Sin fotos en \(category.title)")
                        .font(.headline)
                    Text(analyzer.isScanning
                         ? "Las fotos irán apareciendo aquí conforme Apple Vision termina de clasificarlas."
                         : "No se detectaron imágenes de este tipo.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(32)
                Spacer()
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Label(category.title, systemImage: category.systemImage)
                                .font(.headline)
                                .foregroundStyle(category.tintColor)
                            Spacer()
                            Text("\(items.count) fotos · \(Formatters.bytes(totalBytes))")
                                .font(.caption.bold().monospacedDigit())
                                .foregroundStyle(.secondary)
                        }

                        LazyVGrid(columns: gridColumns, spacing: 12) {
                            ForEach(items) { item in
                                let badge = badgeLabel(for: item, category: category)
                                MediaGridTile(
                                    item: item,
                                    badgeText: badge,
                                    badgeColor: category.tintColor,
                                    isQueued: analyzer.trashQueue.contains(item.id),
                                    onTapPreview: { previewItem = item },
                                    onToggleTrash: {
                                        analyzer.toggleTrash(item.id, reason: category.title)
                                    }
                                )
                            }
                        }
                    }
                    .padding()
                }
            }
        }
    }

    private func badgeLabel(for item: MediaItem, category: ImageCategory) -> String {
        if category == .people && item.faceCount > 0 {
            return item.faceCount == 1 ? "1 cara" : "\(item.faceCount) caras"
        }
        return category.title
    }
}
