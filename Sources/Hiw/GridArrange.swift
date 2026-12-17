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

/// 종류 필터
enum KindFilter: String, CaseIterable, Identifiable {
    case all, video, image
    var id: String { rawValue }
    var label: String {
        switch self {
        case .all: "전체"
        case .video: "영상"
        case .image: "이미지"
        }
    }
}

/// 파일 정보 (정렬용). 한 번 읽어 둔다.
struct FileMeta {
    var size: Int64 = 0
    var modified: Date = .distantPast
    var created: Date = .distantPast
    static let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .creationDateKey]
    init(_ url: URL) {
        guard let v = try? url.resourceValues(forKeys: Self.keys) else { return }
        size = Int64(v.fileSize ?? 0)
        modified = v.contentModificationDate ?? .distantPast
        created = v.creationDate ?? .distantPast
    }
}

/// 필터 → 정렬. 같으면 이름으로 (순서가 흔들리지 않게).
func arrange(_ items: [MediaItem], key: SortKey, ascending: Bool, kind: KindFilter, query: String) -> [MediaItem] {
    let q = query.trimmingCharacters(in: .whitespaces)
    let filtered = items.filter { it in
        switch kind {
        case .all: break
        case .video: if !it.isVideo { return false }
        case .image: if it.isVideo { return false }
        }
        return q.isEmpty || it.url.lastPathComponent.localizedStandardContains(q)
    }
    func byName(_ a: MediaItem, _ b: MediaItem) -> ComparisonResult { a.url.path.localizedStandardCompare(b.url.path) }
    let sorted = filtered.sorted { a, b in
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
    return sorted
}

/// 목록 위 막대: 이름 검색, 종류 필터, 정렬
struct ArrangeBar: View {
    @Binding var query: String
    @Binding var kind: KindFilter
    @Binding var key: SortKey
    @Binding var ascending: Bool
    let shown: Int
    let total: Int

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("이름 검색", text: $query).textFieldStyle(.plain)
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
            .frame(maxWidth: 220)

            Picker("", selection: $kind) {
                ForEach(KindFilter.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()

            Spacer(minLength: 0)
            if shown != total {
                Text("\(shown)/\(total)").foregroundStyle(.secondary).monospacedDigit()
            }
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
                Label(key.label, systemImage: ascending ? "arrow.up" : "arrow.down")
            }
            .menuStyle(.borderlessButton).fixedSize()
            .help("정렬")
        }
        .font(.system(size: 12))
        .padding(.horizontal, 10)
        .frame(height: 30)
    }
}

/// 칸 우클릭 메뉴
struct ItemContextMenu: View {
    let item: MediaItem
    var body: some View {
        Button("Finder 에서 보기") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
        Button("기본 앱으로 열기") { NSWorkspace.shared.open(item.url) }
        Divider()
        Button("경로 복사") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(item.url.path, forType: .string)
        }
        Button("이름 복사") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(item.url.lastPathComponent, forType: .string)
        }
    }
}
