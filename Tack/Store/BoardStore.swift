import Foundation
import Observation
import SwiftData
import os

/// Common shape shared by Board's and BoardList's ordered children so position
/// bookkeeping (renumbering/reordering) can be written once and reused for both.
private protocol PositionedEntity: AnyObject {
    var id: UUID { get }
    var position: Int { get set }
}

extension Board: PositionedEntity {}
extension BoardList: PositionedEntity {}
extension Card: PositionedEntity {}
extension ChecklistItem: PositionedEntity {}
extension Area: PositionedEntity {}

/// M-E: one staged checklist row of the card-detail sheet — a plain value the view stages and
/// `applyCardEdits` diffs against the persisted rows. `id` is the persisted `ChecklistItem.id`
/// when the draft mirrors an existing row; nil marks a row added in the sheet this session
/// (=> insert). Deliberately NOT Identifiable: two new rows both carry nil, so SwiftUI row
/// identity comes from the ForEach INDEX at the view site — stable, because v1 has no reorder UI.
struct ChecklistDraft: Equatable {
    var id: UUID?
    var text: String
    var isDone: Bool
}

extension ChecklistDraft {
    /// The card's persisted checklist as drafts, in position order — the seed for
    /// `CardDetailView`'s staged @State and the identity payload for call sites that don't edit
    /// the checklist (an identity array diffs to "no change").
    @MainActor
    static func drafts(of card: Card) -> [ChecklistDraft] {
        card.sortedChecklistItems.map { ChecklistDraft(id: $0.id, text: $0.text, isDone: $0.isDone) }
    }
}

/// The ONLY mutation surface for the Tack model graph. Every method performs its
/// writes, saves the context, and wraps itself in a single undo group so it is exactly
/// one user-facing undo step (see `withUndoGroup`).
@MainActor
@Observable
final class BoardStore {
    private let context: ModelContext
    private static let logger = Logger(subsystem: "com.tareqyaghmour.tack", category: "BoardStore")

    init(context: ModelContext) {
        self.context = context
        // We manage grouping boundaries explicitly per operation below; disable the
        // run-loop/event based auto-grouping so headless (non-NSApplication) contexts,
        // like unit tests, don't leave every registration in one never-closed group.
        context.undoManager?.groupsByEvent = false
    }

    // MARK: - Labels

    /// Idempotent: exactly 8 CardLabel rows exist after any number of calls. Called from
    /// `TackApp.init` BEFORE `RootView` wires the scene undo manager onto the context, so at seed
    /// time `context.undoManager` is nil — `withUndoGroup` runs the body ungrouped and the label
    /// inserts never land on the undo stack (a stray ⌘Z can't delete the palette).
    func ensureLabelsSeeded() {
        withUndoGroup("Seed Labels") {
            let existingColorNames = Set(fetchLabels().map(\.colorName))
            for color in LabelColor.allCases where !existingColorNames.contains(color.rawValue) {
                context.insert(CardLabel(colorName: color.rawValue))
            }
            save()
        }
    }

    // MARK: - Boards

    @discardableResult
    func createBoard(name: String, emoji: String?, about: String? = nil) -> Board {
        var createdBoard: Board!
        withUndoGroup("Create Board") {
            let nextPosition = (fetchBoards().map(\.position).max() ?? -1) + 1
            let board = Board(name: name, emoji: emoji, about: about, position: nextPosition)
            context.insert(board)
            for (index, listName) in ["To Do", "In Progress", "Done"].enumerated() {
                let list = BoardList(name: listName, position: index, board: board)
                context.insert(list)
            }
            save()
            createdBoard = board
        }
        return createdBoard
    }

    func renameBoard(_ board: Board, to name: String) {
        withUndoGroup("Rename Board") {
            board.name = name
            save()
        }
    }

    /// Commits the Edit Board sheet in one undo step ("Edit Board"), diffing each field —
    /// a whole-call no-op opens no undo group and does not save (mirrors applyCardEdits).
    func editBoard(_ board: Board, name: String, emoji: String?, about: String?) {
        guard board.name != name || board.emoji != emoji || board.about != about else { return }
        withUndoGroup("Edit Board") {
            if board.name != name { board.name = name }
            if board.emoji != emoji { board.emoji = emoji }
            if board.about != about { board.about = about }
            save()
        }
    }

    /// One undo step ("Change Theme"). Choosing a preset — call with `customHex: nil` — clears any
    /// stored custom hex outright. Committing a custom hex normalizes it to the canonical
    /// "RRGGBB" form (uppercase, no '#') via `HexColor.format`, regardless of the caller's
    /// casing/'#' presence, so `board.customThemeHex` and the UI's displayed/exposed value never
    /// drift apart. `themeName` is written exactly as passed — the UI keeps it "as-is" when only
    /// committing a custom hex by passing the board's current `themeName` back unchanged, so the
    /// preset a later "clear custom hex" action would fall back to is preserved. An
    /// invalid/unparsable `customHex` is treated as no custom color: the UI is expected to validate
    /// before calling (see `ThemeButton`), but the store itself never persists unparsable hex.
    func setTheme(_ board: Board, themeName: String, customHex: String?) {
        withUndoGroup("Change Theme") {
            board.themeName = themeName
            if let customHex, let parsed = HexColor.parse(customHex) {
                board.customThemeHex = HexColor.format(r: parsed.r, g: parsed.g, b: parsed.b)
            } else {
                board.customThemeHex = nil
            }
            save()
        }
    }

    /// Deletes the board with the undo manager DETACHED for the span of the delete, clearing the
    /// undo stack afterwards, so board deletion is NOT undoable — deliberately, and only for this
    /// operation.
    ///
    /// WHAT IS KNOWN (empirical, stated without a causal theory): deleting a Board entity from an
    /// ON-DISK context while an undo manager is attached fatally asserts inside SwiftData's undo
    /// snapshotting (EXC_BREAKPOINT; reproduced three times under --uitest with identical stacks
    /// through `deleteBoard → withUndoGroup` — crash reports Kanban-2026-07-06-092132 / 100952 /
    /// 101206.ips). This is NOT attributable to a two-level board→list→card cascade: the crashing
    /// repro deleted "Work", which had 3 lists and ZERO cards, whereas `deleteList` on a list that
    /// DOES contain cards — the same list→card cascade shape — runs green with the manager attached
    /// across the whole suite. The failure therefore tracks the on-disk Board delete itself, at the
    /// same populated depth that the list-delete case survives; the deeper cause is unproven.
    /// `groupsByEvent` true vs false makes no difference (the crash is in snapshot creation, not
    /// grouping), and in-memory unit stores never hit it — which is why the M1 suite stayed green
    /// while every real-app board delete died. `deleteList` and `deleteCard` WERE empirically green
    /// with the manager attached and originally kept their own undo-grouped form — until M-E added
    /// a third cascade level (ChecklistItem) and reproduced this exact crash class one level
    /// shallower (see `deleteCard`'s/`deleteList`'s own doc comments); both now use this method's
    /// detach-and-clear discipline too.
    ///
    /// The mitigation is shape-independent: detaching the manager prevents the crashing snapshot
    /// from being created at all. Clearing the stack afterwards is a safety requirement, not a
    /// convenience — earlier registered groups (board renames, card ops on this board) hold
    /// references to the now-deleted objects, and undoing them after the delete would mutate
    /// deleted rows. Losing undo history on a board delete is acceptable UX — the operation is
    /// already confirmation-gated in SidebarView, and the PRD's undo story centres on card
    /// operations, most of which remain fully undoable (edit, move, label toggle, due date) —
    /// card delete itself joined this detach-and-clear discipline since M-E (see `deleteCard`).
    func deleteBoard(_ board: Board) {
        let held = context.undoManager
        context.undoManager = nil
        // Defer the reattach + stack-clear so the manager is ALWAYS restored, even if a future edit
        // adds an early return or a throwing call between here and the end — never leave the
        // context's undo manager detached past this method.
        defer {
            context.undoManager = held
            held?.removeAllActions()
        }
        context.delete(board)
        save()
    }

    /// Pure — case-insensitive substring match on name; empty query returns all boards.
    static func filterBoards(_ boards: [Board], query: String) -> [Board] {
        guard !query.isEmpty else { return boards }
        return boards.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    /// B-06 + M-F: reorders boards within ONE sidebar section — `area` nil = the ungrouped
    /// section. `source`/`destination` are SwiftUI `.onMove` offsets INTO THAT SECTION's rows
    /// (the position-sorted members), passed straight through by `SidebarView` — the index
    /// convention still lives in exactly one place (`Reordering.movedWithinSubset`), nowhere in
    /// the view. Renumbers ALL boards to a contiguous global 0..<n (self-healing any gaps left
    /// by `deleteBoard`, as before); non-members keep their exact slots. Identity moves return
    /// BEFORE opening an undo group, so "drop it back where it was" never eats a ⌘Z step.
    /// `in:` is deliberately NOT defaulted — a defaulted nil would silently reinterpret a
    /// flat-offset call as "the ungrouped section"; every call site states its section.
    func moveBoards(fromOffsets source: IndexSet, toOffset destination: Int, in area: Area?) {
        let boards = fetchBoards().sorted { $0.position < $1.position }
        let ids = boards.map(\.id)
        let sectionIDs = Set(boards.filter { $0.area?.id == area?.id }.map(\.id))
        let newOrder = Reordering.movedWithinSubset(ids, subset: sectionIDs,
                                                    fromOffsets: source, toOffset: destination)
        guard newOrder != ids else { return }
        withUndoGroup("Move Board") {
            applyPositions(newOrder, to: boards)
            save()
        }
    }

    // MARK: - Areas (M-F)

    /// M-F: find-or-CREATE an area by its EXACT whitespace-trimmed name (case-sensitive — the
    /// ONE merge key shared with import's area merge and AreaNameSheet's rename gate; exact
    /// match is the CardLabel attach-by-name precedent, and a locale-sensitive comparison would
    /// make merges machine-dependent). A matching existing area is reused — so duplicate area
    /// names are impossible via any path, and "New Area…" with an existing name simply moves
    /// the board there. On create, `board` (when non-nil) joins the area in the SAME "New Area"
    /// undo step, so the context menu's New Area… gesture costs one ⌘Z. Returns nil only for a
    /// whitespace-only name (the sheet disables Save; this is the store backstop).
    /// M-F spike verdict GREEN (AreaUndoOnDiskTests, 3/3 on-disk runs): undo/redo of this
    /// relationship write is integrity-safe — the suite stays in the repo as the regression
    /// sentinel for exactly this claim. M-F FINAL-REVIEW EXTENSION (2026-07-09): the original
    /// spike's leg C only ever moved an UNGROUPED board into a new area (a single-collection
    /// write); the user-reachable "Move to Area ▸ New Area…" on an ALREADY-GROUPED board is the
    /// two-inverse-collection shape one level up (the moveCard/leg-B hazard: the source area's
    /// `boards` AND the new area's `boards` both rewritten in one group). Re-probed with
    /// `createAreaMovingGroupedBoardUndoRedoIntegrity` — 3/3 on-disk runs GREEN
    /// (`.build/mf-final-legC2-{1,2,3}.log`): no fallback needed, this method keeps its single
    /// `withUndoGroup` form for both shapes, and the sentinel now covers both.
    @discardableResult
    func createArea(named name: String, moving board: Board?) -> Area? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let existing = fetchAreas().first(where: { $0.name == trimmed }) {
            if let board { setArea(board, to: existing) }
            return existing
        }
        var created: Area!
        withUndoGroup("New Area") {
            let position = (fetchAreas().map(\.position).max() ?? -1) + 1
            let area = Area(name: trimmed, position: position)
            context.insert(area)
            if let board { board.area = area }
            save()
            created = area
        }
        return created
    }

    /// M-F: moves a board between areas (nil = ungrouped). Rewrites ONLY `board.area` — the
    /// global `Board.position` is untouched (design (b)): the row renders under a different
    /// header, the total order of boards is unchanged, so ⌘1–⌘9 / SelectionRestore /
    /// NextBoardSelection never notice. One undo step; a same-area call is a whole-call no-op
    /// (opens no group, does not save).
    func setArea(_ board: Board, to area: Area?) {
        guard board.area?.id != area?.id else { return }
        // M-F spike leg B RED (AreaUndoOnDiskTests, ledger in
        // docs/superpowers/plans/2026-07-09-areas.md): SwiftData's automatic registration cannot
        // undo/redo this two-inverse-collection reassignment — setAreaBetweenAreasUndoRedoIntegrity
        // (area→area) passed 3/3, but setAreaIntoAreaFromUngroupedUndoRedo (nil→area, area→nil)
        // failed 0/3, no crash: undoing gamma's nil→home move wiped Home's ENTIRE sortedBoards
        // (alpha AND beta, neither of which the operation touched) instead of just releasing
        // gamma (AreaUndoOnDiskTests.swift:119:9, :121:9) — the same silent membership loss as
        // leg A, one relationship-collection lighter. Per protocol a leg is GREEN only when ALL
        // its tests pass 3/3, so leg B is judged RED as a whole. This is the exact moveCard
        // cross-list finding one level up, so this is moveCard's mitigation verbatim: automatic
        // registration disabled for the span of the mutation, an explicit total inverse pair
        // registered instead (registerUndoable re-registers with roles swapped, which is what
        // makes redo and every later cycle work).
        let previous = board.area
        context.undoManager?.disableUndoRegistration()
        board.area = area
        save()
        context.undoManager?.enableUndoRegistration()

        registerUndoable(name: area == nil ? "Remove from Area" : "Move to Area", undo: { [weak self] in
            guard let self else { return }
            self.context.undoManager?.disableUndoRegistration()
            board.area = previous
            self.save()
            self.context.undoManager?.enableUndoRegistration()
        }, redo: { [weak self] in
            guard let self else { return }
            self.context.undoManager?.disableUndoRegistration()
            board.area = area
            self.save()
            self.context.undoManager?.enableUndoRegistration()
        })
    }

    /// M-F: deletes the area; `.nullify` releases its boards to ungrouped — boards are NEVER
    /// deleted and their global positions are untouched. NOT undoable — the M-F spike
    /// (AreaUndoOnDiskTests leg A, ledger in `docs/superpowers/plans/2026-07-09-areas.md`) showed
    /// SwiftData's undo of the N-board release violating integrity on-disk, 0/3 runs passing, no
    /// crash: `undo()` correctly restored the Area ROW (`fetchCount == 1`,
    /// `persistentModelID == homePID`) but silently dropped the `.nullify` inverse's MEMBERSHIP —
    /// `restored.sortedBoards` came back `[]` instead of `[alphaPID, betaPID]`
    /// (`AreaUndoOnDiskTests.swift:154:9`, and again after a redo→undo cycle at `:166:9`) — the
    /// exact silent-drop shape one level up from the import spike's dropped third-level inserts.
    /// Mitigation is deleteBoard's shape-independent detach-and-clear: manager detached for the
    /// span, stack cleared in the defer (earlier groups reference the deleted row). The FOURTH
    /// delete under this discipline — don't "fix" it by restoring withUndoGroup.
    func deleteArea(_ area: Area) {
        let held = context.undoManager
        context.undoManager = nil
        defer {
            context.undoManager = held
            held?.removeAllActions()
        }
        context.delete(area)
        save()
    }

    /// M-F: renames an area in one undo step, trimming to the merge key. A no-change rename
    /// opens no group and does not save (the editBoard discipline). Name-collision prevention
    /// is the SHEET's job (AreaNameSheet disables Save on an exact-match collision) — the store
    /// trusts its caller here, exactly like renameBoard.
    func renameArea(_ area: Area, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, area.name != trimmed else { return }
        withUndoGroup("Rename Area") {
            area.name = trimmed
            save()
        }
    }

    /// M-F: toggles an area's collapsed display state — the `setCollapsed(list)` precedent:
    /// one undo step named for the direction, a pure display flag, never touches positions.
    /// Also the write path of RootView's auto-expand (design (c)) — the no-op guard is what
    /// makes every selection change onto an already-visible board free.
    func setAreaCollapsed(_ area: Area, _ collapsed: Bool) {
        guard area.isCollapsed != collapsed else { return }
        withUndoGroup(collapsed ? "Collapse Area" : "Expand Area") {
            area.isCollapsed = collapsed
            save()
        }
    }

    // MARK: - Lists

    @discardableResult
    func addList(to board: Board, name: String) -> BoardList {
        var createdList: BoardList!
        withUndoGroup("Add List") {
            let position = board.lists.count
            let list = BoardList(name: name, position: position, board: board)
            context.insert(list)
            save()
            createdList = list
        }
        return createdList
    }

    func renameList(_ list: BoardList, to name: String) {
        withUndoGroup("Rename List") {
            list.name = name
            save()
        }
    }

    /// Renumbers survivors to 0..<n. NOT undoable since M-E — the checklist spike
    /// (ChecklistUndoOnDiskTests, Task 0 ledger in the M-E plan) showed SwiftData's undo of this
    /// delete's now-three-level cascade (list → card → checklist items) violating integrity
    /// on-disk: `SwiftData/ModelSnapshot.swift:46: Fatal error: Unexpected backing data for
    /// snapshot creation` (`Tack.Card`/`Tack.ChecklistItem`), fired inside `withUndoGroup` itself,
    /// 3/3 runs, before `undo()` was ever called. Mitigation is deleteBoard's shape-independent
    /// detach-and-clear, verbatim: manager detached for the span (the crashing registration is
    /// never created), stack cleared in the defer (earlier groups reference the deleted rows —
    /// undoing them post-delete would mutate dead objects). PRD L-02/U-01 amended accordingly.
    /// Don't "fix" this by restoring withUndoGroup.
    func deleteList(_ list: BoardList) {
        let held = context.undoManager
        context.undoManager = nil
        defer {
            context.undoManager = held
            held?.removeAllActions()
        }
        // Compute survivors BEFORE deleting: `board.lists` does not drop the
        // deleted object until the context is saved, so reading it afterwards
        // would renumber against a stale (still-includes-the-deleted-list) array.
        let survivors = list.board?.sortedLists.filter { $0.id != list.id } ?? []
        context.delete(list)
        renumber(survivors)
        save()
    }

    /// Reorders `list` within its board so it ends up at `index`; renumbers all
    /// siblings to a contiguous 0..<n.
    func moveList(_ list: BoardList, to index: Int) {
        guard let board = list.board else { return }
        withUndoGroup("Move List") {
            let siblings = board.sortedLists
            let ids = siblings.map(\.id)
            guard let fromIndex = ids.firstIndex(of: list.id) else { return }
            let newOrder = Reordering.movedWithin(ids, from: fromIndex, to: index)
            applyPositions(newOrder, to: siblings)
            save()
        }
    }

    /// Toggles a list's collapsed display state (M9): one undo step, named for the direction
    /// ("Collapse List" / "Expand List"). Purely a display flag on the list itself — touches
    /// neither its own position nor any sibling's, so collapsing/expanding never reshuffles order.
    func setCollapsed(_ list: BoardList, _ collapsed: Bool) {
        guard list.isCollapsed != collapsed else { return }
        withUndoGroup(collapsed ? "Collapse List" : "Expand List") {
            list.isCollapsed = collapsed
            save()
        }
    }

    // MARK: - Cards

    @discardableResult
    func addCard(to list: BoardList, title: String) -> Card {
        var createdCard: Card!
        withUndoGroup("Add Card") {
            let position = list.cards.count
            let card = Card(title: title, position: position, list: list)
            context.insert(card)
            save()
            createdCard = card
        }
        return createdCard
    }

    func updateTitle(_ card: Card, _ title: String) {
        withUndoGroup("Rename Card") {
            card.title = title
            card.updatedAt = .now
            save()
        }
    }

    /// Renumbers survivors to 0..<n. NOT undoable since M-E — the checklist spike
    /// (ChecklistUndoOnDiskTests, Task 0 ledger in the M-E plan) showed SwiftData's undo of this
    /// delete's now-three-level cascade (card → checklist items) violating integrity on-disk:
    /// `SwiftData/ModelSnapshot.swift:46: Fatal error: Unexpected backing data for snapshot
    /// creation` (`Tack.ChecklistItem`), fired inside `withUndoGroup` itself, 3/3 runs, before
    /// `undo()` was ever called. Mitigation is deleteBoard's shape-independent detach-and-clear,
    /// verbatim: manager detached for the span (the crashing registration is never created),
    /// stack cleared in the defer (earlier groups reference the deleted rows — undoing them
    /// post-delete would mutate dead objects). PRD C-05/U-01 amended accordingly. Don't "fix"
    /// this by restoring withUndoGroup.
    func deleteCard(_ card: Card) {
        let held = context.undoManager
        context.undoManager = nil
        defer {
            context.undoManager = held
            held?.removeAllActions()
        }
        // Compute survivors BEFORE deleting: `list.cards` does not drop the deleted object
        // until the context is saved (unchanged from the undoable-era comment).
        let survivors = card.list?.sortedCards.filter { $0.id != card.id } ?? []
        context.delete(card)
        renumber(survivors)
        save()
    }

    /// Works for same-list reorder AND cross-list move; renumbers all affected
    /// positions contiguously. Purely positional — does NOT bump `updatedAt`.
    func moveCard(_ card: Card, to destination: BoardList, at index: Int) {
        guard let source = card.list else { return }

        if source.id == destination.id {
            withUndoGroup("Move Card") {
                let siblings = source.sortedCards
                let ids = siblings.map(\.id)
                guard let fromIndex = ids.firstIndex(of: card.id) else { return }
                let newOrder = Reordering.movedWithin(ids, from: fromIndex, to: index)
                applyPositions(newOrder, to: siblings)
                save()
            }
            return
        }

        // Cross-list move: reassigns Card.list AND rewrites positions in TWO
        // relationship collections at once. SwiftData's automatic undo registration
        // was empirically found to correctly UNDO this shape of change but to break
        // REDO (both lists end up empty) — see report for repro. Fall back to an
        // explicit, manually-registered inverse for this operation, with automatic
        // registration disabled for the span of the manual mutations so the two
        // mechanisms don't double-register the same change.
        let beforeSourceIDs = source.sortedCards.map(\.id) // includes card.id

        context.undoManager?.disableUndoRegistration()
        applyCrossListCardMove(card: card, from: source, to: destination, at: index)
        context.undoManager?.enableUndoRegistration()

        registerUndoable(name: "Move Card", undo: { [weak self] in
            guard let self else { return }
            self.context.undoManager?.disableUndoRegistration()
            let remainingDest = destination.sortedCards.filter { $0.id != card.id }
            card.list = source
            self.renumber(remainingDest)
            let restoredSource = source.sortedCards.filter { $0.id != card.id } + [card]
            self.applyPositions(beforeSourceIDs, to: restoredSource)
            self.save()
            self.context.undoManager?.enableUndoRegistration()
        }, redo: { [weak self] in
            guard let self else { return }
            self.context.undoManager?.disableUndoRegistration()
            self.applyCrossListCardMove(card: card, from: source, to: destination, at: index)
            self.context.undoManager?.enableUndoRegistration()
        })
    }

    private func applyCrossListCardMove(card: Card, from source: BoardList, to destination: BoardList, at index: Int) {
        let remainingSource = source.sortedCards.filter { $0.id != card.id }
        let destSiblings = destination.sortedCards.filter { $0.id != card.id }
        let destIDs = destSiblings.map(\.id)
        let newDestOrder = Reordering.inserted(card.id, into: destIDs, at: index)

        card.list = destination
        renumber(remainingSource)
        applyPositions(newDestOrder, to: destSiblings + [card])
        save()
    }

    // MARK: - Labels on cards

    func toggleLabel(_ color: LabelColor, on card: Card) {
        withUndoGroup("Toggle Label") {
            guard let label = fetchLabels().first(where: { $0.colorName == color.rawValue }) else { return }
            if let index = card.labels.firstIndex(where: { $0.colorName == color.rawValue }) {
                card.labels.remove(at: index)
            } else {
                card.labels.append(label)
            }
            card.updatedAt = .now
            save()
        }
    }

    /// One undo step ("Set Due Date"). Date-only calls (the defaults — every pre-M-B call site)
    /// normalize to local start-of-day with `includesTime` false, exactly as before. Timed calls
    /// (M-B) store the raw wall-clock `date` with `includesTime` true. `durationMinutes` is kept
    /// only when the call is timed AND the value is positive — nil otherwise, so a date-only card
    /// can never carry a stray duration and a zero/negative slot is never persisted.
    ///
    /// M-D: a call whose NORMALIZED (dueDate, includesTime, durationMinutes) trio already matches
    /// the card opens no undo group, does not save, and does not bump `updatedAt` (the
    /// `editBoard`/`applyCardEdits` discipline) — without this, dropping a calendar chip on its
    /// own day would register a junk undo step that makes the next ⌘Z a silent no-op.
    func setDueDate(_ date: Date?, on card: Card, includesTime: Bool = false, durationMinutes: Int? = nil) {
        let normalizedIncludesTime = date != nil && includesTime
        let normalizedDueDate = date.map { normalizedIncludesTime ? $0 : Calendar.current.startOfDay(for: $0) }
        let normalizedDuration = (normalizedIncludesTime && (durationMinutes ?? 0) > 0) ? durationMinutes : nil

        guard normalizedDueDate != card.dueDate
                || normalizedIncludesTime != card.includesTime
                || normalizedDuration != card.durationMinutes else { return }

        withUndoGroup("Set Due Date") {
            card.dueDate = normalizedDueDate
            card.includesTime = normalizedIncludesTime
            card.durationMinutes = normalizedDuration
            card.updatedAt = .now
            save()
        }
    }

    /// Commits every staged field of the M6 card-detail sheet as ONE undo group ("Edit Card"), so a
    /// single ⌘Z reverses title/details/labels/dueDate/time together. Applies only the fields that
    /// actually changed (labels are diffed against the card's current set; untouched labels aren't
    /// re-written) and bumps `updatedAt` only if something changed — a call where every argument
    /// already matches the card's current state registers no undo step at all. `title` is trimmed;
    /// an empty/whitespace-only result is a no-op for the title specifically (the existing title is
    /// kept) rather than clearing it — other changed fields in the same call still apply and still
    /// bump `updatedAt`. `dueDate` is normalized exactly like `setDueDate`: local start-of-day when
    /// `includesTime` is false, the raw wall-clock value when true; `durationMinutes` survives only
    /// on a timed edit with a positive value. `includesTime`/`durationMinutes` are deliberately
    /// NOT defaulted — a defaulted `includesTime: false` here would let any unrelated edit (a title
    /// rename committed through the sheet) silently wipe a card's time slot, so every call site
    /// must state its time semantics explicitly.
    ///
    /// M-E: `checklist` is the sheet's staged Action Items, diffed against the persisted rows
    /// inside the SAME "Edit Card" group (id-matched → in-place update; missing ids → deletes;
    /// nil ids → inserts; positions renumbered 0..<n in draft order — insertion order IS the
    /// order, v1 has no reorder UI). Whitespace-only drafts are dropped here, the save-time
    /// backstop (the labels-filter posture: drop invalid, pass kept text through verbatim).
    /// Deliberately NOT defaulted, same reason as `includesTime`: a defaulted `[]` means
    /// "delete every item" under diff semantics, so any unrelated call site would silently
    /// wipe the card's checklist.
    func applyCardEdits(_ card: Card, title: String, details: String?, labels: Set<LabelColor>,
                        dueDate: Date?, includesTime: Bool, durationMinutes: Int?,
                        checklist: [ChecklistDraft]) {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let newTitle = trimmedTitle.isEmpty ? card.title : trimmedTitle
        let normalizedIncludesTime = dueDate != nil && includesTime
        let normalizedDueDate = includesTime ? dueDate : dueDate.map { Calendar.current.startOfDay(for: $0) }
        let normalizedDuration = (normalizedIncludesTime && (durationMinutes ?? 0) > 0) ? durationMinutes : nil
        let currentLabelColors = Set(card.labels.compactMap { LabelColor(rawValue: $0.colorName) })
        let labelsToAdd = labels.subtracting(currentLabelColors)
        let labelsToRemove = currentLabelColors.subtracting(labels)

        let titleChanged = newTitle != card.title
        let detailsChanged = details != card.details
        let dueDateChanged = normalizedDueDate != card.dueDate
        let timeChanged = normalizedIncludesTime != card.includesTime || normalizedDuration != card.durationMinutes
        let labelsChanged = !labelsToAdd.isEmpty || !labelsToRemove.isEmpty
        let keptDrafts = checklist.filter {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let checklistChanged = keptDrafts != ChecklistDraft.drafts(of: card)

        guard titleChanged || detailsChanged || dueDateChanged || timeChanged || labelsChanged
                || checklistChanged else { return }

        withUndoGroup("Edit Card") {
            if titleChanged { card.title = newTitle }
            if detailsChanged { card.details = details }
            if dueDateChanged || timeChanged {
                // The dueDate family (date + flag + duration) writes as one unit: a pure time
                // toggle must also settle the date's normalization, and vice versa.
                card.dueDate = normalizedDueDate
                card.includesTime = normalizedIncludesTime
                card.durationMinutes = normalizedDuration
            }
            if labelsChanged {
                let labelsByColorName = Dictionary(uniqueKeysWithValues: fetchLabels().map { ($0.colorName, $0) })
                for color in labelsToAdd {
                    if let label = labelsByColorName[color.rawValue] {
                        card.labels.append(label)
                    }
                }
                for color in labelsToRemove {
                    if let index = card.labels.firstIndex(where: { $0.colorName == color.rawValue }) {
                        card.labels.remove(at: index)
                    }
                }
            }
            if checklistChanged {
                let existingByID = Dictionary(uniqueKeysWithValues: card.sortedChecklistItems.map { ($0.id, $0) })
                let keptIDs = Set(keptDrafts.compactMap(\.id))
                // Deletes are computed from the PRE-delete array (the deleteCard survivors
                // precedent: relationship arrays don't drop deleted objects until save).
                for item in card.sortedChecklistItems where !keptIDs.contains(item.id) {
                    context.delete(item)
                }
                var finalItems: [ChecklistItem] = []
                for draft in keptDrafts {
                    if let id = draft.id, let item = existingByID[id] {
                        if item.text != draft.text { item.text = draft.text }
                        if item.isDone != draft.isDone { item.isDone = draft.isDone }
                        finalItems.append(item)
                    } else {
                        // nil id (a sheet-added row) — or an id that no longer resolves (can't
                        // happen single-user, but total behavior beats a trap): insert fresh.
                        let item = ChecklistItem(text: draft.text, isDone: draft.isDone,
                                                 position: finalItems.count, card: card)
                        context.insert(item)
                        finalItems.append(item)
                    }
                }
                renumber(finalItems) // contiguous 0..<n in draft order — the shared invariant
            }
            card.updatedAt = .now
            save()
        }
    }

    // MARK: - Import (E-02)

    /// Append-mode import: materializes every board in `envelope` AFTER the existing boards.
    /// Single-save atomic: all inserts, then exactly one save; on save failure the context is
    /// rolled back and the error is wrapped as `ImportError.saveFailed` — nothing was persisted,
    /// existing boards are unchanged.
    ///
    /// M-F: envelope areas merge by exact name into the EXISTING areas — see `materialize`.
    ///
    /// Append import is NOT undoable — the spike gate failed: SwiftData's automatic undo
    /// registration deterministically drops 3rd-level Card inserts on redo of a multi-board
    /// graph (in-memory, 3/3 runs; see `ImportUndoOnDiskTests` and the spec's Spike outcome
    /// block). The detach discipline and stack clear mirror `deleteBoard`: the manager is
    /// detached for the span of the operation so nothing registers, and the stack is cleared
    /// afterwards because earlier groups may reference state the import's save has since
    /// invalidated.
    ///
    /// An empty envelope returns early — before detaching, before any save — mirroring
    /// `moveBoards`' identity no-op, so an empty Add never clears the undo stack.
    ///
    /// `envelope` is expected to be sanitized (`ExportDocument.decodeForImport`); `materialize`
    /// still guards unknown label names by skipping them. `importedAt` is injectable for
    /// deterministic tests; production passes `.now`.
    @discardableResult
    func importBoards(_ envelope: ExportEnvelope, importedAt: Date = .now) throws -> [Board] {
        guard !envelope.boards.isEmpty else { return [] }
        // SPIKE FAILED (see ImportUndoOnDiskTests + spec Testing outcome): multi-board-graph undo
        // is unsafe on-disk. Import is NOT undoable — deleteBoard's detach discipline.
        let held = context.undoManager
        context.undoManager = nil
        defer {
            context.undoManager = held
            held?.removeAllActions()
        }
        let basePosition = (fetchBoards().map(\.position).max() ?? -1) + 1
        let imported = materialize(envelope, basePosition: basePosition, importedAt: importedAt,
                                   existingAreas: fetchAreas())
        do {
            try context.save()
        } catch {
            context.rollback()
            throw ImportError.saveFailed(detail: error.localizedDescription)
        }
        return imported
    }

    /// Replace-mode import: deletes EVERY existing board, then materializes the envelope from
    /// position 0. ALWAYS non-undoable — `deleteBoard`'s detach discipline verbatim (see that
    /// method's evidence for why an on-disk Board delete with an attached manager fatally
    /// asserts): manager detached for the whole delete + materialize + save span, reattached +
    /// stack cleared in a defer (prior undo groups reference the deleted boards). Delete and
    /// insert share the ONE save, so a failed replace can never leave deleted-but-not-replaced
    /// data (rollback revives the unsaved deletes).
    ///
    /// Guards `.emptyReplace` as the store-level backstop behind the dialog's omitted Replace
    /// button: a zero-board envelope must never be able to wipe the store.
    ///
    /// M-F: restore-the-backup-EXACTLY also means every existing Area dies here — no empty group
    /// survives a restore the backup never contained.
    @discardableResult
    func replaceAllBoards(with envelope: ExportEnvelope, importedAt: Date = .now) throws -> [Board] {
        guard !envelope.boards.isEmpty else { throw ImportError.emptyReplace }

        let held = context.undoManager
        context.undoManager = nil
        defer {
            context.undoManager = held
            held?.removeAllActions()
        }

        for board in fetchBoards() {
            context.delete(board)
        }
        // M-F: Replace All's contract is restore-the-backup-EXACTLY — deleting boards only would
        // strand every existing area as an empty group the backup never contained. Areas die in
        // the same detached span and the same single save (rollback revives both).
        for area in fetchAreas() {
            context.delete(area)
        }
        let imported = materialize(envelope, basePosition: 0, importedAt: importedAt, existingAreas: [])
        do {
            try context.save()
        } catch {
            context.rollback()
            throw ImportError.saveFailed(detail: error.localizedDescription)
        }
        return imported
    }

    /// Direct memberwise materialization of an import envelope. Fresh UUIDs (the format carries
    /// none); board positions `basePosition + arrayIndex`; list/card/checklist positions from
    /// array enumeration — DTO position fields are dead by construction (never read, so hand-edited
    /// duplicates/gaps can't corrupt ordering). `BoardList.createdAt` is synthesized from
    /// `importedAt` (absent from the format). Labels attach by FETCHING the existing unique
    /// palette rows into a dictionary and appending those rows — never inserting `CardLabel`
    /// (unique `colorName`; palette invariant = exactly 8 rows); a missing row is skipped, never
    /// created, mirroring `toggleLabel`'s guard. Deliberately NOT `createBoard` (which injects
    /// three default lists). Performs NO save — callers own the single-save transaction.
    private func materialize(_ envelope: ExportEnvelope, basePosition: Int, importedAt: Date,
                             existingAreas: [Area]) -> [Board] {
        let allLabels = fetchLabels()
        let labelsByColorName = Dictionary(uniqueKeysWithValues: allLabels.map { ($0.colorName, $0) })

        // M-F: area find-or-CREATE by exact trimmed name — the CardLabel merge dictionary shape
        // with the OPPOSITE missing-row policy (labels are a closed 8-row palette: a miss skips;
        // areas are open user data: a miss creates). An EXISTING area is reused as-is — its
        // LOCAL isCollapsed wins (importing a backup must not fold/unfold the sidebar you're
        // looking at); a CREATED area takes the envelope's flag and appends after the existing
        // max position, envelope order. `existingAreas` comes from the CALLER, never fetched
        // here: replaceAllBoards passes [] after deleting every area — a mid-span fetch could
        // resurface pending-deleted rows and attach boards to a dying area.
        // Tolerant (not `uniqueKeysWithValues:`) on purpose: unlike `CardLabel.colorName`,
        // `Area.name` carries NO schema-level `@Attribute(.unique)` — uniqueness today is only a
        // convention across two independently-written creation sites (`createArea`'s
        // find-or-create and `resolveArea` below), and it's a convention the rename surface can
        // break. A same-named duplicate must not fatal-crash the import; first-wins matches the
        // sanitizer's own dedupe-keep-first posture.
        var areasByName = Dictionary(existingAreas.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        var nextAreaPosition = (existingAreas.map(\.position).max() ?? -1) + 1
        func resolveArea(named name: String, isCollapsed: Bool) -> Area {
            if let existing = areasByName[name] { return existing }
            let area = Area(name: name, position: nextAreaPosition, isCollapsed: isCollapsed)
            nextAreaPosition += 1
            context.insert(area)
            areasByName[name] = area
            return area
        }
        for exportArea in envelope.areas ?? [] {
            _ = resolveArea(named: exportArea.name, isCollapsed: exportArea.isCollapsed)
        }

        return envelope.boards.enumerated().map { boardIndex, exportBoard in
            let board = Board(
                name: exportBoard.name,
                emoji: exportBoard.emoji,
                about: exportBoard.about,
                position: basePosition + boardIndex,
                themeName: exportBoard.themeName,
                customThemeHex: exportBoard.customThemeHex,
                createdAt: exportBoard.createdAt
            )
            context.insert(board)
            if let areaName = exportBoard.area {
                // Dangling refs (sanitizer keeps them) create too — expanded by default.
                board.area = resolveArea(named: areaName, isCollapsed: false)
            }
            for (listIndex, exportList) in exportBoard.lists.enumerated() {
                let list = BoardList(
                    name: exportList.name,
                    position: listIndex,
                    isCollapsed: exportList.isCollapsed,
                    createdAt: importedAt,
                    board: board
                )
                context.insert(list)
                for (cardIndex, exportCard) in exportList.cards.enumerated() {
                    let card = Card(
                        title: exportCard.title,
                        details: exportCard.details,
                        position: cardIndex,
                        dueDate: exportCard.dueDate,
                        includesTime: exportCard.includesTime,
                        durationMinutes: exportCard.durationMinutes,
                        createdAt: exportCard.createdAt,
                        updatedAt: exportCard.updatedAt,
                        list: list
                    )
                    context.insert(card)
                    for labelColorName in exportCard.labels {
                        if let label = labelsByColorName[labelColorName] {
                            card.labels.append(label)
                        }
                    }
                    for (itemIndex, exportItem) in (exportCard.checklist ?? []).enumerated() {
                        context.insert(ChecklistItem(text: exportItem.text, isDone: exportItem.isDone,
                                                     position: itemIndex, card: card))
                    }
                }
            }
            return board
        }
    }

    // MARK: - Position bookkeeping

    private func renumber<T: PositionedEntity>(_ items: [T]) {
        for (index, item) in items.enumerated() {
            item.position = index
        }
    }

    private func applyPositions<T: PositionedEntity>(_ orderedIDs: [UUID], to items: [T]) {
        let itemsByID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        for (position, id) in orderedIDs.enumerated() {
            itemsByID[id]?.position = position
        }
    }

    // MARK: - Undo grouping

    /// Wraps `body` in a single undo group so, however many individual model edits it
    /// makes, the whole operation is exactly one user-facing undo/redo step.
    private func withUndoGroup(_ name: String, _ body: () -> Void) {
        guard let undoManager = context.undoManager else {
            body()
            return
        }
        undoManager.beginUndoGrouping()
        body()
        undoManager.setActionName(name)
        undoManager.endUndoGrouping()
    }

    /// Explicit registerUndo fallback (see moveCard) for operations where SwiftData's
    /// automatic registration doesn't correctly support redo. `undo` and `redo` must each
    /// be total, idempotent-from-captured-state closures (not relying on relationship
    /// array timing) — see `applyCrossListCardMove` for the pattern.
    ///
    /// Uses the standard recursive-registration idiom: invoking `undo` inside the
    /// registered handler, then immediately re-registering with the roles swapped, is
    /// what makes `redo` (and subsequent undo/redo cycles, indefinitely) work — UndoManager
    /// automatically routes registrations made while it is undoing onto the redo stack.
    private func registerUndoable(name: String, undo: @escaping () -> Void, redo: @escaping () -> Void) {
        guard let undoManager = context.undoManager else { return }
        // NSUndoManager requires an open group when registering ("must begin a group
        // before registering undo" is thrown otherwise). Event-based auto-grouping
        // (groupsByEvent) never fires in a headless test host, so open one explicitly.
        // EXCEPT while the manager is undoing/redoing: it provides its own implicit
        // group there and re-registration without one is the documented redo mechanism.
        let needsExplicitGroup = !undoManager.isUndoing && !undoManager.isRedoing
        if needsExplicitGroup { undoManager.beginUndoGrouping() }
        undoManager.registerUndo(withTarget: self) { target in
            undo()
            target.registerUndoable(name: name, undo: redo, redo: undo)
        }
        undoManager.setActionName(name)
        if needsExplicitGroup { undoManager.endUndoGrouping() }
    }

    // MARK: - Fetch helpers

    private func fetchBoards() -> [Board] {
        (try? context.fetch(FetchDescriptor<Board>())) ?? []
    }

    private func fetchLabels() -> [CardLabel] {
        (try? context.fetch(FetchDescriptor<CardLabel>())) ?? []
    }

    private func fetchAreas() -> [Area] {
        (try? context.fetch(FetchDescriptor<Area>())) ?? []
    }

    /// Test-support read (AreaUndoOnDiskTests + BoardStoreAreaTests): the private fetch, exposed
    /// read-only. Views use @Query; only tests need a store-side fetch.
    func fetchAreasForTesting() -> [Area] { fetchAreas() }

    private func save() {
        do {
            try context.save()
        } catch {
            // No user-facing error channel yet (roadmap: surface save failures in-app). Log so a
            // failed persist isn't swallowed silently — the previous `try?` discarded it outright.
            Self.logger.error("Model context save failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
