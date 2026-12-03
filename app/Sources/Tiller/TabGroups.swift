import AppKit

/// Tabs an agent or the `tiller` CLI opened for one task, shown together
/// under a title in the tab strip and the sidebar. A panel chat's tabs share
/// its group across turns, `--group` or `group` names one, and the rest go
/// to the window's shared Agent group. Tabs their pages open join them. A
/// group lives in one profile's window and is gone with its last tab.
@MainActor
final class TabGroup {
    /// `chat:<id>`, `label:<name>` or `agent`.
    let key: String
    var title: String
    /// Which of `TabGroup.colors`.
    let color: Int

    init(key: String, title: String, color: Int) {
        self.key = key
        self.title = title
        self.color = color
    }

    var nsColor: NSColor { Self.colors[color % Self.colors.count] }
    /// The chat whose tabs these are, for a panel chat's group.
    var chat: String? { key.hasPrefix("chat:") ? String(key.dropFirst(5)) : nil }

    static let colors: [NSColor] = [.systemBlue, .systemPurple, .systemOrange, .systemGreen, .systemPink, .systemTeal, .systemYellow]
    static let sharedKey = "agent"
    static let sharedTitle = "Agent"

    /// The group a request opens its tab in: the label it names, else its
    /// chat's, else the shared one. Labels match whatever their case.
    static func key(label: String?, chat: String?) -> String {
        if let label = label?.trimmingCharacters(in: .whitespaces), !label.isEmpty { return "label:" + label.lowercased() }
        if let chat, !chat.isEmpty { return "chat:" + chat }
        return sharedKey
    }

    /// Where a new tab of group `key` goes among tabs in groups `groups`:
    /// after the group's last tab, else at the end.
    static func insertionIndex(in groups: [String?], for key: String) -> Int {
        groups.lastIndex(of: key).map { $0 + 1 } ?? groups.count
    }

    /// The first color no other group in the window has, else one that
    /// comes round again.
    static func freeColor(used: [Int]) -> Int {
        (0..<colors.count).first { !used.contains($0) } ?? used.count % colors.count
    }

    /// Whether a tab a page opened, by a link or `window.open`, stays behind
    /// the selected one. A page behind the selected one, as an agent works
    /// in, can't have been clicked by the user, so its tabs never take the
    /// front; the selected page gets what it asked for.
    static func opensInBackground(requested background: Bool, openerSelected: Bool) -> Bool {
        background || !openerSelected
    }
}
