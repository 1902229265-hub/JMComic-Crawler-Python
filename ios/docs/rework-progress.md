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
