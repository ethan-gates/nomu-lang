import Foundation

// The link step for the frame table (`src/llvmpasses/GCFrameTable.cpp` writes it; runtime/stackwalk.nomu reads
// it). Code generation emits one directory entry per function as its own atom referencing only its function,
// so the linker drops an entry with its function. The runtime binary-searches the directory,
// `__TEXT,__nomu_frmdir`: per function { i32 function − here, i32 record − here }.
//
// Two things are left for the link. Where a function has copies in several objects (weak ones, perhaps one
// strong), the linker keeps one copy and binds every copy's entry to it; which copy it keeps does not follow
// link order. The link map names the object of each kept function and of each entry, and the step keeps an
// entry only when it comes from its function's object. Then the order: the linker keeps code order, so the
// directory usually comes out sorted. When the step drops entries or the order differs, it rewrites the
// directory in place, sorted, and fills the slots left over with copies of the last entry (the search finds
// either of two equal entries); the signing after it covers the change.
enum FrameDirectory {
    static let segment = "__TEXT"
    static let section = "__nomu_frmdir"

    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ d: String) { description = d }
    }

    // Check the binary's directory against the link map, rewriting it in place when needed. Returns the number
    // of entries kept, the number dropped, and whether the directory was rewritten.
    @discardableResult
    static func check(binary: String, linkMap: String) throws -> (entries: Int, dropped: Int, rewritten: Bool) {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: binary), options: .alwaysMapped) else {
            throw Failure("cannot read '\(binary)'")
        }
        let file = try MachO(data)
        guard let dir = file.section(segment, section), dir.size > 0 else { return (0, 0, false) }
        guard dir.size % 8 == 0 else { throw Failure("the frame directory's size \(dir.size) is not a multiple of 8") }
        func i32(_ o: Int) -> Int64 { Int64(Int32(bitPattern: data.u32(o))) }
        struct Entry { let at: UInt64; let function: UInt64; let record: UInt64; let length: UInt64 }
        var entries: [Entry] = []
        let count = Int(dir.size / 8)
        entries.reserveCapacity(count)
        for k in 0..<count {
            let at = dir.address + UInt64(k * 8), o = Int(dir.fileOffset) + k * 8
            let function = UInt64(Int64(at) + i32(o)), record = UInt64(Int64(at) + 4 + i32(o + 4))
            guard let r = file.fileOffset(ofAddress: record) else {
                throw Failure("frame directory entry \(k): its record at 0x\(String(record, radix: 16)) is outside the file")
            }
            entries.append(Entry(at: at, function: function, record: record, length: UInt64(data.u32(r))))
        }

        // The object of each entry and of each kept function, from the map.
        let objects = try LinkMapObjects(path: linkMap, addresses: Set(entries.map { $0.at } + entries.map { $0.function }))
        var kept: [Entry] = []
        kept.reserveCapacity(count)
        for e in entries {
            guard let mine = objects.object(at: e.at) else {
                throw Failure("frame directory entry at 0x\(String(e.at, radix: 16)) is not in the link map")
            }
            guard let owner = objects.object(at: e.function) else {
                throw Failure("the function at 0x\(String(e.function, radix: 16)) is not in the link map")
            }
            if mine == owner { kept.append(e) }
        }
        guard !kept.isEmpty else { throw Failure("no frame directory entry belongs to a kept function") }

        // In order: each function starts past the end of the one before it.
        func ordered(_ a: Entry, _ b: Entry) -> Bool { b.function >= a.function + a.length }
        let dropped = count - kept.count
        if dropped == 0 && zip(kept, kept.dropFirst()).allSatisfy(ordered) { return (count, 0, false) }
        kept.sort { $0.function < $1.function }
        for (a, b) in zip(kept, kept.dropFirst()) where !ordered(a, b) {
            throw Failure(b.function == a.function
                ? "two frame directory entries for the function at 0x\(String(b.function, radix: 16))"
                : "frame directory entries overlap at 0x\(String(b.function, radix: 16))")
        }
        var bytes = Data(capacity: Int(dir.size))
        for k in 0..<count {
            let e = kept[min(k, kept.count - 1)]
            let at = Int64(dir.address) + Int64(k * 8)
            bytes.appendLE(Int32(Int64(e.function) - at))
            bytes.appendLE(Int32(Int64(e.record) - at - 4))
        }
        guard let h = FileHandle(forWritingAtPath: binary) else { throw Failure("cannot write '\(binary)'") }
        defer { try? h.close() }
        do {
            try h.seek(toOffset: UInt64(dir.fileOffset))
            try h.write(contentsOf: bytes)
        } catch {
            throw Failure("cannot write '\(binary)': \(error)")
        }
        return (kept.count, dropped, true)
    }
}

// The objects that define given addresses, from a linker map (`-map`): its symbol lines
// `0xADDRESS<TAB>0xSIZE<TAB>[ N] name` up to the dead-stripped list, where N numbers the object. Where several
// symbols share an address, one with a size wins over a label of size zero.
struct LinkMapObjects {
    private var byAddress: [UInt64: (object: Int, sized: Bool)] = [:]

    init(path: String, addresses: Set<UInt64>) throws {
        guard let map = try? Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped) else {
            throw FrameDirectory.Failure("cannot read the link map '\(path)'")
        }
        try map.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let b = raw.bindMemory(to: UInt8.self)
            let n = b.count
            var i = 0
            var inSymbols = false
            func hex(_ j: inout Int) -> UInt64? {
                guard j + 1 < n, b[j] == 0x30, b[j + 1] == 0x78 else { return nil }   // "0x"
                j += 2
                var v: UInt64 = 0, digits = 0
                while j < n {
                    let c = b[j]
                    let d: UInt64
                    if c >= 0x30 && c <= 0x39 { d = UInt64(c - 0x30) }
                    else if c >= 0x41 && c <= 0x46 { d = UInt64(c - 0x41 + 10) }
                    else if c >= 0x61 && c <= 0x66 { d = UInt64(c - 0x61 + 10) }
                    else { break }
                    v = v << 4 | d; digits += 1; j += 1
                }
                return digits > 0 ? v : nil
            }
            while i < n {
                var end = i
                while end < n && b[end] != 0x0A { end += 1 }
                if b[i] == 0x23 {   // "#": a heading
                    let line = String(decoding: UnsafeRawBufferPointer(rebasing: raw[i..<end]), as: UTF8.self)
                    if line.hasPrefix("# Symbols:") { inSymbols = true }
                    else if line.hasPrefix("# Dead Stripped Symbols:") { break }
                } else if inSymbols {
                    var j = i
                    if let address = hex(&j), addresses.contains(address) {
                        while j < end && b[j] == 0x09 { j += 1 }
                        let size = hex(&j) ?? 0
                        while j < end && b[j] != 0x5B { j += 1 }   // "["
                        j += 1
                        while j < end && b[j] == 0x20 { j += 1 }
                        var object = 0
                        while j < end && b[j] >= 0x30 && b[j] <= 0x39 { object = object * 10 + Int(b[j] - 0x30); j += 1 }
                        let sized = size > 0
                        if let have = byAddress[address] {
                            if sized && !have.sized { byAddress[address] = (object, true) }
                            else if sized && have.sized && have.object != object {
                                throw FrameDirectory.Failure("two objects define code at 0x\(String(address, radix: 16)) in the link map")
                            }
                        } else {
                            byAddress[address] = (object, sized)
                        }
                    }
                }
                i = end + 1
            }
        }
    }

    func object(at address: UInt64) -> Int? { byAddress[address]?.object }
}

// The parts of a 64-bit Mach-O file the link step reads: sections and segments.
struct MachO {
    struct Section { let segment: String; let name: String; let address: UInt64; let size: UInt64; let fileOffset: UInt32 }
    struct Segment { let name: String; let vmaddr: UInt64; let vmsize: UInt64; let fileOffset: UInt64; let fileSize: UInt64 }
    let sections: [Section]
    let segments: [Segment]

    init(_ d: Data) throws {
        guard d.count >= 32, d.u32(0) == 0xFEED_FACF else { throw FrameDirectory.Failure("not a 64-bit Mach-O file") }
        let ncmds = Int(d.u32(16))
        var off = 32
        var sections: [Section] = [], segments: [Segment] = []
        for _ in 0..<ncmds {
            let cmd = d.u32(off), size = Int(d.u32(off + 4))
            if cmd == 0x19 {   // LC_SEGMENT_64
                let seg = d.cString(off + 8, 16)
                segments.append(Segment(name: seg, vmaddr: d.u64(off + 24), vmsize: d.u64(off + 32),
                                        fileOffset: d.u64(off + 40), fileSize: d.u64(off + 48)))
                var s = off + 72
                for _ in 0..<Int(d.u32(off + 64)) {
                    sections.append(Section(segment: d.cString(s + 16, 16), name: d.cString(s, 16),
                                            address: d.u64(s + 32), size: d.u64(s + 40), fileOffset: d.u32(s + 48)))
                    s += 80
                }
            }
            off += size
        }
        self.sections = sections
        self.segments = segments
    }

    // The file offset holding the byte at this address, when it lies in a segment's file contents.
    func fileOffset(ofAddress a: UInt64) -> Int? {
        for s in segments where a >= s.vmaddr && a < s.vmaddr + s.fileSize {
            return Int(s.fileOffset + (a - s.vmaddr))
        }
        return nil
    }

    func section(_ segment: String, _ name: String) -> Section? {
        sections.first { $0.name == name && (segment.isEmpty || $0.segment == segment) }
    }
}

extension Data {
    func u16(_ o: Int) -> UInt16 { UInt16(self[startIndex + o]) | UInt16(self[startIndex + o + 1]) << 8 }
    func u32(_ o: Int) -> UInt32 { UInt32(u16(o)) | UInt32(u16(o + 2)) << 16 }
    func u64(_ o: Int) -> UInt64 { UInt64(u32(o)) | UInt64(u32(o + 4)) << 32 }
    func cString(_ o: Int, _ max: Int) -> String {
        var e = startIndex + o
        let limit = max == .max ? endIndex : Swift.min(endIndex, startIndex + o + max)
        while e < limit && self[e] != 0 { e += 1 }
        return String(decoding: self[(startIndex + o)..<e], as: UTF8.self)
    }
    mutating func appendLE<T: FixedWidthInteger>(_ v: T) { Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) } }
}
