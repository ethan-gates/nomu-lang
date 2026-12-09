import XCTest
import Foundation
@testable import driver

// The link step over the GC frame table's directory (FrameDirectory.swift), on small programs linked from
// assembly: a directory in code order is left alone, one out of order is sorted with each entry still naming
// its own record, and of a weak function's copies only the kept copy's entry stays.
final class FrameDirectoryTests: XCTestCase {
    private var dir = ""

    override func setUpWithError() throws {
        dir = NSTemporaryDirectory() + "frame-directory-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(atPath: dir) }

    // Assemble each source and link them, with a map. Returns the binary and the map.
    private func link(_ sources: [String]) throws -> (binary: String, map: String) {
        var objects: [String] = []
        for (i, s) in sources.enumerated() {
            let asm = dir + "/t\(i).s", object = dir + "/t\(i).o"
            try s.write(toFile: asm, atomically: true, encoding: .utf8)
            XCTAssertEqual(try run(["-c", asm, "-o", object]), 0, "assemble")
            objects.append(object)
        }
        let binary = dir + "/t", map = dir + "/t.map"
        XCTAssertEqual(try run(objects + ["-o", binary, "-Wl,-dead_strip", "-Wl,-map,\(map)"]), 0, "link")
        return (binary, map)
    }

    private func run(_ args: [String]) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/cc")
        p.arguments = args
        try p.run()
        p.waitUntilExit()
        return p.terminationStatus
    }

    // A program with functions `_f0`…`_f{n-1}` in code order and a directory listing them in `order`; the
    // record of function k has stack size 100 + k, which tells the records apart.
    private func program(functions n: Int, order: [Int]) -> String {
        var s = "\t.section __TEXT,__text,regular,pure_instructions\n\t.globl _main\n\t.p2align 2\n_main:\n"
        for k in 0..<n { s += "\tbl _f\(k)\n" }
        s += "\tmov w0, #0\n\tret\n"
        for k in 0..<n { s += "\t.globl _f\(k)\n\t.p2align 2\n_f\(k):\n\tnop\n\tret\nLend\(k):\n" }
        s += "\t.section __TEXT,__nomu_frmrec,regular\n\t.p2align 2\n"
        for k in 0..<n { s += "l_rec\(k):\n\t.long Lend\(k) - _f\(k)\n\t.long \(100 + k)\n\t.long 0\n\t.short 0\n\t.short 0\n" }
        s += "\t.section __TEXT,__nomu_frmdir,regular,live_support\n\t.p2align 2\n"
        for (i, k) in order.enumerated() { s += "l_ent\(i):\n\t.long _f\(k) - l_ent\(i)\n\t.long l_rec\(k) - l_ent\(i) - 4\n" }
        return s + "\t.subsections_via_symbols\n"
    }

    // A weak function `_w` of `words` instructions with its entry, whose record has stack size `tag`.
    private func weakCopy(words: Int, tag: Int, main: Bool) -> String {
        var s = "\t.section __TEXT,__text,regular,pure_instructions\n"
        if main { s += "\t.globl _main\n\t.p2align 2\n_main:\n\tstp x29, x30, [sp, #-16]!\n\tbl _w\n\tldp x29, x30, [sp], #16\n\tmov w0, #0\n\tret\n" }
        s += "\t.globl _w\n\t.weak_definition _w\n\t.p2align 2\n_w:\n" + String(repeating: "\tnop\n", count: words - 1) + "\tret\nLwend:\n"
        s += "\t.section __TEXT,__nomu_frmrec,regular\n\t.p2align 2\nl_rec:\n\t.long Lwend - _w\n\t.long \(tag)\n\t.long 0\n\t.short 0\n\t.short 0\n"
        s += "\t.section __TEXT,__nomu_frmdir,regular,live_support\n\t.p2align 2\nl_ent:\n\t.long _w - l_ent\n\t.long l_rec - l_ent - 4\n"
        return s + "\t.subsections_via_symbols\n"
    }

    // The directory's entries as (function, record's length, record's stack size), in section order.
    private func entries(_ binary: String) throws -> [(UInt64, UInt32, UInt32)] {
        let data = try Data(contentsOf: URL(fileURLWithPath: binary))
        let file = try MachO(data)
        let s = try XCTUnwrap(file.section("__TEXT", "__nomu_frmdir"))
        func i32(_ o: Int) -> Int64 { Int64(Int32(bitPattern: data.u32(o))) }
        return try (0..<Int(s.size / 8)).map { k in
            let at = Int64(s.address) + Int64(k * 8), o = Int(s.fileOffset) + k * 8
            let r = try XCTUnwrap(file.fileOffset(ofAddress: UInt64(at + 4 + i32(o + 4))))
            return (UInt64(at + i32(o)), data.u32(r), data.u32(r + 4))
        }
    }

    func testInOrderLeftAlone() throws {
        let (binary, map) = try link([program(functions: 3, order: [0, 1, 2])])
        let before = try Data(contentsOf: URL(fileURLWithPath: binary))
        let result = try FrameDirectory.check(binary: binary, linkMap: map)
        XCTAssertEqual(result.entries, 3)
        XCTAssertFalse(result.rewritten)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: binary)), before)
    }

    func testOutOfOrderSorted() throws {
        let (binary, map) = try link([program(functions: 4, order: [2, 0, 3, 1])])
        let before = try entries(binary)
        XCTAssertTrue(try FrameDirectory.check(binary: binary, linkMap: map).rewritten)
        let after = try entries(binary)
        XCTAssertEqual(after.map { $0.0 }, before.map { $0.0 }.sorted())
        // Each function keeps its own record: f(k) has stack size 100 + k, and f0 < f1 < f2 < f3 in code.
        XCTAssertEqual(after.map { $0.2 }, [100, 101, 102, 103])
        XCTAssertFalse(try FrameDirectory.check(binary: binary, linkMap: map).rewritten)
    }

    // Two objects each bring a copy of `_w` (of different lengths) and its entry; both entries name the kept
    // copy, and only the one from the kept copy's object stays, whichever the linker keeps.
    func testOnlyTheKeptCopysEntryStays() throws {
        for order in [[0, 1], [1, 0]] {
            let copies = [weakCopy(words: 2, tag: 7, main: true), weakCopy(words: 5, tag: 9, main: false)]
            let (binary, map) = try link(order.map { copies[$0] })
            let before = try entries(binary)
            XCTAssertEqual(before.count, 2)
            XCTAssertEqual(before[0].0, before[1].0, "both entries name the kept copy")
            let result = try FrameDirectory.check(binary: binary, linkMap: map)
            XCTAssertEqual(result.dropped, 1)
            let after = try entries(binary)
            // The slot left over holds a copy of the kept entry. The kept record's length is the kept code's.
            XCTAssertEqual(after.count, 2)
            XCTAssertEqual(after[0].0, after[1].0)
            XCTAssertEqual(after[0].2, after[1].2)
            let keptLength = try XCTUnwrap(Set([before[0].1, before[1].1]).first { len in
                after[0].1 == len })
            XCTAssertEqual(after[0].2, keptLength == 8 ? 7 : 9)
            let text = try Data(contentsOf: URL(fileURLWithPath: binary))
            let file = try MachO(text)
            let w = try XCTUnwrap(file.fileOffset(ofAddress: after[0].0))
            // The kept code: its last instruction (`ret`, d65f03c0) ends where the record's length says.
            XCTAssertEqual(text.u32(w + Int(after[0].1) - 4), 0xD65F_03C0)
        }
    }
}
