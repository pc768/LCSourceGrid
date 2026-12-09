# Change Log

## build-48 (2026-12-09)

### Export-panel diagnosis
- Added a temporary count label shown only when the export list is empty: passed apps, final export apps, and source apps.
- This identifies whether the passed array is empty, the merged export array is cleared, or source apps have not loaded.
- Existing leading swipe share and trailing delete actions remain unchanged.

### Build artifact
- Release: https://github.com/pc768/LCSourceGrid/releases/tag/build-48
- Mach-O 64-bit arm64 dynamically linked shared library.
- Size: 346,936 bytes.
- SHA-256: f9eafc43ca4e076c54691daad65eedb712e6c0447fec9e1fa4bea8f149320f8f
- Source SHA-256: 8b3514e2dcf4207c4d2aa485b1a896757e359085e6c602efd92f3a9e8d158a22

## build-46 (2026-12-09)

### Export list synchronization
- The export panel keeps the apps passed from the current source or update list instead of depending on a fresh source reload.
- The list repopulates after the panel appears; if the merged source list is empty, it falls back to the originally passed apps.
- The export table row height and action bar layout are fixed to avoid rows collapsing or being hidden.

### Swipe actions
- The leading swipe share action remains available: downloaded IPAs open the system share sheet directly; undownloaded apps prompt a download first.
- Delete cancels the active download, removes the matching local IPA, and clears matching pending-install queue entries.

### Build artifact
- Release: https://github.com/pc768/LCSourceGrid/releases/tag/build-46
- Mach-O 64-bit arm64 dynamically linked shared library.
- Size: 346,640 bytes.
- SHA-256: 31e65a13bd9e775e923178012482d5749767635789fb9fba4a3e64a577518aaa

## build-44 (2026-12-09)

### Export list
- Rebuild the export list after source data finishes refreshing.
- Merge the initially displayed apps, pending-update apps, all repository apps, and downloaded IPAs already on disk.
- Deduplicate by Bundle ID; fall back to app name when Bundle ID is missing.
- Keep downloaded-but-not-installed IPAs visible in the export list.

### Swipe actions
- Keep the leading swipe share action: a downloaded IPA opens the system share sheet directly; an undownloaded app prompts the user to download first.
- The trailing delete action cancels the active download, removes the matching local IPA, and clears the matching pending-install queue entries.

### Build artifact
- Release: https://github.com/pc768/LCSourceGrid/releases/tag/build-44
- Mach-O 64-bit arm64 dynamically linked shared library.
- Size: 346,712 bytes.
- SHA-256: 454952c7f736e87df3ead01d308bc0c405c0894c93c32e3adc80b75ca0cea4af
