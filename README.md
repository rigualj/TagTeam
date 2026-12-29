# TagTeam

**TagTeam** is a 100% local, zero-generative-AI macOS app and CLI built for sports photographers. Point it at a tournament folder and it detects jersey numbers on athletes, filters out opposing teams by jersey color, bridges burst captures, sorts photos into `jersey_12/`, `jersey_2/`, etc. subfolders, and losslessly embeds IPTC/EXIF keywords—without re-compressing a single pixel or uploading a single photo.

![TagTeam macOS app preview showing local jersey detection, multi-day team color filtering, and Burst Sequence Sync](docs/screenshot.jpg)

---

## Download & Install (macOS 14+ · Universal Apple Silicon & Intel)

1. Download the latest **`TagTeam-vX.Y.Z-macOS.dmg`** from [**GitHub Releases**](https://github.com/rigualj/TagTeam/releases/latest).
2. Double-click the `.dmg` and drag **TagTeam.app** into your **Applications** folder.
3. **First-time macOS Gatekeeper notice:** Because TagTeam is distributed directly without a paid Apple Developer ID certificate, macOS may show a warning on first launch. To open it:
   - Open **System Settings → Privacy & Security**, scroll down, and click **Open Anyway** next to *TagTeam*, **or**
   - Run this once in Terminal:
     ```bash
     xattr -cr /Applications/TagTeam.app
     ```
4. *(Optional CLI)* To use `tagteam` from Terminal, copy the `tagteam` binary from the DMG into `/opt/homebrew/bin/tagteam` (Apple Silicon) or `/usr/local/bin/tagteam` (Intel).

---

## Key Features

- **100% Local Deterministic Vision Pipeline** — Zero external dependencies and zero cloud/generative AI; built natively on Apple `Vision`, `Accelerate`, `CoreGraphics`, `CoreText`, and `ImageIO`:
  1. **Fast Hardware Decode (`3200px`)** — Decodes full-resolution sports JPEGs ~3× faster (~0.35s/photo on Apple Silicon) with optional native-resolution mode.
  2. **Body Pose + Human Detection** — Isolates each athlete's chest/back torso crop with automatic deskewing for diving or leaning action shots.
  3. **Multi-Pass Jersey OCR + Digit-Blob Rescue** — Runs unrotated native + white-padded English-locked `VNRecognizeTextRequest` plus a smooth anti-aliased `"NO."`-anchored digit-blob pass to reliably read standalone single digits (`#1`, `#3`, `#5`, `#7`, `#9`) even through volleyball nets.
  4. **Focus-Prioritized Subject Ranking** — Weights optical sharpness alongside torso size so in-focus players beat large blurry foreground passers-by.
- **Multi-Day Team & Libero Jersey Color Filter (Zero Re-Scan)** — Samples each athlete's jersey fabric color strictly outside the digit box in gym-shadow-aware CIE L\*a\*b\* space. Add up to 6 jersey colors (multi-day tournament kits + libero) with 1 click on any detected or `(filtered)` jersey chip below the preview—opposing teams vanish instantaneously without re-scanning.
- **Live Burst Sequence Sync (Zero Re-Scan)** — Groups rapid-fire burst frames using EXIF `DateTimeOriginal` (+ sub-second timestamps) and bidirectionally propagates confirmed jersey numbers onto overlapping, matching-color player torsos across consecutive frames. Keeps burst shots consistent even when an arm, net tape, or body turn briefly hides a number.
- **Safe Copy / APFS Clone & Overwrite Protection** — Originals stay untouched; multi-player photos routed into multiple `jersey_XX/` folders share disk blocks via macOS APFS copy-on-write cloning (zero extra SSD space). **Skip Existing** is the safe default so hand-edited copies are never overwritten—or choose **Keep Both (`_2`, `_3`)** or explicit **Overwrite**. Undetected and filtered-out photos are left intact.
- **Lossless Metadata Tagging** — Injects `jersey_12` and `#12` into IPTC/XMP Keywords (`dc:subject`) and EXIF `UserComment` using `CGImageDestinationCopyImageSource` **without re-encoding JPEG pixels**, plus optional Adobe `.xmp` sidecars (ready for future RAW pre-import workflows).
- **Darkroom Review, Keyboard Browsing & Audit Logs** — Filter by `All`, `Matched`, `Filtered`, `Undetected`, or individual jersey numbers (`#4`, `#9`, `#10`…), browse with `←` / `→` arrow keys, add/remove manual tags in 1 second, and inspect full scan/sort diagnostics automatically saved to `~/Library/Logs/TagTeam/latest.log` (`⇧⌘L`).

---

## CLI Usage

```bash
# Dry-run analysis without copying or moving files
tagteam ~/Photos/VolleyballTournament --dry-run

# Filter to multi-day team & libero jersey colors + optional roster
tagteam ~/Photos/VolleyballTournament \
  --team-color "#41617A" \
  --team-color "#0C1228" \
  --libero-color white \
  --roster "1,2,3,4,5,6,7,8,9,10"

# Sort using safe APFS copy + lossless IPTC/EXIF metadata (skips existing files by default; or use --on-conflict rename|overwrite)
tagteam ~/Photos/VolleyballTournament --mode copy --on-conflict skip --metadata iptc

# Adjust or disable Burst Sequence Sync
tagteam ~/Photos/VolleyballTournament --burst-window 2.0 --dry-run
tagteam ~/Photos/VolleyballTournament --no-burst-sync --dry-run
```

---

## Building from Source

```bash
# Run unit tests
swift test

# Build Universal macOS App (dist/TagTeam.app), CLI (dist/tagteam), DMG, and ZIP
./scripts/build-app.sh

# Install locally
cp -R dist/TagTeam.app /Applications/
cp dist/tagteam /opt/homebrew/bin/tagteam

# Optional: measure precision/recall against a local ground-truth JSON manifest
swift scripts/benchmark-accuracy.swift ~/Photos/Tournament ./truth.json --team-color "#41617A"
```

Automated CI & Releases: pushes and pull requests to `main` run `swift test` and `swift build -c release` via [ci.yml](.github/workflows/ci.yml); pushing any version tag (e.g. `git tag v1.1.0 && git push origin v1.1.0`) triggers [release.yml](.github/workflows/release.yml) to build and publish a Universal macOS DMG + ZIP automatically.

---

## License

MIT — see [LICENSE](LICENSE).
