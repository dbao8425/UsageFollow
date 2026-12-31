import Foundation

/// Cell coordinates on the 4-column Control Center grid.
struct GridPos: Codable, Hashable {
    var col: Int
    var row: Int
}

struct GridSpan: Equatable {
    let cols: Int
    let rows: Int
}

typealias TileLayout = [ControlCenterTileId: GridPos]

/// Pure placement rules: where tiles go, and who moves aside when one is dragged or resized.
enum TileGrid {
    static let columns = 4

    static func span(_ id: ControlCenterTileId, _ style: ControlCenterTileStyle) -> GridSpan {
        if id == .quickActions { return GridSpan(cols: 4, rows: 1) }
        return GridSpan(cols: style.columns, rows: style == .square ? 2 : 1)
    }

    static func span(_ item: ControlCenterTileItem) -> GridSpan { span(item.id, item.style) }

    static func cells(_ pos: GridPos, _ span: GridSpan) -> Set<GridPos> {
        var out = Set<GridPos>()
        for r in 0..<span.rows {
            for c in 0..<span.cols { out.insert(GridPos(col: pos.col + c, row: pos.row + r)) }
        }
        return out
    }

    static func layout(of items: [ControlCenterTileItem]) -> TileLayout {
        var out: TileLayout = [:]
        for item in items where item.visible { out[item.id] = item.pos }
        return out
    }

    static func rowCount(_ items: [ControlCenterTileItem], _ layout: TileLayout) -> Int {
        items.compactMap { item in layout[item.id].map { $0.row + span(item).rows } }.max() ?? 0
    }

    static func occupied(_ items: [ControlCenterTileItem], _ layout: TileLayout) -> Set<GridPos> {
        items.reduce(into: Set<GridPos>()) { acc, item in
            if let p = layout[item.id] { acc.formUnion(cells(p, span(item))) }
        }
    }

    /// Free spot nearest to `origin` within the first `rows` rows; ties go to the top-left one.
    static func nearestFree(_ span: GridSpan, to origin: GridPos, rows: Int, occupied: Set<GridPos>) -> GridPos? {
        guard rows >= span.rows else { return nil }
        var best: (cost: Int, pos: GridPos)?
        for row in 0...(rows - span.rows) {
            for col in 0...(columns - span.cols) {
                let pos = GridPos(col: col, row: row)
                guard cells(pos, span).isDisjoint(with: occupied) else { continue }
                let cost = abs(row - origin.row) + abs(col - origin.col)
                if best == nil || cost < best!.cost { best = (cost, pos) }
            }
        }
        return best?.pos
    }

    static func firstFree(_ span: GridSpan, occupied: Set<GridPos>) -> GridPos {
        let rows = (occupied.map(\.row).max() ?? -1) + 1
        for row in 0...rows {
            for col in 0...(columns - span.cols) {
                let pos = GridPos(col: col, row: row)
                if cells(pos, span).isDisjoint(with: occupied) { return pos }
            }
        }
        return GridPos(col: 0, row: rows)
    }

    /// Puts `id` at `target`. Tiles it does not touch stay put. A covered tile moves to the nearest free spot in the
    /// existing rows (the vacated one when two neighbours swap); if nothing fits, it is pushed straight down and the
    /// tiles below make room in turn.
    static func placing(
        _ id: ControlCenterTileId,
        at target: GridPos,
        items: [ControlCenterTileItem]
    ) -> TileLayout {
        guard let moved = items.first(where: { $0.id == id }) else { return layout(of: items) }
        let spans = Dictionary(uniqueKeysWithValues: items.map { ($0.id, span($0)) })
        let size = span(moved)
        let spot = GridPos(col: min(max(target.col, 0), columns - size.cols), row: max(target.row, 0))

        var result = layout(of: items)
        let rows = rowCount(items, result)
        result[id] = nil
        var queue: [(id: ControlCenterTileId, pos: GridPos)] = []

        /// Removes every tile overlapping `area` and queues it, bigger ones first: they have fewer places to go.
        func evict(_ area: Set<GridPos>) {
            let hit = result.filter { !cells($0.value, spans[$0.key]!).isDisjoint(with: area) }
            for key in hit.keys { result[key] = nil }
            queue += hit.map { (id: $0.key, pos: $0.value) }.sorted { a, b in
                let (sa, sb) = (spans[a.id]!, spans[b.id]!)
                let (areaA, areaB) = (sa.cols * sa.rows, sb.cols * sb.rows)
                return areaA != areaB ? areaA > areaB : (a.pos.row, a.pos.col) < (b.pos.row, b.pos.col)
            }
        }

        var locked = cells(spot, size) // the moved tile and everything already pushed down
        evict(locked)
        while !queue.isEmpty {
            let (next, pos) = queue.removeFirst()
            let span = spans[next]!
            let taken = result.reduce(into: locked) { $0.formUnion(cells($1.value, spans[$1.key]!)) }
            if let free = nearestFree(span, to: pos, rows: rows, occupied: taken) {
                result[next] = free
                continue
            }
            var pushed = GridPos(col: pos.col, row: pos.row + 1)
            while !cells(pushed, span).isDisjoint(with: locked) { pushed.row += 1 }
            let area = cells(pushed, span)
            evict(area)
            locked.formUnion(area)
            result[next] = pushed
        }
        result[id] = spot
        return result
    }

    static func applying(_ layout: TileLayout, to items: [ControlCenterTileItem]) -> [ControlCenterTileItem] {
        items.map { item in
            var item = item
            if let pos = layout[item.id] { item.pos = pos }
            return item
        }
    }

    /// Closes rows that are entirely empty. Gaps inside a row are the user's choice and stay.
    static func collapsingEmptyRows(_ items: [ControlCenterTileItem]) -> [ControlCenterTileItem] {
        let used = Set(occupied(items, layout(of: items)).map(\.row))
        return items.map { item in
            var item = item
            if item.visible, let pos = item.pos {
                item.pos?.row = used.filter { $0 < pos.row }.count
            }
            return item
        }
    }

    /// First-time positions, reproducing the automatic arrangement used up to v2.8.1:
    /// long leading tile, two pills beside Activity, 2x2 tiles, the rest packed in order, quick actions last.
    static func seeded(_ items: [ControlCenterTileItem]) -> [ControlCenterTileItem] {
        var items = items
        let ai = items.filter { $0.visible && $0.id.providerKind != nil }
        let pills = ai.filter { $0.style == .pill }
        let showsActivity = items.contains { $0.id == .activity7d && $0.visible }
        let topPills = showsActivity && pills.count >= 2 ? Array(pills.prefix(2)) : []
        if let idx = items.firstIndex(where: { $0.id == .activity7d }) {
            items[idx].style = topPills.isEmpty ? .wide : .square
        }

        var layout: TileLayout = [:]
        var row = 0
        let flat = ai.filter { item in item.style != .square && !topPills.contains { $0.id == item.id } }
        var packed: [[ControlCenterTileItem]] = []
        for item in flat {
            let fit = packed.firstIndex { r in r.reduce(0) { $0 + $1.style.columns } + item.style.columns <= columns }
            if let fit { packed[fit].append(item) } else { packed.append([item]) }
        }
        func place(_ tiles: [ControlCenterTileItem], height: Int) {
            var col = 0
            for tile in tiles {
                layout[tile.id] = GridPos(col: col, row: row)
                col += span(tile).cols
            }
            row += height
        }
        if (ai.first?.style.columns ?? 0) >= 3, !packed.isEmpty { place(packed.removeFirst(), height: 1) }
        if topPills.count == 2 {
            layout[topPills[0].id] = GridPos(col: 0, row: row)
            layout[topPills[1].id] = GridPos(col: 0, row: row + 1)
            layout[.activity7d] = GridPos(col: 2, row: row)
            row += 2
        }
        let squares = ai.filter { $0.style == .square }
        for i in stride(from: 0, to: squares.count, by: 2) {
            place(Array(squares[i..<min(i + 2, squares.count)]), height: 2)
        }
        for tiles in packed { place(tiles, height: 1) }
        if showsActivity && topPills.isEmpty {
            layout[.activity7d] = GridPos(col: 0, row: row)
            row += 1
        }
        if items.contains(where: { $0.id == .quickActions && $0.visible }) {
            layout[.quickActions] = GridPos(col: 0, row: row)
        }
        return applying(layout, to: items)
    }
}
