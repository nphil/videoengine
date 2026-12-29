import Foundation
import os

/// The bytes of a stream that is still being written, held only while they are wanted. They sit in blocks: in
/// memory up to a limit, and past it in one file whose places are used again, so a film passes through without being
/// stored. The first block always stays: it holds the init segment, which a player may ask for at any time.
///
/// One thread appends; any thread reads and releases.
public final class StreamStore: Sendable {
    private struct State {
        /// By position, without gaps but for the one between the first block and the oldest one after it.
        var blocks: [Block] = []
        var inMemory = 0
        var end: Int64 = 0
        var memoryLimit: Int
        /// The oldest byte after the first block that is still held; 0 while nothing was released.
        var heldFrom: Int64 = 0
        var spilled: Int64 = 0
        var missed = false
        var isClosed = false
        var file: SpillFile?
    }

    public struct Usage: Sendable, Equatable {
        /// What is held now.
        public var memoryBytes = 0
        public var diskBytes = 0
        /// Everything that went to disk so far.
        public var spilledBytes: Int64 = 0
    }

    private let blockBytes: Int
    private let spillFile: URL
    private let state: OSAllocatedUnfairLock<State>

    /// - Parameters:
    ///   - memoryLimit: Blocks past this many bytes go to disk.
    ///   - spillFile: The file for them, made when it is needed.
    public init(memoryLimit: Int, spillFile: URL, blockBytes: Int = 4 << 20) {
        self.blockBytes = blockBytes
        self.spillFile = spillFile
        state = OSAllocatedUnfairLock(uncheckedState: State(memoryLimit: memoryLimit))
    }

    /// How many bytes the stream has so far, held or not.
    public var end: Int64 { state.withLock { $0.end } }

    /// Everything from here to `end` is held, and the first block.
    public var heldFrom: Int64 { state.withLock { $0.heldFrom } }

    /// Someone asked for bytes that were released.
    public var hasMissed: Bool { state.withLock { $0.missed } }

    public var usage: Usage {
        state.withLock { state in
            Usage(memoryBytes: state.inMemory * blockBytes, diskBytes: (state.blocks.count - state.inMemory) * blockBytes,
                  spilledBytes: state.spilled)
        }
    }

    public var memoryLimit: Int {
        get { state.withLock { $0.memoryLimit } }
        set { state.withLock { $0.memoryLimit = newValue } }
    }

    /// Adds the stream's next bytes. Returns 0, or the `errno` of the disk that did not take them.
    public func append(_ bytes: UnsafeRawBufferPointer) -> Int32 {
        var rest = bytes[...]
        while !rest.isEmpty {
            // Only this thread adds blocks and moves `end`, so what it sees here stays true.
            let (last, end, isClosed) = state.withLockUnchecked { ($0.blocks.last, $0.end, $0.isClosed) }
            if isClosed { return ECANCELED }
            let block: Block
            if let last, end < last.start + Int64(blockBytes) {
                block = last
            } else {
                switch addBlock(at: end) {
                case .success(let added): block = added
                case .failure(let error): return error.code
                }
            }
            let offset = Int(end - block.start)
            let part = rest.prefix(blockBytes - offset)
            let failure = block.write(UnsafeRawBufferPointer(rebasing: part), at: offset)
            guard failure == 0 else { return failure }
            let count = part.count
            let isOnDisk = !block.isInMemory
            state.withLock { state in
                state.end += Int64(count)
                if isOnDisk { state.spilled += Int64(count) }
            }
            rest = rest.dropFirst(count)
        }
        return 0
    }

    /// The bytes of `range`, or nil when some of them are not there: released, not yet written or unreadable. Those in
    /// memory are not copied: a segment of a 4K film is up to 100 MB.
    public func read(_ range: ClosedRange<Int64>) -> DispatchData? {
        let blocks = state.withLockUnchecked { state -> [Block]? in
            guard range.lowerBound >= 0, range.upperBound < state.end, !state.blocks.isEmpty else { return nil }
            let first = Int(range.lowerBound / Int64(blockBytes)), last = Int(range.upperBound / Int64(blockBytes))
            /// The blocks released, those after the first one.
            let gone = max(0, Int(state.heldFrom / Int64(blockBytes)) - 1)
            guard last == 0 || gone == 0 || first > gone else {
                state.missed = true
                return nil
            }
            return Array(first == 0 ? state.blocks[0...last] : state.blocks[(first - gone)...(last - gone)])
        }
        guard let blocks else { return nil }
        var data = DispatchData.empty
        for block in blocks {
            let from = max(range.lowerBound, block.start)
            let to = min(range.upperBound + 1, block.start + Int64(blockBytes))
            guard let part = block.read(at: Int(from - block.start), count: Int(to - from)) else { return nil }
            data.append(part)
        }
        return data
    }

    /// Lets go of the oldest blocks, those that end at or before `offset`, until `keeping` bytes are held.
    public func release(before offset: Int64, keeping: Int) {
        // Freed after the lock: giving memory back takes a while.
        let released = state.withLockUnchecked { state -> [Block] in
            let excess = state.blocks.count - max(1, (keeping + blockBytes - 1) / blockBytes)
            guard excess > 0 else { return [] }
            let count = state.blocks.dropFirst().prefix(excess).prefix { $0.start + Int64(blockBytes) <= offset }.count
            guard count > 0 else { return [] }
            let released = Array(state.blocks[1...count])
            state.blocks.removeSubrange(1...count)
            state.inMemory -= released.count { $0.isInMemory }
            state.heldFrom = released[count - 1].start + Int64(blockBytes)
            return released
        }
        withExtendedLifetime(released) {}
    }

    /// Empties the store for a stream that starts over. Only for the appending thread.
    public func reset() {
        empty { state in
            state.end = 0
            state.heldFrom = 0
        }
    }

    /// Lets everything go. Nothing can be added or read afterwards.
    public func close() {
        empty { $0.isClosed = true }
    }

    private func empty(_ change: (inout State) -> Void) {
        let released = state.withLockUnchecked { state -> [Block] in
            defer { state.blocks = [] }
            state.inMemory = 0
            state.file = nil
            change(&state)
            return state.blocks
        }
        withExtendedLifetime(released) {}
    }

    private func addBlock(at start: Int64) -> Result<Block, DiskError> {
        let (inMemory, file) = state.withLockUnchecked { state in
            (state.blocks.isEmpty || (state.inMemory + 1) * blockBytes <= state.memoryLimit, state.file)
        }
        let block: Block
        if inMemory {
            block = Block(start: start, bytes: blockBytes)
        } else {
            let spill: SpillFile
            if let file {
                spill = file
            } else {
                switch SpillFile.make(at: spillFile, blockBytes: blockBytes) {
                case .success(let made): spill = made
                case .failure(let error): return .failure(error)
                }
            }
            block = Block(start: start, file: spill)
            state.withLockUnchecked { if !$0.isClosed { $0.file = spill } }
        }
        state.withLockUnchecked { state in
            guard !state.isClosed else { return }
            state.blocks.append(block)
            if inMemory { state.inMemory += 1 }
        }
        return .success(block)
    }
}

private struct DiskError: Error {
    let code: Int32
}

/// One run of a stream's bytes, in memory or at a place in the spill file, given back with its last user. Bytes are
/// written once, by the appending thread, before `StreamStore.end` says they are there.
private final class Block: @unchecked Sendable {
    let start: Int64
    private let memory: UnsafeMutableRawPointer?
    private let file: SpillFile?
    private let place: Int

    var isInMemory: Bool { memory != nil }

    init(start: Int64, bytes: Int) {
        self.start = start
        memory = .allocate(byteCount: bytes, alignment: 16)
        file = nil
        place = 0
    }

    init(start: Int64, file: SpillFile) {
        self.start = start
        memory = nil
        self.file = file
        place = file.take()
    }

    deinit {
        memory?.deallocate()
        file?.giveBack(place)
    }

    func write(_ bytes: UnsafeRawBufferPointer, at offset: Int) -> Int32 {
        guard let memory else { return file?.write(bytes, place: place, offset: offset) ?? EIO }
        if let base = bytes.baseAddress { memcpy(memory + offset, base, bytes.count) }
        return 0
    }

    /// A block released meanwhile lives on, and keeps its bytes, until the data made from it is gone.
    func read(at offset: Int, count: Int) -> DispatchData? {
        guard let memory else { return file?.read(place: place, offset: offset, count: count) }
        return DispatchData(bytesNoCopy: UnsafeRawBufferPointer(start: memory + offset, count: count),
                            deallocator: .custom(nil) { withExtendedLifetime(self) {} })
    }
}

/// The blocks that found no room in memory. The file has no name once it is open, so it is gone with the process
/// whatever ends that, and it grows no longer than the blocks that are on disk at one time.
private final class SpillFile: Sendable {
    private let descriptor: Int32
    private let blockBytes: Int
    private let places = OSAllocatedUnfairLock(initialState: (free: [Int](), count: 0))

    static func make(at url: URL, blockBytes: Int) -> Result<SpillFile, DiskError> {
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return .failure(DiskError(code: errno)) }
        unlink(url.path)
        return .success(SpillFile(descriptor: descriptor, blockBytes: blockBytes))
    }

    private init(descriptor: Int32, blockBytes: Int) {
        self.descriptor = descriptor
        self.blockBytes = blockBytes
    }

    deinit { Darwin.close(descriptor) }

    func take() -> Int {
        places.withLock { places in
            if let place = places.free.popLast() { return place }
            places.count += 1
            return places.count - 1
        }
    }

    func giveBack(_ place: Int) { places.withLock { $0.free.append(place) } }

    func write(_ bytes: UnsafeRawBufferPointer, place: Int, offset: Int) -> Int32 {
        guard let base = bytes.baseAddress else { return 0 }
        var done = 0
        while done < bytes.count {
            let count = pwrite(descriptor, base + done, bytes.count - done, off_t(place * blockBytes + offset + done))
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return count < 0 ? errno : EIO }
            done += count
        }
        return 0
    }

    func read(place: Int, offset: Int, count: Int) -> DispatchData? {
        let bytes = UnsafeMutableRawPointer.allocate(byteCount: count, alignment: 16)
        var done = 0
        while done < count {
            let got = pread(descriptor, bytes + done, count - done, off_t(place * blockBytes + offset + done))
            if got < 0, errno == EINTR { continue }
            guard got > 0 else {
                bytes.deallocate()
                return nil
            }
            done += got
        }
        return DispatchData(bytesNoCopy: UnsafeRawBufferPointer(start: bytes, count: count),
                            deallocator: .custom(nil) { bytes.deallocate() })
    }
}
