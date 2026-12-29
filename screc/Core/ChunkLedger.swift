import CoreMedia

/// Which stretches of footage are on disk, and which a save or an eviction may
/// touch. Bookkeeping only — no files, no encoder — so the rules are testable:
///
///  - ring mode keeps every chunk a save could still need: a clip starts on a
///    chunk boundary and must reach back at least `ringLength`
///  - normal mode keeps everything since the last save; each save takes it all,
///    so consecutive parts neither overlap nor leave a gap
///  - a chunk a save is still reading is pinned and outlives its eviction
struct ChunkLedger {
    struct Chunk: Equatable {
        let id: Int
        let start: CMTime
        /// Nil while the chunk is being recorded.
        var end: CMTime?
        var bytes: Int64 = 0
        /// Saves currently reading this chunk.
        var pins = 0
        /// Could a future save still ask for it?
        var wanted = true
    }

    /// How far back a save reaches; nil in normal mode.
    let ringLength: CMTime?
    private(set) var chunks: [Chunk] = []
    private var nextID = 0
    /// Where the footage closed so far ends — the next chunk starts exactly
    /// there, whatever the pause in between.
    private(set) var closedEnd: CMTime?

    init(ringSeconds: Int) {
        ringLength = ringSeconds > 0
            ? CMTime(value: CMTimeValue(ringSeconds), timescale: 1) : nil
    }

    /// Goes on where an earlier ring recording ended: its chunks are there from
    /// the start, and are evicted like all others.
    init(ringSeconds: Int, continuing earlier: [Chunk]) {
        self.init(ringSeconds: ringSeconds)
        chunks = earlier
        nextID = (earlier.last?.id ?? -1) + 1
        closedEnd = earlier.last?.end
    }

    var openChunk: Chunk? { chunks.last.flatMap { $0.end == nil ? $0 : nil } }
    var bytes: Int64 { chunks.reduce(0) { $0 + $1.bytes } }

    mutating func open(at time: CMTime) -> Chunk {
        precondition(openChunk == nil)
        let chunk = Chunk(id: nextID, start: closedEnd ?? time)
        nextID += 1
        chunks.append(chunk)
        return chunk
    }

    /// The chunk just opened has no file after all.
    mutating func discardOpenChunk() {
        if openChunk != nil { chunks.removeLast() }
    }

    /// Ends the open chunk. Returns the chunks whose files can be deleted.
    mutating func close(at time: CMTime) -> [Int] {
        guard openChunk != nil else { return [] }
        chunks[chunks.count - 1].end = time
        closedEnd = time
        if let ringLength {
            // The earliest moment any later save can ask for.
            let horizon = CMTimeSubtract(time, ringLength)
            for index in chunks.indices.dropLast() where chunks[index + 1].start <= horizon {
                chunks[index].wanted = false
            }
        }
        return sweep()
    }

    /// No save after this one gets the chunks up to `id`. Returns the chunks
    /// whose files can be deleted.
    mutating func forget(upTo id: Int) -> [Int] {
        for index in chunks.indices where chunks[index].id <= id { chunks[index].wanted = false }
        return sweep()
    }

    mutating func addBytes(_ count: Int64, to id: Int) {
        guard let index = chunks.firstIndex(where: { $0.id == id }) else { return }
        chunks[index].bytes += count
    }

    /// The chunks of a clip ending where the last closed chunk ends, pinned
    /// until `release`. Empty when there is nothing (new) to save.
    mutating func takeClip() -> [Chunk] {
        guard openChunk == nil, let end = closedEnd else { return [] }
        var taken: [Int] = []
        if let ringLength {
            let wantedStart = CMTimeSubtract(end, ringLength)
            let first = chunks.lastIndex { $0.wanted && $0.start <= wantedStart }
                ?? chunks.firstIndex { $0.wanted }
            if let first { taken = Array(first..<chunks.count) }
        } else {
            taken = chunks.indices.filter { chunks[$0].wanted }
            for index in taken { chunks[index].wanted = false }
        }
        for index in taken { chunks[index].pins += 1 }
        return taken.map { chunks[$0] }
    }

    /// A save is done with these. Returns the chunks whose files can go.
    mutating func release(_ ids: [Int]) -> [Int] {
        for index in chunks.indices where ids.contains(chunks[index].id) {
            chunks[index].pins -= 1
        }
        return sweep()
    }

    private mutating func sweep() -> [Int] {
        let gone = chunks.filter { !$0.wanted && $0.pins == 0 && $0.end != nil }.map(\.id)
        chunks.removeAll { gone.contains($0.id) }
        return gone
    }
}
