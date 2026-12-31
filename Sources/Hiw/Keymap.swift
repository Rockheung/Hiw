import AppKit

/// 키 → 명령. 화면마다 흩어져 있던 키 처리를 한 표로 모았다: 키도 메뉴와 같은 명령을 보내고, 해당 화면이 받아서 처리한다.
/// 플레이어들의 관례를 따른다 (QuickTime·IINA·mpv 가 같으면 그대로, 갈리면 Mac 플레이어인 IINA).
enum Keymap {
    enum Viewing { case list, image, video }

    static func command(_ code: UInt16, _ flags: NSEvent.ModifierFlags, viewing v: Viewing) -> HiwCommand? {
        let mods = flags.intersection([.command, .control, .option, .shift])      // 방향키에 딸려 오는 .function·.numericPad 와 Caps Lock 은 무시
        switch (code, mods) {
        // 어디서나
        case (3, []): return .toggleFullScreen                       // F
        case (1, []): return .swapSide                               // S
        case (6, []): return .toggleFill                             // Z
        case _ where v == .list: return nil                          // 목록의 방향키·Return 은 목록이 처리
        // 영상·이미지
        case (53, []): return .closePlayer                           // Esc
        case (5, []): return .toggleGrid                             // G
        case (15, []): return .rotateCW                              // R
        case (15, .shift): return .rotateCCW
        case (29, []): return .resetZoom                             // 0
        case (124, .command): return .nextFile                       // ⌘→ (IINA)
        case (123, .command): return .prevFile
        case (124, []), (125, []): if v == .image { return .nextFile }      // 이미지: 방향키로 넘기기
        case (123, []), (126, []): if v == .image { return .prevFile }
        default: break
        }
        guard v == .video else { return nil }
        switch (code, mods) {
        case (49, []): return .togglePlay                            // space
        case (124, []): return .skipForward                          // → (IINA·mpv)
        case (123, []): return .skipBack
        case (124, .shift): return .nextKeyframe
        case (123, .shift): return .prevKeyframe
        case (47, []), (124, .option): return .nextFrame             // . (IINA·mpv), ⌥→ (IINA)
        case (43, []), (123, .option): return .prevFrame             // ,
        case (115, []): return .goToStart                            // Home
        case (119, []): return .goToEnd                              // End
        case (126, []): return .volumeUp                             // ↑ (QuickTime·IINA)
        case (125, []): return .volumeDown
        case (46, []): return .toggleMute                            // M
        case (37, []): return .toggleLoop                            // L
        default: return nil
        }
    }
}
