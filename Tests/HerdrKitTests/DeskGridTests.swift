import Foundation
import Testing
@testable import HerdrKit

@Suite struct DeskGridTests {
    @Test func typingSaysTheDesksSizeOnlyAfterItChanged() {
        var grid = DeskGrid(cols: 200, rows: 50)
        // Attached at the desk's size: nothing to say before the first key.
        let said = grid.resizeBeforeTyping()
        #expect(said == nil)
        let followed = grid.follow(cols: 180, rows: 48)
        #expect(followed)
        let first = grid.resizeBeforeTyping()
        #expect(first?.cols == 180 && first?.rows == 48)
        // Said once; the next key goes straight through.
        let again = grid.resizeBeforeTyping()
        #expect(again == nil)
    }

    @Test func aResizeBackAndForthBeforeTypingSaysNothing() {
        var grid = DeskGrid(cols: 120, rows: 40)
        grid.follow(cols: 100, rows: 30)
        grid.follow(cols: 120, rows: 40)
        let said = grid.resizeBeforeTyping()
        #expect(said == nil)
    }

    @Test func followIgnoresTheSameSizeAndNonsense() {
        var grid = DeskGrid(cols: 80, rows: 24)
        let same = grid.follow(cols: 80, rows: 24)
        let noCols = grid.follow(cols: 0, rows: 24)
        let noRows = grid.follow(cols: 80, rows: 0)
        #expect(!same && !noCols && !noRows)
        #expect(grid.cols == 80 && grid.rows == 24)
    }

    @Test func theFrameHoldsTheWholeGridWithRoomForRounding() {
        let grid = DeskGrid(cols: 200, rows: 50)
        let frame = grid.frame(cellWidth: 8.4, cellHeight: 17)
        // SwiftTerm floors frame / cell: exactly the grid, never one short.
        #expect(Int(frame.width / 8.4) == 200)
        #expect(Int(frame.height / 17) == 50)
        // A cell metric a hair larger than ours still gives the same grid.
        #expect(Int(frame.width / 8.41) == 200)
    }

    @Test func startsAtTheLargestSizeWhereEveryRowFits() {
        // Line height grows with the size, as a font's does.
        let line: (Double) -> Double = { $0 * 1.2 }
        // 50 rows in 600 pt: 12 pt lines, a 10 pt font.
        #expect(DeskGrid.fittedFontSize(rows: 50, height: 600, preferred: 14, minimum: 9, lineHeight: line) == 10)
        // 60 rows would need 8.3 pt: never below the floor.
        #expect(DeskGrid.fittedFontSize(rows: 60, height: 600, preferred: 14, minimum: 9, lineHeight: line) == 9)
        // 30 rows in 600 pt: 20 pt lines fit up to 16 pt; capped at the preferred 14.
        #expect(DeskGrid.fittedFontSize(rows: 30, height: 600, preferred: 14, minimum: 9, lineHeight: line) == 14)
        // 40 rows in 600 pt: 15 pt lines, so 12.
        #expect(DeskGrid.fittedFontSize(rows: 40, height: 600, preferred: 14, minimum: 9, lineHeight: line) == 12)
    }

    @Test func revealScrollsAsLittleAsItCan() {
        // Already showing: stays put.
        #expect(DeskGrid.reveal(cursor: 100...108, offset: 50, visible: 300, content: 1600) == 50)
        // Off to the right: just enough to show its end.
        #expect(DeskGrid.reveal(cursor: 900...908, offset: 0, visible: 300, content: 1600) == 608)
        // Off to the left: back to its start.
        #expect(DeskGrid.reveal(cursor: 16...24, offset: 400, visible: 300, content: 1600) == 16)
        // Never past either end.
        #expect(DeskGrid.reveal(cursor: 1590...1600, offset: 0, visible: 300, content: 1600) == 1300)
        #expect(DeskGrid.reveal(cursor: 0...8, offset: 0, visible: 300, content: 200) == 0)
    }
}

@Suite struct ResizeNoticeTests {
    @Test func aResizeFrameFromTheCoreReadsAsColsAndRows() {
        let payload = FramedClient.le16(212) + FramedClient.le16(57)
        let size = FramedClient.size(payload)
        #expect(size?.cols == 212 && size?.rows == 57)
        #expect(FramedClient.size(Data([1, 0, 2])) == nil)
        #expect(FramedClient.size(FramedClient.le16(0) + FramedClient.le16(57)) == nil)
    }
}

@Suite struct DeskGridCoreSupportTests {
    func hello(_ features: [String], version: String?) -> Hello {
        Hello(core: .init(id: "a", name: "studio"), generation: 1, features: features,
              methods: ["hello", "terminal.attach"], version: version)
    }

    @Test func aCoreThatTellsObserversOfResizesCanKeepTheDesksSize() {
        #expect(DeskGrid.coreSupports(hello(["framed", "attach", "resize_notifications"], version: "0.1.23")))
        // No version said: the feature is enough (it came with `resumed`).
        #expect(DeskGrid.coreSupports(hello(["attach", "resize_notifications"], version: nil)))
        #expect(DeskGrid.coreSupports(hello(["attach", "resize_notifications"], version: "0.1.17-dev")))
    }

    @Test func otherwiseThePhoneShowsItsOwnSize() {
        #expect(!DeskGrid.coreSupports(nil))
        #expect(!DeskGrid.coreSupports(hello(["framed", "attach"], version: "0.1.23")))
        #expect(!DeskGrid.coreSupports(hello(["attach", "resize_notifications"], version: "0.1.16")))
        #expect(!DeskGrid.coreSupports(hello(["resize_notifications"], version: "0.1.23")))
    }

    @Test func versionsReadAsNumbers() {
        #expect(DeskGrid.versionNumbers("0.1.23") == [0, 1, 23])
        #expect(DeskGrid.versionNumbers("1.2.3+build") == [1, 2, 3])
        #expect(DeskGrid.versionNumbers("nightly") == nil)
    }
}
