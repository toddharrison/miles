# 0023. Confirmation by what can be lost: small undoable actions apply at once, with Undo

- Status: accepted 2026-11-30
- Date: 2026-11-30
- Amends: [0007](0007-duplicate-detection-and-resolution.md) (user actions on unmanaged roots are "previewed"), [0018](0018-rotate-images-on-disk.md) (rotation is previewed first) and [0020](0020-trash-from-duplicate-compare-and-errors.md) (trashing is previewed in every case). [0004](0004-managed-root-operations.md) already asks for a preview only before bulk runs and is unchanged.
- Spec: UI-1 and UI-2 in [SPEC.md](../SPEC.md), agreed 2026-11-25

## Context

Every action that changes a file opens the shared preview sheet, waits for Apply, then shows a result that needs Done. For rotating one image or trashing one file the user is looking at, that is three steps for a decision already made, and in a session of small fixes it trains the user to click through sheets without reading them, which defeats the sheet. The preview exists so nothing changes that the user did not mean. Its value is highest when the action is large, partly skipped or hard to take back, and lowest when it is small, complete and undone with one key.

The safety of these actions does not come from the sheet. It comes from the journal written before each change, the re-check of each file just before Miles acts on it, the kept-copy check (ADR 0021), the Trash and the holdback. None of that depends on a preview.

## Decision

- **Caution follows what can be lost** (UI-1):
  - (a) Nothing on disk changes (tags, review decisions, marking a group reviewed, the folder filter): no confirmation.
  - (b) A small, fully undoable action on files the user is looking at: applies at once, with Undo.
  - (c) A bulk action, an action with skips, or one whose undo is limited: the preview sheet, once.
  - (d) An action that ends undo or discards Miles' data (releasing held originals, deleting a library, taking over a lock, restoring a backup): a confirmation that states the consequence.
- **Level (b) covers trashing and rotating chosen files** (UI-2), from the grid, the inspector, the toolbar or the menu, when all of these hold:
  - at most 20 files;
  - the plan skips nothing, so there is no reason the user should read first;
  - every change can be undone: a trash, while the file is in the Trash; a rotation, only when the original goes to the holdback. A root set to release originals immediately goes to level (c).

  Miles still builds the same plan, journals each change before it runs, re-checks each file just before acting, and takes the `pre-bulk` snapshot when more than one file changes. Only the sheet is skipped.
- **The result is reported with its Undo.** A bar at the bottom of the window states what happened ("Moved 3 files to the Trash") with an Undo button. ⌘Z undoes the most recent batch Miles made in this window. Undo runs at once and reports, without asking, since undo is the safe direction. The batch also stays in the operations list as today.
- **Everything else keeps the sheet.** Larger or partly skipped trashes and rotations, duplicate resolutions (decided first and applied in one previewed batch, UI-6), moves and renames in managed roots (the sheet is where the user types the new name), and standardization runs.

## Consequences

- One rotation or trash is one keystroke, and the sheet appears only when it has something to say.
- A mistaken small action is undone with ⌘Z, or later from the operations list, instead of being prevented by a sheet. A trashed file stays undoable only while it is in the Trash, so emptying the Trash ends it, as it does for any trash.
- The rotation sheet's note that apps ignoring orientation still show the old direction moves to the bar's help text.
- With this decision the ARCHITECTURE invariant "changed only by explicit, user-initiated, previewed, journaled actions" becomes "explicit, user-initiated, journaled actions, previewed unless they are small and fully undoable (ADR 0023)". The README's line that every action shows the preview sheet changes to match.
- The thresholds (20 files, no skips) are fixed in code for now. Changing them is a code change, not a setting.
