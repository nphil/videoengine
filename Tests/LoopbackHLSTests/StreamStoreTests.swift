import Foundation
import Testing
@testable import LoopbackHLS

struct StreamStoreTests {
    /// 1,000 bytes that differ from their neighbours, in blocks of 100, three of them in memory.
    static let source = Data((0..<1_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) })

    static func store(_ bytes: Data = source, memoryLimit: Int = 300, blockBytes: Int = 100) -> StreamStore {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("stream-store-\(UUID().uuidString)")
        let store = StreamStore(memoryLimit: memoryLimit, spillFile: file, blockBytes: blockBytes)
        #expect(append(bytes, to: store) == 0)
        return store
    }

    /// In writes of 37 bytes, which end inside blocks and cross them.
    static func append(_ bytes: Data, to store: StreamStore) -> Int32 {
        var rest = bytes[...]
        while !rest.isEmpty {
            let failure = rest.prefix(37).withUnsafeBytes { store.append($0) }
            guard failure == 0 else { return failure }
            rest = rest.dropFirst(37)
        }
        return 0
    }

    static func read(_ store: StreamStore, _ range: ClosedRange<Int64>) -> Data? { store.read(range).map { Data($0) } }

    @Test func bytesComeBackFromMemoryAndDisk() {
        let store = Self.store()
        #expect(store.end == 1_000)
        #expect(store.usage == .init(memoryBytes: 300, diskBytes: 700, spilledBytes: 700))
        for range in [0...0, 0...999, 95...105, 250...349, 299...300, 640...777, 999...999] as [ClosedRange<Int64>] {
            #expect(Self.read(store, range) == Self.source[Int(range.lowerBound)...Int(range.upperBound)])
        }
        #expect(store.read(990...1_000) == nil)
        #expect(!store.hasMissed)
    }

    @Test func whatIsReleasedIsGoneButTheFirstBlockStays() {
        let store = Self.store()
        store.release(before: 650, keeping: 0)
        #expect(store.heldFrom == 600)
        #expect(Self.read(store, 600...999) == Self.source[600...999])
        #expect(Self.read(store, 0...99) == Self.source[0...99])
        #expect(!store.hasMissed)
        #expect(store.read(550...650) == nil)
        #expect(store.hasMissed)
        // The room it made is used again: two blocks fit in memory, the next goes to a place the file has.
        #expect(Self.append(Self.source[..<300], to: store) == 0)
        #expect(store.usage == .init(memoryBytes: 300, diskBytes: 500, spilledBytes: 800))
        #expect(Self.read(store, 900...1_299) == Self.source[900...] + Self.source[..<300])
    }

    @Test func aReleaseStopsAtWhatIsToBeKept() {
        let store = Self.store()
        store.release(before: 900, keeping: 500)
        #expect(store.heldFrom == 600)
        store.release(before: 1_000, keeping: 500)
        #expect(store.heldFrom == 600)
        store.release(before: 599, keeping: 0)
        #expect(store.heldFrom == 600)
    }

    @Test func startingOverAndClosing() {
        let store = Self.store()
        store.release(before: 500, keeping: 0)
        store.reset()
        #expect(store.end == 0 && store.heldFrom == 0)
        #expect(Self.append(Self.source[200..<450], to: store) == 0)
        #expect(Self.read(store, 0...249) == Self.source[200..<450])
        store.close()
        #expect(store.read(0...249) == nil)
        #expect(store.usage.memoryBytes == 0)
        #expect(Self.append(Self.source, to: store) == ECANCELED)
    }

    @Test func aDiskThatCannotBeWrittenIsReported() {
        let nowhere = URL(fileURLWithPath: "/nonexistent/spill")
        let store = StreamStore(memoryLimit: 0, spillFile: nowhere, blockBytes: 100)
        #expect(Self.append(Self.source[..<100], to: store) == 0)
        #expect(Self.append(Self.source[..<1], to: store) == ENOENT)
    }

    /// Readers copy from blocks that are let go of under them, in memory and on disk, whose places the writer fills
    /// again at once.
    @Test func readsStayWholeWhileBlocksComeAndGo() async {
        let block = 4_096
        let store = Self.store(Data(), memoryLimit: 8 * block, blockBytes: block)
        @Sendable func byte(_ at: Int64) -> UInt8 { UInt8(truncatingIfNeeded: at &* 131 &+ at >> 12) }
        let writer = Task.detached {
            var at = 0
            while !Task.isCancelled {
                let part = Data((at..<at + 1_777).map { byte(Int64($0)) })
                _ = part.withUnsafeBytes { store.append($0) }
                at += part.count
                store.release(before: Int64(at - 24 * block), keeping: 16 * block)
            }
        }
        await withTaskGroup(of: Int.self) { group in
            for reader in 0..<4 {
                group.addTask {
                    var random = SystemRandomNumberGenerator(), wrong = 0, whole = 0
                    while whole < 25 {
                        let end = store.end
                        guard end > 40 * block else { await Task.yield(); continue }
                        let from = end - Int64.random(in: 1...Int64(23 * block), using: &random)
                        let range = from...min(end - 1, from + Int64(reader * block + 500))
                        guard let data = store.read(range) else { continue }
                        whole += 1
                        if !zip(data, range).allSatisfy({ $0 == byte($1) }) { wrong += 1 }
                    }
                    return wrong
                }
            }
            for await wrong in group { #expect(wrong == 0) }
        }
        writer.cancel()
        await writer.value
        #expect(store.usage.diskBytes > 0)
    }
}
