import AVKit
import LocalAuthentication
import Photos
import SwiftUI
import UIKit

enum HiddenViewMode: String, CaseIterable, Identifiable {
    case grid = "Cuadrícula"
    case swipe = "Modo Swipe"

    var id: String { rawValue }
}

enum HiddenSortOrder: String, CaseIterable, Identifiable {
    case largest = "Más pesados"
    case smallest = "Más ligeros"
    case recent = "Recientes"

    var id: String { rawValue }
}

enum HiddenMediaTypeFilter: String, CaseIterable, Identifiable {
    case all = "Todos"
    case videos = "Videos"
    case photos = "Fotos"

    var id: String { rawValue }
}

private enum HiddenActiveSheet: Identifiable {
    case preview(MediaItem)

    var id: String {
        switch self {
        case .preview(let item):
            return "prev_\(item.id)"
        }
    }
}

struct HiddenMediaView: View {
    @EnvironmentObject private var analyzer: PhotoAnalyzer
    @ObservedObject private var vaultAuth = VaultAuthManager.shared
    @Environment(\.scenePhase) private var scenePhase

    @State private var isUnlocked: Bool = false
    @State private var isAuthenticating: Bool = false
    @State private var authError: String?
    @State private var didAttemptUnlock: Bool = false

    @State private var viewMode: HiddenViewMode = .grid
    @State private var sortOrder: HiddenSortOrder = .largest
    @State private var typeFilter: HiddenMediaTypeFilter = .all
    @State private var selectedIds: Set<String> = []
    @State private var isDeleting: Bool = false
    @State private var lastDeletedCount: Int = 0
    @State private var showDeleteSuccess: Bool = false
    @State private var activeSheet: HiddenActiveSheet?

    // Dedicated Swipe deck state (strictly isolated inside Hidden!)
    @State private var swipeQueueIds: [String] = []
    @State private var swipeIndex: Int = 0
    @State private var swipeHistory: [(id: String, markedTrash: Bool)] = []
    @State private var swipeDragOffset: CGSize = .zero
    @State private var isSwipeTransitioning: Bool = false

    // Direct encrypt-to-Vault right from Hidden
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
        let filtered: [MediaItem]
        switch typeFilter {
        case .all:
            filtered = analyzer.hiddenItems
        case .videos:
            filtered = analyzer.hiddenItems.filter { $0.isVideo }
        case .photos:
            filtered = analyzer.hiddenItems.filter { !$0.isVideo }
        }

        switch sortOrder {
        case .largest:
            return filtered.sorted { $0.sizeBytes > $1.sizeBytes }
        case .smallest:
            return filtered.sorted { $0.sizeBytes < $1.sizeBytes }
        case .recent:
            return filtered.sorted { ($0.creationDate ?? .distantPast) > ($1.creationDate ?? .distantPast) }
        }
    }

    private var hiddenById: [String: MediaItem] {
        Dictionary(uniqueKeysWithValues: analyzer.hiddenItems.map { ($0.id, $0) })
    }

    private var currentSwipeItem: MediaItem? {
        var idx = swipeIndex
        let map = hiddenById
        while idx < swipeQueueIds.count {
            if let item = map[swipeQueueIds[idx]] {
                return item
            }
            idx += 1
        }
        return nil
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
                    HStack(spacing: 12) {
                        Button {
                            Task {
                                await analyzer.loadHiddenItems(forceRefresh: true)
                                rebuildSwipeQueue()
                            }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .disabled(analyzer.isLoadingHidden)

                        Button {
                            lockAndClear()
                        } label: {
                            Label("Bloquear", systemImage: "lock.fill")
                        }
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
        // IMPORTANT: Lock ONLY on `.background`, NOT `.inactive` (Face ID / sheets trigger `.inactive`!)
        .onChange(of: scenePhase) { phase in
            if phase == .background {
                lockAndClear()
            }
        }
        .onChange(of: sortOrder) { _ in rebuildSwipeQueue() }
        .onChange(of: typeFilter) { _ in rebuildSwipeQueue() }
        .onChange(of: viewMode) { newMode in
            if newMode == .swipe { rebuildSwipeQueue() }
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .preview(let item):
                HiddenPreviewSheet(item: item)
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
                        rebuildSwipeQueue()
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
                Text("Tus fotos y videos ocultos se depuran completamente aparte (con Cuadrícula o Modo Swipe y orden por tamaño). Nunca se mezclan con tus fotos normales.")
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
            .disabled(isAuthenticating)

            Spacer()
        }
        .padding(28)
        .background(Color(.systemGroupedBackground))
    }

    // MARK: - Unlocked Hidden Gallery + Swipe

    private var unlockedContentView: some View {
        VStack(spacing: 0) {
            if analyzer.isLoadingHidden {
                Spacer()
                VStack(spacing: 14) {
                    ProgressView(value: analyzer.hiddenLoadProgress)
                        .tint(.purple)
                        .padding(.horizontal, 44)
                    Text(analyzer.hiddenLoadStatus.isEmpty ? "Cargando álbum Oculto..." : analyzer.hiddenLoadStatus)
                        .font(.subheadline.bold())
                    Text("\(Int(analyzer.hiddenLoadProgress * 100))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
            } else if analyzer.hiddenItems.isEmpty {
                Spacer()
                VStack(spacing: 14) {
                    Image(systemName: "eye.slash")
                        .font(.system(size: 46))
                        .foregroundStyle(.purple)
                    Text("iOS no mostró archivos ocultos")
                        .font(.headline)
                    Text("Por privacidad de iOS 16+, si tienes encendido \"Usar Face ID\" en Configuración del iPhone → Apps → Fotos, Apple bloquea el álbum Oculto a todas las apps externas.\n\nApágalo temporalmente, toca \"Volver a buscar\" para depurar aquí, y vuelve a encenderlo al terminar.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)

                    HStack(spacing: 10) {
                        Button {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        } label: {
                            Label("Abrir Configuración", systemImage: "gear")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.purple)

                        Button {
                            Task {
                                await analyzer.loadHiddenItems()
                                rebuildSwipeQueue()
                            }
                        } label: {
                            Label("Volver a buscar", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(28)
                Spacer()
            } else {
                // Top controls: Cuadrícula vs Modo Swipe + Sort & Type filters
                VStack(spacing: 8) {
                    Picker("Vista", selection: $viewMode) {
                        ForEach(HiddenViewMode.allCases) { m in
                            Text(m.rawValue).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)

                    HStack(spacing: 8) {
                        Picker("Tipo", selection: $typeFilter) {
                            ForEach(HiddenMediaTypeFilter.allCases) { t in
                                Text(t.rawValue).tag(t)
                            }
                        }
                        .pickerStyle(.segmented)

                        Menu {
                            ForEach(HiddenSortOrder.allCases) { ord in
                                Button {
                                    sortOrder = ord
                                } label: {
                                    if sortOrder == ord {
                                        Label(ord.rawValue, systemImage: "checkmark")
                                    } else {
                                        Text(ord.rawValue)
                                    }
                                }
                            }
                        } label: {
                            Label(sortOrder.rawValue, systemImage: "arrow.up.arrow.down")
                                .font(.caption.bold())
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color(.secondarySystemGroupedBackground))
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
                .background(Color(.systemGroupedBackground))

                if viewMode == .grid {
                    hiddenGridView
                } else {
                    hiddenSwipeView
                }

                // Dedicated Sticky Action Bar (Delete directly OR Encrypt to Vault)
                if isEncrypting || !selectedIds.isEmpty {
                    stickyActionBar
                }
            }
        }
        .background(Color(.systemGroupedBackground))
    }

    private var hiddenGridView: some View {
        ScrollView {
            VStack(spacing: 12) {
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

                Text("Orden: \(sortOrder.rawValue) · Toca para marcar · Mantén presionado para ver")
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
    }

    // MARK: - Dedicated Hidden Swipe View

    private var hiddenSwipeView: some View {
        VStack(spacing: 12) {
            HStack {
                Text("Pendientes: \(max(0, swipeQueueIds.count - swipeIndex)) de \(swipeQueueIds.count) (\(sortOrder.rawValue))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    undoHiddenSwipe()
                } label: {
                    Label("Deshacer", systemImage: "arrow.uturn.backward")
                        .font(.caption.bold())
                }
                .disabled(swipeHistory.isEmpty || isSwipeTransitioning)
            }
            .padding(.horizontal)

            if let item = currentSwipeItem {
                Spacer(minLength: 0)

                hiddenSwipeCard(for: item)
                    .id(item.id)
                    .offset(x: swipeDragOffset.width, y: swipeDragOffset.height * 0.25)
                    .rotationEffect(.degrees(Double(swipeDragOffset.width) / 22.0))
                    .gesture(
                        DragGesture()
                            .onChanged { val in
                                guard !isSwipeTransitioning else { return }
                                swipeDragOffset = val.translation
                            }
                            .onEnded { val in
                                guard !isSwipeTransitioning else { return }
                                if val.translation.width > 100 {
                                    performHiddenSwipe(markTrash: false)
                                } else if val.translation.width < -100 {
                                    performHiddenSwipe(markTrash: true)
                                } else {
                                    withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                                        swipeDragOffset = .zero
                                    }
                                }
                            }
                    )
                    .padding(.horizontal)

                Spacer(minLength: 0)

                HStack(spacing: 16) {
                    Button {
                        performHiddenSwipe(markTrash: true)
                    } label: {
                        Label("Marcar borrar", systemImage: "trash.fill")
                            .font(.subheadline.bold())
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .disabled(isSwipeTransitioning)

                    Button {
                        performHiddenSwipe(markTrash: false)
                    } label: {
                        Label("Conservar", systemImage: "checkmark")
                            .font(.subheadline.bold())
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .disabled(isSwipeTransitioning)
                }
                .padding(.horizontal)
                .padding(.bottom, 8)
            } else {
                Spacer()
                VStack(spacing: 10) {
                    Image(systemName: "hand.thumbsup.fill")
                        .font(.system(size: 44))
                        .foregroundStyle(.purple)
                    Text("¡Cola de Ocultos completada!")
                        .font(.headline)
                    Text("Usa la barra de abajo para eliminar o cifrar a tu Bóveda los elementos marcados.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("Reiniciar cola") {
                        rebuildSwipeQueue()
                    }
                    .buttonStyle(.bordered)
                }
                .padding(28)
                Spacer()
            }
        }
        .padding(.top, 4)
    }

    @ViewBuilder
    private func hiddenSwipeCard(for item: MediaItem) -> some View {
        let keepAlpha = min(1.0, max(0.0, Double(swipeDragOffset.width) / 100.0))
        let trashAlpha = min(1.0, max(0.0, Double(-swipeDragOffset.width) / 100.0))

        VStack(spacing: 0) {
            ZStack {
                Color.black
                AssetThumbnailView(
                    asset: item.asset,
                    targetSize: CGSize(width: 900, height: 900),
                    contentMode: .fit
                )
                .id(item.id)
                .onTapGesture {
                    guard !isSwipeTransitioning else { return }
                    activeSheet = .preview(item)
                }

                if item.isVideo {
                    Button {
                        guard !isSwipeTransitioning else { return }
                        activeSheet = .preview(item)
                    } label: {
                        Image(systemName: "play.circle.fill")
                            .font(.system(size: 54))
                            .foregroundStyle(.white.opacity(0.92))
                            .shadow(radius: 6)
                    }
                }

                VStack {
                    HStack {
                        Text("CONSERVAR")
                            .font(.title3.weight(.black))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .foregroundStyle(.green)
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.green, lineWidth: 3))
                            .rotationEffect(.degrees(-12))
                            .opacity(keepAlpha)

                        Spacer()

                        Text("ELIMINAR")
                            .font(.title3.weight(.black))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .foregroundStyle(.red)
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.red, lineWidth: 3))
                            .rotationEffect(.degrees(12))
                            .opacity(trashAlpha)
                    }
                    .padding(16)
                    Spacer()
                }
            }
            .frame(maxHeight: 380)
            .clipped()

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.filename)
                        .font(.subheadline.bold())
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text(item.isVideo ? "Video oculto · \(Formatters.duration(item.duration))" : "Foto oculta · \(item.resolutionLabel)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        if item.isCloudOnly {
                            Image(systemName: "icloud")
                                .font(.caption2)
                                .foregroundStyle(.cyan)
                        }
                    }
                }
                Spacer()
                Text(Formatters.bytes(item.sizeBytes))
                    .font(.subheadline.bold().monospacedDigit())
                    .foregroundStyle(.purple)
            }
            .padding(12)
            .background(Color(.secondarySystemGroupedBackground))
        }
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
    }

    private var stickyActionBar: some View {
        VStack(spacing: 8) {
            if isEncrypting {
                ProgressView(value: encryptProgress)
                    .tint(.indigo)
                Text(encryptStatus)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            } else {
                HStack {
                    Text("\(selectedIds.count) oculto(s) marcados")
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
                                rebuildSwipeQueue()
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
                            beginEncryptFromHidden(toTelegram: true)
                        } label: {
                            Label("Cifrar AES-256 → Drive / Telegram", systemImage: "paperplane.fill")
                        }
                        Button {
                            beginEncryptFromHidden(toTelegram: false)
                        } label: {
                            Label("Cifrar AES-256 → Carpeta Archivos", systemImage: "folder.badge.plus")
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

    // MARK: - Swipe Helpers

    private func rebuildSwipeQueue() {
        swipeQueueIds = visibleItems.filter { !selectedIds.contains($0.id) }.map(\.id)
        swipeIndex = 0
        swipeHistory.removeAll()
        swipeDragOffset = .zero
        isSwipeTransitioning = false
    }

    private func performHiddenSwipe(markTrash: Bool) {
        guard !isSwipeTransitioning else { return }
        let map = hiddenById
        while swipeIndex < swipeQueueIds.count && map[swipeQueueIds[swipeIndex]] == nil {
            swipeIndex += 1
        }
        guard swipeIndex < swipeQueueIds.count,
              let item = map[swipeQueueIds[swipeIndex]] else { return }

        isSwipeTransitioning = true
        let decidedIdx = swipeIndex
        UIImpactFeedbackGenerator(style: markTrash ? .medium : .light).impactOccurred()

        withAnimation(.easeOut(duration: 0.18)) {
            swipeDragOffset = CGSize(width: markTrash ? -420 : 420, height: 0)
        }

        if markTrash {
            selectedIds.insert(item.id)
        }
        swipeHistory.append((id: item.id, markedTrash: markTrash))

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            swipeIndex = decidedIdx + 1
            swipeDragOffset = .zero
            isSwipeTransitioning = false
        }
    }

    private func undoHiddenSwipe() {
        guard !isSwipeTransitioning, let last = swipeHistory.popLast() else { return }
        if last.markedTrash {
            selectedIds.remove(last.id)
        }
        if let idx = swipeQueueIds.firstIndex(of: last.id) {
            swipeIndex = idx
        } else {
            swipeIndex = max(0, swipeIndex - 1)
        }
        swipeDragOffset = .zero
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
    }

    // MARK: - Auth & Actions

    private func authenticateDeviceOwner() async {
        guard !isAuthenticating else { return }
        isAuthenticating = true
        defer { isAuthenticating = false }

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
                    rebuildSwipeQueue()
                }
            } catch {
                authError = "Autenticación cancelada. Toca el botón para intentar de nuevo."
            }
        } else {
            isUnlocked = true
            await analyzer.loadHiddenItems()
            rebuildSwipeQueue()
        }
    }

    private func lockAndClear() {
        isUnlocked = false
        selectedIds.removeAll()
        swipeQueueIds.removeAll()
        swipeHistory.removeAll()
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
                if toTelegram {
                    NativeSystemPresenter.shared.presentShareSheet(urls: outURLs) { ok in
                        finishVaultExport(didComplete: ok)
                    }
                } else {
                    NativeSystemPresenter.shared.presentDocumentExportPicker(urls: outURLs) { ok in
                        finishVaultExport(didComplete: ok)
                    }
                }
            }
        }
    }

    private func finishVaultExport(didComplete: Bool) {
        if didComplete && !pendingEncryptedIds.isEmpty {
            showDeleteAfterEncryptAlert = true
        } else if !didComplete {
            pendingEncryptedIds.removeAll()
        }
    }
}

/// Private preview sheet for Hidden items (isolated from normal Trash).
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
