# 0018. Rotating images on disk

- Status: accepted, amended by [0023](0023-confirmation-by-risk.md) (a small, fully undoable rotation applies at once, with Undo)
- Date: 2026-11-07
- Amends: [0004](0004-managed-root-operations.md) and [0006](0006-image-standardization.md) (the rule that file contents are rewritten only by standardization in managed roots)

## Context

The user wants basic image fixes, starting with rotate left and right, and wants the fix made to the file on disk, not only in Miles. ADR 0004 forbids rewriting contents, and ADR 0006 allows it only for standardization in managed roots. ADR 0007 already lets explicit, previewed, journaled user actions change files in unmanaged roots.

## Decision

- **Rotation is an allowed content change, in any root** (managed or not), because the user chose it and it is an explicit, previewed, journaled action under ADR 0007. Nothing runs in the background.
- **Orientation only.** Miles sets the orientation the file records (EXIF/TIFF orientation) with ImageIO's lossless copy. It does not re-encode pixels, so there is no quality loss and the file size barely changes. Miles reads the result back and refuses to write it unless the orientation is as asked and the pixel dimensions are unchanged.
- **Formats:** whatever ImageIO can copy this way (JPEG, PNG, HEIC and similar). RAW, animated and multi-frame images, and anything that cannot be turned losslessly, are skipped with a reason. No format is ever converted.
- **The original is kept.** Same machinery as standardization: the original moves to the per-volume holdback for the root's retention (or the Trash at once if the root releases immediately), the swap is journaled first, and `ops undo` restores it until released. The file row keeps its identity, so tags stay.
- **Recorded as operation kind `resize`.** The journal's kind means "content rewritten, original held". Reusing it avoids a schema migration (the `kind` check constraints on `operation` and `file_link`) and keeps undo, crash recovery and the holdback list unchanged. The app labels such entries "Rewritten".
- **Safety checks as for any content change:** local files only (never downloads), the file must still match the previewed hash, a backup of Miles' data is taken first when more than one file changes, at most 500 files per run.
- **Preview first:** the shared preview sheet (counts, skips with reasons) comes before anything changes.

## Consequences

- Apps that ignore the orientation setting still show the old direction. The preview says so.
- Other basic edits (crop, flip, adjustments) would be separate decisions; flip and mirrored orientations fit the same mechanism.
- Interrupted rotations are settled by the existing crash recovery, since they are `resize` operations.
