# SmartShrink

Offline, native Apple Silicon (`arm64`, macOS 14+) photo and video compression app built in pure Swift / SwiftUI.

Drop individual files, multiple folders, or 10,000+ mixed media items — SmartShrink preserves original resolution, frame rate, HDR (HLG/HDR10/Dolby Vision), color profiles, EXIF/GPS metadata, and file timestamps while skipping anything that cannot shrink by at least **20%**.

## Features

- **Photo Compression (ImageIO & CoreImage, 100% offline):**
  - `Photo: HEIC (Best)` — hardware HEIC encoding (`q=84%`, screenshots `q=82%`, RAW → 10-bit Display P3 HEIC `q=88%`).
  - `Photo: JPEG (Compact)` — universal `.jpg` output (auto-preserves alpha transparency via HEIC when needed).
  - `HEIC → JPG (Convert)` — batch convert `.heic/.heif` (including `*_shrunk.heic`) back to high-fidelity `.jpg` (`q=92%`).
  - Protects Apple HDR Gain Map HEICs (`>5 MB`), animated images (GIF/APNG/WebP/HEICS), and tiny files (`<120 KB`).
- **Video Compression (HandBrakeCLI):**
  - `Video: Hardware x265 (快・日常推薦)` — Apple Silicon VideoToolbox (`vt_h265` / `vt_h265_10bit`).
  - `Video: CPU x265 (慢・體積更小)` — software `x265` / `x265_10bit` (`medium` preset).
  - Automatically downloads and verifies the official Apple-signed `HandBrakeCLI` release only if not already installed.
  - Preserves original resolution, VFR frame rate, HDR, markers, text subtitles, and compatible audio tracks (`aac/ac3/eac3/mp3` copy, others → `ca_aac`).
- **Safe Batch Organization:**
  - Shrunk outputs sit right next to originals (or inside a custom output folder) with collision-free naming.
  - Skipped files move into `untouched/` preserving relative subfolder structure.
  - Corrupt / unreadable media move into `error/` preserving relative subfolder structure (disk-full/system errors never move healthy originals).
  - Live Photo `.mov` motion companions are safely moved to Trash while keeping the `.heic` still.
  - **Pause & Resume:** Clicking **停止批次 (Stop)** safely pauses the run and preserves the pending queue and completed results so **繼續批次 (Resume)** picks right back up without re-scanning folders. Closing the app, crashing, or rebooting clears unfinished temp files immediately.
  - **Low Space Mode (session-only, defaults OFF every launch):** After each verified output, moves the original to Trash and attempts permanent deletion (reminds you at 3 and 10 items if macOS TCC blocks emptying Trash).
  - **Move Shrunk → REVIEWED:** One-click idempotent move of shrunk outputs into `REVIEWED/` (never nests `REVIEWED/REVIEWED`).
- **Built for Scale (10,000+ Files):**
  - Bounded 4-worker photo pool with strict `autoreleasepool`, non-caching `CIContext`, O(N) directory scanner, throttled 8 Hz virtualized UI, and crash-journal write coalescing.

## Build from Source

Requires macOS 14+ on Apple Silicon and Xcode Command Line Tools (`swiftc`).

```bash
chmod +x build.sh
./build.sh
```

This outputs:
- `build/SmartShrink.app`
- `SmartShrink-4.1.dmg` (containing `SmartShrink.app`, `Applications` symlink, Traditional Chinese `readme.txt`, and `READ ME - 如何開啟 (If Blocked).txt`)

## First Launch (Unsigned App / Gatekeeper)

If macOS displays *"Apple could not verify SmartShrink"*:

1. Click **Done**, then open **System Settings → Privacy & Security**.
2. Scroll down and click **Open Anyway** next to SmartShrink.
3. Or run in Terminal:
   ```bash
   xattr -cr /Applications/SmartShrink.app
   ```

## License

MIT
