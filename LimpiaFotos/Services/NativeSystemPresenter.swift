import Foundation
import UIKit
import UniformTypeIdentifiers

/// Presents `UIActivityViewController` and `UIDocumentPickerViewController` directly
/// from the topmost UIKit view controller (NEVER nested inside a SwiftUI `.sheet`).
/// Nesting `UIActivityViewController` inside SwiftUI `.sheet` is a well-known iOS bug
/// that breaks third-party Share Extensions (especially Google Drive and Telegram).
@MainActor
final class NativeSystemPresenter: NSObject, UIDocumentPickerDelegate {
    static let shared = NativeSystemPresenter()

    private var activePickerCompletion: (([URL]) -> Void)?
    private var activeBoolCompletion: ((Bool) -> Void)?

    /// Finds the topmost presented UIViewController in the active foreground window scene.
    static func topMostViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive }

        let keyWindow = scenes
            .flatMap(\.windows)
            .first(where: { $0.isKeyWindow })
            ?? scenes.flatMap(\.windows).first

        guard var top = keyWindow?.rootViewController else { return nil }
        while let presented = top.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }

    /// Presents the native iOS Share Sheet directly via UIKit so Google Drive, Telegram,
    /// AirDrop, and Files Share Extensions receive files cleanly without double-modal failure.
    func presentShareSheet(urls: [URL], completion: ((Bool) -> Void)? = nil) {
        guard !urls.isEmpty, let presenter = Self.topMostViewController() else {
            completion?(false)
            return
        }

        // Ensure Share Extensions (Google Drive / Telegram) have read permission on each file
        for url in urls {
            try? FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.none],
                ofItemAtPath: url.path
            )
        }

        let activityVC = UIActivityViewController(activityItems: urls, applicationActivities: nil)
        activityVC.completionWithItemsHandler = { _, completed, _, _ in
            Task { @MainActor in
                completion?(completed)
            }
        }

        if let popover = activityVC.popoverPresentationController {
            popover.sourceView = presenter.view
            popover.sourceRect = CGRect(
                x: presenter.view.bounds.midX,
                y: presenter.view.bounds.maxY - 60,
                width: 1,
                height: 1
            )
            popover.permittedArrowDirections = []
        }

        presenter.present(activityVC, animated: true)
    }

    /// Presents `UIDocumentPickerViewController(forExporting:asCopy:true)` directly via UIKit.
    func presentDocumentExportPicker(urls: [URL], completion: @escaping (Bool) -> Void) {
        guard !urls.isEmpty, let presenter = Self.topMostViewController() else {
            completion(false)
            return
        }

        for url in urls {
            try? FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.none],
                ofItemAtPath: url.path
            )
        }

        activePickerCompletion = nil
        activeBoolCompletion = completion

        let picker = UIDocumentPickerViewController(forExporting: urls, asCopy: true)
        picker.delegate = self
        picker.shouldShowFileExtensions = true
        presenter.present(picker, animated: true)
    }

    /// Presents `UIDocumentPickerViewController(forOpeningContentTypes: [.folder])` directly via UIKit
    /// so the user can link a Google Drive folder from any screen without SwiftUI `.fileImporter` conflicts.
    func presentFolderPicker(completion: @escaping (URL?) -> Void) {
        guard let presenter = Self.topMostViewController() else {
            completion(nil)
            return
        }

        activeBoolCompletion = nil
        activePickerCompletion = { urls in
            completion(urls.first)
        }

        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
        picker.delegate = self
        picker.allowsMultipleSelection = false
        presenter.present(picker, animated: true)
    }

    // MARK: - UIDocumentPickerDelegate

    nonisolated func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        Task { @MainActor in
            if let pickerDone = self.activePickerCompletion {
                self.activePickerCompletion = nil
                pickerDone(urls)
            }
            if let boolDone = self.activeBoolCompletion {
                self.activeBoolCompletion = nil
                boolDone(!urls.isEmpty)
            }
        }
    }

    nonisolated func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        Task { @MainActor in
            if let pickerDone = self.activePickerCompletion {
                self.activePickerCompletion = nil
                pickerDone([])
            }
            if let boolDone = self.activeBoolCompletion {
                self.activeBoolCompletion = nil
                boolDone(false)
            }
        }
    }
}
