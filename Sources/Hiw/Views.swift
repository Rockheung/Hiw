import SwiftUI
import VideoToolbox
import AVKit
import UniformTypeIdentifiers

struct MediaItem: Identifiable, Hashable {
    let url: URL
    let isVideo: Bool
    var id: URL { url }
    /// 정렬용 크기·날짜: 필요할 때(이름 외 기준으로 정렬할 때) 처음 읽고 기억한다
    var meta: FileMeta { FileMeta.cached(url) }
    static func == (a: MediaItem, b: MediaItem) -> Bool { a.url == b.url && a.isVideo == b.isVideo }
    func hash(into h: inout Hasher) { h.combine(url) }
}

/// 확장자로 본 미디어 (아니면 nil)
func mediaItem(_ u: URL) -> MediaItem? {
    if videoExts.contains(u.pathExtension.lowercased()) { return .init(url: u, isVideo: true) }
    guard let t = UTType(filenameExtension: u.pathExtension) else { return nil }
    if t.conforms(to: .movie) || t.conforms(to: .video) { return .init(url: u, isVideo: true) }
    return t.conforms(to: .image) ? .init(url: u, isVideo: false) : nil
}

/// cancelled 가 참이 되면 훑기를 그만둔다 (부른 쪽이 결과를 버린다)
func scan(_ urls: [URL], deep: Bool = true, cancelled: () -> Bool = { false }) -> [MediaItem] {
    var out: [MediaItem] = []
    func add(_ u: URL) { if let m = mediaItem(u) { out.append(m) } }
    for u in urls {
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir)
        if isDir.boolValue {
            let e = FileManager.default.enumerator(at: realFolder(u), includingPropertiesForKeys: Array(FileMeta.keys), options: deep ? [.skipsHiddenFiles] : [.skipsHiddenFiles, .skipsSubdirectoryDescendants])
            while !cancelled(), let f = e?.nextObject() as? URL { add(f) }
        } else { add(u) }
    }
    FileMeta.forget(out.map(\.url))
    return out.sorted { $0.url.path.localizedStandardCompare($1.url.path) == .orderedAscending }
}

struct ContentView: View {
    @State private var items: [MediaItem] = []
    @State private var opened: MediaItem?
    @State private var picked = false         // 끌어다 놓은 파일들만 보이는 중 (폴더 전체가 아님)
    @State private var showURI = false
    @State private var uri = ""
    @State private var error: String?
    @ObservedObject private var requests = OpenRequests.shared
    /// 추적용: 창(ContentView)마다 번호
    @State private var viewID = ContentView.nextID()
    private static var counter = 0
    private static func nextID() -> Int { counter += 1; return counter }
    @State private var hovered: URL?      // 호버 중인 영상 칸 — 나머지를 어둡게
    @State private var selected: URL?     // 키보드로 고른 칸
    @State private var gridWidth: CGFloat = 800
    @AppStorage("open.restoreLast") private var restoreLast = true
    @AppStorage("open.last") private var lastLocation = ""
    @AppStorage("grid.sort") private var sortKey: SortKey = .name
    @AppStorage("grid.ascending") private var sortAscending = true
    @State private var filter = ItemFilter()
    /// 사용자 정의 필터 목록 (켜짐 포함) 은 다음 실행에도 남긴다
    @AppStorage("grid.customFilters") private var customFiltersJSON = ""
    /// 필터용 코덱. 관찰하지 않는다(코덱이 하나 확인될 때마다 그리드 전체를 다시 그리지 않게): 필터 창만 관찰하고,
    /// 코덱으로 거르는 중일 때만 onReceive 로 목록을 다시 짠다.
    @State private var codecIndex = CodecIndex()
    /// 보이는 목록 (필터·정렬 후). 그리드·이전/다음·방향키 모두 이 순서를 따른다.
    @State private var shown: [MediaItem] = []
    @State private var arrangeTask: Task<Void, Never>?
    /// 보고 있는 폴더. nil: 고른 파일들이나 여러 폴더
    @State private var folder: URL?
    @State private var folders: [URL] = []
    @State private var expanded = false        // 하위 폴더까지 펼쳐 보는 중
    @State private var history = FolderHistory()
    @State private var loadTask: Task<Void, Never>?
    @State private var loading = false
    @State private var loadingDeep = false
    /// 그리드 칸 (.. · 폴더 · 보이는 미디어)과 그 칸들의 폴더. 정렬이 끝날 때 함께 바뀐다
    @State private var entries: [GridEntry] = []
    @State private var entriesFolder: URL?
    @State private var scrollTarget: URL?       // 보이게 할 칸 (방향키로 고른 칸, 새 목록의 고른 폴더나 열린 파일)
    @State private var scrollAnimated = false   // 방향키로 옮길 때만
    @State private var pendingScroll = false
    @State private var pendingSelect: String?  // 새 폴더가 그려지면 고를 폴더 이름
    /// 이전/다음이 따르는 목록: 열린 파일이 있던 목록 (목록만 다른 폴더로 옮겨도 이어진다)
    @State private var playList: [MediaItem] = []
    /// 필터·정렬은 메인 스레드 밖에서 (파일이 많으면 정렬과 크기·날짜 읽기가 무겁다). 마지막 요청만 반영한다.
    private func rearrange() {
        let (its, k, asc, f) = (items, sortKey, sortAscending, filter)
        let (dir, dirs) = (folder, folders)
        let c = f.hiddenCodecs.isEmpty ? [:] : codecIndex.codecs
        arrangeTask?.cancel()
        arrangeTask = Task {
            let flag = CancelFlag(), s = Date()
            let r = await withTaskCancellationHandler {
                await Task.detached(priority: .userInitiated) {
                    (arrange(its, key: k, ascending: asc, filter: f, codecs: c, cancelled: flag.get), arrangeFolders(dirs, key: k, ascending: asc))
                }.value
            } onCancel: { flag.set() }
            if Task.isCancelled { PTrace.log("arrange cancel after=\(Int(Date().timeIntervalSince(s) * 1000))ms") }
            else {
                let (media, sub) = r
                shown = media
                entries = (dir.flatMap(parentFolder).map { [.up($0)] } ?? []) + sub.map { .folder($0) } + media.map { .media($0) }
                entriesFolder = dir
                keepPlayList()
                if pendingScroll {
                    let u = pendingSelect.flatMap { n in sub.first { $0.lastPathComponent == n } }
                    pendingScroll = false; pendingSelect = nil
                    DispatchQueue.main.async {      // 새 그리드가 그려진 뒤에 해야 그 칸까지 스크롤된다
                        if let u { selected = u }
                        scrollTarget = u ?? opened.flatMap { o in media.contains(o) ? o.url : nil }
                    }
                }
                PTrace.log("arrange items=\(its.count) folders=\(sub.count) shown=\(media.count) on=\(f.custom.filter(\.on).map(\.text)) first=\(media.prefix(5).map(\.url.lastPathComponent))")
            }
        }
    }

    @AppStorage("playerOnRight") private var playerOnRight = false      // 이전 설정 (목록 위치의 기본값으로만 읽는다)
    @AppStorage("grid.edge") private var gridEdgeRaw = ""
    @AppStorage("grid.extent") private var gridExtent: Double = -1      // 가장자리 목록의 폭/높이. -1: 자동
    @AppStorage("grid.collapsed") private var gridCollapsed = false
    @AppStorage("grid.handleX") private var handleX: Double = 0.97      // 접힌 버튼 위치 (창 크기 대비 0…1)
    @AppStorage("grid.handleY") private var handleY: Double = 0.5
    @State private var panelOffset = CGSize.zero        // 가운데 패널을 끌어 옮긴 양
    @State private var dragBase: CGFloat?                // 경계선 끌기 시작 시점의 목록 크기
    @State private var panelBase: CGSize?
    @State private var fill = false
    private static let spring = Animation.spring(response: 0.38, dampingFraction: 0.86)

    private var gridEdge: GridEdge { GridEdge(rawValue: gridEdgeRaw) ?? (playerOnRight ? .leading : .trailing) }
    private func layout(_ size: CGSize) -> GridLayout {
        GridLayout(size: size, edge: gridEdge, extent: gridExtent < 0 ? nil : gridExtent, collapsed: gridCollapsed, panelOffset: panelOffset)
    }
    /// 지금 보고 있는 위치 (목록 맨 위에 표시)
    private var location: String? {
        if let folder { return folder.path }
        if !lastLocation.isEmpty, items.isEmpty || items.allSatisfy({ $0.url.path.hasPrefix(lastLocation + "/") }) { return lastLocation }
        return commonFolder(items.map(\.url))
    }

    private func player(_ r: CGRect) -> some View {
        ZStack {
            Color.black
            if let m = opened {
                PlayerPane(item: m, items: playList, fill: fill, underTrafficLights: r.minX < 1 && r.minY < 1, onNav: { opened = $0 })
            }
        }
        .frame(width: max(r.width, 0), height: max(r.height, 0))
        .clipped()
        .onDrop(of: [.fileURL], isTargeted: nil) { dropped($0, play: true) }      // 영상 영역에 놓으면 바로 재생
        .position(x: r.midX, y: r.midY)
    }

    private func grid(underLights: Bool, panel: Bool, size: CGSize) -> some View {
        VStack(spacing: 0) {
            LocationBar(path: location, leadingInset: underLights ? 78 : 10,
                        picked: picked ? items.count : nil,
                        expanded: folder == nil ? nil : expanded, loading: loading, onExpand: toggleExpanded,
                        onLoadAll: { if let l = location { loadAll(l) } },
                        onCollapse: opened != nil ? { collapseGrid(size) } : nil,
                        edge: gridEdge,
                        accessories: AnyView(HStack(spacing: 8) {
                            FilterButton(filter: $filter, items: items, index: codecIndex)
                            SortButton(key: $sortKey, ascending: $sortAscending)
                        }))
                .background(panel ? Color.black.opacity(0.25) : .clear)
                .gesture(panel ? DragGesture(coordinateSpace: .named("root"))      // 가운데 패널: 위쪽 막대를 끌어 옮긴다
                    .onChanged { v in
                        if panelBase == nil { panelBase = panelOffset }
                        let l = layout(size), p = l.panelSize
                        let mx = max(0, (size.width - p.width) / 2), my = max(0, (size.height - p.height) / 2)
                        panelOffset = CGSize(width: min(max(panelBase!.width + v.translation.width, -mx), mx),
                                             height: min(max(panelBase!.height + v.translation.height, -my), my))
                    }
                    .onEnded { _ in panelBase = nil } : nil)
            Divider()
            gridBody
        }
    }

    /// 측정·점검용: HIW_AUTOFILTER="대기초|add:키워드|add:/정규식/|off:키워드|on:키워드|del:키워드|clear" (| 로 구분, 0.5초 간격). 팝오버와 같은 함수를 부른다
    private func startAutoFilter() {
        guard let spec = ProcessInfo.processInfo.environment["HIW_AUTOFILTER"] else { return }
        var steps = spec.components(separatedBy: "|")
        let wait = Double(steps.removeFirst()) ?? 0
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(wait))
            for st in steps {
                let (op, arg) = st.firstIndex(of: ":").map { (String(st[..<$0]), String(st[st.index(after: $0)...])) } ?? (st, "")
                switch op {
                case "add": if let e = filter.add(arg) { PTrace.log("filter err \(e)") }
                case "off": filter.set(arg, on: false)
                case "on": filter.set(arg, on: true)
                case "del": filter.remove(arg)
                case "clear": filter.clear()
                default: PTrace.log("filter unknown \(st)")
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
            PTrace.log("filter auto done saved=\(customFiltersJSON)")
        }
    }

    private var gridBody: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 6)], spacing: 6) {
                    ForEach(entries) { cell($0) }
                }.padding(6)
            }
            .id(entriesFolder)      // 다른 폴더로 옮기면 맨 위부터
            .background(Color.black.opacity(hovered != nil ? 0.3 : 0))      // 칸 사이·바탕도 함께 어둡게
            .animation(.easeOut(duration: GridCell.zoomDuration), value: hovered)
            .onChange(of: opened) { _, o in if let o { proxy.scrollTo(o.id) } }
            .onChange(of: scrollTarget) { _, t in
                guard let t else { return }
                withAnimation(scrollAnimated ? .easeOut(duration: 0.15) : nil) { proxy.scrollTo(t) }
                scrollTarget = nil; scrollAnimated = false
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            if !items.isEmpty, shown.isEmpty, folders.isEmpty {
                Text("조건에 맞는 항목 없음").foregroundStyle(.secondary).allowsHitTesting(false)
            } else if folder != nil {
                if items.isEmpty, folders.isEmpty { Text("미디어 없음").foregroundStyle(.secondary).allowsHitTesting(false) }
            } else if items.isEmpty, !loading {
                VStack(spacing: 12) {
                    Image(systemName: "photo.on.rectangle.angled").font(.system(size: 48))
                    Text("폴더/파일을 드롭하거나 ⌘O")
                }.foregroundStyle(.secondary).allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder private func cell(_ e: GridEntry) -> some View {
        Group {
            switch e {
            case .up(let u): FolderCell(url: u, up: true, dimmed: hovered != nil)
            case .folder(let u): FolderCell(url: u, up: false, dimmed: hovered != nil).contextMenu { ItemContextMenu(url: u, folder: true) }
            case .media(let it): GridCell(item: it, hoverEnabled: opened == nil, hovered: $hovered).contextMenu { ItemContextMenu(url: it.url) }
            }
        }
        .overlay {
            if opened?.url == e.url { Rectangle().stroke(Color.accentColor, lineWidth: 3).allowsHitTesting(false) }
            else if selected == e.url { Rectangle().stroke(Color.accentColor.opacity(0.6), style: StrokeStyle(lineWidth: 2, dash: [5, 3])).allowsHitTesting(false) }
        }
        .onTapGesture { selected = e.url; activate(e) }
    }

    // MARK: 목록 접기·펼치기
    private func collapseGrid(_ size: CGSize) {
        guard opened != nil else { return }
        // 버튼은 목록이 있던 변의 가운데(가운데 패널이었으면 패널 자리)에 둔다
        let e = gridEdge
        let mid: CGPoint = switch e {
        case .leading: CGPoint(x: 0, y: size.height / 2)
        case .trailing: CGPoint(x: size.width, y: size.height / 2)
        case .top: CGPoint(x: size.width / 2, y: 0)
        case .bottom: CGPoint(x: size.width / 2, y: size.height)
        case .center: CGPoint(x: size.width / 2, y: size.height / 2)
        }
        let p = GridLayout.snap(mid, to: e, in: size)
        handleX = p.x / max(size.width, 1); handleY = p.y / max(size.height, 1)
        withAnimation(Self.spring) { gridCollapsed = true }
    }
    private func expandGrid(at edge: GridEdge) {
        // 붙을 곳을 먼저 정하고(접힌 상태로 그쪽 변·가운데에 놓임) 다음 틀에서 펼친다 → 그 자리에서 커지며 열린다
        var t = Transaction(); t.disablesAnimations = true
        withTransaction(t) { gridEdgeRaw = edge.rawValue; if edge == .center { panelOffset = .zero } }
        DispatchQueue.main.async { withAnimation(Self.spring) { gridCollapsed = false } }
    }
    private func toggleGrid(_ size: CGSize) {
        if gridCollapsed { expandGrid(at: gridEdge) } else { collapseGrid(size) }
    }

    /// 목록·정렬·필터가 바뀌면 보이는 목록을 다시 짠다 (body 가 길어 타입 검사가 끝나지 않으므로 따로)
    private var arrangeHooks: ArrangeHooks {
        ArrangeHooks(items: items, sortKey: sortKey, ascending: sortAscending, filter: filter, index: codecIndex,
                     onItems: { hovered = nil; codecIndex.reset(items); rearrange() },      // 드롭 등으로 목록이 바뀌면 호버 해제, 코덱 확인은 필터 창을 열 때
                     rearrange: rearrange)
    }

    var body: some View {
        GeometryReader { g in
            let L = layout(g.size)
            let full = opened == nil
            let gr = full ? CGRect(origin: .zero, size: g.size) : L.grid
            let panel = !full && gridEdge == .center
            let _ = updateGridWidth(gr.width)
            let _ = updateSize(g.size)
            ZStack(alignment: .topLeading) {
                // 처음엔 목록만. 항목을 클릭하면 영상 영역이 나타난다.
                if !full { player(L.player) }
                if !full, L.docked {
                    let d = L.divider
                    let sign: CGFloat = gridEdge == .leading || gridEdge == .top ? 1 : -1
                    GridDivider(horizontal: gridEdge.horizontal,
                                onDrag: { delta in
                                    if dragBase == nil { dragBase = L.dockedExtent }
                                    gridExtent = Double(dragBase! + delta * sign)
                                },
                                onEnd: { dragBase = nil; gridExtent = Double(layout(g.size).dockedExtent) },
                                onCollapse: { collapseGrid(g.size) })
                        .frame(width: d.width, height: d.height).position(x: d.midX, y: d.midY)
                }
                grid(underLights: !panel && gr.minX < 1 && gr.minY < 1, panel: panel, size: g.size)
                    .frame(width: max(panel ? L.panelSize.width : gr.width, 0), height: max(panel ? L.panelSize.height : gr.height, 0))
                    .background(Color(nsColor: .windowBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: panel ? 12 : 0))
                    .overlay { if panel { RoundedRectangle(cornerRadius: 12).stroke(.white.opacity(0.15)) } }
                    .shadow(color: .black.opacity(panel ? 0.5 : 0), radius: 20, y: 6)
                    // 가운데 패널은 크기를 고정한 채 배율로 작게↔크게 (내용이 다시 배치되지 않게)
                    .scaleEffect(panel ? gr.width / max(L.panelSize.width, 1) : 1)
                    .frame(width: max(gr.width, 0), height: max(gr.height, 0))
                    .position(x: gr.midX, y: gr.midY)
                    .opacity(!full && gridCollapsed ? 0 : 1)
                    .allowsHitTesting(full || !gridCollapsed)
                if !full, gridCollapsed {
                    GridHandle(position: CGPoint(x: handleX * g.size.width, y: handleY * g.size.height), size: g.size,
                               onMove: { p in handleX = p.x / g.size.width; handleY = p.y / g.size.height },
                               onDrop: { p in
                                   let z = GridLayout.zone(for: p, in: g.size)
                                   let s = GridLayout.snap(p, to: z, in: g.size)
                                   withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) {
                                       handleX = s.x / g.size.width; handleY = s.y / g.size.height
                                   }
                                   var t = Transaction(); t.disablesAnimations = true
                                   withTransaction(t) { gridEdgeRaw = z.rawValue; panelOffset = .zero }
                               },
                               onOpen: { expandGrid(at: GridLayout.zone(for: CGPoint(x: handleX * g.size.width, y: handleY * g.size.height), in: g.size)) })
                }
            }
            .coordinateSpace(name: "root")
        }
        .ignoresSafeArea()
        .frame(minWidth: 800, minHeight: 400)
        .background(StartSize())
        .modifier(arrangeHooks)
        .onChange(of: opened) { _, _ in hovered = nil; keepPlayList() }
        .onChange(of: filter.custom) { _, c in
            customFiltersJSON = (try? JSONEncoder().encode(c)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        }
        .onAppear {
            if let d = customFiltersJSON.data(using: .utf8), let c = try? JSONDecoder().decode([CustomFilter].self, from: d) { filter.custom = c }
            PTrace.log("filter load \(filter.custom.map { "\($0.text)=\($0.on)" })")
            startAutoFilter()
            let args = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-") }.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            if !args.isEmpty { openFiles(args) }
            PTrace.log("view \(viewID) appear pending=\(requests.pending.count) items=\(items.count)")
            if !requests.pending.isEmpty { openFiles(requests.pending); requests.pending = [] }
            // 열 것이 없으면 마지막으로 연 위치 (설정에서 끌 수 있음)
            if items.isEmpty, !loading, restoreLast, !lastLocation.isEmpty, FileManager.default.fileExists(atPath: lastLocation) {
                go(URL(fileURLWithPath: lastLocation), then: .close)
            }
        }
        .onChange(of: requests.pending) { _, urls in
            guard !urls.isEmpty else { return }
            PTrace.log("view \(viewID) pending=\(urls.count) opened=\(opened != nil)")
            openFiles(urls); requests.pending = []
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { dropped($0, play: false) }
        .onCommand { c in
            switch c {
            case .open: open()
            case .goUp: goUp()
            case .goBack: goBack()
            case .goForward: goForward()
            case .openSelected: _ = openSelected()
            case .openURI: showURI = true
            case .closePlayer: opened = nil
            case .toggleFill: fill.toggle()
            case .swapSide: withAnimation(Self.spring) { gridEdgeRaw = gridEdge.opposite.rawValue }
            case .toggleGrid: toggleGrid(windowSize)
            default: break
            }
        }
        .onKey { code, mods in
            guard mods.intersection([.command, .control, .option, .shift]).isEmpty else { return false }
            switch code {
            case 53 where opened != nil: opened = nil      // Esc: 영상 영역 닫기 (목록 전체 화면)
            case 1: withAnimation(Self.spring) { gridEdgeRaw = gridEdge.opposite.rawValue }      // S: 목록을 반대쪽으로
            case 5 where opened != nil: toggleGrid(windowSize)      // G: 목록 접기·펼치기
            case 6: fill.toggle()               // Z: 전체 보기 ↔ 가득 채우기
            // 목록만 보일 때: 방향키로 선택, Return·space 로 열기
            case 123, 124, 125, 126 where opened == nil && !entries.isEmpty: moveSelection(code)
            case 36, 49 where opened == nil: return openSelected()
            default: return false
            }
            return true
        }
        .alert("URI 열기", isPresented: $showURI) {
            TextField("smb://host/share/dir, file://…, ~/Movies", text: $uri)
            Button("열기") { openURI() }
            Button("취소", role: .cancel) {}
        } message: { Text("Finder 가 해석하는 경로/URI") }
        .alert("실패", isPresented: .constant(error != nil)) { Button("확인") { error = nil } } message: { Text(error ?? "") }
    }

    // MARK: 폴더 탐색
    /// 목록을 바꾼 뒤 재생 영역: 그대로 / 닫기 / 첫 항목 열기 / 이 파일 열기
    private enum Then { case keep, close, first, file(URL) }

    /// 디스크를 메인 스레드 밖에서 읽고, 마지막 요청만 반영한다 (느린 저장소에서도 화면이 멈추지 않게)
    private func load<T: Sendable>(deep: Bool = false, _ read: @escaping @Sendable (CancelFlag) throws -> T, apply: @escaping (T) -> Void) {
        loadTask?.cancel(); loading = true; loadingDeep = deep
        loadTask = Task {
            let flag = CancelFlag()
            let r = await withTaskCancellationHandler {
                await Task.detached(priority: .userInitiated) { Result { try read(flag) } }.value
            } onCancel: { flag.set() }
            if Task.isCancelled { return }
            loading = false; loadingDeep = false
            switch r {
            case .success(let v): apply(v)
            case .failure(let e): error = "폴더를 열지 못했습니다: \(e.localizedDescription)"
            }
        }
    }

    /// 폴더로 이동. deep 이면 하위 폴더의 미디어까지 펼친다. next 는 뒤로·앞으로가 쓴다 (없으면 방문으로 기록)
    private func go(_ to: URL, deep: Bool = false, next: FolderHistory? = nil, then: Then = .keep) {
        let target = to.standardizedFileURL
        PTrace.log("view \(viewID) go deep=\(deep)")
        load(deep: deep) { flag in
            deep ? FolderListing(items: scan([target], cancelled: flag.get)) : try FolderListing.read(target)
        } apply: { l in
            var h = next ?? history
            if next == nil { h.visit(target, from: folder) }
            history = h
            if case .file = then { pendingSelect = nil } else { pendingSelect = folder.flatMap { childName(toward: $0, in: target) } }
            selected = nil; hovered = nil
            folder = target; folders = l.folders; expanded = deep; picked = false
            lastLocation = target.path
            setItems(l.items, then: then)
        }
    }

    /// 고른 파일들이나 여러 폴더 (폴더는 하위까지)
    private func openSet(_ urls: [URL], then: Then) {
        load(deep: true) { flag in (scan(urls, cancelled: flag.get), !urls.contains(where: isFolder)) } apply: { found, onlyFiles in
            guard !found.isEmpty else { return }
            remember(urls)
            selected = nil; hovered = nil
            folder = nil; folders = []; expanded = false; picked = onlyFiles
            setItems(found, then: then)
        }
    }

    private func setItems(_ list: [MediaItem], then: Then) {
        var list = list
        switch then {
        case .keep: break
        case .close: opened = nil
        case .first: opened = list.first ?? opened
        case .file(let u): if !list.contains(where: { sameFile($0.url, u) }), let m = mediaItem(u) { list.append(m) }      // 숨김 파일 등
        }
        // 열린 파일은 같은 URL 로 둔다 (표기만 달라도 재생이 처음부터 다시 열린다)
        if let o = opened, let i = list.firstIndex(where: { sameFile($0.url, o.url) }) { list[i] = o }
        items = list; pendingScroll = true
        rearrange()      // 미디어는 같고 폴더만 다를 수도 있다
    }

    private func keepPlayList() { if let o = opened, shown.contains(o) { playList = shown } }

    private func goUp() { if let u = folder.flatMap(parentFolder) { go(u) } }
    private func goBack() { var h = history; if let u = h.goBack(from: folder) { go(u, next: h) } }
    private func goForward() { var h = history; if let u = h.goForward(from: folder) { go(u, next: h) } }
    private func toggleExpanded() {
        if loadingDeep { loadTask?.cancel(); loading = false; loadingDeep = false; return }      // 훑는 중에 다시 누르면 그만둔다
        if let folder { go(folder, deep: !expanded) }
    }
    private func activate(_ e: GridEntry) {
        switch e {
        case .up(let u), .folder(let u): go(u)
        case .media(let m): opened = m
        }
    }
    private func openSelected() -> Bool {
        guard let s = selected, let e = entries.first(where: { $0.url == s }) else { return false }
        activate(e); return true
    }

    /// 끌어다 놓은 항목으로 목록을 바꾼다. 파일만 놓았으면 '폴더의 파일 N개' 상태. play 면 첫 항목을 바로 연다 (영상 영역에 놓았을 때).
    private func dropped(_ providers: [NSItemProvider], play: Bool) -> Bool {
        Task {
            var urls: [URL] = []
            for p in providers {
                if let d = try? await p.loadItem(forTypeIdentifier: "public.file-url") as? Data,
                   let u = URL(dataRepresentation: d, relativeTo: nil) { urls.append(u) }
            }
            show(urls, then: play ? .first : .close)
        }
        return true
    }

    /// 폴더 하나면 그 폴더로, 아니면 고른 것들만
    private func show(_ urls: [URL], then: Then) {
        if urls.count == 1, isFolder(urls[0]) { remember(urls); go(urls[0], then: then) } else if !urls.isEmpty { openSet(urls, then: then) }
    }

    /// 폴더의 미디어 전체로 목록을 바꾼다. 열려 있는 영상은 그대로 둔다.
    private func loadAll(_ path: String) { go(URL(fileURLWithPath: path)) }

    /// 파일 하나: 그 파일을 열고 그 폴더를 목록으로 보여 준다 (이전/다음으로 이웃 파일 탐색). 여러 개·폴더: 그것들을 목록으로.
    func openFiles(_ urls: [URL]) {
        PTrace.log("view \(viewID) openFiles \(urls.count)")
        if urls.count == 1, !isFolder(urls[0]) {
            let file = urls[0].standardizedFileURL
            remember(urls)
            opened = FileManager.default.fileExists(atPath: file.path) ? mediaItem(file) : nil
            playList = opened.map { [$0] } ?? []
            go(file.deletingLastPathComponent(), then: opened == nil ? .keep : .file(file))
        } else { show(urls, then: .close) }
    }

    /// 최근 항목에 남기고, 다음 시작 때 열 위치(폴더)를 기억한다
    private func remember(_ urls: [URL]) {
        for u in urls { RecentItems.shared.note(u) }
        guard let u = urls.first else { return }
        var dir: ObjCBool = false
        FileManager.default.fileExists(atPath: u.path, isDirectory: &dir)
        lastLocation = (urls.count == 1 && !dir.boolValue ? u.deletingLastPathComponent() : u).path
    }

    @State private var windowSize = CGSize(width: 800, height: 400)
    private func updateSize(_ s: CGSize) {
        if s != windowSize { DispatchQueue.main.async { windowSize = s } }
    }
    private func updateGridWidth(_ w: CGFloat) {
        if abs(w - gridWidth) > 0.5 { DispatchQueue.main.async { gridWidth = w } }
    }

    /// 방향키로 선택 이동. 위·아래는 한 줄(열 수)만큼.
    private func moveSelection(_ key: UInt16) {
        let cols = max(1, Int((gridWidth - 12 + 6) / (160 + 6)))
        let list = entries
        let i = selected.flatMap { s in list.firstIndex { $0.url == s } } ?? -1
        let step = key == 123 ? -1 : key == 124 ? 1 : key == 126 ? -cols : cols
        let n = i < 0 ? 0 : min(max(i + step, 0), list.count - 1)
        selected = list[n].url; scrollAnimated = true; scrollTarget = selected
    }

    func openURI() {
        let input = uri
        Task {
            do { let u = try await URIResolver.resolve(input); show([u], then: .close) }
            catch { self.error = error.localizedDescription }
        }
    }

    func open() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = true; p.allowsMultipleSelection = true
        if p.runModal() == .OK {
            show(p.urls, then: .close)
        }
    }
}

/// 그리드·상세 공통의 작은 정보 캡슐 (형식·코덱, 해상도·비트레이트)
struct BadgeChip: View {
    let text: String
    var body: some View {
        Text(text).font(.system(size: 9, weight: .medium, design: .monospaced)).foregroundStyle(.white)
            .padding(.horizontal, 4).padding(.vertical, 1).background(.black.opacity(0.55), in: Capsule())
    }
}

/// 그리드 칸. 칸은 항상 정사각형.
/// - 이미지·영상 공통: 평소엔 칸과 같은 면적을 영상 비율로 변형해 칸 안에 overflow hidden 으로 표시한다
///   (칸 100×100, 영상 2:1 → 141×71 을 가운데 정렬해 100×100 으로 잘라 보임).
///   마우스를 올리면 짧은 변이 칸 한 변이 되도록(2:1 → 200×100) 커지며 이웃을 덮고,
///   (영상은) 확대가 끝나는 시점에 소리 없이 반복 재생을 시작한다. 호버 중엔 나머지 칸을 어둡게 한다.
struct GridCell: View {
    let item: MediaItem
    @Environment(\.accessibilityReduceMotion) private var reduceMotion      // '동작 줄이기' 설정이면 확대 애니메이션 없음
    var testImage: NSImage? = nil          // 테스트용: 썸네일 주입
    var testHover = false                  // 테스트용: 호버 상태 고정
    var hoverEnabled = true                // 재생 영역이 열려 있으면 호버 동작(확대·어둡게·재생) 없음
    private var dimmed: Bool { hovered != nil && hovered != item.url }
    @State private var img: NSImage?
    @State private var inBase = false
    @State private var inExp = false
    @State private var playing = false
    @State private var useSoft = false      // AVFoundation 으로 재생 불가 → ffmpeg 미리보기
    @State private var badge: MediaInfo.Badge?
    @Binding var hovered: URL?
    @State private var probe = HoverProbe.Box()

    static let zoomDuration = 0.2
    private var hover: Bool { hoverEnabled && (inBase || inExp || testHover) }

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay { GeometryReader { g in content(side: min(g.size.width, g.size.height), visible: g.bounds(of: .scrollView)).frame(width: g.size.width, height: g.size.height) } }
            .contentShape(Rectangle())
            .background(HoverProbe(box: probe))
            .onHover { inBase = $0 }
            .onDisappear { inBase = false; inExp = false; if hovered == item.url { hovered = nil } }
            .task(id: hover) {      // 드래그 중에는 '벗어남' 이벤트가 오지 않을 수 있어, 호버 중엔 실제 커서 위치를 확인한다
                while hover, !testHover, !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    if !Task.isCancelled, !cursorInside() { inBase = false; inExp = false }
                }
            }
            .overlay { Color.black.opacity(dimmed ? 0.4 : 0).allowsHitTesting(false).animation(reduceMotion ? nil : .easeOut(duration: Self.zoomDuration), value: dimmed) }
            .zIndex(hover ? 10 : 0)
            .onChange(of: hover) { _, h in
                if h { hovered = item.url } else if hovered == item.url { hovered = nil }
            }
            .task(id: item.url) { if let t = testImage { img = t } else { img = await ThumbCache.shared.gridThumb(item.url) } }
            .task(id: item.url) { if item.isVideo { badge = await MediaInfo.badge(for: item.url) } }
            .task(id: hover) {                       // 확대가 끝나면, 재생 가능한 영상이면 재생
                guard hover, item.isVideo else { playing = false; return }       // 재생은 영상만
                if testHover { playing = false; return }
                try? await Task.sleep(nanoseconds: UInt64((Self.zoomDuration + 0.03) * 1e9))   // 확대가 끝난 뒤 재생
                guard !Task.isCancelled else { return }
                let asset = AVURLAsset(url: item.url)
                var avOK = false
                if (try? await asset.load(.isPlayable)) == true,
                   let tr = try? await asset.loadTracks(withMediaType: .video).first,
                   (try? await tr.load(.isDecodable)) == true { avOK = true }
                guard !Task.isCancelled else { return }
                useSoft = !avOK
                playing = true                                 // 어떤 영상이든: AVFoundation 이 안 되면 FFmpeg
            }
            .help(item.url.lastPathComponent)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(item.url.lastPathComponent)
            .accessibilityValue(badge.map { "\($0.type), \($0.spec)" } ?? (item.isVideo ? "영상" : "이미지"))
            .accessibilityAddTraits(.isButton)
    }

    /// 커서가 칸 또는 확대된 영역 안에 있는가
    private func cursorInside() -> Bool {
        guard let v = probe.view, let w = v.window else { return false }
        let tex = testImage ?? img
        let a = tex.map { $0.size.width / max($0.size.height, 1) } ?? 16.0 / 9
        let s = min(v.bounds.width, v.bounds.height)
        let area = v.bounds.insetBy(dx: -max(a - 1, 0) * s / 2, dy: -max(1 / a - 1, 0) * s / 2)
        let p = v.convert(w.mouseLocationOutsideOfEventStream, from: nil)
        let moved = area.offsetBy(dx: probe.shift.width, dy: v.isFlipped ? probe.shift.height : -probe.shift.height)
        return v.bounds.contains(p) || moved.contains(p)
    }

    static func shift(_ r: CGRect, into v: CGRect?) -> CGSize {
        guard let v else { return .zero }
        func axis(_ lo: CGFloat, _ hi: CGFloat, _ vlo: CGFloat, _ vhi: CGFloat) -> CGFloat {
            if hi - lo > vhi - vlo { return (vlo + vhi - lo - hi) / 2 }      // 화면보다 크면 가운데
            if lo < vlo { return vlo - lo }
            if hi > vhi { return vhi - hi }
            return 0
        }
        return CGSize(width: axis(r.minX, r.maxX, v.minX, v.maxX), height: axis(r.minY, r.maxY, v.minY, v.maxY))
    }

    private func chip(_ t: String, side s: CGFloat, alignment: Alignment) -> some View {
        BadgeChip(text: t).frame(width: s, height: s, alignment: alignment).padding(4).allowsHitTesting(false)
    }

    @ViewBuilder private func content(side s: CGFloat, visible: CGRect?) -> some View {
        let tex = testImage ?? img
        do {
            let a = tex.map { $0.size.width / max($0.size.height, 1) } ?? 16.0 / 9
            // 평소: 칸과 같은 면적(s²), 영상 비율 a → 폭 √a·s, 높이 s/√a
            let w = a.squareRoot() * s, h = s / a.squareRoot()
            // 호버: 짧은 변 = s (2:1 → 2s × s)
            let hw = a >= 1 ? a * s : s, hh = a >= 1 ? s : s / a
            // 확대 영역이 보이는 영역 밖으로 나가면, 반대쪽으로 당겨 모서리에 붙인다
            let shift = hover ? Self.shift(CGRect(x: (s - hw) / 2, y: (s - hh) / 2, width: hw, height: hh), into: visible) : .zero
            let _ = probe.shift = shift
            ZStack {
                Rectangle().fill(.quaternary).frame(width: s, height: s)
                ZStack {
                    Rectangle().fill(.black.opacity(0.08))
                    if let tex { Image(nsImage: tex).resizable().scaledToFit() }
                }
                .frame(width: hover ? hw : w, height: hover ? hh : h)
                .clipped()
                .shadow(color: .black.opacity(hover ? 0.5 : 0), radius: hover ? 12 : 0, y: 4)
                .onHover { inExp = $0 }
                .offset(shift)
                if !hover, item.isVideo { Image(systemName: "play.fill").font(.caption).padding(4).background(.black.opacity(0.5), in: Circle()).foregroundStyle(.white)
                    .frame(width: s, height: s, alignment: .bottomTrailing).padding(4).allowsHitTesting(false) }
                if !hover, let badge {
                    chip(badge.spec, side: s, alignment: .topTrailing)      // 해상도 · 비트레이트
                    chip(badge.type, side: s, alignment: .topLeading)       // 형식 · 코덱
                    if let len = badge.length { chip(len, side: s, alignment: .bottomLeading) }      // 재생 시간
                }
            }
            .frame(width: s, height: s, alignment: .center)
            .mask { Rectangle().frame(width: hover ? s * 8 : s, height: hover ? s * 8 : s) }   // 평소엔 칸 밖을 숨김, 호버 시 해제
            .animation(reduceMotion ? nil : .easeOut(duration: Self.zoomDuration), value: hover)
            // 플레이어(NSView)는 mask/shadow/clip 같은 오프스크린 효과 밖에 둔다 — 그 안에 있으면 그려지지 않는다.
            .overlay {
                if playing && hover {
                    Group { if useSoft { SoftHoverPlayer(url: item.url) } else { HoverPlayer(url: item.url) } }
                        .frame(width: hw, height: hh).offset(shift).allowsHitTesting(false)
                }
            }
        }
    }
}

/// 칸의 NSView 를 붙잡아 두어 커서 위치를 직접 물어볼 수 있게 한다
struct HoverProbe: NSViewRepresentable {
    final class Box { weak var view: NSView?; var shift = CGSize.zero }
    let box: Box
    func makeNSView(context: Context) -> NSView { let v = NSView(); box.view = v; return v }
    func updateNSView(_ v: NSView, context: Context) { box.view = v }
}

/// 호버 미리보기: 소리 없이 반복 재생
struct HoverPlayer: NSViewRepresentable {
    let url: URL
    final class Host: NSView {
        let player = AVPlayer()
        var obs: NSObjectProtocol?
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            (layer as? AVPlayerLayer)?.videoGravity = .resizeAspect
            (layer as? AVPlayerLayer)?.player = player
        }
        // 백킹 레이어로 두어야 뷰 크기에 맞게 자동으로 크기가 조정된다 (직접 layer 를 대입하면 크기 0 으로 남아 안 보인다).
        override func makeBackingLayer() -> CALayer { AVPlayerLayer() }
        required init?(coder: NSCoder) { fatalError() }
        func load(_ url: URL) {
            let item = AVPlayerItem(url: url)
            player.replaceCurrentItem(with: item)
            player.isMuted = true
            obs = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
                self?.player.seek(to: .zero); self?.player.play()
            }
            player.play()
        }
        func stop() { player.pause(); player.replaceCurrentItem(with: nil); if let o = obs { NotificationCenter.default.removeObserver(o) }; obs = nil }
    }
    func makeNSView(context: Context) -> Host { let h = Host(frame: .zero); h.load(url); return h }
    func updateNSView(_ v: Host, context: Context) {}
    static func dismantleNSView(_ v: Host, coordinator: ()) { v.stop() }
}

// MARK: - Detail

/// 영상 영역 안의 확대 상태. offset 은 영역 중심 기준 이동량.
/// 핀치 한 사이클(손가락을 대고 뗄 때까지)에는 창 크기 조절과 영상 확대 중 하나만 한다. 사이클이 시작될 때 정한다:
/// - 확대: 창을 더 키울 수 있으면 창만 (화면에 닿으면 거기서 멈춤), 이미 화면에 꽉 찼으면 영상 확대
/// - 축소: 영상이 확대돼 있으면 영상만 (원래 크기에서 멈춤), 아니면 창 축소
/// 한계에 닿으면 햅틱을 한 번 주고, 다음 동작은 손을 떼고 다시 핀치해야 시작된다.
struct PinchCycle {
    enum Mode { case window, content }
    static let quiet = 0.3          // 단계 정보가 없는 입력은 이만큼 끊기면 새 사이클
    var mode: Mode?
    var hitLimit = false
    private var last = 0.0
    mutating func event(phase: NSEvent.Phase, now: Double = ProcessInfo.processInfo.systemUptime) {
        if phase.contains(.began) || phase.contains(.mayBegin) || (phase.isEmpty && now - last > Self.quiet) { mode = nil; hitLimit = false }
        last = now
    }
    mutating func end() { mode = nil; hitLimit = false }
}

struct ZoomState: Equatable {
    var scale: CGFloat = 1
    var offset: CGSize = .zero

    /// 점 c(영역 중심 기준)가 가리키는 영상 위치를 고정한 채 k 배 확대
    mutating func zoom(by k: CGFloat, around c: CGPoint, area: CGSize) {
        scale *= k
        offset = CGSize(width: c.x - (c.x - offset.width) * k, height: c.y - (c.y - offset.height) * k)
        clamp(area: area)
    }
    /// 확대한 영역이 화면을 벗어나 빈 곳이 보이지 않게 (가로·세로 따로)
    mutating func clamp(area: CGSize) {
        let lx = max(0, (scale - 1) * area.width / 2), ly = max(0, (scale - 1) * area.height / 2)
        offset.width = min(max(offset.width, -lx), lx)
        offset.height = min(max(offset.height, -ly), ly)
        if scale <= 1.0001 { scale = 1; offset = .zero }
    }
}

struct ZoomModifier: ViewModifier {
    @Binding var zoom: ZoomState
    func body(content: Content) -> some View {
        GeometryReader { g in
            content
                .frame(width: g.size.width, height: g.size.height)
                .scaleEffect(zoom.scale)
                .offset(zoom.offset)
                .frame(width: g.size.width, height: g.size.height)
                .clipped()
                .gesture(DragGesture().onChanged { v in      // 확대 중에는 끌어서 이동
                    guard zoom.scale > 1 else { return }
                    zoom.offset = CGSize(width: zoom.offset.width + v.location.x - v.startLocation.x - zoomDragBase.width,
                                         height: zoom.offset.height + v.location.y - v.startLocation.y - zoomDragBase.height)
                    zoomDragBase = CGSize(width: v.location.x - v.startLocation.x, height: v.location.y - v.startLocation.y)
                    zoom.clamp(area: g.size)
                }.onEnded { _ in zoomDragBase = .zero }, including: zoom.scale > 1 ? .all : .subviews)
        }
    }
    @State private var zoomDragBase = CGSize.zero
}
extension View { func zoomable(_ z: Binding<ZoomState>) -> some View { modifier(ZoomModifier(zoom: z)) } }

struct PlayerPane: View {
    let item: MediaItem
    let items: [MediaItem]
    let fill: Bool
    let underTrafficLights: Bool
    let onNav: (MediaItem) -> Void
    @State private var badge: MediaInfo.Badge?

    /// 이 Mac 이 그 코덱을 하드웨어(VideoToolbox)로 푸는지: hw | sw. 모르는 코덱이면 표시하지 않는다.
    private func decoderLabel(_ codec: String) -> String? {
        let c = codec.lowercased()
        let type: CMVideoCodecType?
        if c.contains("264") || c.contains("avc") { type = kCMVideoCodecType_H264 }
        else if c.contains("265") || c.contains("hevc") { type = kCMVideoCodecType_HEVC }
        else if c.contains("av1") || c.contains("av01") { type = kCMVideoCodecType_AV1 }
        else if c.contains("vp9") { type = kCMVideoCodecType_VP9 }
        else if c.contains("prores") || c.hasPrefix("ap") { type = kCMVideoCodecType_AppleProRes422 }
        else if c.isEmpty { type = nil }
        else { return "sw" }      // 그 밖(mpeg2·vp8·wmv 등)은 FFmpeg 소프트웨어
        guard let type else { return nil }
        return VTIsHardwareDecodeSupported(type) ? "hw" : "sw"
    }
    @State private var over = false
    @State private var zoom = ZoomState()      // 영상 확대 (창이 화면 크기에 닿은 뒤)
    @State private var probe = HoverProbe.Box()
    @State private var cycle = PinchCycle()
    @State private var rotation = 0     // 시계 방향 90° 단위 (0...3), 보기 전용 — 파일은 바꾸지 않는다
    @State private var standIn: String?  // 영상이 대신 띄운 프레임을 보여 주는 중: "" 이면 로딩만, 아니면 프록시 형식

    func rotate(_ d: Int) { rotation = (rotation + d + 4) % 4 }

    /// 핀치: 확대는 창을 화면 크기까지 키운 뒤 남는 만큼 영상을 커서 위치 중심으로 확대(영역 밖은 잘림, 최대 16384px).
    /// 축소는 반대 순서: 영상 확대를 먼저 되돌리고, 그다음 창을 줄인다.
    private func pinch(_ m: CGFloat, phase: NSEvent.Phase, at loc: NSPoint, window w: NSWindow) {
        guard let v = probe.view else { return }
        cycle.event(phase: phase)
        if phase.contains(.ended) || phase.contains(.cancelled) { cycle.end(); return }
        guard m != 0 else { return }
        NotificationCenter.default.post(name: .hiwGesture, object: nil)      // 재생 중이면 멈췄다가 끝나면 이어서
        let side = max(min(v.bounds.width, v.bounds.height), 1)
        let p = v.convert(loc, from: nil)
        let c = CGPoint(x: p.x - v.bounds.midX, y: v.bounds.midY - p.y)       // 영역 중심 기준, 아래쪽이 +
        let k = 1 + m
        if cycle.mode == nil {
            cycle.mode = k > 1 ? (windowAtMax(w) ? .content : .window) : (zoom.scale > 1.0001 ? .content : .window)
        }
        func limit() {          // 이 사이클의 한계: 한 번만 햅틱
            if !cycle.hitLimit { cycle.hitLimit = true; NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
        }
        switch cycle.mode! {
        case .window:
            if abs(WindowZoom.apply(w, magnification: k - 1) - 1) < 0.0005 { limit() }          // 화면에 닿음 / 최소 크기
        case .content:
            let before = zoom.scale
            let after = min(max(before * k, 1), 16384 / side)
            if after != before { zoom.zoom(by: after / before, around: c, area: v.bounds.size) } else { limit() }      // 원래 크기 / 최대 확대
        }
    }

    private func windowAtMax(_ w: NSWindow) -> Bool {
        guard let a = w.screen?.visibleFrame else { return false }
        return w.frame.width >= a.width - 1 || w.frame.height >= a.height - 1
    }

    func go(_ d: Int) {
        let i = items.firstIndex(of: item)
        guard let i, items.indices.contains(i + d) else { return }
        onNav(items[i + d])
    }

    var body: some View {
        ZStack {
            if item.isVideo {
                VideoDetail(url: item.url, rotation: rotation, fill: fill, zoom: $zoom, over: over, standIn: $standIn,
                            onConverted: { onNav(MediaItem(url: $0, isVideo: true)) }, onEdge: { go($0) }).id(item.url)
            } else { ImageDetail(url: item.url, rotation: rotation, fill: fill, zoom: $zoom).id(item.url) }
        }
        .overlay(alignment: .top) {      // 그리드와 같은 요소·크기: 좌상단 형식·코덱, 우상단 해상도·비트레이트
            if item.isVideo, let badge {
                HStack(spacing: 4) {
                    // 형식 · 코덱 · 디코더(hw|sw)
                    BadgeChip(text: [badge.type, decoderLabel(badge.codec)].compactMap { $0 }.joined(separator: " · "))
                    // 지금 보이는 프레임이 원본이 아니다: 프록시면 그 형식, 그리고 원본을 기다리는 로딩
                    if let s = standIn {
                        HStack(spacing: 3) {
                            if !s.isEmpty { Text(s) }
                            ProgressView().controlSize(.mini).scaleEffect(0.6).frame(width: 9, height: 9)
                        }
                        .font(.system(size: 9, weight: .medium, design: .monospaced)).foregroundStyle(.white)
                        .padding(.horizontal, 4).padding(.vertical, 1).background(.black.opacity(0.55), in: Capsule())
                        .environment(\.colorScheme, .dark).transition(.opacity)
                    }
                    Spacer()
                    BadgeChip(text: [badge.spec, badge.fps].compactMap { $0 }.joined(separator: " · "))      // 해상도 · 비트레이트 · 프레임레이트
                }
                .animation(.easeOut(duration: 0.15), value: standIn)
                    .padding(8).padding(.top, underTrafficLights ? 22 : 0).allowsHitTesting(false)
            }
        }
        .background(HoverProbe(box: probe))
        .onHover { over = $0 }
        .task(id: item.url) {
            badge = nil
            guard item.isVideo else { return }
            badge = await MediaInfo.badge(for: item.url)
        }
        .onChange(of: item) { _, _ in rotation = 0; zoom = ZoomState() }
        .onKey { code, mods in
            if code == 15, mods.intersection([.command, .control, .option]).isEmpty {   // R
                rotate(mods.contains(.shift) ? -1 : 1); return true
            }
            guard !item.isVideo, code == 123 || code == 124 else { return false }
            go(code == 124 ? 1 : -1); return true
        }
        .onSwipe(enabled: !item.isVideo && over) { d in go(d) }
        .onMagnify(enabled: over) { m, phase, loc, w in pinch(m, phase: phase, at: loc, window: w) }
        // 핀치를 이어 가며 손가락을 옮기면 확대된 화면을 옮긴다 (확대돼 있을 때만). 트랙패드에서 움직인 비율만큼 영상 영역에서 움직인다.
        .onReceive(NotificationCenter.default.publisher(for: .hiwPinchPan)) { n in
            guard over, zoom.scale > 1, let v = probe.view,
                  let dx = n.userInfo?["dx"] as? CGFloat, let dy = n.userInfo?["dy"] as? CGFloat else { return }
            zoom.offset.width += dx * v.bounds.width
            zoom.offset.height -= dy * v.bounds.height          // 트랙패드는 위가 +, 화면은 아래가 +
            zoom.clamp(area: v.bounds.size)
        }
        .onKey { code, mods in
            guard mods.isEmpty, code == 29 else { return false }        // 0: 확대 초기화
            zoom = ZoomState(); return true
        }
        .onCommand { c in
            switch c {
            case .rotateCW: rotate(1)
            case .rotateCCW: rotate(-1)
            case .resetZoom: zoom = ZoomState()
            case .nextKeyframe where !item.isVideo: go(1)          // 이미지: 다음/이전 파일
            case .prevKeyframe where !item.isVideo: go(-1)
            default: break
            }
        }
    }
}

/// 콘텐츠를 90° 단위로 돌리되, 돌린 결과가 영역에 꽉 맞도록 가로·세로를 바꿔서 배치한다.
struct RotatedBox<Content: View>: View {
    let rotation: Int
    @ViewBuilder let content: Content
    var body: some View {
        GeometryReader { g in
            let quarter = rotation % 2 == 1
            content
                .frame(width: quarter ? g.size.height : g.size.width, height: quarter ? g.size.width : g.size.height)
                .rotationEffect(.degrees(Double(rotation) * 90))
                .position(x: g.size.width / 2, y: g.size.height / 2)
        }
    }
}

struct ImageDetail: View {
    let url: URL
    let rotation: Int
    let fill: Bool
    @Binding var zoom: ZoomState
    @State private var img: NSImage?
    var body: some View {
        RotatedBox(rotation: rotation) {
            Color.clear.overlay {
                if let img { Image(nsImage: img).resizable().aspectRatio(contentMode: fill ? .fill : .fit) } else { ProgressView() }
            }
            .clipped()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .zoomable($zoom)
        .task { img = await Task.detached { NSImage(contentsOf: url) }.value }
    }
}

/// AVPlayer 의 영상만 그린다. AVPlayerView 는 controlsStyle 이 .none 이어도 여는 동안·못 여는 파일에서 자체 표시를 그리므로 쓰지 않는다.
struct PlayerLayer: NSViewRepresentable {
    let player: AVPlayer
    let fill: Bool
    final class Host: NSView {
        override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true }
        required init?(coder: NSCoder) { fatalError() }
        override func makeBackingLayer() -> CALayer { AVPlayerLayer() }      // 백킹 레이어라야 뷰 크기를 따라간다
        /// 마우스 이벤트를 가져가지 않는다 (확대 중 끌어서 이동·탭 등은 SwiftUI 가 받는다)
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        var playerLayer: AVPlayerLayer? { layer as? AVPlayerLayer }
    }
    func makeNSView(context: Context) -> Host { let v = Host(); v.playerLayer?.player = player; return v }
    func updateNSView(_ v: Host, context: Context) { v.playerLayer?.videoGravity = fill ? .resizeAspectFill : .resizeAspect }
    static func dismantleNSView(_ v: Host, coordinator: ()) { v.playerLayer?.player = nil }
}


struct VideoDetail: View {
    @StateObject private var m: VideoModel
    let rotation: Int
    let fill: Bool
    @Binding var zoom: ZoomState
    let over: Bool          // 커서가 영상 영역 위에 있는가
    @Binding var standIn: String?     // 대신 띄운 프레임 표시 (상단 형식 칩 옆, MediaDetail 이 그린다)
    let onConverted: (URL) -> Void
    var onEdge: (Int) -> Void = { _ in }      // 재생 경계 너머로 스와이프: 이전/다음 파일
    @State private var navigating = false       // 방금 탐색함
    @State private var nearBottom = false       // 커서가 아래쪽에 있음
    init(url: URL, rotation: Int, fill: Bool, zoom: Binding<ZoomState>, over: Bool, standIn: Binding<String?>, onConverted: @escaping (URL) -> Void, onEdge: @escaping (Int) -> Void = { _ in }) {
        _m = StateObject(wrappedValue: VideoModel(url: url)); self.rotation = rotation; self.fill = fill; _zoom = zoom; self.over = over
        _standIn = standIn
        self.onConverted = onConverted; self.onEdge = onEdge
    }
    /// 아래쪽 판(탐색 바): 마우스가 아래쪽에 있거나, 키로 탐색하거나, 스와이프하는 동안
    private var controls: Bool { navigating || nearBottom || m.swipeStrip }
    private static let sheetHeight: CGFloat = 110

    /// 영상 아래에 뜨는 어두운 판: 안내/변환, 파일 이름, 재생 조작 (키프레임 줄은 스와이프 중 커서가 아래쪽에 있을 때)
    private var sheet: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let pr = m.problem {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                    Text(pr).font(.caption2).lineLimit(2)
                    if let e = m.convertError { Text(e).font(.caption2).foregroundStyle(.red).lineLimit(2) }
                    Spacer()
                    if m.converting { ProgressView().controlSize(.small) }
                    // 디코딩하지 못하는 코덱은 변환 없이 FFmpeg 로 보고, 프록시는 저절로 만든다 (SoftFrameSource)
                    if !m.undecodable {
                        Button("열화 없이 변환") {
                            m.converting = true; m.convertError = nil
                            Task {
                                do { onConverted(try await Converter.losslessRemux(m.url)) }
                                catch { m.convertError = error.localizedDescription }
                                m.converting = false
                            }
                        }.controlSize(.small).disabled(m.converting)
                    }
                }.padding(.horizontal, 8)
            }
            // 키프레임 줄: 스와이프 중이고 커서가 탐색 바가 뜨는 아래쪽에 있을 때만 (평소에는 영상을 가리지 않게)
            if m.swipeStrip && nearBottom {
                CenterKeyframeStrip(m: m).transition(.move(edge: .bottom).combined(with: .opacity))
            }
            HStack {
                Text(m.url.lastPathComponent).lineLimit(1)
                Spacer()
                Text(m.loading ? "키프레임 스캔 중…" : m.scanning ? "키프레임 \(m.keyframes.count)개 (스캔 중…)" : "키프레임 \(m.keyframes.count)개").foregroundStyle(.secondary)
            }.font(.caption).padding(.horizontal, 8)
            ControlBar(m: m, clock: m.clock).padding(.horizontal, 10).padding(.bottom, 6)      // 관례대로 맨 아래
        }
        .padding(.top, 24)
        .background(LinearGradient(colors: [.clear, .black.opacity(0.7), .black.opacity(0.85)], startPoint: .top, endPoint: .bottom))
        .environment(\.colorScheme, .dark)
    }

    var body: some View {
        GeometryReader { g in
            RotatedBox(rotation: rotation) {
                ZStack {
                    if !m.undecodable, !m.slowOpen { PlayerLayer(player: m.player, fill: fill) }     // 소프트 경로에선 숨김 (재생 불가 아이콘 방지)
                    FrameLayerView(display: m.display, natural: m.natural, xf: m.xf, fill: fill, visible: m.ownMode)
                }
            }
            .frame(width: g.size.width, height: g.size.height)
            .zoomable($zoom)
            .overlay(alignment: .bottom) { sheet.opacity(controls ? 1 : 0).allowsHitTesting(controls) }
            .animation(.easeOut(duration: 0.18), value: controls)
            .animation(.easeOut(duration: 0.15), value: m.swipeStrip && nearBottom)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                if case .active(let p) = phase { nearBottom = p.y > g.size.height - Self.sheetHeight } else { nearBottom = false }
            }
        }
        .task(id: m.activity) {
            guard m.activity > 0 else { return }
            navigating = true
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if !Task.isCancelled { navigating = false }
        }
        .overlay(alignment: .center) { if m.loading { ProgressView().controlSize(.small) } }
        .onChange(of: m.standInText, initial: true) { _, v in standIn = v }
        .onDisappear { m.close(); standIn = nil }
        .onKey { code, mods in
            guard mods.intersection([.command, .control, .option]).isEmpty else { return false }
            let shift = mods.contains(.shift)
            switch code {
            case 3: m.step(shift ? -1 : 1)                       // F / ⇧F: 다음 / 이전 프레임
            case 123, 124:                                       // ←/→: 키프레임 (⇧ 조합은 사용하지 않음)
                if shift { return false }
                m.jump(code == 124 ? 1 : -1)
            case 126: m.jump(-1)
            case 125: m.jump(1)
            case 49: m.toggle()
            case 37: m.loop.toggle()                             // L: 반복 재생
            case 46: m.muted.toggle()                            // M: 음소거
            default: return false
            }
            return true
        }
        .onCommand { c in
            switch c {
            case .togglePlay: m.toggle()
            case .nextKeyframe: m.jump(1)
            case .prevKeyframe: m.jump(-1)
            case .nextFrame: m.step(1)
            case .prevFrame: m.step(-1)
            case .toggleLoop: m.loop.toggle()
            default: break
            }
        }
        .onScrollX(enabled: over) { dx, shift, t in m.onEdge = onEdge; m.scrub(dx: dx, shift: shift, time: t) }
        .onDisappear { m.player.pause() }
    }
}

/// 스와이프 중 화면 가운데에 뜨는 키프레임 줄 (조작 불가, 지금 키프레임이 가운데)
struct CenterKeyframeStrip: View {
    /// 계속 탐색 중일 때의 불투명도: 영상을 가리지 않되 키프레임이 바뀌는 건 보이게
    static let fadedOpacity = 0.3
    @ObservedObject var m: VideoModel
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 4) {
                    ForEach(Array(m.keyframes.enumerated()), id: \.offset) { i, t in KeyframeCell(m: m, index: i, time: t).id(i) }
                }.padding(.horizontal, 8)
            }
            .frame(height: 118)
            .onAppear { if m.shown >= 0 { proxy.scrollTo(m.shown, anchor: .center) } }
            .onChange(of: m.shown) { _, c in if c >= 0 { proxy.scrollTo(c, anchor: .center) } }
        }
        .padding(.vertical, 6)
        .background(.black.opacity(0.35))
        .environment(\.colorScheme, .dark)
    }
}

struct KeyframeCell: View {
    @ObservedObject var m: VideoModel
    let index: Int
    let time: CMTime
    @State private var img: NSImage?
    var body: some View {
        VStack(spacing: 2) {
            ZStack {
                Rectangle().fill(.quaternary)
                if let img { Image(nsImage: img).resizable().scaledToFit() }
            }
            .frame(width: (90 * m.aspect).rounded(), height: 90)
            .overlay(Rectangle().stroke(m.shown == index ? Color.accentColor : .clear, lineWidth: 3))
            Text(fmt(time.seconds)).font(.caption2.monospacedDigit())
        }
        .onTapGesture { m.seek(toKeyframe: index) }
        .task { img = await m.thumb(at: time) }
    }
    func fmt(_ s: Double) -> String {
        guard s.isFinite, s >= 0 else { return "--:--" }
        let t = Int(s); return String(format: "%d:%02d:%02d.%03d", t / 3600, t / 60 % 60, t % 60, Int((s - Double(t)) * 1000))
    }
}



private struct ArrangeHooks: ViewModifier {
    let items: [MediaItem]
    let sortKey: SortKey
    let ascending: Bool
    let filter: ItemFilter
    let index: CodecIndex
    let onItems: () -> Void
    let rearrange: () -> Void
    func body(content: Content) -> some View {
        content
            .onChange(of: items, initial: true) { _, _ in onItems() }
            .onChange(of: sortKey) { _, _ in rearrange() }
            .onChange(of: ascending) { _, _ in rearrange() }
            .onChange(of: filter) { _, _ in rearrange() }
            .onReceive(index.$codecs) { (_: [URL: String]) in if !filter.hiddenCodecs.isEmpty { rearrange() } }
    }
}
