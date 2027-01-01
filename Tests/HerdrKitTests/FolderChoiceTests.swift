import Testing
@testable import HerdrKit

/// The New session form's folder choice: which row is marked, and the folders it offers.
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

    // MARK: - Home

    @Test func theMachinesHomeIsHome() {
        let home = "/Users/k"
        #expect(FolderChoice.isHome("/Users/k", home: home))
        #expect(FolderChoice.isHome("/Users/k/", home: home))
        #expect(FolderChoice.isHome("~", home: home))
        #expect(FolderChoice.isHome("~/", home: home))
        #expect(FolderChoice.isHome("", home: home))
        #expect(FolderChoice.same("/Users/k", "~", home: home))
        #expect(!FolderChoice.isHome("/Users/kfoo", home: home), "a folder that only starts like home")
        #expect(!FolderChoice.isHome("/Users", home: home))
        #expect(!FolderChoice.isHome("/Users/k", home: ""), "home unknown: only ~ is home")
    }

    @Test func aFolderInHomeIsTheSameAsItsTildeForm() {
        let home = "/Users/k/"
        #expect(FolderChoice.same("/Users/k/code", "~/code", home: home))
        #expect(FolderChoice.normalized("/Users/k/code/", home: home) == "~/code")
        #expect(FolderChoice.abbreviated("/Users/k/code/herdr", home: home) == "~/code/herdr")
        #expect(FolderChoice.abbreviated("/Users/k", home: home) == "~")
        #expect(FolderChoice.abbreviated("/opt/x", home: home) == "/opt/x")
    }

    @Test func windowsHome() {
        let home = "C:\\Users\\K"
        #expect(FolderChoice.isHome("C:\\Users\\K\\", home: home))
        #expect(FolderChoice.isHome("c:\\users\\k", home: home), "Windows paths ignore case")
        #expect(FolderChoice.same("C:\\Users\\K\\code", "~\\code", home: home))
        #expect(FolderChoice.same("C:\\Users\\K\\code", "~/code", home: home))
        #expect(!FolderChoice.isHome("C:\\Users\\Kate", home: home))
        #expect(FolderChoice.normalized("D:\\work", home: home) == "D:\\work")
        #expect(FolderChoice.title("C:\\Users\\K\\code\\app", home: home) == "app")
        #expect(FolderChoice.example(home: home) == "C:\\Users\\K\\code")
        #expect(FolderChoice.example(home: "/Users/k") == "~/code/project")
    }

    @Test func caseMattersOnUnix() {
        #expect(!FolderChoice.isHome("/users/k", home: "/Users/k"))
    }

    @Test func describesHome() {
        #expect(FolderChoice.describe("") == "the home folder")
        #expect(FolderChoice.describe("~") == "the home folder")
        #expect(FolderChoice.describe("/Users/k", home: "/Users/k") == "the home folder")
        #expect(FolderChoice.describe("/Users/k/github/") == "/Users/k/github")
        #expect(FolderChoice.describe("/Users/k/github/", home: "/Users/k") == "~/github")
    }

    @Test func titles() {
        #expect(FolderChoice.title("/Users/k/code/herdr/") == "herdr")
        #expect(FolderChoice.title("~/code") == "code")
        #expect(FolderChoice.title("/Users/k", home: "/Users/k") == "Home")
        #expect(FolderChoice.title("/") == "/")
    }

    @Test func learnsHomeFromTheProbe() {
        #expect(FolderChoice.homeProbe(.unix) == "printf %s \"$HOME\"")
        #expect(FolderChoice.homeProbe(.windows) == "echo %USERPROFILE%")
        #expect(FolderChoice.home(probeOutput: "/Users/k") == "/Users/k")
        #expect(FolderChoice.home(probeOutput: "C:\\Users\\k\r\n") == "C:\\Users\\k")
        #expect(FolderChoice.home(probeOutput: "") == nil)
        #expect(FolderChoice.home(probeOutput: "%USERPROFILE%\r\n") == nil, "unset on Windows")
        #expect(FolderChoice.home(probeOutput: "relative") == nil)
        #expect(FolderChoice.home(probeOutput: "/") == nil, "root is no home to compare against")
    }

    // MARK: - Offered folders

    @Test func machineFoldersLiveFirstThenMostRecent() {
        let terminals = [
            Terminal(address: "t1", cwd: "/old", state: "finished", statusMs: 900),
            Terminal(address: "t2", cwd: "/live-older", statusMs: 100),
            Terminal(address: "t3", cwd: "/live-newer", statusMs: 500),
            Terminal(address: "t4", cwd: "/finished-newest", state: "finished", statusMs: 1000),
            Terminal(address: "t10", cwd: "/live-no-status"),
            Terminal(address: "t9", cwd: "/live-no-status-older"),
            Terminal(address: "t5", cwd: "/"),
            Terminal(address: "mini/t1", cwd: "/elsewhere"),
        ]
        #expect(FolderChoice.machineFolders(terminals) == [
            "/live-newer", "/live-older", "/live-no-status", "/live-no-status-older",
            "/finished-newest", "/old",
        ])
        #expect(FolderChoice.machineFolders(terminals, on: "mini") == ["/elsewhere"],
                "a machine reached through the core: only its own terminals")
    }

    @Test func offersMachineFoldersThenTypedWithoutHomeOrTheSpacesFolder() {
        let home = "/Users/k"
        let machine = ["/Users/k/code/a", "/Users/k", "/Users/k/code/a/", "/Users/k/space", "/tmp"]
        let typed = ["~/code/a", "/opt/b", "~"]
        #expect(FolderChoice.offered(machine, typed: typed, spaceFolder: "~/space", home: home)
                == ["/Users/k/code/a", "/tmp", "/opt/b"])
    }

    @Test func offersTypedRecentsButNotTheSpacesFolder() {
        let recents = ["/Users/k/github", "/Users/k", "/Users/k/github/", "/tmp"]
        #expect(FolderChoice.offered(typed: recents, spaceFolder: "/Users/k/") == ["/Users/k/github", "/tmp"])
    }

    @Test func offersAtMostTheLimit() {
        let machine = (1...10).map { "/m\($0)" }
        let offered = FolderChoice.offered(machine, typed: ["/t"], spaceFolder: "")
        #expect(offered.count == 8)
        #expect(offered.first == "/m1")
    }

    @Test func typedFoldersKeepTheirPlaceOnABusyMachine() {
        let machine = (1...12).map { "/m\($0)" }
        let typed = ["/t1", "/t2", "/t3", "/t4"]
        let offered = FolderChoice.offered(machine, typed: typed, spaceFolder: "")
        #expect(offered == ["/m1", "/m2", "/m3", "/m4", "/m5", "/t1", "/t2", "/t3"],
                "the newest three typed always show; the machine's fill the rest")
    }

    @Test func aTypedFolderTheMachineIsInToo() {
        let typed = ["/t1", "/t2", "/t3"]
        // In the machine's share: it shows there, once, and frees a place for another machine folder.
        let near = FolderChoice.offered(["/m1", "/t2"] + (3...12).map { "/m\($0)" }, typed: typed, spaceFolder: "")
        #expect(near == ["/m1", "/t2", "/m3", "/m4", "/m5", "/m6", "/t1", "/t3"])
        // Past the machine's share: it still shows, with the typed ones.
        let far = FolderChoice.offered((1...10).map { "/m\($0)" } + ["/t2"], typed: typed, spaceFolder: "")
        #expect(far == ["/m1", "/m2", "/m3", "/m4", "/m5", "/t1", "/t2", "/t3"])
    }

    @Test func fewTypedFoldersLeaveTheRestToTheMachine() {
        let offered = FolderChoice.offered((1...12).map { "/m\($0)" }, typed: ["/t"], spaceFolder: "")
        #expect(offered == (1...7).map { "/m\($0)" } + ["/t"])
    }

    @Test func offersWindowsFolders() {
        let home = "C:\\Users\\k"
        let offered = FolderChoice.offered(["C:\\Users\\k\\code\\", "C:\\Users\\k", "D:\\"],
                                           typed: ["~\\code"], spaceFolder: "", home: home)
        #expect(offered == ["C:\\Users\\k\\code", "D:\\"])
    }

    // MARK: - Remembering typed folders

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
        #expect(FolderChoice.remembering("/Users/k/", in: ["/a"], spaceFolder: "/s", home: "/Users/k") == ["/a"])
    }

    @Test func remembersAFolderInHomeOnceHoweverTyped() {
        let r = FolderChoice.remembering("/Users/k/code", in: ["~/code", "/a"], spaceFolder: "", home: "/Users/k")
        #expect(r == ["/Users/k/code", "/a"])
    }

    @Test func keepsAtMostTheLimit() {
        let r = FolderChoice.remembering("/f", in: ["/a", "/b", "/c"], spaceFolder: "", limit: 3)
        #expect(r == ["/f", "/a", "/b"])
    }
}
