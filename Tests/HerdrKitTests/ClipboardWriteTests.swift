import Foundation
import Testing
@testable import HerdrKit

@Suite struct ClipboardWriteTests {
    @Test func utf8TextIsCopied() {
        #expect(ClipboardWrite.text(from: Data("hello, wörld ✓".utf8)) == "hello, wörld ✓")
    }

    @Test func emptyCopiesAreIgnored() {
        #expect(ClipboardWrite.text(from: Data()) == nil)
    }

    @Test func notUTF8IsIgnored() {
        #expect(ClipboardWrite.text(from: Data([0xff, 0xfe, 0x00, 0xc3])) == nil)
    }

    @Test func theSizeCapIsInclusive() {
        #expect(ClipboardWrite.text(from: Data(repeating: 0x61, count: 8), maximumBytes: 8) == "aaaaaaaa")
        #expect(ClipboardWrite.text(from: Data(repeating: 0x61, count: 9), maximumBytes: 8) == nil)
        #expect(ClipboardWrite.text(from: Data(repeating: 0x61, count: ClipboardWrite.maximumBytes + 1)) == nil)
    }
}
