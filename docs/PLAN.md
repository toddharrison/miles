# Implementation plan

Structure and target are in [ADR 0013](decisions/0013-project-structure-and-deployment-target.md). Invariants every step must respect are in [ARCHITECTURE.md](ARCHITECTURE.md). What Miles must do, capability by capability with IDs, is in [SPEC.md](SPEC.md) (accepted 2026-11-30); what it does today is summarized in the [README](../README.md), and the history of how each part was built is in git.

**How to use this file:** it lists only work that is not done, by spec ID, in the order of [SPEC.md section 8](SPEC.md#8-suggested-order-of-work). Work top to bottom. Tick a box only when the task is done and its tests pass, then remove it once it has landed, and set its status in SPEC.md in the same commit. When a task changes a decision, write or supersede an ADR first. Update the README, [DATA-MODEL.md](DATA-MODEL.md), SPEC.md and this file in the same commit as the code they describe.

**Status:** ADRs 0001–0020 and 0022 accepted; 0021 is implemented and proposed, awaiting your acceptance (Q8). Steps 0 to 9 of the original plan, live indexing in the app (IDX-5) and the scan defaults (IDX-12, IDX-13) are done.

## Modules

| Module | Responsibility |
|---|---|
| `MilesCore` | Database and migrations (GRDB), library registry, lock and version gating, scanner and indexer, hashing, query parser to SQL, tag model and rules, duplicates, operations journal and undo, thumbnails, backup, job queue |
| `MilesAI` | Provider protocol and default providers (Foundation Models, Vision, NaturalLanguage). MLX and Ollama are later, separate providers. |
| `MilesApp` | SwiftUI app, AppKit for the thumbnail grid |
| `miles-cli` | Every capability without the UI |

## Remaining work for v1

### 1. Trustworthy on a real home folder
- [ ] P-1, if accepted (Q11): detect folders a scan could not read, per root, say which, and point to Full Disk Access

### 2. Scan defaults
- [ ] IDX-14: mark any folder "treat as one item", by hand or by a rule (ADR 0022). Stored per root next to the exclusions; uses the `file.isFolder` row IDX-13 added

### 3. Confirmations and duplicates (SPEC 5.2, 5.3)
- [ ] ADR for UI-2 (apply small undoable actions at once, with Undo), amending 0004, 0018 and 0020
- [ ] UI-1 to UI-5: caution by what can be lost, the bottom bar with Undo, the preview sheet closing itself, undo never asking, the preview leading with the decision
- [ ] UI-6 to UI-12: decide first and apply once, exact and similar as separate lists, exact copies by location and by folder, similar images side by side with their keys, merge tags on by default

### 4. Main window and Settings (SPEC 5.4); the CLI-only items reach the app (APP-2)
- [ ] UI-13 to UI-15: work in the main window instead of sheets, a short toolbar, a menu bar
- [ ] UI-16 and APP-3: a Settings window with one settings sheet per root (fetch-once, layer 4 and its kinds AUT-5, auto-accept, exclusions IDX-6, hidden folders, holdback days, managed mode)
- [ ] AUT-2 and TAG-7: per-root folder rules, aliases and implications in Settings
- [ ] BAK-4 and BAK-5: last snapshot, back up now, restore from a list (restore needs the library closed)
- [ ] AUT-9: AI availability shown in the app, with the reason when unavailable
- [ ] LIB-7: register an existing portable library on a second Mac (the registry is per Mac; see [PORTABLE.md](PORTABLE.md))
- [ ] UI-17 and UI-18: grid size and sort options, cell badges, errors that say what failed

### 5. Core gaps
- [ ] IDX-9: `created:` and `sort:created`, a creation-date column (scanner and `FileSystem` change, with a migration)
- [ ] VIEW-3: video, PDF and document thumbnails through a Quick Look `ThumbnailRenderer`
- [ ] AUT-13: tags suggested from what documents say (ADR first, amending 0010 and 0015). Text is used and discarded, not stored
- [ ] IDX-8: skip other registered libraries' folders inside a root. Only the open library's own folder and the holdback are skipped today (ADR 0021); the scanner does not see the registry

### 6. Review and tag maintenance
- [ ] UI-19 and UI-20: review by tag as well as by file, review keys
- [ ] P-2, if accepted (Q11): rename, merge and delete a tag (likely an ADR amending 0008)
- [ ] P-5, if accepted (Q11): import Finder tags once per root

### 7. Verification (SPEC 4.14)
- [ ] QA-5: UI-level checks for the app (grid, review, Ask, takeover and fetch prompts, duplicates, operations, managed-root and preview sheets); today it is build- and launch-checked only
- [ ] QA-4: Full Disk Access and file-event handling (IDX-5) on your real home folder
- [ ] ICL-4: iCloud placeholders on a real iCloud Drive folder (how evicted files report size and status; tests use the fake filesystem)
- [ ] PRT-3: an app copy opened from a drive on your second Mac (signing and Gatekeeper for your own Macs; public notarization is not required)
- [ ] QA-2 and QA-3: audit every file-changing path for preview, journal, undo and crash-recovery tests, and migrations schema by schema
- [ ] QA-6: re-run the million-file scale test after any schema or query change (last run 2026-11-30 at schema 8: first scan 51.6 s, unchanged rescan 8.8 s, subtree 0.1 s; the synthetic filesystem does not measure the per-folder package lookup the real one now makes)

### Decisions waiting on you
- Q6 (OPS-11, per-folder managed mode), Q7 (whether undoing a resolution removes merged tags, DUP-8), Q8 (accept ADR 0021), Q9 (faces), Q10 (speed targets), Q11 (P-1, P-2, P-5), Q12 (the rest of the interface). See [SPEC.md section 7](SPEC.md#7-questions-for-you).

## After v1

Marked `later` in SPEC.md:
- [ ] OPS-11: per-folder managed mode inside an unmanaged root (needs an ADR amending 0001 and 0004; `addRoot` refuses nested roots today; Q6)
- [ ] AUT-3: layer 2 rules that match file metadata, not only folders
- [ ] OPS-12: image standardization format change (PNG to JPEG)
- [ ] OPS-13: case-only renames (refused today on case-insensitive volumes)
- [ ] OPS-14: moves between volumes (refused today)
- [ ] DUP-9: stable duplicate group ids across a refresh
- [ ] DUP-10: near-duplicate matching robust to crops and rotation; bounded worst case for large similar-hash buckets

Deferred by an ADR:
- [ ] AUT-12 and SRC-8: document text stored and searched
- [ ] SRC-9: embeddings, semantic search and `similar:` (ADR 0003, 0009)
- [ ] AUT-10: MLX and Ollama providers behind the provider protocol
- [ ] AUT-11: face recognition ([ADR 0019](decisions/0019-face-recognition.md), accepted). The evaluation gate is built: `miles-cli faces eval <folder> [--export <dir>]` (stores nothing). Next: run it on a folder of real photos and judge the clusters (Q9); only if they are useful build the `face` and `person` tables, the `detect-faces` job, per-root opt-in, review queue entries and the People view. If not, supersede with a dedicated embedding provider

## Risks
- **Foundation Models:** the API and availability can change between macOS 27 point releases; `ai status` reports it, and layers skip rather than fail when it is unavailable.
- **Vision confidence:** layer 3 confidences are low for abstract images, so a high auto-accept threshold accepts little.
- **Start-up reconciliation:** the app fully scans every root each time a library opens (IDX-5). On a very large root that is minutes of background metadata reads; QA-4 should measure it.
