import Testing
@testable import HerdrKit

@Suite struct InboxSortTests {
    private func agent(_ address: String, _ ms: UInt64?, name: String? = nil, _ attention: Attention = .idle) -> AttentionItem {
        AttentionItem(terminal: Terminal(address: address, name: name, statusMs: ms), attention: attention)
    }

    private func ids(_ sort: InboxSort, _ items: [AttentionItem]) -> [String] {
        items.sorted(by: sort.precedes).map(\.id)
    }

    @Test func byTimeWithUnknownTimesLast() {
        let items = [agent("a", 100), agent("b", nil), agent("c", 300), agent("d", 0), agent("e", 200)]
        #expect(ids(.newest, items) == ["c", "e", "a", "b", "d"])
        #expect(ids(.oldest, items) == ["a", "e", "c", "b", "d"])
    }

    @Test func equalTimesKeepOneOrder() {
        let items = [agent("b", 100), agent("a", 100)]
        #expect(ids(.newest, items) == ["a", "b"])
        #expect(ids(.oldest, items) == ["a", "b"])
    }

    @Test func byNameIgnoresCaseAndReadsNumbers() {
        let items = [agent("1", 1, name: "task 10"), agent("2", 2, name: "Task 9"), agent("3", 3, name: "alpha"), agent("0", 4, name: "alpha")]
        #expect(ids(.name, items) == ["0", "3", "2", "1"])
    }

    @Test func urgencyGoesBeforeTheSortInAMixedSection() {
        let items = [agent("idle", 900), agent("old", 100, .doneUnseen), agent("new", 200, .doneUnseen), agent("error", 50, .error)]
        #expect(items.sorted(by: InboxSort.newest.precedesByUrgency).map(\.id) == ["error", "new", "old", "idle"])
    }

    /// The stored setting: renaming a case would reset it.
    @Test func storedValuesStay() {
        #expect(InboxSort.allCases.map(\.rawValue) == ["newest", "oldest", "name"])
    }
}
