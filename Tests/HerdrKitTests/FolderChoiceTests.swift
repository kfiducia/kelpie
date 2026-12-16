import Testing
@testable import HerdrKit

/// The New session form's folder choice: which row is marked, and the recent folders it offers.
@Suite struct FolderChoiceTests {
    @Test func sameFolderHoweverTyped() {
        #expect(FolderChoice.same("/Users/k/github/", "/Users/k/github"))
        #expect(FolderChoice.same(" /Users/k/github ", "/Users/k/github"))
        #expect(FolderChoice.same("~", ""))
        #expect(FolderChoice.same("~/", ""))
        #expect(FolderChoice.same("/", "/"), "the root keeps its slash")
        #expect(FolderChoice.same("C:\\code\\", "C:\\code"))
        #expect(FolderChoice.normalized("C:\\") == "C:\\", "a drive's root keeps its separator")
        #expect(FolderChoice.normalized("C:/") == "C:/")
        #expect(!FolderChoice.same("/Users/k", "/Users/k/github"))
    }

    @Test func describesHome() {
        #expect(FolderChoice.describe("") == "the home folder")
        #expect(FolderChoice.describe("~") == "the home folder")
        #expect(FolderChoice.describe("/Users/k/github/") == "/Users/k/github")
    }

    @Test func offersRecentsButNotTheSpacesFolder() {
        let recents = ["/Users/k/github", "/Users/k", "/Users/k/github/", "/tmp"]
        #expect(FolderChoice.offered(recents, spaceFolder: "/Users/k/") == ["/Users/k/github", "/tmp"])
    }

    @Test func remembersCustomFoldersNewestFirst() {
        var r: [String] = []
        r = FolderChoice.remembering("/a/", in: r, spaceFolder: "/s")
        r = FolderChoice.remembering("/b", in: r, spaceFolder: "/s")
        r = FolderChoice.remembering("/a", in: r, spaceFolder: "/s")
        #expect(r == ["/a", "/b"])
    }

    @Test func spaceFolderAndHomeAreNotRemembered() {
        #expect(FolderChoice.remembering("/s/", in: ["/a"], spaceFolder: "/s") == ["/a"])
        #expect(FolderChoice.remembering("~", in: ["/a"], spaceFolder: "/s") == ["/a"])
    }

    @Test func keepsAtMostTheLimit() {
        let r = FolderChoice.remembering("/f", in: ["/a", "/b", "/c"], spaceFolder: "", limit: 3)
        #expect(r == ["/f", "/a", "/b"])
    }
}
