# Pocket JM integrated rework — internal checkpoint
Baseline: 8fee0ca71f166a38f9f662c16e3fcefd4f744f02; branch pocketjm-ios-integrated-rework.
User authorized the entire plan; do not merge master, publish a Release, or hand off intermediate IPAs. Version still 1.8.0 internally.
 
## Implemented, not yet proven on iOS
- Archive metadata and checksums, directory picker and safe directory/ZIP/CBZ import, old archive compatibility, share-file retention.
- One numbered download screen for persistent system transfers. Default uses background session from start, so no cancel/requeue on normal foreground/background transition. Explicit legacy high-speed foreground mode and partial-book resume are preserved. Not seamless handoff from legacy foreground mode.
- Background connection ceiling 4 -> 8 (test hypothesis; iOS controls actual). Successful transfers avoid duplicate manifest writes, byte totals tracked incrementally, decoded files validated then moved, file stamp checkpoints allow reuse after interrupted restore. Stamps are advisory for app-owned immutable files; restored image is revalidated.
- Stage timings and rate shown; old job records missing new timing fields still decode.
- Vision region coordinates, local Translation text overlap preview, original/translation list, bounded local cache. No original image modification.
- User-authorized HTTPS OPDS Atom/JSON browsing/search support and ZIP/CBZ URL import; no cookies or cross-origin forwarding; passwords only in current view. Public commercial Chinese source not confirmed or added. Real Komga/Kavita interoperability still unverified.
 
## Tests
Local Linux Python 7 + Node 8 pass. Swift/iOS tests cannot be executed here. Added simulator archive/dir order, extracted manifest, missing page, OPDS parser/URL security smoke coverage; execution must be verified in CI. 
Synthetic filesystem microbenchmark (5 paired repetitions, 256 KiB/page; Linux, no network/decode): initial SHA-checkpoint design +70–89% time, revised file stamp design medians 30 pages 10.4 -> 8.9 ms; 100 pages 39.4 -> 29.5 ms; 300 pages 139.5 -> 107.4 ms. Not real iPhone throughput or memory proof.
 
## Next
1. Run internal integration CI once on new branch and inspect exact logs. Fix compile/test defects, preserve all tests and macos-26-intel/Xcode 26.3. Do not call build success final validation.
2. Confirm background state transitions, actual task/restore tests including resume and network interruption; add additional controlled network/performance coverage where feasible. Real phone and Files provider are pending, do not invent.
3. Confirm OPDS source interoperability and translation quality, test representative authorized non-sensitive fixtures. Improve only as necessary.
4. On actual completion choose version, build single final candidate; no Release. Report evidence and unresolved limitations. Do not send intermediate IPA.

## Second review (2026-12-29)
- Internal run 52321606607 attempt 1: Linux models/15 offline tests succeeded; IPA job canceled before any step (logs unavailable, 404 BlobNotFound). No code failure demonstrated. Retried IPA job once; attempt 2 obtained macOS runner and reached simulator boot. Do not count pending build as successful.
- Local follow-up changes (not yet pushed as of this note): older background job migration, raw-file missing recovery, checkpoint validation fallback/reuse tests, manual pause honored, PDF title and page-count checks, OPDS title fallback, synthetic English OCR + translation cache smoke test (actual translation not exercised).
- Local Python 7/7, Node 8/8 pass after review. Pending Swift tests require macOS build. Push follow-up after reading attempt 2 result, to avoid overlapping builds.


## Source integration gate (2026-12-29)
- Previous attempt 2 reached physical-device compilation, failed in Tools.swift:319:24 (“the compiler is unable to type-check this expression in reasonable time”). Split region-overlay View and concretely typed CGFloat geometry. No Swift tests/IPA produced by that run.
- Added single-decoder foreground preparation of already downloaded pages; system transfers continue independently. No new preparation begins on serious/critical thermal state, low power, or while app inactive. Checkpointed pages reused during final save; final publication only once all pages validated. After restart, deferred restore safely reuses checkpoints; no claim of unlimited background CPU.
- Reconnection race, stale completion, retry error domain, cancellation, and automatic save after completed transfers addressed. Added simulator assertions for pause/retry/thermal decisions, out-of-order preparation and checkpoint reuse. These Swift tests have not run yet.
- Import/export: image source completeness, bounded entry scan, cancellation and cleanup, valid-image replacement checksum failure fixture. OPDS: strict JSON shape, localized title, server search results no longer locally filtered again. Translation: distinguish partial results. No AI model/cache/prefetch changes.
- Re-ran all 7 Python and 8 Node offline tests: passed; git diff --check passed. Latest controlled filesystem microbenchmark (5 paired runs, 256 KiB/page): 30 pages 10.6→10.7 ms (+1.4%); 100 pages 33.0→30.2 ms (-8.4%); 300 pages 103.6→91.1 ms (-12.0%). Earlier measurements vary. These numbers do not measure actual iOS network/decode, pipeline gain, CPU, memory, or lock-screen behavior.
- Candidate version 1.9.0 (build 17): minor version bump because integrated download, translation/source and archive UX features. No Release or master merge. Candidate artifact only after full CI succeeds; previous artifacts are not final.
- Remaining verification requires Xcode: compile, existing full simulator regression plus new fixtures; actual iPhone transfer speed, lock screen, thermal, filesystem-provider import/export, real OPDS interoperability and language pack/translation quality require device/network. No claim that build success equates to user acceptance.
