# 0020. Trashing chosen files from the compare view and the errors list

- Status: accepted, amended by [0023](0023-confirmation-by-risk.md) (a small, fully undoable trash applies at once, with Undo)
- Date: 2026-11-08
- Amends: [0007](0007-duplicate-detection-and-resolution.md) and [0015](0015-ai-layers-and-fingerprints.md) (near-duplicate groups could not be resolved)

## Context

The duplicates view now has a full-size compare view: Space opens a group, the arrow keys move between its copies, and the user decides there. For similar (near) images the user wants the same choices as for exact copies: use this one, use the other, delete this one, or say they are not duplicates. ADR 0007 made near groups suggestions only and ADR 0015 made Miles refuse to resolve them, because a perceptual match is not proof the content is the same. The user has now decided they want to act on them, looking at both images. The same user wants to delete the files behind background errors from the errors list.

## Decision

- A **trash plan** (`planTrash` then `applyTrash`) moves chosen files to the Trash. It works on any indexed file, in any root, not only on group members. It is the same kind of action as a duplicate resolution: the user chooses it, it is previewed in the shared preview sheet first, journaled before it runs (`trash` operations, one batch), undoable while the files are in the Trash, and it takes a `pre-bulk` snapshot when it moves more than one file. Placeholders and files not at their indexed path are skipped with a reason. Nothing is downloaded.
- A file with no recorded full hash gets one when the plan is applied (the file must still be local and unchanged), so the journal's content check works for files that were never hashed, which similar images usually are.
- **Near groups** may now be acted on only through this plan: "use this one" and "use the other" trash the other images of the group after the user has seen them at full size and confirmed the preview. Replacing with a clone stays exact-only, since the content differs. Miles never picks the copy or the action; the keep suggestion is still only a hint.
- "Not duplicates" on a near group marks it reviewed, which hides it. "Keep all" does the same for an exact group.
- The **errors list** shows each failed background job with its file and reason, and can retry or clear jobs and move the failed files to the Trash through the same trash plan.

## Consequences

- ADR 0007's "suggestions only" now means Miles never resolves a near group on its own; the user may, one group at a time.
- A reviewed near group stays hidden while its members are unchanged, as before.
- Trashing is journaled and previewed in every case, so the rules in ADR 0001 and 0004 still hold.
