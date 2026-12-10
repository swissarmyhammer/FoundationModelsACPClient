import Foundation
import FoundationModelsACP
import struct FoundationModelsExtras.ToolOutputFile
import Logging
import Observation

/// The observable state of one ACP session.
///
/// The model gives each `session/update` to the FoundationModelsACP
/// ``SessionMergeEngine``, and reflects the `Change` that the engine returns:
///
/// - `entryAdded` appends a new observable entry object to ``transcript``.
/// - `entryChanged` calls `update(from:)` on the object of that one entry.
///   ``transcript`` and every other object stay unchanged, so a streamed chunk
///   redraws only its own row.
/// - Each state change writes its last-value property: ``availableCommands``,
///   ``configOptions``, ``usage``, ``agentState``, or ``sessionInfo``.
///
/// The engine owns every merge rule: chunks append and whole messages replace;
/// a plan update replaces the plan and keeps its first position; terminal
/// chunks append bytes and an `output` snapshot replaces them; an unknown
/// update becomes an unknown entry with its raw JSON; and an unknown content
/// block stays raw in the content of its message. The model keeps no rule of
/// its own, so no update is dropped.
///
/// **UNSTABLE:** A `compaction_update` adds one ``CompactionEntry`` at the
/// end of the transcript, and later updates and summary chunks change only
/// that entry. A compaction changes only the model context of the agent, so
/// no earlier entry changes. A `notice` goes into ``notices`` and never into
/// ``transcript``: it is a live event, so the start of a resume and the close
/// clear the list.
///
/// Each ``ClientModelExtension`` of the connection keeps one session state
/// in the model; ``extensionState(_:)`` gives it. The model gives each update
/// to the extensions first, in order. An update that an extension takes
/// changes only the state of that extension: it does not go to the engine,
/// and it adds no transcript entry.
///
/// Two built-in extensions come before each extension of the host. The MCP
/// server extension takes each `_mcp_server_status` update: the update sets
/// the status of one item of ``mcpServers``. The mail pause extension takes
/// each `_mail_delivery_paused` update: the update sets
/// ``mailDeliveryPause``. These two properties read the session states of
/// the built-in extensions.
///
/// The model also holds the pending permission requests and the pending
/// session-scoped elicitations of the session, as ``pendingPermissions`` and
/// ``pendingElicitations``.
///
/// `agent_message_chunk` and `agent_thought_chunk` arrive at token rate. The
/// model collects them in a buffer and folds the buffer on a display-rate
/// cadence, so the entry of a streamed message changes one time for each
/// flush and not one time for each chunk. Any other update flushes the buffer
/// first, so the applied order is the arrival order. ``updateTap()`` gives
/// each raw update at its arrival, with no delay from the buffer.
///
/// ``prompt(_:meta:)`` shows the prompt at once as a local user message in
/// the pending state. The prompt response or the echoed `user_message`,
/// whichever arrives first, links that entry to the message id that the
/// agent gave. The entry keeps its object and its identity, and the echo
/// adds no second entry.
///
/// The connection model attaches the update subscription of the session,
/// runs the replay of a `session/resume` request, and closes the model; the
/// UI only reads ``hasMissedUpdates``, ``isReplaying``, ``history``, and
/// ``isClosed``.
///
/// ``init(snapshot:sessionId:)`` makes a read-only model of a share
/// snapshot, with no connection. ``isReadOnly`` tells the kind of the model.
/// Each request to the agent on a read-only model throws
/// ``SessionModelError/readOnly`` before it sends anything, and
/// ``replace(with:)`` shows a newer snapshot of the same share.
@MainActor @Observable
public final class SessionModel: Identifiable {
    /// The identifier of the session.
    public nonisolated let sessionId: SessionId

    /// The identity of the model: the id of its session. A
    /// ``ConnectionModel`` holds one open model for each session id, so a
    /// SwiftUI view can use `ForEach(connection.openSessions)` with no `id:`
    /// key path.
    public nonisolated var id: SessionId {
        sessionId
    }

    /// Whether the model is read-only: a model of a share snapshot, with no
    /// connection. See ``init(snapshot:sessionId:)``.
    ///
    /// The value is a property of the kind of the model. It never changes
    /// for the life of the model. It is `true` for a model of a snapshot, and
    /// `false` for each model that a ``ConnectionModel`` makes. Each request
    /// to the agent on a read-only model throws
    /// ``SessionModelError/readOnly`` before it sends anything.
    public nonisolated let isReadOnly: Bool

    /// The working directory of the session: the `cwd` of the last
    /// successful `session/new`, `session/fork` or `session/resume` request. `nil` means
    /// only that no such request set it, for example in a model that a unit
    /// test makes directly.
    ///
    /// Keep this value, ``sessionId``, and ``additionalDirectories`` to
    /// resume the session later:
    ///
    /// ```swift
    /// let request = ResumeSessionRequest(
    ///     cwd: session.cwd!,
    ///     sessionId: session.sessionId,
    ///     additionalDirectories: session.additionalDirectories
    /// )
    /// ```
    ///
    /// The `cwd` of a `session/resume` request must be the `cwd` of the
    /// session, and the agent refuses another `cwd`. The resume request must
    /// also send the full list of additional directories again: an omitted
    /// or empty list activates no additional root.
    public internal(set) var cwd: AbsolutePath?

    /// The additional workspace roots of the session: the
    /// `additionalDirectories` of the last successful `session/new`,
    /// `session/fork` or `session/resume` request, in request order. An empty list means that
    /// the session has no additional root. See ``cwd`` for the resume
    /// contract.
    public internal(set) var additionalDirectories: [AbsolutePath] = []

    /// The transcript, in the order of first appearance. An entry keeps its
    /// object and its position for the life of the model.
    public private(set) var transcript: [TranscriptEntry] = []

    /// The commands that the agent advertises. `nil` means that the agent did
    /// not report commands; an empty list means that the agent has none.
    ///
    /// The list holds one command for each name. When the agent sends a name
    /// more than one time, the list keeps the last command with that name in
    /// the position of the first, and the model logs one warning.
    public private(set) var availableCommands: [AvailableCommand]?

    /// The configuration options of the session. `nil` means that the agent
    /// did not report options.
    ///
    /// The list holds one option for each id. When the agent sends an id more
    /// than one time, the list keeps the last option with that id in the
    /// position of the first, and the model logs one warning.
    public private(set) var configOptions: [SessionConfigOption]?

    /// The last usage report, or `nil` when the agent did not report usage.
    public private(set) var usage: UsageUpdate?

    /// The last state of the foreground work of the agent, as the agent sent
    /// it. `nil` means that the agent did not report a state.
    ///
    /// The state follows the work of the agent, not a prompt. The agent can
    /// send `running` and `idle` when no prompt is open, and one `idle` can
    /// end the work of two open prompts. An `idle` can have no stop reason.
    /// The model keeps the last state and adds no turn rule of its own. A
    /// stop reason that this schema revision does not know stays raw in
    /// `StopReason.unknown`.
    public internal(set) var agentState: StateUpdate?

    /// The background work of the session: the `background` list of
    /// ``agentState``.
    ///
    /// A state with no `background` member has no background work, the same
    /// as an empty list. A session with no state also has no background
    /// work. The model does not keep a different value for "not reported".
    /// A tool call in this list is still busy when the session is idle. See
    /// ``ToolCallEntry/isStale``.
    ///
    /// The list does not hold a tool call whose transcript entry has a final
    /// status. The agent sends the final status of a call first, and the
    /// state with the shorter list in a later update. The final status of an
    /// `agents` call also closes its child. Thus the list drops the call with
    /// its final status, and never shows finished work between the two
    /// updates. The value is observable.
    public var background: [BackgroundWork] {
        let list: [BackgroundWork]? = switch agentState {
        case .running(let state): state.background
        case .idle(let state): state.background
        case .requiresAction(let state): state.background
        case .unknown, nil: nil
        }
        return (list ?? []).filter { !isFinishedToolCall($0) }
    }

    /// Whether a background item is a tool call whose transcript entry has a
    /// final status.
    ///
    /// - Parameter work: The item of the background list.
    /// - Returns: `true` for a finished tool call, else `false`.
    private func isFinishedToolCall(_ work: BackgroundWork) -> Bool {
        guard case .toolCall(let call) = work, let status = toolCallEntry(for: call.toolCallId)?.status else {
            return false
        }
        return status.isFinal
    }

    /// The session information, folded as a patch. A field that no update
    /// gave stays `.unchanged`.
    public private(set) var sessionInfo = SessionInfoUpdate()

    /// **UNSTABLE** The notices that the agent sent for the user and that
    /// the user did not dismiss, in arrival order. A notice is transient: it
    /// is never in ``transcript``, no replay gives it again, and the start of
    /// a resume and the close clear the list.
    public private(set) var notices: [SessionNotice] = []

    /// The id of the pending request that the user brought to the front, or
    /// `nil` when the user did not select one.
    ///
    /// ``bringToFront(_:)`` and ``bringToFront(toolCall:)`` set it. It
    /// becomes `nil` when its request resolves and when the session closes.
    /// It is a pointer into ``pendingRequests``: it does not change the
    /// order of that list. ``frontRequest`` gives the request to show.
    public internal(set) var frontRequestID: PendingRequest.ID?

    /// The url-mode elicitations that the user accepted and whose
    /// `elicitation/complete` notification did not come yet, in accept
    /// order.
    ///
    /// ``acceptElicitation(_:content:)`` of a url-mode elicitation answers the
    /// agent and moves the item from ``pendingElicitations`` to this list,
    /// with the same id. The `elicitation/complete` of the agent, a call of
    /// ``stopWaiting(_:)``, ``cancel(meta:)``, ``cancelAllPending()``, the
    /// start of a resume and the close remove it. None of them sends a
    /// message to the agent, because the agent already has the answer. A
    /// resume ends the live events of the earlier attachment, so no
    /// `elicitation/complete` can come for these items.
    public internal(set) var awaitingURLCompletions: [PendingElicitation] = []

    /// The pending requests that the agent withdrew with `$/cancel_request`,
    /// each with the reason of the agent, in withdrawal order.
    ///
    /// A UI shows these records so that the user knows why a question went
    /// away, and removes each one with ``dismissWithdrawn(_:)``. Only a
    /// `$/cancel_request` of the agent makes a record: an answer of the user,
    /// ``cancelAllPending()``, ``cancel(meta:)`` and a close make none. The
    /// start of a resume and the close make the list empty.
    ///
    /// The change comes in two steps. The request leaves ``pendingRequests``
    /// first, and its record comes into this list in a later main-actor step,
    /// when the task of the request resumes. A UI must not expect the two
    /// changes in one observation.
    public internal(set) var withdrawnRequests: [WithdrawnRequest] = []

    /// The MCP servers of the session, each with its last status. The list
    /// holds one ``MCPServerOrigin/client`` item for each HTTP or stdio server
    /// of the `session/new`, `session/fork` or `session/resume` request, in
    /// request order.
    /// A `session/resume` request replaces the list, and each item starts
    /// again at ``MCPServerStatus/notReported``.
    ///
    /// Each `_mcp_server_status` update of the agent sets the status of the
    /// item with its name. An update for a name that the list does not hold
    /// appends one item with the origin of the update: usually a
    /// ``MCPServerOrigin/config`` item, which the configuration of the agent
    /// gave. A ``MCPServerOrigin/client`` server with a transport that this
    /// schema revision does not know also gets its item this way, with no
    /// transport when the agent does not know the transport either. These
    /// updates add no transcript entry.
    ///
    /// The list is the session state of the built-in MCP server extension.
    /// The value is observable: an observer sees each change of the list and
    /// each new session state of a replay with history. A model with no
    /// built-in MCP server extension has an empty list, and a write to it
    /// changes nothing.
    public internal(set) var mcpServers: [MCPServerItem] {
        get { extensionState(MCPServerStatusExtension.self)?.servers ?? [] }
        set { extensionState(MCPServerStatusExtension.self)?.servers = newValue }
    }

    /// The last pause of the mail delivery that the agent reported, or `nil`
    /// when the mail delivery of the session is not paused.
    ///
    /// A `_mail_delivery_paused` update of the agent sets it, and a later one
    /// replaces it. The update adds no transcript entry. The next caller
    /// message lifts the pause, and the agent sends no update for the lift.
    /// Thus the model clears the value when ``prompt(_:meta:)`` sends a
    /// prompt, and when it folds a user message after the pause: the echo of
    /// a prompt, a prompt of another client of the session, or a user
    /// message of a replay.
    ///
    /// A replay with history starts with no pause, because it gives each
    /// update of the session again: a replayed pause sets the value again,
    /// and a later replayed user message clears it. A failed replay gives the
    /// earlier value back. A resume with no history and the close keep the
    /// value.
    ///
    /// The value is the session state of the built-in mail pause extension.
    /// It is observable: an observer sees each change. A model with no
    /// built-in mail pause extension has no pause, and a write to it changes
    /// nothing.
    public internal(set) var mailDeliveryPause: MailDeliveryPause? {
        get { extensionState(MailDeliveryPauseExtension.self)?.pause }
        set { extensionState(MailDeliveryPauseExtension.self)?.pause = newValue }
    }

    /// Whether the connection discarded updates of this session before the
    /// model subscribed. When this value is `true`, the transcript can lack
    /// updates. A successful replay from the start of the retained history
    /// clears it.
    public internal(set) var hasMissedUpdates = false

    /// The source of the transcript: live updates only, or a replay of the
    /// retained history before them.
    public internal(set) var history: SessionHistory = .live

    /// Whether the session is closed. A closed model changes no more.
    public internal(set) var isClosed = false

    /// The extensions of the connection of the session, each with its
    /// session state.
    ///
    /// A replay with history replaces the value with new states, and a failed
    /// replay gives the earlier value back. The value is observable, so a
    /// view that reads ``extensionState(_:)`` sees the new state.
    var sessionExtensions: SessionExtensions

    // MARK: - Child sessions

    /// The session that announced this session as its child, or `nil` for a
    /// root session. The link never changes for the life of the model.
    @ObservationIgnored public internal(set) weak var parent: SessionModel?

    /// The child sessions that this session announced, in announce order.
    /// Each child is a session like this one, so it has children too, at each
    /// level. A child is not in ``ConnectionModel/openSessions``: this list
    /// reaches it.
    public internal(set) var children: [SessionModel] = []

    /// The display title that the parent gave the child, or `nil` when it gave
    /// none. A root session has no title here: see ``sessionInfo``.
    public internal(set) var title: String?

    /// The description that the parent gave the role of the child, or `nil`.
    public internal(set) var description: String?

    /// The client-initiated operations that the agent allows on this child, or
    /// `nil` when the agent gave none. A root session has none here.
    public internal(set) var capabilities: SubagentSessionCapabilities?

    /// Whether the work state of this session is current. A root session is
    /// always confirmed. A child is unconfirmed after a resume until its first
    /// current snapshot: it shows ``workState`` unknown, it has no
    /// capabilities, and it allows no cancel. A snapshot of a replay is
    /// history and never confirms.
    public internal(set) var isWorkStateConfirmed = true

    /// The short reason that this child failed to restore, from the
    /// `_meta.sah.restoreFailure` of its `subagent_update`, or `nil` when the
    /// child is fine. A child that failed to restore is in the tree as
    /// unknown: its ``workState`` is unknown and it allows no operation. A
    /// later current snapshot with a state clears the reason.
    public internal(set) var restoreFailure: String?

    /// The count of the replays that ended on this model, with success or
    /// not. A view observes it to know that a resume ended.
    public internal(set) var replayEndCount = 0

    /// The id of the tool call that started this child, from the
    /// `_meta.sah.agentRun` link of its `subagent_update`, or `nil` when the
    /// child has no link. The model removes a finished child when this tool
    /// call reaches a final status.
    public internal(set) var startedByToolCallId: ToolCallId?

    /// The connection model that made this session model. A root session reads
    /// it to list the root sessions as its siblings. The reference is weak.
    @ObservationIgnored weak var owner: ConnectionModel?

    /// The last state that the parent mirrored onto the child, so the model
    /// writes a mirrored state one time and never over a later state of the
    /// child itself.
    @ObservationIgnored var mirroredState: PatchField<StateUpdate> = .unchanged

    /// Tells the connection model that a `subagent_update` named a child of
    /// this session, with the folded state of the child.
    @ObservationIgnored var subagentDidChange: (@MainActor (SessionModel, SubagentUpdate) -> Void)?

    /// The replay of a `session/resume` request, while it runs.
    var replayPhase: ReplayPhase = .idle

    /// The `session/resume` requests of the running replay, and the markers
    /// that came before the start of their request.
    @ObservationIgnored var replayRequests = ReplayRequests()

    /// The number of updates that the running replay, or the last replay,
    /// applied. ``beginReplay(replayFrom:)`` sets it to 0, and only a replay
    /// that asks for a replay counts. It changes for each update, so it is
    /// not observed.
    @ObservationIgnored var replayedUpdateCount = 0

    /// Whether the last replay ended with success. ``endReplay(succeeded:)``
    /// keeps the result, so a caller of ``waitForReplayEnd()`` gets it also
    /// when the replay ended before the call.
    @ObservationIgnored var replaySucceeded = false

    /// The callers that wait for the end of the running replay. The end of
    /// the replay resumes each one with its result.
    @ObservationIgnored var replayEndWaiters: [CheckedContinuation<Bool, Never>] = []

    /// Whether the connection model feeds this model from the event stream of
    /// its connection. A model that nothing feeds gets no replay marker, so
    /// its replay ends as a failure at once.
    @ObservationIgnored var isStreamAttached = false

    /// The merge engine that holds the merge rules and the merged state.
    @ObservationIgnored private var engine: SessionMergeEngine

    /// The state that the running replay with history cleared, or `nil` when
    /// no such replay runs.
    @ObservationIgnored var replayRollback: ReplayRollback?

    /// The object of each wire entry, keyed by its engine identity.
    ///
    /// The model finds the object of a changed entry by identity and not by
    /// the engine index, because the transcript can also hold entries that the
    /// client makes itself.
    @ObservationIgnored private(set) var transcriptEntriesByWireID: [FoundationModelsACP.SessionEntry.ID: TranscriptEntry] = [:]

    /// Each local user message that ``transcriptEntriesByWireID`` links to
    /// the echo of its prompt, with the engine id of that echo.
    ///
    /// A replay with history removes these links, and a failed replay puts
    /// them back. The ``UserMessageEntry/wireID`` of each message follows
    /// its link.
    private var linkedLocalPrompts: [(wireID: FoundationModelsACP.SessionEntry.ID, prompt: UserMessageEntry)] {
        transcriptEntriesByWireID.compactMap { wireID, entry in
            guard case .userMessage(let prompt) = entry, prompt.origin == .local else { return nil }
            return (wireID, prompt)
        }
    }

    /// The merged entries of the merge engine, in engine order: the order of
    /// first appearance on the wire.
    ///
    /// The list is a copy, so a later update does not change it. It holds
    /// each entry that the agent also has: each entry from the wire, and the
    /// echo of each prompt that the agent inserted. A local entry that the
    /// agent did not get is not in the list: a pending or failed prompt, and
    /// a local error. A replay of the same updates, for example after
    /// `session/load` or `session/resume`, gives the same list.
    ///
    /// The engine order is the order of the agent. It can be different from
    /// the order of ``transcript``: the transcript shows a local prompt when
    /// the client sends it, and the engine adds its echo when the echo
    /// arrives.
    ///
    /// The local search index of an app gives this list to
    /// `SessionSearchChunker.chunks(of:)` of FoundationModelsACP. Observation
    /// does not track a read of this list. To know when a turn ended, observe
    /// ``agentState``: the agent sets it to `idle` when its foreground work
    /// ends. Then read this list again.
    public var wireEntries: [FoundationModelsACP.SessionEntry] {
        engine.entries
    }

    /// The entries of ``wireEntries`` as session updates, in engine order.
    /// Each entry gives one update, but a terminal whose output came in more
    /// than one chunk gives more.
    ///
    /// The merge engine makes these updates from the same entries as
    /// ``wireEntries``. When an empty merge engine applies them, it gets the
    /// same entries. ``snapshot(options:)`` gives them to the builder of the
    /// share snapshot. They hold no session information update.
    var wireTranscriptUpdates: [SessionUpdate] {
        engine.transcriptUpdates
    }

    /// Gives the transcript entry of a wire id.
    ///
    /// A search hit names its entry by the wire id that the merge engine
    /// keeps. Use this call to find the entry, for example to show the
    /// transcript at the hit. The entry of a linked prompt is the local user
    /// message of that prompt.
    ///
    /// A search hit gives the wire id as text, in the one text form of
    /// FoundationModelsACP: `SessionEntry.ID.searchHitID`, for example
    /// `tool:<toolCallId>`. Read the text with
    /// `SessionEntry.ID(searchHitID:)` of FoundationModelsACP, then give the
    /// id to this call. The parse gives `nil` for a text that is not in the
    /// form. An entry with no wire id has no text form. This package keeps no
    /// copy of the form.
    ///
    /// Observation does not track this call. A hit can come before the echo
    /// of its prompt, and the echo links later. To see a link that comes
    /// later, a view reads the ``TranscriptEntry/wireID`` of the entries,
    /// which is observable, for example
    /// `transcript.first { $0.wireID == hitID }`.
    ///
    /// - Parameter id: The wire id of the entry.
    /// - Returns: The transcript entry, or `nil` when the model has no entry
    ///   for the id. An unknown id gives `nil`. The id of an entry that a
    ///   failed replay removed gives `nil`. An echo that the model holds
    ///   until the response of its prompt arrives gives `nil` until then.
    public func entry(forWireID id: FoundationModelsACP.SessionEntry.ID) -> TranscriptEntry? {
        transcriptEntriesByWireID[id]
    }

    /// The pending permission requests and the continuation of each one.
    /// The queue is observable, so a read of ``pendingPermissions`` tracks it.
    /// It shares one arrival space with ``elicitations``, so
    /// ``pendingRequests`` can merge the two queues in arrival order.
    @ObservationIgnored let permissions: PendingRequestQueue<PendingPermissionRequest, RequestPermissionResponse>

    /// The callers of ``selectPermission(_:option:)`` and
    /// ``cancelPermission(_:)`` that wait until the connection wrote the
    /// permission response, keyed by the id of the request.
    @ObservationIgnored let permissionWrites = ResponseWriteWaiters()

    /// The ids of the pending permission requests that have no connection,
    /// for example the requests of a preview model. No connection writes
    /// their response, so ``selectPermission(_:option:)`` and
    /// ``cancelPermission(_:)`` do not wait for a write of them.
    @ObservationIgnored var permissionsWithNoConnection: Set<PendingPermissionRequest.ID> = []

    /// The pending session-scoped elicitations and the continuation of each
    /// one. The queue is observable, so a read of ``pendingElicitations``
    /// tracks it.
    @ObservationIgnored let elicitations: PendingRequestQueue<PendingElicitation, CreateElicitationResponse>

    /// The ids of the pending elicitations that name a tool call with no
    /// transcript entry yet, keyed by that tool call. The entry takes the ids
    /// when the agent adds the tool call.
    @ObservationIgnored var unresolvedElicitationLinks: [ToolCallId: [PendingElicitation.ID]] = [:]

    /// The cadence between coalesced flushes. `.zero` applies each chunk at
    /// once.
    @ObservationIgnored private let coalescingCadence: Duration

    /// The clock that schedules the coalesced flushes.
    @ObservationIgnored private let clock: any Clock<Duration>

    /// Gives the time on ``clock`` from the creation of the model to the
    /// call. A notice records it as its arrival time.
    @ObservationIgnored private let elapsedTime: @Sendable () -> Duration

    /// The wall clock of the transcript. It writes the start time and the end
    /// time of each entry that the model sees live.
    @ObservationIgnored private var timekeeper: TranscriptTimekeeper

    /// The chunk buffer. A buffered chunk causes no observation; the flush
    /// folds the whole buffer through ``fold(_:)``, and each other update
    /// folds at once. Each closure holds the model weakly, so the coalescer
    /// does not keep the model alive.
    @ObservationIgnored private(set) lazy var coalescer = ChunkCoalescer(
        cadence: coalescingCadence,
        clock: clock,
        foldChunks: { [weak self] chunks in self?.fold(chunks) },
        applyUpdate: { [weak self] update in self?.fold([update]) }
    )

    /// The continuation of each open ``updateTap()`` stream, keyed by a local
    /// identity of the tap.
    @ObservationIgnored var updateTaps: [UUID: AsyncStream<SessionUpdate>.Continuation] = [:]

    /// The sender of the requests of this session.
    @ObservationIgnored let requestSender: any SessionRequestSender

    /// The diagnostic sink of the connection of this session. The model logs
    /// a warning here when the agent sends a list with a repeated id.
    @ObservationIgnored private let logger: ACPLogger

    /// The W3C trace context of the last `session/prompt` that this model
    /// sent, as a `_meta` value that holds only the `traceparent` and
    /// `tracestate` members. It is `nil` before the first prompt, and when
    /// the last prompt went out with no trace context.
    ///
    /// The model records it when the request goes out, before the agent
    /// answers. A ``cancel(meta:)`` with no trace context in its `meta` links
    /// its `session/cancel` span to the span of this prompt. The cancel span
    /// is not a child of the prompt span: a cancel acts on the work of the
    /// whole session, not on one prompt.
    @ObservationIgnored public internal(set) var promptTraceMeta: JSONValue?

    /// Receives the session id and the new ``sessionInfo`` each time a
    /// `session_info_update` changes it, or `nil` when no one listens. The
    /// connection model sets it, so its session list shows the change.
    @ObservationIgnored var sessionInfoDidChange: ((SessionId, SessionInfoUpdate) -> Void)?

    /// Links each local prompt to the user message that the agent inserts
    /// for it, from the prompt response and from the echoed `user_message`.
    @ObservationIgnored private var promptCorrelator = PendingPromptCorrelator<TranscriptEntry.ID>()

    /// The local user messages that the agent did not link yet, keyed by
    /// their local identity.
    @ObservationIgnored private var unlinkedPrompts: [TranscriptEntry.ID: UserMessageEntry] = [:]

    /// The engine identities of the user-message echoes that arrived while a
    /// prompt waited for its response. The transcript does not show them
    /// until a response links one to its local entry, or until no prompt
    /// waits.
    @ObservationIgnored private var heldEchoes: Set<FoundationModelsACP.SessionEntry.ID> = []

    /// Makes the model of a session with an empty transcript and no state.
    ///
    /// - Parameters:
    ///   - sessionId: The identifier of the session.
    ///   - requestSender: The sender of the requests of this session. The
    ///     connection model gives the real sender; tests give a fake.
    ///   - coalescingCadence: The cadence between coalesced flushes of the
    ///     chunk buffer. `.zero` applies each chunk at once.
    ///   - clock: The clock that schedules the coalesced flushes and gives
    ///     the arrival time of each notice. Tests give a manual clock, so
    ///     they do not read the wall clock.
    ///   - now: The wall clock that gives the start time and the end time of
    ///     each transcript entry. Tests give a manual wall clock, so they do
    ///     not read the system date.
    ///   - logger: The diagnostic sink of the connection of the session;
    ///     never stdout.
    ///   - extensionFactories: Makes the session state of each extension of
    ///     the connection, in order: the built-in extensions, and then the
    ///     extensions of ``ConnectionModel/addExtension(_:)``. The default is
    ///     the built-in extensions only.
    ///   - isReadOnly: Whether the model is read-only. Only the initializer
    ///     of a snapshot gives `true`. See ``isReadOnly``.
    ///   - terminalOutputFolder: The folder in which the model keeps the
    ///     output of its terminals as files, or `nil` to keep the output in
    ///     memory.
    init(
        sessionId: SessionId,
        requestSender: any SessionRequestSender,
        coalescingCadence: Duration = SessionModel.defaultCoalescingCadence,
        clock: any Clock<Duration> = ContinuousClock(),
        now: @escaping @Sendable () -> Date = Date.init,
        logger: ACPLogger = .disabled,
        extensionFactories: [SessionExtensionFactory] = BuiltInClientModelExtensions.sessionFactories,
        isReadOnly: Bool = false,
        terminalOutputFolder: URL? = nil
    ) {
        engine = SessionMergeEngine(terminalOutputFile: terminalOutputFolder.map(Self.terminalOutputFiles(in:)))
        self.sessionId = sessionId
        self.isReadOnly = isReadOnly
        sessionExtensions = SessionExtensions(extensionFactories, for: sessionId)
        self.requestSender = requestSender
        self.coalescingCadence = coalescingCadence
        self.clock = clock
        self.elapsedTime = Self.makeElapsedTime(on: clock)
        self.timekeeper = TranscriptTimekeeper(now: now)
        self.logger = logger
        let arrivals = PendingArrivalSpace()
        permissions = PendingRequestQueue(cancelledResponse: PendingPermissionRequest.cancelledResponse, arrivals: arrivals)
        elicitations = PendingRequestQueue(cancelledResponse: ElicitationResponseWire.cancelResponse, arrivals: arrivals)
        let clearFront: @MainActor (UUID) -> Void = { [weak self] id in
            self?.clearFrontRequest(ifItIs: id)
        }
        permissions.didRemove = clearFront
        elicitations.didRemove = clearFront
        permissions.didResolve = { pending, response in
            requestSender.didAnswerPermission(pending.id, with: response)
        }
        elicitations.didResolve = { pending, response in
            requestSender.didAnswerElicitation(pending.id, with: response)
        }
    }

    /// Makes the function that gives the merge engine a new file for the
    /// output of a terminal. Only the user can read the file.
    ///
    /// - Parameter folder: The folder of the files. The function makes it
    ///   when it does not exist.
    /// - Returns: The function, which throws the `POSIXError` of a folder or
    ///   a file that cannot be made.
    private nonisolated static func terminalOutputFiles(in folder: URL) -> @Sendable (TerminalId) throws -> URL {
        { _ in try ToolOutputFile.create(in: folder, named: "terminal").url }
    }

    /// Makes a function that gives the time on a clock from now to the call.
    ///
    /// The generic parameter opens the existential clock, so the function
    /// can subtract two instants of the same clock type.
    ///
    /// - Parameter clock: The clock to read.
    /// - Returns: The function that gives the elapsed time.
    private static func makeElapsedTime<SomeClock: Clock<Duration>>(on clock: SomeClock) -> @Sendable () -> Duration {
        let start = clock.now
        return { start.duration(to: clock.now) }
    }

    deinit {
        // A released model must not leave a tap consumer suspended. The
        // coalescer cancels its own scheduled flush when it is released.
        for tap in updateTaps.values {
            tap.finish()
        }
    }

    /// Receives one `session/update`.
    ///
    /// Each update of the wire comes through this call, so an update that
    /// code gives here changes the model as the same update from the agent
    /// does. A preview model or a test can thus build a session with no
    /// wire, and it shows the transcript that a live model shows:
    ///
    /// ```swift
    /// let session = SessionModel.preview()
    /// let hello = ContentChunk(content: .text(TextContent(text: "Hello")), messageId: MessageId(rawValue: "m-1"))
    /// session.apply(.agentMessageChunk(hello))
    /// ```
    ///
    /// Each ``updateTap()`` stream gets the update at once. The update then
    /// goes to the shared ``ChunkCoalescer``: a coalescible chunk goes into
    /// the buffer, which flushes on the cadence, and any other update flushes
    /// the buffer first and then folds, so the applied order is the arrival
    /// order. A preview model has no cadence, so each update folds before
    /// this call returns. A closed model ignores the update. While a replay
    /// that asks for a replay runs, the update adds 1 to
    /// ``replayedUpdateCount``.
    ///
    /// - Parameter update: The update to receive.
    public func apply(_ update: SessionUpdate) {
        guard !isClosed else { return }
        if isReplayingHistory {
            replayedUpdateCount += 1
        }
        yieldToUpdateTaps(update)
        coalescer.receive(update)
    }

    /// Folds updates into the model through the engine.
    ///
    /// The model reflects one change for each entry that the updates change,
    /// with the last state of that entry. Thus N chunks of one message write
    /// the entry one time, and the result is the same as N separate folds.
    ///
    /// Each update also goes to the prompt correlator before the engine
    /// applies it. A buffered chunk and an update that folds at once both
    /// come through here, so an echo of a local prompt links its local entry
    /// on each path.
    ///
    /// Each update goes to the extensions first, in order. An update that an
    /// extension takes goes nowhere else. The buffered chunks come through
    /// here in the same order, so each extension sees the arrival order. The
    /// built-in extensions take the `_mcp_server_status` and the
    /// `_mail_delivery_paused` updates, so the engine makes no unknown
    /// transcript entry from them.
    ///
    /// - Parameter updates: The updates to fold, in arrival order.
    func fold(_ updates: [SessionUpdate]) {
        let changes = updates.compactMap(engineChange(folding:))
        for change in SessionMergeEngine.Change.collapsed(changes) {
            reflect(change)
        }
    }

    /// Folds one update, and gives the change of the engine.
    ///
    /// The update goes to the extensions first. An update that an extension
    /// takes gives no change. Each other update goes to the prompt correlator
    /// and then to the engine.
    ///
    /// - Parameter update: The update to fold.
    /// - Returns: The change of the engine, or `nil` for an update that an
    ///   extension took.
    private func engineChange(folding update: SessionUpdate) -> SessionMergeEngine.Change? {
        guard !sessionExtensions.take(update) else { return nil }
        if let link = promptCorrelator.observe(update) {
            linkPrompt(link)
        }
        return engine.apply(update)
    }

    /// Sets the commands and the configuration options that a `session/new`,
    /// `session/fork` or `session/resume` response gives.
    ///
    /// The engine applies its response rule: a `nil` or empty command list
    /// leaves ``availableCommands`` as it is, and a `nil` option list leaves
    /// ``configOptions`` as it is.
    ///
    /// - Parameters:
    ///   - commands: The `availableCommands` field of the response.
    ///   - options: The `configOptions` field of the response.
    func seed(availableCommands commands: [AvailableCommand]?, configOptions options: [SessionConfigOption]?) {
        let response = NewSessionResponse(sessionId: sessionId, availableCommands: commands, configOptions: options)
        for change in engine.seed(from: response) {
            reflect(change)
        }
    }

    /// Replaces ``cwd`` and ``additionalDirectories`` with the values of a
    /// `session/new`, `session/fork` or `session/resume` request that the
    /// agent accepted.
    ///
    /// An omitted list gives an empty list, because the agent then activates
    /// no additional root.
    ///
    /// - Parameter request: The request that the agent accepted.
    func setWorkspace(of request: some SessionWorkspaceRequest) {
        cwd = request.cwd
        additionalDirectories = request.additionalDirectories ?? []
    }

    /// The state that a replay with history clears, kept aside until the
    /// outcome of the resume is known. A failed resume gives it back.
    ///
    /// The rollback also keeps the session state objects of the extensions.
    /// A replay with history makes a new session state for each extension,
    /// because the replay gives each update of the session again, and a
    /// failed replay puts the earlier state objects back, so it also gives
    /// back ``mcpServers`` and ``mailDeliveryPause``. A resume with no
    /// history makes no rollback: a refused request of
    /// ``ConnectionModel/resumeSession(_:)`` gives the earlier
    /// ``mcpServers`` back itself.
    struct ReplayRollback {
        fileprivate var transcript: [TranscriptEntry]
        fileprivate var transcriptEntriesByWireID: [FoundationModelsACP.SessionEntry.ID: TranscriptEntry]
        fileprivate var heldEchoes: Set<FoundationModelsACP.SessionEntry.ID>
        fileprivate var unlinkedPrompts: [TranscriptEntry.ID: UserMessageEntry]
        fileprivate var engine: SessionMergeEngine
        fileprivate var promptCorrelator: PendingPromptCorrelator<TranscriptEntry.ID>
        fileprivate var availableCommands: [AvailableCommand]?
        fileprivate var configOptions: [SessionConfigOption]?
        fileprivate var usage: UsageUpdate?
        fileprivate var agentState: StateUpdate?
        fileprivate var sessionInfo: SessionInfoUpdate
        fileprivate var history: SessionHistory
        fileprivate var hasMissedUpdates: Bool

        /// The session state of each extension before the replay. A failed
        /// replay gives back these same state objects.
        fileprivate var sessionExtensions: SessionExtensions

        /// The child models of the session, kept open while the replay
        /// rebuilds the tree.
        var children: [SessionModel]
    }

    /// Keeps the state that a replay with history clears, and sets the child
    /// models aside.
    ///
    /// - Returns: The kept state.
    func makeReplayRollback() -> ReplayRollback {
        ReplayRollback(
            transcript: transcript,
            transcriptEntriesByWireID: transcriptEntriesByWireID,
            heldEchoes: heldEchoes,
            unlinkedPrompts: unlinkedPrompts,
            engine: engine,
            promptCorrelator: promptCorrelator,
            availableCommands: availableCommands,
            configOptions: configOptions,
            usage: usage,
            agentState: agentState,
            sessionInfo: sessionInfo,
            history: history,
            hasMissedUpdates: hasMissedUpdates,
            sessionExtensions: sessionExtensions,
            children: children
        )
    }

    /// Gives back the state that a failed replay cleared, also the earlier
    /// session state objects of the extensions. Each local user message that
    /// the earlier map links gets its ``UserMessageEntry/wireID`` back.
    ///
    /// - Parameter rollback: The state that ``makeReplayRollback()`` kept.
    func restore(_ rollback: ReplayRollback) {
        transcript = rollback.transcript
        transcriptEntriesByWireID = rollback.transcriptEntriesByWireID
        for link in linkedLocalPrompts {
            link.prompt.assign(Optional(link.wireID), to: \.wireID)
        }
        heldEchoes = rollback.heldEchoes
        unlinkedPrompts = rollback.unlinkedPrompts
        engine = rollback.engine
        promptCorrelator = rollback.promptCorrelator
        availableCommands = rollback.availableCommands
        configOptions = rollback.configOptions
        usage = rollback.usage
        agentState = rollback.agentState
        sessionInfo = rollback.sessionInfo
        history = rollback.history
        hasMissedUpdates = rollback.hasMissedUpdates
        sessionExtensions = rollback.sessionExtensions
        for entry in transcript {
            attachUnresolvedElicitationLinks(to: entry)
        }
    }

    /// Clears the transcript and the last-value state, so a replay of the
    /// whole history does not append its chunks to the text it already gave.
    ///
    /// The engine forgets each entry, and each replayed entry gets a new
    /// object. The local prompts lose their link state, and each linked local
    /// prompt gets a `nil` ``UserMessageEntry/wireID``. A pending elicitation
    /// keeps its tool-call link: the link waits for the replayed entry of its
    /// tool call.
    ///
    /// The call does not change the session states of the extensions.
    /// ``beginReplay(replayFrom:)`` replaces them for each replay with
    /// history, also when the transcript is empty and this call does not
    /// run.
    func resetTranscript() {
        detachElicitationLinksFromToolCalls()
        engine.reset()
        transcript.removeAll()
        for link in linkedLocalPrompts {
            link.prompt.assign(nil, to: \.wireID)
        }
        transcriptEntriesByWireID.removeAll()
        heldEchoes.removeAll()
        unlinkedPrompts.removeAll()
        timekeeper.reset()
        promptCorrelator = PendingPromptCorrelator()
        availableCommands = nil
        configOptions = nil
        usage = nil
        agentState = nil
        sessionInfo = SessionInfoUpdate()
    }

    /// Tells the merge engine that the replay of a resume ended. The first
    /// current `subagent_update` of each child then folds onto a fresh base,
    /// so a value of the history never shows as current.
    func markReplayBoundary() {
        engine.markReplayBoundary()
    }

    /// Writes one engine change into the model.
    ///
    /// - Parameter change: The change that the engine returned.
    private func reflect(_ change: SessionMergeEngine.Change) {
        switch change {
        case .entryAdded(_, let entry): addEntry(entry)
        case .entryChanged(_, let entry): changeEntry(entry)
        case .availableCommandsChanged(let commands):
            // The client offers no slash command of a child.
            guard parent == nil else { break }
            availableCommands = commands.keepingLastOfEachID(in: "SessionModel.availableCommands", warningTo: logger)
        case .configOptionsChanged(let options):
            configOptions = options.keepingLastOfEachID(in: "SessionModel.configOptions", warningTo: logger)
        case .usageChanged(let report): usage = report
        case .agentStateChanged(let state): changeAgentState(state)
        case .sessionInfoChanged(let info): changeSessionInfo(info)
        case .subagentChanged(let child): subagentDidChange?(self, child)
        case .notice(let notice): notices.append(SessionNotice(notice: notice, arrivalTime: elapsedTime()))
        }
    }

    /// Writes the state that the engine folded. An idle state ends the open
    /// message, thought, or unknown entry.
    ///
    /// - Parameter state: The folded state of the agent.
    func changeAgentState(_ state: StateUpdate) {
        agentState = state
        guard case .idle = state else { return }
        timekeeper.agentDidBecomeIdle()
    }

    /// Writes the session information that the engine folded, and tells
    /// ``sessionInfoDidChange`` of the change.
    ///
    /// - Parameter info: The folded session information.
    private func changeSessionInfo(_ info: SessionInfoUpdate) {
        sessionInfo = info
        sessionInfoDidChange?(sessionId, info)
    }

    /// Shows a new engine entry in the transcript.
    ///
    /// An entry that a prompt link already gave a local object updates that
    /// object, so the echo of a prompt adds no second entry. A user-message
    /// echo that arrives while a prompt waits for its response is held: the
    /// response tells whether it belongs to that prompt. Each other entry
    /// gets a new object.
    ///
    /// - Parameter entry: The engine entry that the engine added.
    private func addEntry(_ entry: FoundationModelsACP.SessionEntry) {
        if let linked = self.entry(forWireID: entry.id) {
            linked.update(from: entry)
            return
        }
        if case .userMessage = entry.kind, isPromptAwaitingResponse {
            heldEchoes.insert(entry.id)
            return
        }
        appendWireEntry(entry)
    }

    /// Appends a new object for an engine entry to the transcript.
    ///
    /// A new tool-call entry also takes the links of the pending
    /// elicitations that arrived before it. An entry that the model sees live
    /// gets its start time. An entry of a replay keeps no time, and an entry
    /// of a read-only model keeps no time: a share snapshot is history too.
    ///
    /// - Parameter entry: The engine entry.
    private func appendWireEntry(_ entry: FoundationModelsACP.SessionEntry) {
        let object = TranscriptEntry(wire: entry)
        if case .toolCall(let toolCall) = object {
            toolCall.session = self
        }
        transcriptEntriesByWireID[entry.id] = object
        attachUnresolvedElicitationLinks(to: object)
        if !isReplayingHistory, !isReadOnly {
            timekeeper.entryDidStart(object)
        }
        transcript.append(object)
        refreshChildLinks()
    }

    /// Copies the merged state of a changed engine entry into its object.
    ///
    /// A held echo has no object yet; the engine keeps its merged state, and
    /// the link or the release reads that state. The engine changes only an
    /// entry that it added before, so each other object is always there. A
    /// missing object is a defect: the assertion stops a debug build, the log
    /// records it in a release build, and the model stays unchanged.
    ///
    /// - Parameter entry: The engine entry that the engine changed.
    private func changeEntry(_ entry: FoundationModelsACP.SessionEntry) {
        guard !heldEchoes.contains(entry.id) else { return }
        guard let object = self.entry(forWireID: entry.id) else {
            recordDefect(
                "the engine changed an entry that the model does not have: \(entry.id.searchHitID ?? "no wire id")",
                log: "The merge engine changed a transcript entry that the session model does not have; the model stays unchanged."
            )
            return
        }
        object.update(from: entry)
        timekeeper.entryDidChange(object)
        refreshChildLinks()
    }

    /// Records a defect of the model: the assertion stops a debug build, and
    /// the log records the defect in a release build.
    ///
    /// - Parameters:
    ///   - detail: The assertion message, for the developer.
    ///   - message: The log message, for a release build.
    private func recordDefect(_ detail: String, log message: Logger.Message) {
        assertionFailure(detail)
        Logger(label: ACPClientTelemetry.logLabel).error(
            message,
            metadata: [ACPClientTelemetry.LogMetadataKey.sessionID: "\(sessionId.rawValue)"]
        )
    }

    // MARK: - Extensions

    /// Gives the session state of an extension for this session.
    ///
    /// The connection makes one state for each extension when it makes the
    /// model, also for a child session. A replay of the retained history of
    /// a `session/resume` makes a new state, and a failed replay gives the
    /// earlier state back. A resume with no replay and the close keep the
    /// state.
    ///
    /// - Parameter extensionType: The type of the extension.
    /// - Returns: The session state, or `nil` when the connection of the
    ///   session had no extension of that type.
    public func extensionState<Extension: ClientModelExtension>(
        _ extensionType: Extension.Type
    ) -> Extension.SessionState? {
        sessionExtensions.state(of: extensionType)
    }

    // MARK: - Notices

    /// Removes one notice from ``notices``, for example when the user closes
    /// it. A call with an unknown or already dismissed id changes nothing.
    ///
    /// - Parameter id: The id of the notice.
    public func dismissNotice(_ id: SessionNotice.ID) {
        notices.removeAll { $0.id == id }
    }

    /// Removes each notice and each record of a withdrawn request. Both are
    /// live events of one connection, so the start of a resume and the close
    /// call this.
    func clearNotices() {
        notices.removeAll()
        // An empty list stays as it is, so an observer sees no change.
        if !withdrawnRequests.isEmpty {
            withdrawnRequests.removeAll()
        }
    }

    // MARK: - Withdrawn requests

    /// Removes one record from ``withdrawnRequests``, for example when the
    /// user closes it. A call with an unknown or already dismissed id changes
    /// nothing.
    ///
    /// - Parameter id: The id of the record.
    public func dismissWithdrawn(_ id: WithdrawnRequest.ID) {
        withdrawnRequests.removeAll { $0.id == id }
    }

    /// Records a pending request that the agent withdrew.
    ///
    /// Call it in the task of the request, after its call returned. The
    /// record is made only when the cancel of that task removed the request,
    /// the agent's `$/cancel_request` cancelled the task, and the model is
    /// open.
    ///
    /// - Parameters:
    ///   - request: The request as it was pending.
    ///   - cancelledByTask: Whether the cancel of the task removed the
    ///     request.
    func recordWithdrawal(of request: PendingRequest, cancelledByTask: Bool) {
        guard cancelledByTask, !isClosed, WithdrawnRequest.currentTaskWasWithdrawnByPeer else { return }
        withdrawnRequests.append(WithdrawnRequest(request: request, cancelMeta: ClientSideConnection.cancelRequestMeta))
    }

    // MARK: - Prompt links

    /// Tells whether a local prompt waits for its `session/prompt` response.
    private var isPromptAwaitingResponse: Bool {
        unlinkedPrompts.values.contains { $0.sendState == .pending }
    }

    /// Appends the local user message of a prompt that the client is about
    /// to send, and records it for the link. The message starts and ends now.
    ///
    /// - Parameter entry: The local user message, in the pending state.
    func addPendingPrompt(_ entry: UserMessageEntry) {
        unlinkedPrompts[entry.id] = entry
        promptCorrelator.addPendingPrompt(entry.id)
        appendLocalEntry(.userMessage(entry))
    }

    /// Records the `session/prompt` response of a local prompt.
    ///
    /// The response sets the message id and the sent state at once. When the
    /// echo arrived first, the response also links the held echo to the local
    /// entry. When no other prompt waits, each held echo that no response
    /// claimed is a message from another source, so the transcript shows it.
    ///
    /// - Parameters:
    ///   - entry: The local user message of the prompt.
    ///   - response: The response, which names the inserted user message.
    func resolvePrompt(_ entry: UserMessageEntry, with response: PromptResponse) {
        entry.assign(Optional(response.messageId), to: \.messageId)
        entry.assign(.sent, to: \.sendState)
        if let link = promptCorrelator.resolve(entry.id, with: response) {
            linkPrompt(link)
        }
        showUnclaimedEchoesWhenNoPromptWaits()
    }

    /// Records the failure of a local prompt: the entry gets the failed
    /// state and no link.
    ///
    /// - Parameter entry: The local user message of the prompt.
    func failPrompt(_ entry: UserMessageEntry) {
        unlinkedPrompts[entry.id] = nil
        promptCorrelator.removePendingPrompt(entry.id)
        entry.assign(.failed, to: \.sendState)
        showUnclaimedEchoesWhenNoPromptWaits()
    }

    /// Appends an entry that the client made itself to the transcript. The
    /// client makes the entry live, so it gets its times now.
    ///
    /// - Parameter entry: The local entry.
    func appendLocalEntry(_ entry: TranscriptEntry) {
        timekeeper.entryDidStart(entry)
        transcript.append(entry)
    }

    /// Makes the local entry of a prompt the object of its engine entry.
    ///
    /// The local entry keeps its object and its identity. It takes the
    /// message id and the sent state, and, when its echo was held, the merged
    /// state of that echo. The correlator links only a prompt that the model
    /// recorded and did not link, so a missing prompt is a defect: the
    /// assertion stops a debug build, the log records it in a release build,
    /// and the model stays unchanged.
    ///
    /// - Parameter link: The link that the correlator gave.
    private func linkPrompt(_ link: PendingPromptCorrelator<TranscriptEntry.ID>.Link) {
        guard let entry = unlinkedPrompts.removeValue(forKey: link.localID) else {
            recordDefect(
                "the correlator linked a prompt that the model does not have: \(link.localID)",
                log: "The prompt correlator linked a prompt that the session model does not have; the model stays unchanged."
            )
            return
        }
        transcriptEntriesByWireID[link.entryID] = .userMessage(entry)
        entry.assign(Optional(link.entryID), to: \.wireID)
        entry.assign(Optional(link.messageId), to: \.messageId)
        entry.assign(.sent, to: \.sendState)
        guard heldEchoes.remove(link.entryID) != nil, let echo = engine.entry(withID: link.entryID) else { return }
        entry.update(from: echo)
    }

    /// Shows each held echo, in engine order, when no prompt waits for its
    /// response. No later response can claim such an echo.
    private func showUnclaimedEchoesWhenNoPromptWaits() {
        guard !isPromptAwaitingResponse, !heldEchoes.isEmpty else { return }
        let unclaimed = heldEchoes
        heldEchoes.removeAll()
        for entry in engine.entries where unclaimed.contains(entry.id) {
            appendWireEntry(entry)
        }
    }
}
