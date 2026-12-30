import SwiftUI
import AppKit

/// 미디어 목록(그리드)이 붙는 곳. 가운데는 플레이어 위에 떠 있는 패널.
enum GridEdge: String, CaseIterable {
    case leading, trailing, top, bottom, center
    var horizontal: Bool { self == .leading || self == .trailing }
    var opposite: GridEdge {
        switch self {
        case .leading: .trailing
        case .trailing: .leading
        case .top: .bottom
        case .bottom: .top
        case .center: .center
        }
    }
}

/// 그리드·플레이어 배치 계산 (뷰를 갈아 끼우지 않고 사각형만 바꾼다 → 영상과 목록 스크롤 위치가 유지되고, 접고 펼치는 것이 사각형 애니메이션이 된다)
struct GridLayout {
    static let minGrid: CGFloat = 172       // 목록 한 칸 + 여백
    static let minPlayer: CGFloat = 240
    static let divider: CGFloat = 6

    let size: CGSize
    let edge: GridEdge
    let extent: CGFloat?         // 가장자리에 붙은 목록의 폭(좌우)·높이(상하). nil: 자동
    let collapsed: Bool
    let panelOffset: CGSize

    /// 좌우 자동: 플레이어가 창 높이의 정사각형 (이전 배치와 같음). 상하 자동: 창 높이의 35%.
    var dockedExtent: CGFloat {
        let total = edge.horizontal ? size.width : size.height
        let auto = edge.horizontal ? size.width - size.height : size.height * 0.35
        let hi = max(Self.minGrid, total - Self.minPlayer - Self.divider)
        return min(max(extent ?? auto, Self.minGrid), hi)
    }
    var docked: Bool { !collapsed && edge != .center }

    var player: CGRect {
        guard docked else { return CGRect(origin: .zero, size: size) }
        let e = dockedExtent + Self.divider
        switch edge {
        case .leading: return CGRect(x: e, y: 0, width: size.width - e, height: size.height)
        case .trailing: return CGRect(x: 0, y: 0, width: size.width - e, height: size.height)
        case .top: return CGRect(x: 0, y: e, width: size.width, height: size.height - e)
        case .bottom: return CGRect(x: 0, y: 0, width: size.width, height: size.height - e)
        case .center: return CGRect(origin: .zero, size: size)
        }
    }

    /// 가운데 패널 크기
    var panelSize: CGSize { CGSize(width: min(size.width * 0.7, 1100), height: min(size.height * 0.7, 800)) }

    var grid: CGRect {
        let ext = dockedExtent
        switch edge {
        case .center:
            let p = panelSize
            let c = CGPoint(x: size.width / 2 + panelOffset.width, y: size.height / 2 + panelOffset.height)
            if collapsed { return CGRect(x: c.x - p.width * 0.03, y: c.y - p.height * 0.03, width: p.width * 0.06, height: p.height * 0.06) }
            return CGRect(x: c.x - p.width / 2, y: c.y - p.height / 2, width: p.width, height: p.height)
        case .leading: return CGRect(x: 0, y: 0, width: collapsed ? 0 : ext, height: size.height)
        case .trailing: return CGRect(x: size.width - (collapsed ? 0 : ext), y: 0, width: collapsed ? 0 : ext, height: size.height)
        case .top: return CGRect(x: 0, y: 0, width: size.width, height: collapsed ? 0 : ext)
        case .bottom: return CGRect(x: 0, y: size.height - (collapsed ? 0 : ext), width: size.width, height: collapsed ? 0 : ext)
        }
    }

    /// 경계선 (끌어서 크기 조절)
    var divider: CGRect {
        let p = player, d = Self.divider
        switch edge {
        case .leading: return CGRect(x: p.minX - d, y: 0, width: d, height: size.height)
        case .trailing: return CGRect(x: p.maxX, y: 0, width: d, height: size.height)
        case .top: return CGRect(x: 0, y: p.minY - d, width: size.width, height: d)
        case .bottom: return CGRect(x: 0, y: p.maxY, width: size.width, height: d)
        case .center: return .zero
        }
    }

    /// 접힌 버튼을 놓은 자리 → 붙을 곳. 가운데 영역(짧은 변의 18% 반경)이면 가운데, 아니면 가장 가까운 변.
    static func zone(for p: CGPoint, in size: CGSize) -> GridEdge {
        let c = CGPoint(x: size.width / 2, y: size.height / 2)
        if hypot(p.x - c.x, p.y - c.y) < min(size.width, size.height) * 0.18 { return .center }
        let d: [(GridEdge, CGFloat)] = [(.leading, p.x), (.trailing, size.width - p.x), (.top, p.y), (.bottom, size.height - p.y)]
        return d.min { $0.1 < $1.1 }!.0
    }

    /// 버튼을 붙일 위치: 변이면 그 변에 붙이고 변을 따라서는 놓은 자리 그대로, 가운데면 정중앙.
    static func snap(_ p: CGPoint, to edge: GridEdge, in size: CGSize) -> CGPoint {
        let inset: CGFloat = 30
        func cx(_ v: CGFloat) -> CGFloat { min(max(v, inset), size.width - inset) }
        func cy(_ v: CGFloat) -> CGFloat { min(max(v, inset + 20), size.height - inset) }      // 위쪽은 창 버튼 자리를 피한다
        switch edge {
        case .leading: return CGPoint(x: inset, y: cy(p.y))
        case .trailing: return CGPoint(x: size.width - inset, y: cy(p.y))
        case .top: return CGPoint(x: cx(p.x), y: inset + 20)
        case .bottom: return CGPoint(x: cx(p.x), y: size.height - inset)
        case .center: return CGPoint(x: size.width / 2, y: size.height / 2)
        }
    }
}

/// 접힌 목록을 펼치는 버튼. 끌어서 어디든 옮길 수 있고, 놓으면 가장 가까운 변(또는 가운데)에 붙는다. 누르면 그쪽에서 펼친다.
struct GridHandle: View {
    let position: CGPoint
    let size: CGSize
    let onMove: (CGPoint) -> Void          // 끄는 중
    let onDrop: (CGPoint) -> Void          // 놓음
    let onOpen: () -> Void
    @State private var start: CGPoint?
    @State private var hover = false

    var body: some View {
        let zone = GridLayout.zone(for: position, in: size)
        Image(systemName: zone == .center ? "square.grid.2x2" : arrow(zone))
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 40, height: 40)
            .background(Circle().fill(.black.opacity(hover ? 0.75 : 0.55)))
            .overlay(Circle().stroke(.white.opacity(0.35), lineWidth: 1))
            .shadow(color: .black.opacity(0.4), radius: 6, y: 2)
            .contentShape(Circle())
            .onHover { hover = $0 }
            .help("목록 펼치기 (G) — 끌어서 위치를 옮기면 그쪽에서 펼쳐집니다")
            .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .named("root"))
                .onChanged { v in
                    if start == nil { start = position }
                    let s = start!
                    onMove(CGPoint(x: min(max(s.x + v.translation.width, 20), size.width - 20),
                                   y: min(max(s.y + v.translation.height, 20), size.height - 20)))
                }
                .onEnded { _ in start = nil; onDrop(position) })
            .simultaneousGesture(TapGesture().onEnded { onOpen() })
            .position(position)
    }
    /// 펼쳐질 방향
    private func arrow(_ e: GridEdge) -> String {
        switch e {
        case .leading: "chevron.right"
        case .trailing: "chevron.left"
        case .top: "chevron.down"
        case .bottom: "chevron.up"
        case .center: "square.grid.2x2"
        }
    }
}

/// 크기 조절 경계선. 가운데에 접기 버튼.
struct GridDivider: View {
    let horizontal: Bool            // 좌우 배치 (세로 선)
    let onDrag: (CGFloat) -> Void   // 시작 이후 이동량 (그리드가 커지는 쪽이 +가 되도록 호출 측에서 부호 처리)
    let onEnd: () -> Void
    let onCollapse: () -> Void
    @State private var hover = false

    var body: some View {
        ZStack {
            Rectangle().fill(Color.black)
            Capsule().fill(.white.opacity(hover ? 0.5 : 0.2))
                .frame(width: horizontal ? 2 : 36, height: horizontal ? 36 : 2)
        }
        .contentShape(Rectangle())
        .onHover { h in
            hover = h
            if h { (horizontal ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push() } else { NSCursor.pop() }
        }
        .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("root"))
            .onChanged { v in onDrag(horizontal ? v.translation.width : v.translation.height) }
            .onEnded { _ in onEnd() })
        .onTapGesture(count: 2) { onCollapse() }
        .help("끌어서 크기 조절, 두 번 눌러 목록 접기 (G)")
    }
}

/// 목록 맨 위: 지금 보고 있는 위치. 누르면 Finder 에서 연다.
struct LocationBar: View {
    let path: String?
    let leadingInset: CGFloat
    /// 폴더 일부(끌어다 놓은 파일들)만 보이고 있으면 그 개수. 폴더 전체면 nil
    var picked: Int? = nil
    /// 하위 폴더까지 펼쳐 보는 중인가. nil: 폴더를 보는 중이 아님
    var expanded: Bool? = nil
    var loading = false
    var onExpand: () -> Void = {}
    /// 이 폴더의 미디어 전체를 불러온다 (picked 일 때만 보인다)
    var onLoadAll: (() -> Void)? = nil
    let onCollapse: (() -> Void)?
    /// 그리드가 붙은 곳 (닫기 아이콘 모양)
    var edge: GridEdge = .leading
    /// 경로와 닫기 사이에 둘 버튼들 (필터·정렬)
    var accessories: AnyView = AnyView(EmptyView())

    private var collapseIcon: String {
        switch edge {
        case .leading: "sidebar.left"
        case .trailing: "sidebar.right"
        case .top: "rectangle.topthird.inset.filled"
        case .bottom: "rectangle.bottomthird.inset.filled"
        case .center: "xmark"
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            // 이 폴더의 미디어 모두 불러오기 (늘 여기)
            Button { onLoadAll?() } label: { Image(systemName: "folder.badge.plus") }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .disabled(path == nil || onLoadAll == nil)
                .help("이 폴더의 미디어 모두 불러오기")
            if let path {
                Button { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path) } label: {
                    Text((path as NSString).abbreviatingWithTildeInPath)
                        .lineLimit(1).truncationMode(.middle)
                }
                .buttonStyle(.plain)
                .help(path + "\nFinder 에서 열기")
                if let picked {
                    Text("의 파일 \(picked)개").foregroundStyle(.secondary).lineLimit(1).fixedSize()
                }
            } else {
                Text("열린 위치 없음").foregroundStyle(.secondary)
            }
            if loading { ProgressView().controlSize(.mini) }
            Spacer(minLength: 0)
            if let expanded {
                Button(action: onExpand) { Image(systemName: "rectangle.stack") }
                    .buttonStyle(.plain).foregroundStyle(expanded ? Color.accentColor : .secondary)
                    .help(expanded ? "이 폴더만 보기" : "하위 폴더까지 펼치기").accessibilityLabel("하위 폴더까지 펼치기")
            }
            accessories
            if let onCollapse {
                Button(action: onCollapse) { Image(systemName: collapseIcon) }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .help("목록 접기 (G)")
            }
        }
        .font(.system(size: 12))
        .padding(.leading, leadingInset).padding(.trailing, 10)
        .frame(height: 28)
    }
}

/// 여러 항목의 공통 상위 폴더
func commonFolder(_ urls: [URL]) -> String? {
    let dirs = urls.map { $0.deletingLastPathComponent().standardizedFileURL.pathComponents }
    guard var common = dirs.first else { return nil }
    for d in dirs.dropFirst() {
        var n = 0
        while n < common.count, n < d.count, common[n] == d[n] { n += 1 }
        common = Array(common.prefix(n))
    }
    return common.isEmpty ? nil : NSString.path(withComponents: common)
}
