import Foundation
import FoundationModelsACP
import Testing

@testable import FoundationModelsACPClient

// The tests of the output of a terminal: where its bytes are, and how its
// entry tells that the output is not complete.

/// The terminal of these tests.
private let terminalId = TerminalId(rawValue: "terminal-1")

/// The text of the one good chunk of these tests.
private let chunkText = "abcd"

/// The fixtures of the terminal output tests.
@MainActor
private enum TerminalOutputFixtures {
    /// An output chunk with ``chunkText``.
    static let goodChunk = SessionUpdate.terminalOutputChunk(
        TerminalOutputChunk(data: Data(chunkText.utf8).base64EncodedString(), terminalId: terminalId)
    )

    /// An output chunk whose data is not valid base64.
    static let undecodableChunk = SessionUpdate.terminalOutputChunk(
        TerminalOutputChunk(data: "!!! not base64 !!!", terminalId: terminalId)
    )

    /// Gives a folder that no other test uses. It does not exist yet.
    static func newFolder() -> URL {
        TestRunFolder.temporary.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    }

    /// Makes a folder path that no process can make, because its parent is a
    /// file.
    ///
    /// - Returns: The path.
    /// - Throws: The error of the write of the parent file.
    static func unusableFolder() throws -> URL {
        let file = TestRunFolder.temporary.appending(path: UUID().uuidString, directoryHint: .notDirectory)
        try Data().write(to: file)
        return file.appending(path: "terminals", directoryHint: .isDirectory)
    }

    /// Makes the model of the test session from a connection model that keeps
    /// the terminal output of each session in a folder under `folder`.
    ///
    /// - Parameter folder: The parent of the folder of each session.
    /// - Returns: The session model.
    static func sessionModel(keepingOutputIn folder: URL) -> SessionModel {
        let connection = ConnectionModel(
            coalescingCadence: .zero,
            terminalOutputFolder: { folder.appending(path: $0.rawValue, directoryHint: .isDirectory) }
        )
        return connection.makeSessionModel(sessionId: testSession, requestSender: FakeSessionRequestSender())
    }

    /// Applies updates to a model, and gives the entry of the terminal.
    ///
    /// - Parameters:
    ///   - updates: The updates, in order.
    ///   - model: The model.
    /// - Returns: The first terminal entry of the transcript.
    /// - Throws: When the transcript does not start with a terminal.
    static func terminal(
        after updates: [SessionUpdate],
        in model: SessionModel = SessionModelFixtures.immediateModel()
    ) throws -> TerminalEntry {
        model.applyEach(updates)
        return try #require(model.transcript.first?.terminal)
    }
}

@MainActor
struct SessionModelTerminalOutputTests {
    // MARK: - The place of the output

    @Test func aHostWithAFolderGetsTheOutputOfASessionInTheFolderOfThatSession() throws {
        let folder = TerminalOutputFixtures.newFolder()
        let model = TerminalOutputFixtures.sessionModel(keepingOutputIn: folder)

        let entry = try TerminalOutputFixtures.terminal(after: [TerminalOutputFixtures.goodChunk], in: model)

        let file = try #require(entry.output.fileURL)
        #expect(file.deletingLastPathComponent().lastPathComponent == testSession.rawValue)
        #expect(try Data(contentsOf: file) == Data(chunkText.utf8))
    }

    @Test func aHostWithNoFolderKeepsTheOutputInMemory() throws {
        let entry = try TerminalOutputFixtures.terminal(after: [TerminalOutputFixtures.goodChunk])

        #expect(entry.output.fileURL == nil)
        #expect(try entry.bytes == Data(chunkText.utf8))
    }

    // MARK: - An output that is not complete

    @Test func aCompleteOutputHasNoFailureAndNoUndecodableUpdate() throws {
        let entry = try TerminalOutputFixtures.terminal(after: [TerminalOutputFixtures.goodChunk])

        #expect(entry.outputFailure == nil)
        #expect(entry.undecodableOutputCount == 0)
    }

    @Test func aChunkThatIsNotBase64CountsAsAnUndecodableUpdate() throws {
        let entry = try TerminalOutputFixtures.terminal(
            after: [TerminalOutputFixtures.goodChunk, TerminalOutputFixtures.undecodableChunk]
        )

        #expect(entry.undecodableOutputCount == 1)
    }

    @Test func aClearedOutputHasNoUndecodableUpdate() throws {
        let entry = try TerminalOutputFixtures.terminal(
            after: [
                TerminalOutputFixtures.undecodableChunk,
                .terminalUpdate(TerminalUpdate(terminalId: terminalId, output: .cleared)),
            ]
        )

        #expect(entry.undecodableOutputCount == 0)
    }

    @Test func aChunkThatCannotBeWrittenGivesTheEntryItsLostBytes() throws {
        let model = TerminalOutputFixtures.sessionModel(keepingOutputIn: try TerminalOutputFixtures.unusableFolder())

        let entry = try TerminalOutputFixtures.terminal(after: [TerminalOutputFixtures.goodChunk], in: model)

        #expect(entry.outputFailure?.lostByteCount == chunkText.utf8.count)
    }

    @Test func theTextOfAnOutputWithLostBytesTellsIt() throws {
        let model = TerminalOutputFixtures.sessionModel(keepingOutputIn: try TerminalOutputFixtures.unusableFolder())

        let entry = try TerminalOutputFixtures.terminal(after: [TerminalOutputFixtures.goodChunk], in: model)

        #expect(entry.text.contains("\(chunkText.utf8.count) bytes are lost"))
    }

    // MARK: - A file that is missing

    @Test func theBytesOfAnOutputWhoseFileIsMissingThrow() throws {
        let folder = TerminalOutputFixtures.newFolder()
        let model = TerminalOutputFixtures.sessionModel(keepingOutputIn: folder)
        let entry = try TerminalOutputFixtures.terminal(after: [TerminalOutputFixtures.goodChunk], in: model)

        try FileManager.default.removeItem(at: folder)

        #expect(throws: POSIXError.self) {
            try entry.bytes
        }
    }

    @Test func theTextOfAnOutputWhoseFileIsMissingTellsIt() throws {
        let folder = TerminalOutputFixtures.newFolder()
        let model = TerminalOutputFixtures.sessionModel(keepingOutputIn: folder)
        let entry = try TerminalOutputFixtures.terminal(after: [TerminalOutputFixtures.goodChunk], in: model)

        try FileManager.default.removeItem(at: folder)

        #expect(entry.text == "[The output of this terminal is not available: the output file is missing.]\n")
    }
}
