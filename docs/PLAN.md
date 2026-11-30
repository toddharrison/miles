# Implementation plan

Structure and target are in [ADR 0013](decisions/0013-project-structure-and-deployment-target.md). Invariants every step must respect are in [ARCHITECTURE.md](ARCHITECTURE.md). What Miles must do, capability by capability with IDs, is in [SPEC.md](SPEC.md) (accepted 2026-11-30); what it does today is summarized in the [README](../README.md), and the history of how each part was built is in git.

**How to use this file:** it lists only work that is not done, by spec ID, in the order of [SPEC.md section 8](SPEC.md#8-suggested-order-of-work). Work top to bottom. Tick a box only when the task is done and its tests pass, then remove it once it has landed, and set its status in SPEC.md in the same commit. When a task changes a decision, write or supersede an ADR first. Update the README, [DATA-MODEL.md](DATA-MODEL.md), SPEC.md and this file in the same commit as the code they describe.

**Status:** ADRs 0001–0020, 0022 and 0023 accepted; 0021 is implemented and proposed (Q8); 0024 (AUT-13) is drafted and proposed. Steps 0 to 9 of the original plan, SPEC steps 1 to 4 (IDX-5, IDX-12 to IDX-15, UI-1 to UI-18, APP-2, APP-3) and the core gaps IDX-8, IDX-9 and VIEW-3 are done.

## Modules

| Module | Responsibility |
|---|---|
| `MilesCore` | Database and migrations (GRDB), library registry, lock and version gating, scanner and indexer, hashing, query parser to SQL, tag model and rules, duplicates, operations journal and undo, thumbnails, backup, job queue |
| `MilesAI` | Provider protocol and default providers (Foundation Models, Vision, NaturalLanguage). MLX and Ollama are later, separate providers. |
| `MilesApp` | SwiftUI app, AppKit for the thumbnail grid |
| `miles-cli` | Every capability without the UI |

## Remaining work for v1

**Next step (set 2026-11-30):** review [ADR 0024](decisions/0024-tags-from-document-content.md) (tags from what documents say). If it is accepted as written or with changes, mark it accepted, amend the status lines of ADRs 0010 and 0015, and build AUT-13 test first: text extraction in `MilesAI` (PDFKit, the system document readers, Vision for scanned pages), documents added to layers 3 and 4, the limits in the ADR, the text never stored. If it is not accepted, go on to section 6 (UI-19, UI-20).

### 5. Core gaps
- [ ] AUT-13: tags suggested from what documents say. [ADR 0024](decisions/0024-tags-from-document-content.md) is drafted and waits for your acceptance; build after it. Text is used and discarded, not stored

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
- [ ] QA-6: re-run the million-file scale test after any schema or query change (last run 2026-11-30 at schema 10: first scan 53.0 s, unchanged rescan 9.7 s, subtree 0.1 s; the synthetic filesystem does not measure the per-folder package lookup the real one now makes)

### Decisions waiting on you
- Q6 (OPS-11, per-folder managed mode), Q7 (whether undoing a resolution removes merged tags, DUP-8), Q8 (accept ADR 0021), ADR 0024 (tags from document content), Q9 (faces), Q10 (speed targets), Q11 (P-2, P-5), Q12 (the rest of the interface). See [SPEC.md section 7](SPEC.md#7-questions-for-you).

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
