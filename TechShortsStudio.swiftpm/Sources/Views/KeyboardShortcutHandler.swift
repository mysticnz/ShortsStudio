import SwiftUI
import UIKit

struct KeyboardShortcutBridge: UIViewControllerRepresentable {
    let onNextTopic: () -> Void
    let onPrevTopic: () -> Void
    let onToggleRecord: () -> Void
    let onToggleLayout: () -> Void

    func makeUIViewController(context: Context) -> ShortcutHostController {
        let controller = ShortcutHostController()
        controller.onNextTopic = onNextTopic
        controller.onPrevTopic = onPrevTopic
        controller.onToggleRecord = onToggleRecord
        controller.onToggleLayout = onToggleLayout
        return controller
    }

    func updateUIViewController(_ uiViewController: ShortcutHostController, context: Context) {
        uiViewController.onNextTopic = onNextTopic
        uiViewController.onPrevTopic = onPrevTopic
        uiViewController.onToggleRecord = onToggleRecord
        uiViewController.onToggleLayout = onToggleLayout
    }

    final class ShortcutHostController: UIViewController {
        var onNextTopic: (() -> Void)?
        var onPrevTopic: (() -> Void)?
        var onToggleRecord: (() -> Void)?
        var onToggleLayout: (() -> Void)?

        override var canBecomeFirstResponder: Bool { true }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            becomeFirstResponder()
        }

        override var keyCommands: [UIKeyCommand]? {
            [
                UIKeyCommand(input: " ", modifierFlags: [], action: #selector(handleNext)),
                UIKeyCommand(input: UIKeyCommand.inputRightArrow, modifierFlags: [], action: #selector(handleNext)),
                UIKeyCommand(input: UIKeyCommand.inputPageDown, modifierFlags: [], action: #selector(handleNext)),
                UIKeyCommand(input: UIKeyCommand.inputLeftArrow, modifierFlags: [], action: #selector(handlePrev)),
                UIKeyCommand(input: UIKeyCommand.inputPageUp, modifierFlags: [], action: #selector(handlePrev)),
                UIKeyCommand(input: "r", modifierFlags: [], action: #selector(handleRecord)),
                UIKeyCommand(input: "l", modifierFlags: [], action: #selector(handleLayout))
            ]
        }

        @objc private func handleNext() { onNextTopic?() }
        @objc private func handlePrev() { onPrevTopic?() }
        @objc private func handleRecord() { onToggleRecord?() }
        @objc private func handleLayout() { onToggleLayout?() }
    }
}
