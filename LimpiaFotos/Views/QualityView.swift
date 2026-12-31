import SwiftUI

enum QualityFilter: String, CaseIterable, Identifiable {
    case all = "Todas"
    case blurry = "Borrosas"
    case dark = "Oscuras"
    case screenshots = "Capturas"

    var id: String { rawValue }
}

struct QualityView: View {
    @EnvironmentObject private var analyzer: PhotoAnalyzer
    @State private var filter: QualityFilter = .all
    @State private var previewItem: MediaItem?

    private let columns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
    ]

    private var visibleItems: [MediaItem] {
        switch filter {
        case .blurry:
            return analyzer.blurryItems
        case .dark:
            return analyzer.darkItems
        case .screenshots:
            return analyzer.screenshotItems
        case .all:
            let ids = analyzer.qualityIssueUniqueIds
            return analyzer.allItems.filter { ids.contains($0.id) }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Filtro", selection: $filter) {
                ForEach(QualityFilter.allCases) { f in
                    Text(f.rawValue).tag(f)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.vertical, 10)

            if visibleItems.isEmpty {
                Spacer()
                VStack(spacing: 10) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 42))
                        .foregroundStyle(.teal)
                    Text("Nada en \"\(filter.rawValue)\"")
                        .font(.headline)
                    Text("Tus fotos superaron los umbrales de nitidez y luz actuales.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(32)
                Spacer()
            } else {
                ScrollView {
                    VStack(spacing: 14) {
                        HStack {
                            let bytes = visibleItems.reduce(Int64(0)) { $0 + $1.sizeBytes }
                            Text("\(visibleItems.count) foto(s) · \(Formatters.bytes(bytes))")
                                .font(.subheadline.bold().monospacedDigit())
                            Spacer()
                            Button("Marcar visibles") {
                                analyzer.stageForTrash(visibleItems.map(\.id), reason: filter.rawValue)
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.red)
                            .controlSize(.small)
                        }
                        .padding(.horizontal)

                        LazyVGrid(columns: columns, spacing: 12) {
                            ForEach(visibleItems) { item in
                                let badge = badgeInfo(for: item)
                                MediaGridTile(
                                    item: item,
                                    badgeText: badge.0,
                                    badgeColor: badge.1,
                                    isQueued: analyzer.trashQueue.contains(item.id),
                                    onTapPreview: { previewItem = item },
                                    onToggleTrash: {
                                        analyzer.toggleTrash(item.id, reason: badge.0)
                                    }
                                )
                            }
                        }
                        .padding(.horizontal)
                    }
                    .padding(.vertical, 8)
                }
            }
        }
        .background(Color(.systemGroupedBackground))
        .sheet(item: $previewItem) { item in
            MediaPreviewSheet(item: item, defaultReason: filter.rawValue)
        }
    }

    private func badgeInfo(for item: MediaItem) -> (String, Color) {
        if item.isScreenshot { return ("Captura", .blue) }
        if item.isBlurry { return ("Borrosa", .orange) }
        if item.isDark { return ("Oscura", .indigo) }
        return ("Revisar", .gray)
    }
}
