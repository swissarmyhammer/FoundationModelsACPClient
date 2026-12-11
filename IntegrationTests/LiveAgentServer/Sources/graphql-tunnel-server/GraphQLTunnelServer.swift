import Foundation
import FoundationModelsACP
import FoundationModelsACPAgent
import FoundationModelsACPAgentKanban
import FoundationModelsExtras
import FoundationModelsKanban
import LiveAgentServerSupport

/// The agent of the GraphQL integration test of FoundationModelsACPClient,
/// served over stdio.
///
/// The agent is the real `RoutedACPAgent` of FoundationModelsACPAgent, so
/// the test reaches the real GraphQL tunnel (`GraphQLTunnel`) of the agent.
/// The agent uses the stub model path of `ComposedAgent`, so it loads no
/// model. Two session tool factories give the composed schema of the tunnel
/// and each session their groups: the group of the small ``ProbeEndpoint``,
/// and the group `kanban` (`KanbanGraph`) over the board of the working
/// directory.
///
/// Usage: `graphql-tunnel-server <state-directory> <working-directory>`. The
/// server writes its user layer under the state directory, and loads the
/// configuration from the working directory.
///
/// stdout carries only ACP frames. The server ends when the client closes
/// the connection.
@main
enum GraphQLTunnelServer {
    /// The dotfolder name of the agent. The configuration stack and the
    /// transcripts of the agent use this name.
    static let agentName = "acp-client-graphql-integration"

    /// The name of the profile of the server: the name of its file in the
    /// user layer.
    static let profileName = "integration"

    /// The profile file of the server. The agent has no compiled profile, and
    /// the offline configuration reads no marketplace, so the server writes
    /// one. The stub model path loads no model. The model is the standard
    /// model of `StubProfileConfiguration`, the stub profile of the tests of
    /// FoundationModelsACPAgent.
    static let profileYAML = """
        description: Stub profile for the GraphQL integration test of FoundationModelsACPClient.
        standard: ["mlx-community/Qwen3.5-9B-4bit"]
        """

    /// The user-layer `config.yaml` of the agent: the offline tools section
    /// of each test server, and the name of the profile.
    static let userConfigYAML = """
        \(IntegrationAgentHome.offlineToolsYAML)
        profile: \(profileName)
        """

    /// Makes the agent, serves it on stdin and stdout, and returns when the
    /// connection closed and the process ended its parts
    /// (`HostProcessEnd`): the agent, the kanban host and the folder watcher.
    ///
    /// A start error (`LaunchArguments.Failure` for a wrong argument list, or
    /// the error of the file write, of the configuration load, of the schema
    /// build of the kanban group or of the agent make) does not get out of
    /// this function: `ServerStart` writes the reason to stderr and exits with
    /// status 1.
    static func main() async {
        let composed = await ServerStart.make {
            try await makeAgent(LaunchArguments(commandLine: CommandLine.arguments))
        }
        let connection = await composed.serve(over: StdioTransport())
        // The wait throws only when this task is cancelled, and nothing
        // cancels the main task. On a cancel the server stops serving and
        // goes on to its teardown.
        do {
            _ = try await connection.closed
        } catch {}
        await composed.waitForConnectionTeardown()
        await HostProcessEnd.run(shuttingDown: [composed])
    }

    /// Makes the agent: writes the user layer under the state directory, and
    /// composes the agent on the stub model path with the session tool
    /// factories of the probe group and of the kanban group.
    ///
    /// - Parameter arguments: The directories of the launch.
    /// - Returns: The composed agent.
    /// - Throws: The error of the file write, of the configuration load, of
    ///   the schema build of the kanban group or of the agent make.
    private static func makeAgent(_ arguments: LaunchArguments) async throws -> ComposedAgent {
        let home = try IntegrationAgentHome.make(
            under: arguments.stateDirectory, userConfigYAML: userConfigYAML,
            profiles: [profileName: profileYAML])
        return try await ComposedAgent.compose(
            name: try DotfolderName(agentName),
            workingDirectory: arguments.workingDirectory,
            home: home,
            mode: .open,
            environment: [:],
            modelSource: .stub,
            sessionToolFactories: [ProbeTool().sessionToolFactory, try KanbanOperationTool.sessionToolFactory])
    }
}
