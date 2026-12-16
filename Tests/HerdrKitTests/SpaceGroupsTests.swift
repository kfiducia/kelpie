import Testing
@testable import HerdrKit

@Suite struct SpaceGroupsTests {
    struct Agent: Sendable, Equatable { var name: String; var machine: String; var space: String? }

    func group(_ agents: [Agent], _ spaces: [String: [Launch.Space]]) -> [(String?, [String])] {
        SpaceGroups.group(agents, space: { ($0.machine, $0.space) }, spaces: spaces).map { ($0.title, $0.items.map(\.name)) }
    }

    let spaces: [String: [Launch.Space]] = [
        "studio": [Launch.Space(id: "s1", name: "atlas", folder: "~/github/atlas", tabs: 2),
                   Launch.Space(id: "s2", name: "", folder: "~/github/herdr-mobile", tabs: 1)],
        "sixteen": [Launch.Space(id: "x9", name: "atlas", folder: "~/code/atlas", tabs: 1)],
    ]

    @Test func agentsGroupBySpaceNamedFromTheLayout() {
        let out = group([
            Agent(name: "a", machine: "studio", space: "s2"),
            Agent(name: "b", machine: "studio", space: "s1"),
            Agent(name: "c", machine: "studio", space: nil),
            Agent(name: "d", machine: "studio", space: "s1"),
        ], spaces)
        #expect(out.map(\.0) == ["atlas", "herdr-mobile", nil])
        #expect(out.map(\.1) == [["b", "d"], ["a"], ["c"]])
    }

    @Test func aRepeatedNameSaysWhichMachine() {
        let out = group([Agent(name: "a", machine: "studio", space: "s1"), Agent(name: "b", machine: "sixteen", space: "x9")], spaces)
        #expect(Set(out.compactMap(\.0)) == ["atlas · studio", "atlas · sixteen"])
    }

    @Test func anIdThatCantBePinnedNeverMixesMachines() {
        // studio's layout isn't loaded and two other machines both have "s1": each agent stays
        // with its own machine, titled by the id.
        let both: [String: [Launch.Space]] = ["a": [Launch.Space(id: "s1", name: "x", folder: "", tabs: 1)],
                                              "b": [Launch.Space(id: "s1", name: "y", folder: "", tabs: 1)]]
        let groups = SpaceGroups.group([Agent(name: "p", machine: "studio", space: "s1"), Agent(name: "q", machine: "m2air", space: "s1")],
                                       space: { ($0.machine, $0.space) }, spaces: both)
        #expect(groups.count == 2)
        #expect(Set(groups.map(\.key)) == ["studio|s1", "m2air|s1"])
    }

    @Test func aBorrowedPaneIsPlacedByItsHome() {
        #expect(SpaceGroups.spaceID(["herdr.space": "s1"]) == "s1")
        #expect(SpaceGroups.spaceID(["herdr.space": "", "herdr.home": "0d71/s2/t3"]) == "s2")
        #expect(SpaceGroups.spaceID(["herdr.home": "junk"]) == nil)
        #expect(SpaceGroups.spaceID([:]) == nil)
    }

    @Test func aSpaceOnAnotherMachineOrUnknownStillGroups() {
        // Seen through sixteen, but the tab is in studio's space (mixed-machine spaces).
        let out = group([Agent(name: "a", machine: "sixteen", space: "s1"), Agent(name: "b", machine: "m2air", space: "zz")], spaces)
        #expect(out.map(\.0) == ["atlas", "zz"])
    }
}
