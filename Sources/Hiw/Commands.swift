import SwiftUI

/// 메뉴에서 보내는 명령. 해당 화면(목록·재생 영역·영상)이 받아서 처리한다.
/// 단축키는 Keymap 이 먼저 받으므로, 메뉴는 기능을 찾고 단축키를 익히는 용도다 (표기는 Keymap 과 맞춘다).
enum HiwCommand: String {
    case open, openURI, closePlayer
    case goUp, goBack, goForward, openSelected
    case togglePlay, skipForward, skipBack, nextKeyframe, prevKeyframe, nextFrame, prevFrame, goToStart, goToEnd, toggleLoop
    case nextFile, prevFile, volumeUp, volumeDown, toggleMute
    case rotateCW, rotateCCW, toggleFill, swapSide, resetZoom, toggleGrid, toggleFullScreen
}

extension Notification.Name { static let hiwCommand = Notification.Name("hiw.command") }

func send(_ c: HiwCommand) { NotificationCenter.default.post(name: .hiwCommand, object: c.rawValue) }

extension View {
    /// 메뉴 명령 받기
    func onCommand(_ handle: @escaping (HiwCommand) -> Void) -> some View {
        onReceive(NotificationCenter.default.publisher(for: .hiwCommand)) { n in
            if let s = n.object as? String, let c = HiwCommand(rawValue: s) { handle(c) }
        }
    }
}

/// 최근에 연 파일·폴더 (시스템의 최근 항목 목록을 그대로 쓴다)
@MainActor final class RecentItems: ObservableObject {
    static let shared = RecentItems()
    @Published private(set) var urls: [URL] = NSDocumentController.shared.recentDocumentURLs
    func note(_ u: URL) {
        NSDocumentController.shared.noteNewRecentDocumentURL(u)
        urls = NSDocumentController.shared.recentDocumentURLs
    }
    func clear() { NSDocumentController.shared.clearRecentDocuments(nil); urls = [] }
}

struct HiwCommands: Commands {
    @ObservedObject var recent = RecentItems.shared

    @Environment(\.openWindow) private var openWindow
    var body: some Commands {
        // 창을 닫은 뒤 파일 열기가 오면 창을 다시 띄우는 데 쓴다 (AppDelegate 에는 openWindow 가 없다)
        let _ = { [openWindow] in WindowOpener.open = { openWindow(id: "main") } }()
        CommandGroup(replacing: .newItem) {
            Button("열기…") { send(.open) }.keyboardShortcut("o")
            Button("위치(URI) 열기…") { send(.openURI) }.keyboardShortcut("l")
            Menu("최근 항목") {
                ForEach(recent.urls, id: \.self) { u in
                    Button(u.lastPathComponent) { OpenRequests.shared.pending = [u] }
                }
                if !recent.urls.isEmpty { Divider() }
                Button("목록 지우기") { recent.clear() }.disabled(recent.urls.isEmpty)
            }
            Divider()
            Button("재생 영역 닫기") { send(.closePlayer) }.keyboardShortcut(.escape, modifiers: [])
        }
        CommandMenu("이동") {      // 단축키는 Finder 와 같다
            Button("뒤로") { send(.goBack) }.keyboardShortcut("[")
            Button("앞으로") { send(.goForward) }.keyboardShortcut("]")
            Divider()
            Button("상위 폴더") { send(.goUp) }.keyboardShortcut(.upArrow)
            Button("선택한 항목 열기") { send(.openSelected) }.keyboardShortcut(.downArrow)
        }
        CommandMenu("재생") {
            Button("재생 / 일시정지") { send(.togglePlay) }.keyboardShortcut(.space, modifiers: [])
            Divider()
            Group {
                Button("5초 앞으로") { send(.skipForward) }.keyboardShortcut(.rightArrow, modifiers: [])
                Button("5초 뒤로") { send(.skipBack) }.keyboardShortcut(.leftArrow, modifiers: [])
                Button("다음 키프레임") { send(.nextKeyframe) }.keyboardShortcut(.rightArrow, modifiers: .shift)
                Button("이전 키프레임") { send(.prevKeyframe) }.keyboardShortcut(.leftArrow, modifiers: .shift)
                Button("다음 프레임") { send(.nextFrame) }.keyboardShortcut(".", modifiers: [])
                Button("이전 프레임") { send(.prevFrame) }.keyboardShortcut(",", modifiers: [])
                Button("처음으로") { send(.goToStart) }.keyboardShortcut(.home, modifiers: [])
                Button("끝으로") { send(.goToEnd) }.keyboardShortcut(.end, modifiers: [])
            }
            Divider()
            Button("다음 파일") { send(.nextFile) }.keyboardShortcut(.rightArrow)
            Button("이전 파일") { send(.prevFile) }.keyboardShortcut(.leftArrow)
            Divider()
            Group {
                Button("음량 높이기") { send(.volumeUp) }.keyboardShortcut(.upArrow, modifiers: [])
                Button("음량 낮추기") { send(.volumeDown) }.keyboardShortcut(.downArrow, modifiers: [])
                Button("음소거") { send(.toggleMute) }.keyboardShortcut("m", modifiers: [])
            }
            Divider()
            Button("반복 재생") { send(.toggleLoop) }.keyboardShortcut("l", modifiers: [])
        }
        CommandGroup(before: .toolbar) {
            Button("시계 방향으로 회전") { send(.rotateCW) }.keyboardShortcut("r", modifiers: [])
            Button("반시계 방향으로 회전") { send(.rotateCCW) }.keyboardShortcut("r", modifiers: .shift)
            Button("가득 채우기 / 전체 보기") { send(.toggleFill) }.keyboardShortcut("z", modifiers: [])
            Button("확대 초기화") { send(.resetZoom) }.keyboardShortcut("0", modifiers: [])
            Button("목록을 반대쪽으로") { send(.swapSide) }.keyboardShortcut("s", modifiers: [])
            Button("목록 접기·펼치기") { send(.toggleGrid) }.keyboardShortcut("g", modifiers: [])
            Divider()
        }
    }
}
