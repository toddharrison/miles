# Architecture

Short summary of the constraints every change must satisfy. The authority is the ADRs in [decisions/](decisions/). If this file and an ADR disagree, the ADR wins, so fix this file.

## Shape

Xcode project plus a local Swift package: `MilesCore` (logic, no SwiftUI or AppKit), `MilesAI` (providers), `MilesApp` (UI), `miles-cli`. One SQLite database (GRDB) per library. Entities are in [DATA-MODEL.md](DATA-MODEL.md), build order in [PLAN.md](PLAN.md).

## Invariants

**Files are precious (ADR 0001, 0004, 0006, 0007, 0021)**
- Unmanaged roots are changed only by explicit, user-initiated, journaled actions, previewed unless they are small and fully undoable (then applied at once with Undo, ADR 0023). Miles never acts on them in the background.
- Managed roots are opt-in. Move and rename only through user-approved actions. Image re-encoding only through standardization rules (ADR 0006).
- Miles never deletes files directly. Removal goes to the Trash.
- `.photoslibrary` packages and other app-owned libraries are never indexed or modified. Nor are apps (`.app`). Other packages are one item whose content Miles never reads (ADR 0022).
- Every change to a file is written to the `operation` journal before it runs, and is undoable until its holdback is released. A file is re-verified (local, unchanged, same content hash) just before Miles acts on it.
- When copies are trashed in favour of one the user keeps, the kept copy is verified first (on disk, unchanged, same content). If it fails, nothing is trashed (ADR 0021).
- Indexing and thumbnail generation never download an iCloud file. Nor does any preview or operation: a file that is not local on disk, whatever the index says, is skipped.
- Miles' own folders (the library folder, the holdback, and other registered libraries' folders) are never indexed, even inside a root, and a root is never one of them (ADR 0021, IDX-8).
- Miles removes its own files one at a time, never a folder with contents.

**Data (ADR 0002, 0005, 0012)**
- The database is never in iCloud or any synced folder, and only on a local filesystem.
- Schema changes are GRDB migrations only. An older app refuses a newer database.
- One opener per library (lock file). A missing library location never produces a new empty library.
- Libraries are independent. A root belongs to exactly one library.
- Miles backs up only its own data.

**Tags (ADR 0008, 0010)**
- Tags attach to the file record, not the path, and are per file.
- User tags always win. Rejected suggestions stay rejected. Provider and model are recorded for AI tags.

**AI (ADR 0003, 0010)**
- Everything runs on-device behind the provider protocol. Nothing is sent to a cloud service.
- AI results are suggestions until accepted, unless the user set an auto-accept threshold.

**Search (ADR 0009)**
- One grammar serves the search box, saved searches and natural-language translation. Malformed queries error; they never fall back to loose text search.
