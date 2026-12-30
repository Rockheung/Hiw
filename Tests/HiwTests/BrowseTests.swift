import XCTest
@testable import Hiw

final class BrowseTests: XCTestCase {
    private var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("hiw-browse-\(UUID().uuidString)")
        for d in ["b", "a10", "a2", ".hidden", "Some.app/Contents", "b/deep", "v1.0"] {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent(d), withIntermediateDirectories: true)
        }
        for f in ["2.mp4", "1.png", "note.txt", ".x.mp4", "b/in.mp4", "b/deep/in2.webm"] { try Data(count: 1).write(to: dir.appendingPathComponent(f)) }
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("link"), withDestinationURL: dir.appendingPathComponent("b"))
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("broken"), withDestinationURL: dir.appendingPathComponent("none"))
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    func testListing() throws {
        let l = try FolderListing.read(dir)
        XCTAssertEqual(arrangeFolders(l.folders, key: .size, ascending: false).map(\.lastPathComponent), ["a2", "a10", "b", "link", "v1.0"])
        XCTAssertEqual(arrangeFolders(l.folders, key: .name, ascending: false).first?.lastPathComponent, "v1.0")
        XCTAssertEqual(l.items.map(\.url.lastPathComponent), ["1.png", "2.mp4"])
        XCTAssertEqual(try FolderListing.read(dir.appendingPathComponent("link")).items.map(\.url.lastPathComponent), ["in.mp4"])
        XCTAssertEqual(scan([dir.appendingPathComponent("link")]).count, 2)
        let raw = URL(fileURLWithPath: dir.path)      // 돌려주는 경로는 물은 폴더의 표기를 따른다
        XCTAssertTrue(try FolderListing.read(raw.standardizedFileURL).items.allSatisfy { $0.url.path.hasPrefix(raw.standardizedFileURL.path + "/") })
        XCTAssertThrowsError(try FolderListing.read(dir.appendingPathComponent("none")))
    }
    func testScanStops() {
        XCTAssertEqual(scan([dir]).count, 4)
        XCTAssertEqual(scan([dir], cancelled: { true }).count, 0)
    }
    func testParentAndChild() {
        let u = { URL(fileURLWithPath: $0) }
        XCTAssertNil(parentFolder(u("/")))
        XCTAssertEqual(parentFolder(u("/a"))?.path, "/")
        XCTAssertEqual(parentFolder(u("/a/b/"))?.path, "/a")
        XCTAssertEqual(childName(toward: u("/a/b/c"), in: u("/a")), "b")
        XCTAssertEqual(childName(toward: u("/a"), in: u("/")), "a")
        XCTAssertNil(childName(toward: u("/ab/c"), in: u("/a")))
        XCTAssertNil(childName(toward: u("/a"), in: u("/a")))
    }
    func testHistory() {
        let (a, b, c) = (URL(fileURLWithPath: "/a"), URL(fileURLWithPath: "/b"), URL(fileURLWithPath: "/c"))
        var h = FolderHistory()
        h.visit(a, from: nil); h.visit(a, from: a)
        XCTAssertNil(h.goBack(from: a))
        h.visit(b, from: a)
        XCTAssertEqual(h.goBack(from: b), a)
        XCTAssertEqual(h.goForward(from: a), b)
        XCTAssertEqual(h.goBack(from: b), a)
        h.visit(c, from: a)
        XCTAssertNil(h.goForward(from: c))
        XCTAssertEqual(h.goBack(from: c), a)
    }
}
