import Combine
import SwiftUI

/// Presents forms on behalf of the record pages inside a workspace.
///
/// Folding or unfolding an iPhone Duo (or resizing an iPad window) swaps the
/// workspace between its pushed and two-column layout, which rebuilds the
/// record page. A sheet attached to that page closes with it and loses what
/// was typed. The workspace itself stays, so the sheet hangs there.
@MainActor
final class WorkspaceSheets: ObservableObject {
    struct Sheet: Identifiable {
        let id = UUID()
        let content: () -> AnyView
    }

    @Published var current: Sheet?

    func present<Content: View>(@ViewBuilder _ content: @escaping () -> Content) {
        current = Sheet { AnyView(content().glassSheet()) }
    }
}

private struct WorkspaceSheetsKey: EnvironmentKey {
    static let defaultValue: WorkspaceSheets? = nil
}

extension EnvironmentValues {
    var workspaceSheets: WorkspaceSheets? {
        get { self[WorkspaceSheetsKey.self] }
        set { self[WorkspaceSheetsKey.self] = newValue }
    }
}

/// Its own modifier, so presenting a form doesn't re-render the workspace.
struct WorkspaceSheetHost: ViewModifier {
    @StateObject private var sheets = WorkspaceSheets()

    func body(content: Content) -> some View {
        content
            .environment(\.workspaceSheets, sheets)
            .sheet(item: $sheets.current) { $0.content() }
    }
}
