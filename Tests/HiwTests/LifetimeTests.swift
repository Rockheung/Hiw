import XCTest
import Darwin
@testable import Hiw

/// #33 측정 (HIW_NATIVE_FILE, 수동): 영상을 열고 닫기를 되풀이할 때 스레드·FD·메모리가 쌓이는가.
/// 절반은 다 열리기 전에 닫는다 (느린 저장소에서 파일을 빨리 넘기는 경우)
@MainActor final class LifetimeTests: XCTestCase {
    static func threads() -> Int {
        var list: thread_act_array_t?; var n: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &n) == KERN_SUCCESS, let list else { return -1 }
        for i in 0..<Int(n) { mach_port_deallocate(mach_task_self_, list[i]) }
        vm_deallocate(mach_task_self_, vm_address_t(bitPattern: list), vm_size_t(Int(n) * MemoryLayout<thread_t>.stride))
        return Int(n)
    }
    static func fds() -> Int { (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? -1 }
    static func rssMB() -> Int {
        var info = mach_task_basic_info(); var c = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        _ = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(c)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &c) } }
        return Int(info.resident_size >> 20)
    }

    func testOpenCloseRepeated() async throws {
        guard let path = ProcessInfo.processInfo.environment["HIW_NATIVE_FILE"] else { throw XCTSkip("HIW_NATIVE_FILE 없음") }
        UserDefaults.standard.set(false, forKey: "play.autoplay")
        let rounds = Int(ProcessInfo.processInfo.environment["HIW_LIFETIME_ROUNDS"] ?? "") ?? 20
        func sample(_ tag: String) { FileHandle.standardError.write(("LIFE \(tag) threads=\(Self.threads()) fds=\(Self.fds()) rssMB=\(Self.rssMB())" + "\n").data(using: .utf8)!) }
        sample("start")
        for r in 0..<rounds {
            let m = VideoModel(url: URL(fileURLWithPath: path))
            if r % 2 == 0 {
                let t0 = Date()
                while m.loading, Date().timeIntervalSince(t0) < 30 { try await Task.sleep(nanoseconds: 10_000_000) }
                XCTAssertFalse(m.loading, "round \(r): 열리지 않음 (닫은 영상의 작업이 남아 막았을 수 있다)")
            } else {
                try await Task.sleep(nanoseconds: 1_000_000)   // 다 열리기 전에 닫기
            }
            m.close()
            sample("round\(r) \(r % 2 == 0 ? "loaded" : "early")")
        }
        for s in 1...(Int(ProcessInfo.processInfo.environment["HIW_LIFETIME_AFTER"] ?? "") ?? 5) { try await Task.sleep(nanoseconds: 1_000_000_000); sample("after+\(s)s") }
    }
}
