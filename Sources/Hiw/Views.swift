import SwiftUI
import AVKit
import UniformTypeIdentifiers

struct MediaItem: Identifiable, Hashable {
    let url: URL
    let isVideo: Bool
    var id: URL { url }
}

func scan(_ urls: [URL], deep: Bool = true) -> [MediaItem] {
    var out: [MediaItem] = []
    func add(_ u: URL) {
        if videoExts.contains(u.pathExtension.lowercased()) { out.append(.init(url: u, isVideo: true)); return }
        guard let t = UTType(filenameExtension: u.pathExtension) else { return }
        if t.conforms(to: .movie) || t.conforms(to: .video) { out.append(.init(url: u, isVideo: true)) }
        else if t.conforms(to: .image) { out.append(.init(url: u, isVideo: false)) }
    }
    for u in urls {
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir)
        if isDir.boolValue {
            let e = FileManager.default.enumerator(at: u, includingPropertiesForKeys: nil, options: deep ? [.skipsHiddenFiles] : [.skipsHiddenFiles, .skipsSubdirectoryDescendants])
            while let f = e?.nextObject() as? URL { add(f) }
        } else { add(u) }
    }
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
    @State private var hovered: URL?      // 호버 중인 영상 칸 — 나머지를 어둡게
    @State private var selected: URL?     // 키보드로 고른 칸
    @State private var gridWidth: CGFloat = 800
    @AppStorage("open.restoreLast") private var restoreLast = true
    @AppStorage("open.last") private var lastLocation = ""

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
        if !lastLocation.isEmpty, items.isEmpty || items.allSatisfy({ $0.url.path.hasPrefix(lastLocation + "/") }) { return lastLocation }
        return commonFolder(items.map(\.url))
    }

    private func player(_ r: CGRect) -> some View {
        ZStack {
            Color.black
            if let m = opened {
                PlayerPane(item: m, items: items, fill: fill, underTrafficLights: r.minX < 1 && r.minY < 1, onNav: { opened = $0 })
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
                        onLoadAll: { if let l = location { loadAll(l) } },
                        onCollapse: opened != nil ? { collapseGrid(size) } : nil)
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

    private var gridBody: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 6)], spacing: 6) {
                    ForEach(items) { it in
                        GridCell(item: it, hoverEnabled: opened == nil, hovered: $hovered)
                            .overlay {
                                if opened == it { Rectangle().stroke(Color.accentColor, lineWidth: 3).allowsHitTesting(false) }
                                else if selected == it.url { Rectangle().stroke(Color.accentColor.opacity(0.6), style: StrokeStyle(lineWidth: 2, dash: [5, 3])).allowsHitTesting(false) }
                            }
                            .onTapGesture { selected = it.url; opened = it }
                            .id(it.id)
                    }
                }.padding(6)
            }
            .background(Color.black.opacity(hovered != nil ? 0.3 : 0))      // 칸 사이·바탕도 함께 어둡게
            .animation(.easeOut(duration: GridCell.zoomDuration), value: hovered)
            .onChange(of: opened) { _, o in if let o { proxy.scrollTo(o.id) } }
            .onChange(of: selected) { _, s in if let s { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(s) } } }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            if items.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "photo.on.rectangle.angled").font(.system(size: 48))
                    Text("폴더/파일을 드롭하거나 ⌘O")
                }.foregroundStyle(.secondary).allowsHitTesting(false)
            }
        }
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
        .onChange(of: items) { _, _ in hovered = nil }       // 드롭 등으로 목록이 바뀌면 호버 해제
        .onChange(of: opened) { _, _ in hovered = nil }
        .onAppear {
            let args = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-") }.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            if !args.isEmpty { openFiles(args) }
            if !requests.pending.isEmpty { openFiles(requests.pending); requests.pending = [] }
            // 열 것이 없으면 마지막으로 연 위치 (설정에서 끌 수 있음)
            if items.isEmpty, restoreLast, !lastLocation.isEmpty, FileManager.default.fileExists(atPath: lastLocation) {
                let u = URL(fileURLWithPath: lastLocation)
                var dir: ObjCBool = false
                FileManager.default.fileExists(atPath: u.path, isDirectory: &dir)
                items = scan([u]); opened = nil; picked = false
            }
        }
        .onChange(of: requests.pending) { _, urls in
            guard !urls.isEmpty else { return }
            openFiles(urls); requests.pending = []
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { dropped($0, play: false) }
        .onCommand { c in
            switch c {
            case .open: open()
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
            case 123, 124, 125, 126 where opened == nil && !items.isEmpty: moveSelection(code)
            case 36, 49 where opened == nil: if let s = selected, let it = items.first(where: { $0.url == s }) { opened = it } else { return false }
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

    /// 파일 하나: 그 폴더를 목록으로 보여 주고 그 파일을 연다 (이전/다음으로 이웃 파일 탐색). 여러 개·폴더: 그것들을 목록으로.
    /// 끌어다 놓은 항목으로 목록을 바꾼다. 파일만 놓았으면 '폴더의 파일 N개' 상태. play 면 첫 항목을 바로 연다 (영상 영역에 놓았을 때).
    private func dropped(_ providers: [NSItemProvider], play: Bool) -> Bool {
        Task {
            var urls: [URL] = []
            for p in providers {
                if let d = try? await p.loadItem(forTypeIdentifier: "public.file-url") as? Data,
                   let u = URL(dataRepresentation: d, relativeTo: nil) { urls.append(u) }
            }
            let found = scan(urls)
            guard !found.isEmpty else { return }
            remember(urls)
            items = found
            picked = !urls.contains { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            opened = play ? found.first : nil
        }
        return true
    }

    /// 폴더의 미디어 전체로 목록을 바꾼다 (하위 폴더 제외). 열려 있는 영상은 그대로 둔다.
    private func loadAll(_ folder: String) {
        let all = scan([URL(fileURLWithPath: folder)], deep: false)
        guard !all.isEmpty else { return }
        withAnimation(Self.spring) { items = all; picked = false }
        if let o = opened { opened = all.first { $0.url.standardizedFileURL == o.url.standardizedFileURL } ?? o }
    }

    func openFiles(_ urls: [URL]) {
        remember(urls); picked = false
        var dir: ObjCBool = false
        if urls.count == 1, FileManager.default.fileExists(atPath: urls[0].path, isDirectory: &dir), !dir.boolValue {
            let file = urls[0].standardizedFileURL
            let all = scan([file.deletingLastPathComponent()], deep: false)      // 같은 폴더만 (하위 폴더는 훑지 않음)
            items = all.contains { $0.url.standardizedFileURL == file } ? all : scan([file])
            opened = items.first { $0.url.standardizedFileURL == file }
        } else {
            items = scan(urls); opened = nil
        }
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
        let i = selected.flatMap { s in items.firstIndex { $0.url == s } } ?? -1
        let step = key == 123 ? -1 : key == 124 ? 1 : key == 126 ? -cols : cols
        let n = i < 0 ? 0 : min(max(i + step, 0), items.count - 1)
        selected = items[n].url
    }

    func openURI() {
        let input = uri
        Task {
            do { let u = try await URIResolver.resolve(input); remember([u]); items = scan([u]); opened = nil; picked = false }
            catch { self.error = error.localizedDescription }
        }
    }

    func open() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = true; p.allowsMultipleSelection = true
        if p.runModal() == .OK {
            remember(p.urls); items = scan(p.urls); opened = nil
            picked = !p.urls.contains { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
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
    @State private var over = false
    @State private var zoom = ZoomState()      // 영상 확대 (창이 화면 크기에 닿은 뒤)
    @State private var probe = HoverProbe.Box()
    @State private var cycle = PinchCycle()
    @State private var rotation = 0     // 시계 방향 90° 단위 (0...3), 보기 전용 — 파일은 바꾸지 않는다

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
                VideoDetail(url: item.url, rotation: rotation, fill: fill, zoom: $zoom, over: over,
                            onConverted: { onNav(MediaItem(url: $0, isVideo: true)) }).id(item.url)
            } else { ImageDetail(url: item.url, rotation: rotation, fill: fill, zoom: $zoom).id(item.url) }
        }
        .overlay(alignment: .top) {      // 그리드와 같은 요소·크기: 좌상단 형식·코덱, 우상단 해상도·비트레이트
            if item.isVideo, let badge {
                HStack { BadgeChip(text: badge.type); Spacer(); BadgeChip(text: badge.spec) }
                    .padding(8).padding(.top, underTrafficLights ? 22 : 0).allowsHitTesting(false)
            }
        }
        .background(HoverProbe(box: probe))
        .onHover { over = $0 }
        .task(id: item.url) { badge = nil; if item.isVideo { badge = await MediaInfo.badge(for: item.url) } }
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

struct PlayerLayer: NSViewRepresentable {
    let player: AVPlayer
    let fill: Bool
    /// 마우스 이벤트를 가져가지 않는다 (확대 중 끌어서 이동·탭 등은 SwiftUI 가 받는다)
    final class PassThrough: AVPlayerView { override func hitTest(_ point: NSPoint) -> NSView? { nil } }
    func makeNSView(context: Context) -> AVPlayerView {
        let v = PassThrough(); v.player = player; v.controlsStyle = .none; return v
    }
    func updateNSView(_ v: AVPlayerView, context: Context) { v.videoGravity = fill ? .resizeAspectFill : .resizeAspect }
}

/// op 가 sec 초 안에 끝나면 그 결과, 아니면 nil (op 는 뒤에서 계속 돈다 — 취소를 따르지 않는 API 대비)
private final class Once: @unchecked Sendable {
    private let lock = NSLock(); private var done = false
    func first() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
}
func withTimeout<T: Sendable>(_ sec: Double, _ op: @escaping @Sendable () async -> T) async -> T? {
    let once = Once()
    return await withCheckedContinuation { (c: CheckedContinuation<T?, Never>) in
        Task.detached { let v = await op(); if once.first() { c.resume(returning: v) } }
        Task.detached { try? await Task.sleep(nanoseconds: UInt64(sec * 1e9)); if once.first() { c.resume(returning: nil) } }
    }
}

@MainActor final class VideoModel: ObservableObject {
    let url: URL
    let asset: AVURLAsset
    let player: AVPlayer
    let output: AVPlayerItemVideoOutput
    let display = FrameDisplay()
    let clock = PlaybackClock()
    private var timeObserver: Any?
    private var gestureObserver: NSObjectProtocol?
    private var resumeAfterDrag = false
    private var gestureResume = false
    private var gestureTimer: Timer?
    static let gestureQuiet = 0.25          // 마지막 입력 후 이 시간 동안 입력이 없으면 제스처가 끝난 것으로 본다 (관성 스크롤 포함)

    /// 스와이프·핀치 같은 제스처 입력: 재생 중이었으면 멈추고, 입력이 잠시(디바운스) 끊기면 다시 재생한다.
    func gestureActivity() {
        autoplay = false
        if gestureTimer == nil { gestureResume = isPlaying }       // 제스처 시작 시점의 재생 여부
        if isPlaying { pausePlayback(); stopPlayTimer() }
        armGestureTimer()
    }
    /// 입력이 잠시 끊기면 제스처가 끝난 것으로 본다. 단, 손가락이 패드에 닿아 있거나 관성 스크롤 중이면 (움직이지 않아도) 계속 기다린다.
    private func armGestureTimer() {
        gestureTimer?.invalidate()
        gestureTimer = Timer.scheduledTimer(withTimeInterval: Self.gestureQuiet, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if TrackpadContact.holding, !self.closed { self.armGestureTimer(); return }
                self.gestureTimer = nil
                self.endSwipeStrip()
                self.clock.scrubbing = false; self.clock.scrubFactor = 1; self.clock.scrubFloor = 1
                if self.gestureResume, !self.closed, !self.isPlaying { self.gestureResume = false; self.toggle() }
                self.gestureResume = false
            }
        }
    }
    @Published var keyframes: [CMTime] = []
    @Published var current = -1
    @Published var shown = -1          // 필름스트립 강조/스크롤 대상 (현재 시각 이하의 가장 가까운 키프레임)
    @Published var loading = true
    @Published var scanning = false    // 키프레임 색인을 뒤에서 모으는 중 (재생은 막지 않는다)
    private var scanTask: Task<Void, Never>?
    @Published var problem: String?
    @Published var aspect: CGFloat = 16.0 / 9.0
    @Published var converting = false
    @Published var slowOpen = false      // macOS 가 여는 데 너무 오래 걸려 FFmpeg 로 표시 중 (코덱은 문제없음)
    @Published var undecodable = false   // 이 Mac 이 디코딩하지 못하는 코덱 → 프록시 필요
    @Published var convertError: String?
    /// 볼륨 0…1 과 음소거 (영상마다가 아니라 앱 전체에서 기억한다)
    @Published var volume = UserDefaults.standard.object(forKey: "play.volume") as? Float ?? 1 {
        didSet { UserDefaults.standard.set(volume, forKey: "play.volume"); applyVolume() }
    }
    @Published var muted = UserDefaults.standard.bool(forKey: "play.muted") {
        didSet { UserDefaults.standard.set(muted, forKey: "play.muted"); applyVolume() }
    }
    private func applyVolume() {
        player.volume = volume; player.isMuted = muted
        audio?.setVolume(volume, muted: muted)
    }
    @Published var loop = UserDefaults.standard.object(forKey: "play.loop") as? Bool ?? true      // 반복 재생 (끝에 닿으면 처음부터)
    @Published var ownMode = false     // true: 직접 그린 프레임 표시, false: AVPlayerView (재생 중)
    @Published var activity = 0        // 탐색 조작 횟수 — 키프레임 줄을 잠깐 띄운다
    @Published var natural = CGSize(width: 16, height: 9)
    @Published var xf = CGAffineTransform.identity

    private var scrubTime = 0.0
    private var lastScrub = Date.distantPast
    private var scrubSpeed = 0.0            // 최근 스와이프 속도 (pt/초, 평활)
    private var lastScrubEvent = 0.0
    private var duration = 0.0
    private var frameDur = 1.0 / 30
    var debugFrameDur: Double { frameDur }       // 시험용
    private var origin = 0.0
    private var tick: Int32 = 600
    private var lastFrame = -1
    private var seeking = false
    private var pending: CMTime?
    private(set) var displayedIdx = -1      // 지금 직접 그리고 있는 프레임
    private var wanted = -1            // 가장 최근에 요청한 프레임
    private var dir = 0                // 최근 스와이프/이동 방향
    private var soft: SoftFrameSource?        // AVFoundation 이 못 여는 영상용 ffmpeg 소프트웨어 디코더
    private var playTimer: Timer?
    private var endObserver: NSObjectProtocol?
    private var foreign = false            // AVFoundation 이 컨테이너를 못 여는 파일 (webm/mkv…)
    private var audio: FFAudioPlayer?      // 소프트 경로의 소리·시계 (AVFoundation 경로는 player)
    private var isPlaying: Bool { soft != nil ? audio?.isPlaying == true : player.timeControlStatus != .paused }
    private var autoplay = UserDefaults.standard.object(forKey: "play.autoplay") as? Bool ?? true      // 열면 자동 재생 — 사용자가 먼저 조작하면 취소
    private var closed = false

    /// 준비가 되면 재생 시작. ffmpeg 경로는 앞부분(약 1초)이 디코딩될 때까지 기다린다.
    private func autoPlay() async {
        if let soft {
            let ahead = min(Int(1 / soft.frameDur), soft.frameCount - 1)
            for _ in 0..<300 where autoplay && !closed {          // 최대 30초
                if soft.frame(ahead) != nil { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        guard autoplay, !closed, !isPlaying else { return }
        autoplay = false
        toggle()
    }

    /// 화면을 떠날 때: 대기 중인 자동 재생을 취소하고 소리를 멈춘다.
    func close() { closed = true; stillTimer?.invalidate(); scanTask?.cancel(); soft?.stopIndexing(); gestureTimer?.invalidate(); gestureTimer = nil; gestureResume = false; pausePlayback(); stopPlayTimer() }
    private func pausePlayback() { player.pause(); audio?.pause(); clock.playing = false }
    private var poller: Timer?
    private var pollDeadline = Date.distantPast

    private let t0 = Date()
    func trace(_ m: String) { if ProcessInfo.processInfo.environment["HIW_TRACE"] != nil { FileHandle.standardError.write(String(format: "TRACE %.3f %@\n", Date().timeIntervalSince(t0), m).data(using: .utf8)!) } }
    init(url: URL) {
        self.url = url
        asset = AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        output = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        item.add(output)
        player = AVPlayer(playerItem: item)
        observeEnd(item)
        TrackpadContact.install()
        player.volume = volume; player.isMuted = muted
        gestureObserver = NotificationCenter.default.addObserver(forName: .hiwGesture, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.gestureActivity() }
        }
        // AVFoundation 재생 중의 위치 갱신 (소프트 경로는 playTick 에서)
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 20), queue: .main) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self, self.soft == nil else { return }
                self.clock.playing = self.player.timeControlStatus != .paused
                if self.clock.playing, !self.ownMode { self.updateShown(seconds: t.seconds) }
            }
        }
        Task {
            var useSoft = false
            var skipped = false          // 인덱스가 없어 분석을 건너뜀
            // AVFoundation 은 조각난 mp4 를 열 때 조각 색인을 끝까지 훑는다 (네트워크 저장소에서는 수십 초~수 분).
            // 1.5초 안에 못 열면 기다리지 않고 FFmpeg 경로로 (FFmpeg 도 느리면 색인 없이 빠르게 연다).
            let asset = self.asset
            let tracks = await withTimeout(SoftFrameSource.quickOpen) { try? await asset.loadTracks(withMediaType: .video) }
            trace("tracks \(tracks == nil ? "timeout" : "ok")")
            if tracks == nil {
                asset.cancelLoading(); player.replaceCurrentItem(with: nil)
                useSoft = true; slowOpen = true
                SlowOpen.warm(url) {}      // FFmpeg 도 일반으로 열면 느릴 것 → 곧바로 색인 없이 연다
            } else if let tr = tracks??.first {
                if let size = try? await tr.load(.naturalSize), let t = try? await tr.load(.preferredTransform) {
                    natural = size; xf = t
                    let d = size.applying(t)
                    if abs(d.height) > 0 { aspect = max(0.3, min(abs(d.width / d.height), 4)) }
                }
                if let fd = try? await tr.load(.minFrameDuration), fd.isNumeric, fd.seconds > 0 { frameDur = fd.seconds }
                else if let r = try? await tr.load(.nominalFrameRate), r > 0 { frameDur = Double(1 / r) }
                if let ts = try? await tr.load(.naturalTimeScale), ts > 0 { tick = ts }
                if let dec = try? await tr.load(.isDecodable), dec == false {
                    var codec = "알 수 없는"
                    if let fd = (try? await tr.load(.formatDescriptions))?.first {
                        let c = CMFormatDescriptionGetMediaSubType(fd)
                        codec = String(bytes: [UInt8((c >> 24) & 255), UInt8((c >> 16) & 255), UInt8((c >> 8) & 255), UInt8(c & 255)], encoding: .ascii) ?? codec
                    }
                    undecodable = true; useSoft = true
                    problem = "이 Mac 은 이 영상의 코덱(\(codec))을 디코딩하지 못해 재생·프레임 표시가 불가능합니다"
                }
            } else {
                // AVFoundation 이 컨테이너 자체를 못 연다 (webm, mkv 등) → 전부 ffmpeg 로
                useSoft = true; foreign = true; undecodable = true
            }
            if !slowOpen, let d = try? await asset.load(.duration).seconds, d.isFinite { duration = d }
            clock.duration = duration
            if useSoft {
                // AVFoundation 으론 불가 → ffmpeg 소프트웨어 디코딩 (소리·시계는 AVPlayer 가 담당)
                // 소리는 영상과 동시에, 메인 스레드 밖에서 연다 (느린 저장소에서는 몇 초 걸린다)
                let url = self.url
                let audioOpen = Task.detached { FFAudioPlayer(url: url) }
                do {
                    let sfs = try await SoftFrameSource.make(url: url)
                    frameDur = sfs.frameDur
                    natural = CGSize(width: sfs.outW, height: sfs.outH); xf = .identity
                    aspect = max(0.3, min(CGFloat(sfs.outW) / CGFloat(sfs.outH), 4))
                    sfs.onFrames = { [weak self] in DispatchQueue.main.async { self?.softTick() } }
                    // 나머지 색인은 뒤에서: 늘어날 때마다 키프레임 줄·탐색 바 길이를 갱신
                    sfs.onIndex = { [weak self] in DispatchQueue.main.async { self?.softIndexed() } }
                    soft = sfs
                    softIndexed()
                    loading = false
                    problem = slowOpen ? "macOS 가 이 파일을 여는 데 오래 걸려 FFmpeg 로 표시합니다 (색인을 읽는 동안에는 먼 구간 탐색이 느릴 수 있음, 열화 없이 변환하면 빨라짐)"
                            : foreign ? "이 형식은 macOS 가 열지 못해 FFmpeg 로 표시합니다 (최대 1600폭, 처음 지나가는 구간은 느릴 수 있음)"
                                      : "이 Mac 은 이 코덱을 디코딩하지 못해 FFmpeg 소프트웨어 디코딩으로 표시합니다 (최대 1600폭, 처음 지나가는 구간은 느릴 수 있음)"
                    present(0, dir: 0)
                    audio = await audioOpen.value; applyVolume(); trace("audio ready")      // 소리와 재생 시계
                    await autoPlay()
                    return
                } catch {
                    skipped = error is FFSkip
                    problem = error is FFSkip ? "파일을 여는 데 너무 오래 걸려 건너뛰었습니다"
                                              : "소프트웨어 디코딩도 실패했습니다: \(error.localizedDescription)"
                }
            }
            loading = false
            if skipped || undecodable || slowOpen { return }
            // 재생은 AVPlayer 가 하므로 키프레임을 기다리지 않는다. 색인은 뒤에서 모으며 조금씩 반영.
            scanning = true
            scanTask = Task { [weak self, asset] in
                let r = try? await Keyframes.times(of: asset) { times in
                    await MainActor.run { self?.setKeyframes(times) }
                }
                guard let self, !Task.isCancelled else { return }
                self.scanning = false
                if let r { self.setKeyframes(r.times) }
                if r == nil { if self.keyframes.isEmpty { self.problem = "키프레임을 읽지 못했습니다 (재생은 가능)" } }
                else if self.keyframes.isEmpty { self.problem = "키프레임을 찾지 못했습니다" }
                else if r!.invalid > 0 { self.problem = "타임스탬프가 깨진 키프레임 \(r!.invalid)개 제외됨" }
            }
            await autoPlay()
        }
    }

    private func setKeyframes(_ times: [CMTime]) {
        guard times.count >= keyframes.count, !closed else { return }
        if keyframes.isEmpty { origin = (times.first?.seconds ?? 0).truncatingRemainder(dividingBy: frameDur) }
        keyframes = times; trace("kf avf \(times.count)")
        if clock.playing, !ownMode { updateShown(seconds: player.currentTime().seconds) }
    }

    /// 소프트 경로의 색인이 늘어남: 키프레임·길이 갱신
    private func softIndexed() {
        guard let soft, !closed else { return }
        let kf = soft.keyframes
        if kf.count != keyframes.count { keyframes = kf.map { CMTime(seconds: $0, preferredTimescale: 90000) } }
        duration = soft.duration; clock.duration = soft.duration
        scanning = !soft.indexed; trace("kf soft \(keyframes.count) dur=\(Int(duration)) indexed=\(soft.indexed)")
    }

    private func observeEnd(_ item: AVPlayerItem) {
        if let o = endObserver { NotificationCenter.default.removeObserver(o) }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.didPlayToEnd() }
        }
    }

    deinit {
        if let o = endObserver { NotificationCenter.default.removeObserver(o) }
        if let t = timeObserver { player.removeTimeObserver(t) }
        if let g = gestureObserver { NotificationCenter.default.removeObserver(g) }
    }

    /// 재생이 끝에 닿았을 때: 반복이 켜져 있으면 처음부터 다시 재생, 아니면 끝에서 정지.
    private func didPlayToEnd() {
        guard loop else { stopPlayTimer(); return }
        player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.loop else { return }
                self.player.play()
            }
        }
    }

    // MARK: 프레임 격자
    private func idx(at t: Double) -> Int {
        if let soft { return max(soft.index(at: t), 0) }
        return Int(floor((t - origin) / frameDur + 1e-6))
    }
    private func midTime(_ i: Int) -> CMTime {
        let mid = origin + (Double(i) + 0.5) * frameDur       // CMTime(seconds:) 는 내림 → 프레임 중앙을 정확한 틱으로
        return CMTime(value: Int64((mid * Double(tick)).rounded()), timescale: tick)
    }
    private var maxIdx: Int {
        if let soft { return max(0, soft.frameCount - 1) }
        return maxIdxGrid
    }
    private var maxIdxGrid: Int { max(0, Int(((duration - origin) / frameDur + 1e-6).rounded(.down)) - 1) }
    /// 지금 보이는(또는 가장 최근에 요청한) 시각
    private func currentSeconds() -> Double {
        if let soft, ownMode, wanted >= 0 { return soft.time(of: wanted) }
        if ownMode, wanted >= 0 { return origin + (Double(wanted) + 0.5) * frameDur }
        return player.currentTime().seconds
    }

    // MARK: 표시: 요청 → 시크 → 출력 폴링 → 방향 필터 → 직접 그리기
    private func present(_ i0: Int, dir d: Int) {
        let i = min(max(i0, 0), maxIdx)
        pausePlayback()
        wanted = i; dir = d
        if let soft {                    // 소프트 경로: 조작 중에는 재생(소리)을 멈추고 캐시된 프레임만 그린다
            stopPlayTimer()
            soft.request(i, dir: d)
            softTick()
            return
        }
        pending = midTime(i)
        if !seeking { drain() }
        pollDeadline = Date().addingTimeInterval(1.5)
        if poller == nil {
            poller = Timer.scheduledTimer(withTimeInterval: 1.0 / 120, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.poll() }
            }
        }
    }

    private func poll() {
        var disp = CMTime.zero
        if let pb = output.copyPixelBuffer(forItemTime: player.currentTime(), itemTimeForDisplay: &disp), disp.isNumeric {
            let i = idx(at: disp.seconds)
            // 방향을 고려해 '지나온 프레임으로의 역행'이나 목표 너머의 프레임은 그리지 않고 이전 프레임을 유지한다.
            let ok: Bool
            if displayedIdx < 0 || dir == 0 { ok = (i == wanted) }
            else if dir > 0 { ok = i >= displayedIdx && i <= wanted }
            else { ok = i <= displayedIdx && i >= wanted }
            if ok {
                display.show(pb)
                displayedIdx = i
                ownMode = true
                updateShown(seconds: disp.seconds)
            }
        }
        if Date() > pollDeadline || (displayedIdx == wanted && !seeking) { poller?.invalidate(); poller = nil }
    }

    private func updateShown(seconds t: Double) {
        if t.isFinite, t != clock.position { clock.position = max(t, 0) }
        var lo = 0, hi = keyframes.count
        while lo < hi { let m = (lo + hi) / 2; if keyframes[m].seconds <= t + 0.001 { lo = m + 1 } else { hi = m } }
        if lo - 1 >= 0, lo - 1 != shown { shown = lo - 1 }
    }

    /// 시크는 한 번에 하나만. 진행 중에 들어온 목표는 마지막 것만 남겨 이어서 수행.
    private func drain() {
        guard let t = pending else { seeking = false; return }
        pending = nil; seeking = true
        player.seek(to: t, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in self?.drain() }
        }
    }

    // MARK: 입력
    func seek(toKeyframe i: Int) {
        guard keyframes.indices.contains(i) else { return }
        autoplay = false
        activity += 1
        current = i; shown = i; lastFrame = -1
        if let soft { present(soft.frameIndex(round: keyframes[i].seconds), dir: 0); return }
        present(Int(((keyframes[i].seconds - origin) / frameDur).rounded()), dir: 0)
    }
    /// 현재 키프레임 인덱스: 기억한 값 우선, 없으면(프레임 스텝/스크럽 후) 시각으로 ≤ 1ms 허용해 계산.
    private func currentIndex() -> Int {
        if current >= 0 { return current }
        let now = currentSeconds() + 0.001
        var lo = 0, hi = keyframes.count
        while lo < hi { let m = (lo + hi) / 2; if keyframes[m].seconds <= now { lo = m + 1 } else { hi = m } }
        return lo - 1   // -1 이면 첫 키프레임 이전
    }
    func jump(_ d: Int) {
        guard !keyframes.isEmpty else { return }
        let i = currentIndex()
        var target = i + d
        if current < 0, d < 0, i >= 0 { target = i }   // 키프레임 사이에 있을 때 '이전' = 바로 앞 키프레임
        seek(toKeyframe: min(max(target, 0), keyframes.count - 1))
    }
    func step(_ n: Int) {
        autoplay = false
        activity += 1
        let base = ownMode && wanted >= 0 ? wanted : idx(at: player.currentTime().seconds)
        current = -1; lastFrame = -1
        present(base + n, dir: n > 0 ? 1 : -1)
    }
    // MARK: 소프트웨어 디코딩 경로
    /// 정지/스크럽 중: 요청한 프레임이 캐시에 있으면 그린다. 없으면 이전 프레임 유지(디코딩이 끝나면 다시 호출됨).
    private func softTick() {
        guard let soft, wanted >= 0, !isPlaying, wanted != displayedIdx else { return }
        if let pb = soft.frame(wanted) {
            display.show(pb)
            displayedIdx = wanted; ownMode = true
            updateShown(seconds: soft.time(of: wanted))
        } else if dir != 0, soft.cpuDecoding {
            // CPU 디코딩, 목표 프레임은 아직 디코딩 중. 후보: 지금 프레임과 목표 프레임 사이의 디코딩된 프레임, 디코딩된 프레임 중 목표 프레임의
            // 가장 가까운 이전 프레임, 목표 프레임 구간의 키프레임(디코딩돼 있을 때). 그중 목표 프레임에 가장 가까운 것.
            // 원칙: 스와이프 방향 쪽이고 목표 프레임을 넘지 않는다 — 디코딩은 키프레임부터 정방향이라, 넘어선 프레임을 띄우면 목표까지 손가락과
            // 반대로 되돌아오는 게 보인다 (역방향 스와이프에서 키프레임·이전 프레임이 그렇다).
            // 보완: 넘어서는 거리가 이번 입력 한 번에 움직인 프레임 수 이하면 허용 (빠른 스와이프에선 그 움직임에 묻힌다; 느려지면 자연히 꺼진다).
            var cands: [(Int, CVPixelBuffer)] = []
            if displayedIdx >= 0, let c = soft.decoded(after: displayedIdx, toward: wanted) { cands.append(c) }
            if let c = soft.decoded(atOrBefore: wanted) { cands.append(c) }
            if let k = placeholderKey, let pb = soft.frame(k) { cands.append((k, pb)) }
            let span = Int(lastSpan.rounded(.down))
            if let (j, pb) = cands.filter({ c in
                    let j = c.0
                    guard j != displayedIdx else { return false }
                    if displayedIdx >= 0, dir > 0 ? j < displayedIdx : j > displayedIdx { return false }      // 반대 방향
                    let overshoot = dir > 0 ? j - wanted : wanted - j                                        // 목표를 넘어선 거리
                    return overshoot <= 0 || overshoot <= span
                })
                .min(by: { abs(wanted - $0.0) < abs(wanted - $1.0) }) {
                display.show(pb)
                displayedIdx = j; ownMode = true
                updateShown(seconds: soft.time(of: j))
            }
        } else if dir != 0, let (j, pb) = soft.nearest(atOrBefore: wanted), j != displayedIdx,
                  abs(wanted - j) <= 3, dir > 0 ? j > displayedIdx : j < displayedIdx {
            // 하드웨어 디코딩: 목표 프레임이 아직 디코딩 중이면 바로 근처(3프레임 이내)만 대신 보여 준다 (이전 동작 그대로)
            display.show(pb)
            displayedIdx = j; ownMode = true
            updateShown(seconds: soft.time(of: j))
        }
    }
    private func startPlayTimer() {
        guard playTimer == nil else { return }
        playTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 120, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.playTick() }
        }
    }
    private func stopPlayTimer() { playTimer?.invalidate(); playTimer = nil }
    /// 재생 중: AVPlayer(오디오) 시계에 맞는 프레임을 그린다. 디코딩이 늦으면 이전 프레임 유지.
    private func playTick() {
        guard let soft, let audio else { return }
        if !audio.isPlaying { stopPlayTimer(); return }
        let t = audio.time
        if t >= soft.duration, soft.indexed {      // 끝: 반복이면 처음부터 (색인 중에는 길이가 아직 늘어나는 중)
            if loop { audio.play(from: soft.time(of: 0)); displayedIdx = -1 } else { audio.pause(); stopPlayTimer(); clock.playing = false }
            return
        }
        let i = min(max(idx(at: t), 0), maxIdx)
        wanted = i
        soft.request(i, dir: 1)
        if i != displayedIdx, let pb = soft.frame(i) {
            display.show(pb); displayedIdx = i; ownMode = true
            updateShown(seconds: soft.time(of: i))
        }
    }
    func thumb(at t: CMTime) async -> NSImage? {
        if let soft { return await soft.thumbnail(at: t.seconds) }
        return await Keyframes.thumb(url: url, asset: asset, at: t)
    }

    func toggle() {
        autoplay = false
        if let soft, let audio {
            if !audio.isPlaying {
                // 소리는 조작하지 않는 이 시점에만: 보이는 프레임 위치부터 재생 (끝이면 처음부터)
                let i = wanted >= soft.frameCount - 1 ? 0 : max(wanted, 0)
                current = -1
                audio.play(from: soft.time(of: i))
                startPlayTimer()
                clock.playing = true; trace("play soft frames=\(soft.frameCount)")
            } else {
                let t = audio.time
                audio.pause(); stopPlayTimer(); clock.playing = false
                present(idx(at: t), dir: 0)
            }
            return
        }
        if player.timeControlStatus == .paused {
            poller?.invalidate(); poller = nil     // 남은 탐색 폴링이 재생 화면을 덮지 않게
            ownMode = false            // 재생 중에는 AVPlayerView
            player.play(); clock.playing = true; trace("play avf")
        } else {
            player.pause(); clock.playing = false
            displayedIdx = -1
            present(idx(at: player.currentTime().seconds), dir: 0)
        }
    }

    // MARK: 탐색 바
    func keyframeIndex(atOrBefore t: Double) -> Int {
        var lo = 0, hi = keyframes.count
        while lo < hi { let m = (lo + hi) / 2; if keyframes[m].seconds <= t + 0.001 { lo = m + 1 } else { hi = m } }
        return lo - 1
    }
    /// 클릭(첫 호출) 또는 끌기로 t 초 위치를 보여 준다. 끌기 시작 전에 재생 중이었으면 놓을 때 이어서 재생.
    func drag(to t: Double, first: Bool) {
        if first { resumeAfterDrag = isPlaying; lastFrame = -1 }
        autoplay = false
        activity += 1
        pausePlayback(); stopPlayTimer()
        current = -1
        let i = min(max(idx(at: min(t, max(duration - 0.001, 0))), 0), maxIdx)
        clock.position = t
        if i == lastFrame { return }
        let d = first || lastFrame < 0 ? 0 : (i > lastFrame ? 1 : -1)
        lastFrame = i
        present(i, dir: d)
    }
    func endDrag() {
        activity += 1
        lastFrame = -1
        if resumeAfterDrag { resumeAfterDrag = false; toggle() }
    }

    /// 스와이프 스크럽(QuickTime 규약): 손가락을 오른쪽으로 밀면 앞으로, 왼쪽이면 뒤로. Shift = 1/6 속도.
    func scrub(dx: CGFloat, shift: Bool, time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        gestureActivity()
        if !swipeStrip { swipeStrip = true; swipeStripFaded = false }      // 스와이프 시작: 가운데 키프레임 줄 (아래쪽 판은 띄우지 않는다)
        pausePlayback()
        if Date().timeIntervalSince(lastScrub) > 0.4 { scrubTime = currentSeconds(); scrubSpeed = 0; lastScrubEvent = 0 }
        lastScrub = Date()
        // 입력 속도(pt/초): 이벤트 시각 간격으로 구하고 지수 평활. 느리게 움직일수록 이득을 낮춘다 (정밀 탐색).
        let dt = lastScrubEvent > 0 ? min(max(time - lastScrubEvent, 1.0 / 240), 0.1) : 1.0 / 60
        lastScrubEvent = time
        let inst = Double(abs(dx)) / dt
        scrubSpeed = scrubSpeed == 0 ? inst : scrubSpeed * 0.6 + inst * 0.4
        let floor = ScrubSettings.slowFactor(frameDur: frameDur)             // 이 영상에서 가장 느린 배율 (1pt = 1프레임)
        let factor = ScrubSettings.gain(speed: scrubSpeed, floor: floor) / (shift ? ScrubSettings.shiftDivisor : 1)
        clock.scrubbing = true; clock.scrubFactor = factor; clock.scrubFloor = floor            // 탐색 바 손잡이 크기로 강도를 보여 준다
        let step = Double(dx) * ScrubSettings.secondsPerPoint * factor
        updateBulletTime(step: step, dt: dt, shift: shift, now: time)
        scrubTime += step
        scrubTime = min(max(scrubTime, 0), max(duration - 0.001, 0))
        current = -1
        let i = idx(at: scrubTime)
        // 빠른 탐색(bullet time 아님, FFmpeg CPU 디코딩): 목표 프레임은 그대로 두고, 디코딩이 끝날 때까지 목표 프레임의 바로 이전 키프레임
        // (목표가 속한 구간의 시작 — 디코딩이 가장 먼저 내놓는 프레임)을 띄워 둔다. 목표가 바뀌면 이전 디코딩은 취소되고 새 목표의 키프레임으로 간다.
        placeholderKey = nil
        if let soft, !bulletTime { placeholderKey = soft.keyframeIndex(atOrBefore: i) }
        lastSpan = abs(step) / max(frameDur, 1e-6)      // 쓰는 곳(softTick)이 CPU 디코딩일 때만
        if i == lastFrame { return }
        lastFrame = i
        swipeFrameChanged()
        present(i, dir: dx > 0 ? 1 : (dx < 0 ? -1 : dir))
    }

    /// 목표 프레임 디코딩을 기다리는 동안 띄워 둘 키프레임 (CPU 디코딩 빠른 탐색에서만)
    private var placeholderKey: Int?
    /// 이번 입력 한 번에 움직인 프레임 수 (대기 표시가 목표 프레임을 넘어서도 되는 거리)
    private var lastSpan = 0.0
    // MARK: 스와이프 중 가운데 키프레임 줄
    // 프레임이 계속 바뀌는 상태가 디바운스(gestureQuiet)보다 길어지면 그 시간에 걸쳐 흐려지고 (완전히 사라지지는 않음),
    // 손가락은 그대로인데 프레임 변화가 디바운스만큼 멈추면 같은 시간에 걸쳐 다시 보인다. 제스처가 끝나면 사라진다.
    @Published var swipeStrip = false
    @Published var swipeStripFaded = false
    // MARK: bullet time — 손가락을 댄 채 실제 재생(1×)보다 느리게 탐색하는 상태. 탐색 바 손잡이가 커지고 가운데 키프레임 줄은 숨는다.
    // 들어감: 손가락이 닿은 상태에서 탐색 속도 < bulletEnter 가 디바운스(gestureQuiet) 동안 유지 (Shift 정밀 탐색은 바로)
    // 나옴: 탐색 속도 > bulletExit (히스테리시스: 기준 근처에서 깜빡이지 않게), 또는 손을 뗌 (관성 구간은 bullet time 이 아니다)
    // 기준은 영상마다 그 영상의 스와이프 곡선에서 구한다 (곡선의 하한이 프레임레이트로 정해지므로 고정 배속은 영상마다 의미가 달라진다):
    // 이득이 가능한 범위의 하위 bulletEnterFraction(25%)이 되는 손가락 속도에서의 탐색 속도로 들어가고, 하위 35% 에서 나온다.
    // 설정 키: scrub.bulletEnterFraction / scrub.bulletExitFraction
    static var bulletEnterFraction: Double { let v = UserDefaults.standard.double(forKey: "scrub.bulletEnterFraction"); return v > 0 ? v : 0.25 }
    static var bulletExitFraction: Double { let v = UserDefaults.standard.double(forKey: "scrub.bulletExitFraction"); return v > 0 ? v : 0.35 }
    /// 곡선 위치 q(0 = 가장 느림 … 1 = 기준 이득)에 해당하는 탐색 속도 (영상 초 / 실제 초)
    private func bulletRate(_ q: Double) -> Double {
        let floor = ScrubSettings.slowFactor(frameDur: frameDur)
        // 이득 = floor + (1 − floor)·(1 − e^−(v/v0)^p) → (1 − e^−x) = q 인 손가락 속도 v
        let v = ScrubSettings.curveSpeed * pow(-log(1 - min(max(q, 0.001), 0.999)), 1 / ScrubSettings.curveExponent)
        return v * ScrubSettings.secondsPerPoint * (floor + (1 - floor) * q)
    }
    var bulletEnter: Double { bulletRate(Self.bulletEnterFraction) }
    var bulletExit: Double { bulletRate(Self.bulletExitFraction) }
    @Published var bulletTime = false
    private var mediaRate = 0.0              // 탐색 속도: 영상 초 / 실제 초 (평활)
    private var belowSince: Double?
    private func updateBulletTime(step: Double, dt: Double, shift: Bool, now: Double) {
        let inst = abs(step) / dt
        mediaRate = mediaRate == 0 ? inst : mediaRate * 0.6 + inst * 0.4
        var on = bulletTime
        if !TrackpadContact.fingersDown { on = false; belowSince = nil }
        else if shift { on = true }
        else if on { if mediaRate > bulletExit { on = false; belowSince = nil } }
        else if mediaRate < bulletEnter {
            if belowSince == nil { belowSince = now }
            if now - belowSince! >= Self.gestureQuiet { on = true }
        } else { belowSince = nil }
        if on != bulletTime { withAnimation(PlaybackClock.knobAnimation) { bulletTime = on; clock.bulletTime = on } }
    }
    private var changeRunStart: Double?
    private var stillTimer: Timer?
    private func swipeFrameChanged() {
        let now = ProcessInfo.processInfo.systemUptime
        if changeRunStart == nil { changeRunStart = now }
        if !swipeStripFaded, now - changeRunStart! >= Self.gestureQuiet {
            withAnimation(.linear(duration: Self.gestureQuiet)) { swipeStripFaded = true }
        }
        stillTimer?.invalidate()
        stillTimer = Timer.scheduledTimer(withTimeInterval: Self.gestureQuiet, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.changeRunStart = nil
                if self.swipeStripFaded { withAnimation(.linear(duration: Self.gestureQuiet)) { self.swipeStripFaded = false } }
            }
        }
    }
    private func endSwipeStrip() {
        stillTimer?.invalidate(); stillTimer = nil; changeRunStart = nil
        guard swipeStrip else { return }
        withAnimation(.easeOut(duration: Self.gestureQuiet)) { swipeStrip = false }
        swipeStripFaded = false
        bulletTime = false; clock.bulletTime = false; mediaRate = 0; belowSince = nil
    }
}

struct VideoDetail: View {
    @StateObject private var m: VideoModel
    let rotation: Int
    let fill: Bool
    @Binding var zoom: ZoomState
    let over: Bool          // 커서가 영상 영역 위에 있는가
    let onConverted: (URL) -> Void
    @State private var navigating = false       // 방금 탐색함
    @State private var nearBottom = false       // 커서가 아래쪽에 있음
    init(url: URL, rotation: Int, fill: Bool, zoom: Binding<ZoomState>, over: Bool, onConverted: @escaping (URL) -> Void) {
        _m = StateObject(wrappedValue: VideoModel(url: url)); self.rotation = rotation; self.fill = fill; _zoom = zoom; self.over = over
        self.onConverted = onConverted
    }
    /// 아래쪽 판(탐색 바): 마우스가 아래쪽에 있거나, 키로 탐색하거나, 스와이프하는 동안
    private var controls: Bool { navigating || nearBottom || m.swipeStrip }
    private static let sheetHeight: CGFloat = 110

    /// 영상 아래에 뜨는 어두운 판: 안내/변환, 파일 이름, 재생 조작 (키프레임 줄은 스와이프할 때 가운데에)
    private var sheet: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let pr = m.problem {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                    Text(pr).font(.caption2).lineLimit(2)
                    if let e = m.convertError { Text(e).font(.caption2).foregroundStyle(.red).lineLimit(2) }
                    Spacer()
                    if m.converting { ProgressView().controlSize(.small) }
                    Button(m.undecodable ? "프록시 만들기 (손실)" : "열화 없이 변환") {
                        m.converting = true; m.convertError = nil
                        let proxy = m.undecodable
                        Task {
                            do { onConverted(try await (proxy ? Converter.previewProxy(m.url) : Converter.losslessRemux(m.url))) }
                            catch { m.convertError = error.localizedDescription }
                            m.converting = false
                        }
                    }.controlSize(.small).disabled(m.converting)
                }.padding(.horizontal, 8)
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
            .overlay(alignment: .center) {      // 스와이프 중: 가운데 반투명 키프레임 줄
                if m.swipeStrip {
                    CenterKeyframeStrip(m: m).opacity(m.bulletTime ? 0 : m.swipeStripFaded ? CenterKeyframeStrip.fadedOpacity : 1).allowsHitTesting(false).transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.18), value: controls)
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
        .onDisappear { m.close() }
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
        .onScrollX(enabled: over) { dx, shift, t in m.scrub(dx: dx, shift: shift, time: t) }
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


/// 포커스와 무관한 키 입력. handler 가 true 를 돌려주면 이벤트를 소비. 텍스트 입력 중에는 통과.
struct KeyModifier: ViewModifier {
    let handler: (UInt16, NSEvent.ModifierFlags) -> Bool
    @State private var monitor: Any?
    @State private var box = HandlerBox<(UInt16, NSEvent.ModifierFlags) -> Bool>({ _, _ in false })
    func body(content: Content) -> some View {
        box.f = handler
        return content
            .onAppear {
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
                    if NSApp.keyWindow?.firstResponder is NSText { return e }
                    return box.f(e.keyCode, e.modifierFlags) ? nil : e
                }
            }
            .onDisappear { if let m = monitor { NSEvent.removeMonitor(m); monitor = nil } }
    }
}
extension View { func onKey(_ h: @escaping (UInt16, NSEvent.ModifierFlags) -> Bool) -> some View { modifier(KeyModifier(handler: h)) } }



final class HandlerBox<F> { var f: F; init(_ f: F) { self.f = f } }

/// 이미지용: 두 손가락 가로 스와이프(오른쪽 = 다음) → -1(이전)/+1(다음). 손가락(관성 포함)이 움직이는 동안
/// 일정 거리마다 계속 넘기되, 시스템 키 반복 속도보다 빠르지 않게 (스로틀 중에 쌓인 이동량은 버려 몰아서 넘어가지 않게).
struct SwipeModifier: ViewModifier {
    let enabled: Bool
    let handler: (Int) -> Void
    @State private var monitor: Any?
    @State private var box = HandlerBox<(Int) -> Void>({ _ in })
    @State private var on = HandlerBox<Bool>(true)
    func body(content: Content) -> some View {
        box.f = handler; on.f = enabled
        return content
            .onAppear {
                var accum: CGFloat = 0, last = Date.distantPast, lastFire = Date.distantPast
                // 상한은 시스템 키 반복 속도 — 방향키를 누르고 있을 때와 같은 빠르기 (시스템 설정 > 키보드)
                let stepDistance: CGFloat = 30, minInterval = max(NSEvent.keyRepeatInterval, 1.0 / 30)
                monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { e in
                    guard on.f, e.phase != [] || e.momentumPhase != [] else { return e }
                    let now = Date()
                    if e.phase.contains(.began) || e.phase.contains(.mayBegin) || now.timeIntervalSince(last) > 0.4 { accum = 0 }
                    last = now
                    let horizontal = abs(e.scrollingDeltaX) > abs(e.scrollingDeltaY)
                    if horizontal {
                        let d = e.isDirectionInvertedFromDevice ? e.scrollingDeltaX : -e.scrollingDeltaX   // 실제 손가락 이동량
                        if d != 0, accum != 0, (d > 0) != (accum > 0) { accum = 0 }       // 방향이 바뀌면 새로
                        accum += d
                        if abs(accum) >= stepDistance {
                            let dir = accum > 0 ? 1 : -1
                            if now.timeIntervalSince(lastFire) >= minInterval {
                                lastFire = now; accum = 0
                                box.f(dir)                                                   // 영상과 같은 방향: 오른쪽 = 다음
                            } else { accum = CGFloat(dir) * stepDistance }                   // 스로틀 중: 한 장 분량만 남긴다
                        }
                    }
                    return horizontal ? nil : e
                }
            }
            .onDisappear { if let m = monitor { NSEvent.removeMonitor(m); monitor = nil } }
    }
}
extension View { func onSwipe(enabled: Bool = true, _ h: @escaping (Int) -> Void) -> some View { modifier(SwipeModifier(enabled: enabled, handler: h)) } }

/// 영상용: 가로 스크롤을 손가락 이동량(오른쪽 +)과 shift 여부로 전달. 관성 포함. 가로 이벤트는 소비해 필름스트립이 따로 스크롤되지 않게 한다.
struct ScrollModifier: ViewModifier {
    let enabled: Bool
    let handler: (CGFloat, Bool, TimeInterval) -> Void
    @State private var monitor: Any?
    @State private var box = HandlerBox<(CGFloat, Bool, TimeInterval) -> Void>({ _, _, _ in })
    @State private var on = HandlerBox<Bool>(true)
    func body(content: Content) -> some View {
        box.f = handler; on.f = enabled
        return content
            .onAppear {
                monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { e in
                    guard on.f, e.phase != [] || e.momentumPhase != [] else { return e }
                    guard abs(e.scrollingDeltaX) > abs(e.scrollingDeltaY) else { return e }
                    // 실제 손가락 이동량으로 정규화: 자연스러운 스크롤(inverted)이면 부호 그대로, 아니면 반전
                    let finger = e.isDirectionInvertedFromDevice ? e.scrollingDeltaX : -e.scrollingDeltaX
                    MainActor.assumeIsolated { TrackpadContact.observe(e) }
                    box.f(finger, e.modifierFlags.contains(.shift), e.timestamp)
                    return nil
                }
            }
            .onDisappear { if let m = monitor { NSEvent.removeMonitor(m); monitor = nil } }
    }
}
extension View { func onScrollX(enabled: Bool = true, _ h: @escaping (CGFloat, Bool, TimeInterval) -> Void) -> some View { modifier(ScrollModifier(enabled: enabled, handler: h)) } }






extension Notification.Name { static let hiwGesture = Notification.Name("hiw.gesture") }

/// 트랙패드에 손가락이 닿아 있는가 (가만히 있어도), 또는 뗀 뒤 관성 스크롤이 이어지는 중인가.
/// 스크롤 이벤트의 단계(began/mayBegin … ended/cancelled, 관성 단계)로 판단한다. 메인 스레드에서만.
@MainActor enum TrackpadContact {
    private static var touching = false, momentum = false
    private static var lastEvent = 0.0
    private static var monitor: Any?
    /// 끝 이벤트를 놓친 경우(창 밖으로 포커스가 넘어감 등) 대비: 이벤트가 이만큼 없으면 뗀 것으로 본다
    static let staleAfter = 30.0
    /// 손가락이 실제로 패드에 닿아 있는가 (관성 스크롤은 제외)
    static var fingersDown: Bool { holding && touching }
    static var holding: Bool {
        guard touching || momentum else { return false }
        if ProcessInfo.processInfo.systemUptime - lastEvent > staleAfter { touching = false; momentum = false; return false }
        return true
    }
    static func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { e in
            MainActor.assumeIsolated { observe(e) }
            return e
        }
    }
    /// 핀치도 손가락 접촉이다 (핀치를 이어 가는 동안에는 스크롤 이벤트가 오지 않는다)
    static func observeMagnify(_ e: NSEvent) {
        lastEvent = ProcessInfo.processInfo.systemUptime
        if e.phase.contains(.began) || e.phase.contains(.mayBegin) || e.phase.contains(.changed) { touching = true; momentum = false }
        if e.phase.contains(.ended) || e.phase.contains(.cancelled) { touching = false }
    }
    /// 이벤트를 소비하는 다른 모니터(스와이프 탐색)도 부른다 — 모니터 호출 순서와 무관하게 상태를 맞추기 위해
    static func observe(_ e: NSEvent) {
        if e.phase != [] || e.momentumPhase != [] { lastEvent = ProcessInfo.processInfo.systemUptime }
        if e.phase.contains(.began) || e.phase.contains(.mayBegin) { touching = true; momentum = false }
        if e.phase.contains(.ended) || e.phase.contains(.cancelled) { touching = false }
        if e.momentumPhase.contains(.began) || e.momentumPhase.contains(.changed) { momentum = true }
        if e.momentumPhase.contains(.ended) || e.momentumPhase.contains(.cancelled) { momentum = false }
    }
}

/// 스와이프 스크럽 강도. 나중에 설정 화면에서 조절할 값 — 지금은 UserDefaults 키만 읽고 기본값을 쓴다.
/// 기준: QuickTime Player 에서 스와이프 한 번(관성 포함 약 4500pt)이 약 3분(180초)을 움직인다는 관찰에서 0.04 로 잡았다가 0.05 초/pt 로 조정. 영상 길이와 무관.
enum ScrubSettings {
    static let defaultSecondsPerPoint = 0.05
    static let defaultShiftDivisor = 6.0
    /// 스크롤 1pt 당 이동하는 영상 시간(초)
    static var secondsPerPoint: Double { value("scrub.secondsPerPoint", defaultSecondsPerPoint) }
    /// Shift 를 누르면 이 값으로 나눈다 (정밀 탐색)
    static var shiftDivisor: Double { value("scrub.shiftDivisor", defaultShiftDivisor) }
    /// 가장 느린 스와이프의 배율. 프레임레이트에 따라 정해진다: 가장 느린 입력(1pt)이 정확히 한 프레임이 되도록
    /// (pt당 초 = 프레임 간격). 30fps → 약 0.67, 60fps → 약 0.33. 설정에서 이 프레임 수(slowFrames)를 바꿀 수 있다.
    static func slowFactor(frameDur: Double) -> Double {
        min(1, max(frameDur * slowFrames / secondsPerPoint, 0.02))
    }
    /// 가장 느린 입력 1pt 가 움직이는 프레임 수
    static var slowFrames: Double { value("scrub.slowFrames", 1) }
    /// 곡선의 기준 속도(pt/초)와 가파름. 평탄한 구간 없이 속도에 따라 이득이 끊김 없이 올라간다.
    static var curveSpeed: Double { value("scrub.curveSpeed", 500) }
    static var curveExponent: Double { value("scrub.curveExponent", 2) }
    /// 이득 = slow + (1 - slow) · (1 − e^(−(v/v0)^p)). 모든 속도에서 매끄럽고 단조 증가, 느릴수록 slow(영상 프레임레이트에 따른 하한), 빠를수록 1 에 수렴.
    static func gain(speed v: Double, floor slow: Double) -> Double {
        let x = pow(max(v, 0) / curveSpeed, curveExponent)
        return slow + (1 - slow) * (1 - exp(-x))
    }
    private static func value(_ key: String, _ fallback: Double) -> Double {
        let v = UserDefaults.standard.double(forKey: key)
        return v > 0 ? v : fallback
    }
}
