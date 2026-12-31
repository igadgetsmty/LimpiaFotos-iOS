import SwiftUI

@main
struct LimpiaFotosApp: App {
    @StateObject private var analyzer = PhotoAnalyzer()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(analyzer)
        }
    }
}
