# Change Log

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
