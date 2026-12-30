import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// 목록 정렬 기준 (Finder 와 같은 항목)
enum SortKey: String, CaseIterable, Identifiable {
    case name, kind, modified, created, size
    var id: String { rawValue }
    var label: String {
        switch self {
        case .name: "이름"
        case .kind: "종류"
        case .modified: "수정일"
        case .created: "생성일"
        case .size: "크기"
        }
    }
    /// 처음 고를 때의 방향: 이름·종류는 오름차순, 날짜·크기는 최신·큰 것부터 (Finder 와 같게)
    var defaultAscending: Bool { self == .name || self == .kind }
}

/// 파일 정보 (정렬용). 한 번 읽어 둔다.
struct FileMeta {
    var size: Int64 = 0
    var modified: Date = .distantPast
    var created: Date = .distantPast
    static let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .creationDateKey]
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [URL: FileMeta] = [:]
    /// 처음 물을 때 읽고 기억한다 (어느 스레드에서나)
    static func cached(_ url: URL) -> FileMeta {
        lock.lock(); let hit = cache[url]; lock.unlock()
        if let hit { return hit }
        let m = FileMeta(url)
        lock.lock(); cache[url] = m; lock.unlock()
        return m
    }
    /// 목록을 다시 훑을 때 그 파일들의 기억을 버린다: 같은 경로의 파일이 바뀌었으면 다음에 물을 때 새로 읽는다
    static func forget(_ urls: [URL]) {
        lock.lock(); for u in urls { cache[u] = nil }; lock.unlock()
    }
    init(_ url: URL) {
        guard let v = try? url.resourceValues(forKeys: Self.keys) else { return }
        size = Int64(v.fileSize ?? 0)
        modified = v.contentModificationDate ?? .distantPast
        created = v.creationDate ?? .distantPast
    }
}

/// 사용자 정의 이름 필터. `/…/` 면 정규식, 아니면 키워드 포함 (SQL `like '%…%'` 처럼, 대소문자 무관)
struct CustomFilter: Codable, Hashable, Identifiable {
    var text: String
    var on = true
    var id: String { text }
    var isRegex: Bool { text.count >= 2 && text.hasPrefix("/") && text.hasSuffix("/") }
    /// 정규식이 틀렸으면 nil. 정규식은 되짚기가 폭발하면 이름 하나에도 끝나지 않으므로(#36),
    /// 매칭 도중에도 cancelled 를 물어 그만둔다 (그만두면 안 맞은 것으로 — 부른 쪽이 결과를 버린다)
    func matcher(cancelled: @escaping @Sendable () -> Bool = { false }) -> ((String) -> Bool)? {
        if isRegex {
            guard let re = try? NSRegularExpression(pattern: String(text.dropFirst().dropLast())) else { return nil }
            return { n in
                var hit = false
                re.enumerateMatches(in: n, options: .reportProgress, range: NSRange(n.startIndex..., in: n)) { m, _, stop in
                    if m != nil { hit = true; stop.pointee = true } else if cancelled() { stop.pointee = true }
                }
                return hit
            }
        }
        let k = text
        return { $0.localizedStandardContains(k) }
    }
}

/// 필터 조건: 체크를 끈 확장자·코덱 (끈 것만 기억하므로 새로 생긴 값은 기본으로 보인다), 켠 사용자 정의 필터 (모두 맞아야 보인다)
struct ItemFilter: Equatable {
    var hiddenExts: Set<String> = []
    var hiddenCodecs: Set<String> = []
    var custom: [CustomFilter] = []
    var active: Bool { !hiddenExts.isEmpty || !hiddenCodecs.isEmpty || custom.contains(where: \.on) }
    /// 켠 사용자 정의 필터의 판정 (한 번만 컴파일)
    func nameMatchers(cancelled: @escaping @Sendable () -> Bool = { false }) -> [(String) -> Bool] {
        custom.filter(\.on).compactMap { $0.matcher(cancelled: cancelled) }
    }
    /// codec: 아직 모르거나 없으면(이미지) nil — 코덱 조건으로는 거르지 않는다
    func passes(_ it: MediaItem, codec: String?, names: [(String) -> Bool]) -> Bool {
        if hiddenExts.contains(it.url.pathExtension.lowercased()) { return false }
        if let c = codec, hiddenCodecs.contains(c) { return false }
        let n = it.url.lastPathComponent
        return names.allSatisfy { $0(n) }
    }
    /// 추가: 틀린 정규식이면 오류 문구. 이미 있으면 다시 켠다
    mutating func add(_ raw: String) -> String? {
        let t = raw.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return "비어 있음" }
        let c = CustomFilter(text: t)
        guard c.matcher() != nil else { PTrace.log("filter addfail \(t)"); return "정규식이 올바르지 않음" }
        if let i = custom.firstIndex(where: { $0.id == c.id }) { custom[i].on = true } else { custom.append(c) }
        PTrace.log("filter add \(t) regex=\(c.isRegex)")
        return nil
    }
    mutating func remove(_ id: String) { custom.removeAll { $0.id == id }; PTrace.log("filter del \(id)") }
    mutating func set(_ id: String, on: Bool) {
        guard let i = custom.firstIndex(where: { $0.id == id }) else { return }
        custom[i].on = on; PTrace.log("filter \(on ? "on" : "off") \(id)")
    }
    /// 모두 보기: 조건을 다 끈다 (사용자 정의 필터 목록은 남긴다)
    mutating func clear() {
        hiddenExts = []; hiddenCodecs = []
        for i in custom.indices { custom[i].on = false }
    }
}

/// 필터 → 정렬. 같으면 이름으로 (순서가 흔들리지 않게).
func arrange(_ items: [MediaItem], key: SortKey, ascending: Bool, filter: ItemFilter = .init(), codecs: [URL: String] = [:],
             cancelled: @escaping @Sendable () -> Bool = { false }) -> [MediaItem] {
    let names = filter.nameMatchers(cancelled: cancelled)
    var filtered = items
    if filter.active {
        filtered = []
        for it in items {
            if cancelled() { return [] }       // 그만두라면 남은 이름은 보지 않는다 (부른 쪽이 결과를 버린다)
            if filter.passes(it, codec: codecs[it.url], names: names) { filtered.append(it) }
        }
    }
    func byName(_ a: MediaItem, _ b: MediaItem) -> ComparisonResult { a.url.path.localizedStandardCompare(b.url.path) }
    return filtered.sorted { a, b in
        let r: ComparisonResult
        switch key {
        case .name: r = byName(a, b)
        case .kind:
            let c = a.url.pathExtension.lowercased().compare(b.url.pathExtension.lowercased())
            r = c == .orderedSame ? byName(a, b) : c
        case .modified: r = a.meta.modified == b.meta.modified ? byName(a, b) : (a.meta.modified < b.meta.modified ? .orderedAscending : .orderedDescending)
        case .created: r = a.meta.created == b.meta.created ? byName(a, b) : (a.meta.created < b.meta.created ? .orderedAscending : .orderedDescending)
        case .size: r = a.meta.size == b.meta.size ? byName(a, b) : (a.meta.size < b.meta.size ? .orderedAscending : .orderedDescending)
        }
        return ascending ? r == .orderedAscending : r == .orderedDescending
    }
}

/// 필터 버튼: 누르면 확장자·코덱 체크 목록 (개수와 함께)
struct FilterButton: View {
    @Binding var filter: ItemFilter
    let items: [MediaItem]
    @ObservedObject var index: CodecIndex
    @State private var open = false
    private var codecs: [URL: String] { index.codecs }

    /// 값마다 개수. 개수는 다른 그룹의 조건을 통과한 것만 센다 (패싯 필터 관례): 확장자를 끄면 코덱 쪽 개수가 줄어든다.
    /// 값 목록은 전체에서 뽑는다 (0 개가 돼도 목록에 남아 다시 켤 수 있게).
    private func counts(_ f: (MediaItem) -> String?, others: (MediaItem) -> Bool) -> [(String, Int)] {
        var d: [String: Int] = [:]
        for it in items {
            guard let k = f(it), !k.isEmpty else { continue }
            d[k, default: 0] += others(it) ? 1 : 0
        }
        return d.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }

    var body: some View {
        Button { open.toggle() } label: {
            Image(systemName: "line.3.horizontal.decrease")
                .foregroundStyle(filter.active ? Color.accentColor : .secondary)
        }
        .buttonStyle(.plain).help("필터")
        .onChange(of: open) { _, o in if o { index.start(items) } }      // 코덱은 필터 창을 처음 열 때 훑기 시작한다
        .popover(isPresented: $open, arrowEdge: .bottom) {
            let exts = counts({ $0.url.pathExtension.lowercased() },
                              others: { it in codecs[it.url].map { !filter.hiddenCodecs.contains($0) } ?? true })
            let cods = counts({ codecs[$0.url] },
                              others: { !filter.hiddenExts.contains($0.url.pathExtension.lowercased()) })
            let pending = items.filter(\.isVideo).count - items.filter { $0.isVideo && codecs[$0.url] != nil }.count
            VStack(alignment: .leading, spacing: 10) {
                section("확장자", exts, \.hiddenExts)
                Divider()
                section("코덱", cods, \.hiddenCodecs)
                if pending > 0 { Text("코덱 확인 중… \(pending)개 남음").font(.caption).foregroundStyle(.secondary) }
                Divider()
                customSection
                if filter.active {
                    Divider()
                    Button("모두 보기") { filter.clear(); PTrace.log("filter clear") }
                }
            }
            .padding(12).frame(minWidth: 180)
            .task(id: CountKey(texts: filter.custom.map(\.text), items: items.map(\.url))) { await countCustom() }
        }
    }

    @State private var draft = ""
    @State private var draftError: String?

    /// 사용자 정의: 켜고 끄기, 삭제, 추가
    @ViewBuilder private var customSection: some View {
        Text("이름 (/…/ 는 정규식)").font(.caption).foregroundStyle(.secondary)
        ForEach($filter.custom) { $c in
            HStack {
                Toggle(isOn: Binding(get: { c.on }, set: { filter.set(c.id, on: $0) })) { Text(c.text).monospaced().lineLimit(1).truncationMode(.middle) }.toggleStyle(.checkbox)
                Spacer()
                Text(customCounts[c.text].map(String.init) ?? "…").foregroundStyle(.secondary).monospacedDigit()
                Button { filter.remove(c.id) } label: { Image(systemName: "minus.circle") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("삭제")
            }
        }
        HStack {
            TextField("키워드 또는 /정규식/", text: $draft).textFieldStyle(.roundedBorder).onSubmit(add)
                .onChange(of: draft) { _, _ in draftError = nil }
            Button(action: add) { Image(systemName: "plus.circle") }.buttonStyle(.plain).disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        if let e = draftError { Text(e).font(.caption).foregroundStyle(.red) }
    }

    /// 사용자 정의 필터마다 맞는 개수. 메인 스레드 밖에서 세고, 필터 목록이나 항목이 바뀌면 하던 것을 그만둔다 (#36)
    @State private var customCounts: [String: Int] = [:]
    private func countCustom() async {
        let (fs, names) = (filter.custom, items.map(\.url.lastPathComponent))
        let flag = CancelFlag()
        let r = await withTaskCancellationHandler {
            await Task.detached(priority: .userInitiated) { () -> [String: Int]? in
                var d: [String: Int] = [:]
                for c in fs {
                    guard let m = c.matcher(cancelled: flag.get) else { d[c.text] = 0; continue }
                    let s = Date()
                    var n = 0
                    for x in names { if flag.get() { break }; if m(x) { n += 1 } }
                    d[c.text] = n
                    if flag.get() { PTrace.log("filter count cancel \(c.text) after=\(Int(Date().timeIntervalSince(s) * 1000))ms"); return nil }
                    PTrace.log("filter count \(c.text) n=\(d[c.text]!) of=\(names.count) ms=\(Int(Date().timeIntervalSince(s) * 1000))")
                }
                return d
            }.value
        } onCancel: { flag.set() }
        if let r { customCounts = r }
    }

    private func add() {
        if let e = filter.add(draft) { draftError = e } else { draft = "" }
    }

    @ViewBuilder private func section(_ title: String, _ values: [(String, Int)], _ path: WritableKeyPath<ItemFilter, Set<String>>) -> some View {
        Text(title).font(.caption).foregroundStyle(.secondary)
        if values.isEmpty { Text("없음").foregroundStyle(.tertiary) }
        ForEach(values, id: \.0) { v, n in
            Toggle(isOn: Binding(get: { !filter[keyPath: path].contains(v) },
                                 set: { on in if on { filter[keyPath: path].remove(v) } else { filter[keyPath: path].insert(v) } })) {
                HStack { Text(v).monospaced(); Spacer(); Text("\(n)").foregroundStyle(.secondary).monospacedDigit() }
                    .opacity(n == 0 ? 0.4 : 1)      // 다른 그룹 조건 때문에 0 개
            }
            .toggleStyle(.checkbox)
        }
    }
}

/// 정렬 버튼: 누르면 기준·순서 메뉴
struct SortButton: View {
    @Binding var key: SortKey
    @Binding var ascending: Bool
    var body: some View {
        Menu {
            Picker("정렬", selection: Binding(get: { key }, set: { k in
                if k != key { key = k; ascending = k.defaultAscending }
            })) {
                ForEach(SortKey.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.inline)
            Divider()
            Picker("순서", selection: $ascending) {
                Text(key.defaultAscending ? "오름차순" : "오래된·작은 것부터").tag(true)
                Text(key.defaultAscending ? "내림차순" : "최신·큰 것부터").tag(false)
            }
            .pickerStyle(.inline)
        } label: {
            Image(systemName: "arrow.up.arrow.down")
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .foregroundStyle(.secondary)
        .help("정렬: \(key.label) \(ascending ? "↑" : "↓")")
    }
}

/// 칸 우클릭 메뉴
struct ItemContextMenu: View {
    let url: URL
    var folder = false
    var body: some View {
        Button("Finder 에서 보기") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        if !folder { Button("기본 앱으로 열기") { NSWorkspace.shared.open(url) } }
        Divider()
        Button("경로 복사") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.path, forType: .string)
        }
        Button("이름 복사") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.lastPathComponent, forType: .string)
        }
    }
}

/// 필터용 코덱 목록. 필요할 때(필터 창을 열 때)만 영상을 훑고, 결과는 0.3초마다 몰아서 알린다 (하나씩 알리면 다시 그리기가 잦다).
@MainActor
final class CodecIndex: ObservableObject {
    @Published private(set) var codecs: [URL: String] = [:]
    private var task: Task<Void, Never>?
    private var items: [MediaItem] = []

    /// 목록이 바뀌면 훑던 것을 멈춘다 (이미 안 것은 남긴다)
    func reset(_ items: [MediaItem]) { task?.cancel(); task = nil; self.items = items }

    func start(_ items: [MediaItem]) {
        self.items = items
        guard task == nil else { return }
        let todo = items.filter { $0.isVideo && codecs[$0.url] == nil }.map(\.url)
        guard !todo.isEmpty else { return }
        task = Task { [weak self] in
            var found: [URL: String] = [:]
            var last = Date()
            // 동시에 2개까지 (그리드 썸네일과 디스크를 나눠 쓴다)
            await withTaskGroup(of: (URL, String?).self) { g in
                var it = todo.makeIterator()
                for _ in 0..<2 { if let u = it.next() { g.addTask(priority: .utility) { (u, await MediaInfo.badge(for: u)?.codec) } } }
                while let (u, c) = await g.next() {
                    if Task.isCancelled { g.cancelAll(); break }
                    if let c, !c.isEmpty { found[u] = c }
                    if Date().timeIntervalSince(last) > 0.3, !found.isEmpty { self?.codecs.merge(found) { $1 }; found = [:]; last = Date() }
                    if let n = it.next() { g.addTask(priority: .utility) { (n, await MediaInfo.badge(for: n)?.codec) } }
                }
            }
            if !found.isEmpty { self?.codecs.merge(found) { $1 } }
            self?.task = nil
        }
    }
}

private struct CountKey: Equatable { let texts: [String]; let items: [URL] }

/// 다른 스레드에서 그만두라고 알리는 깃발
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock(); private var v = false
    func set() { lock.lock(); v = true; lock.unlock() }
    @Sendable func get() -> Bool { lock.lock(); defer { lock.unlock() }; return v }
}
