import SwiftUI

enum WhatsAppFilter: String, CaseIterable, Identifiable {
    case all = "Todos"
    case heaviest = "Más pesados"
    case videos = "Videos"
    case photos = "Fotos"

    var id: String { rawValue }
}

struct WhatsAppMediaView: View {
    @EnvironmentObject private var analyzer: PhotoAnalyzer
    @State private var filter: WhatsAppFilter = .heaviest
    @State private var previewItem: MediaItem?

    private let columns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
    ]

    private var visibleItems: [MediaItem] {
        switch filter {
        case .all:
            return analyzer.whatsappItems
        case .heaviest:
            return analyzer.whatsappItems.sorted { $0.sizeBytes > $1.sizeBytes }
        case .videos:
            return analyzer.whatsappItems.filter { $0.isVideo }.sorted { $0.sizeBytes > $1.sizeBytes }
        case .photos:
            return analyzer.whatsappItems.filter { !$0.isVideo }
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                // Summary Card
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Multimedia de WhatsApp en Fotos")
                                .font(.headline)
                            Text("\(analyzer.whatsappPhotosCount) fotos · \(analyzer.whatsappVideosCount) videos (\(Formatters.bytes(analyzer.whatsappVideoBytes)) en videos)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(Formatters.bytes(analyzer.whatsappTotalBytes))
                            .font(.headline.monospacedDigit())
                            .foregroundStyle(.green)
                    }

                    if !analyzer.whatsappItems.isEmpty {
                        HStack(spacing: 8) {
                            Button("Marcar videos (\(analyzer.whatsappVideosCount))") {
                                let vidIds = analyzer.whatsappItems.filter { $0.isVideo }.map(\.id)
                                analyzer.stageForTrash(vidIds, reason: "Video de WhatsApp")
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.red)
                            .controlSize(.small)
                            .disabled(analyzer.whatsappVideosCount == 0)

                            Button("Marcar visibles") {
                                analyzer.stageForTrash(visibleItems.map(\.id), reason: "Multimedia de WhatsApp")
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
                .padding()
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 14))

                // Filter bar
                if !analyzer.whatsappItems.isEmpty {
                    Picker("Filtro", selection: $filter) {
                        ForEach(WhatsAppFilter.allCases) { f in
                            Text(f.rawValue).tag(f)
                        }
                    }
                    .pickerStyle(.segmented)

                    Text("Toca para marcar · Mantén presionado (o ▶) para ver")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(visibleItems) { item in
                            MediaGridTile(
                                item: item,
                                badgeText: item.isVideo ? "WA Video" : "WA Foto",
                                badgeColor: .green,
                                isQueued: analyzer.trashQueue.contains(item.id),
                                onTapPreview: { previewItem = item },
                                onToggleTrash: {
                                    analyzer.toggleTrash(item.id, reason: "Multimedia de WhatsApp")
                                }
                            )
                        }
                    }
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "message.fill")
                            .font(.system(size: 40))
                            .foregroundStyle(.green)
                        Text("Sin álbum de WhatsApp en Fotos")
                            .font(.headline)
                        Text("No se encontraron fotos o videos en el álbum \"WhatsApp\" de tu Fototeca (es posible que ya tengas desactivado \"Guardar en Fotos\" o que todo esté dentro de los chats privados de WhatsApp).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity)
                    .background(Color(.secondarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                }

                // Helper card for WhatsApp's private sandbox storage
                VStack(alignment: .leading, spacing: 8) {
                    Label("Limpiar también chats internos de WhatsApp", systemImage: "internaldrive.fill")
                        .font(.subheadline.bold())
                    Text("Por seguridad de iOS, las apps externas no pueden borrar archivos dentro del almacenamiento privado de WhatsApp. Para vaciarlo, abre WhatsApp → Configuración → Almacenamiento y datos → Administrar almacenamiento (y apaga \"Guardar en Fotos\" en Chats).")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Button {
                        if let url = URL(string: "whatsapp://") {
                            UIApplication.shared.open(url)
                        }
                    } label: {
                        Label("Abrir WhatsApp", systemImage: "arrow.up.right.square")
                            .font(.caption.bold())
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .controlSize(.small)
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 14))
            }
            .padding()
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("WhatsApp")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $previewItem) { item in
            MediaPreviewSheet(item: item, defaultReason: "Multimedia de WhatsApp")
        }
    }
}
