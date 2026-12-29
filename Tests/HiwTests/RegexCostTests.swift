import XCTest
@testable import Hiw

/// #36: 되짚기가 폭발하는 정규식도 그만두라면 그만둔다 (이 테스트는 그만두지 못하면 끝나지 않는다)
final class RegexCostTests: XCTestCase {
    let names = (0..<10_000).map { i in String(repeating: "a", count: 20 + i % 40) + "_\(i).mp4" }

    func testCancelStopsCatastrophicRegex() async {
        let items = names.map { MediaItem(url: URL(fileURLWithPath: "/x/" + $0), isVideo: true) }
        var f = ItemFilter(); _ = f.add("/^(a+)+$/")
        let flag = CancelFlag()
        let started = Date()
        let task = Task.detached { arrange(items, key: .name, ascending: true, filter: f, cancelled: flag.get) }
        try? await Task.sleep(nanoseconds: 50_000_000)
        let cancelAt = Date(); flag.set()
        _ = await task.value
        print("REGEX cancel latency ms=\(Int(Date().timeIntervalSince(cancelAt) * 1000)) total=\(Int(Date().timeIntervalSince(started) * 1000))")
    }

    /// 보통 필터는 그대로 맞춘다
    func testNormalStillWorks() {
        let m = CustomFilter(text: "/_12\\d\\.mp4$/").matcher()!
        XCTAssertEqual(names.filter(m).count, 10)
        XCTAssertEqual(names.filter(CustomFilter(text: "_999.").matcher()!).count, 1)
    }
}
