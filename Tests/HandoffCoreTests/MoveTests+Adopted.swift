import Foundation
import Testing
@testable import HandoffCore

extension Engine.Moves {
    // Runs a move and rewrites the placed record once retirement starts, as Desktop does when it launches mid-move.
    static func movedWhileDesktopRewrites(_ h: Home, _ rewrite: @escaping (Value) -> Value) throws -> Value {
        let from = try h.account("P"), to = try h.account("T"), record = h.recordFile("T", SOURCE)
        var rewritten = false
        let report = fn { args in
            if args.first == "retire", !rewritten, exists(record) {
                rewritten = true
                try writeJSON(record, rewrite(try readJSON(record)))
            }
            return .undefined
        }
        let result = try move(try inventory([from], to, h.paths), to, h.paths, report)
        ok(rewritten)
        return result
    }

    @Test("a record Desktop adopts during the move still lets the source retire")
    func adoptedRecordRetiresSource() throws {
        let h = try home()
        try h.write(SOURCE, [entry("user", 1, nil, SOURCE)])
        try h.record("P", SOURCE, rehomeRecord(["pinCopyId": "cse_old", "armedWorkAtQuit": ["at": 1, "exitKind": "quit"]]))
        let result = try Self.movedWhileDesktopRewrites(h) { placed in
            let adopted = Value.spread(placed, ["lostWorkUntold": true, "title": "Renamed by Desktop"])
            adopted.removeKey("pinCopyId")
            adopted.removeKey("armedWorkAtQuit")
            return adopted
        }
        ok(result["ok"])
        deq(result["receipt"]["failed"], [])
        ok(!exists(h.recordFile("P", SOURCE)))
        eq(try readJSON(h.recordFile("T", SOURCE))["lostWorkUntold"], true)
    }

    @Test("a record that names another folder after placement keeps the source")
    func restructuredRecordKeepsSource() throws {
        let h = try home()
        try h.write(SOURCE, [entry("user", 1, nil, SOURCE)])
        try h.record("P", SOURCE, rehomeRecord(["cwd": "/tmp/original"]))
        let result = try Self.movedWhileDesktopRewrites(h) { .spread($0, ["cwd": "/tmp/changed"]) }
        ok(exists(h.recordFile("P", SOURCE)))
        ok(result["receipt"]["failed"].length > 0)
    }
}

extension Engine.Moves {
    @Test("a source left behind by an earlier rehome retires on the next move despite its Remote Control links")
    func leftoverSourceRetires() throws {
        let h = try home()
        try h.write(SOURCE, [entry("user", 1, nil, SOURCE)])
        try h.record("P", SOURCE, rehomeRecord(["bridgeSessionIds": ["session_old"]]))
        try h.record("T", SOURCE, rehomeRecord(["bridgeSessionIds": [], "lostWorkUntold": true]))
        let from = try h.account("P"), to = try h.account("T")
        let result = try move(try inventory([from], to, h.paths), to, h.paths)
        ok(result["ok"])
        deq(result["receipt"]["failed"], [])
        ok(!exists(h.recordFile("P", SOURCE)))
        ok(exists(h.recordFile("T", SOURCE)))
        ok(try undo(h.paths)["dest"])
        ok(exists(h.recordFile("P", SOURCE)))
    }

    @Test("a leftover source over a transcript with an unparseable line counts as already there and retires")
    func leftoverSourceWithBrokenTranscriptRetires() throws {
        let h = try home()
        try h.write(SOURCE, [entry("user", 1, nil, SOURCE)])
        try appendText(h.transcript(SOURCE), "{not json\n")
        try h.record("P", SOURCE, rehomeRecord())
        try h.record("T", SOURCE, rehomeRecord())
        let from = try h.account("P"), to = try h.account("T"), inv = try inventory([from], to, h.paths)
        deq(inv["blocked"], [])
        eq(inv["there"].length, 1)
        let result = try move(inv, to, h.paths)
        ok(result["ok"])
        deq(result["receipt"]["failed"], [])
        ok(!exists(h.recordFile("P", SOURCE)))
        ok(exists(h.recordFile("T", SOURCE)))
    }
}
