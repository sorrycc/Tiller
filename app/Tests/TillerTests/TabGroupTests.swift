import Foundation
import Testing
@testable import Tiller

@MainActor
struct TabGroupTests {
    @Test func aLabelWinsOverTheChatThenTheSharedGroup() {
        #expect(TabGroup.key(label: "Docs", chat: "c1") == "label:docs")
        #expect(TabGroup.key(label: " docs ", chat: nil) == "label:docs")
        #expect(TabGroup.key(label: nil, chat: "c1") == "chat:c1")
        #expect(TabGroup.key(label: "  ", chat: "c1") == "chat:c1")
        #expect(TabGroup.key(label: nil, chat: nil) == TabGroup.sharedKey)
        #expect(TabGroup.key(label: nil, chat: "") == TabGroup.sharedKey)
    }

    @Test func chatsAndLabelsGetGroupsOfTheirOwn() {
        #expect(TabGroup.key(label: nil, chat: "c1") != TabGroup.key(label: nil, chat: "c2"))
        #expect(TabGroup.key(label: "a", chat: nil) != TabGroup.key(label: "b", chat: nil))
        #expect(TabGroup(key: "chat:c1", title: "t", color: 0).chat == "c1")
        #expect(TabGroup(key: "label:a", title: "a", color: 0).chat == nil)
    }

    @Test func aGroupsNewTabGoesAfterItsLastTab() {
        let groups: [String?] = [nil, "chat:a", "chat:a", nil, "label:b"]
        #expect(TabGroup.insertionIndex(in: groups, for: "chat:a") == 3)
        #expect(TabGroup.insertionIndex(in: groups, for: "label:b") == 5)
        // A new group starts at the end.
        #expect(TabGroup.insertionIndex(in: groups, for: "agent") == 5)
        #expect(TabGroup.insertionIndex(in: [], for: "agent") == 0)
    }

    @Test func groupsTakeColorsNoOtherGroupHas() {
        #expect(TabGroup.freeColor(used: []) == 0)
        #expect(TabGroup.freeColor(used: [0, 2]) == 1)
        let all = Array(0..<TabGroup.colors.count)
        #expect(all.contains(TabGroup.freeColor(used: all)))
    }

    @Test func tabsAPageBehindTheSelectedOneOpensStayBehind() {
        // An agent's page, out of sight, opening a target=_blank link or a window.open.
        #expect(TabGroup.opensInBackground(requested: false, openerSelected: false))
        // The selected page, which the user clicked, gets what it asked for.
        #expect(!TabGroup.opensInBackground(requested: false, openerSelected: true))
        #expect(TabGroup.opensInBackground(requested: true, openerSelected: true))
    }

    @Test func savedTabsFromBeforeGroupsStillLoad() throws {
        let old = #"{"url":"https://a.com","title":"A"}"#
        let tab = try JSONDecoder().decode(SessionStore.SavedTab.self, from: Data(old.utf8))
        #expect(tab.url == "https://a.com" && tab.group == nil)
        let grouped = SessionStore.SavedTab(url: "https://b.com", title: "B", group: "label:x", groupTitle: "X", groupColor: 2)
        let back = try JSONDecoder().decode(SessionStore.SavedTab.self, from: JSONEncoder().encode(grouped))
        #expect(back == grouped)
    }
}
