import AppKit
import SwiftUI
import XNotchKit

/// The page as it looks in the notch, with your live numbers, to arrange by hand: drag a tile to move it,
/// click one to pick its size, take it off the page or put one back. What you see here is exactly what
/// the notch shows, because both pack the same grid.
struct LayoutCustomizer: View {
    @ObservedObject var store: AIUsageStore
    let `extension`: AIUsageExtension

    static let canvasPadding: CGFloat = 4

    @State private var selected: AIProviderID?
    @State private var dragged: AIProviderID?
    /// The order while a tile is being dragged; committed when it's let go.
    @State private var working: [AIProviderID]?
    @State private var pointer: CGPoint = .zero
    /// Where in the tile it was picked up, so it doesn't jump to the pointer.
    @State private var grab: CGSize = .zero
    @State private var hovered: AIProviderID?

    private var width: CGFloat { NotchPageContext.contentWidth - 2 * Self.canvasPadding }
    private var height: CGFloat { ProviderTile.height }
    private var shown: [AIProviderID] { working ?? store.connectedProviders }
    private var layout: UsageLayout { store.settings.layout }

    private var grid: BentoGrid {
        BentoGrid(shown.map { ($0, layout.size(of: $0)) })
    }

    var body: some View {
        VStack(spacing: 14) {
            canvas
            toolbar
            if !offPage.isEmpty { tray }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .onChange(of: store.connectedProviders) { _, ids in
            if let selected, !ids.contains(selected) { self.selected = nil }
        }
    }

    // MARK: Canvas

    private var canvas: some View {
        let frames = grid.frames(width: width, height: height, gap: AIUsagePage.gap)
        return ZStack(alignment: .topLeading) {
            if shown.isEmpty {
                Text("Your connected subscriptions show up here.")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(KitStyle.tertiaryText)
                    .frame(width: width, height: height)
            }
            ForEach(grid.placements) { tile in
                let frame = frames[tile.id] ?? .zero
                let isDragged = tile.id == dragged
                tileView(tile, frame: frame, isDragged: isDragged)
                    .frame(width: frame.width, height: frame.height)
                    .scaleEffect(isDragged ? 1.04 : 1)
                    .shadow(color: .black.opacity(isDragged ? 0.5 : 0), radius: 14, y: 6)
                    .offset(isDragged ? CGSize(width: pointer.x - grab.width, height: pointer.y - grab.height)
                                      : CGSize(width: frame.minX, height: frame.minY))
                    .zIndex(isDragged ? 2 : selected == tile.id ? 1 : 0)
                    .gesture(drag(tile.id, frame: frame))
                    .onTapGesture { withAnimation(KitMotion.content) { selected = selected == tile.id ? nil : tile.id } }
                    .onHover { inside in
                        hovered = inside ? tile.id : (hovered == tile.id ? nil : hovered)
                        if dragged == nil { (inside ? NSCursor.openHand : NSCursor.arrow).set() }
                    }
                    .contextMenu { menu(for: tile.id) }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(tile.id.displayName), \(tile.size.title)")
                    .accessibilityHint("Drag to move. Click to change its size.")
                    .accessibilityActions { accessibilityActions(for: tile.id) }
            }
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .coordinateSpace(name: "bento")
        .animation(KitMotion.content, value: grid)
        .padding(Self.canvasPadding)
        .padding(.top, 10)
        .background(NotchCanvasShape().fill(.black))
        .overlay(alignment: .top) {
            // The notch itself, so the preview reads as the top of the screen.
            Capsule().fill(Color(white: 0.16)).frame(width: 44, height: 4).padding(.top, 4)
        }
        .environment(\.colorScheme, .dark)
        .contentShape(Rectangle())
        .onTapGesture { withAnimation(KitMotion.content) { selected = nil } }
    }

    private func tileView(_ tile: BentoGrid.Placement, frame: CGRect, isDragged: Bool) -> some View {
        let isSelected = selected == tile.id && !isDragged
        return TileFace(provider: tile.id, state: store.state(for: tile.id), size: tile.size,
                        showsRemaining: store.settings.showsRemaining, showsTodayPace: store.settings.showsTodayPace,
                        now: Date(), hovered: false)
            .background {
                RoundedRectangle(cornerRadius: KitStyle.tileCornerRadius, style: .continuous)
                    .fill(Color(white: isDragged ? 0.14 : hovered == tile.id ? 0.1 : 0.07))
            }
            .overlay {
                RoundedRectangle(cornerRadius: KitStyle.tileCornerRadius, style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .opacity(isSelected ? 1 : 0)
            }
            .overlay(alignment: .topTrailing) {
                if isSelected || (hovered == tile.id && dragged == nil) {
                    HideButton { hide(tile.id) }
                        .offset(x: 6, y: -6)
                        .transition(.scale(scale: 0.5).combined(with: .opacity))
                }
            }
            .animation(KitMotion.content, value: hovered)
            .animation(KitMotion.content, value: isSelected)
    }

    private func drag(_ id: AIProviderID, frame: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .named("bento"))
            .onChanged { value in
                if dragged == nil {
                    grab = CGSize(width: value.startLocation.x - frame.minX, height: value.startLocation.y - frame.minY)
                    working = store.connectedProviders
                    NSCursor.closedHand.set()
                    withAnimation(KitMotion.press) { dragged = id; selected = id }
                }
                pointer = value.location
                guard let order = working else { return }
                let size = grid.frames(width: width, height: height, gap: AIUsagePage.gap)[id]?.size ?? frame.size
                let center = CGPoint(x: value.location.x - grab.width + size.width / 2,
                                     y: value.location.y - grab.height + size.height / 2)
                let target = BentoGrid.dropIndex(for: id, at: center, order: order, sizes: layout.size(of:),
                                                 width: width, height: height, gap: AIUsagePage.gap)
                if target != order.firstIndex(of: id) {
                    var next = order.filter { $0 != id }
                    next.insert(id, at: target)
                    withAnimation(KitMotion.content) { working = next }
                    NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                }
            }
            .onEnded { _ in
                if let order = working, let index = order.firstIndex(of: id) {
                    store.settings.layout.move(id, to: index, among: store.connectedProviders)
                }
                withAnimation(KitMotion.content) {
                    working = nil
                    dragged = nil
                }
                NSCursor.openHand.set()
            }
    }

    @ViewBuilder
    private func menu(for id: AIProviderID) -> some View {
        Picker("Size", selection: sizeBinding(id)) {
            ForEach(TileSize.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.inline)
        Divider()
        Button("Remove from Page") { hide(id) }
    }

    @ViewBuilder
    private func accessibilityActions(for id: AIProviderID) -> some View {
        let order = store.connectedProviders
        if let index = order.firstIndex(of: id) {
            if index > 0 { Button("Move Earlier") { move(id, to: index - 1) } }
            if index < order.count - 1 { Button("Move Later") { move(id, to: index + 1) } }
        }
        ForEach(TileSize.allCases) { size in
            Button("Make \(size.title)") { setSize(size, for: id) }
        }
        Button("Remove from Page") { hide(id) }
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: 12) {
            if let selected, store.connectedProviders.contains(selected) {
                HStack(spacing: 6) {
                    Image(systemName: selected.symbol)
                        .foregroundStyle(Color(hex: selected.tintHex) ?? .secondary)
                    Text(selected.displayName).fontWeight(.semibold)
                }
                .font(.callout)
                SizePicker(selection: sizeBinding(selected))
                Spacer(minLength: 0)
                Button("Done") { withAnimation(KitMotion.content) { self.selected = nil } }
                    .controlSize(.small)
            } else {
                Label(shown.isEmpty ? "Connect a subscription below to see it here."
                      : "Drag to move a tile. Click it to resize.",
                      systemImage: "hand.draw")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if !layout.looksDefault(with: store.connectedProviders) {
                    Button("Reset") {
                        withAnimation(KitMotion.content) { store.settings.layout = UsageLayout() }
                    }
                    .controlSize(.small)
                }
            }
        }
        .frame(width: NotchPageContext.contentWidth, height: 28)
        .animation(KitMotion.content, value: selected)
    }

    // MARK: Off the page

    /// Subscriptions that aren't on the page: switched off, or on but not connected yet.
    private var offPage: [AIProviderID] {
        AIProviderID.allCases.filter { !store.connectedProviders.contains($0) }
    }

    private var tray: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Not on the page")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            FlowRow(spacing: 6) {
                ForEach(offPage) { id in
                    TrayChip(provider: id, detail: trayDetail(id), isAddable: !store.settings.isEnabled(id)) {
                        withAnimation(KitMotion.content) { _ = store.settings.enabled.insert(id) }
                    }
                }
            }
        }
        .frame(width: NotchPageContext.contentWidth, alignment: .leading)
    }

    private func trayDetail(_ id: AIProviderID) -> String? {
        guard store.settings.isEnabled(id) else { return nil }
        switch store.state(for: id).status {
        case .loading: return "Checking…"
        default: return store.state(for: id).isRefreshing ? "Checking…" : "Set up below"
        }
    }

    // MARK: Changes

    private func sizeBinding(_ id: AIProviderID) -> Binding<TileSize> {
        Binding { layout.size(of: id) } set: { setSize($0, for: id) }
    }

    private func setSize(_ size: TileSize, for id: AIProviderID) {
        withAnimation(KitMotion.content) { store.settings.layout.sizes[id] = size }
    }

    private func move(_ id: AIProviderID, to index: Int) {
        withAnimation(KitMotion.content) { store.settings.layout.move(id, to: index, among: store.connectedProviders) }
    }

    /// Off the page means off: XNotch stops reading it until it's put back.
    private func hide(_ id: AIProviderID) {
        withAnimation(KitMotion.content) {
            if selected == id { selected = nil }
            _ = store.settings.enabled.remove(id)
        }
    }
}

/// The open notch's outline: flat along the top of the screen, rounded at the bottom.
private struct NotchCanvasShape: Shape {
    func path(in rect: CGRect) -> Path {
        Path(UnevenRoundedRectangle(cornerRadii: .init(topLeading: 6, bottomLeading: 22, bottomTrailing: 22, topTrailing: 6),
                                    style: .continuous).path(in: rect).cgPath)
    }
}

/// Four tile shapes to pick from, each drawn as the cells it takes.
private struct SizePicker: View {
    @Binding var selection: TileSize

    var body: some View {
        HStack(spacing: 2) {
            ForEach(TileSize.allCases) { size in
                Button { selection = size } label: {
                    SizeGlyph(size: size, isOn: selection == size)
                        .frame(width: 34, height: 24)
                        .background {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(selection == size ? Color.accentColor.opacity(0.18) : .clear)
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(size.title)
                .accessibilityLabel(size.title)
                .accessibilityAddTraits(selection == size ? .isSelected : [])
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.quaternary.opacity(0.5)))
        .animation(KitMotion.content, value: selection)
    }
}

/// A 2×2 grid with the tile's cells filled in.
private struct SizeGlyph: View {
    let size: TileSize
    let isOn: Bool

    var body: some View {
        let cell: CGFloat = 7, gap: CGFloat = 1.5
        ZStack(alignment: .topLeading) {
            ForEach(0..<4, id: \.self) { index in
                RoundedRectangle(cornerRadius: 1.5).fill(.tertiary.opacity(0.35))
                    .frame(width: cell, height: cell)
                    .offset(x: CGFloat(index % 2) * (cell + gap), y: CGFloat(index / 2) * (cell + gap))
            }
            RoundedRectangle(cornerRadius: 2)
                .fill(isOn ? Color.accentColor : Color.secondary)
                .frame(width: CGFloat(size.columns) * cell + CGFloat(size.columns - 1) * gap,
                       height: CGFloat(size.rows) * cell + CGFloat(size.rows - 1) * gap)
        }
        .frame(width: 2 * cell + gap, height: 2 * cell + gap, alignment: .topLeading)
    }
}

private struct HideButton: View {
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "minus")
                .font(.system(size: 9, weight: .heavy))
                .foregroundStyle(.black.opacity(0.75))
                .frame(width: 18, height: 18)
                .background(Circle().fill(Color(white: hovered ? 1 : 0.82)))
                .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
        }
        .buttonStyle(PressScaleStyle())
        .onHover { hovered = $0 }
        .help("Remove from page")
        .accessibilityLabel("Remove from page")
    }
}

private struct TrayChip: View {
    let provider: AIProviderID
    let detail: String?
    let isAddable: Bool
    let add: () -> Void

    var body: some View {
        Button(action: add) {
            HStack(spacing: 5) {
                Image(systemName: isAddable ? "plus" : provider.symbol)
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(isAddable ? Color.accentColor : Color(hex: provider.tintHex) ?? .secondary)
                Text(provider.displayName).font(.callout)
                if let detail {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(Capsule().fill(.quaternary.opacity(isAddable ? 0.8 : 0.4)))
            .contentShape(Capsule())
        }
        .buttonStyle(PressScaleStyle(scale: 0.95))
        .disabled(!isAddable)
        .help(isAddable ? "Put \(provider.displayName) on the page" : "Connect \(provider.displayName) below")
    }
}

/// Lays chips out in rows, wrapping when a row is full.
private struct FlowRow: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(subviews, width: proposal.width ?? .infinity)
        return CGSize(width: proposal.width ?? rows.map(\.width).max() ?? 0,
                      height: rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(0, rows.count - 1)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(subviews, width: bounds.width) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row { var indices: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> [Row] {
        var rows: [Row] = [Row()]
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            if !rows[rows.count - 1].indices.isEmpty, rows[rows.count - 1].width + spacing + size.width > width {
                rows.append(Row())
            }
            var row = rows[rows.count - 1]
            row.width += (row.indices.isEmpty ? 0 : spacing) + size.width
            row.height = max(row.height, size.height)
            row.indices.append(index)
            rows[rows.count - 1] = row
        }
        return rows
    }
}
