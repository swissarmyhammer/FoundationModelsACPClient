import Foundation
import FoundationModelsACP
import Observation

/// An agent-owned terminal, as an observable transcript entry.
///
/// The engine appends the bytes of each output chunk, and an `output`
/// snapshot replaces them. This object shows the result.
@MainActor @Observable
public final class TerminalEntry: ObservableTranscriptEntry {
    /// The stable identity of the entry.
    public nonisolated let id: TranscriptEntry.ID

    /// The start time and the end time of the terminal. The terminal ends
    /// when its exit status first arrives. See ``EntryTiming``.
    public let timing = EntryTiming()

    /// The engine id of the entry: the id that the session merge engine
    /// gives it. The value is set when the entry starts, and it does not
    /// change. A streamed chunk does not change it. See
    /// ``ObservableTranscriptEntry/wireID``.
    public internal(set) var wireID: FoundationModelsACP.SessionEntry.ID?

    /// The output of the terminal. It shares its bytes with the engine, so
    /// the entry holds no second copy. Read a range with
    /// `TerminalOutputBytes.data(in:)` when a part is sufficient.
    public internal(set) var output = AccumulatedTerminal().output

    /// Tells that output bytes are lost because a write to the output file
    /// failed, for example on a full disk. It is `nil` when no write failed.
    ///
    /// When it is not `nil`, ``output`` is not complete.
    public internal(set) var outputFailure: TerminalOutputFailure?

    /// The number of output updates (chunks and snapshots) since the last
    /// good snapshot whose data was not valid base64. Their bytes are not in
    /// ``output``.
    ///
    /// When the number is not 0, ``output`` is not complete.
    public internal(set) var undecodableOutputCount = 0

    /// All output bytes of the terminal. Each read makes a copy.
    ///
    /// - Throws: `POSIXError` when the output is in a file that cannot be
    ///   read. The code is `ENOENT` when the file is missing.
    public var bytes: Data {
        get throws {
            try output.data()
        }
    }

    /// The exit status, or `nil` while the command runs.
    public internal(set) var exitStatus: TerminalExitStatus?

    /// The command that the terminal runs.
    public internal(set) var command: String?

    /// The absolute working directory of the command.
    public internal(set) var cwd: AbsolutePath?

    /// The `_meta` field of the terminal.
    public internal(set) var meta: JSONValue?

    /// All of the output as text, so each read makes a copy.
    ///
    /// Bytes that are not valid UTF-8 become the replacement character
    /// U+FFFD. When bytes are lost (``outputFailure``), or when the output
    /// file cannot be read, a line in brackets tells it, so the text never
    /// fails.
    public var text: String {
        // The text comes from the engine terminal, which is not observed.
        // These reads make an observer of the text see each change of it.
        _ = (output, outputFailure)
        return engineTerminal.outputText
    }

    /// The terminal of the engine entry at the last update.
    @ObservationIgnored private var engineTerminal = AccumulatedTerminal()

    /// Makes the entry for a terminal from the wire.
    ///
    /// - Parameter entry: The engine entry of the terminal.
    init(wire entry: FoundationModelsACP.SessionEntry) {
        self.id = .wire(entry.id)
        self.wireID = entry.id
        update(from: entry)
    }

    /// Copies the merged state of the engine entry, and writes only the
    /// fields that changed.
    ///
    /// - Parameter entry: The engine entry of this terminal.
    func update(from entry: FoundationModelsACP.SessionEntry) {
        guard case .terminal(_, let terminal) = entry.kind else {
            recordKindMismatch()
            return
        }
        engineTerminal = terminal
        assign(terminal.output, to: \.output)
        assign(terminal.outputFailure, to: \.outputFailure)
        assign(terminal.undecodableOutputCount, to: \.undecodableOutputCount)
        assign(terminal.exitStatus.currentValue, to: \.exitStatus)
        assign(terminal.command.currentValue, to: \.command)
        assign(terminal.cwd.currentValue, to: \.cwd)
        assign(terminal.meta.currentValue, to: \.meta)
    }
}
