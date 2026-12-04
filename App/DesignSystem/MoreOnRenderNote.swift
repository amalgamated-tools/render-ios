import SwiftUI

/// Says a list stopped before the end of what Render holds, so a short list never passes for the
/// whole collection. Lists are read up to a limit (see `CursorPaginator.collect(limit:)`) so a
/// runaway collection can't page forever; past it, this note is the only sign there's more.
struct MoreOnRenderNote: View {
    /// Where the list stopped.
    let limit: Int
    /// What the list holds, plural: "services", "services and env groups".
    let noun: String
    /// A further sentence, for a screen that can't do something because of the missing items.
    var detail: String?
    /// False when the list can't tell a full last page from more items, as with a list Render
    /// won't page past. The note then says Render may have more, rather than that it does.
    var isCertain = true

    var body: some View {
        Label {
            Text(["Showing only the first \(limit.formatted()) \(noun).", more, detail]
                .compactMap(\.self).joined(separator: " "))
        } icon: {
            Image(systemName: "info.circle")
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .accessibilityIdentifier("moreOnRenderNote")
    }

    private var more: String {
        isCertain ? "Render has more, which the app doesn't list." : "Render may have more, which the app can't list."
    }
}

extension MoreOnRenderNote {
    /// One note for a screen built from several lists, naming those that stopped early. Nil when
    /// none did.
    init?(limit: Int, truncated nouns: [String]) {
        guard !nouns.isEmpty else { return nil }
        self.init(limit: limit, noun: ListFormatter.localizedString(byJoining: nouns))
    }
}
