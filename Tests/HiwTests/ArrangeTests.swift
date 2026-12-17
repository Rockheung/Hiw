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

    func testSortFilterQuery() throws {
        try make("b10.mp4", bytes: 300, modified: 100)
        try make("b2.mov", bytes: 100, modified: 300)
        try make("a.jpg", bytes: 200, modified: 200)
        let items = scan([dir], deep: false)
        func names(_ k: SortKey, _ asc: Bool, _ f: KindFilter = .all, _ q: String = "") -> [String] {
            arrange(items, key: k, ascending: asc, kind: f, query: q).map(\.url.lastPathComponent)
        }
        XCTAssertEqual(names(.name, true), ["a.jpg", "b2.mov", "b10.mp4"])          // 숫자는 Finder 처럼
        XCTAssertEqual(names(.name, false), ["b10.mp4", "b2.mov", "a.jpg"])
        XCTAssertEqual(names(.size, false), ["b10.mp4", "a.jpg", "b2.mov"])
        XCTAssertEqual(names(.modified, false), ["b2.mov", "a.jpg", "b10.mp4"])
        XCTAssertEqual(names(.kind, true), ["a.jpg", "b2.mov", "b10.mp4"])
        XCTAssertEqual(names(.name, true, .video), ["b2.mov", "b10.mp4"])
        XCTAssertEqual(names(.name, true, .image), ["a.jpg"])
        XCTAssertEqual(names(.name, true, .all, "B1"), ["b10.mp4"])                // 대소문자 무시
    }
}
