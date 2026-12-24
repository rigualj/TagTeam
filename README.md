# TagTeam

**TagTeam** is a 100% local macOS app and CLI for sports photographers that detects jersey numbers on athletes, sorts photos into `jersey_12/`, `jersey_2/`, etc. subfolders, and losslessly embeds IPTC/EXIF keywords—with zero generative AI and zero cloud uploads.

## Key Features
- **Deterministic Local Vision Pipeline:** Uses Apple `Vision` (`VNDetectHumanRectanglesRequest` + `VNDetectHumanBodyPoseRequest` + full-resolution torso-crop `VNRecognizeTextRequest`) with automatic torso deskewing and a contrast-enhanced second pass for tricky gym lighting and volleyball nets.
- **Safe Copy / APFS Clone by Default (Optional Move):** Originals remain untouched; multi-player photos sorted into multiple jersey folders share disk blocks via macOS APFS copy-on-write cloning (zero extra SSD space). Undetected photos are skipped and left intact.
- **Lossless Metadata Tagging:** Injects `jersey_12` and `#12` IPTC Keywords + EXIF UserComment into JPEGs using `CGImageDestinationCopyImageSource` **without re-encoding pixels**, and supports Adobe `.xmp` sidecars (ready for future Sony `.ARW` RAW pre-import workflows).
- **Interactive Review & Fix Darkroom:** Inspect player bounding boxes, filter by jersey number or `Undetected`, quickly remove false positives or manually tag tricky through-the-net shots, then sort in one click.
- **Optional Team Roster Filter:** Enter your team’s jersey numbers (e.g. `2, 4, 7, 11, 12, 15`) to filter out opponent jerseys and gym signage.

## Building & Running
```bash
# Run tests
swift test

# Build Universal macOS App (dist/TagTeam.app) & CLI (dist/tagteam)
./scripts/build-app.sh

# CLI quick test (dry run without modifying files)
./dist/tagteam ~/Photos/VolleyballMatch --dry-run
```
