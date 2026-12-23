# SmartShrink This ai-made app is GUI-only, not Agent Friendly, no CLI support. you cant even "-open a" this shit

SSDs are VERY expensive (written Dec 23, 2026). A 30-second home video from your iPhone or Android does not need to eat 4 GB of storage. Throw everything into SmartShrink and let Apple’s hardware-accelerated Media Engine shrink the f*** out of it. Keep the important memories, the unimportant ones, and even the blurry, shaky, out-of-focus disasters. You were never going to delete them anyway — now they just take up less space.

Offline, native Apple Silicon (`arm64`, macOS 14+) photo and video compression app built in pure Swift / SwiftUI.

Drop individual files, multiple folders, or 10,000+ mixed media items — SmartShrink skips files that cannot shrink by at least **20%**, skips Dolby Vision / attachment fonts / multi-frame / auxiliary-data photos by default, and checks output integrity before Low Space Trash moves. *(Note: HDR10+ detection via HandBrake scan is best-effort; HEIC → JPG Convert does not preserve Depth Maps or HDR Gain Maps.)*

## Features

- **Photo Compression (ImageIO & CoreImage, 100% offline):**
  - `Photo: HEIC (Best)` — hardware HEIC encoding (`q=84%`, screenshots `q=82%`). RAW files are ignored and untouched.
  - `Photo: JPEG (Compact)` — universal `.jpg` output (auto-preserves alpha transparency via HEIC when needed).
  - `HEIC → JPG (Convert)` — batch convert `.heic/.heif` (including `*_shrunk.heic`) back to high-fidelity `.jpg` (`q=92%`).
  - Protects Apple HDR Gain Map HEICs (`>5 MB`), animated images (GIF/APNG/WebP/HEICS), and tiny files (`<120 KB`).
- **Video Compression (HandBrakeCLI):**
  - `Video: Hardware x265 (快・日常推薦)` — Apple Silicon VideoToolbox (`vt_h265` / `vt_h265_10bit`).
  - `Video: CPU x265 (慢・體積更小)` — software `x265` / `x265_10bit` (`medium` preset).
  - Automatically downloads and verifies the official Developer ID-signed `HandBrakeCLI` release (`TeamIdentifier=5X9DE89KYV`). Ad-hoc builds (such as Homebrew's `HandBrakeCLI`) are ignored for security and re-verified before launch.
  - Default-skips Dolby Vision, attachment/font tracks, and best-effort detected HDR10+ videos so unpreservable data is not silently dropped.
  - Compatible audio tracks (`aac/ac3/eac3/mp3`) are copied when supported, others converted to `ca_aac`.
- **Safe Batch Organization:**
  - Shrunk outputs sit right next to originals (or inside a custom output folder) with collision-free naming.
  - Skipped files move into `untouched/` preserving relative subfolder structure.
  - Corrupt / unreadable media move into `error/` preserving relative subfolder structure (disk-full/system errors never move healthy originals).
  - Live Photo `.mov` motion companions are queued and moved safely to `livephoto/` (preserving subfolder structure, never trashed or deleted) while keeping the `.heic` still processed normally.
  - **Undo Last Moves (`復原上次搬移`):** Tracks batch moves into `untouched/`, `error/`, and `livephoto/` and restores them without overwriting existing files.
  - **Pause & Resume:** Clicking **停止批次 (Stop)** safely pauses the run and preserves the pending queue and completed results so **繼續批次 (Resume)** picks right back up without re-scanning folders. Closing the app, crashing, or rebooting clears only this instance's registered temp files immediately.
  - **Low Space Mode (session-only, defaults OFF every launch):** After each verified output, moves the original to macOS Trash only (never permanently deletes, never empties Trash). Reminds you manually at cumulative item #3 and #10, and auto-pauses immediately if free disk space drops below the safety threshold.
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

## First Launch (Ad-Hoc Signed / Not Notarized)

Release builds built locally with `./build.sh` are **ad-hoc signed with Hardened Runtime** and are **not notarized** with an Apple Developer ID certificate. Because of this:
- macOS Gatekeeper may block the first launch on a new Mac.
- Rebuilding or replacing the app can cause macOS to re-prompt for folder access permissions.

To open SmartShrink using the standard macOS flow:

1. Double-click **SmartShrink.app** and click **Done** on the Gatekeeper dialog.
2. Open **System Settings → Privacy & Security**.
3. Scroll down to the Security section and click **Open Anyway** next to SmartShrink.
4. Confirm with your password or Touch ID. After that, SmartShrink opens normally with a double-click.

## License

MIT
