# 0022. Scan defaults: hidden folders, apps, packages, and folders as one item

- Status: accepted 2026-11-30 (the decisions were agreed on 2026-11-25)
- Date: 2026-11-30
- Amends: [0001](0001-storage-model.md) (what a root's scan covers) and [0004](0004-managed-root-operations.md) (which packages are excluded)
- Spec: IDX-12, IDX-13, IDX-14 in [SPEC.md](../SPEC.md), agreed 2026-11-25

## Context

The scanner walks into every folder of a root except the app-owned library packages (ADR 0001, 0004). Roots are folders such as Documents or Games, and those hold things that are not the user's files in any useful sense: `.git` folders, caches and other hidden folders, the inside of every package (an `.rtfd` is a folder of parts, an `.xcodeproj` a folder of settings), and application bundles. Indexing them fills the index with files nobody will tag, offers their parts as duplicates of each other, and makes file events from tools such as git start scans all day. A game is a tag (`Games/*` gives `game:{1}`). Installed games, saves, Mac apps and `~/Library` are not meant to be in Miles at all.

## Decision

- **Hidden folders are skipped by default.** A folder whose name starts with a dot is not entered, and neither is the home folder's `Library` (recognised by identity, not by name, so a folder called Library elsewhere is indexed). Hidden *files* are still indexed. One per-root switch, "include hidden folders" (`root.includeHidden`, off by default), turns both rules off for that root. It applies only below the root: a root chosen inside a hidden folder or inside `~/Library` is the user's explicit choice and is scanned.
- **Application bundles are never indexed.** A folder named `*.app` is skipped with everything in it, whatever the switch says. Apps are not the user's files. There is no row for them.
- **Other packages are one item.** A folder that macOS presents as a single file (the package flag, or a known package extension such as `.rtfd`, `.key`, `.pages`, `.numbers`, `.xcodeproj`, `.playground`, `.bundle`, `.sparsebundle`, `.logicx`) gets one `file` row with `isFolder` set, and its contents are not listed. It is tagged like a file, searched like a file and can be opened, revealed and previewed with Quick Look. Its size is recorded as 0: Miles does not walk into it to add up its parts. Its kind comes from its extension as for a file. Change detection uses the folder's own modified time and identity.
- **Nothing reads a folder item's content.** It is never hashed, fingerprinted, thumbnailed by Miles' image renderer, given to the AI layers or offered as a duplicate. Trash, rotate, move, rename and standardization skip it with a reason. Whether Miles should trash or move folder items is a later decision. Every content path already refuses a directory found on disk, so this is a stated rule, not a new check.
- **Any folder can be marked "treat as one item"** (IDX-14), by hand or by a rule, with the same meaning as a package: one row with `isFolder` set, contents not indexed. Unmarking it indexes the contents again. Built after the rules above; the marking is stored per root, next to the exclusions.
- **Events follow the same rules.** A change reported inside a hidden folder or an app starts no indexing, and a change inside a package rescans the package's own row.

## Consequences

- A library indexed before this change still has rows for files under hidden folders, inside apps and inside packages. The next full scan no longer sees them, so they are marked missing (hidden from views) and leave the index after the grace period, as an exclusion's files do today. Tags on them go with them. A package gains its own row at the same time.
- Detecting packages costs one extra metadata lookup per folder during a scan.
- `size:` filters and sorting by size treat folder items as 0 bytes.
- The rules are fixed defaults, not user patterns: `node_modules` and the like are not hidden and not packages, so they need an exclusion or, once built, "treat as one item".
