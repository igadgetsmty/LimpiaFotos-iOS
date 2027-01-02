import AVKit
import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum VaultHomeTab: String, CaseIterable, Identifiable {
    case gallery = "Galería"
    case drive = "Drive"
    case telegram = "Telegram"

    var id: String { rawValue }
}

private enum VaultImporterMode: Equatable {
    case addDocumentsToFolder(UUID)
    case importVaultToFolder(UUID)
    case openExternalVault
    case linkDriveFolder
}

private enum VaultActiveSheet: Identifiable {
    case viewer(DecryptedVaultFile)
    case pickPhotosForFolder(UUID)
    case shareVaultFiles([URL], entryIds: [UUID])
    case exportVaultFiles([URL], entryIds: [UUID])
    case moveEntries([UUID], fromFolder: UUID)

    var id: String {
        switch self {
        case .viewer(let f): return "view_\(f.id.uuidString)"
        case .pickPhotosForFolder(let fid): return "pick_\(fid.uuidString)"
        case .shareVaultFiles(let urls, _): return "share_\(urls.map(\.lastPathComponent).joined(separator: ","))"
        case .exportVaultFiles(let urls, _): return "exp_\(urls.map(\.lastPathComponent).joined(separator: ","))"
        case .moveEntries(let ids, _): return "move_\(ids.count)"
        }
    }
}

struct VaultView: View {
    @EnvironmentObject private var analyzer: PhotoAnalyzer
    @ObservedObject private var auth = VaultAuthManager.shared
    @ObservedObject private var store = VaultLibraryStore.shared

    var incomingVaultURL: URL? = nil

    // Auth / Setup fields
    @State private var passwordInput: String = ""
    @State private var confirmPasswordInput: String = ""
    @State private var enableBiometrics: Bool = true
    @State private var authError: String?
    @State private var didAutoPromptBiometrics: Bool = false

    // Main Navigation & Gallery State
    @State private var activeTab: VaultHomeTab = .gallery
    @State private var openedFolderId: UUID?
    @State private var isSelectionMode: Bool = false
    @State private var selectedEntryIds: Set<UUID> = []

    // Folder creation / rename alerts
    @State private var showNewFolderAlert: Bool = false
    @State private var newFolderName: String = ""
    @State private var renamingFolder: VaultFolder?
    @State private var renameFolderText: String = ""
    @State private var showNewDriveSubfolderAlert: Bool = false
    @State private var newDriveSubfolderName: String = ""

    // Telegram group link editor
    @State private var showEditTelegramAlert: Bool = false
    @State private var tgTitleInput: String = ""
    @State private var tgURLInput: String = ""

    // Single unified File Importer
    @State private var showFileImporter: Bool = false
    @State private var importerMode: VaultImporterMode = .openExternalVault

    // Progress & Errors
    @State private var isProcessing: Bool = false
    @State private var processProgress: Double = 0
    @State private var processStatus: String = ""
    @State private var vaultErrorMessage: String?

    // Alternate password for external .lfvault
    @State private var useCustomDecryptPassword: Bool = false
    @State private var customDecryptPassword: String = ""
    @State private var pendingIncomingURL: URL?

    // Single Sheet Presenter
    @State private var activeSheet: VaultActiveSheet?

    private let folderColumns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
    ]

    private let galleryColumns = [
        GridItem(.flexible(), spacing: 6),
        GridItem(.flexible(), spacing: 6),
        GridItem(.flexible(), spacing: 6),
    ]

    private var openedFolder: VaultFolder? {
        guard let id = openedFolderId else { return nil }
        return store.folders.first(where: { $0.id == id })
    }

    var body: some View {
        Group {
            if !auth.isUnlocked {
                lockScreenView
            } else {
                unlockedVaultView
            }
        }
        .navigationTitle(openedFolder?.name ?? "Bóveda cifrada")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if auth.isUnlocked {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        openedFolderId = nil
                        isSelectionMode = false
                        selectedEntryIds.removeAll()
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
            if let url = incomingVaultURL {
                pendingIncomingURL = url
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
            } else if auth.isUnlocked {
                if store.folders.isEmpty, let pwd = auth.unlockedPassword {
                    store.unlockSession(password: pwd)
                }
                if let url = pendingIncomingURL {
                    pendingIncomingURL = nil
                    decryptAndOpen(url: url)
                }
            }
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .viewer(let decrypted):
                VaultDecryptedViewerSheet(file: decrypted) {
                    activeSheet = nil
                    VaultCryptoService.cleanupDecryptedViewing()
                }
            case .pickPhotosForFolder(let folderId):
                VaultPhotoPickerSheet(folderId: folderId) {
                    activeSheet = nil
                }
                .environmentObject(analyzer)
            case .shareVaultFiles(let urls, let entryIds):
                ShareActivitySheet(urls: urls) { completed in
                    activeSheet = nil
                    if completed && !entryIds.isEmpty {
                        store.markEntriesBackedUp(entryIds)
                    }
                }
            case .exportVaultFiles(let urls, let entryIds):
                DocumentExportPicker(urls: urls) { didExport in
                    activeSheet = nil
                    if didExport && !entryIds.isEmpty {
                        store.markEntriesBackedUp(entryIds)
                    }
                }
            case .moveEntries(let entryIds, let currentFolder):
                moveEntriesSheet(entryIds: entryIds, currentFolderId: currentFolder)
            }
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: importerMode == .linkDriveFolder ? [.folder] : [.item],
            allowsMultipleSelection: importerMode != .linkDriveFolder && importerMode != .openExternalVault
        ) { result in
            handleFileImportResult(result)
        }
        .alert("Nueva carpeta privada", isPresented: $showNewFolderAlert) {
            TextField("Nombre (ej. Videos, Documentos)", text: $newFolderName)
            Button("Cancelar", role: .cancel) { newFolderName = "" }
            Button("Crear") {
                store.createFolder(name: newFolderName)
                newFolderName = ""
            }
        }
        .alert(
            "Renombrar carpeta",
            isPresented: Binding(
                get: { renamingFolder != nil },
                set: { if !$0 { renamingFolder = nil } }
            )
        ) {
            TextField("Nuevo nombre", text: $renameFolderText)
            Button("Cancelar", role: .cancel) { renamingFolder = nil }
            Button("Guardar") {
                if let f = renamingFolder {
                    store.renameFolder(id: f.id, newName: renameFolderText)
                }
                renamingFolder = nil
            }
        }
        .alert("Nueva subcarpeta en Drive", isPresented: $showNewDriveSubfolderAlert) {
            TextField("Nombre de carpeta", text: $newDriveSubfolderName)
            Button("Cancelar", role: .cancel) { newDriveSubfolderName = "" }
            Button("Crear") {
                _ = store.createSubfolderInLinkedDrive(named: newDriveSubfolderName)
                newDriveSubfolderName = ""
            }
        }
        .alert("Ligar grupo o canal de Telegram", isPresented: $showEditTelegramAlert) {
            TextField("Nombre (ej. Mi Bóveda Telegram)", text: $tgTitleInput)
            TextField("Enlace (ej. https://t.me/+...)", text: $tgURLInput)
            Button("Cancelar", role: .cancel) {}
            Button("Guardar") {
                store.saveLinkedTelegramGroup(title: tgTitleInput, urlString: tgURLInput)
            }
        } message: {
            Text("Copia el enlace de tu grupo o canal privado en Telegram y pégalo aquí para abrirlo en 1 toque.")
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
                    Text("Galería privada con carpetas cifradas AES-256-GCM, vinculación a tu carpeta de Google Drive y acceso rápido a tu grupo de Telegram.")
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
                            "Guarda tu contraseña en un lugar seguro: el cifrado es AES-256 real y nadie puede recuperarla si la olvidas.",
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

    // MARK: - Unlocked Vault Home

    private var unlockedVaultView: some View {
        VStack(spacing: 0) {
            if let folder = openedFolder {
                folderGalleryView(for: folder)
            } else {
                Picker("Sección Bóveda", selection: $activeTab) {
                    ForEach(VaultHomeTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 10)
                .background(Color(.systemGroupedBackground))

                if isProcessing {
                    HStack(spacing: 10) {
                        ProgressView(value: processProgress)
                            .tint(.indigo)
                        Text(processStatus)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal)
                    .padding(.bottom, 8)
                }

                switch activeTab {
                case .gallery:
                    foldersHomeView
                case .drive:
                    linkedDriveView
                case .telegram:
                    linkedTelegramView
                }
            }
        }
        .background(Color(.systemGroupedBackground))
    }

    // MARK: - Tab 1: Visual Folders Home

    private var foldersHomeView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // Summary + New Folder + Open External .lfvault
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Tu galería cifrada (AES-256)")
                                .font(.headline)
                            Text("\(store.folders.count) carpeta(s) · \(store.entries.count) archivo(s) · \(Formatters.bytes(store.totalVaultBytes))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            newFolderName = ""
                            showNewFolderAlert = true
                        } label: {
                            Label("Carpeta", systemImage: "folder.badge.plus")
                                .font(.caption.bold())
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.indigo)
                        .controlSize(.small)
                    }

                    HStack(spacing: 8) {
                        Button {
                            importerMode = .openExternalVault
                            showFileImporter = true
                        } label: {
                            Label("Abrir .lfvault externo", systemImage: "doc.text.magnifyingglass")
                                .font(.caption.bold())
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        if let firstFolder = store.folders.first {
                            Button {
                                activeSheet = .pickPhotosForFolder(firstFolder.id)
                            } label: {
                                Label("Agregar fotos/videos", systemImage: "plus.circle.fill")
                                    .font(.caption.bold())
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
                .padding()
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16))

                // 2-Column Visual Folder Cards
                LazyVGrid(columns: folderColumns, spacing: 12) {
                    ForEach(store.folders) { folder in
                        let folderEntries = store.entries(in: folder.id)
                        let folderBytes = store.totalBytes(in: folder.id)
                        let coverEntry = folderEntries.first(where: { $0.thumbFilename != nil })

                        VStack(alignment: .leading, spacing: 8) {
                            ZStack(alignment: .topTrailing) {
                                Button {
                                    isSelectionMode = false
                                    selectedEntryIds.removeAll()
                                    openedFolderId = folder.id
                                } label: {
                                    ZStack {
                                        Color(.tertiarySystemFill)
                                        if let cover = coverEntry, let uiImg = store.thumbnail(for: cover) {
                                            Image(uiImage: uiImg)
                                                .resizable()
                                                .aspectRatio(contentMode: .fill)
                                        } else {
                                            Image(systemName: folderEntries.isEmpty ? "folder.fill" : "doc.text.fill")
                                                .font(.system(size: 36))
                                                .foregroundStyle(.indigo.opacity(0.8))
                                        }
                                    }
                                    .frame(height: 118)
                                    .frame(maxWidth: .infinity)
                                    .clipped()
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                                }
                                .buttonStyle(.plain)

                                Menu {
                                    Button {
                                        renameFolderText = folder.name
                                        renamingFolder = folder
                                    } label: {
                                        Label("Renombrar", systemImage: "pencil")
                                    }
                                    if store.folders.count > 1 {
                                        Button(role: .destructive) {
                                            store.deleteFolder(id: folder.id)
                                        } label: {
                                            Label("Eliminar carpeta", systemImage: "trash")
                                        }
                                    }
                                } label: {
                                    Image(systemName: "ellipsis.circle.fill")
                                        .font(.title3)
                                        .foregroundStyle(.white)
                                        .shadow(radius: 3)
                                        .padding(6)
                                }
                            }

                            Button {
                                isSelectionMode = false
                                selectedEntryIds.removeAll()
                                openedFolderId = folder.id
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(folder.name)
                                        .font(.subheadline.bold())
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text("\(folderEntries.count) archivo(s) · \(Formatters.bytes(folderBytes))")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(10)
                        .background(Color(.secondarySystemGroupedBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                    }
                }
            }
            .padding()
        }
    }

    // MARK: - Inside a Folder: 3-Column Visual Gallery

    @ViewBuilder
    private func folderGalleryView(for folder: VaultFolder) -> some View {
        let items = store.entries(in: folder.id)

        VStack(spacing: 0) {
            // Sub-header bar
            HStack(spacing: 10) {
                Button {
                    isSelectionMode = false
                    selectedEntryIds.removeAll()
                    openedFolderId = nil
                } label: {
                    Label("Carpetas", systemImage: "chevron.left")
                        .font(.subheadline.bold())
                }

                Spacer()

                if !items.isEmpty {
                    Button(isSelectionMode ? "Listo" : "Seleccionar") {
                        isSelectionMode.toggle()
                        if !isSelectionMode { selectedEntryIds.removeAll() }
                    }
                    .font(.caption.bold())
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Menu {
                    Button {
                        activeSheet = .pickPhotosForFolder(folder.id)
                    } label: {
                        Label("Fotos y Videos de Fototeca", systemImage: "photo.on.rectangle")
                    }
                    Button {
                        importerMode = .addDocumentsToFolder(folder.id)
                        showFileImporter = true
                    } label: {
                        Label("Documentos (PDF, Word, Excel…)", systemImage: "doc.badge.plus")
                    }
                    Button {
                        importerMode = .importVaultToFolder(folder.id)
                        showFileImporter = true
                    } label: {
                        Label("Importar .lfvault (Drive / Telegram)", systemImage: "square.and.arrow.down")
                    }
                } label: {
                    Label("Agregar", systemImage: "plus")
                        .font(.caption.bold())
                }
                .buttonStyle(.borderedProminent)
                .tint(.indigo)
                .controlSize(.small)
            }
            .padding(.horizontal)
            .padding(.vertical, 10)
            .background(Color(.secondarySystemGroupedBackground))

            if isProcessing {
                VStack(spacing: 4) {
                    ProgressView(value: processProgress)
                        .tint(.indigo)
                    Text(processStatus)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
            }

            if items.isEmpty {
                Spacer()
                VStack(spacing: 12) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.system(size: 46))
                        .foregroundStyle(.indigo)
                    Text("Carpeta \"\(folder.name)\" vacía")
                        .font(.headline)
                    Text("Toca \"+ Agregar\" arriba para cifrar fotos, videos o documentos aquí y verlos como galería privada.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button {
                        activeSheet = .pickPhotosForFolder(folder.id)
                    } label: {
                        Label("Agregar fotos y videos", systemImage: "plus.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.indigo)
                }
                .padding(32)
                Spacer()
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("\(items.count) archivo(s) · \(Formatters.bytes(store.totalBytes(in: folder.id))) · \(isSelectionMode ? "Toca para seleccionar" : "Toca para abrir")")
                            .font(.caption2)
                            .foregroundStyle(.secondary)

                        LazyVGrid(columns: galleryColumns, spacing: 6) {
                            ForEach(items) { entry in
                                let isSelected = selectedEntryIds.contains(entry.id)
                                vaultGalleryCell(entry: entry, isSelected: isSelected)
                                    .onTapGesture {
                                        if isSelectionMode {
                                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                            if isSelected {
                                                selectedEntryIds.remove(entry.id)
                                            } else {
                                                selectedEntryIds.insert(entry.id)
                                            }
                                        } else {
                                            decryptAndOpen(url: store.fileURL(for: entry))
                                        }
                                    }
                                    .onLongPressGesture(minimumDuration: 0.35) {
                                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                        isSelectionMode = true
                                        selectedEntryIds.insert(entry.id)
                                    }
                            }
                        }
                    }
                    .padding(10)
                }
            }

            // Selection Action Bar
            if isSelectionMode && !selectedEntryIds.isEmpty {
                VStack(spacing: 8) {
                    HStack {
                        Text("\(selectedEntryIds.count) seleccionados")
                            .font(.caption.bold())
                        Spacer()
                        let selBytes = items.filter { selectedEntryIds.contains($0.id) }.reduce(Int64(0)) { $0 + $1.originalSize }
                        Text(Formatters.bytes(selBytes))
                            .font(.caption.bold().monospacedDigit())
                            .foregroundStyle(.indigo)
                    }

                    HStack(spacing: 8) {
                        Button {
                            let sel = items.filter { selectedEntryIds.contains($0.id) }
                            let urls = sel.map { store.fileURL(for: $0) }
                            activeSheet = .shareVaultFiles(urls, entryIds: sel.map(\.id))
                        } label: {
                            Label("Drive / TG", systemImage: "square.and.arrow.up")
                                .font(.caption.bold())
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.indigo)

                        if store.folders.count > 1 {
                            Button {
                                activeSheet = .moveEntries(Array(selectedEntryIds), fromFolder: folder.id)
                            } label: {
                                Label("Mover", systemImage: "folder")
                                    .font(.caption.bold())
                            }
                            .buttonStyle(.bordered)
                        }

                        Button(role: .destructive) {
                            store.deleteEntries(Array(selectedEntryIds))
                            selectedEntryIds.removeAll()
                            isSelectionMode = false
                        } label: {
                            Image(systemName: "trash.fill")
                                .font(.caption.bold())
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                    }
                }
                .padding()
                .background(Color(.systemBackground))
                .overlay(Divider(), alignment: .top)
            }
        }
    }

    @ViewBuilder
    private func vaultGalleryCell(entry: VaultEntry, isSelected: Bool) -> some View {
        let thumb = store.thumbnail(for: entry)
        let ext = URL(fileURLWithPath: entry.originalFilename).pathExtension.uppercased()

        Color(.secondarySystemFill)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let thumb {
                    Image(uiImage: thumb)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    VStack(spacing: 4) {
                        Image(systemName: entry.mediaKind == "video" ? "film.fill" : (entry.mediaKind == "photo" ? "photo.fill" : "doc.text.fill"))
                            .font(.title2)
                            .foregroundStyle(.indigo)
                        Text(ext.isEmpty ? "DOC" : ext)
                            .font(.caption2.bold())
                            .foregroundStyle(.primary)
                        Text(entry.originalFilename)
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 4)
                    }
                }
            }
            .clipped()
            .overlay {
                if isSelected {
                    Color.indigo.opacity(0.32)
                }
            }
            .overlay(alignment: .topLeading) {
                if isSelectionMode {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.subheadline)
                        .foregroundStyle(isSelected ? .indigo : .white)
                        .background(Circle().fill(isSelected ? Color.white : Color.black.opacity(0.4)))
                        .padding(5)
                } else if entry.backedUpToCloud {
                    Image(systemName: "checkmark.icloud.fill")
                        .font(.caption2)
                        .padding(4)
                        .background(.black.opacity(0.62))
                        .foregroundStyle(.green)
                        .clipShape(Circle())
                        .padding(4)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if entry.mediaKind == "video" {
                    Image(systemName: "play.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.white)
                        .shadow(radius: 2)
                        .padding(4)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(isSelected ? Color.indigo : Color.clear, lineWidth: 2.5)
            )
    }

    // MARK: - Tab 2: Linked Google Drive Folder (Zero API via Files bookmark!)

    private var linkedDriveView: some View {
        ScrollView {
            VStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(store.linkedDriveFolderName ?? "Sin carpeta de Google Drive vinculada")
                                .font(.headline)
                            Text("Consulta tus carpetas y archivos cifrados .lfvault directo desde tu Google Drive de 5 TB sin configurar API.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "externaldrive.badge.icloud")
                            .font(.title2)
                            .foregroundStyle(.blue)
                    }

                    HStack(spacing: 8) {
                        Button {
                            importerMode = .linkDriveFolder
                            showFileImporter = true
                        } label: {
                            Label(
                                store.linkedDriveFolderName == nil ? "Vincular carpeta de Drive" : "Cambiar carpeta",
                                systemImage: "folder.badge.gearshape"
                            )
                            .font(.caption.bold())
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.blue)
                        .controlSize(.small)

                        if store.linkedDriveFolderName != nil {
                            Button {
                                store.refreshLinkedDriveFolder(at: store.linkedDriveCurrentURL)
                            } label: {
                                Image(systemName: "arrow.clockwise")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button {
                                newDriveSubfolderName = ""
                                showNewDriveSubfolderAlert = true
                            } label: {
                                Image(systemName: "folder.badge.plus")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button(role: .destructive) {
                                store.unlinkDriveFolder()
                            } label: {
                                Image(systemName: "xmark")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }

                    if let err = store.driveFolderError {
                        Text(err)
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }

                    Toggle("Usar otra contraseña al abrir .lfvault", isOn: $useCustomDecryptPassword)
                        .font(.caption)
                        .tint(.indigo)

                    if useCustomDecryptPassword {
                        SecureField("Contraseña del .lfvault", text: $customDecryptPassword)
                            .textFieldStyle(.roundedBorder)
                    }
                }
                .padding()
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16))

                if store.isLoadingDriveFolder {
                    ProgressView("Leyendo carpeta vinculada...")
                        .padding(24)
                } else if let current = store.linkedDriveCurrentURL, let root = store.linkedDriveRootURL {
                    if current != root {
                        Button {
                            store.refreshLinkedDriveFolder(at: current.deletingLastPathComponent())
                        } label: {
                            HStack {
                                Image(systemName: "chevron.left")
                                Text("Volver a \(current.deletingLastPathComponent().lastPathComponent)")
                                    .font(.subheadline.bold())
                                Spacer()
                            }
                            .padding(10)
                            .background(Color(.secondarySystemGroupedBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                    }

                    if store.linkedDriveItems.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "folder")
                                .font(.system(size: 38))
                                .foregroundStyle(.secondary)
                            Text("Esta carpeta está vacía")
                                .font(.subheadline.bold())
                            Text("Sube archivos cifrados (.lfvault) desde la pestaña Galería → Seleccionar → Drive / TG.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .padding(28)
                    } else {
                        LazyVGrid(columns: folderColumns, spacing: 10) {
                            ForEach(store.linkedDriveItems) { item in
                                Button {
                                    if item.isFolder {
                                        store.refreshLinkedDriveFolder(at: item.url)
                                    } else if item.isVaultFile {
                                        decryptAndOpen(url: item.url)
                                    } else {
                                        let meta = VaultFileMetadata(
                                            originalFilename: item.name,
                                            mediaKind: "document",
                                            originalSize: item.sizeBytes,
                                            createdAt: item.modifiedAt ?? Date()
                                        )
                                        activeSheet = .viewer(DecryptedVaultFile(fileURL: item.url, metadata: meta))
                                    }
                                } label: {
                                    VStack(alignment: .leading, spacing: 8) {
                                        HStack {
                                            Image(systemName: item.isFolder ? "folder.fill" : (item.isVaultFile ? "lock.doc.fill" : "doc.fill"))
                                                .font(.title2)
                                                .foregroundStyle(item.isFolder ? .blue : (item.isVaultFile ? .indigo : .secondary))
                                            Spacer()
                                            if item.isVaultFile {
                                                Text("AES-256")
                                                    .font(.system(size: 9, weight: .bold))
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 2)
                                                    .background(Color.indigo.opacity(0.15))
                                                    .foregroundStyle(.indigo)
                                                    .clipShape(Capsule())
                                            }
                                        }
                                        Text(item.name)
                                            .font(.caption.bold())
                                            .foregroundStyle(.primary)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                        Text(item.isFolder ? "Carpeta" : Formatters.bytes(item.sizeBytes))
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(12)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color(.secondarySystemGroupedBackground))
                                    .clipShape(RoundedRectangle(cornerRadius: 14))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                } else {
                    VStack(spacing: 8) {
                        Text("Tip: Si no aparece Google Drive al vincular, en la app Archivos → Explorar → ⋯ → Editar activa Google Drive.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding()
                }
            }
            .padding()
        }
    }

    // MARK: - Tab 3: Linked Telegram Private Group / Channel

    private var linkedTelegramView: some View {
        ScrollView {
            VStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(store.linkedTelegramTitle.isEmpty ? "Grupo o canal de Telegram" : store.linkedTelegramTitle)
                                .font(.headline)
                            Text(store.linkedTelegramURL.isEmpty
                                 ? "Liga el enlace de tu grupo o canal privado de Telegram para abrirlo en 1 toque."
                                 : store.linkedTelegramURL)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Image(systemName: "paperplane.circle.fill")
                            .font(.title)
                            .foregroundStyle(.cyan)
                    }

                    HStack(spacing: 8) {
                        if !store.linkedTelegramURL.isEmpty, let url = URL(string: store.linkedTelegramURL) {
                            Button {
                                UIApplication.shared.open(url)
                            } label: {
                                Label("Abrir mi grupo", systemImage: "arrow.up.right.square")
                                    .font(.caption.bold())
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.cyan)
                            .controlSize(.small)
                        } else {
                            Button {
                                if let url = URL(string: "tg://") {
                                    UIApplication.shared.open(url)
                                }
                            } label: {
                                Label("Abrir Telegram", systemImage: "paperplane.fill")
                                    .font(.caption.bold())
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.cyan)
                            .controlSize(.small)
                        }

                        Button {
                            tgTitleInput = store.linkedTelegramTitle
                            tgURLInput = store.linkedTelegramURL
                            showEditTelegramAlert = true
                        } label: {
                            Label(store.linkedTelegramURL.isEmpty ? "Ligar enlace" : "Editar", systemImage: "link")
                                .font(.caption.bold())
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        if !store.linkedTelegramURL.isEmpty {
                            Button(role: .destructive) {
                                store.clearLinkedTelegramGroup()
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
                .padding()
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16))

                VStack(alignment: .leading, spacing: 8) {
                    Label("Cómo usar tu grupo de Telegram como nube cifrada", systemImage: "lock.shield")
                        .font(.subheadline.bold())
                        .foregroundStyle(.indigo)
                    Text("1. En la pestaña Galería, selecciona fotos, videos o documentos cifrados → toca \"Drive / TG\" → elige tu grupo privado en Telegram (soporta archivos de hasta 2 GB gratis / 4 GB Premium).\n2. Cuando quieras ver un archivo guardado en tu grupo de Telegram, tócalo en Telegram → Compartir (↑) → elige \"LimpiaFotos\": se abrirá aquí automáticamente con Face ID.\n3. (Nota técnica de iOS: Telegram no permite a apps externas listar los mensajes de un grupo directamente sin Bot API — y la Bot API limita archivos a 20 MB —, por eso compartir directo entre Telegram y LimpiaFotos te permite manejar videos completos sin ese límite).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16))

                Button {
                    importerMode = .openExternalVault
                    showFileImporter = true
                } label: {
                    Label("Abrir un archivo .lfvault guardado en Archivos", systemImage: "folder.fill")
                        .font(.subheadline.bold())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.bordered)
            }
            .padding()
        }
    }

    // MARK: - Move Entries Sheet

    @ViewBuilder
    private func moveEntriesSheet(entryIds: [UUID], currentFolderId: UUID) -> some View {
        let targets = store.folders.filter { $0.id != currentFolderId }
        NavigationStack {
            List {
                Section("Elegir carpeta destino (\(entryIds.count) archivo(s))") {
                    ForEach(targets) { folder in
                        Button {
                            store.moveEntries(entryIds, to: folder.id)
                            selectedEntryIds.removeAll()
                            isSelectionMode = false
                            activeSheet = nil
                        } label: {
                            HStack {
                                Image(systemName: "folder.fill")
                                    .foregroundStyle(.indigo)
                                Text(folder.name)
                                    .foregroundStyle(.primary)
                                Spacer()
                                Text("\(store.entries(in: folder.id).count)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Mover a carpeta")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Cancelar") { activeSheet = nil }
                }
            }
        }
    }

    // MARK: - Handlers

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

    private func handleFileImportResult(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let err):
            vaultErrorMessage = "No se pudo abrir: \(err.localizedDescription)"
        case .success(let urls):
            guard let first = urls.first else { return }
            switch importerMode {
            case .linkDriveFolder:
                store.linkDriveFolder(url: first)
            case .openExternalVault:
                decryptAndOpen(url: first)
            case .addDocumentsToFolder(let folderId):
                guard let pwd = auth.unlockedPassword else { return }
                isProcessing = true
                processProgress = 0.05
                processStatus = "Cifrando \(urls.count) documento(s)..."
                Task {
                    var firstErr: String?
                    for (idx, docURL) in urls.enumerated() {
                        let base = Double(idx) / Double(urls.count)
                        let step = 1.0 / Double(urls.count)
                        processStatus = "Cifrando \(idx + 1)/\(urls.count): \(docURL.lastPathComponent)..."
                        do {
                            _ = try await store.addLocalDocument(
                                sourceURL: docURL,
                                folderId: folderId,
                                password: pwd
                            ) { pct in
                                Task { @MainActor in
                                    processProgress = min(0.99, base + pct * step)
                                }
                            }
                        } catch {
                            if firstErr == nil { firstErr = error.localizedDescription }
                        }
                    }
                    isProcessing = false
                    if let firstErr { vaultErrorMessage = firstErr }
                }
            case .importVaultToFolder(let folderId):
                guard let pwd = auth.unlockedPassword else { return }
                isProcessing = true
                processProgress = 0.1
                processStatus = "Importando \(urls.count) archivo(s) .lfvault..."
                Task {
                    var firstErr: String?
                    for (idx, vURL) in urls.enumerated() {
                        processStatus = "Importando \(idx + 1)/\(urls.count)..."
                        do {
                            _ = try await store.importExistingVaultFile(
                                vaultURL: vURL,
                                folderId: folderId,
                                password: pwd
                            )
                        } catch {
                            if firstErr == nil { firstErr = error.localizedDescription }
                        }
                        processProgress = Double(idx + 1) / Double(urls.count)
                    }
                    isProcessing = false
                    if let firstErr { vaultErrorMessage = firstErr }
                }
            }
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

// MARK: - Built-in Photo/Video Picker to Add & Encrypt into a Vault Folder

private struct VaultPhotoPickerSheet: View {
    let folderId: UUID
    let onDismiss: () -> Void

    @EnvironmentObject private var analyzer: PhotoAnalyzer
    @ObservedObject private var auth = VaultAuthManager.shared
    @ObservedObject private var store = VaultLibraryStore.shared

    @State private var showVideosOnly: Bool = true
    @State private var selectedIds: Set<String> = []
    @State private var isEncrypting: Bool = false
    @State private var progress: Double = 0
    @State private var statusText: String = ""
    @State private var encryptedIds: [String] = []
    @State private var showTrashOffer: Bool = false
    @State private var errorMsg: String?

    private var candidates: [MediaItem] {
        showVideosOnly
            ? analyzer.heavyVideos
            : analyzer.allItems.filter { !$0.isVideo }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Tipo", selection: $showVideosOnly) {
                    Text("Videos (\(analyzer.heavyVideos.count))").tag(true)
                    Text("Fotos (\(analyzer.totalImagesCount))").tag(false)
                }
                .pickerStyle(.segmented)
                .padding()

                List {
                    ForEach(candidates.prefix(300)) { item in
                        let isSel = selectedIds.contains(item.id)
                        HStack(spacing: 12) {
                            Image(systemName: isSel ? "checkmark.circle.fill" : "circle")
                                .font(.title3)
                                .foregroundStyle(isSel ? .indigo : .secondary)

                            Color(.secondarySystemFill)
                                .frame(width: 56, height: 44)
                                .overlay {
                                    AssetThumbnailView(asset: item.asset, targetSize: CGSize(width: 130, height: 100))
                                        .id(item.id)
                                }
                                .clipped()
                                .clipShape(RoundedRectangle(cornerRadius: 6))

                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.filename)
                                    .font(.subheadline.bold())
                                    .lineLimit(1)
                                Text(item.isVideo ? Formatters.duration(item.duration) : item.resolutionLabel)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(Formatters.bytes(item.sizeBytes))
                                .font(.caption.bold().monospacedDigit())
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            guard !isEncrypting else { return }
                            if isSel { selectedIds.remove(item.id) } else { selectedIds.insert(item.id) }
                        }
                    }
                }

                if isEncrypting || !selectedIds.isEmpty {
                    VStack(spacing: 8) {
                        if isEncrypting {
                            ProgressView(value: progress).tint(.indigo)
                            Text(statusText)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        } else {
                            Button {
                                runAddToVault()
                            } label: {
                                Label("Cifrar y guardar \(selectedIds.count) en Bóveda", systemImage: "lock.shield.fill")
                                    .font(.headline)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 6)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.indigo)
                        }
                    }
                    .padding()
                    .background(Color(.systemBackground))
                    .overlay(Divider(), alignment: .top)
                }
            }
            .navigationTitle("Agregar a carpeta")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Cerrar") { onDismiss() }
                        .disabled(isEncrypting)
                }
            }
            .alert("¿Enviar originales a Papelera?", isPresented: $showTrashOffer) {
                Button("Enviar \(encryptedIds.count) a Papelera", role: .destructive) {
                    analyzer.stageForTrash(encryptedIds, reason: "Guardado en Bóveda cifrada")
                    onDismiss()
                }
                Button("Conservar en Fotos", role: .cancel) {
                    onDismiss()
                }
            } message: {
                Text("Se cifraron \(encryptedIds.count) archivo(s) dentro de tu Bóveda. ¿Quieres enviar las copias sin cifrar de Apple Fotos a la Papelera segura?")
            }
            .alert(
                "Error",
                isPresented: Binding(get: { errorMsg != nil }, set: { if !$0 { errorMsg = nil } })
            ) {
                Button("Aceptar", role: .cancel) { errorMsg = nil }
            } message: {
                Text(errorMsg ?? "")
            }
        }
    }

    private func runAddToVault() {
        guard let pwd = auth.unlockedPassword else { return }
        let targets = analyzer.allItems.filter { selectedIds.contains($0.id) }
        guard !targets.isEmpty else { return }

        isEncrypting = true
        progress = 0.02
        statusText = "Cifrando \(targets.count) archivo(s)..."

        Task {
            var okIds: [String] = []
            var firstErr: String?
            for (idx, item) in targets.enumerated() {
                let base = Double(idx) / Double(targets.count)
                let step = 1.0 / Double(targets.count)
                statusText = "Cifrando \(idx + 1)/\(targets.count): \(item.filename)..."
                do {
                    _ = try await store.addPhotoAsset(
                        item: item,
                        folderId: folderId,
                        password: pwd
                    ) { pct in
                        Task { @MainActor in
                            progress = min(0.99, base + pct * step)
                        }
                    }
                    okIds.append(item.id)
                } catch {
                    if firstErr == nil { firstErr = error.localizedDescription }
                }
            }
            isEncrypting = false
            if okIds.isEmpty {
                errorMsg = firstErr ?? "No se pudieron cifrar los archivos."
            } else {
                encryptedIds = okIds
                showTrashOffer = true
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
