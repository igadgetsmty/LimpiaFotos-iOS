import SwiftUI
import UniformTypeIdentifiers

struct AppCacheGuideItem: Identifiable {
    let id: String
    let name: String
    let icon: String
    let color: Color
    let urlScheme: String?
    let steps: String
    let typicalSavings: String
}

struct StorageCleanerView: View {
    @EnvironmentObject private var analyzer: PhotoAnalyzer

    @State private var deviceMetrics = DeviceStorageService.currentMetrics()
    @State private var ownTempBytes: Int64 = DeviceStorageService.appTemporaryBytes()
    @State private var tempCleanedMessage: String?

    // Security-scoped folder scanner (e.g. Downloads in Files app)
    @State private var showFolderPicker = false
    @State private var scannedFolderURL: URL?
    @State private var scannedFiles: [ScannedLocalFile] = []
    @State private var selectedFileIds: Set<String> = []
    @State private var showTempOnlyFilter = false
    @State private var confirmDeleteFiles = false
    @State private var folderStatusMessage: String?

    // Checklist state for guided app cache cleaning
    @State private var completedGuides: Set<String> = []

    private let appGuides: [AppCacheGuideItem] = [
        AppCacheGuideItem(
            id: "tiktok",
            name: "TikTok",
            icon: "music.note",
            color: Color(red: 0.12, green: 0.12, blue: 0.15),
            urlScheme: "snssdk1233://",
            steps: "Perfil → ☰ → Ajustes y privacidad → Liberar espacio → Borrar caché y descargas.",
            typicalSavings: "1 – 5 GB"
        ),
        AppCacheGuideItem(
            id: "telegram",
            name: "Telegram",
            icon: "paperplane.fill",
            color: .cyan,
            urlScheme: "tg://",
            steps: "Ajustes → Datos y almacenamiento → Uso de almacenamiento → Vaciar caché.",
            typicalSavings: "1 – 8 GB"
        ),
        AppCacheGuideItem(
            id: "whatsapp",
            name: "WhatsApp",
            icon: "message.fill",
            color: .green,
            urlScheme: "whatsapp://",
            steps: "Configuración → Almacenamiento y datos → Administrar almacenamiento (borra videos > 5 MB y reenviados).",
            typicalSavings: "1 – 10 GB"
        ),
        AppCacheGuideItem(
            id: "instagram",
            name: "Instagram",
            icon: "camera.fill",
            color: .pink,
            urlScheme: "instagram://",
            steps: "Instagram en iOS no trae botón de caché. Ve a Configuración del iPhone → General → Almacenamiento → Instagram → Eliminar app y vuelve a instalarla (tu cuenta no se pierde).",
            typicalSavings: "1 – 6 GB"
        ),
        AppCacheGuideItem(
            id: "facebook",
            name: "Facebook",
            icon: "person.2.fill",
            color: .blue,
            urlScheme: "fb://",
            steps: "Igual que Instagram: Configuración del iPhone → General → Almacenamiento → Facebook → Eliminar app y reinstalar (baja de varios GB a ~300 MB).",
            typicalSavings: "1 – 5 GB"
        ),
        AppCacheGuideItem(
            id: "safari",
            name: "Safari y Datos del sistema (temporales de iOS)",
            icon: "safari.fill",
            color: .indigo,
            urlScheme: nil,
            steps: "1) Configuración → Apps → Safari → Borrar historial y datos. 2) Vacía Fotos → Utilidades → Eliminados. 3) Reinicia el iPhone para que iOS purgue archivos temporales del sistema.",
            typicalSavings: "2 – 12 GB"
        ),
    ]

    private var displayedFolderFiles: [ScannedLocalFile] {
        showTempOnlyFilter ? scannedFiles.filter { $0.isTempOrArchive } : scannedFiles
    }

    private var selectedFilesBytes: Int64 {
        scannedFiles.filter { selectedFileIds.contains($0.id) }.reduce(0) { $0 + $1.sizeBytes }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                // 1. Live iPhone Storage Meter
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Almacenamiento real del iPhone")
                                .font(.headline)
                            Text("Disponible: \(Formatters.bytes(deviceMetrics.availableBytes)) de \(Formatters.bytes(deviceMetrics.totalBytes))")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            refreshStorageMetrics()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.subheadline.bold())
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color(.tertiarySystemFill))
                            Capsule()
                                .fill(deviceMetrics.usedFraction > 0.90 ? Color.red : (deviceMetrics.usedFraction > 0.75 ? Color.orange : Color.teal))
                                .frame(width: max(6, geo.size.width * deviceMetrics.usedFraction))
                        }
                    }
                    .frame(height: 10)

                    HStack {
                        Text("Usado: \(Int(deviceMetrics.usedFraction * 100))% (\(Formatters.bytes(deviceMetrics.usedBytes)))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("Libre: \(Formatters.bytes(deviceMetrics.availableBytes))")
                            .font(.caption2.bold().monospacedDigit())
                            .foregroundStyle(deviceMetrics.usedFraction > 0.90 ? .red : .teal)
                    }
                }
                .padding()
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16))

                // 2. Real Downloads / Temp Files Scanner (iOS Files app)
                VStack(alignment: .leading, spacing: 10) {
                    Label("Archivos temporales y Descargas (Archivos)", systemImage: "folder.badge.gearshape")
                        .font(.headline)
                    Text("Elige tu carpeta Descargas (u otra en la app Archivos) para detectar archivos .ZIP, .IPA, temporales, PDFs y videos pesados y borrarlos directo desde aquí.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack(spacing: 8) {
                        Button {
                            showFolderPicker = true
                        } label: {
                            Label(scannedFolderURL == nil ? "Elegir carpeta (ej. Descargas)" : "Cambiar carpeta", systemImage: "folder.fill")
                                .font(.caption.bold())
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.teal)
                        .controlSize(.small)

                        if !scannedFiles.isEmpty {
                            Button(showTempOnlyFilter ? "Ver todos (\(scannedFiles.count))" : "Solo temp/ZIP/IPA") {
                                showTempOnlyFilter.toggle()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }

                    if let msg = folderStatusMessage {
                        Text(msg)
                            .font(.caption)
                            .foregroundStyle(.green)
                    }

                    if let folderURL = scannedFolderURL {
                        if displayedFolderFiles.isEmpty {
                            Text("No se encontraron archivos en \"\(folderURL.lastPathComponent)\" con este filtro.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.top, 4)
                        } else {
                            let totalFBytes = displayedFolderFiles.reduce(Int64(0)) { $0 + $1.sizeBytes }
                            HStack {
                                Text("\(displayedFolderFiles.count) archivo(s) · \(Formatters.bytes(totalFBytes))")
                                    .font(.caption.bold().monospacedDigit())
                                Spacer()
                                Button("Marcar temp/ZIP") {
                                    let ids = displayedFolderFiles.filter { $0.isTempOrArchive }.map(\.id)
                                    selectedFileIds.formUnion(ids)
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                }
                                .font(.caption.bold())
                            }
                            .padding(.top, 4)

                            VStack(spacing: 8) {
                                ForEach(displayedFolderFiles.prefix(80)) { file in
                                    let isSel = selectedFileIds.contains(file.id)
                                    HStack(spacing: 10) {
                                        Image(systemName: isSel ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(isSel ? .red : .secondary)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(file.name)
                                                .font(.caption.bold())
                                                .lineLimit(1)
                                            HStack(spacing: 6) {
                                                if file.isTempOrArchive {
                                                    Text("TEMP / ARCHIVO")
                                                        .font(.caption2.bold())
                                                        .padding(.horizontal, 5)
                                                        .padding(.vertical, 1)
                                                        .background(Color.orange.opacity(0.2))
                                                        .foregroundStyle(.orange)
                                                        .clipShape(Capsule())
                                                } else if !file.ext.isEmpty {
                                                    Text(file.ext.uppercased())
                                                        .font(.caption2)
                                                        .foregroundStyle(.secondary)
                                                }
                                                if let mod = file.modifiedAt {
                                                    Text(mod.formatted(date: .abbreviated, time: .omitted))
                                                        .font(.caption2)
                                                        .foregroundStyle(.secondary)
                                                }
                                            }
                                        }
                                        Spacer()
                                        Text(Formatters.bytes(file.sizeBytes))
                                            .font(.caption.bold().monospacedDigit())
                                            .foregroundStyle(isSel ? .red : .primary)
                                    }
                                    .padding(10)
                                    .background(isSel ? Color.red.opacity(0.10) : Color(.tertiarySystemGroupedBackground))
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                        if isSel { selectedFileIds.remove(file.id) }
                                        else { selectedFileIds.insert(file.id) }
                                    }
                                }
                            }

                            if !selectedFileIds.isEmpty {
                                Button(role: .destructive) {
                                    confirmDeleteFiles = true
                                } label: {
                                    Label(
                                        "Eliminar \(selectedFileIds.count) archivo(s) (\(Formatters.bytes(selectedFilesBytes)))",
                                        systemImage: "trash.fill"
                                    )
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 4)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.red)
                                .padding(.top, 6)
                            }
                        }
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16))

                // 3. Social Media Albums in Photos (Direct deletion)
                if !analyzer.socialAlbums.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("Álbumes de redes sociales en Fotos", systemImage: "photo.stack.fill")
                            .font(.headline)
                        Text("Multimedia descargada o guardada en tu Fototeca por apps como WhatsApp, TikTok, Instagram, Facebook, Telegram o CapCut.")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        ForEach(analyzer.socialAlbums) { album in
                            NavigationLink {
                                SocialAlbumDetailView(album: album)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: album.systemImage)
                                        .font(.subheadline.bold())
                                        .foregroundStyle(.white)
                                        .frame(width: 34, height: 34)
                                        .background(album.tintColor)
                                        .clipShape(RoundedRectangle(cornerRadius: 8))

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(album.title)
                                            .font(.subheadline.bold())
                                            .foregroundStyle(.primary)
                                        Text("\(album.photosCount) fotos · \(album.videosCount) videos")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text(Formatters.bytes(album.totalBytes))
                                        .font(.caption.bold().monospacedDigit())
                                        .foregroundStyle(.secondary)
                                    Image(systemName: "chevron.right")
                                        .font(.caption2.bold())
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(10)
                                .background(Color(.tertiarySystemGroupedBackground))
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.secondarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                }

                // 4. Own App Temporary Files Cleaner
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Temporales internos de LimpiaFotos")
                                .font(.subheadline.bold())
                            Text("Caché temporal de miniaturas (conserva tu historial de escaneo).")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(Formatters.bytes(ownTempBytes))
                            .font(.subheadline.bold().monospacedDigit())
                    }

                    Button {
                        let freed = DeviceStorageService.clearOwnAppTempFiles()
                        ownTempBytes = DeviceStorageService.appTemporaryBytes()
                        deviceMetrics = DeviceStorageService.currentMetrics()
                        tempCleanedMessage = "Temporales de LimpiaFotos limpiados (\(Formatters.bytes(freed)))."
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    } label: {
                        Label("Limpiar temporales de LimpiaFotos", systemImage: "sparkles")
                            .font(.caption.bold())
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    if let msg = tempCleanedMessage {
                        Text(msg)
                            .font(.caption2)
                            .foregroundStyle(.green)
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16))

                // 5. Guided Cache Cleaner for Other Apps (honest iOS sandbox explanation + quick links)
                VStack(alignment: .leading, spacing: 10) {
                    Label("Caché de otras apps (TikTok, Instagram, Facebook…)", systemImage: "apps.iphone")
                        .font(.headline)
                    Text("Por seguridad de iOS ninguna app puede borrar el caché privado de otra app automáticamente. Usa estos accesos directos para liberar varios GB en 2 minutos:")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    ForEach(appGuides) { guide in
                        let done = completedGuides.contains(guide.id)
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                Button {
                                    if done { completedGuides.remove(guide.id) }
                                    else { completedGuides.insert(guide.id) }
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                } label: {
                                    Image(systemName: done ? "checkmark.circle.fill" : "circle")
                                        .font(.title3)
                                        .foregroundStyle(done ? .green : .secondary)
                                }
                                .buttonStyle(.plain)

                                Image(systemName: guide.icon)
                                    .font(.caption.bold())
                                    .foregroundStyle(.white)
                                    .frame(width: 28, height: 28)
                                    .background(guide.color)
                                    .clipShape(RoundedRectangle(cornerRadius: 7))

                                VStack(alignment: .leading, spacing: 1) {
                                    Text(guide.name)
                                        .font(.subheadline.bold())
                                        .strikethrough(done)
                                    Text("Ahorro típico: \(guide.typicalSavings)")
                                        .font(.caption2)
                                        .foregroundStyle(.teal)
                                }

                                Spacer()

                                if let scheme = guide.urlScheme, let url = URL(string: scheme) {
                                    Button("Abrir") {
                                        UIApplication.shared.open(url)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                            }

                            Text(guide.steps)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(12)
                        .background(Color(.tertiarySystemGroupedBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16))
            }
            .padding()
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Caché y Archivos")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            refreshStorageMetrics()
        }
        .fileImporter(
            isPresented: $showFolderPicker,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first {
                    scannedFolderURL = url
                    selectedFileIds.removeAll()
                    folderStatusMessage = nil
                    scannedFiles = DeviceStorageService.scanUserFolder(at: url)
                }
            case .failure(let error):
                folderStatusMessage = "No se pudo abrir la carpeta: \(error.localizedDescription)"
            }
        }
        .alert("¿Eliminar archivos seleccionados?", isPresented: $confirmDeleteFiles) {
            Button("Cancelar", role: .cancel) {}
            Button("Eliminar permanentemente", role: .destructive) {
                deleteSelectedFolderFiles()
            }
        } message: {
            Text("Se eliminarán \(selectedFileIds.count) archivo(s) (\(Formatters.bytes(selectedFilesBytes))) directamente de la carpeta elegida.")
        }
    }

    private func refreshStorageMetrics() {
        deviceMetrics = DeviceStorageService.currentMetrics()
        ownTempBytes = DeviceStorageService.appTemporaryBytes()
    }

    private func deleteSelectedFolderFiles() {
        guard let folderURL = scannedFolderURL else { return }
        let toDelete = scannedFiles.filter { selectedFileIds.contains($0.id) }
        let res = DeviceStorageService.deleteUserFiles(toDelete, inside: folderURL)
        selectedFileIds.removeAll()
        scannedFiles = DeviceStorageService.scanUserFolder(at: folderURL)
        refreshStorageMetrics()
        folderStatusMessage = "Eliminados \(res.deletedCount) archivo(s) · Liberados \(Formatters.bytes(res.freedBytes))."
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }
}

struct SocialAlbumDetailView: View {
    let album: SocialAlbumGroup

    @EnvironmentObject private var analyzer: PhotoAnalyzer
    @State private var sortBySize = true
    @State private var previewItem: MediaItem?

    private let columns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
    ]

    private var items: [MediaItem] {
        let live = album.itemIds.compactMap { analyzer.itemsById[$0] }
        return sortBySize ? live.sorted { $0.sizeBytes > $1.sizeBytes } : live
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(items.count) archivo(s) en \(album.title)")
                            .font(.headline)
                        Text("Toca para marcar · Mantén presionado para ver")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(sortBySize ? "Más pesados" : "Recientes") {
                        sortBySize.toggle()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if !items.isEmpty {
                    Button("Marcar todos para papelera (\(Formatters.bytes(items.reduce(0) { $0 + $1.sizeBytes })))") {
                        analyzer.stageForTrash(items.map(\.id), reason: "Álbum \(album.title)")
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(items) { item in
                        MediaGridTile(
                            item: item,
                            badgeText: item.isVideo ? "Video" : album.title,
                            badgeColor: album.tintColor,
                            isQueued: analyzer.trashQueue.contains(item.id),
                            onTapPreview: { previewItem = item },
                            onToggleTrash: {
                                analyzer.toggleTrash(item.id, reason: "Álbum \(album.title)")
                            }
                        )
                    }
                }
            }
            .padding()
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(album.title)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $previewItem) { item in
            MediaPreviewSheet(item: item, defaultReason: "Álbum \(album.title)")
        }
    }
}
