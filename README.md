# Hiw

A native media browser for macOS on Apple Silicon (macOS 14+). It skims video and images in any location
Finder can resolve (local disks, SMB, AFP, NFS, FTP, WebDAV) and seeks through video by keyframe or by single frame,
including formats macOS cannot play itself, such as AV1/VP9 in WebM and MKV.

The app's interface is currently in Korean.

## Features

- **Browse**: a square-tile grid of a folder's videos and images. Hovering a tile enlarges it to the video's
  aspect ratio and plays it silently on loop. Each tile has a badge for format, codec, resolution class and bitrate.
- **Open anything Finder can**: Hiw registers for Finder's *Open With* for videos, images and folders. *Open Location*
  (⌘L) takes a path or a `smb://`, `afp://`, `nfs://`, `ftp://` or `webdav://` URI and mounts the share through NetFS
  without opening a Finder window. Opening a single file lists its folder, so the neighboring files are one step away.
- **Frame-accurate seeking**: a keyframe filmstrip, previous/next keyframe and previous/next frame. A seek bar
  shows hover previews and keyframe ticks.
- **Trackpad scrubbing**: a two-finger swipe scrubs the video. The base gain is 0.05 s per point (observed in
  QuickTime Player), and it falls along a continuous curve as the swipe slows, down to one frame per point at the slowest.
  Hold Shift for 1/6 speed. Playback pauses during a gesture and resumes 0.25 s after it ends.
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
| ← / → | Previous / next keyframe |
| Shift-F / F | Previous / next frame |
| L | Toggle loop |
| R / Shift-R | Rotate clockwise / counter-clockwise |
| Z | Fill / fit |
| 0 | Reset zoom |
| S | Swap the player to the other side |
| Esc | Close the player |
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

Unless decided otherwise, the minor version stays the same and only the patch version goes up (v0.5.0 → v0.5.1).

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
3. **Swift for Apple-only technology, and eventually Zig for platform-independent byte processing.**

## Layers

```
SwiftUI / AppKit  ─ grid, player area, seek bar, menus, settings, gestures
      │
VideoModel        ─ playback and seek state; picks one of two paths
      ├─ AVFoundation path ─ files macOS opens itself (H.264, HEVC, ProRes in MP4/MOV)
      │                      AVPlayer + AVPlayerItemVideoOutput; keyframes via AVAssetReader (no decoding)
      └─ soft path         ─ files macOS can't open (WebM, MKV, AV1 …) → SoftFrameSource
                                 │
                    ┌────────────┴──────────────┐
         packet source (VideoPacketSource)   decode engine (picked per file by measured speed)
         today: FFmpeg libavformat           ├─ hardware: async VideoToolbox (H.264, HEVC, VP9)
         (to be replaced by a Zig parser)    │            + Metal (MPS Lanczos) downscale
                                             └─ software: FFmpeg libavcodec (AV1 = dav1d)
                                                          + swscale downscale
```

### Main files

| File | Role |
|---|---|
| `Views.swift` | Grid, player area, `VideoModel`, swipe gain curve (`ScrubSettings`) |
| `Packets.swift` | **Packet-source boundary**: `VideoStreamInfo`, `VideoPacket`, `VideoPacketSource`, the FFmpeg source, and a software decoder and reader that take only source packets |
| `SoftFrameSource.swift` | Soft path: frame grid (array of PTS), GOP cache, engine selection and racing, thumbnails |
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
- A Zig spike (`experiments/zig-vt-spike`) gave the same result: the gain comes from the technique (async decode +
  GPU downscale), not the language.

## Roadmap

1. ~~Async VideoToolbox + Metal downscale in Swift, with software fallback~~ (v0.5.1)
2. ~~Separate file reading behind a **packet source** boundary~~: the video path (hardware and software decoders,
   keyframe scan, thumbnails, previews, proxies) sees only packets from `VideoPacketSource`. Audio and lossless
   remux still use the FFmpeg container directly.
3. **A container parser in Zig**: MKV/WebM first, then MP4/MOV. Verify it against FFmpeg packet by packet on the
   same files (position, timestamps, keyframe flag, bytes), and measure open time, keyframe listing and seek latency
   side by side with FFmpeg. Read container indexes directly (MKV Cues, MP4 `stss`) to remove full-file scans.
4. Once the parser passes the test-file collection and the diff checks, demote FFmpeg to the fallback path and
   eventually remove it, which also removes the LGPL obligations. AV1 would use dav1d (BSD), and Opus/Vorbis would
   use libopus/libvorbis directly from C. AAC and similar codecs would use AudioToolbox.

### Why Zig only for the parser
VideoToolbox, Metal and CoreVideo are Apple-only, and Metal is an Objective-C API. Moving the decode and display
layers to Zig would add a language without adding portability. Container parsing, on the other hand, is
platform-independent byte processing: Zig, with direct memory control, fits it, and the parser can be reused in other
tools. Zig 0.17 has no `@cImport`, so headers are converted ahead of time with `zig translate-c`. Converting large
headers in one go hangs, so they are converted in pieces. On this Mac, C linking fails with the macOS 27 SDK, so the
26 SDK is specified.

## License

Hiw bundles FFmpeg 7.1.1 (LGPL 2.1 or later, built without `--enable-gpl` or `--enable-nonfree`) as shared
libraries, and dav1d 1.5.1 (BSD 2-Clause). See [`packaging/THIRD-PARTY.txt`](packaging/THIRD-PARTY.txt).
