# 0021. Checking the kept copy, and keeping Miles' own folders out of the index

- Status: proposed
- Date: 2026-11-24
- Amends: [0007](0007-duplicate-detection-and-resolution.md) and [0020](0020-trash-from-duplicate-compare-and-errors.md) (what is checked before copies are trashed), [0001](0001-storage-model.md) and [0012](0012-libraries-and-portable-mode.md) (what a root may contain)

## Context

A review of the code that changes files (2026-11-24) found two gaps. Neither contradicts an earlier decision; both are rules the earlier ADRs assumed without stating.

1. **The copy being kept was never checked.** Resolving a duplicate group verified each copy it was about to trash, but not the copy the user chose to keep. If that copy had been removed or edited outside Miles since the last scan, every other copy still went to the Trash, leaving the Trash as the only place the content existed. The same held for "use this one" on a group of similar images (ADR 0020).
2. **Miles could index its own data.** A portable library usually sits on the drive it indexes ([PORTABLE.md](../PORTABLE.md)). Nothing stopped a root from containing the library folder, so the database, its thumbnails and its backups were indexed as the user's files: thumbnails were offered as duplicates of the photos, the database could be chosen for the Trash, and each scan wrote the database, which reported as a file event and started another scan.

## Decision

- **The kept copy is verified before anything is trashed in its favour.** When a plan names a copy to keep, the preview refuses unless that copy is at its indexed path, a plain file, with the indexed size and time. Applying checks that again and also reads the content: for an exact group the kept copy must be local and still have its recorded full hash, or nothing is trashed; for a similar-image group its content is checked when a hash is recorded. A failure changes nothing and says why. The check never downloads.
- **Miles' own folders are never indexed, even inside a root.** These are the open library's folder (database, thumbnails, backups, lock) and the holdback of originals (the boot volume's `Application Support/Miles/Holdback`; a drive's `.miles-holdback` was already skipped by name). The scanner recognises them by file identity, not by path. File events inside them start no scan. A root may contain such a folder, but may not be one or sit inside one.
- **Removing Miles' own files is never recursive.** `removeMilesOwnedFile` removes one file or one empty folder. Tidying an emptied holdback folder cannot take a file with it.
- **Previews follow the same placeholder rule as everything else.** A preview that reads content (rotation, standardization) checks the disk, not only the index, before reading, so a file iCloud has evicted since the last scan is skipped and not downloaded.

## Consequences

- A resolution reads the kept copy once more before it starts. For a large file that is a noticeable pause, accepted for the guarantee.
- A kept copy that is an iCloud placeholder can no longer be the basis for trashing exact copies when applying (the preview already refused it).
- Another registered library's folder inside this library's root is still indexed: the scanner knows only the open library. (Since 2026-11-30, IDX-8: the app and the CLI give the library the registry's folders, and they are skipped the same way.)
- Files already indexed from inside a library folder are marked missing by the next full scan and leave the index after the grace period.
