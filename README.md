# Hiw

Mac 네이티브 미디어 탐색기 (Apple Silicon, macOS 14+). Finder 가 해석하는 모든 위치(로컬, smb/afp/nfs/ftp 등)의
영상·이미지를 빠르게 훑어보고, 영상은 키프레임과 프레임 단위로 정밀하게 탐색한다.

## 빌드

    scripts/build-ffmpeg.sh        # 처음 한 번: LGPL FFmpeg + dav1d → vendor/
    swift build -c release         # 개발 빌드
    scripts/build-app.sh           # build/Hiw.app (라이브러리 포함)
    scripts/release.sh vX.Y.Z      # zip + 태그 + GitHub 릴리즈 (main 에서)

버전은 따로 정하지 않는 한 마이너를 유지하고 패치만 올린다 (v0.5.0 → v0.5.1).

---

# 설계

## 원칙

1. **강건함이 최우선.** 실제 파일은 자주 비정상이다 (yt-dlp 로 받은 AV1/VP9, 스트리밍 청크를 이어붙인 인덱스 없는
   파일, 확장자와 내용이 다른 파일, 잘린 파일). 판단이 갈리면 성능·단순함보다 강건함을 택한다.
   - 깨진 입력에서 멈춤·크래시·무한 대기 없음. 분석량과 시간에 상한을 둔다.
   - 빠른 경로가 실패하면 자동으로 강건한 경로로 되돌아간다 (하드웨어 → 소프트웨어, 직접 구현 → FFmpeg).
   - 가능한 부분은 보여 주고, 못 하는 부분은 이유를 화면에 알린다.
   - 우리 구현이 못 읽는 파일은 FFmpeg 가 어떻게 다루는지 소스(`vendor/src/ffmpeg-*`)에서 보고, 더 싸게 같은 내성을
     얻을 수 있으면 우리 쪽에 넣는다. 그 사례는 시험 파일 모음에 고정한다.
2. **측정으로 정한다.** 엔진·방식 선택은 추측이 아니라 실제 파일로 잰 값(처리량, CPU, 탐색 지연, 프레임 정확도)으로.
3. **Apple 전용 기술은 Swift, 플랫폼 무관한 바이트 처리는 (장차) Zig.**

## 계층

```
SwiftUI / AppKit  ─ 목록, 재생 영역, 탐색 바, 메뉴, 설정, 제스처
      │
VideoModel        ─ 재생·탐색 상태. 두 경로 중 하나를 고른다
      ├─ AVFoundation 경로 ─ macOS 가 직접 여는 파일 (mp4/mov 의 H.264·HEVC·ProRes)
      │                      AVPlayer + AVPlayerItemVideoOutput, 키프레임은 AVAssetReader (디코딩 없이)
      └─ 소프트 경로       ─ macOS 가 못 여는 파일 (webm, mkv, AV1 …) → SoftFrameSource
                                │
                   ┌────────────┴─────────────┐
            패킷 공급자 (VideoPacketSource)  디코딩 엔진 (파일마다 속도를 재서 선택)
            지금: FFmpeg libavformat     ├─ 하드웨어: VideoToolbox 비동기 (H.264·HEVC·VP9)
            (장차 Zig 파서로 교체)       │            + Metal(MPS Lanczos) 축소
                                        └─ 소프트웨어: FFmpeg libavcodec (AV1 = dav1d)
                                                       + swscale 축소
```

### 주요 파일

| 파일 | 역할 |
|---|---|
| `Views.swift` | 목록·재생 영역·VideoModel·스와이프 이득 곡선(`ScrubSettings`) |
| `Packets.swift` | **패킷 공급자 경계**: `VideoStreamInfo`, `VideoPacket`, `VideoPacketSource`, FFmpeg 공급자, 공급자 패킷만 받는 소프트웨어 디코더·읽기 |
| `SoftFrameSource.swift` | 소프트 경로의 프레임 격자(pts 배열), GOP 캐시, 엔진 선택·경쟁, 썸네일 |
| `HWDecode.swift` | `VTVideoDecoder`(비동기 VideoToolbox), `GPUScaler`(Metal), `HWVideoReader` |
| `FFReader.swift` | FFmpeg 열기(분석 시간 제한), 오디오·변환용 디코더, swscale 축소·회전 |
| `FFAudioPlayer.swift` | 소프트 경로의 소리와 재생 시계 (AVSampleBufferRenderSynchronizer) |
| `SoftPreview.swift` | 목록 호버 미리보기 (하드웨어 우선, 실패하면 소프트웨어) |
| `SeekBar.swift` | 탐색 바, 손잡이(탐색 강도에 따라 크기), 재생 시계 |
| `Converter.swift` / `FFRemux.swift` | 무손실 리먹스, 미리보기 프록시(HEVC) |
| `Cache.swift` / `MediaInfo.swift` | 썸네일 캐시, 형식·코덱·해상도 배지 |

## 디코딩

### 왜 VideoToolbox 를 직접 부르나
FFmpeg 의 videotoolbox 연동은 프레임 하나를 넣고 끝날 때까지 기다린다 (`libavcodec/videotoolbox.c` 728~734행:
`decodeFlags = 0` 다음 `VTDecompressionSessionWaitForAsynchronousFrames`). 하드웨어 가속 구조 자체가 "패킷 하나 →
프레임 하나" 동기식이라, 미디어 엔진 성능의 약 1/5 만 쓴다. 그래서 FFmpeg 는 파일 읽기만 맡기고, 압축 패킷을
`kVTDecodeFrame_EnableAsynchronousDecompression` 으로 VideoToolbox 에 바로 넣는다.

- 형식 설명: H.264 `avcC`, HEVC `hvcC` 는 extradata 그대로. VP9 은 webm 에 없으므로 스트림 정보로 `vpcC` 를 만든다
  (`VTRegisterSupplementalVideoDecoderIfAvailable` 필요). Annex-B(시작 코드) H.264 는 아직 소프트웨어로.
- 출력 형식을 반드시 명시한다 (8비트 `420v`, 10비트 `x420`). 안 하면 Apple Silicon 은 GPU 가 바로 못 읽는 압축 형식을 낸다.
- 출력 순서는 보장되지 않는다. 표시 시각(pts)으로 프레임 번호를 매기므로 캐시에는 상관없고, 미리보기는 시각순으로 모아 재생한다.

### 왜 축소를 Metal 로 하나
VideoToolbox 디코더 안에서 줄이거나 `VTPixelTransferSession` 으로 줄이면 **CPU 로** 처리된다 (4K→1600 에서 CPU 600%).
Metal(MPS Lanczos) 로 Y·CbCr 평면을 각각 줄이면 CPU 는 명령만 만든다. 결과는 ffmpeg lanczos 와 평균 0.05 차이(0~255).

### 엔진 선택 (강건함 우선)
- 파일마다 하드웨어·소프트웨어 디코딩 속도(프레임/초)를 실제로 잰다.
- 지금 보려는 구간(urgent)은 빠른 엔진으로, 미리 받는 이웃 구간은 빠른 엔진이 가득 찼을 때 다른 엔진으로
  (동시: 하드웨어 1, 소프트웨어 2).
- 미리 받던 구간이 지금 볼 구간이 됐는데 느린 엔진이 처리 중이면 빠른 엔진을 추가로 붙여 경쟁시킨다.
- 하드웨어 세션 생성 실패, 넣기 실패, 프레임 0 개 → 그 파일은 이후 소프트웨어만.
- 4K VP9 은 이 맥(M1 Max)에서 하드웨어(약 250fps)가 소프트웨어(약 380fps)보다 느려, 매끄러운 뒤로 탐색을 위해 자동으로 소프트웨어.

### 탐색
- 프레임 격자는 모든 패킷의 pts 배열 (가변 프레임률도 정확). 키프레임 사이를 GOP 로 디코딩해 캐시.
- 다음 키프레임 뒤로 8 패킷 더 넣는다 (열린 GOP 에서 앞 구간에 보이는 프레임이 뒤늦게 디코딩되는 경우).
- 방향 필터: 스와이프 방향과 반대로 가는 프레임, 목표에서 먼 대체 프레임은 그리지 않는다 (GOP 경계 튐 방지).
- 스와이프 이득: 기준 0.05초/pt (QuickTime 관찰), 느릴수록 연속 곡선으로 줄어 가장 느릴 때 1pt = 1프레임(프레임레이트별).

### 강건함 장치
- 열기: probesize/analyzeduration 8M, 벽시계 제한 8초(설정), 인덱스 없는 파일의 키프레임 훑기는 3초. 넘으면 분석 생략 안내.
- 시험: 잘린 mkv, 중간에 쓰레기 데이터를 넣은 mkv·webm 에서 멈춤·크래시 없이 표본 프레임 전부 표시.

## 측정 기록

M1 Max, 4K 테스트 영상, 디코딩 + 1600px 축소.

| 방식 | 4K H.264 | 4K HEVC 10비트 | 4K VP9 |
|---|---|---|---|
| 소프트웨어 (FFmpeg + swscale) | 362 fps / CPU 475% | 255 fps / 742% | 381 fps / 627% |
| FFmpeg videotoolbox (동기식) | 75 fps / 12% | 110 fps / 17% | 61 fps / 9% |
| **VideoToolbox 비동기 + Metal** | **677 fps / 약 50%** | **720 fps / 약 50%** | 251 fps / 28% |
| 참고: AVFoundation 기본 경로 (디코딩만) | 683 fps / 22% | | |

- 스와이프 탐색(4K H.264): CPU 258% → 23%, 역행·튐·멈춤 0.
- 호버 미리보기: CPU 39~48% → 7~11%.
- Zig 시험(`experiments/zig-vt-spike`)도 같은 결과: 언어가 아니라 방식(비동기 + GPU 축소)에서 나온 이득.

## 로드맵

1. ~~Swift 로 비동기 VideoToolbox + Metal 축소, 실패 시 소프트웨어~~ (v0.5.1)
2. ~~파일 읽기를 **패킷 공급자** 경계로 분리~~: 영상 경로(하드웨어·소프트웨어 디코더, 키프레임 훑기, 썸네일, 미리보기, 프록시)는
   `VideoPacketSource` 의 패킷만 본다. 오디오·무손실 리먹스는 아직 FFmpeg 컨테이너를 직접 쓴다
3. **Zig 컨테이너 파서**: mkv/webm → mp4/mov 순. 같은 파일에서 FFmpeg 와 패킷 단위(위치·시각·키프레임·바이트) 비교 검증,
   열기·키프레임 목록·탐색 지연을 FFmpeg 와 나란히 측정. 컨테이너 색인(mkv Cues, mp4 stss)을 직접 읽어 전체 훑기를 없앤다.
4. 시험 파일 모음과 차이 비교를 통과하면 FFmpeg 를 대체 경로로 내리고, 최종적으로 제거 (LGPL 의무도 사라짐).
   AV1 은 dav1d(BSD), Opus/Vorbis 는 libopus/libvorbis 를 C 로 직접 쓴다. AAC 등은 AudioToolbox.

### Zig 를 파서에만 쓰는 이유
VideoToolbox·Metal·CoreVideo 는 Apple 전용이고 Metal 은 Objective-C API 라, 디코딩·표시 층을 Zig 로 옮겨도 이식성은
없고 언어만 늘어난다. 반면 컨테이너 파싱은 플랫폼과 무관한 바이트 처리라 메모리를 직접 다루는 Zig 가 맞고, 다른 도구에서도
재사용할 수 있다. Zig 0.17 은 `@cImport` 가 없어 `zig translate-c` 로 헤더를 미리 변환하며, 큰 헤더를 한꺼번에 변환하면
멈추므로 나눠서 변환한다. 이 맥에서는 27 SDK 로 C 링크가 실패해 26 SDK 를 지정한다.
