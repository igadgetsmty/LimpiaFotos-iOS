import Photos
import SwiftUI
import UIKit

enum BackupVideoFilter: String, CaseIterable, Identifiable {
    case unbacked = "Sin respaldar"
    case all = "Todos"
    case backedUp = "En Drive ✓"

    var id: String { rawValue }
}

enum BackupExportDestination {
    case directLinkedDrive
    case shareSheet
    case filesFolder
}

private enum BackupActiveSheet: Identifiable {
    case preview(MediaItem)

    var id: String {
        switch self {
        case .preview(let item):
            return "preview_\(item.id)"
        }
    }
}

struct BackupToDriveView: View {
    @EnvironmentObject private var analyzer: PhotoAnalyzer
    @ObservedObject private var vaultStore = VaultLibraryStore.shared

    @State private var filter: BackupVideoFilter = .unbacked
    @State private var selectedIds: Set<String> = []
    @State private var isExporting: Bool = false
    @State private var exportProgress: Double = 0
    @State private var exportStatus: String = ""
    @State private var pendingConfirmIds: [String] = []
    @State private var activeSheet: BackupActiveSheet?
    @State private var showPostBackupAlert: Bool = false
    @State private var backupErrorMessage: String?
    @State private var backupSuccessMessage: String?
    @State private var stagingTempBytes: Int64 = 0

    private var filteredVideos: [MediaItem] {
        switch filter {
        case .unbacked:
            return analyzer.heavyVideos.filter { !analyzer.backedUpIds.contains($0.id) }
        case .all:
            return analyzer.heavyVideos
        case .backedUp:
            return analyzer.heavyVideos.filter { analyzer.backedUpIds.contains($0.id) }
        }
    }

    private var selectedVideos: [MediaItem] {
        analyzer.heavyVideos.filter { selectedIds.contains($0.id) }
    }

    private var selectedBytes: Int64 {
        selectedVideos.reduce(0) { $0 + $1.sizeBytes }
    }

    private var deviceStorage: DeviceStorageMetrics {
        DeviceStorageService.currentMetrics()
    }

    /// Safe staging budget: up to 45% of real free iPhone space (clamped 120 MB ... 2 GB)
    private var safeBatchLimitBytes: Int64 {
        let free = deviceStorage.availableBytes
        guard free > 0 else { return 500_000_000 }
        let budget = Int64(Double(free) * 0.45)
        return max(120_000_000, min(2_000_000_000, budget))
    }

    private var exceedsAvailableSpace: Bool {
        deviceStorage.availableBytes > 0 && selectedBytes > Int64(Double(deviceStorage.availableBytes) * 0.85)
    }

    var body: some View {
        VStack(spacing: 0) {
            List {
                // Hero Summary & Safe-Batch Card
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Respaldo a Google Drive / Telegram")
                                    .font(.headline)
                                Text("\(analyzer.backedUpVideosCount) de \(analyzer.heavyVideos.count) videos ya respaldados (\(Formatters.bytes(analyzer.backedUpVideoBytes)))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "externaldrive.badge.icloud")
                                .font(.title2)
                                .foregroundStyle(.blue)
                        }

                        if deviceStorage.availableBytes > 0 {
                            Label(
                                "Libre en iPhone: \(Formatters.bytes(deviceStorage.availableBytes)) · Lote seguro: hasta \(Formatters.bytes(safeBatchLimitBytes))",
                                systemImage: "iphone"
                            )
                            .font(.caption2.bold().monospacedDigit())
                            .foregroundStyle(deviceStorage.usedFraction > 0.92 ? .orange : .secondary)
                        }

                        Text("Envía videos en calidad 100% original directo a tu carpeta vinculada de Google Drive (5 TB) o usando la app de Drive / Telegram.")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        // Linked Google Drive folder quick bar (ZERO API)
                        HStack(spacing: 8) {
                            Image(systemName: vaultStore.hasLinkedDriveFolder ? "checkmark.circle.fill" : "folder.badge.questionmark")
                                .foregroundStyle(vaultStore.hasLinkedDriveFolder ? .green : .orange)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(vaultStore.linkedDriveFolderName != nil
                                     ? "Carpeta Drive: \(vaultStore.linkedDriveFolderName!)"
                                     : "Sin carpeta de Drive vinculada")
                                    .font(.caption.bold())
                                    .lineLimit(1)
                                Text(vaultStore.hasLinkedDriveFolder
                                     ? "Lista para copia directa sin ventanas extra"
                                     : "Vincúlala 1 vez para copiar directo a Drive")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(vaultStore.hasLinkedDriveFolder ? "Cambiar" : "Vincular") {
                                NativeSystemPresenter.shared.presentFolderPicker { url in
                                    if let url {
                                        vaultStore.linkDriveFolder(url: url)
                                    }
                                }
                            }
                            .font(.caption2.bold())
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                        .padding(8)
                        .background(Color(.tertiarySystemGroupedBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 10))

                        HStack(spacing: 8) {
                            Button {
                                selectSafeBatch()
                            } label: {
                                Label("Elegir lote seguro", systemImage: "wand.and.stars")
                                    .font(.caption.bold())
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.blue)
                            .controlSize(.small)
                            .disabled(isExporting)

                            if !selectedIds.isEmpty {
                                Button("Limpiar (\(selectedIds.count))") {
                                    selectedIds.removeAll()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(isExporting)
                            }
                        }

                        if stagingTempBytes > 0 {
                            HStack {
                                Label(
                                    "Temporales de respaldo: \(Formatters.bytes(stagingTempBytes))",
                                    systemImage: "clock.arrow.circlepath"
                                )
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                Spacer()
                                Button("Borrar temporales") {
                                    Self.cleanupStagingDir()
                                    stagingTempBytes = Self.currentStagingBytes()
                                }
                                .font(.caption2.bold())
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                        }

                        if exceedsAvailableSpace {
                            Label(
                                "Seleccionaste \(Formatters.bytes(selectedBytes)), pero solo quedan \(Formatters.bytes(deviceStorage.availableBytes)) libres en el iPhone para preparar el archivo temporal. Selecciona menos videos por tanda (o libera primero 1 GB en Duplicados/Borrosas).",
                                systemImage: "exclamationmark.triangle.fill"
                            )
                            .font(.caption2)
                            .foregroundStyle(.orange)
                        }
                    }
                    .padding(.vertical, 4)
                }

                // Filter bar & Video list
                Section {
                    Picker("Filtro", selection: $filter) {
                        ForEach(BackupVideoFilter.allCases) { f in
                            Text(f.rawValue).tag(f)
                        }
                    }
                    .pickerStyle(.segmented)

                    if filteredVideos.isEmpty {
                        Text(filter == .backedUp
                             ? "Aún no has marcado videos como respaldados en Drive."
                             : "No hay videos pendientes en este filtro.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 8)
                    } else {
                        ForEach(filteredVideos) { video in
                            let isSelected = selectedIds.contains(video.id)
                            let isBackedUp = analyzer.backedUpIds.contains(video.id)

                            HStack(spacing: 12) {
                                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundStyle(isSelected ? .blue : .secondary)

                                Color(.secondarySystemFill)
                                    .frame(width: 72, height: 48)
                                    .overlay {
                                        AssetThumbnailView(asset: video.asset, targetSize: CGSize(width: 160, height: 110))
                                            .id(video.id)
                                    }
                                    .clipped()
                                    .overlay(alignment: .bottomTrailing) {
                                        Text(Formatters.duration(video.duration))
                                            .font(.caption2.bold().monospacedDigit())
                                            .padding(.horizontal, 4)
                                            .padding(.vertical, 1)
                                            .background(.black.opacity(0.75))
                                            .foregroundStyle(.white)
                                            .clipShape(RoundedRectangle(cornerRadius: 4))
                                            .padding(2)
                                    }
                                    .clipShape(RoundedRectangle(cornerRadius: 7))

                                VStack(alignment: .leading, spacing: 3) {
                                    Text(video.filename)
                                        .font(.subheadline.bold())
                                        .lineLimit(1)

                                    HStack(spacing: 6) {
                                        if isBackedUp {
                                            Text("Drive ✓")
                                                .font(.caption2.bold())
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1)
                                                .background(Color.green.opacity(0.18))
                                                .foregroundStyle(.green)
                                                .clipShape(Capsule())
                                        }
                                        if video.isCloudOnly {
                                            Image(systemName: "icloud")
                                                .font(.caption2)
                                                .foregroundStyle(.cyan)
                                        }
                                        if !video.resolutionLabel.isEmpty {
                                            Text(video.resolutionLabel)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }

                                Spacer()

                                Text(Formatters.bytes(video.sizeBytes))
                                    .font(.subheadline.bold().monospacedDigit())
                                    .foregroundStyle(isSelected ? .blue : .primary)
                            }
                            .contentShape(Rectangle())
                            .listRowBackground(isSelected ? Color.blue.opacity(0.08) : nil)
                            .onTapGesture {
                                guard !isExporting else { return }
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                if isSelected {
                                    selectedIds.remove(video.id)
                                } else {
                                    selectedIds.insert(video.id)
                                }
                            }
                            .onLongPressGesture(minimumDuration: 0.35) {
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                activeSheet = .preview(video)
                            }
                        }
                    }
                } header: {
                    Text("Videos ordenados por tamaño · Toca para elegir · Mantén para ver")
                }

                // Helpful tip for Google Drive in Files + Google Photos shortcut
                Section("Google Drive, Telegram y Google Fotos") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("• Guardar en carpeta (Google Drive): en la app Archivos → Explorar → ⋯ → Editar activa \"Google Drive\" (solo 1 vez).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("• Botón Compartir (↑): envía directo a la app de Google Drive o a Telegram (Mensajes guardados).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("• ¿Quieres que nadie pueda ver tus videos en Drive o Telegram? Usa la \"Bóveda cifrada (AES-256)\" desde Resumen.")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        HStack(spacing: 10) {
                            Button {
                                if let url = URL(string: "googledrive://") {
                                    UIApplication.shared.open(url)
                                }
                            } label: {
                                Label("Drive", systemImage: "folder.fill")
                                    .font(.caption.bold())
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button {
                                if let url = URL(string: "tg://") {
                                    UIApplication.shared.open(url)
                                }
                            } label: {
                                Label("Telegram", systemImage: "paperplane.fill")
                                    .font(.caption.bold())
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button {
                                if let url = URL(string: "googlephotos://") {
                                    UIApplication.shared.open(url)
                                }
                            } label: {
                                Label("Fotos", systemImage: "photo.on.rectangle.angled")
                                    .font(.caption.bold())
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            // Sticky Export Bar
            if isExporting || !selectedIds.isEmpty {
                VStack(spacing: 8) {
                    if isExporting {
                        ProgressView(value: exportProgress)
                            .tint(.blue)
                        Text(exportStatus)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        HStack {
                            Text("\(selectedIds.count) video(s) seleccionados")
                                .font(.caption.bold())
                            Spacer()
                            Text(Formatters.bytes(selectedBytes))
                                .font(.caption.bold().monospacedDigit())
                                .foregroundStyle(exceedsAvailableSpace ? .orange : .blue)
                        }

                        if vaultStore.hasLinkedDriveFolder {
                            HStack(spacing: 8) {
                                Button {
                                    startExport(destination: .directLinkedDrive)
                                } label: {
                                    Label("Copiar directo a Drive", systemImage: "externaldrive.badge.icloud")
                                        .font(.subheadline.bold())
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 6)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.blue)

                                Button {
                                    startExport(destination: .shareSheet)
                                } label: {
                                    Label("App / TG", systemImage: "square.and.arrow.up")
                                        .font(.subheadline.bold())
                                        .padding(.vertical, 6)
                                        .padding(.horizontal, 4)
                                }
                                .buttonStyle(.bordered)
                            }
                        } else {
                            HStack(spacing: 10) {
                                Button {
                                    startExport(destination: .shareSheet)
                                } label: {
                                    Label("Subir con app Drive / TG", systemImage: "square.and.arrow.up")
                                        .font(.subheadline.bold())
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 6)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.blue)

                                Button {
                                    startExport(destination: .filesFolder)
                                } label: {
                                    Label("Archivos", systemImage: "folder.badge.plus")
                                        .font(.subheadline.bold())
                                        .padding(.vertical, 6)
                                        .padding(.horizontal, 4)
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                }
                .padding()
                .background(Color(.systemBackground))
                .overlay(Divider(), alignment: .top)
            }
        }
        .navigationTitle("Respaldo a Drive")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            stagingTempBytes = Self.currentStagingBytes()
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .preview(let item):
                MediaPreviewSheet(item: item, defaultReason: "Respaldo Drive")
            }
        }
        .alert("¿Se guardaron tus videos?", isPresented: $showPostBackupAlert) {
            let ids = pendingConfirmIds
            let totalBytes = ids.reduce(Int64(0)) { $0 + (analyzer.itemsById[$1]?.sizeBytes ?? 0) }
            Button("Marcar Drive ✓ y enviar a Papelera (\(Formatters.bytes(totalBytes)))", role: .destructive) {
                analyzer.markAsBackedUp(ids)
                analyzer.stageForTrash(ids, reason: "Respaldado en Google Drive")
                selectedIds.subtract(ids)
                pendingConfirmIds.removeAll()
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            }
            Button("Solo marcar como Drive ✓") {
                analyzer.markAsBackedUp(ids)
                selectedIds.subtract(ids)
                pendingConfirmIds.removeAll()
            }
            Button("Todavía no", role: .cancel) {
                pendingConfirmIds.removeAll()
            }
        } message: {
            Text(backupSuccessMessage ?? "Si confirmaste la subida en Google Drive o Telegram, puedes marcar \(pendingConfirmIds.count) video(s) como respaldados y enviarlos a la Papelera segura para liberar espacio en tu iPhone.")
        }
        .alert(
            "Aviso de respaldo",
            isPresented: Binding(
                get: { backupErrorMessage != nil },
                set: { if !$0 { backupErrorMessage = nil } }
            )
        ) {
            Button("Aceptar", role: .cancel) { backupErrorMessage = nil }
        } message: {
            Text(backupErrorMessage ?? "")
        }
    }

    private func selectSafeBatch() {
        // Clear any leftover temp staging first so free space is accurate
        Self.cleanupStagingDir()
        stagingTempBytes = 0

        let free = deviceStorage.availableBytes
        let budget = safeBatchLimitBytes
        let singleMax = free > 0 ? Int64(Double(free) * 0.72) : 1_500_000_000

        var picked = Set<String>()
        var running: Int64 = 0

        // Iterate heaviest first, SKIPPING (not breaking!) videos that are individually larger than free space
        for video in analyzer.heavyVideos where !analyzer.backedUpIds.contains(video.id) {
            if video.sizeBytes <= 0 { continue }
            if video.sizeBytes > singleMax { continue }

            if picked.isEmpty && video.sizeBytes > budget {
                // Allow a single large video that still fits under 72% of free space
                picked.insert(video.id)
                running += video.sizeBytes
                break
            }
            if running + video.sizeBytes <= budget {
                picked.insert(video.id)
                running += video.sizeBytes
            }
            if picked.count >= 8 { break }
        }

        if picked.isEmpty {
            backupErrorMessage = "No hay videos sin respaldar que quepan en el espacio libre temporal actual (\(Formatters.bytes(free))). Libera primero algo de espacio en Duplicados/Borrosas o vacía \"Eliminados\" en Apple Fotos."
        } else {
            selectedIds = picked
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
    }

    private func startExport(destination: BackupExportDestination) {
        let targets = selectedVideos
        guard !targets.isEmpty, !isExporting else { return }

        // Clean previous staging BEFORE checking free space & writing new batch
        Self.cleanupStagingDir()
        stagingTempBytes = 0
        backupSuccessMessage = nil

        let freeNow = DeviceStorageService.currentMetrics().availableBytes
        if freeNow > 0 && selectedBytes > Int64(Double(freeNow) * 0.90) {
            backupErrorMessage = "Los \(targets.count) videos pesan \(Formatters.bytes(selectedBytes)) y solo quedan \(Formatters.bytes(freeNow)) libres en el iPhone para preparar el archivo temporal. Selecciona 1 o 2 videos más pequeños primero, o libera espacio en Papelera → Eliminados."
            return
        }

        isExporting = true
        exportProgress = 0.02
        exportStatus = "Preparando \(targets.count) video(s) en calidad original..."

        Task {
            let stagingDir = Self.stagingDirectoryURL()
            try? FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

            var urls: [URL] = []
            var exportedIds: [String] = []
            var firstError: String?

            for (idx, item) in targets.enumerated() {
                exportStatus = "Exportando \(idx + 1)/\(targets.count): \(item.filename)..."
                let baseFrac = Double(idx) / Double(targets.count)
                let stepFrac = 1.0 / Double(targets.count)
                exportProgress = max(0.02, baseFrac)

                do {
                    let fileURL = try await Self.writeOriginalVideo(
                        for: item,
                        into: stagingDir,
                        index: idx
                    ) { pct in
                        Task { @MainActor in
                            exportProgress = min(0.99, baseFrac + pct * stepFrac)
                        }
                    }

                    // Ensure Share Extensions & FileProvider can read cleanly
                    try? FileManager.default.setAttributes(
                        [.protectionKey: FileProtectionType.none],
                        ofItemAtPath: fileURL.path
                    )

                    if destination == .directLinkedDrive {
                        exportStatus = "Copiando a Drive (\(idx + 1)/\(targets.count)): \(item.filename)..."
                        _ = try await vaultStore.copyFileToLinkedDrive(
                            sourceURL: fileURL,
                            subfolderName: "Videos Respaldo",
                            preferredFilename: fileURL.lastPathComponent
                        )
                        // Already copied into Google Drive FileProvider container -> free local staging right away
                        try? FileManager.default.removeItem(at: fileURL)
                    }

                    urls.append(fileURL)
                    exportedIds.append(item.id)
                } catch {
                    if firstError == nil {
                        firstError = error.localizedDescription
                    }
                }
            }

            isExporting = false
            stagingTempBytes = Self.currentStagingBytes()

            if exportedIds.isEmpty {
                Self.cleanupStagingDir()
                stagingTempBytes = 0
                backupErrorMessage = firstError ?? "No se pudieron preparar los videos. Verifica espacio temporal libre o Wi-Fi si están en iCloud."
            } else {
                pendingConfirmIds = exportedIds
                switch destination {
                case .directLinkedDrive:
                    let folderLabel = vaultStore.linkedDriveFolderName ?? "Google Drive"
                    backupSuccessMessage = "Se copiaron \(exportedIds.count) video(s) directamente a tu carpeta \"\(folderLabel)/Videos Respaldo\" en Google Drive. Drive sincronizará la subida en segundo plano.\n\n¿Deseas marcarlos como Drive ✓ y enviarlos a la Papelera?"
                    showPostBackupAlert = true
                case .filesFolder:
                    NativeSystemPresenter.shared.presentDocumentExportPicker(urls: urls) { didExport in
                        finishExportSession(didComplete: didExport)
                    }
                case .shareSheet:
                    NativeSystemPresenter.shared.presentShareSheet(urls: urls) { completed in
                        finishExportSession(didComplete: completed)
                    }
                }
            }
        }
    }

    private func finishExportSession(didComplete: Bool) {
        // NOTE: Do NOT delete stagingDir immediately here! Google Drive & Telegram
        // extensions may still be copying/uploading asynchronously right after the sheet closes.
        stagingTempBytes = Self.currentStagingBytes()
        if didComplete && !pendingConfirmIds.isEmpty {
            showPostBackupAlert = true
        } else if !didComplete {
            pendingConfirmIds.removeAll()
        }
    }

    /// Uses Caches (not tmp/) with FileProtectionType.none so iOS Share Extensions (Google Drive / Telegram)
    /// can always read exported videos cleanly.
    static func stagingDirectoryURL() -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("LimpiaFotosDriveBackup", isDirectory: true)
    }

    static func cleanupStagingDir() {
        let dir = stagingDirectoryURL()
        try? FileManager.default.removeItem(at: dir)
    }

    static func currentStagingBytes() -> Int64 {
        let fm = FileManager.default
        let dir = stagingDirectoryURL()
        guard let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else {
            return 0
        }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            if let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
               vals.isRegularFile == true {
                total += Int64(vals.fileSize ?? 0)
            }
        }
        return total
    }

    private static func writeOriginalVideo(
        for item: MediaItem,
        into dir: URL,
        index: Int,
        onProgress: @escaping (Double) -> Void
    ) async throws -> URL {
        let resources = PHAssetResource.assetResources(for: item.asset)
        guard let resource = resources.first(where: { $0.type == .fullSizeVideo || $0.type == .video }) ?? resources.first else {
            throw NSError(domain: "LimpiaFotos", code: 1, userInfo: [NSLocalizedDescriptionKey: "No se encontró el archivo original del video."])
        }

        let rawName = resource.originalFilename.isEmpty ? "Video_\(index + 1).MOV" : resource.originalFilename
        var destURL = dir.appendingPathComponent(rawName)
        if FileManager.default.fileExists(atPath: destURL.path) {
            let ext = destURL.pathExtension
            let stem = destURL.deletingPathExtension().lastPathComponent
            destURL = dir.appendingPathComponent("\(stem)_\(index + 1).\(ext.isEmpty ? "MOV" : ext)")
        }

        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        options.progressHandler = { progress in
            onProgress(progress)
        }

        return try await withCheckedThrowingContinuation { continuation in
            PHAssetResourceManager.default().writeData(for: resource, toFile: destURL, options: options) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: destURL)
                }
            }
        }
    }
}

/// Native iOS multi-file export picker (supports saving directly into Google Drive folders via Files).
struct DocumentExportPicker: UIViewControllerRepresentable {
    let urls: [URL]
    let onComplete: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onComplete: onComplete)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: urls, asCopy: true)
        picker.delegate = context.coordinator
        picker.shouldShowFileExtensions = true
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onComplete: (Bool) -> Void
        private var finished = false

        init(onComplete: @escaping (Bool) -> Void) {
            self.onComplete = onComplete
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard !finished else { return }
            finished = true
            onComplete(true)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            guard !finished else { return }
            finished = true
            onComplete(false)
        }
    }
}

/// Native iOS Share Sheet (lets user pick the Google Drive or Telegram app icon directly).
struct ShareActivitySheet: UIViewControllerRepresentable {
    let urls: [URL]
    let onComplete: (Bool) -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: urls, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, completed, _, _ in
            onComplete(completed)
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
