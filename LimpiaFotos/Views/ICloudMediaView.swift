import SwiftUI

enum ICloudFilter: String, CaseIterable, Identifiable {
    case heaviest = "Más pesados"
    case videos = "Videos"
    case photos = "Fotos"
    case unanalyzed = "Sin analizar"

    var id: String { rawValue }
}

struct ICloudMediaView: View {
    @EnvironmentObject private var analyzer: PhotoAnalyzer
    @State private var filter: ICloudFilter = .heaviest
    @State private var previewItem: MediaItem?

    private let columns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
    ]

    private var videoFraction: Double {
        guard analyzer.cloudOnlyTotalBytes > 0 else { return 0 }
        return Double(analyzer.cloudOnlyVideoBytes) / Double(analyzer.cloudOnlyTotalBytes)
    }

    private var visibleItems: [MediaItem] {
        switch filter {
        case .heaviest:
            return analyzer.cloudOnlyItems
        case .videos:
            return analyzer.cloudOnlyItems.filter { $0.isVideo }
        case .photos:
            return analyzer.cloudOnlyItems.filter { !$0.isVideo }
        case .unanalyzed:
            return analyzer.cloudOnlyItems.filter { !$0.isVideo && (!$0.hasQualityAnalyzed || $0.sharpness < 0) }
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                // Hero iCloud Weight Card
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Peso total solo en iCloud")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(Formatters.bytes(analyzer.cloudOnlyTotalBytes))
                                .font(.title.bold().monospacedDigit())
                                .foregroundStyle(.cyan)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 2) {
                            Text("Archivos en nube")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text("\(analyzer.cloudOnlyCount)")
                                .font(.title3.bold().monospacedDigit())
                        }
                    }

                    if analyzer.cloudOnlyTotalBytes > 0 {
                        GeometryReader { geo in
                            HStack(spacing: 2) {
                                Rectangle()
                                    .fill(Color.blue)
                                    .frame(width: max(0, geo.size.width * videoFraction))
                                Rectangle()
                                    .fill(Color.cyan)
                            }
                            .clipShape(Capsule())
                        }
                        .frame(height: 8)
                    }

                    HStack(spacing: 14) {
                        Label(
                            "Videos: \(Formatters.bytes(analyzer.cloudOnlyVideoBytes)) (\(analyzer.cloudOnlyVideosCount))",
                            systemImage: "circle.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(.blue)

                        Label(
                            "Fotos: \(Formatters.bytes(analyzer.cloudOnlyPhotoBytes)) (\(analyzer.cloudOnlyPhotosCount))",
                            systemImage: "circle.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(.cyan)
                    }

                    HStack(spacing: 8) {
                        Button {
                            Task { await analyzer.refreshICloudMetadata() }
                        } label: {
                            if analyzer.isRefreshingICloudSizes {
                                HStack(spacing: 6) {
                                    ProgressView()
                                        .controlSize(.mini)
                                    Text("Actualizando pesos...")
                                }
                            } else {
                                Label("Actualizar pesos de iCloud", systemImage: "arrow.triangle.2.circlepath")
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(analyzer.isScanning || analyzer.isRefreshingICloudSizes)

                        Spacer()

                        Text("Sin descargar archivos")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding()
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 14))

                // Wi-Fi Thumbnail Analysis Card
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label("Análisis visual por Wi-Fi", systemImage: "wifi")
                            .font(.headline)
                        Spacer()
                        Label(
                            analyzer.isOnWiFi ? "Wi-Fi activo" : "Sin Wi-Fi",
                            systemImage: analyzer.isOnWiFi ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                        )
                        .font(.caption2.bold())
                        .foregroundStyle(analyzer.isOnWiFi ? .green : .orange)
                    }

                    Text("Analiza tus fotos guardadas solo en iCloud descargando únicamente miniaturas diminutas (~20 KB) por Wi-Fi — nunca descarga videos ni originales completos. Así aparecerán en Caras agrupadas, Tickets, Productos, Borrosas y Similares.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if analyzer.cloudOnlyPhotosCount > 0 {
                        HStack {
                            Text("Fotos iCloud analizadas: \(analyzer.cloudAnalyzedPhotosCount) de \(analyzer.cloudOnlyPhotosCount)")
                                .font(.caption.bold().monospacedDigit())
                            Spacer()
                            if analyzer.cloudUnanalyzedPhotosCount > 0 {
                                Text("\(analyzer.cloudUnanalyzedPhotosCount) pendientes")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.orange)
                            }
                        }
                    }

                    Toggle("Analizar automáticamente fotos nuevas de iCloud en Wi-Fi", isOn: $analyzer.allowICloudThumbnailWiFi)
                        .font(.caption)
                        .tint(.cyan)

                    if analyzer.isAnalyzingICloud {
                        VStack(alignment: .leading, spacing: 6) {
                            ProgressView(value: analyzer.progress)
                                .tint(.cyan)
                            HStack {
                                Text(analyzer.statusMessage)
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("Detener") {
                                    analyzer.stopScan()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    } else if analyzer.cloudUnanalyzedPhotosCount > 0 {
                        Button {
                            Task { await analyzer.analyzeICloudThumbnails() }
                        } label: {
                            Label(
                                analyzer.isOnWiFi
                                    ? "Analizar \(analyzer.cloudUnanalyzedPhotosCount) fotos de iCloud por Wi-Fi"
                                    : "Conéctate a Wi-Fi para analizar \(analyzer.cloudUnanalyzedPhotosCount) fotos",
                                systemImage: "icloud.and.arrow.down"
                            )
                            .font(.subheadline.bold())
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.cyan)
                        .disabled(analyzer.isScanning || !analyzer.isOnWiFi)
                    } else if analyzer.cloudOnlyPhotosCount > 0 {
                        Label("Todas tus fotos en iCloud ya fueron analizadas", systemImage: "checkmark.seal.fill")
                            .font(.caption.bold())
                            .foregroundStyle(.green)
                    }

                    Text("Nota: Al borrar un archivo de iCloud desde la papelera, se elimina de tu iPhone y de iCloud (permanece 30 días en \"Eliminados\" de Apple Fotos).")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding()
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 14))

                // Filter & Grid
                if !analyzer.cloudOnlyItems.isEmpty {
                    Picker("Filtro", selection: $filter) {
                        ForEach(ICloudFilter.allCases) { f in
                            Text(f.rawValue).tag(f)
                        }
                    }
                    .pickerStyle(.segmented)

                    HStack(spacing: 8) {
                        if analyzer.cloudOnlyVideosCount > 0 {
                            Button("Marcar videos (\(analyzer.cloudOnlyVideosCount))") {
                                let ids = analyzer.cloudOnlyItems.filter { $0.isVideo }.map(\.id)
                                analyzer.stageForTrash(ids, reason: "Video en iCloud")
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.red)
                            .controlSize(.small)
                        }

                        Button("Marcar visibles (\(min(visibleItems.count, 500)))") {
                            analyzer.stageForTrash(Array(visibleItems.prefix(500)).map(\.id), reason: "Archivo en iCloud")
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(visibleItems.isEmpty)

                        Spacer()
                    }

                    if visibleItems.isEmpty {
                        Text("No hay elementos en este filtro.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 24)
                    } else {
                        Text("Mostrando \(visibleItems.count) en iCloud · Toca para marcar · Mantén presionado (o ▶) para ver")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)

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
                                        analyzer.toggleTrash(item.id, reason: item.isVideo ? "Video en iCloud" : "Foto en iCloud")
                                    }
                                )
                            }
                        }
                    }
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "icloud.slash")
                            .font(.system(size: 40))
                            .foregroundStyle(.cyan)
                        Text("Todos tus archivos están locales")
                            .font(.headline)
                        Text("No se detectaron fotos ni videos guardados exclusivamente en iCloud en este momento.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity)
                    .background(Color(.secondarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                }
            }
            .padding()
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Solo en iCloud")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $previewItem) { item in
            MediaPreviewSheet(item: item, defaultReason: "Archivo en iCloud")
        }
    }

    private func badgeInfo(for item: MediaItem) -> (String, Color) {
        if item.isVideo {
            return ("Video ☁️", .blue)
        }
        if item.hasQualityAnalyzed && item.sharpness >= 0 {
            return (item.category.title, item.category.tintColor)
        }
        return ("Sin analizar", .gray)
    }
}
