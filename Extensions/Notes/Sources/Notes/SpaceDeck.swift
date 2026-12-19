import AppKit
import SwiftUI
import XNotchKit

/// Per-window navigation. Browsing cards never swaps the editor or changes the
/// library's active space. Only accepting a card can change the window's note.
@MainActor @Observable
final class SpaceDeck {
    typealias Scope = SwitcherModel.Scope
    private unowned let library: NoteLibrary
    private(set) var selection: Scope?
    private var recent: [Scope: UUID] = [:]
    private var filters: [Scope: Filter] = [:]
    private(set) var slot = 0
    private var wheel: CGFloat = 0
    private var lastScroll = -Double.infinity
    private var stepped = false
    var translation: CGFloat = 0
    let dragPrefix = UUID().uuidString + ":"

    struct Filter {
        let scope: Scope
        let query: String
        let selection: Int
    }

    init(library: NoteLibrary) { self.library = library }

    var pages: [Scope] {
        [.all] + library.spaces.filter { $0.parentID == nil }.map { .space($0.id) }
    }

    func page(for scope: Scope) -> Scope {
        guard case .space(let id) = scope, let space = library.space(id) else { return .all }
        return .space(space.parentID ?? id)
    }

    func name(_ scope: Scope) -> String {
        if case .space(let id) = scope, let space = library.space(id) { return space.name }
        return "All Notes"
    }

    func tint(_ scope: Scope) -> Color {
        guard case .space(let id) = scope, id != library.homeSpaceID else { return .clear }
        return name(scope).lowercased() == "prompts" ? .orange : .purple
    }

    func remember(_ note: Note) {
        recent[page(for: .space(note.spaceID))] = note.id
    }

    func begin(note: Note, list: SwitcherModel?) {
        remember(note)
        if let list {
            let key = page(for: list.scope)
            filters[key] = Filter(scope: list.scope, query: list.query, selection: list.selection)
            selection = key
        } else {
            selection = page(for: .space(note.spaceID))
        }
        lastScroll = -.infinity
        translation = 0
    }

    func finish() {
        selection = nil
        translation = 0
    }

    func select(_ page: Scope, direction: Int? = nil) {
        guard pages.contains(page) else { return }
        let delta = direction ?? (page == neighbor(1) ? 1 : -1)
        withAnimation(NoteMotion.reduced ? nil : NoteMotion.content) {
            if page != selection { slot += delta }
            selection = page
            translation = 0
        }
    }

    func neighbor(_ step: Int) -> Scope {
        let order = pages
        let index = order.firstIndex(of: selection ?? .all) ?? 0
        return order[(index + step + order.count) % order.count]
    }

    func step(_ direction: Int) { select(neighbor(direction), direction: direction) }

    func scroll(x: CGFloat, phase: NSEvent.Phase, time: TimeInterval, precise: Bool) {
        if phase == .began || time - lastScroll > 0.22 {
            wheel = 0
            stepped = false
        }
        lastScroll = time
        if phase == .ended || phase == .cancelled {
            lastScroll = -.infinity
            withAnimation(NoteMotion.hover) { translation = 0 }
            return
        }
        guard !stepped, x != 0 else { return }
        wheel += x
        if abs(wheel) >= (precise ? 42 : 1) {
            stepped = true
            step(wheel < 0 ? 1 : -1)
        } else if !phase.isEmpty && !NoteMotion.reduced {
            translation = wheel
        }
    }

    func filter(for key: Scope) -> Filter {
        if let saved = filters[key], page(for: saved.scope) == key { return saved }
        return Filter(scope: key, query: "", selection: 0)
    }

    func apply(_ key: Scope, to model: SwitcherModel) {
        let saved = filter(for: key)
        model.scope = saved.scope
        model.query = saved.query
        model.selection = min(saved.selection, max(0, model.flat.count - 1))
    }

    func notes(_ scope: Scope) -> [Note] {
        let ids: Set<UUID>?
        if case .space(let id) = scope { ids = library.family(of: id) } else { ids = nil }
        return library.notes.filter { ids?.contains($0.spaceID) ?? true }.sorted {
            $0.isPinned != $1.isPinned ? $0.isPinned : $0.modified > $1.modified
        }
    }

    func preview(_ scope: Scope) -> Note? {
        let candidates = notes(scope)
        let preferred = recent[scope]
        return candidates.first { $0.id == preferred }
            ?? candidates.first { !library.isOpen($0) } ?? candidates.first
    }

    func move(_ payload: String, to scope: Scope) -> Bool {
        guard payload.hasPrefix(dragPrefix), let id = UUID(uuidString: String(payload.dropFirst(dragPrefix.count))),
              let note = library.notes.first(where: { $0.id == id }),
              case .space(let target) = scope, let space = library.space(target) else { return false }
        library.move(note, to: space)
        return true
    }
}

struct SpaceDeckView: View {
    let controller: NoteController
    let deck: SpaceDeck
    let list: Bool
    @State private var target: SpaceDeck.Scope?

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width * 0.76
            let height = proxy.size.height - 54
            ZStack {
                ForEach((deck.slot - 1)...(deck.slot + 1), id: \.self) { index in
                    let offset = index - deck.slot
                    let page = deck.neighbor(offset)
                    let center = offset == 0
                    card(page, center: center)
                        .frame(width: width, height: height)
                        .clipShape(RoundedRectangle(cornerRadius: 18))
                        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(
                            target == page ? noteAccent : .white.opacity(0.18), lineWidth: target == page ? 2 : 1))
                        .shadow(color: .black.opacity(0.25), radius: 5, y: 3)
                        .scaleEffect(center ? 1 : 0.94)
                        .rotationEffect(.degrees(Double(offset) * 2))
                        .opacity(center ? 1 : 0.75)
                        .contentShape(Rectangle())
                        .onTapGesture { choose(page) }
                        .dropDestination(for: String.self) { items, _ in
                            deck.move(items.first ?? "", to: page)
                        } isTargeted: { hovering in target = hovering ? page : nil }
                        .offset(x: CGFloat(offset) * (width + 6) + deck.translation)
                }
            }
            .frame(width: proxy.size.width, height: height)
            .clipped()
            .gesture(DragGesture(minimumDistance: 8).onChanged { value in
                if !NoteMotion.reduced { deck.translation = min(90, max(-90, value.translation.width)) }
            }.onEnded { value in
                let x = value.predictedEndTranslation.width
                if abs(x) > 40 { deck.step(x < 0 ? 1 : -1) }
                else { withAnimation(NoteMotion.hover) { deck.translation = 0 } }
            }, including: list ? .subviews : .all)
            pager.frame(height: 36).padding(.horizontal, 4).offset(y: height + 10)
        }
    }

    private func choose(_ page: SpaceDeck.Scope) {
        if page == deck.selection { controller.finishSpaces() } else { deck.select(page) }
    }

    private func card(_ page: SpaceDeck.Scope, center: Bool) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Image(systemName: "rectangle.stack")
                Text(deck.name(page)).fontWeight(.semibold).lineLimit(1)
                Spacer(minLength: 0)
                if center {
                    Button { controller.finishSpaces() } label: { Image(systemName: "return") }
                        .buttonStyle(.plain).help("Open space (Return)")
                }
            }
            .font(.system(size: 13))
            Divider()
            if list || page == .all {
                rows(page)
            } else if let note = deck.preview(page) {
                Text(note.displayTitle).font(.system(size: 16, weight: .semibold)).lineLimit(2)
                Text(String(note.text.prefix(2000)).split(separator: "\n", omittingEmptySubsequences: false)
                    .dropFirst().joined(separator: "\n"))
                    .font(.system(size: 13)).lineSpacing(3).foregroundStyle(.white.opacity(0.82))
            } else {
                Text("New note").foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(.white)
        .background {
            KitGlass(shape: RoundedRectangle(cornerRadius: 18), tint: nil, shade: 0.48)
            deck.tint(page).opacity(0.12)
        }
    }

    private func rows(_ page: SpaceDeck.Scope) -> some View {
        let filter = deck.filter(for: page)
        let words = filter.query.lowercased().split(separator: " ")
        let notes = deck.notes(filter.scope).filter { note in
            words.allSatisfy { note.text.localizedCaseInsensitiveContains(String($0)) }
        }
        return VStack(alignment: .leading, spacing: 0) {
            if filter.scope != page || !filter.query.isEmpty {
                Text([deck.name(filter.scope), filter.query].joined(separator: "  ")).font(.caption).lineLimit(1)
            }
            if notes.isEmpty { Text("No notes here").foregroundStyle(.secondary) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(notes) { note in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(note.displayTitle).font(.system(size: 13, weight: .medium)).lineLimit(1)
                            Text(deck.name(.space(note.spaceID))).font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(6).frame(maxWidth: .infinity, alignment: .leading)
                        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                        .draggable(deck.dragPrefix + note.id.uuidString)
                    }
                }
            }
        }
    }

    private var pager: some View {
        GeometryReader { proxy in
            ScrollViewReader { reader in
                HStack(spacing: 2) {
                    arrow(-1)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 2) {
                            ForEach(deck.pages, id: \.self) { page in
                                Button { choose(page) } label: {
                                    Text(page == .all ? "All" : deck.name(page))
                                        .font(.system(size: 12, weight: .medium)).lineLimit(1)
                                        .padding(.horizontal, 9).frame(height: 28)
                                        .background(.white.opacity(deck.selection == page ? 0.17 : 0), in: Capsule())
                                }
                                .id(page)
                                .dropDestination(for: String.self) { items, _ in deck.move(items.first ?? "", to: page) }
                            }
                        }.frame(minWidth: max(0, proxy.size.width - 62)).frame(height: 36)
                    }
                    .defaultScrollAnchor(.center)
                    arrow(1)
                }
                .buttonStyle(.plain).foregroundStyle(.white)
                .padding(.horizontal, 5)
                .background(KitGlass(shape: Capsule(), tint: nil, shade: 0.5))
                .onChange(of: deck.selection, initial: true) { _, page in
                    if let page { reader.scrollTo(page, anchor: .center) }
                }
            }
        }
    }

    private func arrow(_ step: Int) -> some View {
        Button { deck.step(step) } label: {
            Image(systemName: step < 0 ? "chevron.left" : "chevron.right")
                .font(.system(size: 11, weight: .semibold)).frame(width: 24, height: 28)
        }
    }
}
