# SmartShrink This ai-made app is GUI-only, not Agent Friendly, no CLI support. you cant even "-open a" this shit

SSDs are VERY expensive (written Dec 23, 2026). A 30-second home video from your iPhone or Android does not need to eat 4 GB of storage. Throw everything into SmartShrink and let Apple’s hardware-accelerated Media Engine shrink the f*** out of it. Keep the important memories, the unimportant ones, and even the blurry, shaky, out-of-focus disasters. You were never going to delete them anyway — now they just take up less space.

Offline, native Apple Silicon (`arm64`, macOS 14+) GUI photo and video compression app built in pure Swift / SwiftUI.

Drop individual files, multiple folders, or 10,000+ mixed items — SmartShrink skips files that cannot shrink by at least **20%**, routes outputs and skipped/errored originals cleanly per dropped folder, and never deletes your original files.

## Folder Organization (Per Dropped `MainFolder/`)

Every dropped folder (and any extra folders added mid-run) keeps its own independent structure preserving relative subfolders:

- `MainFolder/` — **Originals of actually compressed items stay here.**
- `MainFolder/Exported/` — **Compressed outputs** (`*_shrunk.<ext>` or converted `.jpg`), preserving subfolder structure.
- `MainFolder/Untouched/` — **Skipped & non-compressible items**, moved here immediately once skipped (saves `<20%`, tiny images, `<5 MB` HEIC, multi-frame / HDR Gain Map / Depth photos, Dolby Vision / HDR10+ best-effort / font-attachment / Slo-Mo / Cinematic / already-efficient videos, **RAW files**, **Live Photo `.mov`**, and **non-media files**).
- `MainFolder/Error/` — **Corrupt / unreadable / failed media files** (system errors like low disk space or an unplugged external drive auto-pause and leave originals untouched in place).

After a batch finishes (excluding hidden files like `.DS_Store` and symlinks):
1. `MainFolder/` contains **only** the originals of files that were actually compressed.
2. `Exported/` + `Untouched/` + `Error/` item counts equal **100%** of the original item count.
3. Re-dropping an already-processed folder detects fresh outputs in `Exported/` and leaves their originals in `MainFolder/`.

## Features

- **Photo Compression (ImageIO & CoreImage, 100% offline):**
  - `Photo: HEIC (Best)` — hardware HEIC encoding (`q=84%`, screenshots `q=82%`) with full pixel-decode verification + EXIF/GPS/Orientation checks.
  - `Photo: JPEG (Compact)` — universal `.jpg` output (auto-preserves alpha transparency via HEIC when needed).
  - `HEIC → JPG (Convert)` — batch convert `.heic/.heif` back to high-fidelity `.jpg` (`q=92%`; does not preserve Depth Maps or HDR Gain Maps).
- **Video Compression (HandBrakeCLI):**
  - `Video: Hardware x265 (快・日常推薦)` — Apple Silicon VideoToolbox (`vt_h265` / `vt_h265_10bit`).
  - `Video: CPU x265 (慢・體積更小)` — software `x265` / `x265_10bit` (`medium` preset).
  - Optional **2 simultaneous videos** toggle in the Options popover (off by default, Hardware x265 only) for Max/Ultra chips with 2+ hardware encode engines.
  - Automatically downloads and verifies the official Developer ID-signed `HandBrakeCLI` release (`TeamIdentifier=5X9DE89KYV`); ad-hoc builds (such as Homebrew's) are ignored and re-verified before launch.
  - Default-skips Dolby Vision, attachment/font tracks, and best-effort detected HDR10+ videos.
  - Compatible audio tracks (`aac/ac3/eac3/mp3`) are copied when supported, others converted to `ca_aac`.
- **Safe Batch Control & Scale (10,000+ Files):**
  - **Undo Last Moves (`復原上次搬移`):** Restores the latest batch of moves from `Untouched/` and `Error/` without overwriting existing files.
  - **Pause & Resume:** Safely pauses `HandBrakeCLI` (1 or 2 processes) and photo workers while preserving the queue and completed results.
  - Bounded 4-worker photo pool with strict `autoreleasepool`, non-caching `CIContext`, O(N) directory scanner, throttled 8 Hz virtualized UI, and fixed-slot crash temp cleanup.

## Build from Source

Requires macOS 14+ on Apple Silicon and Xcode Command Line Tools (`swiftc`).

```bash
chmod +x build.sh
./build.sh
```

Outputs:
- `build/SmartShrink.app`
- `SmartShrink-<VERSION>.dmg` (contains `SmartShrink.app`, `Applications` symlink, Traditional Chinese `readme.txt`, and `READ ME - 如何開啟 (If Blocked).txt`)

## First Launch (Ad-Hoc Signed / Not Notarized)

Local builds with `./build.sh` are **ad-hoc signed with Hardened Runtime** and are **not notarized** with an Apple Developer ID certificate:
1. Double-click **SmartShrink.app** and click **Done** on the Gatekeeper dialog.
2. Open **System Settings → Privacy & Security** and click **Open Anyway** next to SmartShrink.
3. Confirm with your password or Touch ID.

## License

MIT
