import SwiftUI

/// What a dropdown (`ChoiceRow`, `PillMenu`) opens: its choices in sections, the current one ticked,
/// and a search field once the list is long (the languages, ~25 of them). A language also shows
/// its name in the UI's language, so "bengali" finds বাংলা. Return picks the first match.
struct ChoicePopover: View {
    let sections: [(header: String?, options: [ChoiceOption])]
    /// The title shown on the closed dropdown: the option with it gets the tick.
    let current: String
    let onPick: (String) -> Void

    @State private var query: String

    /// Off for `choiceRender`: an image renderer draws no scroll view.
    var scrolls = true

    init(sections: [(header: String?, options: [ChoiceOption])], current: String, query: String = "",
         scrolls: Bool = true, onPick: @escaping (String) -> Void) {
        self.sections = sections; self.current = current; self.onPick = onPick; self.scrolls = scrolls
        _query = State(initialValue: query)
    }
    @State private var hovered: String?
    @FocusState private var searching: Bool

    /// Short lists are read at a glance; a field would only be in the way.
    private var searchable: Bool { sections.reduce(0) { $0 + $1.options.count } > 8 }

    private var shown: [(header: String?, options: [ChoiceOption])] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return sections }
        return sections.map { s in
            (s.header, s.options.filter { o in
                // From the start of a word: "hin" is Hindi, not the middle of "Chinese".
                ([o.title, o.id, Self.subtitle(o) ?? ""] + Self.aliases(o)).contains { field in
                    field.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains {
                        $0.range(of: q, options: [.caseInsensitive, .diacriticInsensitive, .anchored]) != nil
                    }
                }
            })
        }.filter { !$0.options.isEmpty }
    }

    var body: some View {
        VStack(spacing: 0) {
            if searchable {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Palette.tertiary)
                    TextField(L("搜索"), text: $query)
                        .textFieldStyle(.plain).font(.system(size: 13))
                        .focused($searching)
                        .onSubmit { if let first = shown.first?.options.first { onPick(first.id) } }
                    if !query.isEmpty {
                        Button { query = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(Palette.tertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10).frame(height: 32)
                .background(RoundedRectangle(cornerRadius: 8).fill(Palette.ground))
                .padding(10)
                Divider()
            }
            if scrolls {
                ScrollView { list }.frame(maxHeight: 340)
            } else {
                list
            }
        }
        .frame(width: 280)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { if searchable { searching = true } }
    }

    private var list: some View {
                VStack(alignment: .leading, spacing: 0) {
                    if shown.isEmpty {
                        Text("没有找到").font(.system(size: 12)).foregroundStyle(Palette.tertiary)
                            .frame(maxWidth: .infinity).padding(.vertical, 18)
                    }
                    ForEach(shown.indices, id: \.self) { i in
                        if i > 0 { Divider().padding(.vertical, 4) }
                        if let header = shown[i].header {
                            Text(header).font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.tertiary)
                                .padding(.horizontal, 10).padding(.top, 4).padding(.bottom, 2)
                        }
                        ForEach(shown[i].options, id: \.id) { row($0) }
                    }
                }
                .padding(6)
    }

    private func row(_ o: ChoiceOption) -> some View {
        let on = o.title == current
        return Button { onPick(o.id) } label: {
            HStack(spacing: 8) {
                Image(systemName: "checkmark").font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Palette.accent).opacity(on ? 1 : 0)
                Text(o.title).font(.system(size: 13, weight: on ? .semibold : .regular))
                    .foregroundStyle(Palette.ink).lineLimit(1)
                Spacer(minLength: 8)
                if let sub = Self.subtitle(o) {
                    Text(sub).font(.system(size: 11)).foregroundStyle(Palette.tertiary).lineLimit(1)
                }
            }
            .padding(.horizontal, 8).frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 6).fill(hovered == o.id ? Palette.ground : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 ? o.id : (hovered == o.id ? nil : hovered) }
    }

    /// A language's name in the UI's language when the title is the language's own ("বাংলা" →
    /// "Bangla"); nil for anything that isn't a language id, or already reads the same.
    /// Other names people search a language by: its English name, and the common ones macOS doesn't
    /// use ("Bengali" where it says "Bangla").
    static func aliases(_ o: ChoiceOption) -> [String] {
        guard o.id.count <= 10, let code = Locale(identifier: o.id).language.languageCode?.identifier,
              isoCodes.contains(code) else { return [] }
        let english = Locale(identifier: "en").localizedString(forLanguageCode: code)
        let common: [String: String] = ["bn": "Bengali", "zh": "Mandarin", "yue": "Cantonese",
                                        "or": "Oriya", "pa": "Panjabi", "fa": "Farsi"]
        return [english, common[code]].compactMap { $0 }
    }

    private static let isoCodes = Set(Locale.LanguageCode.isoLanguageCodes.map(\.identifier))

    static func subtitle(_ o: ChoiceOption) -> String? {
        guard o.id.count <= 10,
              let code = Locale(identifier: o.id).language.languageCode?.identifier,
              isoCodes.contains(code),
              let name = Locale.current.localizedString(forLanguageCode: code),
              name.caseInsensitiveCompare(o.title) != .orderedSame,
              !o.title.localizedCaseInsensitiveContains(name) else { return nil }
        return name
    }
}
