import noir
import Foundation

// The `.bir` body-IR artifact (task 100.5.1): a producer module's generic template **bodies**, shipped
// in pre-mono NOIR form so a consumer can inject them and let `Monomorphize` specialize the instances it
// uses (the specialization dial, 100.5). Distinct from the `.nmi`, which carries only the body-free
// surface: a consumer reads the `.nmi` to type-check against a dependency, and (under `--mono`) the `.bir`
// to specialize the dependency's generics into its own object.
//
// A `.bir` is a **self-contained closure unit**: the generic/nested-generic bodies plus the private
// non-generic callees those bodies reach (the latter exported but interface-invisible — the
// usableFromInline linkage effect, 100.5.1). Wire form is deterministic JSON (as with the `.nmi`; a
// bespoke binary with a local-index definition table and origin-keyed external references is the
// re-resolution phase, 100.5 "A"). A body that references nothing outside itself — `id<T>` — needs
// neither, so the first milestone ships the decls directly.

// The decls a `.bir` carries, with a format version. Regenerated per build, so a version mismatch
// invalidates a stale file rather than needing migration (as with the `.nmi`).
// NOIR is not `Equatable`, so neither is this; round-tripping is checked by byte-identity of a re-serialize.
//
// `decls` are the generic templates and their closure. `inlinable` are the non-generic bodies an importer may
// inline (task 182): each fits the `Inline` pass's caps in the producer's SSAIR, with the module's non-exported
// functions it calls, which fit too. A method ships inside its type's declaration, which carries the type's fields
// and only the shipped methods.
public struct BIRFile: Codable {
    public var version: UInt64
    public var decls: [NOIRDecl]
    public var inlinable: [NOIRDecl]
    public init(version: UInt64 = birFormatVersion, decls: [NOIRDecl], inlinable: [NOIRDecl] = []) {
        self.version = version; self.decls = decls; self.inlinable = inlinable
    }
}

// The `.bir` schema version. Bump on a NOIR-serialization change; build-internal and regenerated.
public let birFormatVersion: UInt64 = 2

// Serialize a producer's shipped bodies to `.bir` text. Deterministic (sorted keys), so a byte
// diff tracks a real body change (the incremental-cache lever, task 172).
public func serializeBIR(_ decls: [NOIRDecl], inlinable: [NOIRDecl] = []) -> String {
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? enc.encode(BIRFile(decls: decls, inlinable: inlinable)) else { return "" }
    return String(decoding: data, as: UTF8.self) + "\n"
}

// Parse a `.bir` (the consumer side). Returns nil on malformed input or a version mismatch, which fails the
// consumer's compile.
public func parseBIRFile(_ text: String) -> BIRFile? {
    guard let data = text.data(using: .utf8),
          let file = try? JSONDecoder().decode(BIRFile.self, from: data),
          file.version == birFormatVersion else { return nil }
    return file
}

// The generic templates of a `.bir`.
public func parseBIR(_ text: String) -> [NOIRDecl]? { parseBIRFile(text)?.decls }
