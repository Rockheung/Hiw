import SwiftUI

/// 폴더 하나의 내용: 바로 아래 폴더와 미디어 (하위는 훑지 않는다)
struct FolderListing {
    var folders: [URL] = []
    var items: [MediaItem] = []

    /// 숨김 항목은 뺀다. 패키지(.app, 사진 보관함 등)는 Finder 처럼 폴더로 보지 않는다. 못 읽으면 던진다.
    static func read(_ folder: URL) throws -> FolderListing {
        var r = FolderListing()
        // 폴더 자체가 심볼릭 링크면 그대로는 못 읽는다 → 가리키는 곳을 읽되, 경로는 들어온 길로 둔다 (.. 이 온 곳으로 돌아가게)
        let real = realFolder(folder)
        let all = try FileManager.default.contentsOfDirectory(at: real, includingPropertiesForKeys: Array(FileMeta.keys) + [.isDirectoryKey, .isSymbolicLinkKey],
                                                              options: .skipsHiddenFiles)
        // 시스템이 돌려주는 경로의 표기가 물은 것과 다를 수 있다 (/tmp ↔ /private/tmp) → 한 가지로 맞춘다. 같으면 미리 읽은 정보가 든 URL 을 그대로 쓴다
        let same = all.first.map { $0.deletingLastPathComponent().path == folder.path } ?? true
        func named(_ u: URL) -> URL { same ? u : folder.appendingPathComponent(u.lastPathComponent) }
        for u in all {
            let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            // 심볼릭 링크는 가리키는 곳이 폴더인지 본다
            if v?.isDirectory == true || (v?.isSymbolicLink == true && isFolder(u)) {
                if u.pathExtension.isEmpty || (try? u.resourceValues(forKeys: [.isPackageKey]))?.isPackage != true { r.folders.append(named(u)) }
            } else if let m = mediaItem(named(u)) { r.items.append(m) }
        }
        FileMeta.forget(r.folders + r.items.map(\.url))
        r.items.sort { $0.url.path.localizedStandardCompare($1.url.path) == .orderedAscending }
        return r
    }
}

/// 심볼릭 링크면 가리키는 곳, 아니면 그대로
func realFolder(_ u: URL) -> URL {
    (try? u.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true ? u.resolvingSymlinksInPath() : u
}

func isFolder(_ u: URL) -> Bool {
    var d: ObjCBool = false
    return FileManager.default.fileExists(atPath: u.path, isDirectory: &d) && d.boolValue
}

/// 상위 폴더. 맨 위(/)면 nil
func parentFolder(_ u: URL) -> URL? {
    let s = u.standardizedFileURL
    return s.path == "/" ? nil : s.deletingLastPathComponent()
}

func sameFile(_ a: URL, _ b: URL) -> Bool { a == b || a.standardizedFileURL.path == b.standardizedFileURL.path }

/// from 이 folder 안쪽이면, folder 바로 아래에서 from 쪽으로 가는 폴더의 이름 (상위로 올라왔을 때 방금 나온 폴더를 고른다)
func childName(toward from: URL, in folder: URL) -> String? {
    let a = from.standardizedFileURL.pathComponents, b = folder.standardizedFileURL.pathComponents
    return a.count > b.count && Array(a.prefix(b.count)) == b ? a[b.count] : nil
}

/// 뒤로·앞으로
struct FolderHistory: Equatable {
    private(set) var back: [URL] = []
    private(set) var forward: [URL] = []
    mutating func visit(_ to: URL, from: URL?) {
        guard let from, !sameFile(from, to) else { return }
        back.append(from); forward = []
    }
    mutating func goBack(from: URL?) -> URL? {
        guard let u = back.popLast() else { return nil }
        if let from { forward.append(from) }
        return u
    }
    mutating func goForward(from: URL?) -> URL? {
        guard let u = forward.popLast() else { return nil }
        if let from { back.append(from) }
        return u
    }
}

/// 그리드의 한 칸: 상위 폴더(..), 폴더, 미디어
enum GridEntry: Identifiable, Hashable {
    case up(URL), folder(URL), media(MediaItem)
    var id: URL { url }
    var url: URL {
        switch self {
        case .up(let u), .folder(let u): u
        case .media(let m): m.url
        }
    }
}

/// 폴더의 정렬: 파일과 같은 기준을 쓰되, 폴더에 뜻이 없는 종류·크기면 이름순
func arrangeFolders(_ folders: [URL], key: SortKey, ascending: Bool) -> [URL] {
    let byName = key == .kind || key == .size
    return arrange(folders.map { MediaItem(url: $0, isVideo: false) }, key: byName ? .name : key, ascending: byName || ascending).map(\.url)
}

/// 폴더 칸 (.. 포함)
struct FolderCell: View {
    let url: URL
    let up: Bool
    let dimmed: Bool
    @State private var over = false
    var body: some View {
        Color.primary.opacity(over ? 0.12 : 0.05)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                VStack(spacing: 6) {
                    Image(systemName: up ? "arrow.turn.left.up" : "folder.fill")
                        .font(.system(size: 44)).foregroundStyle(up ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.accentColor))
                        .frame(height: 56)
                    Text(up ? ".." : url.lastPathComponent)
                        .font(.system(size: 12)).lineLimit(2).truncationMode(.middle).multilineTextAlignment(.center)
                }.padding(8)
            }
            .overlay { Color.black.opacity(dimmed ? 0.4 : 0).allowsHitTesting(false) }
            .contentShape(Rectangle())
            .onHover { over = $0 }
            .help(url.path)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(up ? "상위 폴더" : "폴더 \(url.lastPathComponent)")
            .accessibilityAddTraits(.isButton)
    }
}
