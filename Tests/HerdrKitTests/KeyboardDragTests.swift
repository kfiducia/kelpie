import Testing
@testable import HerdrKit

@Suite struct KeyboardDragTests {
    @Test func aDragDownIntoTheKeyboardPutsItAway() {
        #expect(KeyboardDrag.dismisses(startY: 200, fingerY: 500, keyboardTop: 505, movingDown: true))
        #expect(KeyboardDrag.dismisses(startY: 200, fingerY: 520, keyboardTop: 505, movingDown: true))
    }

    @Test func scrollingAboveItOrUpwardsLeavesItUp() {
        // Still in the terminal: just scrolling.
        #expect(!KeyboardDrag.dismisses(startY: 200, fingerY: 400, keyboardTop: 505, movingDown: true))
        // Going back up from the keyboard's edge.
        #expect(!KeyboardDrag.dismisses(startY: 200, fingerY: 510, keyboardTop: 505, movingDown: false))
        // No keyboard up.
        #expect(!KeyboardDrag.dismisses(startY: 200, fingerY: 800, keyboardTop: nil, movingDown: true))
        // A nudge that began at the prompt line, right above the keyboard.
        #expect(!KeyboardDrag.dismisses(startY: 498, fingerY: 510, keyboardTop: 505, movingDown: true))
    }

    @Test func onlyADockedOnScreenKeyboardCounts() {
        let screen = (maxY: 844.0, width: 390.0)
        // iPhone keyboard with its bar.
        #expect(KeyboardDrag.dockedTop(frame: (minY: 480, maxY: 844, width: 390, height: 364), screen: screen) == 480)
        // iPad hardware keyboard: only the bar shows.
        #expect(KeyboardDrag.dockedTop(frame: (minY: 789, maxY: 844, width: 390, height: 55), screen: screen) == nil)
        // Floating keyboard: narrow and off the bottom edge.
        #expect(KeyboardDrag.dockedTop(frame: (minY: 300, maxY: 560, width: 320, height: 260), screen: screen) == nil)
        // Going away: below the screen.
        #expect(KeyboardDrag.dockedTop(frame: (minY: 844, maxY: 1208, width: 390, height: 364), screen: screen) == nil)
    }
}
