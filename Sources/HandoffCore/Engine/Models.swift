import Foundation

// Typed views over the engine's objects. Each keeps the object as its storage: Desktop's records carry fields the
// engine never reads and must write back unchanged, and results go out as JSON with their keys in a fixed order.

// A Desktop session record, `local_<id>.json` in an account's records folder.
struct DesktopRecord {
    let raw: Value
    init(_ raw: Value) { self.raw = raw }
    // Ids stay values: they are compared with ids from other JSON, and an empty string is as absent as a missing key.
    var sessionId: Value { raw["sessionId"] }
    var cliSessionId: Value { raw["cliSessionId"] }
    var cwd: Value { raw["cwd"] }
    var title: Value { raw["title"] }
    var isArchived: Bool { raw["isArchived"] === true }
    var forkedFromSessionId: Value { raw["forkedFromSessionId"] }
    var scheduledTaskId: Value { raw["scheduledTaskId"] }
    var notifySessionId: Value { raw["notifySessionId"] }
}

// A Desktop session as accounts() lists it: the record file, the record and the fields read from it.
struct DesktopSession {
    let raw: Value
    init(_ raw: Value) { self.raw = raw }

    init(file: Value, record: Value) {
        raw = [
            "file": file,
            "id": UUID.test((record["cliSessionId"] ?? "").description) ? record["cliSessionId"] : .null,
            "cwd": record["cwd"] ?? "",
            "title": record["title"] ?? "",
            "archived": Value(record["isArchived"] === true),
            "createdAt": record["createdAt"] ?? 0,
            "activeAt": record["lastActivityAt"] ?? 0,
            "focusedAt": record["lastFocusedAt"] ?? 0,
            "record": record,
        ]
    }

    var file: String { raw["file"].description }
    // The Claude Code session id, when the record names a valid one.
    var id: String? { raw["id"].asString }
    var cwd: Value { raw["cwd"] }
    var title: Value { raw["title"] }
    var activeAt: Double { toNumber(raw["activeAt"]) }
    var focusedAt: Double { toNumber(raw["focusedAt"]) }
    var record: DesktopRecord { DesktopRecord(raw["record"]) }
    var workingDirectories: [String] { [raw["cwd"], raw["record"]["originCwd"]].compactMap(\.asString).filter { !$0.isEmpty } }
}

// Anything that names an account and org pair.
protocol AccountKey {
    var raw: Value { get }
}

extension AccountKey {
    var accountId: Value { raw["account"] }
    var orgId: Value { raw["org"] }
    func same(_ other: some AccountKey) -> Bool { raw.truthy && other.raw.truthy && accountId === other.accountId && orgId === other.orgId }
}

// An account and org pair as accounts() lists it.
struct Account: AccountKey {
    let raw: Value
    init(_ raw: Value) { self.raw = raw }
    var dir: String { raw["dir"].description }
    var label: String {
        get { raw["label"].description }
        nonmutating set { raw["label"] = Value(newValue) }
    }
    var stats: String {
        get { raw["stats"].description }
        nonmutating set { raw["stats"] = Value(newValue) }
    }
    var active: Bool {
        get { raw["active"].truthy }
        nonmutating set { raw["active"] = Value(newValue) }
    }
    var orgName: Value { raw["orgName"] }
    var activeAt: Double { toNumber(raw["activeAt"]) }
    var sessions: [DesktopSession] { raw["sessions"].elements.map(DesktopSession.init) }
    var unreadable: [Value] { raw["unreadable"].elements }
    var isEmpty: Bool { raw["sessions"].length == 0 && raw["unreadable"].length == 0 }
    var taskError: Value { raw["taskError"] }
    var taskRegistry: TaskRegistry { TaskRegistry(raw["taskSessions"]) }
    // Every session in the folder, when accounts() narrowed `sessions`.
    var allSessions: Value { raw["allSessions"] ?? raw["sessions"] }
}

// An account and org pair that is not a full account row: a folder found on disk, a login, a receipt's namespace.
struct AccountPair: AccountKey {
    let raw: Value
    init(_ raw: Value) { self.raw = raw }
}

// Who Desktop is signed in as, read from its log: a known account and org, or why it is not known.
struct Identity: AccountKey {
    let raw: Value
    init(_ raw: Value) { self.raw = raw }
    // known, unknown or logged-out.
    var state: Value { raw["state"] }
    var isKnown: Bool { state === "known" }
    func isLogin(of account: some AccountKey) -> Bool { account.accountId.truthy && account.accountId === accountId && (state.nullish || isKnown) }
}

// A scheduled-task registry (scheduled-tasks.json). taskSessions() returns it as the set of record ids its tasks
// notify, with the parsed file, or null when there is none, attached as `registry`.
struct TaskRegistry {
    let raw: Value
    init(_ raw: Value) { self.raw = raw }
    var data: Value { raw["registry"] }
    var tasks: Value { data["scheduledTasks"] ?? Value.newArray() }
    // One of the per-task state maps (TASK_STATE_KEYS), keyed by task id.
    func state(_ key: String) -> Value { data[key] ?? Value.newObject() }
    func notifies(_ recordId: Value) -> Bool { raw.has(recordId) }
}

// A row that belongs to a Desktop record: a session, an inventory source (which carries the session's fields) or an
// inventory target (which nests the session and keeps only the record's id in `record`).
protocol RecordHolder {
    var raw: Value { get }
}

extension RecordHolder {
    var desktopRecord: DesktopRecord { DesktopRecord(raw["session"]["record"] ?? raw["record"] ?? Value.newObject()) }
    var desktopFile: Value { raw["session"]["file"] ?? raw["file"] }
}


// A source session in an inventory: the DesktopSession's fields merged with its account, transcript and history
// analysis, plus the fields planning adds. Copies of one history are grouped as one row listing them in `members`.
struct MoveSource: RecordHolder {
    let raw: Value
    init(_ raw: Value) { self.raw = raw }
    var sole: Value {
        get { raw["sole"] }
        nonmutating set { raw["sole"] = newValue }
    }
    var lineage: Value { raw["lineage"] }
    var id: Value { raw["id"] }
    var file: Value { raw["file"] }
    var account: Account { Account(raw["account"]) }
    // Counts of unparseable lines and conflicting duplicate uuids, when any.
    var invalid: Value { raw["invalid"] }
    var conflicts: Value { raw["conflicts"] }
    var isInvalid: Bool { invalid.truthy }
    var isComparable: Bool { raw["comparable"].truthy }
    // The only record for its history, so it can move even when the history cannot be compared.
    var isSole: Bool { raw["sole"].truthy }
    var coldRun: Value {
        get { raw["coldRun"] }
        nonmutating set { raw["coldRun"] = newValue }
    }
    var taskOwned: Bool { raw["taskOwned"].truthy }
    var hasWorker: Bool { raw["worker"].truthy }
    // Every copy in this row's group, or the row alone when it is not grouped.
    var members: [MoveSource] { (raw["members"].nullish ? [raw] : raw["members"].elements).map(MoveSource.init) }
    var taskFamily: Value {
        get { raw["taskFamily"] }
        nonmutating set { raw["taskFamily"] = newValue }
    }
    var schedulerBusy: Value {
        get { raw["schedulerBusy"] }
        nonmutating set { raw["schedulerBusy"] = newValue }
    }
    var cloudTargetId: Value {
        get { raw["cloudTargetId"] }
        nonmutating set { raw["cloudTargetId"] = newValue }
    }
    // The destination's older copy of this session, set aside when this one is placed over it.
    var replaces: Value {
        get { raw["replaces"] }
        nonmutating set { raw["replaces"] = newValue }
    }
    // A parent absent from both accounts does not hold its fork back; without a listing, assume it exists.
    func parentId(in target: Account) -> Value {
        let parent = desktopRecord.forkedFromSessionId
        guard parent.truthy, !account.allSessions.nullish else { return parent }
        let present = [account, target].contains { a in
            a.allSessions.elements.contains { DesktopSession($0).record.sessionId === parent } ||
                a.unreadable.contains { path.basename($0.description) == "\(parent).json" }
        }
        return present ? parent : .null
    }
}

// A destination session that already holds history: its DesktopSession in `session`, its record id in `record`.
struct MoveTarget: RecordHolder {
    let raw: Value
    init(_ raw: Value) { self.raw = raw }
    var artifactBridgeIds: Value {
        get { raw["artifactBridgeIds"] }
        nonmutating set { raw["artifactBridgeIds"] = newValue }
    }
    var bridgeIds: Value {
        get { raw["bridgeIds"] }
        nonmutating set { raw["bridgeIds"] = newValue }
    }
    var retainedHistories: Value {
        get { raw["retainedHistories"] }
        nonmutating set { raw["retainedHistories"] = newValue }
    }
    var recordId: Value { raw["record"] }
}

// A Remote Control session as claude.ai lists it.
struct RemoteSession {
    let raw: Value
    init(_ raw: Value) { self.raw = raw }
    var id: Value { raw["id"] }
    var title: Value { raw["title"] }
    var status: Value { raw["status"] }
    var createdAt: Value { raw["created_at"] }
    var updatedAt: Value { raw["updated_at"] }
    var isBridge: Bool { raw["environment_kind"] === "bridge" }
    var hasRemoteTag: Bool { raw["tags"].isArray && raw["tags"].elements.contains { $0.asString.map { REMOTE_TAGS.contains($0) } ?? false } }
}

// What checking one Remote Control session against local history found.
enum CloudOutcome {
    // A local history covers it, so it can be archived after the move.
    case match(Value)
    // It is still open and owned by a local session; check again later.
    case waiting(Value)
    // It cannot be archived, with the reason.
    case blocked(Value)
}

// A move receipt (<state>/<at>.json): what a move changed, written through a journal as the move runs and read back
// to finish, recover or undo it. Fields are values because the receipt is saved exactly as the move builds it.
@dynamicMemberLookup
struct Receipt {
    let raw: Value
    init(_ raw: Value) { self.raw = raw }
    var isPresent: Bool { raw.truthy }
    var appendCheckpoint: Value {
        get { raw["appendCheckpoint"] }
        nonmutating set { raw["appendCheckpoint"] = newValue }
    }
    var at: Value {
        get { raw["at"] }
        nonmutating set { raw["at"] = newValue }
    }
    var cloudAttempts: Value {
        get { raw["cloudAttempts"] }
        nonmutating set { raw["cloudAttempts"] = newValue }
    }
    var cloudChecks: Value {
        get { raw["cloudChecks"] }
        nonmutating set { raw["cloudChecks"] = newValue }
    }
    var cloudError: Value {
        get { raw["cloudError"] }
        nonmutating set { raw["cloudError"] = newValue }
    }
    var cloudLinks: Value {
        get { raw["cloudLinks"] }
        nonmutating set { raw["cloudLinks"] = newValue }
    }
    var failed: Value {
        get { raw["failed"] }
        nonmutating set { raw["failed"] = newValue }
    }
    var finalizing: Value {
        get { raw["finalizing"] }
        nonmutating set { raw["finalizing"] = newValue }
    }
    var from: Value {
        get { raw["from"] }
        nonmutating set { raw["from"] = newValue }
    }
    var fromAccounts: Value {
        get { raw["fromAccounts"] }
        nonmutating set { raw["fromAccounts"] = newValue }
    }
    var held: Value {
        get { raw["held"] }
        nonmutating set { raw["held"] = newValue }
    }
    var journalSequence: Value {
        get { raw["journalSequence"] }
        nonmutating set { raw["journalSequence"] = newValue }
    }
    var localCancelledAt: Value {
        get { raw["localCancelledAt"] }
        nonmutating set { raw["localCancelledAt"] = newValue }
    }
    var localRecovery: Value {
        get { raw["localRecovery"] }
        nonmutating set { raw["localRecovery"] = newValue }
    }
    var localStopped: Value {
        get { raw["localStopped"] }
        nonmutating set { raw["localStopped"] = newValue }
    }
    var metadataDrift: Value {
        get { raw["metadataDrift"] }
        nonmutating set { raw["metadataDrift"] = newValue }
    }
    var pending: Value {
        get { raw["pending"] }
        nonmutating set { raw["pending"] = newValue }
    }
    var remote: Value {
        get { raw["remote"] }
        nonmutating set { raw["remote"] = newValue }
    }
    var remotePending: Value {
        get { raw["remotePending"] }
        nonmutating set { raw["remotePending"] = newValue }
    }
    var remoteUndoing: Value {
        get { raw["remoteUndoing"] }
        nonmutating set { raw["remoteUndoing"] = newValue }
    }
    var restartHistory: Value {
        get { raw["restartHistory"] }
        nonmutating set { raw["restartHistory"] = newValue }
    }
    var retained: Value {
        get { raw["retained"] }
        nonmutating set { raw["retained"] = newValue }
    }
    var retiring: Value {
        get { raw["retiring"] }
        nonmutating set { raw["retiring"] = newValue }
    }
    var sessions: Value {
        get { raw["sessions"] }
        nonmutating set { raw["sessions"] = newValue }
    }
    var startedAt: Value {
        get { raw["startedAt"] }
        nonmutating set { raw["startedAt"] = newValue }
    }
    var superseded: Value {
        get { raw["superseded"] }
        nonmutating set { raw["superseded"] = newValue }
    }
    var taskTransfers: Value {
        get { raw["taskTransfers"] }
        nonmutating set { raw["taskTransfers"] = newValue }
    }
    var to: Value {
        get { raw["to"] }
        nonmutating set { raw["to"] = newValue }
    }
    var toAccount: Value {
        get { raw["toAccount"] }
        nonmutating set { raw["toAccount"] = newValue }
    }
    var undoing: Value {
        get { raw["undoing"] }
        nonmutating set { raw["undoing"] = newValue }
    }
    var verification: Value {
        get { raw["verification"] }
        nonmutating set { raw["verification"] = newValue }
    }
    var writer: Value {
        get { raw["writer"] }
        nonmutating set { raw["writer"] = newValue }
    }
    func clear(_ field: Field) { raw.removeKey(field.rawValue) }

    enum Field: String { case appendCheckpoint, cloudAttempts, localRecovery, remotePending, remoteUndoing }

    // Unknown names do not compile: every field read goes through a declared property.
    @available(*, unavailable, message: "declare the receipt field on Receipt")
    subscript(dynamicMember name: String) -> Value { raw[name] }
}

// What inventory() found for a move: the sessions to move, the ones already there, the ones blocked or missing, the
// targets and the cloud plan. Fields are values because the plan is handed to move() and parts are saved in receipts.
@dynamicMemberLookup
struct MovePlan {
    let raw: Value
    init(_ raw: Value) { self.raw = raw }
    var cacheStats: Value {
        get { raw["cacheStats"] }
        nonmutating set { raw["cacheStats"] = newValue }
    }
    var isPresent: Bool { raw.truthy }
    var blocked: Value {
        get { raw["blocked"] }
        nonmutating set { raw["blocked"] = newValue }
    }
    var cloud: Value {
        get { raw["cloud"] }
        nonmutating set { raw["cloud"] = newValue }
    }
    var cloudCheckAccounts: Value {
        get { raw["cloudCheckAccounts"] }
        nonmutating set { raw["cloudCheckAccounts"] = newValue }
    }
    var cloudError: Value {
        get { raw["cloudError"] }
        nonmutating set { raw["cloudError"] = newValue }
    }
    var cloudRequested: Value {
        get { raw["cloudRequested"] }
        nonmutating set { raw["cloudRequested"] = newValue }
    }
    var deferredCloudSources: Value {
        get { raw["deferredCloudSources"] }
        nonmutating set { raw["deferredCloudSources"] = newValue }
    }
    var from: Value {
        get { raw["from"] }
        nonmutating set { raw["from"] = newValue }
    }
    var fromAccounts: Value {
        get { raw["fromAccounts"] }
        nonmutating set { raw["fromAccounts"] = newValue }
    }
    var held: Value {
        get { raw["held"] }
        nonmutating set { raw["held"] = newValue }
    }
    var inspect: Value {
        get { raw["inspect"] }
        nonmutating set { raw["inspect"] = newValue }
    }
    var move: Value {
        get { raw["move"] }
        nonmutating set { raw["move"] = newValue }
    }
    var rejected: Value {
        get { raw["rejected"] }
        nonmutating set { raw["rejected"] = newValue }
    }
    var requestedAt: Value {
        get { raw["requestedAt"] }
        nonmutating set { raw["requestedAt"] = newValue }
    }
    var sources: Value {
        get { raw["sources"] }
        nonmutating set { raw["sources"] = newValue }
    }
    var targets: Value {
        get { raw["targets"] }
        nonmutating set { raw["targets"] = newValue }
    }
    var there: Value {
        get { raw["there"] }
        nonmutating set { raw["there"] = newValue }
    }
    var toAccount: Value {
        get { raw["toAccount"] }
        nonmutating set { raw["toAccount"] = newValue }
    }
    var unreadable: Value {
        get { raw["unreadable"] }
        nonmutating set { raw["unreadable"] = newValue }
    }

    @available(*, unavailable, message: "declare the plan field on MovePlan")
    subscript(dynamicMember name: String) -> Value { raw[name] }
}
