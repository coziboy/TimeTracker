import AppKit
import SwiftUI

/// A modal dialog listing every keyboard shortcut the popover understands.
///
/// Keep the rows in step with `KeyCommand`, which is where the keys are mapped.
@MainActor
enum KeyboardShortcutsDialog {
  private static let rows: [(keys: String, action: String)] = [
    ("↑ / ↓", "Select previous / next task"),
    ("⌘↑ / ⌘↓", "Jump to first / last task"),
    ("Space", "Start or stop the selected task"),
    ("R", "Reset the selected task"),
    ("⏎", "Edit the selected task"),
    ("⌫", "Delete the selected task"),
    ("⌘N", "Add a task"),
    ("⌘F", "Search tasks"),
    ("⌘S", "Change the sort order"),
    ("Esc", "Close the popup"),
    ("⌘Q", "Quit TimeTracker"),
  ]

  static func show() {
    var all = rows
    if GlobalShortcut.shared.current != nil {
      all.insert((GlobalShortcut.shared.displayName, "Open the popup from anywhere"), at: 0)
    }

    let alert = NSAlert()
    alert.messageText = "Keyboard Shortcuts"
    alert.addButton(withTitle: "Close")

    let host = NSHostingView(rootView: ShortcutGrid(rows: all))
    host.frame.size = host.fittingSize
    alert.accessoryView = host

    NSApp.activate(ignoringOtherApps: true)
    alert.runModal()
  }

  private struct ShortcutGrid: View {
    let rows: [(keys: String, action: String)]

    var body: some View {
      Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
        ForEach(rows.indices, id: \.self) { index in
          GridRow {
            Text(rows[index].keys)
              .font(.system(.body, design: .rounded).weight(.semibold))
              .gridColumnAlignment(.trailing)
            Text(rows[index].action)
              .foregroundStyle(.secondary)
          }
        }
      }
      .padding(.vertical, 4)
      .fixedSize()
    }
  }
}
