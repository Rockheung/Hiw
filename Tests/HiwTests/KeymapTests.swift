import XCTest
import AppKit
@testable import Hiw

final class KeymapTests: XCTestCase {
    func testMap() {
        let arrow: NSEvent.ModifierFlags = [.function, .numericPad]      // 실제 방향키 이벤트에 늘 딸려 온다
        func k(_ c: UInt16, _ m: NSEvent.ModifierFlags, _ v: Keymap.Viewing) -> HiwCommand? { Keymap.command(c, m.union(arrow), viewing: v) }
        XCTAssertEqual(k(124, [], .video), .skipForward)
        XCTAssertEqual(k(123, [], .video), .skipBack)
        XCTAssertEqual(k(124, .shift, .video), .nextKeyframe)
        XCTAssertEqual(k(123, .option, .video), .prevFrame)
        XCTAssertEqual(k(126, [], .video), .volumeUp)
        for v in [Keymap.Viewing.image, .video] { XCTAssertEqual(k(124, .command, v), .nextFile); XCTAssertEqual(k(123, .command, v), .prevFile) }
        XCTAssertEqual(k(125, [], .image), .nextFile)
        XCTAssertEqual(k(123, [], .image), .prevFile)
        for c: UInt16 in 123...126 { XCTAssertNil(k(c, [], .list)); XCTAssertNil(k(c, .command, .list)) }
        XCTAssertNil(k(49, [], .list)); XCTAssertNil(k(49, [], .image)); XCTAssertNil(k(53, [], .list))
        XCTAssertEqual(k(3, .capsLock, .video), .toggleFullScreen)
        XCTAssertNil(k(3, .command, .video))
    }
}
