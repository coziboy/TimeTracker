import AppKit
import SwiftUI
import TimeTrackerCore

/// The AppKit shell: the menu bar item, the popover that hangs off it, and the
/// keyboard monitor that runs while the popover is open.
///
/// Why AppKit rather than SwiftUI's `MenuBarExtra(.window)`:
/// - its window cannot be made key, so an agent app's popover ignores keystrokes
/// - it cannot be closed programmatically (needed for Esc and after Add)
/// - a live SwiftUI `Text` in the menu bar label pegged the CPU on macOS 26
///
/// So the shell is `NSStatusItem` + `NSPopover`, and everything visible inside
/// is still SwiftUI, hosted by an `NSHostingController`.
@MainActor
final class StatusItemController: NSObject, NSPopoverDelegate {
  private let store: TaskStore
  private let clock: Clock
  private let launchAtLogin: LaunchAtLogin
  private let statusItem: NSStatusItem
  private let popover: NSPopover
  /// Shared with the search field's `@FocusState`; see `SearchFocus`.
  private let searchFocus = SearchFocus()

  /// The local key-down monitor, installed only while the popover is shown.
  private var keyMonitor: Any?

  /// Explicit outside-click monitors. NSPopover's transient behavior handles
  /// most cases, but an agent app can remain active while another window is
  /// clicked, so keeping these monitors makes dismissal deterministic.
  private var localClickMonitor: Any?
  private var globalClickMonitor: Any?

  /// The app that was frontmost before the popover activated us, so closing
  /// the popover can hand focus back to it instead of leaving no key window.
  private var previousApp: NSRunningApplication?

  /// The last title string pushed to the status item, so we can skip redundant
  /// updates — rebuilding the attributed string every second regardless was
  /// what made the SwiftUI version burn CPU.
  private var lastTitle: String?
  private var lastRunning: Bool?

  /// Reloads the store when the CLI (or anything else) rewrites tasks.json.
  private var fileWatcher: TasksFileWatcher?

  init(store: TaskStore, clock: Clock, launchAtLogin: LaunchAtLogin) {
    self.store = store
    self.clock = clock
    self.launchAtLogin = launchAtLogin
    self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    self.popover = NSPopover()
    super.init()

    configureStatusItem()
    configurePopover()
    GlobalShortcut.shared.onPress = { [weak self] in self?.togglePopover() }
    updateTitle()
    updateClockPolicy()
    observeClock()
    GlobalShortcut.shared.registerDefaultIfNeeded()
    fileWatcher = TasksFileWatcher(
      directory: JSONFilePersistence.defaultURL.deletingLastPathComponent()
    ) { [weak self] in
      guard let self, self.store.reload() else { return }
      // A CLI `start` must wake the menu bar clock, and a `stop` may let it rest.
      self.updateClockPolicy()
    }
  }

  // MARK: - Setup

  private func configureStatusItem() {
    guard let button = statusItem.button else { return }
    // The glyph itself is set in `updateTitle`, because it changes with the
    // running state.
    button.imagePosition = .imageLeading
    button.target = self
    button.action = #selector(togglePopover)
  }

  private func configurePopover() {
    popover.behavior = .transient  // clicking outside dismisses it
    popover.animates = false
    popover.delegate = self
    popover.contentViewController = NSHostingController(
      rootView: PopoverView(
        store: store, clock: clock, controller: self, launchAtLogin: launchAtLogin,
        searchFocus: searchFocus)
    )
  }

  // MARK: - Showing and hiding

  @objc private func togglePopover() {
    // Checking `isShown` is what stops the click that dismisses a transient
    // popover from immediately reopening it.
    if popover.isShown {
      popover.performClose(nil)
    } else {
      show()
    }
  }

  func show() {
    guard let button = statusItem.button else { return }

    // An LSUIElement app is not active by default, and an inactive app's
    // windows cannot become key — which would make every keystroke vanish.
    // The cooperative `activate()` is only a request, and macOS ignores it
    // after a menu bar click. The first click inside the popover then
    // activates the app instead, and that late activation dismisses the gear
    // menu the same click just opened.
    let frontmost = NSWorkspace.shared.frontmostApplication
    previousApp = frontmost == NSRunningApplication.current ? nil : frontmost
    NSApp.activate(ignoringOtherApps: true)
    clock.tick()  // so the first frame shows current time, not a stale second
    popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    // Even after activating, the popover window needs an explicit nudge to
    // take key status so the text fields can receive typing.
    popover.contentViewController?.view.window?.makeKey()
    // Start in list navigation even if AppKit picked the search field as the
    // window's initial first responder.
    blurSearch()

    installKeyMonitor()
    installOutsideClickMonitors()
    updateClockPolicy()
  }

  /// `restoreFocus` is false for outside clicks: the click itself already
  /// chose where focus goes, and reactivating the old app would steal it.
  func close(restoreFocus: Bool = true) {
    if !restoreFocus { previousApp = nil }
    popover.performClose(nil)
  }

  // NSPopoverDelegate: also fires when the user clicks away, which is why
  // teardown lives here rather than only in `close()`.
  func popoverDidClose(_ notification: Notification) {
    removeKeyMonitor()
    removeOutsideClickMonitors()
    store.cancelEdit()
    // Each open starts with the full list and the keyboard on the list.
    searchFocus.isFocused = false
    store.searchQuery = ""
    updateClockPolicy()
    restorePreviousApp()
  }

  private func restorePreviousApp() {
    guard let app = previousApp else { return }
    previousApp = nil
    // Leave focus alone when another app already took it, or when one of our
    // own titled windows (Settings, shortcut recorder) is open and needs it.
    guard NSApp.isActive, !app.isTerminated else { return }
    let hasOwnWindow = NSApp.windows.contains {
      $0.isVisible && $0.styleMask.contains(.titled)
    }
    guard !hasOwnWindow else { return }
    app.activate()
  }

  // MARK: - Outside clicks

  private func installOutsideClickMonitors() {
    guard localClickMonitor == nil, globalClickMonitor == nil else { return }

    let mouseDown: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]

    localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: mouseDown) {
      [weak self] event in
      guard let self else { return event }
      MainActor.assumeIsolated {
        if !self.isInsidePopoverOrStatusItem(event) {
          self.close(restoreFocus: false)
        }
      }
      return event
    }

    globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: mouseDown) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.close(restoreFocus: false)
      }
    }
  }

  private func removeOutsideClickMonitors() {
    if let localClickMonitor {
      NSEvent.removeMonitor(localClickMonitor)
      self.localClickMonitor = nil
    }
    if let globalClickMonitor {
      NSEvent.removeMonitor(globalClickMonitor)
      self.globalClickMonitor = nil
    }
  }

  private func isInsidePopoverOrStatusItem(_ event: NSEvent) -> Bool {
    // NSMenu uses its own pop-up window while it is tracking. Treating that
    // window as an outside click would close the popover on the gear's first
    // click and leave the menu unusable.
    if event.window?.level == .popUpMenu {
      return true
    }

    if let popoverWindow = popover.contentViewController?.view.window,
      event.window === popoverWindow
    {
      return true
    }

    // Clicking the status item is an intentional toggle, so let its action
    // handle the close instead of closing first and immediately reopening it.
    if let button = statusItem.button,
      let buttonWindow = button.window,
      event.window === buttonWindow,
      button.frame.contains(event.locationInWindow)
    {
      return true
    }

    return false
  }

  // MARK: - Clock policy

  /// The heartbeat is needed only when a timer is counting (to update the menu
  /// bar) or the popover is open (to update the rows). Otherwise it stops and
  /// the app costs nothing while idle.
  func updateClockPolicy() {
    if store.anyRunning || popover.isShown {
      clock.start()
    } else {
      clock.stop()
    }
    updateTitle()
  }

  /// Re-runs the menu bar title on every clock tick.
  ///
  /// `withObservationTracking` fires its `onChange` exactly once, before the
  /// value is written, so it has to be re-armed each time — hence the
  /// recursive call. Reading `clock.now` inside `apply` is what registers the
  /// dependency; `updateTitle` then reads the fresh value.
  private func observeClock() {
    withObservationTracking {
      _ = clock.now
    } onChange: { [weak self] in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.updateTitle()
        self.observeClock()
      }
    }
  }

  // MARK: - Menu bar title

  /// Refreshes the status item's text, skipping the work when nothing visible
  /// changed. Called every tick via the clock observation set up below.
  func updateTitle() {
    let title = formatDuration(store.totalSecondsNow)
    let running = store.anyRunning
    guard title != lastTitle || running != lastRunning else { return }
    lastTitle = title
    lastRunning = running

    guard let button = statusItem.button else { return }

    // Running is signalled by the glyph — filled while counting, outline when
    // idle — matching the popover's filled/hollow row dot. Color stays out of
    // it: a counting timer is not an error, and template rendering with no
    // tint lets the item follow light, dark and tinted menu bars like every
    // other status item.
    let symbol = running ? "timer.circle.fill" : "timer"
    let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "TimeTracker")
    image?.isTemplate = true
    button.image = image
    button.contentTintColor = nil
    button.attributedTitle = NSAttributedString(
      string: " \(title)",
      attributes: [
        // Monospaced digits stop the width jittering as the numbers change.
        .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular),
        .foregroundColor: NSColor.labelColor,
      ]
    )
  }

  // MARK: - Keyboard

  /// A local monitor sees key events before SwiftUI does, so arrow keys work
  /// the instant the popover opens without depending on SwiftUI focus landing
  /// anywhere in particular.
  private func installKeyMonitor() {
    guard keyMonitor == nil else { return }
    // The closure is not @MainActor-isolated in Swift 6, and NSEvent is not
    // Sendable, so we cannot hop actors with the event in hand. AppKit only
    // ever delivers these on the main thread, so map the event to a plain
    // Sendable command first and assume isolation for the state change.
    keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard let self, let command = KeyCommand(event: event) else { return event }
      // Returning nil swallows the event; returning it passes it on to the
      // text fields (which is what we want while the editor is open).
      let consumed = MainActor.assumeIsolated { self.handle(command) }
      return consumed ? nil : event
    }
  }

  private func removeKeyMonitor() {
    if let keyMonitor {
      NSEvent.removeMonitor(keyMonitor)
      self.keyMonitor = nil
    }
  }

  /// Returns true when the command was consumed.
  private func handle(_ command: KeyCommand) -> Bool {
    // While the inline editor is open the text fields own the keyboard:
    // only ⌘N and ⌘Q are still ours, everything else must pass through so
    // typing, Tab, Return-to-submit and Esc-to-cancel behave normally.
    let editing = store.editingID != nil
    if editing && !command.worksWhileEditing {
      return false
    }

    // While the search field has the keyboard, typing goes to it. Arrows
    // still move through the filtered rows; Return and Esc step back out to
    // list navigation (Esc clears a non-empty query first).
    if !editing && searchFocus.isFocused {
      switch command {
      case .resetSelected, .toggleSelected, .deleteSelected:
        return false
      case .editSelected:
        blurSearch()
        return true
      case .closePopover:
        if store.searchQuery.isEmpty {
          blurSearch()
        } else {
          store.searchQuery = ""
        }
        return true
      default:
        break
      }
    }

    switch command {
    case .moveDown:
      store.moveSelection(by: 1)
    case .moveUp:
      store.moveSelection(by: -1)
    case .moveToTop:
      store.selectFirst()
    case .moveToBottom:
      store.selectLast()
    case .toggleSelected:
      guard let id = store.selectedID else { return true }
      store.toggle(id)
      updateClockPolicy()
    case .resetSelected:
      guard let id = store.selectedID else { return true }
      store.reset(id)
      updateClockPolicy()
    case .editSelected:
      guard let id = store.selectedID else { return true }
      store.beginEdit(id)
      updateClockPolicy()
    case .deleteSelected:
      guard let id = store.selectedID else { return true }
      store.delete(id)
      updateClockPolicy()
    case .addTask:
      store.add()
    case .focusSearch:
      // The field only exists while there are tasks to search.
      guard !store.tasks.isEmpty else { return true }
      searchFocus.isFocused = true
    case .cycleSortOrder:
      store.sortOrder = store.sortOrder.next
    case .closePopover:
      close()
    case .quit:
      NSApp.terminate(nil)
    }
    return true
  }

  /// Hands the keyboard back to list navigation. Resigning the AppKit first
  /// responder directly as well as through `@FocusState` makes it take effect
  /// immediately, before SwiftUI's next update.
  private func blurSearch() {
    searchFocus.isFocused = false
    if let window = popover.contentViewController?.view.window,
      window.firstResponder is NSText
    {
      window.makeFirstResponder(nil)
    }
  }
}
