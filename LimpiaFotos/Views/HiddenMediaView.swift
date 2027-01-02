import AVKit
import LocalAuthentication
import Photos
import SwiftUI
import UIKit

enum HiddenFilter: String, CaseIterable, Identifiable {
    case heaviest = "Más pesados"
    case recent = "Recientes"
    case videos = "Videos"
    case photos = "Fotos"

    var id: String { rawValue }
}

private enum HiddenActiveSheet: Identifiable {
    case preview(MediaItem)
    case exportVaultDrive([URL])
    case shareVaultTelegram([URL])

    var id: String {
        switch self {
        case .preview(let item):
            return "prev_\(item.id)"
        case .exportVaultDrive(let urls):
            return "vdrive_\(urls.map(\.lastPathComponent).joined(separator: ","))"
        case .shareVaultTelegram(let urls):
            return "vtg_\(urls.map(\.lastPathComponent).joined(separator: ","))"
        }
    }
}

struct HiddenMediaView: View {
    @EnvironmentObject private var analyzer: PhotoAnalyzer
    @ObservedObject private var vaultAuth = VaultAuthManager.shared
    @Environment(\.scenePhase) private var scenePhase

    @State private var isUnlocked: Bool = false
    @State private var authError: String?
    @State private var didAttemptUnlock: Bool = false

    @State private var filter: HiddenFilter = .heaviest
    @State private var selectedIds: Set<String> = []
    @State private var isDeleting: Bool = false
    @State private var lastDeletedCount: Int = 0
    @State private var showDeleteSuccess: Bool = false
    @State private var activeSheet: HiddenActiveSheet?

    // Direct encrypt-to-Vault (Drive / Telegram) right from Hidden
    @State private var isEncrypting: Bool = false
    @State private var encryptProgress: Double = 0
    @State private var encryptStatus: String = ""
    @State private var showVaultPasswordPrompt: Bool = false
    @State private var vaultPasswordInput: String = ""
    @State private var pendingEncryptToTelegram: Bool = false
    @State private var pendingEncryptedIds: [String] = []
    @State private var showDeleteAfterEncryptAlert: Bool = false
    @State private var actionErrorMessage: String?

    private let gridColumns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
    ]

    private var visibleItems: [MediaItem] {
        switch filter {
        case .heaviest:
            return analyzer.hiddenItems.sorted { $0.sizeBytes > $1.sizeBytes }
        case .recent:
            return analyzer.hiddenItems.sorted { ($0.creationDate ?? .distantPast) > ($1.creationDate ?? .distantPast) }
        case .videos:
            return analyzer.hiddenItems.filter { $0.isVideo }.sorted { $0.sizeBytes > $1.sizeBytes }
        case .photos:
            return analyzer.hiddenItems.filter { !$0.isVideo }.sorted { $0.sizeBytes > $1.sizeBytes }
        }
    }

    private var totalHiddenBytes: Int64 {
        analyzer.hiddenItems.reduce(0) { $0 + $1.sizeBytes }
    }

    private var hiddenVideosCount: Int {
        analyzer.hiddenItems.filter { $0.isVideo }.count
    }

    private var hiddenPhotosCount: Int {
        max(0, analyzer.hiddenItems.count - hiddenVideosCount)
    }

    private var selectedItems: [MediaItem] {
        analyzer.hiddenItems.filter { selectedIds.contains($0.id) }
    }

    private var selectedBytes: Int64 {
        selectedItems.reduce(0) { $0 + $1.sizeBytes }
    }

    var body: some View {
        Group {
            if !isUnlocked {
                lockedView
            } else {
                unlockedContentView
            }
        }
        .navigationTitle("Álbum Oculto")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if isUnlocked {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        lockAndClear()
                    } label: {
                        Label("Bloquear", systemImage: "lock.fill")
                    }
                }
            }
        }
        .onAppear {
            if !isUnlocked && !didAttemptUnlock {
                didAttemptUnlock = true
                Task { await authenticateDeviceOwner() }
            }
        }
        .onDisappear {
            lockAndClear()
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background || phase == .inactive {
                lockAndClear()
            }
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .preview(let item):
                HiddenPreviewSheet(item: item)
            case .exportVaultDrive(let urls):
                DocumentExportPicker(urls: urls) { ok in
                    finishVaultExport(didComplete: ok)
                }
            case .shareVaultTelegram(let urls):
                ShareActivitySheet(urls: urls) { ok in
                    finishVaultExport(didComplete: ok)
                }
            }
        }
        .alert("Contraseña de Bóveda AES-256", isPresented: $showVaultPasswordPrompt) {
            SecureField("Contraseña (mín. 6 caracteres)", text: $vaultPasswordInput)
            Button("Cancelar", role: .cancel) { vaultPasswordInput = "" }
            Button("Cifrar") {
                let pwd = vaultPasswordInput
                vaultPasswordInput = ""
                guard pwd.count >= 6 else {
                    actionErrorMessage = "La contraseña debe tener al menos 6 caracteres."
                    return
                }
                encryptSelectedToVault(password: pwd, toTelegram: pendingEncryptToTelegram)
            }
        } message: {
            Text("Ingresa tu contraseña maestra para cifrar estos archivos ocultos en formato .lfvault antes de enviarlos a \(pendingEncryptToTelegram ? "Telegram" : "Google Drive").")
        }
        .alert("¿Eliminar originales de Ocultos?", isPresented: $showDeleteAfterEncryptAlert) {
            let ids = pendingEncryptedIds
            Button("Eliminar de Ocultos (\(ids.count))", role: .destructive) {
                Task {
                    let ok = await analyzer.deleteHiddenAssets(ids)
                    if ok {
                        selectedIds.subtract(ids)
                        lastDeletedCount = ids.count
                        showDeleteSuccess = true
                    }
                    pendingEncryptedIds.removeAll()
                }
            }
            Button("Conservar en Ocultos", role: .cancel) {
                selectedIds.subtract(ids)
                pendingEncryptedIds.removeAll()
            }
        } message: {
            Text("Tus \(pendingEncryptedIds.count) archivo(s) cifrados (.lfvault) ya se guardaron. ¿Deseas eliminar los originales del álbum Oculto de tu iPhone?")
        }
        .alert(
            "Álbum Oculto",
            isPresented: Binding(
                get: { actionErrorMessage != nil },
                set: { if !$0 { actionErrorMessage = nil } }
            )
        ) {
            Button("Aceptar", role: .cancel) { actionErrorMessage = nil }
        } message: {
            Text(actionErrorMessage ?? "")
        }
    }

    // MARK: - Locked Screen (Face ID / Passcode)

    private var lockedView: some View {
        VStack(spacing: 18) {
            Spacer()

            Image(systemName: "eye.slash.circle.fill")
                .font(.system(size: 62))
                .foregroundStyle(.purple)

            VStack(spacing: 6) {
                Text("Álbum Oculto protegido")
                    .font(.title2.bold())
                Text("Tus fotos y videos ocultos se analizan y depuran completamente aparte: nunca se mezclan con las fotos normales ni aparecen en la papelera general.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            if let authError {
                Text(authError)
                    .font(.caption.bold())
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            }

            Button {
                Task { await authenticateDeviceOwner() }
            } label: {
                Label("Desbloquear con Face ID / Código", systemImage: "faceid")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
            .tint(.purple)

            Spacer()
        }
        .padding(28)
        .background(Color(.systemGroupedBackground))
    }

    // MARK: - Unlocked Hidden Gallery

    private var unlockedContentView: some View {
        VStack(spacing: 0) {
            if analyzer.isLoadingHidden {
                Spacer()
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Cargando álbum Oculto...")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            } else if analyzer.hiddenItems.isEmpty {
                Spacer()
                VStack(spacing: 12) {
                    Image(systemName: "eye.slash")
                        .font(.system(size: 46))
                        .foregroundStyle(.purple)
                    Text("Sin elementos en Oculto")
                        .font(.headline)
                    Text("No se encontraron fotos ni videos en tu álbum Oculto.\n\nNota de iOS: Si sí tienes archivos ocultos pero no aparecen aquí, revisa en Configuración del iPhone → Apps → Fotos que esté activado \"Mostrar álbum Oculto\".")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button {
                        Task { await analyzer.loadHiddenItems() }
                    } label: {
                        Label("Volver a buscar", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                }
                .padding(28)
                Spacer()
            } else {
                ScrollView {
                    VStack(spacing: 14) {
                        // Summary Card
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Espacio en Álbum Oculto")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Text(Formatters.bytes(totalHiddenBytes))
                                        .font(.title2.bold().monospacedDigit())
                                        .foregroundStyle(.purple)
                                }
                                Spacer()
                                VStack(alignment: .trailing, spacing: 2) {
                                    Text("\(analyzer.hiddenItems.count) elementos")
                                        .font(.subheadline.bold().monospacedDigit())
                                    Text("\(hiddenPhotosCount) fotos · \(hiddenVideosCount) videos")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }

                            if showDeleteSuccess {
                                Label(
                                    "Se enviaron \(lastDeletedCount) archivo(s) a Eliminados de Fotos",
                                    systemImage: "checkmark.seal.fill"
                                )
                                .font(.caption.bold())
                                .foregroundStyle(.green)
                            }

                            HStack(spacing: 8) {
                                Button("Seleccionar visibles (\(min(visibleItems.count, 100)))") {
                                    selectedIds.formUnion(visibleItems.prefix(100).map(\.id))
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)

                                if !selectedIds.isEmpty {
                                    Button("Desmarcar (\(selectedIds.count))") {
                                        selectedIds.removeAll()
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }
                        }
                        .padding()
                        .background(Color(.secondarySystemGroupedBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 14))

                        Picker("Filtro", selection: $filter) {
                            ForEach(HiddenFilter.allCases) { f in
                                Text(f.rawValue).tag(f)
                            }
                        }
                        .pickerStyle(.segmented)

                        Text("Separado de tus fotos normales · Toca para seleccionar · Mantén presionado para ver")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        LazyVGrid(columns: gridColumns, spacing: 12) {
                            ForEach(visibleItems) { item in
                                let isSelected = selectedIds.contains(item.id)
                                MediaGridTile(
                                    item: item,
                                    badgeText: item.isVideo ? "Oculto Vid" : "Oculto",
                                    badgeColor: .purple,
                                    isQueued: isSelected,
                                    onTapPreview: { activeSheet = .preview(item) },
                                    onToggleTrash: {
                                        if isSelected {
                                            selectedIds.remove(item.id)
                                        } else {
                                            selectedIds.insert(item.id)
                                        }
                                    }
                                )
                            }
                        }
                    }
                    .padding()
                }
                .background(Color(.systemGroupedBackground))

                // Dedicated Sticky Action Bar (Delete directly OR Encrypt to Vault Drive/Telegram)
                if isEncrypting || !selectedIds.isEmpty {
                    VStack(spacing: 8) {
                        if isEncrypting {
                            ProgressView(value: encryptProgress)
                                .tint(.indigo)
                            Text(encryptStatus)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        } else {
                            HStack {
                                Text("\(selectedIds.count) oculto(s) seleccionados")
                                    .font(.caption.bold())
                                Spacer()
                                Text(Formatters.bytes(selectedBytes))
                                    .font(.caption.bold().monospacedDigit())
                                    .foregroundStyle(.purple)
                            }

                            HStack(spacing: 8) {
                                Button {
                                    Task {
                                        isDeleting = true
                                        let ids = Array(selectedIds)
                                        let ok = await analyzer.deleteHiddenAssets(ids)
                                        isDeleting = false
                                        if ok {
                                            selectedIds.subtract(ids)
                                            lastDeletedCount = ids.count
                                            showDeleteSuccess = true
                                        }
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        if isDeleting {
                                            ProgressView().tint(.white)
                                        } else {
                                            Image(systemName: "trash.fill")
                                        }
                                        Text("Eliminar")
                                    }
                                    .font(.subheadline.bold())
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 6)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.red)
                                .disabled(isDeleting)

                                Menu {
                                    Button {
                                        beginEncryptFromHidden(toTelegram: false)
                                    } label: {
                                        Label("Cifrar AES-256 → Google Drive", systemImage: "folder.badge.plus")
                                    }
                                    Button {
                                        beginEncryptFromHidden(toTelegram: true)
                                    } label: {
                                        Label("Cifrar AES-256 → Telegram", systemImage: "paperplane.fill")
                                    }
                                } label: {
                                    Label("Cifrar", systemImage: "lock.shield.fill")
                                        .font(.subheadline.bold())
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 6)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.indigo)
                                .disabled(isDeleting)
                            }
                        }
                    }
                    .padding()
                    .background(Color(.systemBackground))
                    .overlay(Divider(), alignment: .top)
                }
            }
        }
    }

    // MARK: - Auth & Actions

    private func authenticateDeviceOwner() async {
        let context = LAContext()
        var err: NSError?
        if context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) {
            do {
                let ok = try await context.evaluatePolicy(
                    .deviceOwnerAuthentication,
                    localizedReason: "Desbloquear tus fotos y videos ocultos en LimpiaFotos"
                )
                if ok {
                    authError = nil
                    isUnlocked = true
                    await analyzer.loadHiddenItems()
                }
            } catch {
                authError = "Autenticación cancelada. Toca el botón para intentar de nuevo."
            }
        } else {
            // Device without passcode configured: unlock directly
            isUnlocked = true
            await analyzer.loadHiddenItems()
        }
    }

    private func lockAndClear() {
        isUnlocked = false
        selectedIds.removeAll()
        activeSheet = nil
        analyzer.clearHiddenItemsFromMemory()
    }

    private func beginEncryptFromHidden(toTelegram: Bool) {
        pendingEncryptToTelegram = toTelegram
        if let pwd = vaultAuth.unlockedPassword {
            encryptSelectedToVault(password: pwd, toTelegram: toTelegram)
        } else {
            showVaultPasswordPrompt = true
        }
    }

    private func encryptSelectedToVault(password: String, toTelegram: Bool) {
        let targets = selectedItems
        guard !targets.isEmpty, !isEncrypting else { return }

        VaultCryptoService.cleanupEncryptedStaging()
        isEncrypting = true
        encryptProgress = 0.02
        encryptStatus = "Cifrando \(targets.count) archivo(s) ocultos..."

        Task {
            var outURLs: [URL] = []
            var okIds: [String] = []
            var firstErr: String?

            for (idx, item) in targets.enumerated() {
                let base = Double(idx) / Double(targets.count)
                let step = 1.0 / Double(targets.count)
                encryptStatus = "Cifrando \(idx + 1)/\(targets.count): \(item.filename)..."
                do {
                    let url = try await VaultCryptoService.encryptPhotoAsset(item: item, password: password) { pct in
                        Task { @MainActor in
                            encryptProgress = min(0.99, base + pct * step)
                        }
                    }
                    outURLs.append(url)
                    okIds.append(item.id)
                } catch {
                    if firstErr == nil { firstErr = error.localizedDescription }
                }
            }

            isEncrypting = false
            if outURLs.isEmpty {
                actionErrorMessage = firstErr ?? "No se pudieron cifrar los archivos."
            } else {
                pendingEncryptedIds = okIds
                activeSheet = toTelegram ? .shareVaultTelegram(outURLs) : .exportVaultDrive(outURLs)
            }
        }
    }

    private func finishVaultExport(didComplete: Bool) {
        activeSheet = nil
        if didComplete && !pendingEncryptedIds.isEmpty {
            showDeleteAfterEncryptAlert = true
        } else if !didComplete {
            pendingEncryptedIds.removeAll()
        }
    }
}

/// Private preview sheet for Hidden items (never shows "Enviar a papelera general" so hidden items never leak into normal Trash).
private struct HiddenPreviewSheet: View {
    let item: MediaItem
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ZStack {
                    Color.black
                    if item.isVideo {
                        if let player {
                            VideoPlayer(player: player)
                        } else {
                            ProgressView("Cargando video...")
                                .tint(.white)
                                .foregroundStyle(.white)
                        }
                    } else {
                        AssetThumbnailView(
                            asset: item.asset,
                            targetSize: CGSize(width: 1200, height: 1200),
                            contentMode: .fit
                        )
                        .id(item.id)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.filename)
                            .font(.headline)
                            .lineLimit(1)
                        Text("\(item.resolutionLabel) · Álbum Oculto")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(Formatters.bytes(item.sizeBytes))
                        .font(.headline.monospacedDigit())
                }
                .padding()
                .background(Color(.systemBackground))
            }
            .navigationTitle(item.isVideo ? "Video oculto" : "Foto oculta")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Cerrar") { dismiss() }
                }
            }
            .task {
                if item.isVideo {
                    if let playerItem = await VideoLoader.loadPlayerItem(for: item.asset) {
                        let av = AVPlayer(playerItem: playerItem)
                        player = av
                        av.play()
                    }
                }
            }
            .onDisappear {
                player?.pause()
                player = nil
            }
        }
    }
}
