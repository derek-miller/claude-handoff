import Foundation
import Testing
@testable import HandoffCore

extension Engine.Moves {
    static let OLDER = id(400)

    // P holds SOURCE's record; T holds the same record from when the session still used the OLDER transcript.
    static func splitCopies(_ source: Value = [:], _ copy: Value = [:]) throws -> Home {
        let h = try home()
        try h.write(OLDER, [entry("user", 400, nil, OLDER)])
        try h.write(SOURCE, [entry("user", 1, nil, SOURCE)])
        try h.record("P", SOURCE, rehomeRecord(.spread(["priorCliSessionIds": [Value(OLDER)], "lastActivityAt": 9], source)))
        try h.record("T", SOURCE, rehomeRecord(.spread(["cliSessionId": Value(OLDER), "title": "Older copy"], copy)))
        return h
    }

    static func moveSplit(_ h: Home) throws -> Value {
        let to = try h.account("T")
        return try move(try inventory([try h.account("P")], to, h.paths), to, h.paths)
    }

    static func originals(_ h: Home) throws -> Value {
        ["P": .string(try readText(h.recordFile("P", SOURCE))), "T": .string(try readText(h.recordFile("T", SOURCE)))]
    }

    // Finishes any interrupted work, then undoes the move if it stands.
    static func settle(_ h: Home) throws {
        for _ in 0..<4 {
            let result = try undo(h.paths)
            if result["nothing"].truthy { return }
            ok(!result["restoreProblems"].truthy && !result["changed"].truthy, JSON.text(["changed": result["changed"], "problems": result["restoreProblems"]]))
        }
        Issue.record("undo never settled")
    }

    @Test("a source that continues the destination's copy replaces it, and undo returns both")
    func newerCopyReplacesOlder() throws {
        let h = try Self.splitCopies(), before = try Self.originals(h)
        let result = try Self.moveSplit(h)
        ok(result["ok"], JSON.text(result["receipt"]["failed"]))
        deq(result["receipt"]["failed"], [])
        ok(!exists(h.recordFile("P", SOURCE)))
        eq(try readJSON(h.recordFile("T", SOURCE))["cliSessionId"], Value(SOURCE))
        ok(exists(h.transcript(Self.OLDER)))
        let undone = try undo(h.paths)
        ok(undone["dest"], JSON.text(["changed": undone["changed"], "problems": undone["restoreProblems"], "reconciled": undone["reconciled"]]))
        deq(try Self.originals(h), before)
    }

    @Test("a destination copy that is not provably older keeps its record")
    func unprovenCopyStays() throws {
        let cases: [(Value, Value)] = [
            (["priorCliSessionIds": []], [:]),
            ([:], ["lastActivityAt": 9]),
            ([:], ["lastActivityAt": 10]),
            ([:], ["priorCliSessionIds": [Value(SOURCE)]]),
            ([:], ["sessionId": Value("local_\(id(401))")]),
            ([:], ["scheduledTaskId": "task"]),
            ([:], ["notifySessionId": "route"]),
            ([:], ["bridgeSessionIds": ["session_old"]]),
        ]
        for (source, copy) in cases {
            let h = try Self.splitCopies(source, copy), before = try Self.originals(h)
            let inv = try inventory([try h.account("P")], try h.account("T"), h.paths)
            eq(inv["move"].length, 0, JSON.text(copy))
            match(inv["blocked"][0]["error"], "target Desktop filename collision")
            _ = try Self.moveSplit(h)
            deq(try Self.originals(h), before)
        }
    }

    @Test("a destination copy with a pending update keeps its record")
    func pendingUpdateStays() throws {
        let h = try Self.splitCopies(), before = try Self.originals(h), temp = "\(h.recordFile("T", SOURCE)).tmp"
        try writeText(temp, "{}")
        match(try Self.moveSplit(h)["receipt"]["failed"][0]["error"], "target Desktop filename collision")
        deq(try Self.originals(h), before)
        ok(exists(temp))
    }

    @Test("a bridge or pending update that appears just before placement keeps the destination copy", arguments: [true, false])
    func lateOwnershipStays(_ bridge: Bool) throws {
        let h = try Self.splitCopies(), to = try h.account("T"), file = h.recordFile("T", SOURCE), source = try readText(h.recordFile("P", SOURCE))
        let report = fn { args in
            if args.first == "move", args[1] == "0/1" {
                if bridge { try writeJSON(file, .spread(try readJSON(file), ["bridgeSessionIds": ["session_old"]])) }
                else { try writeText("\(file).tmp", "{}") }
            }
            return .undefined
        }
        let result = try move(try inventory([try h.account("P")], to, h.paths), to, h.paths, report)
        match(result["receipt"]["failed"][0]["error"], "target Desktop filename collision")
        eq(try readText(h.recordFile("P", SOURCE)), source)
        eq(try readJSON(file)["cliSessionId"], Value(Self.OLDER))
    }

    static let NEWEST = id(402), OTHER = id(403)

    // Q holds a third copy, newer than P's, and P also holds an unrelated session.
    static func threeCopies() throws -> Home {
        let h = try splitCopies()
        try h.write(NEWEST, [entry("user", 402, nil, NEWEST)])
        try h.write(OTHER, [entry("user", 403, nil, OTHER)])
        try h.record("Q", SOURCE, rehomeRecord(["cliSessionId": Value(NEWEST), "priorCliSessionIds": [Value(OLDER), Value(SOURCE)], "lastActivityAt": 20]))
        try h.record("P", OTHER, rehomeRecord())
        return h
    }

    static func allCopies(_ h: Home) throws -> Value { .spread(try originals(h), ["Q": .string(try readText(h.recordFile("Q", SOURCE)))]) }

    @Test("only the newest of two sources replaces the destination's copy", arguments: [["P", "Q"], ["Q", "P"]])
    func newestSourceReplaces(_ order: [String]) throws {
        let h = try Self.threeCopies(), before = try Self.allCopies(h), to = try h.account("T")
        let result = try executeMove(Value(try order.map { try h.account($0) }), to, h.paths, ["processes": [], "moveOnly": true])
        eq(try readJSON(h.recordFile("T", SOURCE))["cliSessionId"], Value(Self.NEWEST))
        ok(!exists(h.recordFile("Q", SOURCE)))
        ok(exists(h.recordFile("T", Self.OTHER)))
        deq(result["receipt"]["failed"].map { $0["error"] }, ["target Desktop filename collision"])
        ok(try undo(h.paths)["dest"])
        deq(try Self.allCopies(h), before)
        ok(exists(h.recordFile("P", Self.OTHER)))
    }

    @Test("a held newest source keeps its claim until it can move")
    func heldSourceKeepsClaim() throws {
        let h = try Self.threeCopies(), before = try Self.allCopies(h), to = try h.account("T")
        _ = try executeMove([try h.account("P"), try h.account("Q")], to, h.paths, ["processes": desktopFixture(Self.NEWEST), "moveOnly": true])
        deq(try Self.allCopies(h), before)
        ok(exists(h.recordFile("T", Self.OTHER)))
        _ = try finishHeld(h.paths, ["processes": []])
        eq(try readJSON(h.recordFile("T", SOURCE))["cliSessionId"], Value(Self.NEWEST))
        ok(try undo(h.paths)["dest"])
        deq(try Self.allCopies(h), before)
    }

    @Test("a held source never replaces a record the same move placed")
    func heldSourceKeepsPlacedRecord() throws {
        let h = try Self.threeCopies()
        try unlink(h.recordFile("T", SOURCE))
        let to = try h.account("T")
        let p = try readText(h.recordFile("P", SOURCE)), q = try readText(h.recordFile("Q", SOURCE))
        let first = try executeMove([try h.account("P"), try h.account("Q")], to, h.paths, ["processes": desktopFixture(Self.NEWEST), "moveOnly": true])
        eq(first["receipt"]["held"].length, 1)
        eq(try readJSON(h.recordFile("T", SOURCE))["cliSessionId"], Value(SOURCE))
        let finished = try finishHeld(h.paths, ["processes": []])
        eq(finished["ok"], false)
        ok(finished["receipt"]["failed"].some { $0["error"].description.contains("already placed a copy") })
        eq(try readText(h.recordFile("Q", SOURCE)), q)
        ok(try undo(h.paths)["dest"])
        eq(try readText(h.recordFile("P", SOURCE)), p)
        ok(!exists(h.recordFile("T", SOURCE)))
    }

    @Test("a destination copy that changes just before placement keeps its record and the source")
    func changedCopyStays() throws {
        let h = try Self.splitCopies(), to = try h.account("T"), source = try readText(h.recordFile("P", SOURCE))
        var changes = 0
        let report = fn { args in
            if args.first == "move", args[1] == "0/1" {
                changes += 1
                try writeJSON(h.recordFile("T", SOURCE), .spread(try readJSON(h.recordFile("T", SOURCE)), ["title": Value("Renamed \(changes)")]))
            }
            return .undefined
        }
        let result = try move(try inventory([try h.account("P")], to, h.paths), to, h.paths, report)
        ok(changes > 0)
        eq(result["ok"], false)
        match(result["receipt"]["failed"][0]["error"], "destination copy changed since inventory")
        eq(try readText(h.recordFile("P", SOURCE)), source)
        eq(try readJSON(h.recordFile("T", SOURCE))["title"], Value("Renamed \(changes)"))
    }

    @Test("a placement that fails returns the destination's copy")
    func failedPlacementReturnsCopy() throws {
        let h = try Self.splitCopies(), before = try Self.originals(h), link = fs.link
        defer { fs.link = link }
        fs.link = { a, b in
            if b == h.recordFile("T", SOURCE) { throw EngineError("fixture link failed") }
            try link(a, b)
        }
        let result = try Self.moveSplit(h)
        eq(result["ok"], false)
        deq(try Self.originals(h), before)
    }

    @Test("a source that cannot retire returns the destination's copy")
    func keptSourceReturnsCopy() throws {
        let h = try Self.splitCopies(), before = try Self.originals(h), rename = fs.rename
        var placed = false
        defer { fs.rename = rename }
        fs.rename = { a, b in
            if a == h.recordFile("P", SOURCE) {
                if try readJSON(h.recordFile("T", SOURCE))["cliSessionId"] == Value(SOURCE) { placed = true }
                throw EngineError("fixture park failed")
            }
            try rename(a, b)
        }
        let result = try Self.moveSplit(h)
        ok(placed)
        eq(result["ok"], false)
        deq(try Self.originals(h), before)
    }

    static let HOOKS = [CrashHook.rename, .link, .writeFile, .unlink, .mkdir]

    @Test("a move killed at any step still returns both copies", arguments: HOOKS)
    func interruptedMove(_ hook: CrashHook) throws { try Self.interrupted("move", hook) }

    @Test("an undo killed at any step still returns both copies", arguments: HOOKS)
    func interruptedUndo(_ hook: CrashHook) throws { try Self.interrupted("undo", hook) }

    static func interrupted(_ phase: String, _ hook: CrashHook) throws {
        var step = 0, reached = true
        while reached {
            step += 1
            let h = try Self.splitCopies(), before = try Self.originals(h)
            if phase == "undo" { ok(try Self.moveSplit(h)["ok"]) }
            var seen = 0
            reached = try crashing(on: hook, when: { _ in seen += 1; return seen == step }) {
                if phase == "move" { _ = try Self.moveSplit(h) } else { _ = try undo(h.paths) }
            }
            try Self.settle(h)
            deq(try Self.originals(h), before, "\(phase) \(hook) step \(step)")
        }
        if hook == .rename { ok(step > 1) }
    }
}
