import Foundation
import Testing
@testable import ArgusisCore

/// APP-2: the app must not pass duplicate or out-of-order samples within a patch's stream to
/// the Local Buffer. These tests check the reorder window that enforces that.
@Suite("APP-2 Reorder window (VT-01)")
struct PacketReordererTests {
    /// A packet whose only value is its sequence number, so output order is easy to check.
    private func packet(_ seq: UInt16) -> Argusis.Packet {
        Argusis.Packet(stream: 0, flags: 0, seq: seq, tUs: 0, periodUs: 2000,
                       frames: 1, channels: 1, values: [Int(seq)])
    }

    /// Feeds sequence numbers in and returns everything released, in order.
    private func run(_ seqs: [UInt16], maxHeld: Int = 8) -> (released: [UInt16], stats: PacketReorderer.Stats) {
        var reorderer = PacketReorderer(maxHeld: maxHeld)
        var released: [UInt16] = []
        for seq in seqs {
            released += reorderer.accept(packet(seq)).map(\.seq)
        }
        released += reorderer.flush().map(\.seq)
        return (released, reorderer.stats)
    }

    @Test("In-order packets come out in order with nothing discarded or skipped")
    func inOrder() {
        let result = run([10, 11, 12, 13])
        #expect(result.released == [10, 11, 12, 13])
        #expect(result.stats == PacketReorderer.Stats())
    }

    @Test("A packet that arrives one place early is released after the one it overtook")
    func adjacentSwap() {
        // Window of 1, so the stream has started by the time 4 overtakes 3.
        let result = run([1, 2, 4, 3], maxHeld: 1)
        #expect(result.released == [1, 2, 3, 4])
        #expect(result.stats.early == 1)
        #expect(result.stats.discarded == 0)
        #expect(result.stats.skipped == 0)
    }

    @Test("A reversed burst inside the window comes out in order")
    func reversedBurst() {
        let result = run([1, 2, 5, 4, 3], maxHeld: 3)
        #expect(result.released == [1, 2, 3, 4, 5])
        #expect(result.stats.discarded == 0)
        #expect(result.stats.skipped == 0)
    }

    @Test("Out-of-order packets at the start of a stream are put in order, not discarded")
    func startOfStreamReordered() {
        let result = run([3, 4, 2])
        #expect(result.released == [2, 3, 4])
        #expect(result.stats.discarded == 0)
    }

    @Test("A duplicate of a held packet is discarded and counted")
    func duplicateWhileHeld() {
        let result = run([1, 3, 3, 2])
        #expect(result.released == [1, 2, 3])
        #expect(result.stats.discarded == 1)
    }

    @Test("A duplicate of an already released packet is discarded and counted")
    func duplicateAfterRelease() {
        let result = run([1, 2, 3, 2], maxHeld: 1)
        #expect(result.released == [1, 2, 3])
        #expect(result.stats.discarded == 1)
    }

    @Test("A packet arriving after its gap was given up on is discarded, so output stays in order")
    func lateAfterSkip() {
        // Window of 2: 3 and 4 fill it while 2 is still missing, so 2 is given up on.
        let result = run([1, 3, 4, 5, 2], maxHeld: 2)
        #expect(result.released == [1, 3, 4, 5])
        #expect(result.stats.skipped == 1)
        #expect(result.stats.discarded == 1)
    }

    @Test("A gap that never fills is skipped once the window is full, and the rest keeps flowing")
    func gapSkipped() {
        let result = run([1] + Array(3...11).map { UInt16($0) }, maxHeld: 8)
        #expect(result.released == [1] + Array(3...11).map { UInt16($0) })
        #expect(result.stats.skipped == 1)
        #expect(result.stats.discarded == 0)
    }

    @Test("Several missing numbers in one gap are counted as skipped together")
    func multiSkip() {
        // 2, 3 and 4 never arrive; 5 onwards fill a window of 3.
        let result = run([1, 5, 6, 7, 8], maxHeld: 3)
        #expect(result.released == [1, 5, 6, 7, 8])
        #expect(result.stats.skipped == 3)
    }

    @Test("Ordering holds across the 16-bit sequence wraparound")
    func wraparound() {
        let result = run([65534, 65535, 1, 0, 2])
        #expect(result.released == [65534, 65535, 0, 1, 2])
        #expect(result.stats.discarded == 0)
        #expect(result.stats.skipped == 0)
    }

    @Test("A packet arriving late across the wraparound is discarded, not treated as far ahead")
    func lateAcrossWrap() {
        // Window of 1: 65535 and 0 have been released when 65534 turns up again.
        let result = run([65535, 0, 1, 65534], maxHeld: 1)
        #expect(result.released == [65535, 0, 1])
        #expect(result.stats.discarded == 1)
    }

    @Test("Flushing releases what is held in order, counting the gaps it gives up on")
    func flushReleasesHeld() {
        var reorderer = PacketReorderer(maxHeld: 8)
        _ = reorderer.accept(packet(1))
        _ = reorderer.accept(packet(4))
        _ = reorderer.accept(packet(6))
        let flushed = reorderer.flush().map(\.seq)
        #expect(flushed == [1, 4, 6])
        #expect(reorderer.stats.skipped == 2 + 1)   // 2 and 3, then 5
        #expect(reorderer.flush().isEmpty)
    }

    @Test("Random local shuffles within the window never lose, duplicate or reorder anything")
    func randomShufflesAreRestored() {
        // Deterministic generator so a failure can be reproduced.
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func nextInt(_ bound: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) % UInt64(bound))
        }

        // Shuffle inside blocks of 4, so no packet is more than 3 places early and the
        // window of 8 never has to give anything up.
        var seqs: [UInt16] = Array(0..<400).map { UInt16($0) }
        for block in stride(from: 0, to: seqs.count, by: 4) {
            for i in stride(from: 3, to: 0, by: -1) {
                seqs.swapAt(block + i, block + nextInt(i + 1))
            }
        }

        let result = run(seqs)
        #expect(result.released == (0..<400).map { UInt16($0) })
        #expect(result.stats.skipped == 0)
        #expect(result.stats.discarded == 0)
    }
}
