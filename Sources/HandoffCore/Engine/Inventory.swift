import Foundation

// Cloud inventory, rehoming decisions, the local plan, retained histories and the move inventory.

// Remote session statuses that count as open; private here so it cannot collide with Retire's REMOTE_OPEN.
fileprivate let OPEN_REMOTE_STATUSES: Set<String> = ["active", "paused"]
fileprivate func remoteOpenStatus(_ status: Value) -> Bool { status.asString.map { OPEN_REMOTE_STATUSES.contains($0) } ?? false }

// `a - b || c - d || …` used as a sort comparator: NaN and 0 fall through; a final NaN sorts as equal.
fileprivate func comparatorChain(_ ds: [Double]) -> Double {
    for d in ds.dropLast() where d != 0 && !d.isNaN { return d }
    let last = ds.last ?? 0
    return last.isNaN ? 0 : last
}

// A flatMap callback result: arrays are flattened one level, anything else is kept.
fileprivate func flatPart(_ v: Value) -> [Value] { v.isArray ? v.elements : [v] }

func cloudInventory(_ cloud: Value = .undefined, _ from: Value = .undefined, _ targets: Value = .undefined, _ move: Value = .undefined, _ cache: Value = .undefined, _ report: Value = .undefined, _ cutoff: Value = .undefined, _ liveSources: Value = .undefined, _ sessionIds: Value = .undefined, _ excludedIds: Value = .undefined, _ options: Value = .undefined) throws -> Value {
    let cutoff: Value = cutoff.isUndefined ? .null : cutoff
    let liveSources: Value = liveSources.isUndefined ? .newArray() : liveSources
    let sessionIds: Value = sessionIds.isUndefined ? .null : sessionIds
    let excludedIds: Value = excludedIds.isUndefined ? .newSet() : excludedIds
    let options: Value = options.isUndefined ? .newObject() : options
    let opts = InventoryOptions(options)
    if !cloud.truthy {
        let empty: Value = ["checked": false, "matches": [], "blocked": [], "waiting": [], "later": [], "client": .null]
        return empty
    }
    var account: Value = .undefined
    for candidate in from.elements where try sameAccount(candidate, cloud).truthy { account = candidate; break }
    if !account.truthy {
        let empty: Value = ["checked": false, "matches": [], "blocked": [], "waiting": [], "later": [], "client": cloud]
        return empty
    }
    let candidate = { (kind: String, row: Value, title: Value) throws -> Value in
        let remoteIds = Value.newSet(try remoteIdsOf(row).elements)
        let out: Value = ["kind": .string(kind), "id": row["id"], "title": title, "conversation": row["conversation"], "remoteIds": remoteIds, "row": row]
        return out
    }
    var candidates: [Value] = []
    for target in targets.elements { candidates.append(try candidate("existing", target, target["session"]["title"])) }
    for source in move.elements { candidates.append(try candidate("move", source, source["title"])) }
    var waitingCandidates = candidates
    for row in liveSources.elements { waitingCandidates.append(try candidate("source", row, row["title"])) }
    let listed: Value
    do {
        listed = try cloud["list"].call()
    } catch {
        let error = errorObject(error)
        let blockedRow: Value = ["id": .null, "title": "Remote Control", "account": account, "error": .string("cloud check failed: \(error["message"])"), "code": try memoryErrorCode(error)]
        let out: Value = [
            "checked": true,
            "matches": [],
            "blocked": [blockedRow],
            "later": [],
            "client": cloud,
            "account": cloud["account"],
            "org": cloud["org"],
            "source": account,
            "serial": Value(opts.serial.truthy),
            "isolatedId": opts.budgetRetry.truthy ? .null : .undefined,
        ]
        out["memory"] = try selectedMemory(Value.spread(options, ["cloud": cloud]))
        return out
    }
    let blocked = Value.newArray()
    let waiting = Value.newArray()
    let later = Value.newArray()
    let cutoffTime: Double? = cutoff.truthy ? toNumber(try milliseconds(cutoff)) : nil
    if cutoff.truthy, let t = cutoffTime, t < 0 { throw EngineError("pending move creation time is invalid") }
    let deferredOrder = { (id: Value) -> Double in
        let value = cache["data"]["remote"][id]["value"]["artifactDeferred"]
        return isSafeInteger(value) && toNumber(value) > 0 ? toNumber(value) : .infinity
    }
    let priority = Value.newMap((opts.budgetRetry ?? []).elements.enumerated().map { ($0.element, Value($0.offset)) })
    let retryOrder = { (id: Value) throws -> Double in
        let found = priority.get(try remoteId(id))
        return found.isUndefined ? .infinity : toNumber(found)
    }
    var firstPass: [Value] = []
    for session in listed.elements.map(RemoteSession.init) {
        if excludedIds.has(try remoteId(session.id)) { continue }
        if try sessionIds.truthy && !sessionIds.has(remoteId(session.id)) { continue }
        if !session.isBridge || !session.hasRemoteTag || !remoteOpenStatus(session.status) { continue }
        firstPass.append(session.raw)
    }
    var filtered: [Value] = []
    for session in firstPass.map(RemoteSession.init) {
        guard let cutoffTime else { filtered.append(session.raw); continue }
        let createdAt = toNumber(try milliseconds(session.createdAt))
        if createdAt > cutoffTime {
            later.push(["id": session.id ?? .null, "title": session.title ?? "Remote Control", "createdAt": session.createdAt])
            continue
        }
        if createdAt >= 0 { filtered.append(session.raw); continue }
        blocked.push(["id": session.id ?? .null, "title": session.title ?? "Remote Control", "account": account, "error": "Remote Control creation time is missing, check refused to widen the original move"])
    }
    let eligibleSessions = try stableSorted(filtered) { a, b in
        comparatorChain([try retryOrder(a["id"]) - retryOrder(b["id"]), deferredOrder(a["id"]) - deferredOrder(b["id"])])
    }
    let sessions: [Value] = opts.budgetRetry.truthy ? sliceArray(eligibleSessions, 0, 1) : eligibleSessions
    if opts.budgetRetry.truthy {
        for session in sliceArray(eligibleSessions, 1).map(RemoteSession.init) {
            waiting.push(["id": session.id, "title": or(session.title, "Untitled session"), "localId": .null, "code": "CLOUD_MEMORY_DEFERRED"])
        }
    }
    let matches = Value.newArray()
    let artifacts = try artifactBudget(opts.artifactLimit)
    var completed = 0
    var deferralSequence = sessions.reduce(0.0) { maximum, session in
        let order = deferredOrder(RemoteSession(session).id)
        return Swift.max(maximum, order.isFinite ? order : 0)
    }
    // Sessions are analyzed one at a time, so each artifact check runs after the previous one finished.
    if !sessions.isEmpty { _ = try progress(report, "cloud scan", Value(completed), Value(sessions.count)) }
    let analyze = { (session: Value) throws -> CloudOutcome in
        let listing = RemoteSession(session)
        let result: CloudOutcome
        do {
            result = try { () throws -> CloudOutcome in
                let sessionId = try wireRemoteId(listing.id)
                let named = candidates.filter { $0["title"] === listing.title }
                let linked = candidates.filter { $0["remoteIds"].has(sessionId) }
                let detail = try cloud["session"].call(listing.id)
                if remoteOpenStatus(detail["status"]), try remoteOpen(detail).truthy {
                    let local = waitingCandidates.filter { $0["remoteIds"].has(sessionId) }
                    let same: Value = ValueSet(local.map { $0["id"] }).size == 1 ? local[0] : .null
                    let recordId: Value = same.truthy ? try desktopRecordOf(same["row"])["sessionId"] : .null
                    let row: Value = ["id": listing.id, "title": or(listing.title, "Untitled session"), "localId": same["id"] ?? .null, "recordId": recordId]
                    return .waiting(row)
                }
                if linked.count > 1 { return .blocked(["id": listing.id, "title": listing.title, "account": account, "error": "multiple local targets carry the Remote Control id"]) }
                _ = try assertRemoteIdle(detail)
                let signature = Value(sha(stable(["id": listing.id, "updatedAt": listing.updatedAt, "lastEventAt": detail["last_event_at"], "status": detail["status"]])))
                var remote = try cacheLookup(cache, "remote", listing.id, signature)
                var remoteConversation = remote["conversation"]
                let refresh = { () throws in
                    let rows = try stableRemoteRows(cloud, listing.id)["rows"]
                    let current = try conversationFromRows(rows)
                    if remoteConversation.truthy && sha(stable(current)) != sha(stable(remoteConversation)) { throw EngineError("Remote Control history changed since cached analysis") }
                    remoteConversation = current
                    remote = ["conversation": current, "events": try remoteEvents(rows)]
                    _ = try cacheStore(cache, "remote", listing.id, signature, remote)
                }
                if !remoteConversation.truthy { try refresh() }
                let findCovered = { (items: [Value]) throws -> [Value] in
                    var out: [Value] = []
                    for candidate in items {
                        let matchMode = try conversationMatch(remoteConversation, candidate["conversation"])
                        if matchMode.truthy { out.append(Value.spread(candidate, ["matchMode": matchMode])); continue }
                        var retained: Value = .undefined
                        for h in candidate["row"]["retainedHistories"].elements {
                            var bound = false
                            for owner in h["bindings"].elements where owner["id"] === sessionId {
                                if try sameAccount(owner, account).truthy { bound = true; break }
                            }
                            if bound, try conversationMatch(remoteConversation, h["conversation"]).truthy { retained = h; break }
                        }
                        if retained.truthy {
                            out.append(Value.spread(candidate, ["matchMode": try conversationMatch(remoteConversation, retained["conversation"]), "retained": retained]))
                        }
                    }
                    return out
                }
                let eligible = remoteConversation.length >= 4 ? candidates : unique(named + linked)
                let covered = try findCovered(eligible)
                let linkedCovered = covered.filter { $0["remoteIds"].has(sessionId) }
                let verified = linkedCovered.count == 1 ? linkedCovered : covered
                if verified.count > 1 { return .blocked(["id": listing.id, "title": listing.title, "account": account, "error": "multiple verified local target histories"]) }
                if verified.count == 1 { return .match(["session": session, "target": verified[0], "conversationSha": Value(sha(stable(remoteConversation))), "account": account]) }
                let anchors = !linked.isEmpty ? linked : named
                let base: Value = anchors.count == 1 ? anchors[0] : .null
                let record: Value = base.truthy ? try desktopRecordOf(base["row"]) : base
                let anchored: Bool = try base.truthy && (!linked.isEmpty || conversationAnchored(remoteConversation, base["conversation"], 8).truthy)
                var artifactLinked = false
                if base.truthy && !linked.isEmpty {
                    let ids = try base["row"]["artifactBridgeIds"] ?? remoteIdsOf(Value.spread(base["row"], ["members": []]))
                    artifactLinked = ids.includes(sessionId)
                }
                if artifactLinked || anchored && (base["row"]["taskOwned"].truthy || record["scheduledTaskId"].truthy || record["notifySessionId"].truthy) {
                    let selected = base
                    var retrySignature: Value = .undefined, fullBudget = false, checked = false
                    var deferredAt: Double? = nil
                    var settled: CloudOutcome? = nil
                    do {
                        if !linked.isEmpty && !artifactLinked { throw EngineError(try artifactError("the retained parent history cannot be verified")) }
                        if !remote["events"].isArray { try refresh() }
                        fullBudget = artifacts["used"] === 0
                        deferredAt = deferredOrder(listing.id)
                        let inputs = try artifactInputs(selected["row"])
                        retrySignature = Value(sha(stable(["engine": try artifactEngine(), "limit": artifacts["limit"], "remote": signature, "id": selected["id"], "record": selected["row"]["recordSemantic"], "files": inputs["fingerprints"]])))
                        let previous = remote["artifactFailure"]
                        if opts.automatic.truthy && previous["signature"] === retrySignature { throw EngineError(try artifactError("unchanged inputs still exceed the supplemental read limits", previous["code"])) }
                        remote.removeKey("artifactFailure")
                        remote.removeKey("artifactDeferred")
                        checked = true
                        let proof = try supplementalCoverage(remote["events"], selected["row"], artifacts, inputs)
                        if proof.truthy { settled = .match(["session": session, "target": Value.spread(selected, proof), "conversationSha": Value(sha(stable(remoteConversation))), "account": account]) }
                    } catch {
                        let error = errorObject(error)
                        if checked && retrySignature.truthy {
                            if error["code"] === "CLOUD_ARTIFACT_LINE_LIMIT" || error["code"] === "CLOUD_ARTIFACT_BUDGET" && fullBudget {
                                remote["artifactFailure"] = ["signature": retrySignature, "code": error["code"]]
                            } else if error["code"] === "CLOUD_ARTIFACT_BUDGET" {
                                if let d = deferredAt, d.isFinite { remote["artifactDeferred"] = Value(d) } else { deferralSequence += 1; remote["artifactDeferred"] = Value(deferralSequence) }
                            }
                        }
                        let typed = error["code"].asString?.hasPrefix("CLOUD_ARTIFACT_") ?? false
                        settled = .blocked(["id": listing.id, "title": listing.title, "account": account, "code": typed ? error["code"] : "CLOUD_ARTIFACT_UNCERTAIN",
                                            "error": typed ? error["message"] : "Supplemental cloud coverage is uncertain: local artifacts could not be verified"])
                    }
                    // finally
                    if checked { _ = try cacheStore(cache, "remote", listing.id, signature, remote) }
                    if let settled { return settled }
                }
                return .blocked(["id": listing.id, "title": listing.title, "account": account, "code": "CLOUD_UNPROVEN", "error": .string("not proven to be on this Mac, kept in \(account["label"])")])
            }()
        } catch {
            let error = errorObject(error)
            do {
                result = .blocked(["id": listing.id, "title": listing.title, "account": account, "code": try memoryErrorCode(error), "error": .string("Remote Control history unreadable: \(error["message"])")])
            } catch {
                completed += 1
                _ = try progress(report, "cloud scan", Value(completed), Value(sessions.count))
                throw error
            }
        }
        // finally
        completed += 1
        _ = try progress(report, "cloud scan", Value(completed), Value(sessions.count))
        return result
    }
    var at = 0
    while at < sessions.count {
        let size = opts.serial.truthy ? 1 : (try selectedMemory(Value.spread(options, ["cloud": cloud]))["parallel"].call()).asInt ?? 0
        var batch: [CloudOutcome] = []
        for session in sliceArray(sessions, at, at + size) { batch.append(try analyze(session)) }
        at += batch.count
        for result in batch {
            switch result {
            case .match(let match): matches.push(match)
            case .waiting(let row): waiting.push(row)
            case .blocked(let row): blocked.push(row)
            }
        }
    }
    let out: Value = [
        "checked": true, "matches": matches, "blocked": blocked, "waiting": waiting, "later": later, "client": cloud,
        "account": cloud["account"], "org": cloud["org"], "source": account, "artifacts": artifacts, "serial": Value(opts.serial.truthy),
    ]
    let plan = CloudPlan(out)
    plan.isolatedId = opts.budgetRetry.truthy ? try remoteId(sessions.first?["id"] ?? .undefined) : .undefined
    plan.memory = try selectedMemory(Value.spread(options, ["cloud": cloud]))
    return out
}

let FILENAME_TAKEN = "target Desktop filename collision"

// The destination's copy of this session, when the source provably continues it: the source lists that copy's
// transcript among its earlier ones and was active more recently.
func olderCopy(_ row: MoveSource, in dest: Account) throws -> DesktopSession? {
    let name = path.basename(row.file.description), record = row.desktopRecord
    guard let copy = dest.sessions.first(where: { path.basename($0.file) == name }), let id = copy.id else { return nil }
    let old = copy.record
    if row.taskFamily.truthy || dest.taskRegistry.notifies(old.sessionId) { return nil }
    if [record, old].contains(where: { $0.scheduledTaskId.truthy || $0.notifySessionId.truthy }) { return nil }
    guard record.sessionId.truthy, old.sessionId === record.sessionId, DesktopSession(row.raw).activeAt > copy.activeAt else { return nil }
    guard try priorSessions(record.raw).includes(Value(id)), try !priorSessions(old.raw).includes(row.id) else { return nil }
    return try replaceable(copy.file, old) ? copy : nil
}

func replaceable(_ file: String, _ record: DesktopRecord) throws -> Bool {
    !record.bridgeSessionIds["length"].truthy && !exists(Value("\(file).tmp"))
}

func rehomeReason(_ source: Value = .undefined, _ to: Value = .undefined, _ targetIds: Value = .undefined, _ targetNames: Value = .undefined) throws -> Value {
    let row = MoveSource(source), dest = Account(to), family = row.taskFamily, record = row.desktopRecord
    if family["error"].truthy || row.account.taskError.truthy || dest.taskError.truthy {
        return family["error"] ?? row.account.taskError ?? dest.taskError
    }
    if ValueSet(source["members"].elements.map { $0["transcript"] }).size > 1 { return "multiple compatible source versions require merging" }
    if row.account.same(dest) { return "source and destination are the same" }
    if !row.isSole && row.isInvalid { return .string("\(row.invalid) unparseable lines") }
    if !row.isSole && row.conflicts.truthy { return .string("\(row.conflicts) conflicting duplicate uuids") }
    if !row.isSole && !row.isComparable { return "history cannot be compared safely" }
    if !family.truthy && !row.coldRun.truthy && record.scheduledTaskId.truthy { return "scheduled task owns the Desktop record" }
    if !family.truthy && record.notifySessionId.truthy { return "notification route owns the Desktop record" }
    if !family.truthy && row.taskOwned { return "scheduled task registry owns the Desktop record" }
    if targetIds.has(row.id) { return "target session id collision" }
    if try targetNames.has(.string(path.basename(row.file.description))) && olderCopy(row, in: dest) == nil { return .string(FILENAME_TAKEN) }
    if row.members.contains(where: \.hasWorker) { return .string(WORKER_OWNS) }
    if row.schedulerBusy.truthy { return .string(SCHEDULER_OWNS) }
    return .null
}

func localPlan(_ pending: Value = .undefined, _ to: Value = .undefined) throws -> Value {
    let pendingRows = pending.elements, dest = Account(to)
    func recordId(_ row: Value) -> Value { MoveSource(row).desktopRecord.sessionId }
    func parentId(_ row: Value) -> Value { MoveSource(row).parentId(in: dest) }
    let targetIds = ValueSet(dest.sessions.map { $0.raw["id"] }.filter { $0.truthy })
    let targetNames = ValueSet(dest.sessions.map { Value(path.basename($0.file)) } + dest.unreadable.map { Value(path.basename($0.description)) })
    let reasons = ValueMap()
    for source in pendingRows { reasons.set(source, try rehomeReason(source, to, .set(targetIds), .set(targetNames))) }
    // Only the newest source may replace a destination copy, even while its worker holds it back.
    var claims: [String: Value] = [:]
    for source in pendingRows where !reasons.get(source).truthy || reasons.get(source) === .string(WORKER_OWNS) || reasons.get(source) === .string(SCHEDULER_OWNS) {
        guard let copy = try olderCopy(MoveSource(source), in: dest) else { continue }
        guard let claimed = claims[copy.file] else { claims[copy.file] = source; continue }
        let newer = DesktopSession(source).activeAt > DesktopSession(claimed).activeAt
        reasons.set(newer ? claimed : source, .string(FILENAME_TAKEN))
        if newer { claims[copy.file] = source }
    }
    for family in ValueSet(pendingRows.map { $0["taskFamily"] }.filter { $0.truthy }).values {
        let members = pendingRows.filter { $0["taskFamily"] === family }
        let hardReason = { (row: Value) -> Bool in
            let reason = reasons.get(row)
            return reason.truthy && !(reason === .string(WORKER_OWNS) || reason === .string(SCHEDULER_OWNS))
        }
        let blocker = members.first(where: hardReason) ?? members.first(where: { reasons.get($0).truthy })
        if let blocker {
            for row in members where !hardReason(row) {
                let reason = reasons.get(blocker)
                reasons.set(row, hardReason(blocker) ? .string("\(TASK_FAMILY_BLOCKED) \(or(blocker["title"], recordId(blocker))): \(reason)") : reason)
            }
        }
    }
    let availableParents = ValueSet(dest.sessions.map { $0.record.sessionId }.filter { $0.truthy })
    var added = true
    while added {
        added = false
        for source in pendingRows {
            if reasons.get(source).truthy || availableParents.has(recordId(source)) { continue }
            if !parentId(source).truthy || availableParents.has(parentId(source)) {
                availableParents.add(recordId(source))
                added = true
            }
        }
    }
    for source in pendingRows where MoveSource(source).taskFamily.truthy && !availableParents.has(recordId(source)) {
        for row in pendingRows.filter({ MoveSource($0).taskFamily === MoveSource(source).taskFamily }) where !reasons.get(row).truthy { reasons.set(row, .string(PARENT_MISSING)) }
    }
    let blocked = Value.newArray()
    var move: [Value] = []
    for source in pendingRows {
        let reason = or(reasons.get(source), !availableParents.has(recordId(source)) ? .string(PARENT_MISSING) : .null)
        if reason.truthy { blocked.push(Value.spread(source, ["error": reason])) }
        else {
            MoveSource(source).strategy = "rehome"
            MoveSource(source).replaces = try olderCopy(MoveSource(source), in: dest)?.raw ?? .null
            move.append(source)
        }
    }
    var ordered: [Value] = []
    var pendingMove = move
    let landedRecords = ValueSet(dest.sessions.map { $0.record.sessionId }.filter { $0.truthy })
    while !pendingMove.isEmpty {
        guard let at = pendingMove.firstIndex(where: { !parentId($0).truthy || landedRecords.has(parentId($0)) }) else {
            throw EngineError("parent ordering invariant failed")
        }
        let next = pendingMove.remove(at: at)
        ordered.append(next)
        landedRecords.add(recordId(next))
    }
    move = ordered
    return ["move": move.value, "blocked": blocked]
}

func retainedHistories(_ target: Value = .undefined, _ ctx: Value = .undefined, _ options: Value = .undefined, _ owners: Value = .undefined, _ enabled: Value = .undefined) throws -> Value {
    let opts = InventoryOptions(options)
    let cloudBridgeIds = opts.cloudBridgeIds, dest = MoveTarget(target)
    dest.artifactBridgeIds = unique(try remoteIdsOf(target).elements + (cloudBridgeIds.get(dest.id) ?? []).elements.map(remoteId).filter { $0.truthy }).value
    if !enabled.truthy { return .undefined }
    let priorIds = unique(try priorSessions(desktopRecordOf(target)).elements.filter { id in
        guard let s = id.asString else { return false }
        return UUID.test(s) && id !== dest.id
    })
    let remembered = ([dest.id] + priorIds).flatMap { id in flatPart(cloudBridgeIds.get(id) ?? []) }
    if !remembered.isEmpty {
        dest.bridgeIds = unique((dest.bridgeIds ?? []).elements + (try remembered.map(remoteId)).filter { $0.truthy }).value
    }
    for id in priorIds {
        let transcript = path.join(path.dirname(dest.transcript.description), "\(id).jsonl")
        if !ctx["index"].get(id).includes(.string(transcript)) { continue }
        do {
            let canonicalTranscript = try mappedPath(.string(transcript))
            let before = try artifactStat(canonicalTranscript)
            let detail = try history(id, .string(transcript), ctx, desktopRecordOf(target)["cwd"])
            if !detail["comparable"].truthy { continue }
            if try artifactStat(canonicalTranscript).signature !== before.signature { continue }
            if Value(sha(try readRegular(canonicalTranscript, before.signature))) !== detail["contentSha"] { continue }
            if try mappedPath(.string(transcript)) !== canonicalTranscript { continue }
            // Bridge owners grouped by id.
            let groups = ValueMap()
            for owner in detail["bridgeOwners"].elements {
                let key = owner["id"]
                if groups.has(key) { groups.get(key).push(owner) } else { groups.set(key, [owner]) }
            }
            var native: [Value] = []
            for copies in groups.values {
                let owner = copies[0]
                if copies.length == 1 && owner["id"].truthy && owner["sessionId"] === id {
                    var owned = false
                    for source in owners.elements where try sameAccount(owner, source).truthy { owned = true; break }
                    if owned { native.append(owner) }
                }
            }
            let cloud = opts.cloud
            let bindings = native + (try (cloudBridgeIds.get(id) ?? []).elements.map(remoteId)).filter { $0.truthy }.map { bridgeId -> Value in
                ["id": bridgeId, "account": cloud["account"], "org": cloud["org"]]
            }
            let bridgeIds = unique(bindings.map { $0["id"] })
            if bridgeIds.isEmpty { continue }
            dest.bridgeIds = unique((dest.bridgeIds ?? []).elements + bridgeIds).value
            if dest.retainedHistories.nullish { dest.retainedHistories = [] }
            dest.retainedHistories.push([
                "transcript": .string(transcript), "canonicalTranscript": canonicalTranscript, "fingerprint": before.signature,
                "contentSha": detail["contentSha"], "conversation": detail["conversation"], "bindings": bindings.value,
            ])
        } catch {}
    }
    return .undefined
}

public func inventory(_ from: Value = .undefined, _ to: Value = .undefined, _ paths: Value = .undefined, _ report: Value = .undefined, _ options: Value = .undefined) throws -> Value { try inventory(from, to, DataLayout(paths), report, options) }
func inventory(_ from: Value = .undefined, _ to: Value = .undefined, _ paths: DataLayout, _ report: Value = .undefined, _ options: Value = .undefined) throws -> Value {
    let report = fnOr(report)
    let options: Value = options.isUndefined ? .newObject() : options
    let opts = InventoryOptions(options)
    let check = { () throws in
        if !opts.check.nullish { try opts.check.call() }
        try selectedMemory(options)["check"].call()
    }
    try check()
    let requestedAt = opts.requestedAt ?? .string(isoNow())
    let cloudRequested = opts.cloudRequested === true || opts.cloud.truthy
    let sources = from.elements.map(Account.init), target = Account(to)
    let workTotal = sources.reduce(0) { $0 + $1.sessions.count } + target.sessions.count
    var completed = 0
    _ = try progress(report, "scan", Value(completed), Value(workTotal))
    let cache = try openAnalysisCache(paths, Value(opts.writeCache === true))
    let ctxIndex = try index(Value(paths.pool))
    let ctx: Value = ["index": ctxIndex, "scans": .newMap(), "workers": try workers(opts.processes), "cache": cache]
    try check()
    let soleRecord = { (s: Value) throws -> Bool in
        let record = MoveSource(s).desktopRecord
        guard s["shared"] === false && !record.forkedFromSessionId.truthy else { return false }
        for id in try priorSessions(record.raw).elements where id !== s["id"] && ctx["index"].has(id) { return false }
        return true
    }
    let analyzed = ValueMap()
    let missing = Value.newArray()
    let unreadable = Value.newArray()
    let rejected = Value.newArray()
    let found = Value.newArray()
    var total = 0
    for source in sources {
        let account = source.raw
        total += source.unreadable.count
        for file in source.unreadable { unreadable.push(["file": file, "account": account]) }
        for session in source.sessions {
            let s = session.raw
            try check()
            total += 1
            let scan = { () throws in
                guard let id = session.id else { missing.push(s); return }
                let transcript = try locate(ctx["index"], Value(id), session.cwd)
                if !transcript.truthy { missing.push(s); return }
                do {
                    var detail = analyzed.get(transcript)
                    if !detail.truthy {
                        var historyDetail: Value
                        do { historyDetail = try history(Value(id), transcript, ctx, session.cwd) } catch {
                            if !(try soleRecord(s)) { throw error }
                            historyDetail = .undefined
                        }
                        let base: Value = try historyDetail ?? Value.spread(["roots": .newSet(), "events": .newMap(), "conversation": []], scanLineage(ctx, transcript))
                        let transcriptFingerprint = try fingerprint(transcript, cache)
                        let sidecar = try sidecars(transcript, Value(id), cache)
                        detail = Value.spread(base, ["transcriptFingerprint": transcriptFingerprint, "sidecar": sidecar])
                        analyzed.set(transcript, detail)
                    }
                    if detail["contentSha"].truthy && !detail["roots"]["size"].truthy && !detail["invalid"].truthy { missing.push(s); return }
                    let recordId = session.record.sessionId
                    let taskOwned = Value(source.taskRegistry.notifies(recordId))
                    let worker = try ownsWorker(ctx["workers"], Value(id), recordId)
                    let recordSha = Value(sha(try readFile(Value(session.file))))
                    let semantic = try recordSemantic(session.record.raw)
                    let source = Value.spread(s, ["account": account, "transcript": transcript], detail,
                                              ["taskOwned": taskOwned, "worker": worker, "recordSha": recordSha, "recordSemantic": semantic])
                    if try validDesktopRecord(source).truthy {
                        _ = try retainedHistories(source, ctx, options, [account], Value(cloudRequested))
                        found.push(source)
                    } else { rejected.push(Value.spread(s, ["account": account, "error": "Desktop record identity is invalid"])) }
                } catch {
                    rejected.push(Value.spread(s, ["account": account, "error": errorObject(error)["message"]]))
                }
            }
            do { try scan() } catch {
                completed += 1
                _ = try progress(report, "scan", Value(completed), Value(workTotal))
                try check()
                throw error
            }
            completed += 1
            _ = try progress(report, "scan", Value(completed), Value(workTotal))
            try check()
        }
    }
    for file in target.unreadable { unreadable.push(["file": file, "account": to, "target": true]) }
    let families = try taskFamilies(from, to, found)
    for family in families.elements {
        let busy = try schedulerBusy(paths, [family["from"], family["to"]], ctx["workers"]["rows"])
        for row in found.elements.map(MoveSource.init) where row.taskFamily === family { row.schedulerBusy = busy }
    }
    let targets = Value.newArray()
    for session in target.sessions {
        let s = session.raw
        try check()
        let scan = { () throws in
            guard let id = session.id else { return }
            let transcript = try locate(ctx["index"], Value(id), session.cwd)
            do {
                let detail: Value = transcript.truthy ? try history(Value(id), transcript, ctx, session.cwd) : .null
                if detail["roots"]["size"].truthy {
                    let recordId = session.record.sessionId
                    let head: Value = ["record": recordId, "id": Value(id)]
                    let taskOwned = Value(target.taskRegistry.notifies(recordId))
                    let worker = try ownsWorker(ctx["workers"], Value(id), recordId)
                    let transcriptFingerprint = try fingerprint(transcript, cache)
                    let sidecar = try sidecars(transcript, Value(id), cache)
                    let recordSha = Value(sha(try readFile(Value(session.file))))
                    let semantic = try recordSemantic(session.record.raw)
                    let target = Value.spread(head, detail, [
                        "session": s, "account": to, "taskOwned": taskOwned, "worker": worker, "transcript": transcript,
                        "transcriptFingerprint": transcriptFingerprint, "sidecar": sidecar, "recordSha": recordSha, "recordSemantic": semantic,
                    ])
                    if try validDesktopRecord(target).truthy {
                        _ = try retainedHistories(target, ctx, options, opts.cloud.truthy ? [opts.cloud] : from, Value(cloudRequested))
                        targets.push(target)
                    } else { rejected.push(["id": Value(id), "title": session.title, "account": to, "target": true, "error": "Desktop record identity is invalid"]) }
                }
            } catch {
                rejected.push(["id": Value(id), "title": session.title, "account": to, "target": true, "error": errorObject(error)["message"]])
            }
        }
        do { try scan() } catch {
            completed += 1
            _ = try progress(report, "scan", Value(completed), Value(workTotal))
            try check()
            throw error
        }
        completed += 1
        _ = try progress(report, "scan", Value(completed), Value(workTotal))
        try check()
    }
    let forked = ValueSet((found.elements + targets.elements).flatMap { flatPart($0["lineage"] ?? []) })
    for source in found.elements.map(MoveSource.init) {
        source.sole = Value(try soleRecord(source.raw) && !source.lineage["length"].truthy && !forked.has(source.id))
    }
    let requiredParents = Value.newSet(found.elements.map { MoveSource($0).desktopRecord.forkedFromSessionId }.filter { $0.truthy })
    let ranked = stableSorted(found.elements) { a, b in
        comparatorChain([
            toNumber(b["roots"]["size"]) - toNumber(a["roots"]["size"]),
            toNumber(b["activeAt"]) - toNumber(a["activeAt"]),
            toNumber(a["forks"]) - toNumber(b["forks"]),
            toNumber(a["createdAt"]) - toNumber(b["createdAt"]),
        ])
    }
    var reps: [Value] = []
    for source in ranked {
        var at = -1
        search: for (i, candidate) in reps.enumerated() {
            if try !historyIncluded(source, candidate).truthy && !historyIncluded(candidate, source).truthy { continue }
            for member in candidate["members"].elements {
                if try !canShareRecord(member, source, requiredParents).truthy || !sidecarsAgree(MoveSource(member).sidecar, MoveSource(source).sidecar).truthy { continue search }
            }
            at = i
            break
        }
        if at >= 0 {
            let prior = reps[at]
            let members = Value(prior["members"].elements + [source])
            let fullest = try historyIncluded(prior, source).truthy && !(try historyIncluded(source, prior)).truthy ? source : prior
            reps[at] = Value.spread(fullest, ["members": members])
        } else {
            reps.append(Value.spread(source, ["members": [source]]))
        }
    }
    let covering = { (s: Value) throws -> Value in
        for target in targets.elements.map(MoveTarget.init) where target.recordId.truthy {
            var all = true
            for member in MoveSource(s).members {
                let recordId = member.desktopRecord.sessionId
                let ok = try included(member.raw, target.raw).truthy && (!requiredParents.has(recordId) || target.recordId === recordId)
                if !ok { all = false; break }
            }
            if all { return target.raw }
        }
        return .null
    }
    let there = Value.newArray()
    let pending = Value.newArray()
    for s in reps {
        let covered = try covering(s), source = MoveSource(s)
        if covered.truthy {
            source.cloudTargetId = covered["id"]
            there.push(s)
        } else { pending.push(s) }
    }
    let plan = try localPlan(pending, to)
    let move = plan["move"], blocked = plan["blocked"]
    let rootOwner = ValueMap(), divergent = ValueSet()
    for row in reps {
        for root in row["roots"].elements {
            let prior = rootOwner.get(root)
            if prior.truthy { divergent.add(prior); divergent.add(row) }
            else { rootOwner.set(root, row) }
        }
    }
    let apart = divergent.size
    let cloudCutoff = opts.cloudCutoff ?? (cloudRequested ? requestedAt : .null)
    let brokenTasks = (sources + [target]).first { $0.taskError.truthy }
    if opts.cloud.truthy, let brokenTasks { throw EngineError(brokenTasks.taskError.description) }
    let cloudPlan = try cloudInventory(opts.cloud, from, targets, opts.cloudTargetOnly.truthy ? [] : move, cache, report, cloudCutoff, found, opts.cloudSessionIds, opts.cloudExcludedIds, options)
    let retiring = Value.newSet((move.elements + there.elements).flatMap { MoveSource($0).members.map(\.file) })
    let links = try sourceCloudLinks(Value(move.elements + there.elements))
    var cloudCheckAccounts: [Value] = []
    for account in from.elements {
        if try (CloudPlan(cloudPlan).checked.truthy && sameAccount(account, cloudPlan).truthy) || localCloudPending(account, retiring).truthy {
            cloudCheckAccounts.append(try accountRef(account))
            continue
        }
        let sessionIds = try linkedCloudIds(links, account)
        if sessionIds.length > 0 { cloudCheckAccounts.append(Value.spread(try accountRef(account), ["sessionIds": sessionIds])) }
    }
    do {
        try check()
        _ = try saveAnalysisCache(cache)
        try check()
    } catch {
        let errorValue = errorObject(error)
        let plan = CloudPlan(cloudPlan), isolatedId = plan.isolatedId
        if errorValue["code"] === "CLOUD_MEMORY_BUDGET" && isolatedId.truthy {
            var hit = false
            for match in plan.matches.elements where try remoteId(match["session"]["id"]) === isolatedId { hit = true; break }
            if !hit {
                for row in plan.blocked.elements where row["code"] === "CLOUD_MEMORY_BUDGET" {
                    if try remoteId(row["id"]) === isolatedId { hit = true; break }
                }
            }
            if hit { errorValue["budgetWork"] = ["id": isolatedId, "waiting": plan.waiting] }
        }
        throw error
    }
    let out: Value = [
        "total": Value(total),
        "missing": missing,
        "unreadable": unreadable,
        "rejected": rejected,
        "blocked": blocked,
        "twice": Value(found.length - reps.count),
        "apart": Value(apart),
        "there": there,
        "move": move,
        "targets": targets,
        "sources": found,
        "from": Value(sources.map { $0.raw["label"] }),
    ]
    let result = MovePlan(out), cloud = CloudPlan(cloudPlan)
    result.fromAccounts = Value(try from.elements.map { try accountRef($0) })
    result.cloudCheckAccounts = cloudCheckAccounts.value
    let cloudSettled = cloud.checked.truthy && !(cloud.blocked.length > 0) && !cloud.waiting["length"].truthy
    result.pendingCloud = cloudRequested ? Value(cloudCheckAccounts.count - (cloudSettled ? 1 : 0)) : 0
    result.toAccount = try accountRef(to)
    result.requestedAt = requestedAt
    result.cloudRequested = Value(cloudRequested)
    result.cloudError = opts.cloudError ?? .null
    result.cacheStats = cache["stats"]
    result.cloud = cloudPlan
    if opts.inspect.nullish {
        result.inspect = Value { _ in try opts.processes ?? processTable(Value(paths.claudeApp)) }
    } else {
        result.inspect = opts.inspect
    }
    return out
}
