import Photos
import SwiftUI

enum AppTab: Hashable {
    case overview
    case analyze
    case videos
    case swipe
    case trash
}

enum AnalyzeSection: String, CaseIterable, Identifiable {
    case duplicates = "Duplicados"
    case similar = "Similares"
    case categories = "Por tipo"
    case quality = "Calidad"

    var id: String { rawValue }
}

struct ContentView: View {
    @EnvironmentObject private var analyzer: PhotoAnalyzer
    @State private var selectedTab: AppTab = .overview
    @State private var analyzeSection: AnalyzeSection = .duplicates

    var body: some View {
        Group {
            switch analyzer.authorizationStatus {
            case .notDetermined:
                onboardingView
            case .denied, .restricted:
                deniedView
            case .authorized, .limited:
                if analyzer.isScanning && !analyzer.hasCompletedScan {
                    scanningView
                } else {
                    mainTabView
                }
            @unknown default:
                onboardingView
            }
        }
        .task {
            analyzer.refreshAuthorizationStatus()
            if (analyzer.authorizationStatus == .authorized || analyzer.authorizationStatus == .limited)
                && !analyzer.hasCompletedScan
                && !analyzer.isScanning {
                await analyzer.startScan(forceFullRescan: false)
            }
        }
        .alert(
            "Aviso",
            isPresented: Binding(
                get: { analyzer.errorMessage != nil },
                set: { if !$0 { analyzer.errorMessage = nil } }
            )
        ) {
            Button("Aceptar", role: .cancel) { analyzer.errorMessage = nil }
        } message: {
            Text(analyzer.errorMessage ?? "")
        }
        .sheet(isPresented: Binding(
            get: { analyzer.incomingVaultURL != nil },
            set: { if !$0 { analyzer.incomingVaultURL = nil } }
        )) {
            if let url = analyzer.incomingVaultURL {
                NavigationStack {
                    VaultView(incomingVaultURL: url)
                        .toolbar {
                            ToolbarItem(placement: .navigationBarLeading) {
                                Button("Cerrar") { analyzer.incomingVaultURL = nil }
                            }
                        }
                }
                .environmentObject(analyzer)
            }
        }
    }

    private var mainTabView: some View {
        TabView(selection: $selectedTab) {
            OverviewView(selectedTab: $selectedTab, analyzeSection: $analyzeSection)
                .tabItem {
                    Label("Resumen", systemImage: "chart.pie.fill")
                }
                .tag(AppTab.overview)

            NavigationStack {
                VStack(spacing: 0) {
                    Picker("Categoría", selection: $analyzeSection) {
                        ForEach(AnalyzeSection.allCases) { sec in
                            Text(sec.rawValue).tag(sec)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                    .background(Color(.systemGroupedBackground))

                    switch analyzeSection {
                    case .duplicates:
                        DuplicatesView()
                    case .similar:
                        SimilarView()
                    case .categories:
                        CategoriesView()
                    case .quality:
                        QualityView()
                    }
                }
                .navigationTitle(analyzeSection.rawValue)
                .navigationBarTitleDisplayMode(.inline)
            }
            .tabItem {
                Label("Analizar", systemImage: "sparkles.rectangle.stack.fill")
            }
            .tag(AppTab.analyze)

            VideosView()
                .tabItem {
                    Label("Videos", systemImage: "film.fill")
                }
                .tag(AppTab.videos)

            SwipeView()
                .tabItem {
                    Label("Swipe", systemImage: "hand.draw.fill")
                }
                .tag(AppTab.swipe)

            TrashQueueView()
                .tabItem {
                    Label("Papelera", systemImage: "trash.fill")
                }
                .badge(analyzer.trashQueue.count)
                .tag(AppTab.trash)
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if analyzer.showScanningBanner && analyzer.hasCompletedScan {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(analyzer.statusMessage)
                        .font(.caption.bold())
                        .lineLimit(1)
                    Spacer()
                    Text("\(Int(analyzer.progress * 100))%")
                        .font(.caption.monospacedDigit())
                    Button {
                        analyzer.stopScan()
                    } label: {
                        Image(systemName: "stop.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial)
                .clipShape(Capsule())
                .shadow(color: .black.opacity(0.08), radius: 3, y: 1)
                .padding(.horizontal)
                .padding(.vertical, 4)
            }
        }
    }

    private var onboardingView: some View {
        VStack(spacing: 24) {
            Spacer()

            Image(systemName: "photo.stack.fill")
                .font(.system(size: 64))
                .foregroundStyle(.teal)

            VStack(spacing: 8) {
                Text("LimpiaFotos")
                    .font(.largeTitle.bold())
                Text("Libera espacio en tu iPhone de forma 100% local y privada. Tus fotos nunca salen de tu teléfono.")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            VStack(alignment: .leading, spacing: 12) {
                featureRow("doc.on.doc.fill", "Duplicados exactos", "Encuentra copias idénticas de fotos y videos.")
                featureRow("square.stack.3d.up.fill", "Ráfagas y similares", "Apple Vision sugiere la foto más nítida.")
                featureRow("film.fill", "Videos más pesados", "Reproduce y limpia los videos 4K más grandes.")
                featureRow("hand.draw.fill", "Modo Swipe y papelera segura", "Revisa deslizando y confirma antes de borrar.")
            }
            .padding()
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 16))

            Spacer()

            Button {
                Task { await analyzer.requestPermissionAndScan() }
            } label: {
                Text("Permitir acceso a Fotos y analizar")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .tint(.teal)
        }
        .padding(24)
        .background(Color(.systemGroupedBackground))
    }

    private var deniedView: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 54))
                .foregroundStyle(.orange)
            Text("Acceso a Fotos desactivado")
                .font(.title2.bold())
            Text("Para analizar duplicados, ráfagas y videos pesados, activa el permiso de Fotos en Configuración de tu iPhone.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Abrir Configuración") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(.teal)
        }
        .padding(32)
    }

    private var scanningView: some View {
        VStack(spacing: 20) {
            Spacer()
            ProgressView(value: analyzer.progress)
                .progressViewStyle(.linear)
                .tint(.teal)
                .padding(.horizontal, 40)

            Text(analyzer.statusMessage)
                .font(.headline)
                .multilineTextAlignment(.center)

            Text("\(Int(analyzer.progress * 100))% · Todo se procesa localmente en tu iPhone")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(24)
    }

    private func featureRow(_ icon: String, _ title: String, _ desc: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(.teal)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.bold())
                Text(desc).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
