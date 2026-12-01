import Foundation
import Observation

/// The single source of truth for the task list, its selection, and which row
/// is being edited.
///
/// `@Observable` (macOS 14+) lets SwiftUI views read these properties directly
/// and redraw when they change — no `@Published` or `objectWillChange` needed.
///
/// `@MainActor` because the UI owns it; that also makes the mutations
/// serialized without any locking.
///
/// Every mutation saves synchronously. The file is tiny, so this trades an
/// immeasurable amount of time for never losing a change to a crash or a
/// force-quit.
@MainActor
@Observable
public final class TaskStore {
  public enum SortOrder: String, CaseIterable, Identifiable {
    case alphabetically = "Alphabetically"
    case activeTask = "Active Task"
    case longestTime = "Longest Time"

    public var id: String { rawValue }

    /// The order after this one, wrapping back to the first.
    public var next: SortOrder {
      let all = Self.allCases
      let index = all.firstIndex(of: self)!
      return all[(index + 1) % all.count]
    }
  }

  /// Always ordered alphabetically by title; see `sortTasks()`.
  public private(set) var tasks: [TrackedTask]
  /// The keyboard-highlighted row, if any.
  public var selectedID: UUID?
  /// The row currently showing the inline editor, if any.
  public var editingID: UUID?

  /// Controls only the displayed order. `tasks` remains alphabetized for
  /// persistence and other consumers.
  public var sortOrder: SortOrder = .alphabetically {
    didSet {
      guard sortOrder != oldValue else { return }
      retargetSelection()
    }
  }

  /// The inline editor's field text, reseeded every time an editor opens.
  ///
  /// These live here rather than in the editor view's `@State`: SwiftUI keeps
  /// `@State` whenever it reuses a view's identity and then ignores the new
  /// seed, which showed a task's time from an earlier edit (for example, a
  /// time from before the task was reset).
  public var draftTitle = ""
  public var draftDuration = ""

  /// The popover's search text. Not persisted: each popover open starts with
  /// the full list.
  ///
  /// Changing it keeps the selection on something the user can see: a
  /// selection the new query hides moves to the first visible task (or nil),
  /// and an editor on a hidden task is cancelled so it cannot linger offscreen.
  public var searchQuery = "" {
    didSet {
      guard searchQuery != oldValue else { return }
      if let id = editingID, !visibleTasks.contains(where: { $0.id == id }) {
        cancelEdit()
      }
      retargetSelection()
    }
  }

  /// A running task is banked and temporarily paused while it is edited.
  /// This is intentionally transient: it lets commit/cancel resume only a
  /// task that was running before editing, without changing the persisted
  /// task model or treating a user-stopped task as resumable.
  private var pausedEditingID: UUID?

  private let persistence: any TaskPersisting
  /// Injectable "now" in epoch milliseconds, so tests control time exactly.
  private let now: @Sendable () -> Int

  public init(
    persistence: any TaskPersisting,
    now: @escaping @Sendable () -> Int = { Int(Date().timeIntervalSince1970 * 1000) }
  ) {
    self.persistence = persistence
    self.now = now
    self.tasks = persistence.load()
    sortTasks()
  }

  // MARK: - Derived state

  /// The tasks matching `searchQuery`, in the same sorted order as `tasks`.
  /// Matching is case- and diacritic-insensitive, so "cafe" finds "Café"; a
  /// blank query shows everything.
  public var visibleTasks: [TrackedTask] {
    let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    let matching = query.isEmpty ? tasks : tasks.filter { $0.title.localizedStandardContains(query) }
    switch sortOrder {
    case .alphabetically:
      return matching
    case .activeTask:
      return matching.sorted { lhs, rhs in
        if lhs.running != rhs.running { return lhs.running }
        return Self.titleOrder(lhs, rhs)
      }
    case .longestTime:
      // Ranked by time as of this read, so a running task climbs the list
      // the next time the view re-reads it rather than every second.
      let nowMs = now()
      return matching
        .map { (task: $0, seconds: elapsedSeconds($0, nowMs: nowMs)) }
        .sorted { lhs, rhs in
          if lhs.seconds != rhs.seconds { return lhs.seconds > rhs.seconds }
          return Self.titleOrder(lhs.task, rhs.task)
        }
        .map(\.task)
    }
  }

  /// True while at least one timer is counting. Drives the red menu bar tint
  /// and whether the per-second clock needs to run at all.
  public var anyRunning: Bool {
    tasks.contains(where: \.running)
  }

  /// The combined time across all tasks, right now.
  public var totalSecondsNow: Int {
    totalSeconds(tasks, nowMs: now())
  }

  /// Display seconds for one task at an arbitrary instant. Views pass the
  /// shared clock's `now` so every row and the total agree within a frame.
  public func elapsed(_ task: TrackedTask, at nowMs: Int) -> Int {
    elapsedSeconds(task, nowMs: nowMs)
  }

  // MARK: - Mutations

  /// Adds a blank task in its sorted position, selects it, and opens its
  /// editor so the user can type a title straight away. Clears the search so
  /// the new row is visible.
  public func add() {
    // ⌘N is still available from inside the editor. Finish the previous
    // edit's temporary pause before replacing it with the new editor.
    if editingID != nil {
      cancelEdit()
    }
    searchQuery = ""

    let task = TrackedTask(title: "Empty")
    tasks.append(task)
    sortTasks()
    selectedID = task.id
    if let index = tasks.firstIndex(where: { $0.id == task.id }) {
      openEditor(at: index)
    }
    save()
  }

  /// Starts a stopped task, or stops a running one and banks its time.
  /// Any number of tasks may run at once.
  public func toggle(_ id: UUID) {
    guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
    let timestamp = now()

    if tasks[index].running {
      tasks[index].seconds = elapsedSeconds(tasks[index], nowMs: timestamp)
      tasks[index].running = false
      tasks[index].startedAt = 0
    } else {
      tasks[index].running = true
      tasks[index].startedAt = timestamp
    }
    save()
  }

  /// Zeroes one task's timer. A running task keeps running, counting up from zero.
  public func reset(_ id: UUID) {
    guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
    tasks[index].seconds = 0
    if tasks[index].running {
      tasks[index].startedAt = now()
    }
    save()
  }

  /// Zeroes every task, leaving running ones running.
  public func resetAll() {
    let timestamp = now()
    for index in tasks.indices {
      tasks[index].seconds = 0
      if tasks[index].running {
        tasks[index].startedAt = timestamp
      }
    }
    save()
  }

  /// Removes a task and moves the selection to a sensible visible neighbor:
  /// the task that slid into its place, or the one before it when deleting
  /// the last row.
  public func delete(_ id: UUID) {
    guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
    let visibleIndex = visibleTasks.firstIndex(where: { $0.id == id })
    tasks.remove(at: index)

    if editingID == id {
      editingID = nil
      pausedEditingID = nil
    }
    if selectedID == id {
      let visible = visibleTasks
      if visible.isEmpty {
        selectedID = nil
      } else {
        selectedID = visible[min(visibleIndex ?? 0, visible.count - 1)].id
      }
    }
    save()
  }

  /// Adds a task with `title` in its sorted position without opening the
  /// editor — the path for callers that already know the title, such as the
  /// CLI. A blank title becomes "Empty", as everywhere else.
  @discardableResult
  public func add(title: String, start: Bool = false) -> UUID {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    var task = TrackedTask(title: trimmed.isEmpty ? "Empty" : trimmed)
    if start {
      task.running = true
      task.startedAt = now()
    }
    tasks.append(task)
    sortTasks()
    save()
    return task.id
  }

  /// Renames one task and re-sorts. Its timer is untouched, so a running task
  /// keeps every second it has counted.
  public func rename(_ id: UUID, to title: String) {
    guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    tasks[index].title = trimmed.isEmpty ? "Empty" : trimmed
    sortTasks()
    save()
  }

  /// Sets one task's time. A running task keeps running, counting up from
  /// the new value.
  public func setDuration(_ id: UUID, seconds: Int) {
    guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
    tasks[index].seconds = max(0, seconds)
    if tasks[index].running {
      tasks[index].startedAt = now()
    }
    save()
  }

  /// Replaces the task list with what persistence holds now — used when
  /// another process (the CLI) changed the file.
  ///
  /// An unreadable store changes nothing, so a half-written or hand-broken
  /// file is never loaded as "no tasks" and then saved over. Selection and an
  /// open editor survive when their task still exists; an editor on a task
  /// that was deleted elsewhere is closed.
  ///
  /// Returns true when the list actually changed.
  @discardableResult
  public func reload() -> Bool {
    guard var loaded = persistence.loadIfReadable() else { return false }
    loaded.sort(by: Self.titleOrder)
    guard loaded != tasks else { return false }

    if let editing = editingID, !loaded.contains(where: { $0.id == editing }) {
      editingID = nil
      pausedEditingID = nil
    }
    tasks = loaded
    if let selected = selectedID, !visibleTasks.contains(where: { $0.id == selected }) {
      retargetSelection()
    }
    return true
  }

  /// Applies the inline editor's fields and closes it.
  ///
  /// A duration that cannot be parsed leaves the stored time untouched, so a
  /// typo never silently destroys tracked hours — the title still applies.
  ///
  /// A task that was running when editing began resumes from the edited
  /// duration. A task that was already stopped remains stopped.
  ///
  /// The list re-sorts here, never while typing, so a renamed row only moves
  /// once the edit is applied. Selection is by id, so it follows the task.
  public func commitEdit(_ id: UUID, title: String, durationText: String) {
    guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }

    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    tasks[index].title = trimmed.isEmpty ? "Empty" : trimmed

    if let seconds = parseDuration(durationText) {
      tasks[index].seconds = seconds
    }

    let wasPausedForEditing = pausedEditingID == id
    if wasPausedForEditing {
      tasks[index].running = true
      tasks[index].startedAt = now()
    } else if tasks[index].running {
      // Keep this method safe for callers that commit without opening the
      // inline editor first.
      tasks[index].startedAt = now()
    }

    pausedEditingID = nil
    editingID = nil
    sortTasks()
    // A rename can take the selected task out of the current search results.
    if let selected = selectedID, !visibleTasks.contains(where: { $0.id == selected }) {
      retargetSelection()
    }
    save()
  }

  /// Closes the editor without applying anything.
  public func cancelEdit() {
    guard let id = editingID else { return }

    if pausedEditingID == id,
      let index = tasks.firstIndex(where: { $0.id == id })
    {
      tasks[index].running = true
      tasks[index].startedAt = now()
      pausedEditingID = nil
      save()
    } else {
      pausedEditingID = nil
    }

    editingID = nil
  }

  /// Opens the editor on a task.
  ///
  /// Editing temporarily pauses a running timer. Bank the elapsed time before
  /// replacing the row with the editor so the duration field starts at the
  /// exact value the user saw. The task resumes when the edit is committed or
  /// cancelled; any other running tasks continue normally.
  public func beginEdit(_ id: UUID) {
    guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }

    if editingID != nil, editingID != id {
      cancelEdit()
    }

    selectedID = id
    if tasks[index].running {
      tasks[index].seconds = elapsedSeconds(tasks[index], nowMs: now())
      tasks[index].running = false
      tasks[index].startedAt = 0
      pausedEditingID = id
    }
    openEditor(at: index)

    if pausedEditingID == id {
      save()
    }
  }

  /// Seeds the drafts from what the row shows. The task is stopped (or was
  /// just banked) by now, so its elapsed time is exactly its stored seconds.
  private func openEditor(at index: Int) {
    draftTitle = tasks[index].title
    draftDuration = formatDuration(elapsedSeconds(tasks[index], nowMs: now()))
    editingID = tasks[index].id
  }

  /// Moves the keyboard selection by `offset` rows of `visibleTasks`, clamped
  /// at both ends. With nothing visible selected, moving down lands on the
  /// first row and up on the last.
  public func moveSelection(by offset: Int) {
    let visible = visibleTasks
    guard !visible.isEmpty else { return }

    guard let current = selectedID, let index = visible.firstIndex(where: { $0.id == current }) else {
      selectedID = offset > 0 ? visible.first?.id : visible.last?.id
      return
    }
    let target = min(max(index + offset, 0), visible.count - 1)
    selectedID = visible[target].id
  }

  /// Selects the first visible task, or nothing when none are visible.
  public func selectFirst() {
    selectedID = visibleTasks.first?.id
  }

  /// Selects the last visible task, or nothing when none are visible.
  public func selectLast() {
    selectedID = visibleTasks.last?.id
  }

  /// Keeps the selection visible: a missing or hidden selection moves to the
  /// first visible task, or to nil when nothing matches.
  private func retargetSelection() {
    let visible = visibleTasks
    if let id = selectedID, visible.contains(where: { $0.id == id }) { return }
    selectedID = visible.first?.id
  }

  /// Orders tasks by title the way Finder orders file names: case-insensitive
  /// and numeric-aware, so "task 2" precedes "Task 10". Equal titles fall back
  /// to the id so the order is deterministic across launches.
  private func sortTasks() {
    tasks.sort(by: Self.titleOrder)
  }

  private static func titleOrder(_ lhs: TrackedTask, _ rhs: TrackedTask) -> Bool {
    switch lhs.title.localizedStandardCompare(rhs.title) {
    case .orderedAscending: true
    case .orderedDescending: false
    case .orderedSame: lhs.id.uuidString < rhs.id.uuidString
    }
  }

  private func save() {
    persistence.save(tasks)
  }
}
