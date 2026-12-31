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
                        analyzer.handleDidEnterBackground()
                    case .active:
                        analyzer.handleDidBecomeActive()
                    case .inactive:
                        analyzer.saveCacheCheckpoint()
                    @unknown default:
                        break
                    }
                }
        }
    }
}
