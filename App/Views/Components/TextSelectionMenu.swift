import MagpieCore
import SwiftUI
#if os(iOS)
import UIKit
#endif

struct TextSelectionResultPanel: Identifiable, Equatable {
    let id: UUID
    let title: String
    let body: String

    init(id: UUID = UUID(), title: String, body: String) {
        self.id = id
        self.title = title
        self.body = body
    }
}

@MainActor
struct TextSelectionActionHost {
    let copyToPasteboard: (String) -> Void
    let listenFromSelection: (TextSelectionContext) -> Void
    let lookUpSelection: (TextSelectionContext) -> Void
    let dismissSelection: () -> Void
    let presentResultPanel: ((TextSelectionResultPanel) -> Void)?

    init(
        copyToPasteboard: @escaping (String) -> Void,
        listenFromSelection: @escaping (TextSelectionContext) -> Void,
        lookUpSelection: @escaping (TextSelectionContext) -> Void,
        dismissSelection: @escaping () -> Void,
        presentResultPanel: ((TextSelectionResultPanel) -> Void)? = nil
    ) {
        self.copyToPasteboard = copyToPasteboard
        self.listenFromSelection = listenFromSelection
        self.lookUpSelection = lookUpSelection
        self.dismissSelection = dismissSelection
        self.presentResultPanel = presentResultPanel
    }
}

@MainActor
struct TextSelectionAction: Identifiable {
    let id: String
    let title: LocalizedStringKey
    let systemImage: String
    let isAvailable: (TextSelectionContext) -> Bool
    let perform: (TextSelectionContext, TextSelectionActionHost) -> Void
}

enum TextSelectionActionRegistry {
    @MainActor
    static func defaultActions() -> [TextSelectionAction] {
        [
            TextSelectionAction(
                id: "copy",
                title: "Copy",
                systemImage: "doc.on.doc",
                isAvailable: { !$0.selectedText.isEmpty },
                perform: { context, host in
                    host.copyToPasteboard(context.selectedText)
                    host.dismissSelection()
                }
            ),
            TextSelectionAction(
                id: "listen-from-here",
                title: "Listen from Here",
                systemImage: "play.fill",
                isAvailable: { _ in true },
                perform: { context, host in
                    host.listenFromSelection(context)
                    host.dismissSelection()
                }
            ),
            TextSelectionAction(
                id: "look-up",
                title: "Look Up",
                systemImage: "book.closed",
                isAvailable: { !$0.selectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty },
                perform: { context, host in
                    host.lookUpSelection(context)
                }
            ),
        ]
    }
}

struct TextSelectionPopoverBar: View {
    let context: TextSelectionContext
    let actions: [TextSelectionAction]
    let host: TextSelectionActionHost
    let theme: ReaderThemeStyle

    @State private var hoveredActionID: String?

    private var visibleActions: [TextSelectionAction] {
        actions.filter { $0.isAvailable(context) }
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(visibleActions.enumerated()), id: \.element.id) { index, action in
                if index > 0 {
                    Rectangle()
                        .fill(theme.chromeBorder)
                        .frame(width: 1, height: 18)
                }

                Button {
                    action.perform(context, host)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: action.systemImage)
                            .font(.caption.weight(.semibold))
                        Text(action.title)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(theme.ink)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(hoveredActionID == action.id ? theme.accent.opacity(0.14) : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    hoveredActionID = hovering ? action.id : (hoveredActionID == action.id ? nil : hoveredActionID)
                }
            }
        }
        .padding(3)
        .fixedSize()
        .background(theme.chromeSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(theme.chromeBorder, lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(theme.isDark ? 0.42 : 0.14), radius: 12, y: 4)
    }
}

#if os(iOS)
struct IdentifiableLookupTerm: Identifiable, Equatable {
    let id = UUID()
    let term: String
}

struct DictionaryLookupSheet: UIViewControllerRepresentable {
    let term: String

    func makeUIViewController(context: Context) -> UIReferenceLibraryViewController {
        UIReferenceLibraryViewController(term: term)
    }

    func updateUIViewController(_ uiViewController: UIReferenceLibraryViewController, context: Context) {}
}
#endif
