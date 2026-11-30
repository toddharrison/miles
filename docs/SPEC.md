# Miles: feature and capability spec

- Status: **accepted 2026-11-30**, including the v1 cut (Q1). Drafted 2026-11-25 over three passes. Section 5 (interface) and section 6 (gaps) stay proposals except where a line says "agreed"; the questions still open are in section 7.
- Scope: what Miles must do, capability by capability, with the state of each today.

## 1. How to read this

This is the one place that states the whole product: every capability, whether it is built, and whether it belongs in v1. It sits between the README (what and why) and [PLAN.md](PLAN.md) (what to do next).

- **The ADRs stay the authority.** Sections 2 to 4 restate decisions already made in [decisions/](decisions/); if this file and an ADR disagree, the ADR wins. Nothing in those sections is a new decision.
- **New ideas are fenced off.** Section 5 proposes a rework of the app's interface. Section 6 lists things your stated intent seems to need that no ADR or plan item covers. Each needs your yes, and often an ADR, before any work.
- **Every requirement has an ID** (`TAG-3`, `DUP-7`), so you can comment by ID.
- **Status** was checked against the code on 2026-11-25, not copied from the docs, and is kept current as work lands:

| Status | Meaning |
|---|---|
| Done | Works in the library, the CLI and the app |
| CLI only | Works in the library and `miles-cli`; no app UI |
| Partial | Works with a stated limit |
| Not built | Decided or planned, no code |
| Deferred | An ADR puts it after v1 |

- **Release** is the agreed cut (`v1` or `later`).

## 2. Intent

Miles is a native Mac app that lets one person organize their own files by tag, the way a booru does, without moving them: documents, writing, ideas, images, video and game files. It finds files by tag query and finds and clears duplicates. It runs entirely on the Mac.

Five principles, each already an invariant in [ARCHITECTURE.md](ARCHITECTURE.md):

1. **Files are precious.** Trash only, journal first, preview before any change, undo after it.
2. **Files stay where they are.** Indexing in place is the main use. Miles owning a folder's layout is opt-in.
3. **Tags are the product.** Search, browsing and automation all work through one tag model and one query grammar.
4. **Nothing leaves the Mac.** All AI is on-device. No sync, no cloud.
5. **Miles suggests, you decide.** AI tags wait for review, and no duplicate is resolved and no file changed without your choice.

Not goals: syncing Miles' data between Macs, cloud AI, backing up your files, more than one user, distribution to anyone else (v1 is for your own Macs), the App Store sandbox, features across libraries, platforms other than macOS 27, image editing beyond rotation.

## 3. What v1 is

v1 is done when everything marked `v1` in section 4 is *Done*, and the checks in 4.14 have passed on your real home folder, a real iCloud Drive folder and a real external drive.

In short, v1 still needs:

- **Tags suggested from what documents say** (`AUT-13`, agreed; ADR 0024 proposed). The other core gaps (IDX-8, IDX-9, VIEW-3) are done.
- **Verification on real data** (4.14).

## 4. Capabilities

### 4.1 Libraries (ADR 0012)

| ID | Requirement | Status | Release |
|---|---|---|---|
| LIB-1 | Several independent libraries, each one folder with its own database. The default is in Application Support; a portable one is in a folder you choose. | Done | v1 |
| LIB-2 | A library location must be a local APFS or HFS+ volume. iCloud, synced folders, network shares and exFAT are refused. | Done | v1 |
| LIB-3 | One opener at a time (lock file). A stale lock from this Mac clears itself; any other is taken over only on your confirmation. | Done | v1 |
| LIB-4 | The database records its schema version. An older app refuses a newer database; a newer app backs up, then migrates. | Done | v1 |
| LIB-5 | A library whose location is missing is reported, never recreated, and reopens when its drive mounts. | Done | v1 |
| LIB-6 | Create, switch and delete libraries in the app. Delete means "remove from the list" or "move the folder to the Trash". | Done | v1 |
| LIB-7 | Register an existing library folder on this Mac, so a portable library opens in the app on a second Mac. | Done (File > Add Existing Library…, and Settings > Library) | v1 |

### 4.2 Roots and indexing (ADR 0001, 0012, 0017, 0021)

| ID | Requirement | Status | Release |
|---|---|---|---|
| IDX-1 | Add a folder as a root, unmanaged by default. A root belongs to one library; a root that overlaps or nests with another, in this or any registered library, is refused. | Done | v1 |
| IDX-2 | Scanning reads metadata only (path, size, modified time, kind, file ID, iCloud status), never content. | Done | v1 |
| IDX-3 | A file keeps its identity, and so its tags, when moved or renamed outside Miles: matched by file ID, then by content hash. | Done | v1 |
| IDX-4 | A missing file is marked and removed only after a 30-day grace period. A root whose drive is away is reported unavailable and nothing in it is marked. | Done | v1 |
| IDX-5 | The index follows the disk while the app is open: file events plus periodic reconciliation. | Done (2026-11-30): the app runs `IndexCoordinator` while a library is open (a full pass at open and every six hours, file events in between), and the Scan button goes through the same queue. Not yet checked on a real home folder (QA-4) | v1 |
| IDX-6 | Per-root exclusions, by name or by path. App-owned library packages (Photos, Music, TV, iMovie, Final Cut, Lightroom) are always excluded. | Done (Settings > Folders) | v1 |
| IDX-7 | Never indexed: symbolic links, system junk files, other volumes mounted inside a root, Miles' own library folder and holdback. | Done | v1 |
| IDX-8 | Other registered libraries' folders inside a root are skipped too. | Done (2026-11-30): the app and CLI give the library the registry's folders; a root cannot sit inside one either | v1 |
| IDX-9 | Creation date indexed, for `created:` and `sort:created` (ADR 0009 already promises the filter). | Done (2026-11-30): from the filesystem's birth time; rows indexed before get it on the next scan; unknown dates sort last | v1 |
| IDX-10 | A million files index and search acceptably. | Done (scale test; no stated targets, see Q10) | v1 |
| IDX-12 | Hidden folders (names starting with a dot) and a home `Library` folder are skipped by default, with a per-root switch to include them. | Done (2026-11-30, ADR 0022). Switch: `root hidden`, and the root's context menu in the app | v1 |
| IDX-13 | Application bundles (`.app`) are never indexed. Other packages (`.rtfd`, `.xcodeproj`, documents that are really folders) are indexed as one item and not walked into. | Done (2026-11-30, ADR 0022). A package's size is recorded as 0 | v1 |
| IDX-14 | Any folder can be marked "treat as one item", by hand or by a rule. It is one entry, tagged like a file; its contents are not indexed, hashed, thumbnailed or offered as duplicates. Unmarking indexes the contents again. Miles can open and reveal it; moving or trashing one is a later decision. | Done (2026-11-30, ADR 0022). By hand: the folder tree's context menu, `root mark/unmark`. Rules: `root items` (a name or a path, `*` and `?`); their editor in the app waits for Settings (UI-16) | v1 |
| IDX-15 | Say when Miles cannot read a folder (P-1): which folders a scan was not allowed to read, per root, with a pointer to Full Disk Access. | Done (2026-11-30): a warning on the root in the sidebar, shown once per root per session, with a button to the System Settings pane; `scan` lists them | v1 |
| IDX-11 | The sidebar shows each root's folders as a tree with checkboxes that hide folders from the grid and from search. View only, remembered per library. | Done | v1 |

### 4.3 iCloud files (ADR 0001, 0011)

| ID | Requirement | Status | Release |
|---|---|---|---|
| ICL-1 | A placeholder is indexed by metadata only. Miles downloads a file only when you open or preview it by an explicit action, or in a fetch-once batch you approved. | Done | v1 |
| ICL-2 | Hashing, tagging, fingerprints and thumbnails wait until a file is local, and run when it becomes local. | Done | v1 |
| ICL-3 | Any code that reads content checks the disk first, not only the index. | Done | v1 |
| ICL-4 | All of the above checked against a real iCloud Drive folder. Tests use the fake filesystem only. | Not done | v1 |

### 4.4 Tags (ADR 0008, 0014)

| ID | Requirement | Status | Release |
|---|---|---|---|
| TAG-1 | Tags are `namespace:value`; a tag with no namespace goes in `general`. Names are lowercased and normalized. A namespace cannot take a filter key's name. | Done | v1 |
| TAG-2 | Tags belong to the file record, one set per file. Duplicates do not share tags. | Done | v1 |
| TAG-3 | Every tag on a file records source (`user`, `rule`, `ai`), confidence, status, layer, and provider and model for AI. | Done | v1 |
| TAG-4 | User tags always win. A rejected suggestion is never suggested again for that file. | Done | v1 |
| TAG-5 | Add and remove tags by hand on one or many selected files, in the inspector. | Done | v1 |
| TAG-6 | A tag browser lists tags and searches for one on click. | Done | v1 |
| TAG-7 | Aliases and implications: add, remove, list. | Done (Settings > Tags; `tag aliases`, `tag implications`) | v1 |
| TAG-8 | Rename a tag, merge one tag into another, delete a tag everywhere. | Not decided. See P-2 | ? |

### 4.5 Automatic tagging (ADR 0010, 0014, 0015, 0019)

| ID | Requirement | Status | Release |
|---|---|---|---|
| AUT-1 | Layer 1, file metadata: `kind:`, `year:`, `resolution:`, `length:`, applied automatically. | Done | v1 |
| AUT-2 | Layer 2, folder rules per root, with wildcards captured into the tag (`Games/*` gives `game:{1}`), applied automatically. | Done (Settings > Tags) | v1 |
| AUT-3 | Layer 2 rules that match file metadata (extension, name, size, date), not only folders. | Not built | later |
| AUT-4 | Layer 3, Vision and NaturalLanguage, on images and plain-text files in every root: `subject:`, `content:text`, `language:`, `person:`, `place:`, `org:`, as suggestions. | Done | v1 |
| AUT-5 | Layer 4, Apple's on-device language model, off by default, switched on per root and per file kind. Never the cloud model. | Done: per kind in Settings > Folders (images and text, the kinds the model reads) | v1 |
| AUT-6 | Review queue: accept, reject, accept or reject all for a file, accept everything above a confidence. | Done | v1 |
| AUT-7 | Optional per-root threshold above which suggestions are accepted without review. | Done | v1 |
| AUT-8 | A layer runs again when the file, the rules or the model changes, and on "Analyze Again". User tags and rejections are untouched. | Done | v1 |
| AUT-9 | The app shows whether on-device AI is available and, when not, why. | Done (Settings > Library) | v1 |
| AUT-10 | MLX and Ollama providers. | Deferred | later |
| AUT-11 | Face recognition (ADR 0019): opt-in per root, clusters you name, matches through review, no auto-accept. | Deferred. Only `faces eval` exists; the rest waits on your judgment of its output (Q9) | later |
| AUT-12 | Text taken from documents and images kept for search (SRC-8). If built: a separate, rebuildable index file in the library folder, excluded from backups like thumbnails, so the daily snapshots do not each carry a copy. Rough size: a third to a half of the text itself, so on the order of 1 GB per 100,000 documents of 20 KB of text. Reading the documents again later costs one background pass, so nothing is lost by not storing now. | Deferred | later |
| AUT-13 | Layers 3 and 4 read what a document says and suggest tags from it, in addition to the metadata and folder-rule tags: PDF, RTF, Word, OpenDocument, HTML and Markdown, plus the text recognized in images and scanned PDFs. The text is used and discarded, not stored (decided 2026-11-25; see AUT-12 for what storing would cost). Local files only, suggestions go to review as today. | Not built. **Agreed 2026-11-25**; drafted as [ADR 0024](decisions/0024-tags-from-document-content.md) (proposed) | v1 |

### 4.6 Search (ADR 0009, 0015)

| ID | Requirement | Status | Release |
|---|---|---|---|
| SRC-1 | One grammar: space is AND, `-` excludes, `or` and parentheses, `ns:value`, `*` wildcard, quoted text for name and path, `~tag` for a literal match. | Done | v1 |
| SRC-2 | Filters: `type:`, `ext:`, `size:`, `date:`, `created:`, `root:`, `path:`, `dup:`, `tagged:`, `source:`, `status:`, `missing:`, `sort:`. | Done | v1 |
| SRC-3 | Aliases resolve and implications expand at query time. | Done | v1 |
| SRC-4 | A malformed query is an error shown inline, never a loose text search. | Done | v1 |
| SRC-5 | The search box completes filters, filter values and tags, and keeps a history. | Done | v1 |
| SRC-6 | Saved searches store the query text and live in the sidebar. | Done | v1 |
| SRC-7 | Ask in plain language: the on-device model writes a query, which is shown and editable before it runs. | Done | v1 |
| SRC-8 | Search inside document text. | Deferred | later |
| SRC-9 | Semantic search and `similar:`. | Deferred | later |

### 4.7 Browsing and viewing (ADR 0011, 0016)

| ID | Requirement | Status | Release |
|---|---|---|---|
| VIEW-1 | A thumbnail grid with multi-selection and keyboard navigation that stays usable at library scale. | Done | v1 |
| VIEW-2 | Thumbnails (one size, 256 px) are made when a cell comes into view, cached in the library folder, kept after iCloud eviction, and never cause a download. | Done | v1 |
| VIEW-3 | Thumbnails for video, PDF and other documents, through Quick Look. | Done (2026-11-30): video, documents and text through Quick Look; audio and archives keep their icon. Not yet checked on real video files or on packages such as Keynote files | v1 |
| VIEW-4 | Optional per-root "fetch once for thumbnails", with approval for batches over 25 files or 250 MB. | Done | v1 |
| VIEW-5 | Inspector: the image (animated ones play), video playback, tags. Open, Reveal in Finder, Quick Look. | Done | v1 |
| VIEW-6 | A file that is not downloaded shows its cached thumbnail or a kind icon with a cloud badge, and downloads only on "Download to Preview" or Open. | Done | v1 |

### 4.8 Duplicates (ADR 0007, 0015, 0020, 0021)

| ID | Requirement | Status | Release |
|---|---|---|---|
| DUP-1 | Exact duplicates by size, then partial hash, then full hash. Only equal full hashes make a group. | Done | v1 |
| DUP-2 | Near-duplicate images by perceptual hash (64-bit difference hash, within 6 bits), as suggestions. | Done | v1 |
| DUP-3 | Never reported as duplicates: a file and its own resized or rotated version, and hard links of one file. | Done | v1 |
| DUP-4 | You choose the action and the copy to keep every time: Trash, APFS clone (same volume, exact only) or keep all. Miles may hint at a copy; it never picks. | Done | v1 |
| DUP-5 | A full-size compare view, driven from the keyboard: use this one, use the other, delete this one, not duplicates, skip. | Done | v1 |
| DUP-6 | Near groups can be acted on only by trashing, only after comparing, never by cloning. | Done | v1 |
| DUP-7 | The copy you keep is verified on disk before any other copy is trashed. If it is gone or changed, nothing is trashed. | Done (ADR 0021 is still *proposed*, Q8) | v1 |
| DUP-8 | Resolution offers to merge the trashed copies' tags onto the kept copy. | Done. Undo leaves merged tags in place; undecided (Q7) | v1 |
| DUP-9 | Group ids stay the same across a refresh. | Not built | later |
| DUP-10 | Near-duplicate matching that survives crops and rotation, with a bounded worst case on large buckets of look-alike images. | Not built | later |

### 4.9 Changing files (ADR 0001, 0004, 0006, 0018, 0020)

| ID | Requirement | Status | Release |
|---|---|---|---|
| OPS-1 | The operation journal is the only way Miles changes a file. The entry is written before the change, and interrupted operations are settled from the disk on the next open. | Done | v1 |
| OPS-2 | Every change is previewed in one shared sheet first: counts, skips with reasons, bytes saved. | Done | v1 |
| OPS-3 | Every batch can be undone from the operations list, until its original is released. | Done | v1 |
| OPS-4 | Removal is always a move to the Trash, including "Move to Trash" on a selection. | Done | v1 |
| OPS-5 | A file is checked again just before Miles acts on it: local, at its path, unchanged, same content. | Done | v1 |
| OPS-6 | An unmanaged root changes only through an explicit action of yours (duplicate resolution, trash, rotate). Nothing in the background. | Done | v1 |
| OPS-7 | Managed mode, opt-in per root: move and rename, within one volume, between managed roots. | Done | v1 |
| OPS-8 | Image standardization in a managed root: max file size, max long edge, quality floor, optional location stripping. JPEG and HEIC. A file that cannot comply above the floor is skipped. | Done | v1 |
| OPS-9 | Replaced originals wait in a per-volume holdback for 30 days (configurable), then go to the Trash. The app lists them and can release them early. | Done | v1 |
| OPS-10 | Rotate images left or right on disk, in any root, losslessly (orientation only), original held. | Done | v1 |
| OPS-11 | Managed mode for one subfolder of an unmanaged root. Needs an ADR amending 0001 and 0004. | Not built | later (Q6) |
| OPS-12 | Standardization may change format (PNG to JPEG) as an explicit rule option. | Not built | later |
| OPS-13 | Renames that change only letter case. | Not built (refused) | later |
| OPS-14 | Moves between volumes. | Not built (refused) | later |

### 4.10 Background work (ADR 0003)

| ID | Requirement | Status | Release |
|---|---|---|---|
| JOB-1 | A queue for hashing, tagging and AI whose state survives quitting, running one job at a time. It claims nothing on battery, in Low Power Mode, or when the Mac is hot or busy. | Done | v1 |
| JOB-2 | A failed job retries with a growing delay and stays failed after 3 attempts. | Done | v1 |
| JOB-3 | The app shows progress, pauses, resumes and "run anyway", and lists failed jobs with reasons (retry, clear, trash the file). | Done | v1 |

### 4.11 Backup and restore (ADR 0005, 0012)

| ID | Requirement | Status | Release |
|---|---|---|---|
| BAK-1 | Automatic, verified snapshots of Miles' own data: daily, before migrations, before bulk operations, before a restore. | Done | v1 |
| BAK-2 | Rotation: 7 dailies, 4 weeklies, 5 of each safety kind; manual snapshots are kept. | Done | v1 |
| BAK-3 | A JSON export of tags, rules, aliases, implications and saved searches beside each scheduled and manual snapshot. | Done | v1 |
| BAK-4 | Restore verifies the snapshot, migrates it forward, and keeps the database it replaces. | Done (Settings > Library, with a confirmation that states what is lost) | v1 |
| BAK-5 | In the app: when the last snapshot was taken, back up now, restore from a list. | Done (Settings > Library; Library > Back Up Now) | v1 |

### 4.12 Portable library and app copy (ADR 0012, [PORTABLE.md](PORTABLE.md))

| ID | Requirement | Status | Release |
|---|---|---|---|
| PRT-1 | Roots are stored as volume identity plus relative path, so a drive works under another mount name or on another Mac. | Done | v1 |
| PRT-2 | Ejecting or quitting closes the library cleanly. Unplugging without ejecting leaves a lock that LIB-3 handles. | Done | v1 |
| PRT-3 | A copy of `Miles.app` on the drive opens on your second Mac (macOS 27). v1 is for your own Macs, so notarization for the public is not required. | Not verified | v1 |
| PRT-4 | A way to keep the drive's app copy up to date, other than copying it by hand. | Out of scope (your own Macs) | never, unless you ask |

### 4.13 App and CLI coverage (ADR 0013)

| ID | Requirement | Status | Release |
|---|---|---|---|
| APP-1 | `miles-cli` reaches every capability. A new capability lands in the library and the CLI before the app. | Done | v1 |
| APP-2 | The app reaches every capability a person needs without a terminal. | Done (2026-11-30): the Settings window covers them; one-item patterns are edited there too | v1 |
| APP-3 | One per-root settings page for fetch-once, layer 4 and its kinds, auto-accept, exclusions, holdback days and managed mode. | Done (Settings > Folders) | v1 |

### 4.14 Quality and verification (SECURITY.md, PLAN F)

| ID | Requirement | Status | Release |
|---|---|---|---|
| QA-1 | Nothing leaves the Mac. Miles has no network code today; keep it that way. | Done | v1 |
| QA-2 | Every file-changing path has tests for its preview, journal entry, undo and crash recovery. | Tests exist for undo and crash recovery across duplicates, managed roots and rotation; not audited path by path | v1 |
| QA-3 | Migrations are tested forward from every schema that has shipped, with a backup taken first. | Migration and restore-forward tests exist; not audited schema by schema | v1 |
| QA-4 | The app runs correctly with Full Disk Access on your real home folder, including file events. | Not verified | v1 |
| QA-5 | UI-level checks for the app. Today it is only built and launched. | Not built | v1 |
| QA-6 | The million-file test is run again after any schema or query change. | Ongoing | v1 |

## 5. The app's interface: proposed rework

You said the GUI is awkward, and named repeated confirmations and working through duplicates. This section is written from reading the app's code, not from using it, so tell me where it misses. Everything here is a proposal. Only UI-2 needs an ADR; the rest changes no decision.

### 5.1 What makes it awkward today

1. **Small actions take three steps.** Rotating one image or trashing one file opens a full preview sheet, then needs Apply, then shows a result page that needs Done. In the duplicate compare view this happens for every group.
2. **Resolving an exact group from the list takes six.** Keep This One, an action from a menu, the merge switch, Preview…, Apply, Done.
3. **Undo asks for confirmation**, though undo is the safe direction.
4. **Sheets on sheets.** Duplicates, Operations, Errors and folder settings are modal sheets, and their previews open as sheets on top of them. Review is a separate window. That is three patterns for one kind of work, and while a sheet is open the library behind it is out of reach.
5. **The compare view shows one copy at a time.** For exact copies there is nothing to compare: they are identical, and the real question is which location to keep. For similar images you cannot see both at once, and their pixel dimensions are not shown.
6. **One undifferentiated list of groups.** Exact and similar are mixed, each titled by one file name, with no thumbnail, no sorting and no total of the space to reclaim. Nothing lets you decide many groups at once, though copies usually come as whole folders (a backup mirrored against the original).
7. **The list contradicts the compare view.** The list says Miles will not trash similar images; the compare view does (ADR 0020).
8. **A toolbar of about 15 buttons** of four kinds (actions on the selection, modes, search helpers, global commands), and no menu bar commands.
9. **Per-folder settings live in a context menu**, which nothing on screen hints at.
10. **The grid has one cell size and no sort control.** Sorting means typing `sort:`.

### 5.2 Confirmations: one decision, one confirmation

| ID | Proposal |
|---|---|
| UI-1 | *Done 2026-11-30.* **Four levels of caution, by what can be lost.** (a) Nothing on disk changes (tags, review decisions, marking a group reviewed, the folder filter): never a confirmation. (b) A small, fully undoable action on files you are looking at: applies at once, with Undo. (c) A bulk action, or one whose undo is limited: the preview sheet, once. (d) An action that ends undo or discards Miles' data (releasing held originals, deleting a library, taking over a lock, restoring a backup): a confirmation that states the consequence. |
| UI-2 | *Done 2026-11-30.* **Agreed 2026-11-25.** **Level (b): apply at once, with Undo.** Trash or rotate from the grid, up to 20 files, nothing skipped, originals kept: it runs immediately. A bar at the bottom says "Moved 3 files to the Trash · Undo", and ⌘Z undoes it. The journal, the re-check of each file and the kept-copy check are unchanged. Decided in [ADR 0023](decisions/0023-confirmation-by-risk.md) (accepted 2026-11-30), amending 0007, 0018 and 0020, which say the preview sheet comes first for every such action. |
| UI-3 | *Done 2026-11-30.* **The preview sheet closes itself on success.** The result goes to the same bottom bar, with Undo. The sheet stays open only to show what failed. |
| UI-4 | *Done 2026-11-30.* **Undo never asks.** It runs and reports. |
| UI-5 | *Done 2026-11-30.* **The preview sheet leads with the decision**: one sentence ("Trash 212 copies, keep 212, free 8.2 GB; 3 skipped"), then the skips and their reasons, with the full file list folded away below. |

### 5.3 Duplicates

| ID | Proposal |
|---|---|
| UI-6 | *Done 2026-11-30.* **Agreed to try, 2026-11-25.** **Decide first, apply once.** Decisions are held until you apply them or leave the view (which warns if some are pending), not saved between launches. Going through groups only records your decisions. Nothing on disk changes, so each decision is one key and moves on to the next group. "Apply 47 decisions…" then shows one preview and runs one batch. This fits ADR 0007 as written (you choose "per group or per batch", and every resolution is previewed), so it needs no ADR, and the per-group sheet disappears. |
| UI-7 | *Done 2026-11-30.* **Exact copies and similar images are separate lists**, because they are different jobs. Each shows its total: groups, files, space to reclaim. |
| UI-8 | *Done 2026-11-30.* **Exact copies are decided by location, not by looking.** A group is a short table of its copies (folder, name, dates, tags), and you mark the one to keep with a click or the keys 1 to 9. Groups sort by space wasted. |
| UI-9 | *Done 2026-11-30.* **Exact copies by folder.** Miles groups them by the folders involved: "`Pictures/2019` and `Backup/Pictures/2019` share 1,204 identical files, 8.2 GB". You choose the side to keep and the action once for all of them. Miles still never chooses. |
| UI-10 | *Done 2026-11-30.* **Similar images side by side** at full size, zoom and pan locked together, with a line of what differs: dimensions, file size, format, date, tags. Space flips between the two in place, which shows small differences better than side by side does. A group of more than two gets a filmstrip. |
| UI-11 | *Done 2026-11-30.* **Keys for similar images:** ← keep left, → keep right, ↓ keep both (not duplicates), ↑ back one group, Space flip, ⌘Z take back the last decision. |
| UI-12 | *Done 2026-11-30.* **Merge tags is on by default** and stated in the preview. Losing tags silently is what ADR 0008 guards against, and today the switch starts off. |

### 5.4 Window layout

| ID | Proposal |
|---|---|
| UI-13 | *Done 2026-11-30.* **Work lives in the main window, not in sheets.** The sidebar gains a section: Review (count), Duplicates (space to reclaim), Problems (failed jobs), History (the operations journal and the holdback). Choosing one replaces the grid. The separate Review window goes. |
| UI-14 | *Done 2026-11-30.* **A short toolbar**: the search field with Ask beside it, a sort menu, a thumbnail size slider, the inspector switch. Actions on the selection move to the context menu and to menu bar commands, with the shortcuts they have today. Scan becomes a menu command once live indexing (IDX-5) is on. |
| UI-15 | *Done 2026-11-30.* **A menu bar**: File (New Library, Add Folder, Open, Reveal, Move to Trash), Edit (Undo Miles' last change), View (sort, size, inspector), Image (Rotate), Library (Scan Now, Back Up Now, Restore…). |
| UI-16 | *Done 2026-11-30.* **A Settings window** (⌘,) with three panes. Folders: one row per root, opening its settings (exclusions, AI, auto-accept, fetch-once, managed mode, holdback: APP-3). Tags: rules, aliases, implications (AUT-2, TAG-7). Library: backups and restore, AI availability (BAK-5, AUT-9). This is where the CLI-only items of APP-2 land. |
| UI-17 | *Done 2026-11-30.* **Grid options**: thumbnail size from small up to 256 px, a sort menu that writes the `sort:` term, and badges on a cell for "not downloaded", "has duplicates" and "has suggestions". |
| UI-18 | *Done 2026-11-30.* **Errors say what failed.** "Something went wrong" becomes the action and the reason, shown in the bottom bar unless you must act on it. |

### 5.5 Review queue

| ID | Proposal |
|---|---|
| UI-19 | **Review by tag as well as by file.** "`subject:dog` suggested for 312 files": a grid of those files, deselect the wrong ones, accept the rest. For a large queue that is far fewer decisions than going file by file. The file-by-file view stays. |
| UI-20 | **Keys in review**: A accept all for this file, R reject all, ↓ next file. |

## 6. Gaps between your intent and the plan

These are not in any ADR or in PLAN.md. I think the stated goals imply them. None is a decision yet. (P-4, reading documents to suggest tags, was agreed on 2026-11-25 and is now AUT-13.)

**P-1. Say so when Miles cannot read a folder.** *Accepted 2026-11-30; now IDX-15, done.* The app is unsandboxed and relies on Full Disk Access, but never checks for it. Without it a scan quietly indexes less: the scanner notes the folders it could not read and leaves their files as they were, and the app discards that result, so you would not know. *Proposed:* detect missing access per root, say which folders were unreadable, and point to the System Settings pane. Small, and I would put it in v1.

**P-2. Rename, merge and delete tags.** A tag can be added to and removed from files, but a tag itself cannot be renamed, folded into another or deleted. An alias does not cover it: a name that is already a real tag cannot become an alias. In a tool where tags are the product, a typo or a change of mind about a name has no fix other than retagging every file. *Proposed:* rename, merge (moves every file's tag, then leaves an alias behind) and delete (previewed, with a count), in the library, CLI and app. Likely an ADR amending 0008.

**P-3. Packages, hidden folders, and folders that are one thing.** Agreed on 2026-11-25 and now IDX-12 to IDX-14. The reasoning, for the ADR: the scanner walks into every folder except the app-owned library packages, so a root such as Documents brings in `.git` folders, `node_modules` and the inside of every bundle, files you would never tag and whose contents show up as duplicates. A game is a tag (`Games/*` gives `game:{1}`); installed games, saves, Mac apps and `~/Library` stay out of Miles altogether. "Treat as one item" is for whatever folder inside a root is really one thing.

**P-5. Read existing Finder tags.** The decision is no write-back to Finder tags, for now. Reading them is undecided. If you already use Finder tags, importing them once as Miles tags (metadata only, no download, nothing written) would carry that work over. *Proposed:* an optional per-root import into a `finder:` namespace, or as flat tags. Skip if you do not use Finder tags.

## 7. Questions for you

Answered on 2026-11-30:

- **Q1, the v1 cut:** accepted as written.
- **Q11, P-1:** in v1 (now IDX-15). P-2 and P-5 are still open.
- **ADR 0022** (scan defaults and folders as one item, IDX-12 to 14): accepted.
- **ADR 0023** (confirmation by risk, UI-1 and UI-2): accepted.

Answered on 2026-11-25:

- **Roots** are folders such as Documents or Games, not your home folder or a whole drive. Installed games, saves, Mac apps and `~/Library` are not indexed.
- **Folder as one item, and skipping hidden folders by default:** yes to both. Now IDX-12 to IDX-14.
- **Documents:** read their content to suggest tags, in addition to the file tags. Now AUT-13. The text is not stored.
- **Confirmations:** apply at once with Undo (UI-2).
- **Duplicate decisions:** decide first, apply once, held only for the session (UI-6). To be tried.
- **Who v1 is for:** your own Macs only. PRT-3 reduced, PRT-4 out.

Still open (numbers are kept from earlier drafts, so some are missing):

- **Q6, per-folder managed mode (OPS-11).** Still wanted? The alternative that needs no new concept is making the subfolder its own root, which is refused today as nested.
- **Q7, undo and merged tags (DUP-8).** When a duplicate resolution is undone, should the tags it merged onto the kept copy be removed again? Today they stay.
- **Q8, ADR 0021.** It is implemented and still marked proposed. Accept it as written?
- **Q9, faces.** Have you run `miles-cli faces eval` on real photos? ADR 0019 makes the rest wait on your judgment of the clusters.
- **Q10, speed targets.** The scale test proves a million files work but states no numbers. Do you want targets written down (for example: a tag query under 100 ms, the grid opening under 1 s)?
- **Q11, P-2 and P-5.** In, out, or later for each? (P-1 is in.)
- **Q12, the rest of the interface.** Which other screens feel wrong? You said you will review and say.

Still needed before the agreed items are built: your acceptance of ADR 0024 (tags from document content, AUT-13). Confirmation by risk (UI-2) is ADR 0023. Scan defaults and folders as one item are ADR 0022, accepted 2026-11-30.

## 8. Suggested order of work

Each step is shippable on its own. The order puts correctness of what already exists ahead of new surface.

1. ~~**Wire up live indexing** (IDX-5) and **access detection** (IDX-15, was P-1)~~, done 2026-11-30.
2. ~~**Scan defaults** (IDX-12, IDX-13) and marked folders (IDX-14)~~, done 2026-11-30 (ADR 0022).
3. ~~**Confirmations and duplicates** (UI-1 to UI-12)~~, done 2026-11-30 (ADR 0023).
4. ~~**Main-window layout and Settings** (UI-13 to UI-18)~~, done 2026-11-30: per-root settings, rules and aliases, backup and restore, AI availability and registering an existing library (LIB-7) are in the app.
5. **Core gaps**: ~~`created:` (IDX-9), video and document thumbnails (VIEW-3), other libraries' folders (IDX-8)~~, done 2026-11-30. Tags from document content (AUT-13) waits on ADR 0024.
6. **Review by tag** (UI-19, UI-20) and **tag maintenance** (P-2, if accepted).
7. **Verification**: real home folder, real iCloud, the drive on your second Mac, UI checks (4.14, ICL-4, PRT-3).
8. **Later**: everything marked `later`, then the deferred items (document text search, semantic search, other providers, faces).

## 9. Doc drift found while writing this

Fixed on 2026-11-30, with the spec's acceptance: the README's indexing line (now true of the app), CLAUDE.md's ADR range and starting point, PLAN.md's stale review note (it now lists work by these IDs), and links to this file from the README and CLAUDE.md.

Still open:

- **ADR 0021** is implemented and still *proposed* (Q8).
- ~~**The duplicates list** told you similar images cannot be trashed~~ (5.1, point 7). Fixed by the duplicates rework, 2026-11-30.
