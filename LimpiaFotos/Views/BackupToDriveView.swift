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
    case filesFolder
    case shareSheet
}

struct BackupToDriveView: View {
    @EnvironmentObject private var analyzer: PhotoAnalyzer

    @State private var filter: BackupVideoFilter = .unbacked
    @State private var selectedIds: Set<String> = []
    @State private var isExporting: Bool = false
    @State private var exportProgress: Double = 0
    @State private var exportStatus: String = ""
    @State private var exportedURLs: [URL] = []
    @State private var pendingConfirmIds: [String] = []
    @State private var activeDestination: BackupExportDestination?
    @State private var showPostBackupAlert: Bool = false
    @State private var backupErrorMessage: String?
    @State private var previewItem: MediaItem?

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

    /// Safe staging budget: at most 45% of free iPhone space (clamped 150 MB ... 1.5 GB)
    private var safeBatchLimitBytes: Int64 {
        let free = deviceStorage.availableBytes
        guard free > 0 else { return 500_000_000 }
        let fortyFivePct = Int64(Double(free) * 0.45)
        return max(150_000_000, min(1_500_000_000, fortyFivePct))
    }

    private var exceedsSafeSpace: Bool {
        deviceStorage.availableBytes > 0 && selectedBytes > Int64(Double(deviceStorage.availableBytes) * 0.60)
    }

    var body: some View {
        VStack(spacing: 0) {
            List {
                // Hero Summary & Safe-Batch Card
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Respaldo a Google Drive")
                                    .font(.headline)
                                Text("\(analyzer.backedUpVideosCount) de \(analyzer.heavyVideos.count) videos ya marcados en Drive (\(Formatters.bytes(analyzer.backedUpVideoBytes)))")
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
                                "Libre en iPhone: \(Formatters.bytes(deviceStorage.availableBytes)) · Lote recomendado: hasta \(Formatters.bytes(safeBatchLimitBytes))",
                                systemImage: "iphone"
                            )
                            .font(.caption2.bold().monospacedDigit())
                            .foregroundStyle(deviceStorage.usedFraction > 0.90 ? .orange : .secondary)
                        }

                        Text("Exporta videos en calidad 100% original directo a tu carpeta de Google Drive (4 TB). Al terminar, puedes marcarlos como Drive ✓ y enviarlos a la Papelera para liberar tu iPhone e iCloud.")
                            .font(.caption)
                            .foregroundStyle(.secondary)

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

                        if exceedsSafeSpace {
                            Label(
                                "El lote seleccionado (\(Formatters.bytes(selectedBytes))) supera el 60% del espacio libre actual. Respalda menos videos por tanda para evitar falta de espacio temporal.",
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
                                previewItem = video
                            }
                        }
                    }
                } header: {
                    Text("Videos ordenados por tamaño · Toca para elegir · Mantén para ver")
                }

                // Helpful tip for Google Drive in Files + Google Photos shortcut
                Section("Google Drive y Google Fotos (4 TB Google One)") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Si al elegir carpeta no ves \"Google Drive\", abre la app Archivos de iPhone → Explorar → botón ⋯ → Editar y activa Google Drive (solo se hace una vez).")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        Text("Para respaldo automático diario de toda tu fototeca en los mismos 4 TB, también puedes usar la app oficial de Google Fotos.")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        HStack(spacing: 10) {
                            Button {
                                if let url = URL(string: "googledrive://") {
                                    UIApplication.shared.open(url)
                                }
                            } label: {
                                Label("Abrir Drive", systemImage: "folder.fill")
                                    .font(.caption.bold())
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button {
                                if let url = URL(string: "googlephotos://") {
                                    UIApplication.shared.open(url)
                                }
                            } label: {
                                Label("Abrir Google Fotos", systemImage: "photo.on.rectangle.angled")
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
                                .foregroundStyle(.blue)
                        }

                        HStack(spacing: 10) {
                            Button {
                                startExport(destination: .filesFolder)
                            } label: {
                                Label("Guardar en Google Drive", systemImage: "folder.badge.plus")
                                    .font(.subheadline.bold())
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 6)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.blue)

                            Button {
                                startExport(destination: .shareSheet)
                            } label: {
                                Image(systemName: "square.and.arrow.up")
                                    .font(.subheadline.bold())
                                    .padding(.vertical, 6)
                                    .padding(.horizontal, 6)
                            }
                            .buttonStyle(.bordered)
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
        .sheet(isPresented: Binding(
            get: { activeDestination == .filesFolder && !exportedURLs.isEmpty },
            set: { if !$0 { finishExportSession(didComplete: false) } }
        )) {
            DocumentExportPicker(urls: exportedURLs) { didExport in
                finishExportSession(didComplete: didExport)
            }
        }
        .sheet(isPresented: Binding(
            get: { activeDestination == .shareSheet && !exportedURLs.isEmpty },
            set: { if !$0 { finishExportSession(didComplete: false) } }
        )) {
            ShareActivitySheet(urls: exportedURLs) { completed in
                finishExportSession(didComplete: completed)
            }
        }
        .sheet(item: $previewItem) { item in
            MediaPreviewSheet(item: item, defaultReason: "Respaldo Drive")
        }
        .alert("¿Se guardaron en tu Google Drive?", isPresented: $showPostBackupAlert) {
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
            Text("Si confirmaste la subida en Google Drive, puedes marcar \(pendingConfirmIds.count) video(s) como respaldados y enviarlos a la Papelera segura para liberar espacio en tu iPhone.")
        }
        .alert(
            "Error al preparar videos",
            isPresented: Binding(
                get: { backupErrorMessage != nil },
                set: { if !$0 { backupErrorMessage = nil } }
            )
        ) {
            Button("Aceptar", role: .cancel) { backupErrorMessage = nil }
        } message: {
            Text(backupErrorMessage ?? "")
        }
        .onDisappear {
            Self.cleanupStagingDir()
        }
    }

    private func selectSafeBatch() {
        let budget = safeBatchLimitBytes
        var picked = Set<String>()
        var running: Int64 = 0
        for video in analyzer.heavyVideos where !analyzer.backedUpIds.contains(video.id) {
            if video.sizeBytes <= 0 { continue }
            if picked.isEmpty && video.sizeBytes > budget {
                // Always allow picking at least 1 heavy video if user has enough room
                if deviceStorage.availableBytes == 0 || video.sizeBytes < Int64(Double(deviceStorage.availableBytes) * 0.75) {
                    picked.insert(video.id)
                }
                break
            }
            if running + video.sizeBytes <= budget {
                picked.insert(video.id)
                running += video.sizeBytes
            }
            if picked.count >= 12 { break }
        }
        selectedIds = picked
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func startExport(destination: BackupExportDestination) {
        let targets = selectedVideos
        guard !targets.isEmpty, !isExporting else { return }

        isExporting = true
        exportProgress = 0.02
        exportStatus = "Preparando \(targets.count) video(s) en calidad original..."
        Self.cleanupStagingDir()

        Task {
            let stagingDir = Self.stagingDirectoryURL()
            try? FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

            var urls: [URL] = []
            var exportedIds: [String] = []
            var firstError: String?

            for (idx, item) in targets.enumerated() {
                exportStatus = "Exportando \(idx + 1)/\(targets.count): \(item.filename)..."
                exportProgress = Double(idx) / Double(targets.count)
                do {
                    let fileURL = try await Self.writeOriginalVideo(for: item, into: stagingDir, index: idx)
                    urls.append(fileURL)
                    exportedIds.append(item.id)
                } catch {
                    if firstError == nil {
                        firstError = error.localizedDescription
                    }
                }
                exportProgress = Double(idx + 1) / Double(targets.count)
            }

            isExporting = false
            if urls.isEmpty {
                Self.cleanupStagingDir()
                backupErrorMessage = firstError ?? "No se pudieron preparar los videos. Verifica que tengas espacio temporal libre o Wi-Fi si están en iCloud."
            } else {
                exportedURLs = urls
                pendingConfirmIds = exportedIds
                activeDestination = destination
            }
        }
    }

    private func finishExportSession(didComplete: Bool) {
        activeDestination = nil
        exportedURLs.removeAll()
        Self.cleanupStagingDir()
        if didComplete && !pendingConfirmIds.isEmpty {
            showPostBackupAlert = true
        } else if !didComplete {
            pendingConfirmIds.removeAll()
        }
    }

    private static func stagingDirectoryURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("LimpiaFotosDriveBackup", isDirectory: true)
    }

    private static func cleanupStagingDir() {
        let dir = stagingDirectoryURL()
        try? FileManager.default.removeItem(at: dir)
    }

    private static func writeOriginalVideo(for item: MediaItem, into dir: URL, index: Int) async throws -> URL {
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

/// Native iOS Share Sheet (lets user pick the Google Drive app icon directly).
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
