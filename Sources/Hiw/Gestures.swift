import SwiftUI
import AppKit

/// 포커스와 무관한 키 입력. handler 가 true 를 돌려주면 이벤트를 소비. 텍스트 입력 중에는 통과.
struct KeyModifier: ViewModifier {
    let handler: (UInt16, NSEvent.ModifierFlags) -> Bool
    @State private var monitor: Any?
    @State private var box = HandlerBox<(UInt16, NSEvent.ModifierFlags) -> Bool>({ _, _ in false })
    func body(content: Content) -> some View {
        box.f = handler
        return content
            .onAppear {
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
                    // 실제로 화면에 붙어 편집 중인 입력칸일 때만 통과 (검색칸을 닫아도 필드 편집기가 응답자로 남으면 space 등이 먹히지 않던 문제)
                    if let t = e.window?.firstResponder as? NSTextView, t.isEditable, t.window != nil, t.superview != nil,
                       !(t.delegate is NSView && ((t.delegate as! NSView).window == nil || (t.delegate as! NSView).isHiddenOrHasHiddenAncestor)) {
                        // 커서 이동 키는 글자 편집이 먼저: 그냥 통과시키면 메뉴의 같은 단축키(←, ⌘← 등)가 가로챈다
                        if [115, 119, 123, 124, 125, 126].contains(e.keyCode) { t.interpretKeyEvents([e]); return nil }
                        return e
                    }
                    return box.f(e.keyCode, e.modifierFlags) ? nil : e
                }
            }
            .onDisappear { if let m = monitor { NSEvent.removeMonitor(m); monitor = nil } }
    }
}
extension View { func onKey(_ h: @escaping (UInt16, NSEvent.ModifierFlags) -> Bool) -> some View { modifier(KeyModifier(handler: h)) } }



final class HandlerBox<F> { var f: F; init(_ f: F) { self.f = f } }

/// 이미지용: 두 손가락 가로 스와이프(오른쪽 = 다음) → -1(이전)/+1(다음). 손가락(관성 포함)이 움직이는 동안
/// 일정 거리마다 계속 넘기되, 시스템 키 반복 속도보다 빠르지 않게 (스로틀 중에 쌓인 이동량은 버려 몰아서 넘어가지 않게).
struct SwipeModifier: ViewModifier {
    let enabled: Bool
    let handler: (Int) -> Void
    @State private var monitor: Any?
    @State private var box = HandlerBox<(Int) -> Void>({ _ in })
    @State private var on = HandlerBox<Bool>(true)
    func body(content: Content) -> some View {
        box.f = handler; on.f = enabled
        return content
            .onAppear {
                var accum: CGFloat = 0, last = Date.distantPast, lastFire = Date.distantPast
                // 상한은 시스템 키 반복 속도 — 방향키를 누르고 있을 때와 같은 빠르기 (시스템 설정 > 키보드)
                let stepDistance: CGFloat = 30, minInterval = max(NSEvent.keyRepeatInterval, 1.0 / 30)
                monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { e in
                    guard on.f, e.phase != [] || e.momentumPhase != [] else { return e }
                    let now = Date()
                    if e.phase.contains(.began) || e.phase.contains(.mayBegin) || now.timeIntervalSince(last) > 0.4 { accum = 0 }
                    last = now
                    let horizontal = abs(e.scrollingDeltaX) > abs(e.scrollingDeltaY)
                    if horizontal {
                        let d = e.isDirectionInvertedFromDevice ? e.scrollingDeltaX : -e.scrollingDeltaX   // 실제 손가락 이동량
                        if d != 0, accum != 0, (d > 0) != (accum > 0) { accum = 0 }       // 방향이 바뀌면 새로
                        accum += d
                        if abs(accum) >= stepDistance {
                            let dir = accum > 0 ? 1 : -1
                            if now.timeIntervalSince(lastFire) >= minInterval {
                                lastFire = now; accum = 0
                                box.f(dir)                                                   // 영상과 같은 방향: 오른쪽 = 다음
                            } else { accum = CGFloat(dir) * stepDistance }                   // 스로틀 중: 한 장 분량만 남긴다
                        }
                    }
                    return horizontal ? nil : e
                }
            }
            .onDisappear { if let m = monitor { NSEvent.removeMonitor(m); monitor = nil } }
    }
}
extension View { func onSwipe(enabled: Bool = true, _ h: @escaping (Int) -> Void) -> some View { modifier(SwipeModifier(enabled: enabled, handler: h)) } }

/// 영상용: 가로 스크롤을 손가락 이동량(오른쪽 +)과 shift 여부로 전달. 관성 포함. 가로 이벤트는 소비해 필름스트립이 따로 스크롤되지 않게 한다.
struct ScrollModifier: ViewModifier {
    let enabled: Bool
    let handler: (CGFloat, Bool, TimeInterval) -> Void
    @State private var monitor: Any?
    @State private var box = HandlerBox<(CGFloat, Bool, TimeInterval) -> Void>({ _, _, _ in })
    @State private var on = HandlerBox<Bool>(true)
    func body(content: Content) -> some View {
        box.f = handler; on.f = enabled
        return content
            .onAppear {
                monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { e in
                    guard on.f, e.phase != [] || e.momentumPhase != [] else { return e }
                    guard abs(e.scrollingDeltaX) > abs(e.scrollingDeltaY) else { return e }
                    // 실제 손가락 이동량으로 정규화: 자연스러운 스크롤(inverted)이면 부호 그대로, 아니면 반전
                    let finger = e.isDirectionInvertedFromDevice ? e.scrollingDeltaX : -e.scrollingDeltaX
                    MainActor.assumeIsolated { TrackpadContact.observe(e) }
                    box.f(finger, e.modifierFlags.contains(.shift), e.timestamp)
                    return nil
                }
            }
            .onDisappear { if let m = monitor { NSEvent.removeMonitor(m); monitor = nil } }
    }
}
extension View { func onScrollX(enabled: Bool = true, _ h: @escaping (CGFloat, Bool, TimeInterval) -> Void) -> some View { modifier(ScrollModifier(enabled: enabled, handler: h)) } }






extension Notification.Name { static let hiwGesture = Notification.Name("hiw.gesture") }

/// 트랙패드에 손가락이 닿아 있는가 (가만히 있어도), 또는 뗀 뒤 관성 스크롤이 이어지는 중인가.
/// 스크롤 이벤트의 단계(began/mayBegin … ended/cancelled, 관성 단계)로 판단한다. 메인 스레드에서만.
@MainActor enum TrackpadContact {
    private static var touching = false, momentum = false
    private static var lastEvent = 0.0
    private static var monitor: Any?
    /// 끝 이벤트를 놓친 경우(창 밖으로 포커스가 넘어감 등) 대비: 이벤트가 이만큼 없으면 뗀 것으로 본다
    static let staleAfter = 30.0
    /// 손가락이 실제로 패드에 닿아 있는가 (관성 스크롤은 제외)
    static var fingersDown: Bool { holding && touching }
    static var holding: Bool {
        guard touching || momentum else { return false }
        if ProcessInfo.processInfo.systemUptime - lastEvent > staleAfter { touching = false; momentum = false; return false }
        return true
    }
    static func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { e in
            MainActor.assumeIsolated { observe(e) }
            return e
        }
    }
    /// 핀치도 손가락 접촉이다 (핀치를 이어 가는 동안에는 스크롤 이벤트가 오지 않는다)
    static func observeMagnify(_ e: NSEvent) {
        lastEvent = ProcessInfo.processInfo.systemUptime
        if e.phase.contains(.began) || e.phase.contains(.mayBegin) || e.phase.contains(.changed) { touching = true; momentum = false }
        if e.phase.contains(.ended) || e.phase.contains(.cancelled) { touching = false }
    }
    /// 이벤트를 소비하는 다른 모니터(스와이프 탐색)도 부른다 — 모니터 호출 순서와 무관하게 상태를 맞추기 위해
    static func observe(_ e: NSEvent) {
        if e.phase != [] || e.momentumPhase != [] { lastEvent = ProcessInfo.processInfo.systemUptime }
        if e.phase.contains(.began) || e.phase.contains(.mayBegin) { touching = true; momentum = false }
        if e.phase.contains(.ended) || e.phase.contains(.cancelled) { touching = false }
        if e.momentumPhase.contains(.began) || e.momentumPhase.contains(.changed) { momentum = true }
        if e.momentumPhase.contains(.ended) || e.momentumPhase.contains(.cancelled) { momentum = false }
    }
}

