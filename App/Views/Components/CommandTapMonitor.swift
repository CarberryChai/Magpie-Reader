#if os(macOS)
import AppKit
import SwiftUI

/// Monitors macOS reader keyboard shortcuts and solo Command-key taps within the
/// host window using a local `NSEvent` monitor so page flips and focus changes
/// never disable keyboard navigation.
struct CommandTapMonitor: NSViewRepresentable {
    let isKeyboardNavigationEnabled: Bool
    let hasActiveSelection: Bool
    let onCommandTap: @MainActor () -> Void
    let onKeyboardCommand: @MainActor (ReaderKeyboardCommand) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            isKeyboardNavigationEnabled: isKeyboardNavigationEnabled,
            hasActiveSelection: hasActiveSelection,
            onCommandTap: onCommandTap,
            onKeyboardCommand: onKeyboardCommand
        )
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.hostView = view
        context.coordinator.start()
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.hostView = nsView
        context.coordinator.isKeyboardNavigationEnabled = isKeyboardNavigationEnabled
        context.coordinator.hasActiveSelection = hasActiveSelection
        context.coordinator.onCommandTap = onCommandTap
        context.coordinator.onKeyboardCommand = onKeyboardCommand
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.stop()
    }

    @MainActor
    final class Coordinator {
        weak var hostView: NSView?
        var isKeyboardNavigationEnabled: Bool
        var hasActiveSelection: Bool
        var onCommandTap: @MainActor () -> Void
        var onKeyboardCommand: @MainActor (ReaderKeyboardCommand) -> Void
        private var monitor: Any?
        private var commandSoloCandidate = false

        init(
            isKeyboardNavigationEnabled: Bool,
            hasActiveSelection: Bool,
            onCommandTap: @escaping @MainActor () -> Void,
            onKeyboardCommand: @escaping @MainActor (ReaderKeyboardCommand) -> Void
        ) {
            self.isKeyboardNavigationEnabled = isKeyboardNavigationEnabled
            self.hasActiveSelection = hasActiveSelection
            self.onCommandTap = onCommandTap
            self.onKeyboardCommand = onKeyboardCommand
        }

        func start() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
                guard let self else { return event }
                var shouldConsume = false
                MainActor.assumeIsolated {
                    shouldConsume = self.handle(event)
                }
                return shouldConsume ? nil : event
            }
        }

        func stop() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
            commandSoloCandidate = false
        }

        /// Returns `true` when the event was handled and should not propagate further.
        private func handle(_ event: NSEvent) -> Bool {
            guard let window = hostView?.window,
                  window.isKeyWindow,
                  window.attachedSheet == nil,
                  event.window === window else {
                commandSoloCandidate = false
                return false
            }

            if event.type == .keyDown {
                commandSoloCandidate = false
                guard isKeyboardNavigationEnabled else { return false }
                guard !Self.isEditableTextInput(window.firstResponder) else { return false }
                // Only check primary modifiers; macOS sets `.numericPad`/`.function` on arrow keys.
                guard event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else {
                    return false
                }

                let textView = window.firstResponder as? NSTextView
                let hasTextViewSelection = textView.map { !$0.isEditable && $0.selectedRange().length > 0 } ?? false
                let isSelectingText = hasActiveSelection || hasTextViewSelection

                switch event.keyCode {
                case 123: // Left arrow
                    guard !isSelectingText else { return false }
                    onKeyboardCommand(.previousPage)
                    return true
                case 124: // Right arrow
                    guard !isSelectingText else { return false }
                    onKeyboardCommand(.nextPage)
                    return true
                case 49: // Space
                    guard !isSelectingText else { return false }
                    if !event.isARepeat {
                        onKeyboardCommand(.togglePlayback)
                    }
                    return true
                case 53: // Escape
                    guard isSelectingText else {
                        return false
                    }
                    if hasTextViewSelection {
                        textView?.setSelectedRange(NSRange(location: 0, length: 0))
                    }
                    onKeyboardCommand(.dismissSelection)
                    return true
                default:
                    return false
                }
            }

            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let hasCommand = flags.contains(.command)
            let hasOtherModifier = !flags.intersection([.shift, .option, .control]).isEmpty

            if hasCommand && !hasOtherModifier {
                commandSoloCandidate = true
            } else if hasCommand && hasOtherModifier {
                commandSoloCandidate = false
            } else if !hasCommand && commandSoloCandidate {
                commandSoloCandidate = false
                onCommandTap()
            }
            return false
        }

        private static func isEditableTextInput(_ responder: NSResponder?) -> Bool {
            if responder is NSTextField {
                return true
            }
            if let textView = responder as? NSTextView, textView.isEditable {
                return true
            }
            return false
        }
    }
}
#endif
