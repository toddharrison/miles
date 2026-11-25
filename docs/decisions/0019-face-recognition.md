# 0019. Face recognition

- Status: accepted. Implementation starts with the evaluation gate; the rest waits on its result
- Date: 2026-11-07
- Amends: [0010](0010-tagging-sources.md) (it said face identification would be a separate decision; this is that decision)

## Context

The user wants Miles to recognize people in photos. ADR 0003 requires all AI to be on-device and behind the provider protocol, ADR 0010 sends AI results to the review queue, and ADR 0015 fixed the layers and providers. Face data is biometric-style personal data, so storage, opt-in and deletion need to be explicit.

Checking what the platform offers matters here. Apple's Vision framework detects faces (rectangles, landmarks, quality) and can compute a **feature print** for any image. It has **no face-recognition embedding API**: a feature print of a face crop describes the picture, not the person, so it is weaker at telling people apart than a dedicated face model. Quality must be measured on the user's own photos before this ships.

## Decision

**Scope.** Detect faces in local images, group look-alike faces into unnamed clusters, let the user name a cluster, and suggest that name for matching faces elsewhere. Miles never identifies anyone on its own: a name exists only because the user typed it, and every suggested match goes through review.

**Provider.** A new `FaceProvider` in `MilesAI` behind the provider protocol, default implementation on Vision: face rectangles and quality, then a feature print of each aligned face crop. On-device only (ADR 0003, 0015). A dedicated Core ML face-embedding model is a possible later provider and needs its own ADR, because it means shipping a model.

**Opt-in.** Off by default, per root (`root.faces`, like layer 4). Nothing is detected in a root that has not turned it on. Turning it off stops new detection; it does not delete anything (see Deletion).

**Detection and grouping.**
- A background job `detect-faces` (same queue and conditions as the other layers) runs on local, unchanged images only, never downloads. It stores one `face` row per face above a minimum quality.
- Clustering is a batch step after detection, not a per-file job: faces whose prints are within a distance threshold join one cluster (connected components with banded buckets, as for near-duplicates). The threshold is a constant tuned on real photos. Faces too small or blurry to compare are kept but never clustered.
- Unnamed clusters appear in a People view as "Person 1, 2, …". They are not tags and not searchable until named.

**Naming and matching.**
- The user names a cluster once. Naming creates a `person` row and accepts that cluster's faces for it.
- Other faces close to a named person are **suggested**, with a confidence, in the review queue (same accept and reject actions; accept-all-above-threshold works, but there is **no auto-accept for faces**: a wrong name on a person is worse than a wrong subject tag).
- Reject is permanent for that face and person, like any rejected suggestion (ADR 0008).
- Merging two clusters, splitting a face out, and renaming a person are user actions.

**Tags.** An accepted face adds the tag `person:<name>` to its file (source `ai` if accepted from a suggestion, `user` if the user named or assigned it). `person:` is also the namespace ADR 0015 uses for named entities found in text, so `person:alice` finds both photos of Alice and documents that mention her; this overlap is intended. Removing the last accepted face for a person from a file removes the tag that face added, never a tag the user added by hand.

**Storage and privacy.**
- Face rectangles and feature prints live only in the library database, never in the JSON tag export and never outside the Mac. The database snapshot of ADR 0005 contains them because it is a copy of the database; a portable library carries them with it.
- Detection results are derived data: they can always be rebuilt from the files, so a lost snapshot loses effort, not information. Person names and accepted `person:` tags are not derived and are included in the tag export.
- No face data is read, written or shown for a root that has faces off.

**Deletion.** "Forget all faces" (global, or per root) deletes `face` rows and prints but keeps `person` names and the tags already accepted. Removing a root removes its faces. Deleting a person removes the name and the tags it added, after a preview.

**Evaluation gate.** Before the UI is built, a CLI command reports, on a folder the user chooses, the clusters found and how many faces land in a cluster with different people. The feature-print approach ships only if the user judges the result useful. If it is not, this ADR is superseded by one that adds a dedicated embedding provider.

## Consequences

- Accuracy will be uneven: more wrong merges and splits than a dedicated face model gives. Review, manual merge and split, and the lack of auto-accept are what make that tolerable.
- Faces add a table, a job kind and a root setting (a migration, with schema version gating per ADR 0012).
- Compute is meaningful on a large library, which is why it is opt-in per root and runs on the throttled queue.
- Face data is the most sensitive data Miles holds. The default is off, local only, deletable, and out of the human-readable export.

## Resolved questions

1. Face data **is included** in database snapshots (the snapshot is a copy of the database). It stays out of the JSON tag export.
2. Faces **share the `person:` namespace** with text entities.
3. A dedicated Core ML embedding model **is acceptable later** if feature prints prove too weak, under its own ADR.
