import BackgroundTasks
import SwiftUI

@main
struct LimpiaFotosApp: App {
    @ObservedObject private var analyzer = PhotoAnalyzer.shared
    @Environment(\.scenePhase) private var scenePhase

    init() {
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: PhotoAnalyzer.bgProcessingTaskIdentifier,
            using: nil
        ) { task in
            guard let processingTask = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in
                PhotoAnalyzer.shared.handleBackgroundProcessingTask(processingTask)
            }
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(analyzer)
                .onChange(of: scenePhase) { newPhase in
                    switch newPhase {
                    case .background:
                        VaultAuthManager.shared.lock()
                        analyzer.handleDidEnterBackground()
                    case .active:
                        analyzer.handleDidBecomeActive()
                    case .inactive:
                        analyzer.saveCacheCheckpoint()
                    @unknown default:
                        break
                    }
                }
                .onOpenURL { url in
                    guard url.pathExtension.lowercased() == VaultCryptoService.fileExtension else { return }
                    let accessed = url.startAccessingSecurityScopedResource()
                    let inbox = FileManager.default.temporaryDirectory.appendingPathComponent("LimpiaFotosVaultInbox", isDirectory: true)
                    try? FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
                    let localCopy = inbox.appendingPathComponent(url.lastPathComponent)
                    try? FileManager.default.removeItem(at: localCopy)
                    if (try? FileManager.default.copyItem(at: url, to: localCopy)) != nil {
                        analyzer.incomingVaultURL = localCopy
                    } else {
                        analyzer.incomingVaultURL = url
                    }
                    if accessed { url.stopAccessingSecurityScopedResource() }
                }
        }
    }
}
