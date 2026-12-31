import SwiftUI

struct SwipeView: View {
    @EnvironmentObject private var analyzer: PhotoAnalyzer

    @State private var filter: SwipeFilter = .suggested
    @State private var queueIds: [String] = []
    @State private var currentIndex: Int = 0
    @State private var history: [(id: String, action: SwipeDecision)] = []
    @State private var dragOffset: CGSize = .zero
    @State private var isTransitioning: Bool = false
    @State private var previewItem: MediaItem?

    enum SwipeDecision {
        case keep, trash, skip
    }

    private var currentItem: MediaItem? {
        var idx = currentIndex
        while idx < queueIds.count {
            if let item = analyzer.itemsById[queueIds[idx]] {
                return item
            }
            idx += 1
        }
        return nil
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 14) {
                // Filter strip
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(SwipeFilter.allCases) { f in
                            Button {
                                filter = f
                                rebuildQueue()
                            } label: {
                                Text(f.rawValue)
                                    .font(.caption.bold())
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(filter == f ? Color.accentColor : Color(.secondarySystemFill))
                                    .foregroundStyle(filter == f ? .white : .primary)
                                    .clipShape(Capsule())
                            }
                        }
                    }
                    .padding(.horizontal)
                }

                // Counter & Undo
                HStack {
                    Text("Pendientes: \(max(0, queueIds.count - currentIndex)) de \(queueIds.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        undoLast()
                    } label: {
                        Label("Deshacer", systemImage: "arrow.uturn.backward")
                            .font(.caption.bold())
                    }
                    .disabled(history.isEmpty || isTransitioning)
                }
                .padding(.horizontal)

                if let item = currentItem {
                    Spacer(minLength: 0)

                    // Swipeable Card
                    ZStack {
                        swipeCard(for: item)
                            .id(item.id)
                            .offset(x: dragOffset.width, y: dragOffset.height * 0.25)
                            .rotationEffect(.degrees(Double(dragOffset.width) / 22.0))
                            .gesture(
                                DragGesture()
                                    .onChanged { value in
                                        guard !isTransitioning else { return }
                                        dragOffset = value.translation
                                    }
                                    .onEnded { value in
                                        guard !isTransitioning else { return }
                                        if value.translation.width > 105 {
                                            performDecision(.keep)
                                        } else if value.translation.width < -105 {
                                            performDecision(.trash)
                                        } else {
                                            withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                                                dragOffset = .zero
                                            }
                                        }
                                    }
                            )
                    }
                    .padding(.horizontal)

                    Spacer(minLength: 0)

                    // Action Buttons
                    HStack(spacing: 16) {
                        Button {
                            performDecision(.trash)
                        } label: {
                            Label("Papelera", systemImage: "trash.fill")
                                .font(.subheadline.bold())
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .disabled(isTransitioning)

                        Button {
                            performDecision(.skip)
                        } label: {
                            Image(systemName: "forward.fill")
                                .padding(.vertical, 12)
                                .padding(.horizontal, 14)
                        }
                        .buttonStyle(.bordered)
                        .disabled(isTransitioning)

                        Button {
                            performDecision(.keep)
                        } label: {
                            Label("Conservar", systemImage: "checkmark")
                                .font(.subheadline.bold())
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.green)
                        .disabled(isTransitioning)
                    }
                    .padding(.horizontal)
                    .padding(.bottom, 12)
                } else {
                    Spacer()
                    VStack(spacing: 12) {
                        Image(systemName: "hand.thumbsup.fill")
                            .font(.system(size: 46))
                            .foregroundStyle(.teal)
                        Text("¡Cola completada!")
                            .font(.headline)
                        Text("Cambia el filtro arriba o ve a la pestaña Papelera para confirmar los archivos marcados.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("Reiniciar cola") {
                            rebuildQueue()
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(32)
                    Spacer()
                }
            }
            .padding(.top, 8)
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Modo Swipe")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                if queueIds.isEmpty {
                    rebuildQueue()
                } else {
                    advancePastDeleted()
                }
            }
            .sheet(item: $previewItem) { item in
                MediaPreviewSheet(item: item, defaultReason: "Modo Swipe")
            }
        }
    }

    @ViewBuilder
    private func swipeCard(for item: MediaItem) -> some View {
        let keepAlpha = min(1.0, max(0.0, Double(dragOffset.width) / 100.0))
        let trashAlpha = min(1.0, max(0.0, Double(-dragOffset.width) / 100.0))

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
                    guard !isTransitioning else { return }
                    previewItem = item
                }

                if item.isVideo {
                    Button {
                        guard !isTransitioning else { return }
                        previewItem = item
                    } label: {
                        Image(systemName: "play.circle.fill")
                            .font(.system(size: 56))
                            .foregroundStyle(.white.opacity(0.92))
                            .shadow(radius: 6)
                    }
                }

                // Swipe Stamps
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

                        Text("PAPELERA")
                            .font(.title3.weight(.black))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .foregroundStyle(.red)
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.red, lineWidth: 3))
                            .rotationEffect(.degrees(12))
                            .opacity(trashAlpha)
                    }
                    .padding(18)
                    Spacer()
                }
            }
            .frame(maxHeight: 420)
            .clipped()

            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.filename)
                        .font(.subheadline.bold())
                        .lineLimit(1)
                    if !item.flags.isEmpty {
                        HStack(spacing: 4) {
                            ForEach(Array(item.flags).prefix(3), id: \.self) { flag in
                                Text(flag.rawValue)
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.orange.opacity(0.18))
                                    .foregroundStyle(.orange)
                                    .clipShape(Capsule())
                            }
                        }
                    }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text(Formatters.bytes(item.sizeBytes))
                        .font(.subheadline.bold().monospacedDigit())
                    Text(item.isVideo ? Formatters.duration(item.duration) : item.resolutionLabel)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(14)
            .background(Color(.secondarySystemGroupedBackground))
        }
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
    }

    private func rebuildQueue() {
        let items = analyzer.allItems.filter { !analyzer.trashQueue.contains($0.id) }
        let filtered: [MediaItem]
        switch filter {
        case .suggested:
            let flagged = items.filter { !$0.flags.isEmpty }
            filtered = flagged.isEmpty ? items : flagged
        case .icloud:
            filtered = items.filter { $0.isCloudOnly }.sorted { $0.sizeBytes > $1.sizeBytes }
        case .whatsapp:
            filtered = items.filter { $0.isFromWhatsApp }.sorted { $0.sizeBytes > $1.sizeBytes }
        case .all:
            filtered = items
        case .receipts:
            filtered = items.filter { $0.category == .receipts }
        case .blurryDark:
            filtered = items.filter { $0.isBlurry || $0.isDark }
        case .screenshots:
            filtered = items.filter { $0.isScreenshot }
        case .videos:
            filtered = items.filter { $0.isVideo }.sorted { $0.sizeBytes > $1.sizeBytes }
        }
        queueIds = filtered.map(\.id)
        currentIndex = 0
        history.removeAll()
        dragOffset = .zero
        isTransitioning = false
    }

    private func advancePastDeleted() {
        while currentIndex < queueIds.count && analyzer.itemsById[queueIds[currentIndex]] == nil {
            currentIndex += 1
        }
    }

    private func performDecision(_ decision: SwipeDecision) {
        guard !isTransitioning else { return }
        advancePastDeleted()
        guard currentIndex < queueIds.count,
              let item = analyzer.itemsById[queueIds[currentIndex]] else {
            return
        }

        isTransitioning = true
        let decidedIndex = currentIndex
        let targetX: CGFloat = decision == .keep ? 420 : (decision == .trash ? -420 : 0)
        let targetY: CGFloat = decision == .skip ? -180 : 0

        let haptic = UIImpactFeedbackGenerator(style: decision == .trash ? .medium : .light)
        haptic.impactOccurred()

        withAnimation(.easeOut(duration: 0.18)) {
            dragOffset = CGSize(width: targetX, height: targetY)
        }

        if decision == .trash {
            analyzer.stageForTrash([item.id], reason: "Modo Swipe")
        }
        history.append((id: item.id, action: decision))

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            currentIndex = decidedIndex + 1
            advancePastDeleted()
            dragOffset = .zero
            isTransitioning = false
        }
    }

    private func undoLast() {
        guard !isTransitioning, let last = history.popLast() else { return }
        if last.action == .trash {
            analyzer.restoreFromTrash([last.id])
        }
        if let idx = queueIds.firstIndex(of: last.id) {
            currentIndex = idx
        } else {
            currentIndex = max(0, currentIndex - 1)
        }
        dragOffset = .zero
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
    }
}
