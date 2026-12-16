import Foundation

struct MirrorItem: Identifiable, Equatable, Sendable {
    let id: String
    let pid: pid_t
    let name: String
    let frame: CGRect
    var appName: String?
    var nameRank: Int?
    // Identifiers used for sorting can be positional. Never use a duplicate
    // ordinal alone to authorize input, even when its frame has not changed.
    var requiresLiveElement = false
    var element: MirrorElement?
    // Only an anonymous, sole extra needs this extra check across previews.
    // A hash can veto a cached match, never establish one by itself.
    var anonymousHint: UInt?

    static func matchesSlot(_ slot: CGRect, control: CGRect) -> Bool {
        control.contains(CGPoint(x: slot.midX, y: slot.midY)) && slot.insetBy(dx: -2, dy: -2).contains(control)
    }

    func matchesIdentity(of other: MirrorItem) -> Bool {
        guard id == other.id, pid == other.pid else { return false }
        if let element, let current = other.element { return element == current }
        guard !requiresLiveElement, !other.requiresLiveElement else { return false }
        if anonymousHint != nil || other.anonymousHint != nil {
            return anonymousHint == other.anonymousHint && name == other.name
        }
        return true
    }

    var isActivity: Bool {
        id.contains("/live-activity-pill-") || (id.hasPrefix("com.apple.MenuBarAgent/") && id.contains("pill"))
    }
}

struct MirrorLayout: Codable, Equatable {
    enum Style: String, Codable, CaseIterable { case row, grid, column }
    enum Sort: String, Codable, CaseIterable { case original, name, manual }
    enum Placement: String, Codable, CaseIterable { case center, pointer, last }

    var style = Style.grid
    var sort = Sort.original
    var placement = Placement.center
    var order: [String] = []
    var hidden: Set<String> = []
    var blendIcons: Bool?
    var preferLocalMenus: Bool?
    var pinned = false
    var positions: [String: CGPoint] = [:]
    var pinnedDisplay: String?
    // An absent entry means fit to content, including layouts saved before resizing.
    var sizes: [String: CGSize]?

    // The toolbar and padding leave space for three compact rows or two large ones.
    static let minimumSize = CGSize(width: 360, height: 184)

    func visible(_ items: [MirrorItem], matching query: String = "") -> [MirrorItem] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return sorted(items).filter { item in
            !hidden.contains(item.id) && (term.isEmpty || item.name.localizedStandardContains(term)
                || item.appName?.localizedStandardContains(term) == true)
        }
    }

    // A nil stop is the search field at either end of the displayed order.
    static func tabStop(in items: [MirrorItem], from focused: String?, backwards: Bool) -> String? {
        guard let index = items.firstIndex(where: { $0.id == focused }) else {
            return backwards ? items.last?.id : items.first?.id
        }
        let next = index + (backwards ? -1 : 1)
        return items.indices.contains(next) ? items[next].id : nil
    }

    func size(on screen: String, available: CGSize) -> CGSize? {
        guard let size = sizes?[screen], size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return nil }
        return Self.constrainedSize(size, available: available)
    }

    static func constrainedSize(_ size: CGSize, available: CGSize) -> CGSize {
        CGSize(width: min(available.width, max(minimumSize.width, size.width)),
               height: min(available.height, max(minimumSize.height, size.height)))
    }

    mutating func remember(_ size: CGSize?, on screen: String) {
        var values = sizes ?? [:]
        values[screen] = size
        sizes = values.isEmpty ? nil : values
    }

    struct Insertion: Equatable {
        let id: String
        let after: Bool
    }

    struct DropTarget {
        let insertion: Insertion
        let gap: CGRect
        let frames: [String: CGRect]

        // Compare with the final gap, not whichever moving icon is under
        // the pointer. Favor the same row when two gaps are close together.
        func distance(to point: CGPoint) -> CGFloat {
            hypot(gap.midX - point.x, 2 * (gap.midY - point.y))
        }
    }

    // Compute the possible layouts once per gesture. A wide item can wrap
    // the rest of the row, including the destination of the dragged icon.
    static func targets(for id: String, in shown: [MirrorItem], viewport: CGSize,
                        grid: ([MirrorItem]) -> Grid) -> [DropTarget] {
        guard let start = shown.firstIndex(where: { $0.id == id }) else { return [] }
        var others = shown
        let item = others.remove(at: start)
        let contentHeight = max(viewport.height, grid(shown).height)
        return shown.indices.map { index in
            var projected = others
            projected.insert(item, at: index)
            let frames = grid(projected).frames(in: viewport, fittingHeight: contentHeight)
            let insertion = Insertion(id: shown[index].id, after: index > start)
            return DropTarget(insertion: insertion, gap: frames[index],
                              frames: Dictionary(zip(projected.map(\.id), frames), uniquingKeysWith: { first, _ in first }))
        }
    }

    // A strip occupying an entire row can have exactly the same projected
    // rectangle at several indices. Use the stationary cells from mouse-down
    // to tell which side of which neighbor the pointer actually reached.
    static func dropTarget(for id: String, among targets: [DropTarget], at point: CGPoint,
                           visible: CGRect, previous: Insertion?) -> DropTarget? {
        guard let start = targets.firstIndex(where: { $0.insertion.id == id }) else { return nil }
        let candidates = targets.indices.filter { targets[$0].gap.intersects(visible) }
        guard let nearest = candidates.min(by: {
            targets[$0].distance(to: point) < targets[$1].distance(to: point)
        }) else { return nil }
        let original = targets[start].frames
        if original[id]?.contains(point) == true { return targets[start] }
        for index in targets.indices where index != start {
            guard let cell = original[targets[index].insertion.id], cell.contains(point) else { continue }
            let slot = index - (index > start ? 1 : 0) + (point.x >= cell.midX ? 1 : 0)
            if candidates.contains(slot), candidates.contains(where: {
                $0 != slot && targets[$0].gap.intersects(targets[slot].gap)
            }) { return targets[slot] }
        }
        let tied = candidates.filter { targets[$0].gap == targets[nearest].gap }
        if tied.count > 1 {
            if let held = tied.first(where: { targets[$0].insertion == previous }) { return targets[held] }
            if tied.contains(start) { return targets[start] }
        }
        return targets[nearest]
    }

    mutating func reorder(_ id: String, to insertion: Insertion, items: [MirrorItem]) {
        let shown = visible(items).map(\.id)
        guard let start = shown.firstIndex(of: id), let target = shown.firstIndex(of: insertion.id) else { return }
        let slot = target + (insertion.after ? 1 : 0)
        guard slot != start, slot != start + 1 else { return }
        move(id, before: slot < shown.count ? shown[slot] : nil, hiding: false, items: items)
    }

    // AX names can contain a changing percentage or time. Preserve the
    // displayed order, but refresh the accessible label with every scan.
    func stabilizeNames(_ items: inout [MirrorItem], after previous: [MirrorItem]) {
        guard sort == .name, !previous.isEmpty,
              previous.elementsEqual(items, by: { $0.id == $1.id && $0.pid == $1.pid }) else { return }
        if previous.first?.nameRank != nil {
            for index in items.indices { items[index].nameRank = previous[index].nameRank }
        } else if !previous.elementsEqual(items, by: { $0.name == $1.name }) {
            let order = previous.indices.sorted {
                previous[$0].name.localizedStandardCompare(previous[$1].name) == .orderedAscending
            }
            for (rank, index) in order.enumerated() { items[index].nameRank = rank }
        }
    }

    func sorted(_ items: [MirrorItem]) -> [MirrorItem] {
        switch sort {
        case .original: return items
        case .name:
            if items.allSatisfy({ $0.nameRank != nil }) {
                return items.sorted { ($0.nameRank ?? 0) < ($1.nameRank ?? 0) }
            }
            return items.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .manual:
            let ranks = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
            return items.sorted { (ranks[$0.id] ?? .max) < (ranks[$1.id] ?? .max) }
        }
    }

    // Keep the slots of temporarily absent apps. A drop between groups also changes visibility.
    mutating func move(_ id: String, before target: String?, hiding: Bool, items: [MirrorItem]) {
        guard items.contains(where: { $0.id == id }), target != id,
              target == nil || items.contains(where: { $0.id == target }) else { return }
        let active = sorted(items).map(\.id)
        if sort != .manual { order = active }
        let known = Set(order)
        order += active.filter { !known.contains($0) }
        order.removeAll { $0 == id }
        order.insert(id, at: target.flatMap { order.firstIndex(of: $0) } ?? order.endIndex)
        sort = .manual
        if hiding { hidden.insert(id) } else { hidden.remove(id) }
    }

    struct Grid {
        static let gap: CGFloat = 5
        let widths: [CGFloat]
        let rows: [Range<Int>]
        let iconHeight: CGFloat
        var rowHeight: CGFloat { iconHeight + 10 }
        var height: CGFloat { CGFloat(max(1, rows.count)) * (rowHeight + Self.gap) - Self.gap }

        func width(_ row: Range<Int>) -> CGFloat {
            widths[row].reduce(0, +) + CGFloat(row.count - 1) * Self.gap
        }

        // Match the top-leading stacks. The actual buttons stay in place for
        // hit testing and scrolling while their artwork moves between rows.
        func frames(in viewport: CGSize, fittingHeight: CGFloat = .greatestFiniteMagnitude) -> [CGRect] {
            var result: [CGRect] = []
            let step = min(rowHeight + Self.gap, (fittingHeight + Self.gap) / CGFloat(max(1, rows.count)))
            var y: CGFloat = 0
            for row in rows {
                let scale = min(1, viewport.width / width(row))
                var x: CGFloat = 0
                for index in row {
                    result.append(CGRect(x: x, y: y, width: widths[index] * scale, height: step - Self.gap))
                    x += (widths[index] + Self.gap) * scale
                }
                y += step
            }
            return result
        }
    }

    func grid(widths: [CGFloat], viewport: CGSize?, limit: CGFloat) -> Grid {
        let width = viewport?.width ?? limit
        func plan(_ iconHeight: CGFloat) -> Grid {
            let sizes = widths.map { min(width, ceil(($0 - 8) * iconHeight / 28) + 8) }
            let rows = Self.rows(widths: sizes, maxWidth: style == .column ? 0 : width, spacing: Grid.gap)
            return Grid(widths: sizes, rows: rows, iconHeight: iconHeight)
        }
        guard let viewport else { return plan(28) }
        for size in stride(from: CGFloat(36), through: 26, by: -2) {
            let candidate = plan(size)
            if candidate.height <= viewport.height { return candidate }
        }
        return plan(24)
    }

    static func rows(widths: [CGFloat], maxWidth: CGFloat, spacing: CGFloat) -> [Range<Int>] {
        var result: [Range<Int>] = []
        var start = 0
        var used: CGFloat = 0
        for (index, width) in widths.enumerated() {
            if index > start, used + spacing + width > maxWidth {
                result.append(start..<index)
                start = index
                used = 0
            }
            used += (index == start ? 0 : spacing) + width
        }
        if start < widths.count { result.append(start..<widths.count) }
        return result
    }

    // An item can be an entire status strip. Keep its natural aspect ratio even if it needs its own row.
    func lineLimit(available: CGFloat, widest: CGFloat) -> CGFloat {
        switch style {
        case .row: available
        case .grid: min(available, max(410, widest))
        case .column: min(available, widest)
        }
    }

    static func position(_ desired: CGPoint, size: CGSize, in area: CGRect, snap: CGFloat = 0) -> CGPoint {
        func coordinate(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
            if !value.isFinite || value <= low + snap || high < low { return low }
            return value >= high - snap ? high : value
        }
        return CGPoint(x: coordinate(desired.x, area.minX, area.maxX - size.width),
                       y: coordinate(desired.y, area.minY, area.maxY - size.height))
    }
}

// Absorb small digit changes. A narrower reading must persist for two
// consecutive captures before it can rewrap the panel.
struct MirrorWidths {
    var values: [String: CGFloat] = [:]
    private var narrower: [String: CGFloat] = [:]

    mutating func interrupt() { narrower.removeAll() }

    mutating func update(_ items: [MirrorItem], after previous: [MirrorItem],
                         unconfirmed: Set<String>, fit: Bool = false) {
        let old = Dictionary(uniqueKeysWithValues: previous.map { ($0.id, $0) })
        let live = Set(items.map(\.id))
        values = values.filter { live.contains($0.key) }
        var pending: [String: CGFloat] = [:]
        for item in items where !unconfirmed.contains(item.id) && item.frame.height > 0 {
            let width = max(36, ceil(item.frame.width * 28 / item.frame.height) + 8)
            if !fit, let current = values[item.id], let prior = old[item.id], prior.matchesIdentity(of: item) {
                if abs(width - current) <= 4 { continue }
                if width < current, narrower[item.id] != width {
                    pending[item.id] = width
                    continue
                }
            }
            values[item.id] = width
        }
        narrower = pending
    }
}
