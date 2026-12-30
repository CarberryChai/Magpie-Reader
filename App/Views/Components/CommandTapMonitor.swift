#if os(macOS)
import AppKit
import SwiftUI

/// Fires `onCommandTap` when the user taps and releases the Command key alone
/// without pressing any other key or modifier in between.
struct CommandTapMonitor: NSViewRepresentable {
    let onCommandTap: @MainActor () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onCommandTap: onCommandTap)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.start()
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.onCommandTap = onCommandTap
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.stop()
    }

    @MainActor
    final class Coordinator {
        var onCommandTap: @MainActor () -> Void
        private var monitor: Any?
        private var commandSoloCandidate = false

        init(onCommandTap: @escaping @MainActor () -> Void) {
            self.onCommandTap = onCommandTap
        }

        func start() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
                guard let self else { return event }
                MainActor.assumeIsolated {
                    self.handle(event)
                }
                return event
            }
        }

        func stop() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
            commandSoloCandidate = false
        }

        private func handle(_ event: NSEvent) {
            if event.type == .keyDown {
                commandSoloCandidate = false
                return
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
        }
    }
}
#endif
