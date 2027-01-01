import GargantuaData
import SwiftUI

/// The profile schema has one widely referenced table. Keep its key in the
/// middle and reserve the outer margins for self-references and sibling links.
struct DiagramLayout {
    static let cardWidth: CGFloat = 190
    static let headerHeight: CGFloat = 27
    static let rowHeight: CGFloat = 19
    static let inset: CGFloat = 4

    struct Node: Identifiable {
        let table: SQLiteTableSummary
        let columns: [SQLiteTableColumnSummary]
        let foreignColumns: Set<String>
        var origin: CGPoint = .zero

        var id: String { table.id }
        var height: CGFloat { headerHeight + 2 * inset + CGFloat(columns.count) * rowHeight }

        func anchor(column: String, right: Bool) -> CGPoint? {
            guard let row = columns.firstIndex(where: { $0.name == column }) else { return nil }
            return CGPoint(
                x: origin.x + (right ? cardWidth : 0),
                y: origin.y + headerHeight + inset + (CGFloat(row) + 0.5) * rowHeight
            )
        }
    }

    let nodes: [Node]
    let size: CGSize
    let hubID: String?

    struct Connector {
        let start: CGPoint
        let end: CGPoint
        let sameSide: Bool
        let sourceRight: Bool
        let targetRight: Bool
    }

    func connectors(_ key: SQLiteForeignKeySummary) -> [Connector] {
        guard let source = nodes.first(where: { $0.id == key.sourceTableID }),
              let target = nodes.first(where: { $0.id == key.targetTableID }) else { return [] }
        let sameSide = source.origin.x == target.origin.x
        let right = sameSide ? source.origin.x > size.width / 2 : source.origin.x < target.origin.x
        let targetRight = sameSide ? right : !right
        return key.columns.compactMap { pair in
            guard let start = source.anchor(column: pair.source, right: right),
                  let end = target.anchor(column: pair.target, right: targetRight) else { return nil }
            return Connector(start: start, end: end, sameSide: sameSide, sourceRight: right, targetRight: targetRight)
        }
    }

    init(overview: ProfileDatabaseOverview, allColumns: Bool) {
        let keys = overview.foreignKeys
        let incoming = Dictionary(grouping: keys, by: \.targetTableID)
        let outgoing = Dictionary(grouping: keys, by: \.sourceTableID)
        let hubID = keys.map(\.targetTableID).max { incoming[$0, default: []].count < incoming[$1, default: []].count }
        self.hubID = hubID

        var sides: [Node] = []
        var center: [Node] = []
        for table in overview.tables {
            let foreign = Set(outgoing[table.id, default: []].flatMap { $0.columns.map(\.source) })
            let referenced = Set(incoming[table.id, default: []].flatMap { $0.columns.map(\.target) })
            let columns = table.columns.filter {
                allColumns || $0.primaryKeyPosition > 0 || foreign.contains($0.name) || referenced.contains($0.name)
            }
            let node = Node(table: table, columns: columns, foreignColumns: foreign)
            if table.id == hubID {
                center.insert(node, at: 0)
            } else if hubID != nil && outgoing[table.id] == nil && incoming[table.id] == nil {
                center.append(node)
            } else {
                sides.append(node)
            }
        }

        // Keep dependents next to their parent, e.g. tabs next to windows.
        func group(_ node: Node) -> String {
            outgoing[node.id]?.first { $0.targetTableID != hubID }?.targetTableID ?? node.id
        }
        sides.sort { group($0) < group($1) }
        var split = (sides.count + 1) / 2
        while split < sides.count && group(sides[split - 1]) == group(sides[split]) {
            split += 1
        }
        let left = Array(sides.prefix(split))
        let right = Array(sides.dropFirst(split))
        let gap: CGFloat = 14
        let stride = Self.cardWidth + 62
        func height(_ column: [Node]) -> CGFloat {
            column.reduce(0) { $0 + $1.height } + CGFloat(max(0, column.count - 1)) * gap
        }
        let columns = [left, center, right].filter { !$0.isEmpty }
        let contentHeight = columns.map(height).max() ?? 0
        var positioned: [Node] = []
        for (index, column) in columns.enumerated() {
            var y = (contentHeight - height(column)) / 2
            for var node in column {
                if node.id == hubID {
                    y = min(contentHeight - height(column), (contentHeight - node.height) / 2)
                } else if node.id == center.last?.id {
                    y = contentHeight - node.height
                }
                node.origin = CGPoint(x: 30 + CGFloat(index) * stride, y: 16 + y)
                positioned.append(node)
                y += node.height + gap
            }
        }
        nodes = positioned
        size = CGSize(width: 60 + CGFloat(max(0, columns.count - 1)) * stride + Self.cardWidth, height: 32 + contentHeight)
    }
}

struct DatabaseRelationshipDiagram: View {
    let overview: ProfileDatabaseOverview
    @Binding var selectedID: SQLiteTableSummary.ID?

    @State private var allColumns = false
    @State private var hoveredID: String?
    @State private var zoom: CGFloat = 1
    @State private var pan: CGSize = .zero
    @GestureState private var drag: CGSize = .zero
    @GestureState private var magnification: CGFloat = 1

    var body: some View {
        if overview.tables.isEmpty {
            ContentUnavailableView("このプロフィールに属するSQLiteテーブルはありません。", systemImage: "tablecells")
        } else {
            let layout = DiagramLayout(overview: overview, allColumns: allColumns)
            GeometryReader { geometry in
                let viewport = CGSize(width: max(1, geometry.size.width), height: max(1, geometry.size.height - 42))
                let fit = min(1.5, viewport.width / layout.size.width, viewport.height / layout.size.height)
                let scale = fit * limitedZoom(zoom * magnification)
                VStack(spacing: 0) {
                    diagram(layout)
                        .scaleEffect(scale)
                        .offset(boundedPan(drag, scale: scale, size: layout.size, viewport: viewport))
                        .frame(width: viewport.width, height: viewport.height)
                        .background { grid.onTapGesture { selectedID = nil } }
                        .clipped()
                        .contentShape(Rectangle())
                        .simultaneousGesture(DragGesture()
                            .updating($drag) { value, state, _ in state = value.translation }
                            .onEnded { value in
                                pan = boundedPan(value.translation, scale: scale, size: layout.size, viewport: viewport)
                            })
                        .simultaneousGesture(MagnifyGesture()
                            .updating($magnification) { value, state, _ in state = value.magnification }
                            .onEnded { zoom = limitedZoom(zoom * $0.magnification) })
                        .onChange(of: zoom) { _, newZoom in
                            pan = boundedPan(.zero, scale: fit * newZoom, size: layout.size, viewport: viewport)
                        }
                        .onChange(of: allColumns) {
                            // Fitting every row at once can make the column names illegible.
                            // Start at the width of the view and keep the selection in sight.
                            guard allColumns else { return resetZoom() }
                            let widthScale = min(1.2, viewport.width / layout.size.width)
                            zoom = limitedZoom(max(1, widthScale / fit))
                            let selected = layout.nodes.first { $0.id == selectedID }
                            let centerY = selected.map { $0.origin.y + $0.height / 2 } ?? layout.size.height / 2
                            pan = CGSize(width: 0, height: (layout.size.height / 2 - centerY) * fit * zoom)
                        }
                    Divider()
                    toolbar(scale: scale)
                        .frame(height: 41)
                }
            }
            .background(.primary.opacity(0.035))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.12)) }
        }
    }

    private var grid: some View {
        Canvas { context, size in
            var dots = Path()
            for y in stride(from: 9.0, to: size.height, by: 18) {
                for x in stride(from: 9.0, to: size.width, by: 18) {
                    dots.addEllipse(in: CGRect(x: x, y: y, width: 1.5, height: 1.5))
                }
            }
            context.fill(dots, with: .color(.primary.opacity(0.12)))
        }
        .background(Color(nsColor: .textBackgroundColor))
        .contentShape(Rectangle())
    }

    private func diagram(_ layout: DiagramLayout) -> some View {
        let focus = selectedID ?? hoveredID
        let related = overview.foreignKeys.filter { $0.sourceTableID == focus || $0.targetTableID == focus }
        let neighbors = Set(related.flatMap { [$0.sourceTableID, $0.targetTableID] })
        return ZStack(alignment: .topLeading) {
            Canvas { context, _ in
                for key in overview.foreignKeys {
                    let active = related.contains(key)
                    context.opacity = focus == nil ? 0.8 : (active ? 1 : 0.12)
                    draw(key, in: layout, context: &context, highlighted: active)
                }
            }
            .allowsHitTesting(false)

            ForEach(layout.nodes) { node in
                Button {
                    selectedID = selectedID == node.id ? nil : node.id
                } label: {
                    DiagramTableCard(node: node, isHub: node.id == layout.hubID, highlighted: node.id == focus)
                }
                .buttonStyle(.plain)
                .onHover { inside in
                    if inside { hoveredID = node.id } else if hoveredID == node.id { hoveredID = nil }
                }
                .opacity(focus == nil || focus == node.id || neighbors.contains(node.id) ? 1 : 0.42)
                .help(description(of: node))
                .accessibilityLabel(description(of: node))
                .accessibilityHint("選択すると関連するテーブルを強調し、テキスト表示で定義を開きます。")
                .accessibilityAddTraits(selectedID == node.id ? .isSelected : [])
                .offset(x: node.origin.x, y: node.origin.y)
            }
        }
        .frame(width: layout.size.width, height: layout.size.height)
    }

    private func description(of node: DiagramLayout.Node) -> String {
        let references = overview.foreignKeys.filter { $0.sourceTableID == node.id }.flatMap { key in
            key.columns.map { "\($0.source) → \(key.targetTableID).\($0.target)" }
        }
        return (["\(node.id) ・ \(node.table.columns.count)列 ・ プロフィール内 \(node.table.profileRowCount)行"] + references)
            .joined(separator: "\n")
    }

    private func draw(
        _ key: SQLiteForeignKeySummary, in layout: DiagramLayout, context: inout GraphicsContext, highlighted: Bool
    ) {
        for line in layout.connectors(key) {
            let (start, end) = (line.start, line.end)
            let (fromRight, toRight) = (line.sourceRight, line.targetRight)
            let sameSide = line.sameSide
            let color: Color = sameSide ? .teal : .blue
            var path = Path()
            path.move(to: start)
            if sameSide {
                let x = start.x + (fromRight ? 18 : -18)
                let first = CGPoint(x: x, y: start.y)
                let last = CGPoint(x: x, y: end.y)
                path.addArc(tangent1End: first, tangent2End: last, radius: 9)
                path.addArc(tangent1End: last, tangent2End: end, radius: 9)
                path.addLine(to: end)
            } else {
                let x = (start.x + end.x) / 2
                path.addCurve(to: end, control1: CGPoint(x: x, y: start.y), control2: CGPoint(x: x, y: end.y))
            }
            context.stroke(path, with: .color(color), lineWidth: highlighted ? 2.5 : 1.5)
            context.fill(Path(ellipseIn: CGRect(x: start.x - 3, y: start.y - 3, width: 6, height: 6)), with: .color(color))
            var arrow = Path()
            let x = end.x + (toRight ? 8 : -8)
            arrow.move(to: end)
            arrow.addLine(to: CGPoint(x: x, y: end.y - 4))
            arrow.addLine(to: CGPoint(x: x, y: end.y + 4))
            arrow.closeSubpath()
            context.fill(arrow, with: .color(color))
        }
    }

    private func toolbar(scale: CGFloat) -> some View {
        HStack(spacing: 14) {
            Label { Text("主キー") } icon: { Image(systemName: "key.fill").foregroundStyle(.orange) }
            Label { Text("外部キー") } icon: { Image(systemName: "link").foregroundStyle(.blue) }
            Divider().frame(height: 16)
            Toggle("すべての列を表示", isOn: $allColumns)
                .toggleStyle(.checkbox)
            Spacer()
            if zoom > 1 {
                Text("ドラッグで移動")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 4) {
                Button {
                    zoom = limitedZoom(zoom / 1.2)
                } label: {
                    Image(systemName: "minus").frame(width: 28, height: 26).contentShape(Rectangle())
                }
                .accessibilityLabel("縮小")
                .disabled(zoom <= 0.6)
                .help("縮小")
                Text("\(Int((scale * 100).rounded()))%")
                    .monospacedDigit()
                    .frame(width: 42)
                Button {
                    zoom = limitedZoom(zoom * 1.2)
                } label: {
                    Image(systemName: "plus").frame(width: 28, height: 26).contentShape(Rectangle())
                }
                .accessibilityLabel("拡大")
                .disabled(zoom >= 4)
                .help("拡大")
            }
            Divider().frame(height: 16)
            Button("全体を表示", systemImage: "arrow.up.left.and.arrow.down.right", action: resetZoom)
                .help("全体を表示")
        }
        .buttonStyle(.borderless)
        .font(.callout)
        .padding(.horizontal, 16)
    }

    private func limitedZoom(_ value: CGFloat) -> CGFloat {
        min(4, max(0.6, value))
    }

    private func boundedPan(_ delta: CGSize, scale: CGFloat, size: CGSize, viewport: CGSize) -> CGSize {
        let x = max(0, (size.width * scale - viewport.width) / 2)
        let y = max(0, (size.height * scale - viewport.height) / 2)
        return CGSize(width: min(x, max(-x, pan.width + delta.width)),
                      height: min(y, max(-y, pan.height + delta.height)))
    }

    private func resetZoom() {
        zoom = 1
        pan = .zero
    }
}

private struct DiagramTableCard: View {
    let node: DiagramLayout.Node
    let isHub: Bool
    let highlighted: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8)
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Text(node.table.name)
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 0)
                Text("\(node.table.profileRowCount)行")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            .padding(.horizontal, 9)
            .frame(height: DiagramLayout.headerHeight)
            .background(isHub || highlighted ? Color.blue.opacity(0.16) : Color.primary.opacity(0.06))

            VStack(spacing: 0) {
                ForEach(node.columns) { column in
                    HStack(spacing: 7) {
                        if column.primaryKeyPosition > 0 {
                            Image(systemName: "key.fill").foregroundStyle(.orange)
                                .frame(width: 14)
                        } else if node.foreignColumns.contains(column.name) {
                            Image(systemName: "link").foregroundStyle(.blue)
                                .frame(width: 14)
                        } else {
                            Color.clear.frame(width: 14, height: 1)
                        }
                        Text(column.name)
                            .minimumScaleFactor(0.85)
                        Spacer(minLength: 0)
                        Text(column.declaredType)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                    .font(.system(size: 12, design: .monospaced))
                    .frame(height: DiagramLayout.rowHeight)
                    .padding(.horizontal, 9)
                }
            }
            .padding(.vertical, DiagramLayout.inset)
        }
        .lineLimit(1)
        .frame(width: DiagramLayout.cardWidth, height: node.height)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(isHub || highlighted ? Color.blue : Color.primary.opacity(0.18),
                               lineWidth: highlighted ? 2 : 1)
        }
        .shadow(color: .black.opacity(0.09), radius: 3, y: 2)
    }
}
