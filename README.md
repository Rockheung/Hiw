# Hiw

A native media browser for macOS on Apple Silicon (macOS 14+). It skims video and images in any location
Finder can resolve (local disks, SMB, AFP, NFS, FTP, WebDAV) and seeks through video by keyframe or by single frame,
including formats macOS cannot play itself, such as AV1/VP9 in WebM and MKV.

The app's interface is currently in Korean.

## Features

- **Browse**: a square-tile grid of a folder's videos and images. Hovering a tile enlarges it to the video's
  aspect ratio and plays it silently on loop. Each tile has a badge for format, codec, resolution class and bitrate.
- **Move between folders**: subfolders appear before the files, and a `..` tile leads to the parent folder. Folder
  navigation keeps the open video playing. A button in the top bar flattens the folder, showing the media of all its subfolders.
- **Open anything Finder can**: Hiw registers for Finder's *Open With* for videos, images and folders. *Open Location*
  (⌘L) takes a path or a `smb://`, `afp://`, `nfs://`, `ftp://` or `webdav://` URI and mounts the share through NetFS
  without opening a Finder window. Opening a single file lists its folder, so the neighboring files are one step away.
- **Frame-accurate seeking**: a keyframe filmstrip, previous/next keyframe and previous/next frame. A seek bar
  shows hover previews, keyframe ticks and a proxy map (how much of the file is ready for instant seeking, and at
  what resolution: closer to the original is drawn in the accent color, smaller proxies lighter).
- **Trackpad scrubbing**: a two-finger swipe scrubs the video. The base gain is 0.05 s per point (observed in
  QuickTime Player), and it falls along a continuous curve as the swipe slows, down to one frame per point at the slowest.
  Hold Shift for 1/6 speed. Playback pauses during a gesture and resumes 0.25 s after it ends.
  While swiping with the cursor over the bottom controls, a keyframe strip appears above the seek bar.
  Swiping on past the start or end of a video (30 pt, the same as between images) moves to the previous or next file.
  The info chip shows the decoder in use, e.g. `mp4 · h264 · hw`.
- **Pinch to zoom**: pinching first grows the window up to the screen size, then zooms the video around the cursor
  (up to 16384 px), with a haptic "magnet" at the screen-filling point. Drag to pan; press `0` to reset.
- **Rotate, fill, loop**: rotate in 90° steps, switch between fill and fit, and toggle looping.
- **Lossless remux and preview proxies**: a lossless remux copies the video stream bit for bit into a MOV container
  and generates missing timestamps. A lossy HEVC preview proxy covers codecs this Mac cannot decode at all.
- **Mac app conventions**: Recent Items, reopening the last location at launch, a Settings window (⌘,), arrow-key and
  Return navigation in the grid, VoiceOver labels, and respect for *Reduce Motion*.

### Keyboard

| Key | Action |
|---|---|
| Space | Play / pause |
| ← / → | Back / forward 5 seconds (images: previous / next file) |
| ⇧← / ⇧→ | Previous / next keyframe |
| `,` / `.` or ⌥← / ⌥→ | Previous / next frame |
| Home / End | Start / end of the video |
| ⌘← / ⌘→ | Previous / next file |
| ↑ / ↓ | Volume up / down (images: previous / next file) |
| M | Mute |
| L | Toggle loop |
| F | Full screen |
| R / Shift-R | Rotate clockwise / counter-clockwise |
| Z | Fill / fit |
| 0 | Reset zoom |
| S | Swap the player to the other side |
| G | Collapse / expand the grid |
| Esc | Leave full screen, then close the player |
| ⌘↑ / ⌘↓ | Parent folder / open the selected item |
| ⌘[ / ⌘] | Back / forward |
| ⌘O / ⌘L | Open… / Open location (URI)… |

## Install

Download the zip from [Releases](https://github.com/Rockheung/Hiw/releases), unzip it, and move `Hiw.app` to
`/Applications`. The app is ad-hoc signed, so Gatekeeper blocks the first launch:

    xattr -dr com.apple.quarantine /Applications/Hiw.app

FFmpeg ships inside the app, so nothing else needs to be installed.

## Build

    scripts/build-ffmpeg.sh        # once: LGPL FFmpeg + dav1d → vendor/
    swift build -c release         # development build
    scripts/build-app.sh           # build/Hiw.app, with the libraries bundled
    scripts/release.sh vX.Y.Z      # zip + tag + GitHub release (from main)

Bug fixes raise the patch version (v0.7.0 → v0.7.1); feature additions or removals raise the minor version
(v0.6.0 → v0.7.0).

---

# Design

## Principles

1. **Robustness first.** Real-world files are often malformed: AV1/VP9 downloaded with yt-dlp, files without an
   index made by concatenating streaming chunks, files whose extension doesn't match their content, truncated files.
   When a decision is close, robustness wins over performance and simplicity.
   - No hangs, crashes or unbounded waits on broken input. Analysis is capped in both amount and time.
   - When a fast path fails, Hiw falls back to a robust one automatically (hardware → software, our own code → FFmpeg).
   - Show whatever can be shown, and tell the user on screen why the rest can't be.
   - When our code can't read a file, look at how FFmpeg handles it (`vendor/src/ffmpeg-*`). If we can get the same
     tolerance more cheaply, add it on our side, and pin that case in the test-file collection.
2. **Decide by measurement.** Engines and techniques are chosen from numbers measured on real files (throughput,
   CPU, seek latency, frame accuracy), not from guesses.
3. **Swift only.** The app is Swift plus the bundled FFmpeg; no other language in the build.
4. **No arbitrary constants in decisions.** Thresholds come from measured values (decode speed, swipe speed, display
   refresh, memory) or from the file's format, not from guesses. Measuring tools are part of the build (see
   *Development switches*).

## Layers

```
SwiftUI / AppKit  ─ grid, player area, seek bar, menus, settings, gestures
      │
VideoModel        ─ playback and seek state; picks one of two paths
      ├─ AVFoundation path ─ files macOS opens itself (H.264, HEVC, ProRes in MP4/MOV)
      │                      playback: AVPlayer. Swipe scrubbing of H.264/HEVC: SoftFrameSource on the native
      │                      sample table (no FFmpeg). H.264 with B-frames but no ctts: RetimeMovie rebuilds the
      │                      presentation order so AVPlayer still plays it in hardware.
      └─ soft path         ─ files macOS can't open (WebM, MKV, AV1 …) → SoftFrameSource
                                 │
                    ┌────────────┴──────────────┐
         packet source (VideoPacketSource)   decode engine (picked per file by measured speed)
         FFmpeg libavformat, or native       ├─ hardware: async VideoToolbox (H.264, HEVC, VP9)
         sample table (H.264/HEVC MP4/MOV)   │            + Metal (MPS Lanczos) downscale
                                             └─ software: FFmpeg libavcodec (AV1 = dav1d)
                                                          + swscale downscale
                                 │
                    TieredProxy (IntraProxy per tier) ─ decoded frames kept as ProRes 422 LT for instant seeking
```

### Main files

| File | Role |
|---|---|
| `Views.swift` | Grid, player area, info chips |
| `VideoModel.swift` | Playback and seek state, path choice, swipe handling, stand-in frames while waiting |
| `NativeSource.swift` | Native sample table for MP4/MOV (`AVSampleCursor` + direct reads), packet source without FFmpeg |
| `RetimeMovie.swift` | H.264 without ctts: POC parsing and a reference movie with corrected presentation times |
| `IntraProxy.swift` | Proxies: `IntraProxy` (one resolution tier) and `TieredProxy`, memory budget, spill to disk |
| `Perf.swift` | Measurement: `Perf` (`HIW_PERF`), `PTrace` (`HIW_TRACE_PROXY`), `SwipeLatency` (always on) |
| `ScrubSettings.swift` | Swipe gain curve |
| `Packets.swift` | **Packet-source boundary**: `VideoStreamInfo`, `VideoPacket`, `VideoPacketSource`, the FFmpeg source, and a software decoder and reader that take only source packets |
| `SoftFrameSource.swift` | Frame grid (array of PTS), GOP cache, engine selection, proxy fill planning, thumbnails |
| `HWDecode.swift` | `VTVideoDecoder` (async VideoToolbox), `GPUScaler` (Metal), `HWVideoReader` |
| `FFReader.swift` | Opening files with FFmpeg (time-bounded analysis), decoders for audio and conversion, swscale downscale and rotation |
| `FFAudioPlayer.swift` | Audio and the playback clock on the soft path (`AVSampleBufferRenderSynchronizer`) |
| `SoftPreview.swift` | Hover previews in the grid (hardware first, software on failure) |
| `SeekBar.swift` | Seek bar, handle (sized by seek precision), playback clock |
| `Converter.swift` / `FFRemux.swift` | Lossless remux, preview proxy (HEVC) |
| `Cache.swift` / `MediaInfo.swift` | Two-level thumbnail cache (memory + `~/Library/Caches/Hiw`), format, codec and resolution badges |
| `URIResolver.swift` | Path or URI → local file URL; mounts remote shares with NetFS |

## Decoding

### Why call VideoToolbox directly
FFmpeg's VideoToolbox integration submits one frame and waits for it to finish (`libavcodec/videotoolbox.c`,
lines 728–734: `decodeFlags = 0`, then `VTDecompressionSessionWaitForAsynchronousFrames`). Because FFmpeg's hardware
acceleration is built around synchronous "one packet in, one frame out", it uses only about a fifth of the media
engine. So FFmpeg only reads the file, and Hiw feeds the compressed packets straight to VideoToolbox with
`kVTDecodeFrame_EnableAsynchronousDecompression`.

- Format descriptions: H.264 `avcC` and HEVC `hvcC` come from extradata as is. WebM carries no VP9 configuration,
  so Hiw builds a `vpcC` from the stream info (this needs `VTRegisterSupplementalVideoDecoderIfAvailable`).
  Annex-B (start-code) H.264 still goes to software.
- The output pixel format must be set explicitly (8-bit `420v`, 10-bit `x420`). Otherwise Apple Silicon emits a
  compressed format the GPU can't read directly.
- Output order isn't guaranteed. Frames are numbered by presentation time (PTS), so the cache doesn't care, and
  previews collect frames and play them in time order.

### Why downscale with Metal
Downscaling inside the VideoToolbox decoder or with `VTPixelTransferSession` runs **on the CPU** (600% CPU for
4K → 1600 px). Scaling the Y and CbCr planes separately with Metal (MPS Lanczos) leaves the CPU only building
command buffers. The result differs from FFmpeg's Lanczos by 0.05 on average (on a 0–255 scale).

### Engine selection (robustness first)
- For each file, Hiw measures the actual hardware and software decode speed (frames per second).
- The segment the user is looking at now (urgent) goes to the faster engine. Neighboring segments being prefetched
  go to the other engine when the faster one is full (concurrency: 1 hardware, 2 software).
- When a prefetching segment becomes urgent while a slower engine is working on it, the faster engine is added to
  race it.
- If a hardware session fails to start, a submit fails, or zero frames come out, that file uses software only from
  then on.
- On the M1 Max used for testing, hardware decodes 4K VP9 more slowly (about 250 fps) than software (about 380 fps),
  so 4K VP9 automatically uses software for smooth backward seeking.

### Seeking
- The frame grid is the array of every packet's PTS, so it stays exact at variable frame rates. Each span between
  keyframes is decoded as a GOP and cached.
- Hiw feeds 8 more packets past the next keyframe, for open GOPs where frames displayed in the earlier span are
  decoded late.
- Direction filter: frames that move against the swipe direction, and stand-in frames far from the target, are not
  drawn. This prevents jumps at GOP boundaries.
- Swipe gain: a base of 0.05 s/pt (observed in QuickTime), lowered along a continuous curve as the swipe slows,
  down to 1 pt = 1 frame at the slowest (depends on frame rate).

### Robustness measures
- Opening a file: probesize/analyzeduration of 8M, a wall-clock limit of 8 s (configurable), and 3 s for scanning
  keyframes in a file without an index. When a limit is hit, Hiw skips that analysis and says so.
- Tests: a truncated MKV, and MKV and WebM files with garbage injected mid-stream, display every sampled frame
  without hangs or crashes.

### Proxies
Seeking backward across a keyframe means decoding the whole previous GOP before its last frame can be shown.
To make every frame instantly available, Hiw keeps decoded frames as intra-only ProRes 422 LT (hardware encode and
decode), the same idea as an editor's proxy media.

- Tiers: long edge 480 px, half the display, and the display. The first pass covers the whole file at the smallest
  tier, then the larger tiers fill in.
- Frames decoded for viewing or playback go into the proxy too. While a playback or viewing decode runs, the fill
  pauses (it does not cancel) and resumes when that decode goes idle, so the engines never sit idle.
- The fill plans from the current position (the AVPlayer position on the native path). Planned segments keep
  their order, so a segment planned earlier is never starved by later plans.
- Downscale runs on the GPU asynchronously. Compression sessions are added while frames wait (up to 70% of the
  cores). Waiting frames are bounded by the tier's free memory, not by a count.
- Memory: physical RAM / 8 in total; beyond that, frames spill to `~/Library/Caches/Hiw/proxy` (20 GB cap).
  Eviction keeps the segments nearest the current position, and within a segment the frames farthest from its
  keyframe (the most expensive to decode again).
- While waiting for a target frame, the screen shows the decoded frame nearest the target in the swipe direction,
  never one behind the current frame.

### Swipe latency
Hiw always records, per swipe, how long each target frame takes to appear on screen (measured at the display's
refresh, `CADisplayLink`), how many targets were skipped although they lasted longer than one refresh, and how far
the screen lagged behind the target beyond what one refresh of finger motion explains. Each gesture appends one
line to `~/Library/Logs/Hiw/swipe-latency.log`.

## Measurements

M1 Max, 4K test clips, decode plus downscale to 1600 px.

| Method | 4K H.264 | 4K HEVC 10-bit | 4K VP9 |
|---|---|---|---|
| Software (FFmpeg + swscale) | 362 fps / 475% CPU | 255 fps / 742% | 381 fps / 627% |
| FFmpeg videotoolbox (synchronous) | 75 fps / 12% | 110 fps / 17% | 61 fps / 9% |
| **Async VideoToolbox + Metal** | **677 fps / ~50%** | **720 fps / ~50%** | 251 fps / 28% |
| Reference: AVFoundation default path (decode only) | 683 fps / 22% | | |

- Swipe seeking (4K H.264): CPU 258% → 23%, with no backward steps, jumps or stalls.
- Hover previews: CPU 39–48% → 7–11%.

4K60 AV1 (software decode on M1 Max), v0.7.0:

| Measure | Result |
|---|---|
| Software decoders running at once (total throughput) | 1: 176 fps, 2: 193, 3: 188, 6: 173 — one decoder is enough |
| ProRes LT compression sessions (1600×2844) | 1: 270 fps, 2: 498, 4: 771 — sessions scale |
| Proxy frames dropped during 30 s of playback | 1019 → 1 (wait bounded by memory instead of 48 frames) |
| Whole file covered at the smallest tier | about 60 s |
| Fast swipe after coverage: lag beyond refresh motion, avg / max | 1.2–2.8 / 26 frames (was 33 / ~300) |

### Development switches

| Variable | Effect |
|---|---|
| `HIW_PERF=1` | Timing distributions (p50/p95/max) on stderr every 5 s; orange Dock icon with a badge |
| `HIW_TRACE_PROXY=<file>` | One line per event: requests, segment start/done, fill plans, proxy stored/dropped, screen |
| `HIW_AUTOSWIPE="wait:dx:count:ms;…"` | Drives swipes without a hand, for repeatable measurements |
| `HIW_AUTOFILTER="wait\|add:kw\|add:/re/\|off:kw\|on:kw\|del:kw\|clear"` | Drives the custom name filters (same functions as the filter popover), logged to the trace |
| `HIW_PREFETCH_LEGACY=1` | The old fixed proxy prefetch range, for A/B comparison |
| `HIW_HW=0`, `HIW_NATIVE=0`, `HIW_PROXY=0` | Turn off hardware decoding, native scrubbing, proxies |
| `HIW_VT_SESSIONS`, `HIW_PROXY_MEM_MB`, `HIW_PROXY_DISK_GB`, `HIW_PROXY_CODEC` | Override sessions, budgets, proxy codec |
| `HIW_PROBE_TIMEOUT`, `HIW_TRACE` | File-open analysis limit, general trace |

Manual benchmarks: `HIW_BENCH_FILE=<video> swift test -c release --filter DecodeThroughputTests`,
`HIW_BENCH_PRORES=1 swift test -c release --filter ProResThroughputTests`.

## Roadmap

1. ~~Async VideoToolbox + Metal downscale in Swift, with software fallback~~ (v0.5.1)
2. ~~Separate file reading behind a **packet source** boundary~~: the video path (hardware and software decoders,
   keyframe scan, thumbnails, previews, proxies) sees only packets from `VideoPacketSource`. Audio and lossless
   remux still use the FFmpeg container directly.
   ~~Native sample table for H.264/HEVC in MP4/MOV~~ (v0.6.0): scrubbing these files no longer touches FFmpeg.
3. **A container parser**: MKV/WebM first, then MP4/MOV. Verify it against FFmpeg packet by packet on the
   same files (position, timestamps, keyframe flag, bytes), and measure open time, keyframe listing and seek latency
   side by side with FFmpeg. Read container indexes directly (MKV Cues, MP4 `stss`) to remove full-file scans.
   Where FFmpeg is still used today: container reading for formats macOS can't open, software decoding (AV1 via
   dav1d, VP8, hardware fallback), swscale, soft-path audio (`FFAudioPlayer`), lossless remux, media badges and
   grid previews for soft-path files, and the retime fallback.
4. Once the parser passes the test-file collection and the diff checks, demote FFmpeg to the fallback path and
   eventually remove it, which also removes the LGPL obligations. AV1 would use dav1d (BSD), and Opus/Vorbis would
   use libopus/libvorbis directly from C. AAC and similar codecs would use AudioToolbox.

## License

Hiw bundles FFmpeg 9.1 (LGPL 2.1 or later, built without `--enable-gpl` or `--enable-nonfree`) as shared
libraries, and dav1d 1.5.1 (BSD 2-Clause). See [`packaging/THIRD-PARTY.txt`](packaging/THIRD-PARTY.txt).
