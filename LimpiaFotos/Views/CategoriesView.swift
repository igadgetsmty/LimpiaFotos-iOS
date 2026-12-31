import SwiftUI

enum PeopleViewMode: String, CaseIterable, Identifiable {
    case byFace = "Por caras"
    case allPhotos = "Todas"

    var id: String { rawValue }
}

struct CategoriesView: View {
    @EnvironmentObject private var analyzer: PhotoAnalyzer
    @State private var selectedCategory: ImageCategory?
    @State private var peopleMode: PeopleViewMode = .byFace
    @State private var selectedPersonId: String?
    @State private var sortBySize: Bool = false
    @State private var previewItem: MediaItem?

    // Rename person alert state
    @State private var renamingCluster: PersonCluster?
    @State private var renameText: String = ""

    private let summaryColumns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
    ]

    private let faceColumns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
    ]

    private let gridColumns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
    ]

    var body: some View {
        Group {
            if let personId = selectedPersonId,
               let cluster = analyzer.personClusters.first(where: { $0.id == personId }) {
                personClusterDetailView(for: cluster)
            } else if let category = selectedCategory {
                categoryDetailView(for: category)
            } else {
                categoryOverviewGrid
            }
        }
        .background(Color(.systemGroupedBackground))
        .sheet(item: $previewItem) { item in
            MediaPreviewSheet(item: item, defaultReason: item.category.title)
        }
        .alert(
            "Renombrar persona",
            isPresented: Binding(
                get: { renamingCluster != nil },
                set: { if !$0 { renamingCluster = nil } }
            )
        ) {
            TextField("Nombre (ej. Yo, Mamá, Familia)", text: $renameText)
            Button("Cancelar", role: .cancel) { renamingCluster = nil }
            Button("Guardar") {
                if let cluster = renamingCluster {
                    analyzer.renamePersonCluster(
                        representativeId: cluster.representativeItemId,
                        newName: renameText
                    )
                }
                renamingCluster = nil
            }
        } message: {
            Text("Este nombre se guarda solo en tu iPhone.")
        }
    }

    private var categoryOverviewGrid: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Clasificación automática con Apple Vision: caras agrupadas, tickets/recibos, productos, capturas, comida, mascotas y más.")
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
                                    Text(cat == .people && !analyzer.personClusters.isEmpty
                                         ? "\(analyzer.personClusters.count) caras · \(Formatters.bytes(totalBytes))"
                                         : Formatters.bytes(totalBytes))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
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

                if category != .people || peopleMode == .allPhotos {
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
            }
            .padding(.horizontal)
            .padding(.vertical, 10)
            .background(Color(.secondarySystemGroupedBackground))

            if category == .people {
                Picker("Vista de Personas", selection: $peopleMode) {
                    ForEach(PeopleViewMode.allCases) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 8)
            }

            if category == .people && peopleMode == .byFace {
                peopleByFaceView(totalPeoplePhotos: items.count)
            } else if items.isEmpty {
                Spacer()
                VStack(spacing: 10) {
                    Image(systemName: category.systemImage)
                        .font(.system(size: 42))
                        .foregroundStyle(category.tintColor)
                    Text("Sin fotos en \(category.title)")
                        .font(.headline)
                    Text(analyzer.isScanning
                         ? "Las fotos irán apareciendo aquí conforme Apple Vision termina de clasificarlas."
                         : "No se detectaron imágenes de este tipo. Si ya tenías caché anterior, usa \"Borrar caché y re-analizar todo\" en Resumen para reclasificar.")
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

    @ViewBuilder
    private func peopleByFaceView(totalPeoplePhotos: Int) -> some View {
        ScrollView {
            VStack(spacing: 14) {
                // Header / On-demand face grouping card
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(analyzer.personClusters.count) grupo(s) de caras")
                                .font(.subheadline.bold())
                            Text("Agrupación 100% local con Apple Vision · Toca una persona para ver sus fotos.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            Task { await analyzer.clusterFacesOnDemand() }
                        } label: {
                            Label(analyzer.personClusters.isEmpty ? "Agrupar caras" : "Actualizar", systemImage: "faceid")
                                .font(.caption.bold())
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.teal)
                        .controlSize(.small)
                        .disabled(analyzer.isClusteringFaces || totalPeoplePhotos == 0)
                    }

                    if analyzer.isClusteringFaces {
                        VStack(alignment: .leading, spacing: 4) {
                            ProgressView(value: analyzer.faceClusteringProgress)
                                .tint(.teal)
                            Text("Agrupando rostros (\(Int(analyzer.faceClusteringProgress * 100))%)...")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding()
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 14))

                if analyzer.personClusters.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "person.crop.circle.badge.questionmark")
                            .font(.system(size: 42))
                            .foregroundStyle(.teal)
                        Text(totalPeoplePhotos == 0 ? "Aún sin fotos de personas" : "Toca \"Agrupar caras\" arriba")
                            .font(.headline)
                        Text("Agrupamos las caras similares en tu propio iPhone para que revises o limpies las fotos de cada persona por separado.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(28)
                } else {
                    LazyVGrid(columns: faceColumns, spacing: 14) {
                        ForEach(analyzer.personClusters) { cluster in
                            Button {
                                selectedPersonId = cluster.id
                            } label: {
                                VStack(spacing: 6) {
                                    if let rep = analyzer.itemsById[cluster.representativeItemId] {
                                        Color(.secondarySystemFill)
                                            .frame(width: 86, height: 86)
                                            .overlay {
                                                AssetThumbnailView(asset: rep.asset, targetSize: CGSize(width: 220, height: 220))
                                            }
                                            .clipped()
                                            .clipShape(Circle())
                                            .overlay(Circle().stroke(Color.teal.opacity(0.45), lineWidth: 2))
                                    } else {
                                        Circle()
                                            .fill(Color(.secondarySystemFill))
                                            .frame(width: 86, height: 86)
                                            .overlay(Image(systemName: "person.fill").foregroundStyle(.secondary))
                                    }

                                    Text(cluster.displayName)
                                        .font(.caption.bold())
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)

                                    Text("\(cluster.itemIds.count) fotos")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(Color(.secondarySystemGroupedBackground))
                                .clipShape(RoundedRectangle(cornerRadius: 14))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding()
        }
    }

    @ViewBuilder
    private func personClusterDetailView(for cluster: PersonCluster) -> some View {
        let rawItems = cluster.itemIds.compactMap { analyzer.itemsById[$0] }
        let items = sortBySize ? rawItems.sorted { $0.sizeBytes > $1.sizeBytes } : rawItems

        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    selectedPersonId = nil
                } label: {
                    Label("Caras", systemImage: "chevron.left")
                        .font(.subheadline.bold())
                }

                Spacer()

                Button {
                    renameText = cluster.displayName
                    renamingCluster = cluster
                } label: {
                    Label("Renombrar", systemImage: "pencil")
                        .font(.caption.bold())
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if !items.isEmpty {
                    Button("Marcar todas") {
                        analyzer.stageForTrash(items.map(\.id), reason: cluster.displayName)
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

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(cluster.displayName)
                                .font(.headline)
                            Text("\(items.count) foto(s) · \(Formatters.bytes(cluster.totalBytes)) · Toca para marcar")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(sortBySize ? "Más pesadas" : "Recientes") {
                            sortBySize.toggle()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }

                    LazyVGrid(columns: gridColumns, spacing: 12) {
                        ForEach(items) { item in
                            MediaGridTile(
                                item: item,
                                badgeText: cluster.displayName,
                                badgeColor: .teal,
                                isQueued: analyzer.trashQueue.contains(item.id),
                                onTapPreview: { previewItem = item },
                                onToggleTrash: {
                                    analyzer.toggleTrash(item.id, reason: cluster.displayName)
                                }
                            )
                        }
                    }
                }
                .padding()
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
