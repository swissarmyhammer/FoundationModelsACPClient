import Foundation
import FoundationModelsACP
import Logging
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

    /// All output bytes of the terminal. Each read makes a copy.
    ///
    /// The engine of the session model keeps the output in memory, so the
    /// read does not fail. If it fails, the log records the error, and the
    /// value is empty.
    public var bytes: Data {
        do {
            return try output.data()
        } catch {
            Logger(label: ACPClientTelemetry.logLabel).error(
                "The output of a terminal cannot be read.",
                metadata: ["error.type": "\(type(of: error))"]
            )
            return Data()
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

    /// The output as text. Bytes that are not valid UTF-8 become the
    /// replacement character U+FFFD, so the text never fails.
    public var text: String {
        String(decoding: bytes, as: UTF8.self)
    }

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
        assign(terminal.output, to: \.output)
        assign(terminal.exitStatus.currentValue, to: \.exitStatus)
        assign(terminal.command.currentValue, to: \.command)
        assign(terminal.cwd.currentValue, to: \.cwd)
        assign(terminal.meta.currentValue, to: \.meta)
    }
}
