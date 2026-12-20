import Foundation
import Testing
@testable import Reprise

@MainActor struct LibraryPathTests {
    @Test func expandsHomeDirectory() {
        #expect(LibraryPath.resolve("~")?.path == NSHomeDirectory())
        #expect(LibraryPath.resolve("~/Movies/Reprise")?.path == NSHomeDirectory() + "/Movies/Reprise")
        #expect(LibraryPath.display(RecordingStore.defaultRoot) == "~/Movies/Reprise")
    }

    @Test(arguments: ["", " \t\n", "Movies/Reprise", "./Reprise", "file:///tmp/Reprise", "/tmp/\0Reprise"])
    func rejectsInvalidPaths(_ path: String) {
        #expect(LibraryPath.resolve(path) == nil)
    }

    @Test func trimsWhitespaceAroundThePath() {
        #expect(LibraryPath.resolve(" \t/Volumes/My Disk/Reprise\n ")?.path == "/Volumes/My Disk/Reprise")
    }
}
