# 0024. Tags from what documents say

- Status: proposed
- Date: 2026-11-30
- Amends: [0010](0010-tagging-sources.md) and [0015](0015-ai-layers-and-fingerprints.md) (which files layers 3 and 4 read, and what they read from them)
- Spec: AUT-13 in [SPEC.md](../SPEC.md), agreed 2026-11-25; AUT-12 (storing the text) stays deferred

## Context

Layers 3 and 4 read images and plain-text files only (ADR 0015). Documents, writing and ideas are a stated use of Miles, and most of them are PDF, RTF, Word, Pages-era exports, OpenDocument, HTML or Markdown, so today they get only the metadata and folder-rule tags. On 2026-11-25 you chose to have Miles read what documents say and suggest tags from it, without storing the text (storing it is AUT-12, deferred, about 1 GB per 100,000 documents).

## Decision

- **What is read.** Layers 3 and 4 also take documents: PDF (its text layer), RTF and RTFD, Word (`.doc`, `.docx`), OpenDocument text (`.odt`), HTML and web archives, and Markdown (as plain text, which it already is). For a PDF with no text layer (a scan), and for images, the text recognized on the page or picture is used too. Pages, Keynote and Numbers files are not read: their formats have no system reader, and Quick Look previews are not text.
- **How it is read.** On the Mac, by system frameworks only: PDFKit for PDFs, the system's attributed-string document readers for RTF, Word, OpenDocument and HTML, and Vision text recognition for scans and images. Text extraction lives in `MilesAI` (it needs PDFKit and the AppKit document readers, which `MilesCore` may not import), behind the provider protocol as a step before the providers run. Nothing leaves the Mac.
- **How much is read.** At most the first 64 KB of text and the first 10 pages of a PDF (recognition of scanned pages is slower, so at most 3), which is enough for language, entities and a model's summary tags. Long documents are tagged from their opening.
- **What it suggests.** The same tags and namespaces as for plain text today (`language:`, `person:`, `place:`, `org:` from layer 3; the model's tags from layer 4 where the root turned it on for documents), as suggestions in the review queue like every AI tag. A document with readable text also gets `content:text`, as an image with writing does.
- **The text is used and discarded.** It is held in memory for the one job and not written anywhere: not to the database, not to a cache, not to the logs.
- **Same safety as every content read.** Local files only, checked on disk just before reading, never a download; a file changed since it was indexed is skipped and queued again by the next scan. A document that cannot be read (damaged, encrypted, an unknown variant) gets no content tags; the job does not retry it until the file changes.
- **When it runs.** Documents join the kinds layer 3 runs on in every root. Layer 4 runs on documents only where a root has switched it on for the `document` kind, which is off by default. A new extractor or limit bumps the providers' version, so documents are read once more.

## Consequences

- Every local document in every root is read once by layer 3. On a large Documents folder that is a long background pass; the queue's throttling (ADR 0003) applies.
- Search does not find words inside documents; only the suggested tags do. Full-text search is AUT-12 and SRC-8, deferred.
- `MilesAI` gains a dependency on PDFKit and on AppKit's document readers. `MilesCore` is unchanged.
- Recognizing scanned pages is the slowest part, so it is capped at 3 pages. Scans whose subject is on a later page are tagged from their first pages.
