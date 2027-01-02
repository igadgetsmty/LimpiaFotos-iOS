import AVKit
import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum VaultTab: String, CaseIterable, Identifiable {
    case encrypt = "Cifrar y guardar"
    case decrypt = "Abrir cifrados"

    var id: String { rawValue }
}

enum VaultMediaSource: String, CaseIterable, Identifiable {
    case videos = "Videos"
    case photos = "Fotos"
    case documents = "Documentos"

    var id: String { rawValue }
}

private enum VaultActiveSheet: Identifiable {
    case exportToDrive([URL])
    case shareToTelegram([URL])
    case viewer(DecryptedVaultFile)

    var id: String {
        switch self {
        case .exportToDrive(let urls):
            return "drive_\(urls.map(\.lastPathComponent).joined(separator: ","))"
        case .shareToTelegram(let urls):
            return "tg_\(urls.map(\.lastPathComponent).joined(separator: ","))"
        case .viewer(let file):
            return "view_\(file.id.uuidString)"
        }
    }
}

struct VaultView: View {
    @EnvironmentObject private var analyzer: PhotoAnalyzer
    @ObservedObject private var auth = VaultAuthManager.shared

    var incomingVaultURL: URL? = nil

    // Auth / Setup fields
    @State private var passwordInput: String = ""
    @State private var confirmPasswordInput: String = ""
    @State private var enableBiometrics: Bool = true
    @State private var authError: String?
    @State private var didAutoPromptBiometrics: Bool = false

    // Main Vault state
    @State private var activeTab: VaultTab = .encrypt
    @State private var mediaSource: VaultMediaSource = .videos
    @State private var selectedAssetIds: Set<String> = []
    @State private var pickedDocumentURLs: [URL] = []

    // Single file importer (never stack two .fileImporter modifiers on the same SwiftUI view!)
    @State private var showFileImporter: Bool = false
    @State private var fileImportIsForDecrypt: Bool = false

    // Encryption / Decryption progress
    @State private var isProcessing: Bool = false
    @State private var processProgress: Double = 0
    @State private var processStatus: String = ""
    @State private var vaultErrorMessage: String?

    // Post-encryption Trash offer for Photos/Videos
    @State private var pendingEncryptedAssetIds: [String] = []
    @State private var showOfferTrashAlert: Bool = false

    // Alternate password for opening older .lfvault files
    @State private var useCustomDecryptPassword: Bool = false
    @State private var customDecryptPassword: String = ""
    @State private var pendingIncomingURL: URL?

    // Single sheet state (never stack multiple .sheet modifiers!)
    @State private var activeSheet: VaultActiveSheet?
    @State private var stagedEncryptedBytes: Int64 = 0

    private var candidateAssets: [MediaItem] {
        switch mediaSource {
        case .videos:
            return analyzer.heavyVideos
        case .photos:
            return analyzer.allItems.filter { !$0.isVideo }
        case .documents:
            return []
        }
    }

    private var selectedAssets: [MediaItem] {
        analyzer.allItems.filter { selectedAssetIds.contains($0.id) }
    }

    private var selectedTotalBytes: Int64 {
        if mediaSource == .documents {
            return pickedDocumentURLs.reduce(Int64(0)) { acc, url in
                let sz = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
                return acc + sz
            }
        }
        return selectedAssets.reduce(0) { $0 + $1.sizeBytes }
    }

    private var selectedCount: Int {
        mediaSource == .documents ? pickedDocumentURLs.count : selectedAssetIds.count
    }

    private var hasFileOverTelegram2GB: Bool {
        let twoGB: Int64 = 2_000_000_000
        if mediaSource == .documents {
            return pickedDocumentURLs.contains { url in
                let sz = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
                return sz > twoGB
            }
        }
        return selectedAssets.contains { $0.sizeBytes > twoGB }
    }

    var body: some View {
        Group {
            if !auth.isUnlocked {
                lockScreenView
            } else {
                unlockedVaultView
            }
        }
        .navigationTitle("Bóveda cifrada")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if auth.isUnlocked {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        auth.lock()
                        passwordInput = ""
                    } label: {
                        Label("Bloquear", systemImage: "lock.fill")
                    }
                }
            }
        }
        .onAppear {
            auth.refreshState()
            stagedEncryptedBytes = VaultCryptoService.currentEncryptedStagingBytes()
            if let url = incomingVaultURL {
                pendingIncomingURL = url
                activeTab = .decrypt
            }
            if !auth.isUnlocked && auth.hasMasterPassword && auth.biometricsEnabled && !didAutoPromptBiometrics {
                didAutoPromptBiometrics = true
                Task {
                    let ok = await auth.unlockWithBiometrics()
                    if ok, let url = pendingIncomingURL {
                        pendingIncomingURL = nil
                        decryptAndOpen(url: url)
                    }
                }
            } else if auth.isUnlocked, let url = pendingIncomingURL {
                pendingIncomingURL = nil
                decryptAndOpen(url: url)
            }
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .exportToDrive(let urls):
                DocumentExportPicker(urls: urls) { didExport in
                    finishVaultExport(didComplete: didExport)
                }
            case .shareToTelegram(let urls):
                ShareActivitySheet(urls: urls) { completed in
                    finishVaultExport(didComplete: completed)
                }
            case .viewer(let decrypted):
                VaultDecryptedViewerSheet(file: decrypted) {
                    activeSheet = nil
                    VaultCryptoService.cleanupDecryptedViewing()
                }
            }
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                if fileImportIsForDecrypt {
                    if let url = urls.first {
                        decryptAndOpen(url: url)
                    }
                } else {
                    var copied: [URL] = []
                    let inbox = FileManager.default.temporaryDirectory.appendingPathComponent("LimpiaFotosVaultDocIn", isDirectory: true)
                    try? FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
                    for url in urls {
                        let accessed = url.startAccessingSecurityScopedResource()
                        let dst = inbox.appendingPathComponent(url.lastPathComponent)
                        try? FileManager.default.removeItem(at: dst)
                        if (try? FileManager.default.copyItem(at: url, to: dst)) != nil {
                            copied.append(dst)
                        }
                        if accessed { url.stopAccessingSecurityScopedResource() }
                    }
                    if !copied.isEmpty {
                        pickedDocumentURLs.append(contentsOf: copied)
                    }
                }
            case .failure(let err):
                vaultErrorMessage = "No se pudo leer el archivo: \(err.localizedDescription)"
            }
        }
        .alert("¿Guardaste los archivos cifrados?", isPresented: $showOfferTrashAlert) {
            let ids = pendingEncryptedAssetIds
            let bytes = ids.reduce(Int64(0)) { $0 + (analyzer.itemsById[$1]?.sizeBytes ?? 0) }
            Button("Enviar originales a Papelera (\(Formatters.bytes(bytes)))", role: .destructive) {
                analyzer.markAsBackedUp(ids)
                analyzer.stageForTrash(ids, reason: "Cifrado en Bóveda (.lfvault)")
                selectedAssetIds.subtract(ids)
                pendingEncryptedAssetIds.removeAll()
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            }
            Button("Conservar originales en Fotos", role: .cancel) {
                analyzer.markAsBackedUp(ids)
                selectedAssetIds.subtract(ids)
                pendingEncryptedAssetIds.removeAll()
            }
        } message: {
            Text("Tus \(pendingEncryptedAssetIds.count) archivo(s) cifrados (.lfvault) ya se enviaron a Google Drive o Telegram. ¿Deseas enviar las copias sin cifrar de Apple Fotos a la Papelera segura?")
        }
        .alert(
            "Bóveda cifrada",
            isPresented: Binding(
                get: { vaultErrorMessage != nil },
                set: { if !$0 { vaultErrorMessage = nil } }
            )
        ) {
            Button("Aceptar", role: .cancel) { vaultErrorMessage = nil }
        } message: {
            Text(vaultErrorMessage ?? "")
        }
    }

    // MARK: - Lock / Setup Screen

    private var lockScreenView: some View {
        ScrollView {
            VStack(spacing: 18) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 56))
                    .foregroundStyle(.indigo)
                    .padding(.top, 20)

                VStack(spacing: 6) {
                    Text(auth.hasMasterPassword ? "Bóveda privada bloqueada" : "Configura tu Bóveda AES-256")
                        .font(.title2.bold())
                        .multilineTextAlignment(.center)
                    Text("Cifra fotos, videos y documentos con AES-256-GCM para guardarlos en Google Drive o Telegram. Nadie podrá abrirlos ni ver miniaturas fuera de LimpiaFotos.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                VStack(alignment: .leading, spacing: 12) {
                    if !auth.hasMasterPassword {
                        SecureField("Crea tu contraseña maestra (mín. 6 caracteres)", text: $passwordInput)
                            .textFieldStyle(.roundedBorder)

                        SecureField("Confirma tu contraseña maestra", text: $confirmPasswordInput)
                            .textFieldStyle(.roundedBorder)

                        if auth.canUseBiometrics {
                            Toggle("Desbloquear rápido con \(auth.biometricLabel)", isOn: $enableBiometrics)
                                .font(.subheadline)
                                .tint(.indigo)
                        }

                        Label(
                            "Guarda tu contraseña en un lugar seguro: el cifrado es real (AES-256) y no se puede recuperar si la olvidas.",
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.caption2)
                        .foregroundStyle(.orange)

                        Button {
                            setupMasterPassword()
                        } label: {
                            Text("Crear bóveda cifrada")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.indigo)
                    } else {
                        if auth.biometricsEnabled && auth.canUseBiometrics {
                            Button {
                                Task {
                                    let ok = await auth.unlockWithBiometrics()
                                    if ok, let url = pendingIncomingURL {
                                        pendingIncomingURL = nil
                                        decryptAndOpen(url: url)
                                    }
                                }
                            } label: {
                                Label("Desbloquear con \(auth.biometricLabel)", systemImage: "faceid")
                                    .font(.headline)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.indigo)
                        }

                        SecureField("Contraseña maestra", text: $passwordInput)
                            .textFieldStyle(.roundedBorder)

                        Button {
                            if auth.unlock(with: passwordInput) {
                                authError = nil
                                passwordInput = ""
                                if let url = pendingIncomingURL {
                                    pendingIncomingURL = nil
                                    decryptAndOpen(url: url)
                                }
                            } else {
                                authError = "Contraseña incorrecta."
                            }
                        } label: {
                            Text("Desbloquear con contraseña")
                                .font(.subheadline.bold())
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                        }
                        .buttonStyle(.bordered)
                    }

                    if let authError {
                        Text(authError)
                            .font(.caption.bold())
                            .foregroundStyle(.red)
                    }
                }
                .padding()
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16))
            }
            .padding()
        }
        .background(Color(.systemGroupedBackground))
    }

    // MARK: - Unlocked Vault UI

    private var unlockedVaultView: some View {
        VStack(spacing: 0) {
            Picker("Modo Bóveda", selection: $activeTab) {
                ForEach(VaultTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.vertical, 10)
            .background(Color(.systemGroupedBackground))

            if activeTab == .encrypt {
                encryptTabView
            } else {
                decryptTabView
            }
        }
        .background(Color(.systemGroupedBackground))
    }

    private var encryptTabView: some View {
        VStack(spacing: 0) {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Cifrado AES-256-GCM en streaming", systemImage: "checkmark.shield.fill")
                            .font(.subheadline.bold())
                            .foregroundStyle(.indigo)
                        Text("Cada archivo se cifra en formato .lfvault (sin miniatura y con nombre anónimo). Guárdalo en tu Google Drive de 4 TB o envíalo a tu chat \"Mensajes guardados\" de Telegram.")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        Picker("Tipo de archivo", selection: $mediaSource) {
                            ForEach(VaultMediaSource.allCases) { src in
                                Text(src.rawValue).tag(src)
                            }
                        }
                        .pickerStyle(.segmented)

                        if stagedEncryptedBytes > 0 {
                            HStack {
                                Text("Temporales cifrados: \(Formatters.bytes(stagedEncryptedBytes))")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("Borrar temporales") {
                                    VaultCryptoService.cleanupEncryptedStaging()
                                    stagedEncryptedBytes = 0
                                }
                                .font(.caption2.bold())
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }

                if mediaSource == .documents {
                    Section("Documentos privados (PDF, Word, Excel, ZIP…)") {
                        Button {
                            fileImportIsForDecrypt = false
                            showFileImporter = true
                        } label: {
                            Label("Seleccionar documento(s) desde Archivos", systemImage: "doc.badge.plus")
                                .font(.subheadline.bold())
                        }

                        if pickedDocumentURLs.isEmpty {
                            Text("Elige cualquier documento de tu iPhone o iCloud Drive para cifrarlo y que solo pueda leerse dentro de LimpiaFotos.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(pickedDocumentURLs, id: \.self) { url in
                                let sz = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
                                HStack {
                                    Image(systemName: "doc.fill")
                                        .foregroundStyle(.indigo)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(url.lastPathComponent)
                                            .font(.subheadline.bold())
                                            .lineLimit(1)
                                        Text(Formatters.bytes(sz))
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button("Quitar") {
                                        pickedDocumentURLs.removeAll { $0 == url }
                                    }
                                    .font(.caption.bold())
                                    .buttonStyle(.borderless)
                                }
                            }
                        }
                    }
                } else {
                    Section("\(mediaSource.rawValue) (\(candidateAssets.count)) · Toca para seleccionar") {
                        ForEach(candidateAssets.prefix(300)) { item in
                            let isSelected = selectedAssetIds.contains(item.id)
                            HStack(spacing: 12) {
                                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundStyle(isSelected ? .indigo : .secondary)

                                Color(.secondarySystemFill)
                                    .frame(width: 60, height: 46)
                                    .overlay {
                                        AssetThumbnailView(asset: item.asset, targetSize: CGSize(width: 140, height: 110))
                                            .id(item.id)
                                    }
                                    .clipped()
                                    .clipShape(RoundedRectangle(cornerRadius: 7))

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.filename)
                                        .font(.subheadline.bold())
                                        .lineLimit(1)
                                    HStack(spacing: 6) {
                                        if item.isVideo {
                                            Text(Formatters.duration(item.duration))
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                        }
                                        if item.isCloudOnly {
                                            Image(systemName: "icloud")
                                                .font(.caption2)
                                                .foregroundStyle(.cyan)
                                        }
                                    }
                                }

                                Spacer()

                                Text(Formatters.bytes(item.sizeBytes))
                                    .font(.caption.bold().monospacedDigit())
                                    .foregroundStyle(isSelected ? .indigo : .primary)
                            }
                            .contentShape(Rectangle())
                            .listRowBackground(isSelected ? Color.indigo.opacity(0.08) : nil)
                            .onTapGesture {
                                guard !isProcessing else { return }
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                if isSelected {
                                    selectedAssetIds.remove(item.id)
                                } else {
                                    selectedAssetIds.insert(item.id)
                                }
                            }
                        }
                    }
                }
            }

            // Sticky Encrypt & Save Bar
            if isProcessing || selectedCount > 0 {
                VStack(spacing: 8) {
                    if isProcessing {
                        ProgressView(value: processProgress)
                            .tint(.indigo)
                        Text(processStatus)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        HStack {
                            Text("\(selectedCount) archivo(s) · \(Formatters.bytes(selectedTotalBytes))")
                                .font(.caption.bold().monospacedDigit())
                            Spacer()
                            Button("Limpiar") {
                                if mediaSource == .documents {
                                    pickedDocumentURLs.removeAll()
                                } else {
                                    selectedAssetIds.removeAll()
                                }
                            }
                            .font(.caption.bold())
                        }

                        if hasFileOverTelegram2GB {
                            Text("Nota Telegram: archivos > 2 GB requieren Telegram Premium (en Google Drive no hay límite).")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }

                        HStack(spacing: 10) {
                            Button {
                                runEncryptionAndSend(toTelegram: false)
                            } label: {
                                Label("Cifrar → Drive", systemImage: "folder.badge.plus")
                                    .font(.subheadline.bold())
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 6)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.indigo)

                            Button {
                                runEncryptionAndSend(toTelegram: true)
                            } label: {
                                Label("Cifrar → Telegram", systemImage: "paperplane.fill")
                                    .font(.subheadline.bold())
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 6)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.cyan)
                        }
                    }
                }
                .padding()
                .background(Color(.systemBackground))
                .overlay(Divider(), alignment: .top)
            }
        }
    }

    private var decryptTabView: some View {
        ScrollView {
            VStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 12) {
                    Label("Abrir archivos cifrados (.lfvault)", systemImage: "doc.text.magnifyingglass")
                        .font(.headline)

                    Text("Abre tus fotos, videos y documentos .lfvault guardados en Google Drive o en Telegram. Se descifran temporalmente solo dentro de LimpiaFotos y al cerrar se borran automáticamente del teléfono.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if isProcessing {
                        VStack(alignment: .leading, spacing: 6) {
                            ProgressView(value: processProgress)
                                .tint(.indigo)
                            Text(processStatus)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Button {
                            fileImportIsForDecrypt = true
                            showFileImporter = true
                        } label: {
                            Label("Elegir archivo .lfvault (Drive / Archivos)", systemImage: "folder.fill")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.indigo)
                    }

                    Toggle("Usar otra contraseña para este archivo", isOn: $useCustomDecryptPassword)
                        .font(.caption)
                        .tint(.indigo)

                    if useCustomDecryptPassword {
                        SecureField("Contraseña del archivo .lfvault", text: $customDecryptPassword)
                            .textFieldStyle(.roundedBorder)
                    }
                }
                .padding()
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16))

                VStack(alignment: .leading, spacing: 8) {
                    Label("Cómo abrir un .lfvault desde Telegram", systemImage: "paperplane.fill")
                        .font(.subheadline.bold())
                        .foregroundStyle(.cyan)
                    Text("1. Abre tu chat \"Mensajes guardados\" o canal privado en Telegram.\n2. Toca el archivo .lfvault → botón Compartir (↑) → elige \"LimpiaFotos\" (o guárdalo en Archivos y ábrelo aquí arriba).\n3. LimpiaFotos pedirá tu Face ID y abrirá tu foto, video o documento al instante.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16))
            }
            .padding()
        }
    }

    // MARK: - Actions

    private func setupMasterPassword() {
        guard passwordInput.count >= 6 else {
            authError = "La contraseña debe tener al menos 6 caracteres."
            return
        }
        guard passwordInput == confirmPasswordInput else {
            authError = "Las contraseñas no coinciden."
            return
        }
        if auth.configureMasterPassword(passwordInput, enableBiometrics: enableBiometrics && auth.canUseBiometrics) {
            authError = nil
            passwordInput = ""
            confirmPasswordInput = ""
        } else {
            authError = "No se pudo guardar la configuración en el Llavero."
        }
    }

    private func runEncryptionAndSend(toTelegram: Bool) {
        guard let password = auth.unlockedPassword, !isProcessing else { return }

        // Clean previous staged .lfvault files before starting a fresh batch
        VaultCryptoService.cleanupEncryptedStaging()
        stagedEncryptedBytes = 0

        let freeNow = DeviceStorageService.currentMetrics().availableBytes
        if freeNow > 0 && selectedTotalBytes > Int64(Double(freeNow) * 0.85) {
            vaultErrorMessage = "Los archivos seleccionados pesan \(Formatters.bytes(selectedTotalBytes)) y solo quedan \(Formatters.bytes(freeNow)) libres en el iPhone. Cifra en tandas más pequeñas."
            return
        }

        isProcessing = true
        processProgress = 0.02

        if mediaSource == .documents {
            let docs = pickedDocumentURLs
            guard !docs.isEmpty else { isProcessing = false; return }
            processStatus = "Cifrando \(docs.count) documento(s) con AES-256..."

            Task {
                var outURLs: [URL] = []
                var firstErr: String?
                for (idx, docURL) in docs.enumerated() {
                    let base = Double(idx) / Double(docs.count)
                    let step = 1.0 / Double(docs.count)
                    processStatus = "Cifrando \(idx + 1)/\(docs.count): \(docURL.lastPathComponent)..."
                    do {
                        let encURL = try await VaultCryptoService.encryptLocalFile(
                            sourceURL: docURL,
                            password: password,
                            mediaKind: "document"
                        ) { pct in
                            Task { @MainActor in
                                processProgress = min(0.99, base + pct * step)
                            }
                        }
                        outURLs.append(encURL)
                    } catch {
                        if firstErr == nil { firstErr = error.localizedDescription }
                    }
                }
                isProcessing = false
                stagedEncryptedBytes = VaultCryptoService.currentEncryptedStagingBytes()
                if outURLs.isEmpty {
                    vaultErrorMessage = firstErr ?? "No se pudieron cifrar los documentos."
                } else {
                    pickedDocumentURLs.removeAll()
                    pendingEncryptedAssetIds = []
                    activeSheet = toTelegram ? .shareToTelegram(outURLs) : .exportToDrive(outURLs)
                }
            }
        } else {
            let targets = selectedAssets
            guard !targets.isEmpty else { isProcessing = false; return }
            processStatus = "Cifrando \(targets.count) archivo(s) con AES-256..."

            Task {
                var outURLs: [URL] = []
                var okAssetIds: [String] = []
                var firstErr: String?

                for (idx, item) in targets.enumerated() {
                    let base = Double(idx) / Double(targets.count)
                    let step = 1.0 / Double(targets.count)
                    processStatus = "Cifrando \(idx + 1)/\(targets.count): \(item.filename)..."
                    do {
                        let encURL = try await VaultCryptoService.encryptPhotoAsset(
                            item: item,
                            password: password
                        ) { pct in
                            Task { @MainActor in
                                processProgress = min(0.99, base + pct * step)
                            }
                        }
                        outURLs.append(encURL)
                        okAssetIds.append(item.id)
                    } catch {
                        if firstErr == nil { firstErr = error.localizedDescription }
                    }
                }

                isProcessing = false
                stagedEncryptedBytes = VaultCryptoService.currentEncryptedStagingBytes()
                if outURLs.isEmpty {
                    vaultErrorMessage = firstErr ?? "No se pudieron cifrar los archivos."
                } else {
                    pendingEncryptedAssetIds = okAssetIds
                    activeSheet = toTelegram ? .shareToTelegram(outURLs) : .exportToDrive(outURLs)
                }
            }
        }
    }

    private func finishVaultExport(didComplete: Bool) {
        activeSheet = nil
        stagedEncryptedBytes = VaultCryptoService.currentEncryptedStagingBytes()
        if didComplete && !pendingEncryptedAssetIds.isEmpty {
            showOfferTrashAlert = true
        } else if !didComplete {
            pendingEncryptedAssetIds.removeAll()
        }
    }

    private func decryptAndOpen(url: URL) {
        let pwd: String
        if useCustomDecryptPassword && !customDecryptPassword.isEmpty {
            pwd = customDecryptPassword
        } else if let master = auth.unlockedPassword {
            pwd = master
        } else {
            return
        }

        isProcessing = true
        processProgress = 0.05
        processStatus = "Descifrando \(url.lastPathComponent)..."

        Task {
            do {
                let decrypted = try await VaultCryptoService.decryptFile(
                    vaultURL: url,
                    password: pwd
                ) { pct in
                    Task { @MainActor in
                        processProgress = max(0.05, pct)
                    }
                }
                isProcessing = false
                activeSheet = .viewer(decrypted)
            } catch {
                isProcessing = false
                vaultErrorMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - Private In-App Decrypted Viewer (Photo / Video / QuickLook Documents)

struct VaultDecryptedViewerSheet: View {
    let file: DecryptedVaultFile
    let onClose: () -> Void

    @State private var player: AVPlayer?
    @State private var showExportCopy: Bool = false

    private var isVideo: Bool {
        let ext = file.fileURL.pathExtension.lowercased()
        return file.metadata.mediaKind == "video" || ["mov", "mp4", "m4v", "avi", "mkv"].contains(ext)
    }

    private var isImage: Bool {
        let ext = file.fileURL.pathExtension.lowercased()
        return file.metadata.mediaKind == "photo" || ["jpg", "jpeg", "png", "heic", "heif", "webp", "gif"].contains(ext)
    }

    var body: some View {
        NavigationStack {
            Group {
                if isVideo {
                    ZStack {
                        Color.black.ignoresSafeArea()
                        if let player {
                            VideoPlayer(player: player)
                        } else {
                            ProgressView("Cargando video...")
                                .tint(.white)
                                .foregroundStyle(.white)
                        }
                    }
                } else if isImage, let uiImg = UIImage(contentsOfFile: file.fileURL.path) {
                    ZStack {
                        Color.black.ignoresSafeArea()
                        Image(uiImage: uiImg)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                    }
                } else {
                    QuickLookDocumentView(url: file.fileURL)
                        .ignoresSafeArea(edges: .bottom)
                }
            }
            .navigationTitle(file.metadata.originalFilename)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        showExportCopy = true
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Cerrar") {
                        player?.pause()
                        player = nil
                        onClose()
                    }
                    .bold()
                }
            }
            .onAppear {
                if isVideo {
                    let av = AVPlayer(url: file.fileURL)
                    player = av
                    av.play()
                }
            }
            .onDisappear {
                player?.pause()
                player = nil
                VaultCryptoService.cleanupDecryptedViewing()
            }
            .sheet(isPresented: $showExportCopy) {
                ShareActivitySheet(urls: [file.fileURL]) { _ in
                    showExportCopy = false
                }
            }
        }
    }
}

/// Native iOS QuickLook viewer for PDFs, Word, Excel, PowerPoint, TXT, CSV, etc. inside the app.
struct QuickLookDocumentView: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator {
        Coordinator(url: url)
    }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: QLPreviewController, context: Context) {}

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}
