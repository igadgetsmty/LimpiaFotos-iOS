import SwiftUI

struct TrashQueueView: View {
    @EnvironmentObject private var analyzer: PhotoAnalyzer
    @State private var isDeleting = false
    @State private var showSuccessBanner = false
    @State private var lastDeletedCount = 0

    private var queuedItems: [MediaItem] {
        analyzer.trashQueue
            .compactMap { analyzer.itemsById[$0] }
            .sorted { $0.sizeBytes > $1.sizeBytes }
    }

    var body: some View {
        NavigationStack {
            Group {
                if queuedItems.isEmpty {
                    VStack(spacing: 14) {
                        Image(systemName: showSuccessBanner ? "checkmark.circle.fill" : "trash.slash")
                            .font(.system(size: 48))
                            .foregroundStyle(showSuccessBanner ? .green : .secondary)

                        Text(showSuccessBanner ? "¡Enviados a Eliminados de Fotos!" : "Papelera segura vacía")
                            .font(.headline)

                        if showSuccessBanner {
                            Text("Se movieron \(lastDeletedCount) archivo(s) a Fotos → Utilidades → Eliminados. Vacía ese álbum en la app Fotos si quieres liberar el espacio de inmediato.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        } else {
                            Text("Todo lo que marques en Duplicados, Similares, Videos o Swipe aparece aquí primero para que lo revises antes de eliminarlo.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                    }
                    .padding(32)
                } else {
                    VStack(spacing: 0) {
                        List {
                            Section {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("\(queuedItems.count) archivo(s) marcados")
                                            .font(.headline)
                                        Text("iOS pedirá tu confirmación antes de moverlos a Eliminados.")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text(Formatters.bytes(analyzer.trashQueueBytes))
                                        .font(.headline.monospacedDigit())
                                        .foregroundStyle(.red)
                                }
                            }

                            Section("Elementos en cola") {
                                ForEach(queuedItems) { item in
                                    HStack(spacing: 12) {
                                        AssetThumbnailView(asset: item.asset, targetSize: CGSize(width: 120, height: 120))
                                            .frame(width: 52, height: 52)
                                            .clipped()
                                            .clipShape(RoundedRectangle(cornerRadius: 8))

                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.filename)
                                                .font(.subheadline.bold())
                                                .lineLimit(1)
                                            Text(analyzer.trashReasons[item.id] ?? "Seleccionado")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }

                                        Spacer()

                                        VStack(alignment: .trailing, spacing: 4) {
                                            Text(Formatters.bytes(item.sizeBytes))
                                                .font(.caption.bold().monospacedDigit())
                                            Button("Quitar") {
                                                analyzer.restoreFromTrash([item.id])
                                            }
                                            .font(.caption.bold())
                                        }
                                    }
                                }
                            }
                        }

                        // Sticky Delete Bar
                        VStack(spacing: 8) {
                            Button {
                                Task {
                                    isDeleting = true
                                    let count = queuedItems.count
                                    let ok = await analyzer.commitNativeDeletion()
                                    isDeleting = false
                                    if ok {
                                        lastDeletedCount = count
                                        showSuccessBanner = true
                                    }
                                }
                            } label: {
                                HStack {
                                    if isDeleting {
                                        ProgressView().tint(.white)
                                    } else {
                                        Image(systemName: "trash.fill")
                                    }
                                    Text("Eliminar \(queuedItems.count) archivo(s) (\(Formatters.bytes(analyzer.trashQueueBytes)))")
                                        .font(.headline)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.red)
                            .disabled(isDeleting)
                        }
                        .padding()
                        .background(Color(.systemBackground))
                        .overlay(Divider(), alignment: .top)
                    }
                }
            }
            .navigationTitle("Papelera segura")
            .toolbar {
                if !queuedItems.isEmpty {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("Vaciar cola") {
                            analyzer.clearTrashQueue()
                        }
                    }
                }
            }
        }
    }
}
