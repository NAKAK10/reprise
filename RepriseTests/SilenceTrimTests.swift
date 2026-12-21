import Testing
@testable import Reprise

struct SilenceTrimTests {
    private func levels(_ runs: [(windows: Int, level: Float)]) -> [Float] {
        runs.flatMap { Array(repeating: $0.level, count: $0.windows) }
    }

    @Test func leavesFiveSecondsBeforeSpeechAndTwoAfter() {
        let input = levels([(240, -50), (40, -30), (160, -50)])
        #expect(SilenceTrim.keepRange(input, duration: 22) == 7...16)
    }

    @Test func allQuietOrAllLoudKeepsTheRecording() {
        #expect(SilenceTrim.keepRange(levels([(440, -.infinity)]), duration: 22) == nil)
        #expect(SilenceTrim.keepRange(levels([(440, -20)]), duration: 22) == nil)
    }

    @Test func ignoresClicksOnBothEnds() {
        // The bursts can contain brief gaps. Isolated loud windows still don't set the ends.
        let input = levels([(20, -75), (1, -5), (219, -75), (1, -28), (1, -75), (2, -28), (32, -24),
                            (2, -28), (1, -75), (1, -28), (120, -75), (2, -5), (38, -75)])
        #expect(SilenceTrim.keepRange(input, duration: 22) == 7...16)
    }

    @Test func requiresASustainedBurstAboveTheAbsoluteFloor() {
        #expect(SilenceTrim.keepRange(levels([(240, -75), (40, -61), (160, -75)]), duration: 22) == nil)
        #expect(SilenceTrim.keepRange(levels([(240, -75), (2, -10), (198, -75)]), duration: 22) == nil)
        #expect(SilenceTrim.keepRange(levels([(2, -10)]), duration: 0.1) == nil)
    }

    @Test func keepsFilesWithNegligibleCutsAndAllowsOneSidedCuts() {
        #expect(SilenceTrim.keepRange(levels([(104, -75), (40, -24), (44, -75)]), duration: 9.4) == nil)
        #expect(SilenceTrim.keepRange(levels([(40, -24), (100, -75), (40, -24)]), duration: 9) == nil)
        #expect(SilenceTrim.keepRange(levels([(40, -24), (160, -75)]), duration: 10) == 0...4)
    }
}
