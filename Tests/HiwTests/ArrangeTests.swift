import XCTest
@testable import Hiw

final class ArrangeTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("hiw-arrange-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func make(_ name: String, bytes: Int, modified: TimeInterval) throws -> URL {
        let u = dir.appendingPathComponent(name)
        try Data(count: bytes).write(to: u)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: modified)], ofItemAtPath: u.path)
        return u
    }

    /// 같은 경로의 파일이 바뀐 뒤 목록을 다시 훑으면 새 크기·날짜로 정렬한다 (#35)
    func testMetaRefreshesOnRescan() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = dir.appendingPathComponent("a.mp4")
        try Data(count: 10).write(to: f)
        XCTAssertEqual(scan([dir]).first?.meta.size, 10)
        try Data(count: 20).write(to: f)
        XCTAssertEqual(scan([dir]).first?.meta.size, 20)
    }

    func testSortFilterCustom() throws {
        try make("b10.mp4", bytes: 300, modified: 100)
        try make("b2.mov", bytes: 100, modified: 300)
        try make("a.jpg", bytes: 200, modified: 200)
        let items = scan([dir], deep: false)
        func names(_ k: SortKey, _ asc: Bool, _ f: ItemFilter = .init(), _ c: [URL: String] = [:]) -> [String] {
            arrange(items, key: k, ascending: asc, filter: f, codecs: c).map(\.url.lastPathComponent)
        }
        XCTAssertEqual(names(.name, true), ["a.jpg", "b2.mov", "b10.mp4"])          // 숫자는 Finder 처럼
        XCTAssertEqual(names(.name, false), ["b10.mp4", "b2.mov", "a.jpg"])
        XCTAssertEqual(names(.size, false), ["b10.mp4", "a.jpg", "b2.mov"])
        XCTAssertEqual(names(.modified, false), ["b2.mov", "a.jpg", "b10.mp4"])
        XCTAssertEqual(names(.kind, true), ["a.jpg", "b2.mov", "b10.mp4"])
        XCTAssertEqual(names(.name, true, ItemFilter(hiddenExts: ["jpg"])), ["b2.mov", "b10.mp4"])
        // 코덱: 아는 것만 거른다 (모르는 b10 은 남는다)
        let codecs = [dir.appendingPathComponent("b2.mov"): "hevc"]
        let byURL = Dictionary(uniqueKeysWithValues: items.map { ($0.url.lastPathComponent, $0.url) })
        let c = Dictionary(uniqueKeysWithValues: codecs.map { (byURL[$0.key.lastPathComponent]!, $0.value) })
        XCTAssertEqual(names(.name, true, ItemFilter(hiddenCodecs: ["hevc"]), c), ["a.jpg", "b10.mp4"])
        // 이름 검색: 부분 일치, 대소문자 무관, 다른 조건과 함께
        XCTAssertEqual(names(.name, true, ItemFilter(custom: [CustomFilter(text: "B")])), ["b2.mov", "b10.mp4"])
        XCTAssertEqual(names(.name, true, ItemFilter(hiddenExts: ["mov"], custom: [CustomFilter(text: "b")])), ["b10.mp4"])
        // 정규식: /…/ , 꺼진 필터는 무시, 여러 개는 모두 맞아야
        XCTAssertEqual(names(.name, true, ItemFilter(custom: [CustomFilter(text: "/^b\\d{2}\\./")])), ["b10.mp4"])
        XCTAssertEqual(names(.name, true, ItemFilter(custom: [CustomFilter(text: "/^b\\d{2}\\./", on: false)])).count, 3)
        XCTAssertEqual(names(.name, true, ItemFilter(custom: [CustomFilter(text: "b"), CustomFilter(text: "/mov$/")])), ["b2.mov"])
        XCTAssertNil(CustomFilter(text: "/[/").matcher())
        XCTAssertFalse(CustomFilter(text: "/").isRegex)
    }
}

final class FPSTextTests: XCTestCase {
    func testFormat() {
        XCTAssertEqual(MediaInfo.fpsText(60), "60 fps")
        XCTAssertEqual(MediaInfo.fpsText(30000.0 / 1001), "29.97 fps")
        XCTAssertEqual(MediaInfo.fpsText(24000.0 / 1001), "23.976 fps")
        XCTAssertEqual(MediaInfo.fpsText(12.5), "12.5 fps")
        XCTAssertNil(MediaInfo.fpsText(0))
    }
}
