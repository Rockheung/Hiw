import SwiftUI

/// 앱 설정 (⌘,). 값은 UserDefaults 에 저장되고, 각 기능이 그 키를 읽는다.
struct SettingsView: View {
    @AppStorage("scrub.secondsPerPoint") private var secondsPerPoint = ScrubSettings.defaultSecondsPerPoint
    @AppStorage("scrub.slowFrames") private var slowFrames = 1.0
    @AppStorage("scrub.curveSpeed") private var curveSpeed = 500.0
    @AppStorage("scrub.shiftDivisor") private var shiftDivisor = ScrubSettings.defaultShiftDivisor
    @AppStorage("play.autoplay") private var autoplay = true
    @AppStorage("play.loop") private var loop = true
    @AppStorage("open.restoreLast") private var restoreLast = true
    @AppStorage("probe.timeout") private var probeTimeout = 8.0
    @AppStorage("decode.hardware") private var hardware = true

    var body: some View {
        TabView {
            Form {
                Section {
                    LabeledContent("빠른 스와이프") {
                        Slider(value: $secondsPerPoint, in: 0.005...0.2) { EmptyView() }
                        Text(String(format: "%.3f 초/pt", secondsPerPoint)).monospacedDigit().frame(width: 90, alignment: .trailing)
                    }
                    LabeledContent("가장 느린 스와이프") {
                        Slider(value: $slowFrames, in: 0.25...4, step: 0.25) { EmptyView() }
                        Text(String(format: "1pt = %.2g 프레임", slowFrames)).monospacedDigit().frame(width: 90, alignment: .trailing)
                    }
                    LabeledContent("느림→빠름 전환 속도") {
                        Slider(value: $curveSpeed, in: 150...2000) { EmptyView() }
                        Text("\(Int(curveSpeed)) pt/초").monospacedDigit().frame(width: 90, alignment: .trailing)
                    }
                    LabeledContent("Shift 정밀 배율") {
                        Slider(value: $shiftDivisor, in: 2...12, step: 1) { EmptyView() }
                        Text("1/\(Int(shiftDivisor))").monospacedDigit().frame(width: 90, alignment: .trailing)
                    }
                } header: { Text("스와이프 탐색") } footer: {
                    Text("천천히 밀수록 느려져 가장 느릴 때 1pt 가 위의 프레임 수만큼 움직입니다.").font(.caption).foregroundStyle(.secondary)
                }
                Button("기본값으로") {
                    secondsPerPoint = ScrubSettings.defaultSecondsPerPoint; slowFrames = 1; curveSpeed = 500; shiftDivisor = ScrubSettings.defaultShiftDivisor
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("탐색", systemImage: "hand.draw") }

            Form {
                Toggle("열면 자동 재생", isOn: $autoplay)
                Toggle("반복 재생 (기본값)", isOn: $loop)
                Toggle("시작할 때 마지막으로 연 위치 열기", isOn: $restoreLast)
                Toggle("하드웨어 디코딩 (H.264·HEVC·VP9, 실패하면 자동으로 소프트웨어)", isOn: $hardware)
                LabeledContent("분석 제한 시간") {
                    Slider(value: $probeTimeout, in: 2...30, step: 1) { EmptyView() }
                    Text("\(Int(probeTimeout)) 초").monospacedDigit().frame(width: 60, alignment: .trailing)
                }
                Text("인덱스가 없는 영상은 이 시간(최대 3초) 안에 분석이 끝나지 않으면 건너뜁니다.").font(.caption).foregroundStyle(.secondary)
            }
            .formStyle(.grouped)
            .tabItem { Label("일반", systemImage: "gearshape") }
        }
        .frame(width: 480, height: 360)
    }
}
