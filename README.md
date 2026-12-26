# TagTeam

**TagTeam** is a 100% local macOS app and CLI for sports photographers that detects jersey numbers on athletes, filters by your team & libero jersey colors, sorts photos into `jersey_12/`, `jersey_2/`, etc. subfolders, and losslessly embeds IPTC/EXIF keywords—with zero generative AI and zero cloud uploads.

## Key Features
- **Deterministic Local Vision Pipeline:** Uses Apple `Vision` (`VNDetectHumanRectanglesRequest` + `VNDetectHumanBodyPoseRequest` + multi-pass torso-crop `VNRecognizeTextRequest` + smooth anti-aliased anchored digit-blob rescue) with `3200px` hardware-accelerated fast decoding (~0.35s/photo on Apple Silicon).
- **Live Team + Libero Jersey Color Filtering (Zero Re-Scan):** Samples each player’s jersey fabric color strictly outside the digit box in gym-shadow-aware CIE L\*a\*b\* space. Click any detected or filtered jersey chip below the preview to set your **Primary Team Color** or **Libero / 2nd Color** in 1 click—automatically filtering out opposing teams while keeping your libero and teammates.
- **Live Burst Sequence Sync (Zero Re-Scan):** Groups rapid-fire burst shots using EXIF `DateTimeOriginal` (+ sub-second timestamps) and bidirectionally propagates confirmed player tags onto overlapping, matching-color jerseys across adjacent frames—keeping consecutive burst frames consistent even when an arm, net tape, or slight body turn briefly hides a number.
- **Safe Copy / APFS Clone by Default (Optional Move):** Originals remain untouched; multi-player photos sorted into multiple jersey folders share disk blocks via macOS APFS copy-on-write cloning (zero extra SSD space). Undetected photos are skipped and left intact.
- **Lossless Metadata Tagging:** Injects `jersey_12` and `#12` IPTC/XMP Keywords + EXIF `UserComment` into JPEGs using `CGImageDestinationCopyImageSource` **without re-encoding pixels**, and supports Adobe `.xmp` sidecars (ready for future Sony `.ARW` RAW pre-import workflows).
- **Interactive Darkroom Review & Automatic Logs:** Filter by `All`, `Matched`, `Filtered`, `Undetected`, or individual jersey numbers (`#4`, `#9`, `#10`…), fix tricky shots with 1-second manual tags, and review full per-photo diagnostics automatically saved to `~/Library/Logs/TagTeam/latest.log` (`⇧⌘L`).

## Building & Installing from Source
```bash
# Run unit tests
swift test

# Build Universal macOS App (dist/TagTeam.app) & CLI (dist/tagteam)
./scripts/build-app.sh

# Install locally
cp -R dist/TagTeam.app /Applications/
cp dist/tagteam /opt/homebrew/bin/tagteam
```

## CLI Usage
```bash
# Dry-run analysis without copying/moving files
tagteam ~/Photos/VolleyballMatch --dry-run

# Filter to your team & libero jersey colors + roster
tagteam ~/Photos/VolleyballMatch --team-color "#41617A" --libero-color "#0C1228" --roster "2,4,6,7,9,10"

# Sort using safe APFS copy + lossless IPTC/EXIF metadata
tagteam ~/Photos/VolleyballMatch --mode copy --metadata iptc
```
