import SwiftUI

struct OverviewView: View {
    @EnvironmentObject private var analyzer: PhotoAnalyzer
    @Binding var selectedTab: AppTab
    @Binding var analyzeSection: AnalyzeSection

    private var videoFraction: Double {
        guard analyzer.totalBytes > 0 else { return 0 }
        return Double(analyzer.totalVideoBytes) / Double(analyzer.totalBytes)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    // Storage Hero Card
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Espacio analizado")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(Formatters.bytes(analyzer.totalBytes))
                                    .font(.title.bold().monospacedDigit())
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 2) {
                                Text("Ahorro sugerido")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(Formatters.bytes(analyzer.estimatedReclaimableBytes))
                                    .font(.title2.bold().monospacedDigit())
                                    .foregroundStyle(.teal)
                            }
                        }

                        // Photos vs Videos stacked bar
                        GeometryReader { geo in
                            HStack(spacing: 2) {
                                Rectangle()
                                    .fill(Color.blue)
                                    .frame(width: max(0, geo.size.width * videoFraction))
                                Rectangle()
                                    .fill(Color.teal)
                            }
                            .clipShape(Capsule())
                        }
                        .frame(height: 10)

                        HStack(spacing: 16) {
                            Label(
                                "Videos: \(Formatters.bytes(analyzer.totalVideoBytes)) (\(analyzer.totalVideosCount))",
                                systemImage: "circle.fill"
                            )
                            .foregroundStyle(.blue)
                            .font(.caption)

                            Label(
                                "Fotos: \(Formatters.bytes(analyzer.totalImageBytes)) (\(analyzer.totalImagesCount))",
                                systemImage: "circle.fill"
                            )
                            .foregroundStyle(.teal)
                            .font(.caption)
                        }

                        let devStorage = DeviceStorageService.currentMetrics()
                        if devStorage.totalBytes > 0 {
                            Label(
                                "Espacio libre en iPhone: \(Formatters.bytes(devStorage.availableBytes)) de \(Formatters.bytes(devStorage.totalBytes))",
                                systemImage: "iphone.gen3"
                            )
                            .font(.caption.bold().monospacedDigit())
                            .foregroundStyle(devStorage.usedFraction > 0.90 ? .red : .primary)
                        }

                        if analyzer.cachedCountLoaded > 0 {
                            Label(
                                "Caché activo: \(analyzer.cachedCountLoaded) archivos cargados al instante",
                                systemImage: "bolt.fill"
                            )
                            .font(.caption2)
                            .foregroundStyle(.teal)
                        }

                        if analyzer.cloudOnlyCount > 0 {
                            HStack(spacing: 12) {
                                Label(
                                    "En iPhone: \(Formatters.bytes(analyzer.localOnlyTotalBytes)) (\(analyzer.localOnlyCount))",
                                    systemImage: "iphone"
                                )
                                .font(.caption2.bold().monospacedDigit())
                                .foregroundStyle(.primary)

                                Spacer()

                                Label(
                                    "En iCloud: \(Formatters.bytes(analyzer.cloudOnlyTotalBytes)) (\(analyzer.cloudOnlyCount))",
                                    systemImage: "icloud.fill"
                                )
                                .font(.caption2.bold().monospacedDigit())
                                .foregroundStyle(.cyan)
                            }
                        }

                        if analyzer.lastFreedBytes > 0 {
                            Label(
                                "Liberado en esta sesión: \(Formatters.bytes(analyzer.lastFreedBytes))",
                                systemImage: "checkmark.seal.fill"
                            )
                            .font(.caption.bold())
                            .foregroundStyle(.green)
                        }
                    }
                    .padding()
                    .background(Color(.secondarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 16))

                    // Quick Action Cards
                    VStack(spacing: 10) {
                        NavigationLink {
                            VaultView()
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "lock.shield.fill")
                                    .font(.title3)
                                    .foregroundStyle(.white)
                                    .frame(width: 40, height: 40)
                                    .background(Color.indigo)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))

                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Bóveda cifrada (Drive y Telegram)")
                                        .font(.subheadline.bold())
                                        .foregroundStyle(.primary)
                                    Text("Cifra fotos, videos y documentos AES-256 (.lfvault) · Solo legibles aquí")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.leading)
                                }

                                Spacer()

                                Text("AES-256")
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .background(Color.indigo.opacity(0.15))
                                    .foregroundStyle(.indigo)
                                    .clipShape(Capsule())

                                Image(systemName: "chevron.right")
                                    .font(.caption.bold())
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(12)
                            .background(Color(.secondarySystemGroupedBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                        }
                        .buttonStyle(.plain)

                        NavigationLink {
                            HiddenMediaView()
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "eye.slash.fill")
                                    .font(.title3)
                                    .foregroundStyle(.white)
                                    .frame(width: 40, height: 40)
                                    .background(Color.purple)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))

                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Álbum Oculto (Face ID)")
                                        .font(.subheadline.bold())
                                        .foregroundStyle(.primary)
                                    Text("Depura fotos y videos ocultos aparte · Nunca se mezclan con normales")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.leading)
                                }

                                Spacer()

                                Image(systemName: "lock.fill")
                                    .font(.caption)
                                    .foregroundStyle(.purple)

                                Image(systemName: "chevron.right")
                                    .font(.caption.bold())
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(12)
                            .background(Color(.secondarySystemGroupedBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                        }
                        .buttonStyle(.plain)

                        NavigationLink {
                            BackupToDriveView()
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "externaldrive.badge.icloud")
                                    .font(.title3)
                                    .foregroundStyle(.white)
                                    .frame(width: 40, height: 40)
                                    .background(Color.blue)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))

                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Respaldar videos a Google Drive")
                                        .font(.subheadline.bold())
                                        .foregroundStyle(.primary)
                                    Text(
                                        analyzer.backedUpVideosCount > 0
                                            ? "\(analyzer.backedUpVideosCount) ya en Drive (\(Formatters.bytes(analyzer.backedUpVideoBytes))) · Libera espacio seguro"
                                            : "Guarda videos 4K en tu Google Drive de 4 TB y bórralos sin miedo"
                                    )
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.leading)
                                }

                                Spacer()

                                Text("\(analyzer.totalVideosCount) vid.")
                                    .font(.caption.bold().monospacedDigit())
                                    .foregroundStyle(.blue)

                                Image(systemName: "chevron.right")
                                    .font(.caption.bold())
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(12)
                            .background(Color(.secondarySystemGroupedBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                        }
                        .buttonStyle(.plain)

                        NavigationLink {
                            ICloudMediaView()
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "icloud.fill")
                                    .font(.title3)
                                    .foregroundStyle(.white)
                                    .frame(width: 40, height: 40)
                                    .background(Color.cyan)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))

                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Solo en iCloud (Peso y Wi-Fi)")
                                        .font(.subheadline.bold())
                                        .foregroundStyle(.primary)
                                    Text(
                                        analyzer.cloudOnlyCount > 0
                                            ? "\(analyzer.cloudOnlyPhotosCount) fotos · \(analyzer.cloudOnlyVideosCount) videos · \(analyzer.cloudUnanalyzedPhotosCount) sin analizar"
                                            : "Ver peso exacto en iCloud y analizar miniaturas por Wi-Fi"
                                    )
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.leading)
                                }

                                Spacer()

                                Text(Formatters.bytes(analyzer.cloudOnlyTotalBytes))
                                    .font(.caption.bold().monospacedDigit())
                                    .foregroundStyle(.cyan)

                                Image(systemName: "chevron.right")
                                    .font(.caption.bold())
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(12)
                            .background(Color(.secondarySystemGroupedBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                        }
                        .buttonStyle(.plain)

                        NavigationLink {
                            StorageCleanerView()
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "externaldrive.badge.minus")
                                    .font(.title3)
                                    .foregroundStyle(.white)
                                    .frame(width: 40, height: 40)
                                    .background(Color.indigo)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))

                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Caché de apps, Redes y Descargas")
                                        .font(.subheadline.bold())
                                        .foregroundStyle(.primary)
                                    Text("Temporales, Descargas, TikTok, Instagram, Facebook y almacenamiento")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.leading)
                                }

                                Spacer()

                                Text("\(analyzer.socialAlbums.count) áb.")
                                    .font(.caption.bold().monospacedDigit())
                                    .foregroundStyle(.secondary)

                                Image(systemName: "chevron.right")
                                    .font(.caption.bold())
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(12)
                            .background(Color(.secondarySystemGroupedBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                        }
                        .buttonStyle(.plain)

                        NavigationLink {
                            WhatsAppMediaView()
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "message.fill")
                                    .font(.title3)
                                    .foregroundStyle(.white)
                                    .frame(width: 40, height: 40)
                                    .background(Color.green)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))

                                VStack(alignment: .leading, spacing: 2) {
                                    Text("WhatsApp (Fotos y Videos)")
                                        .font(.subheadline.bold())
                                        .foregroundStyle(.primary)
                                    Text("\(analyzer.whatsappPhotosCount) fotos · \(analyzer.whatsappVideosCount) videos guardados en Fototeca")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.leading)
                                }

                                Spacer()

                                Text(Formatters.bytes(analyzer.whatsappTotalBytes))
                                    .font(.caption.bold().monospacedDigit())
                                    .foregroundStyle(.secondary)

                                Image(systemName: "chevron.right")
                                    .font(.caption.bold())
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(12)
                            .background(Color(.secondarySystemGroupedBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                        }
                        .buttonStyle(.plain)

                        let peopleCount = analyzer.itemsByCategory[.people]?.count ?? 0
                        let receiptCount = analyzer.itemsByCategory[.receipts]?.count ?? 0
                        let productCount = analyzer.itemsByCategory[.products]?.count ?? 0
                        categoryRow(
                            title: "Por tipo (Caras, Tickets, Productos…)",
                            subtitle: "\(peopleCount) caras (\(analyzer.personClusters.count) grupos) · \(receiptCount) tickets · \(productCount) productos",
                            trailing: "Ver tipos",
                            icon: "rectangle.3.group.fill",
                            color: .purple
                        ) {
                            analyzeSection = .categories
                            selectedTab = .analyze
                        }

                        categoryRow(
                            title: "Duplicados exactos",
                            subtitle: "\(analyzer.duplicateGroups.count) grupo(s) · \(analyzer.duplicateExtraCount) copia(s) extra",
                            trailing: Formatters.bytes(analyzer.duplicateWastedBytes),
                            icon: "doc.on.doc.fill",
                            color: .red
                        ) {
                            analyzeSection = .duplicates
                            selectedTab = .analyze
                        }

                        categoryRow(
                            title: "Fotos similares y ráfagas",
                            subtitle: "\(analyzer.similarGroups.count) ráfaga(s) · Mejor toma sugerida con Apple Vision",
                            trailing: Formatters.bytes(analyzer.similarReclaimableBytes),
                            icon: "square.stack.3d.up.fill",
                            color: .teal
                        ) {
                            analyzeSection = .similar
                            selectedTab = .analyze
                        }

                        categoryRow(
                            title: "Videos más pesados",
                            subtitle: "\(analyzer.totalVideosCount) videos ordenados por tamaño",
                            trailing: Formatters.bytes(analyzer.totalVideoBytes),
                            icon: "film.fill",
                            color: .blue
                        ) {
                            selectedTab = .videos
                        }

                        categoryRow(
                            title: "Borrosas, oscuras y capturas",
                            subtitle: "\(analyzer.blurryItems.count) borrosas · \(analyzer.darkItems.count) oscuras · \(analyzer.screenshotItems.count) capturas",
                            trailing: "\(analyzer.qualityIssueUniqueIds.count)",
                            icon: "camera.filters",
                            color: .orange
                        ) {
                            analyzeSection = .quality
                            selectedTab = .analyze
                        }

                        categoryRow(
                            title: "Modo Swipe rápido",
                            subtitle: "Desliza a la izquierda para eliminar o derecha para conservar",
                            trailing: "Iniciar",
                            icon: "hand.draw.fill",
                            color: .green
                        ) {
                            selectedTab = .swipe
                        }
                    }

                    // Live Sensitivity Settings
                    VStack(alignment: .leading, spacing: 14) {
                        Text("Sensibilidad del análisis")
                            .font(.headline)

                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Similitud de ráfagas (Vision)")
                                    .font(.caption)
                                Spacer()
                                Text(String(format: "%.2f", analyzer.settings.similarityThreshold))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Slider(
                                value: $analyzer.settings.similarityThreshold,
                                in: 0.25...0.70,
                                step: 0.03
                            ) {
                                Text("Similitud")
                            } onEditingChanged: { editing in
                                if !editing { analyzer.recomputeGroups() }
                            }
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Umbral de borrosidad")
                                    .font(.caption)
                                Spacer()
                                Text("< \(Int(analyzer.settings.blurThreshold))")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Slider(
                                value: $analyzer.settings.blurThreshold,
                                in: 20...140,
                                step: 5
                            ) {
                                Text("Borrosidad")
                            } onEditingChanged: { editing in
                                if !editing { analyzer.recomputeGroups() }
                            }
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Umbral de oscuridad")
                                    .font(.caption)
                                Spacer()
                                Text("< \(Int(analyzer.settings.darkThreshold))")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Slider(
                                value: $analyzer.settings.darkThreshold,
                                in: 15...80,
                                step: 3
                            ) {
                                Text("Oscuridad")
                            } onEditingChanged: { editing in
                                if !editing { analyzer.recomputeGroups() }
                            }
                        }

                        Divider()

                        Toggle(isOn: $analyzer.allowICloudThumbnailWiFi) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Analizar miniaturas de iCloud en Wi-Fi")
                                    .font(.caption.bold())
                                Text("Solo descarga miniaturas ~20 KB (nunca videos ni originales)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .tint(.cyan)
                    }
                    .padding()
                    .background(Color(.secondarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                }
                .padding()
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("LimpiaFotos")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Button {
                            Task { await analyzer.startScan(forceFullRescan: false) }
                        } label: {
                            Label("Analizar solo fotos nuevas", systemImage: "arrow.clockwise")
                        }
                        Button(role: .destructive) {
                            Task { await analyzer.startScan(forceFullRescan: true) }
                        } label: {
                            Label("Borrar caché y re-analizar todo", systemImage: "trash.slash")
                        }
                    } label: {
                        Image(systemName: "arrow.clockwise.circle")
                    }
                    .disabled(analyzer.isScanning)
                }
            }
        }
    }

    @ViewBuilder
    private func categoryRow(
        title: String,
        subtitle: String,
        trailing: String,
        icon: String,
        color: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.title3)
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(color)
                    .clipShape(RoundedRectangle(cornerRadius: 10))

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.bold())
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                }

                Spacer()

                Text(trailing)
                    .font(.caption.bold().monospacedDigit())
                    .foregroundStyle(.secondary)

                Image(systemName: "chevron.right")
                    .font(.caption.bold())
                    .foregroundStyle(.tertiary)
            }
            .padding(12)
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
    }
}
