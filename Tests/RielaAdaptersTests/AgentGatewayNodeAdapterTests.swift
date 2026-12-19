import ACP
import AgentGateway
import AgentGatewayAppCore
import Foundation
import Testing
@testable import RielaAdapters
@testable import RielaCore

/// Riela no longer spawns `agent-gateway`; it hosts the gateway ACP agent in
/// its own process. These tests therefore assert on the `GatewayExecuteParams`
/// the gateway hands to its vendor executor — the contract that used to be
/// observed as `agent-gateway client` argv — and drive streaming through the
/// executor's event emitter.
private final class GatewayStubExecutor: GatewayExecuting, @unchecked Sendable {
  enum Step: Sendable {
    case delta(String)
    case thought(String)
  }

  private let lock = NSLock()
  private let steps: [Step]
  private let resultText: String
  private let reportedModel: String?
  private let vendorSessionId: String?
  private let usage: GatewayUsage?
  private let failure: GatewayRPCError?
  private var capturedParams: GatewayExecuteParams?
  private var capturedEnvironment: [String: String] = [:]
  private var capturedSchema: Data?
  private var schemaMode: Int?

  init(
    steps: [Step] = [],
    resultText: String = "ok",
    reportedModel: String? = nil,
    vendorSessionId: String? = nil,
    usage: GatewayUsage? = nil,
    failure: GatewayRPCError? = nil
  ) {
    self.steps = steps
    self.resultText = resultText
    self.reportedModel = reportedModel
    self.vendorSessionId = vendorSessionId
    self.usage = usage
    self.failure = failure
  }

  /// Factory that records the turn environment the adapter resolved.
  var factory: AgentGatewayExecutorFactory {
    { [self] environment in
      lock.withLock { capturedEnvironment = environment }
      return self
    }
  }

  func execute(
    _ params: GatewayExecuteParams, emit: @escaping GatewayEventEmitter
  ) async throws -> GatewayExecuteResult {
    lock.withLock { capturedParams = params }
    if let index = params.arguments.firstIndex(of: "--output-schema"), index + 1 < params.arguments.count {
      let path = params.arguments[index + 1]
      let data = try Data(contentsOf: URL(fileURLWithPath: path))
      let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
      lock.withLock { capturedSchema = data; schemaMode = mode }
    }
    if let failure { throw failure }
    for step in steps {
      switch step {
      case .delta(let text):
        emit(GatewayEvent(type: "assistant.delta", channel: .assistant, textDelta: text))
      case .thought(let text):
        emit(GatewayEvent(type: "thinking.delta", channel: .thinking, textDelta: text))
      }
    }
    return GatewayExecuteResult(
      vendor: params.vendor,
      model: reportedModel ?? params.model,
      text: resultText,
      usage: usage,
      sessionId: vendorSessionId
    )
  }

  func params() -> GatewayExecuteParams? { lock.withLock { capturedParams } }
  func environment() -> [String: String] { lock.withLock { capturedEnvironment } }
  func schema() -> (Data?, Int?) { lock.withLock { (capturedSchema, schemaMode) } }
}

@Test func nativeStructuredSchemaReachesVendorAndIsRemovedOnSuccessOrFailure() async throws {
  let schema: JSONObject = ["type": .string("object"), "properties": .object([
    "id": .object(["type": .string("string"), "enum": .array([.string("finite-id")])])]),
    "required": .array([.string("id")]), "additionalProperties": .bool(false)]
  for fails in [false, true] {
    let executor = GatewayStubExecutor(resultText: #"{"id":"finite-id"}"#,
      failure: fails ? GatewayRPCError(code: -32603, message: "fixture failure") : nil)
    let adapter = AgentGatewayNodeAdapter(executorFactory: executor.factory)
    do {
      _ = try await adapter.execute(.init(node: .init(id: "worker", executionBackend: .codexAgent,
        model: "fixture", output: .init(jsonSchema: schema, nativeStructuredOutput: true)),
        promptText: "fixture"), context: .init())
      #expect(!fails)
    } catch { #expect(fails) }
    let args = vendorArguments(try #require(executor.params()))
    let index = try #require(args.firstIndex(of: "--output-schema"))
    #expect(try JSONDecoder().decode(JSONObject.self, from: #require(executor.schema().0)) == schema)
    #expect(executor.schema().1 == 0o600)
    #expect(!FileManager.default.fileExists(atPath: args[index + 1]))
    #expect(!FileManager.default.fileExists(atPath: URL(fileURLWithPath: args[index + 1]).deletingLastPathComponent().path))
  }
}

@Test func nativeStructuredSchemaRejectsUnsupportedBackendAndConflictingArguments() async throws {
  for backend in [NodeExecutionBackend.codexAgent, .claudeCodeAgent] {
    let executor = GatewayStubExecutor()
    let node = AgentNodePayload(id: "worker", executionBackend: backend, model: "fixture",
      agentToolPolicy: .init(codexArguments: ["--output-schema=external.json"]),
      output: .init(jsonSchema: ["type": .string("object")], nativeStructuredOutput: true))
    do {
      _ = try await AgentGatewayNodeAdapter(executorFactory: executor.factory).execute(
        .init(node: node, promptText: "fixture"), context: .init())
      Issue.record("invalid native structured schema request reached vendor")
    } catch let error as AdapterExecutionError { #expect(error.code == .invalidInput) }
    #expect(executor.params() == nil)
  }
}

private func vendorArguments(_ params: GatewayExecuteParams) -> [String] { params.arguments }

@Test func flattenedEnvelopeDiagnosticSurvivesTheGatewayPath() async throws {
  let executor = GatewayStubExecutor(resultText: #"{"when":{"approved":true},"status":"done"}"#)
  let output = try await AgentGatewayNodeAdapter(executorFactory: executor.factory).execute(
    .init(node: .init(id: "worker", executionBackend: .codexAgent, model: "fixture",
      output: .init(jsonSchema: ["type": .string("object")])), promptText: "fixture"), context: .init())
  #expect(output.payload == ["status": .string("done")])
  #expect(output.when == ["approved": true])
  #expect(output.routingDiagnostics.count == 1)
  #expect(output.routingDiagnostics.first?.contains("returned `when` without `payload`") == true)
  // The runtime re-normalizes the stripped payload; the adapter's note must survive it.
  let candidate = try normalizeRuntimeAdapterOutput(output)
  #expect(candidate.routingDiagnostics == output.routingDiagnostics)
  // Runtime-local only: never on the wire.
  let decoded = try JSONDecoder().decode(AdapterExecutionOutput.self, from: JSONEncoder().encode(output))
  #expect(decoded.routingDiagnostics.isEmpty)
}

@Test func gatewayAdapterSelectsVendorAndStreamsACPEvents() async throws {
  let executor = GatewayStubExecutor(
    steps: [.delta("hello")],
    resultText: "hello",
    usage: GatewayUsage(inputTokens: 2, outputTokens: 1, totalTokens: 3)
  )
  let events = GatewayEventStore()
  let adapter = AgentGatewayNodeAdapter(executorFactory: executor.factory)
  let provider = try AgentProviderConfiguration(
    name: "openrouter",
    baseUrl: "https://openrouter.ai/api/v1",
    apiKeyEnv: "OPENROUTER_API_KEY"
  )
  let output = try await adapter.execute(
    AdapterExecutionInput(
      node: AgentNodePayload(
        id: "worker",
        executionBackend: .officialOpenAISDK,
        model: "openai/gpt-5",
        provider: provider
      ),
      promptText: "hello",
      executionIdentity: AdapterExecutionIdentity(
        workflowRunId: "run",
        workflowSessionId: "session",
        stepId: "worker"
      )
    ),
    context: AdapterExecutionContext { event in await events.append(event) }
  )

  #expect(output.provider == "openrouter")
  #expect(output.payload == ["text": .string("hello")])
  #expect(output.model == "openai/gpt-5")
  #expect(output.usage?.totalTokens == 3)
  let allEvents = await events.values
  let streamed = allEvents.filter { $0.channel == .assistant || $0.channel == .thinking }
  #expect(allEvents.suffix(3).map(\.eventType) == ["usage_update", "reported_model", "stop"])
  #expect(streamed.count == 1)
  #expect(streamed.first?.contentDelta == "hello")
  #expect(streamed.first?.channel == .assistant)
  let params = try #require(executor.params())
  #expect(params.vendor == .openRouter)
  #expect(params.apiKeyEnvironment == "OPENROUTER_API_KEY")
  #expect(params.baseURL == "https://openrouter.ai/api/v1")
  #expect(params.prompt == "hello")
  #expect(params.images.isEmpty)
}

@Test func gatewayAdapterRunsInProcessWithoutTheGatewayExecutable() async throws {
  // The gateway agent and ACP client are linked libraries, so no `PATH`
  // lookup of `agent-gateway` can happen: an empty PATH still completes a turn.
  let executor = GatewayStubExecutor(resultText: "in-process")
  let output = try await AgentGatewayNodeAdapter(
    environment: ["PATH": ""],
    executorFactory: executor.factory
  ).execute(
    AdapterExecutionInput(
      node: AgentNodePayload(id: "worker", executionBackend: .codexAgent, model: "gpt-5", agentSandbox: .readOnly),
      promptText: "prompt"
    ),
    context: AdapterExecutionContext()
  )
  #expect(output.payload == ["text": .string("in-process")])
  #expect(executor.params()?.systemPrompt?.contains(gatewayForegroundExecutionInstructions) == true)
}

@Test func gatewayAdapterUsesCommandWorkingDirectoryWhenNodeDoesNotOverrideIt() async throws {
  let executor = GatewayStubExecutor()
  _ = try await AgentGatewayNodeAdapter(
    defaultWorkingDirectory: "/target/worktree",
    executorFactory: executor.factory
  ).execute(
    AdapterExecutionInput(
      node: AgentNodePayload(id: "worker", executionBackend: .codexAgent, model: "gpt-6-luna"),
      promptText: "prompt"
    ),
    context: AdapterExecutionContext()
  )

  #expect(executor.params()?.workingDirectory == "/target/worktree")
}

@Test func gatewayAdapterPrefersExplicitNodeWorkingDirectory() async throws {
  let executor = GatewayStubExecutor()
  _ = try await AgentGatewayNodeAdapter(
    defaultWorkingDirectory: "/target/worktree",
    executorFactory: executor.factory
  ).execute(
    AdapterExecutionInput(
      node: AgentNodePayload(
        id: "worker",
        executionBackend: .codexAgent,
        model: "gpt-6-luna",
        workingDirectory: "/node/override"
      ),
      promptText: "prompt"
    ),
    context: AdapterExecutionContext()
  )

  #expect(executor.params()?.workingDirectory == "/node/override")
}

@Test func gatewayForegroundContractPreservesSystemPromptAndDoesNotChangeAPIBackends() async throws {
  for backend: NodeExecutionBackend in [.codexAgent, .claudeCodeAgent, .cursorCliAgent, .officialOpenAISDK] {
    let executor = GatewayStubExecutor()
    _ = try await AgentGatewayNodeAdapter(executorFactory: executor.factory).execute(
      AdapterExecutionInput(
        node: AgentNodePayload(id: "worker", executionBackend: backend, model: "fixture"),
        promptText: "prompt", systemPromptText: "Authored instructions"
      ), context: AdapterExecutionContext()
    )
    let params = try #require(executor.params())
    if backend == .officialOpenAISDK {
      #expect(params.systemPrompt == "Authored instructions")
    } else {
      #expect(params.systemPrompt == "Authored instructions\n\n" + gatewayForegroundExecutionInstructions)
    }
  }
}

@Test func gatewayAdapterScopesNodeEnvironmentToTheTurn() async throws {
  let executor = GatewayStubExecutor()
  _ = try await AgentGatewayNodeAdapter(
    environment: ["PATH": "/usr/bin", "SHARED": "riela"],
    executorFactory: executor.factory
  ).execute(
    AdapterExecutionInput(
      node: AgentNodePayload(id: "worker", executionBackend: .codexAgent, model: "gpt-5", agentSandbox: .readOnly),
      promptText: "prompt",
      agentEnvironment: ["SHARED": "node", "NODE_ONLY": "value"]
    ),
    context: AdapterExecutionContext()
  )
  let environment = executor.environment()
  #expect(environment["PATH"] == "/usr/bin")
  // The node's binding wins over riela's, and nothing is written back into
  // riela's own environment.
  #expect(environment["SHARED"] == "node")
  #expect(environment["NODE_ONLY"] == "value")
  #expect(ProcessInfo.processInfo.environment["NODE_ONLY"] == nil)
}

@Test func gatewayAdapterMapsEveryProductionBackendToAnExplicitVendor() async throws {
  let mappings: [(NodeExecutionBackend, GatewayVendor)] = [
    (.codexAgent, .codex),
    (.claudeCodeAgent, .claudeCode),
    (.cursorCliAgent, .cursor),
    (.officialOpenAISDK, .openAI),
    (.officialAnthropicSDK, .anthropic),
    (.officialGeminiSDK, .gemini),
    (.officialCursorSDK, .cursorAPI)
  ]
  for (backend, vendor) in mappings {
    let executor = GatewayStubExecutor()
    _ = try await AgentGatewayNodeAdapter(executorFactory: executor.factory).execute(
      AdapterExecutionInput(
        node: AgentNodePayload(id: "worker", executionBackend: backend, model: "model"),
        promptText: "prompt",
        executionIdentity: AdapterExecutionIdentity(
          workflowRunId: "run",
          workflowSessionId: "session",
          stepId: "worker"
        )
      ),
      context: AdapterExecutionContext()
    )
    #expect(executor.params()?.vendor == vendor)
  }
}

@Test func cliVendorKeepsOpenRouterAsProviderRoutingInsteadOfChangingHarness() async throws {
  let executor = GatewayStubExecutor()
  let provider = try OpenRouterProvider.configuration(for: .codexAgent)
  _ = try await AgentGatewayNodeAdapter(executorFactory: executor.factory).execute(
    AdapterExecutionInput(
      node: AgentNodePayload(
        id: "worker",
        executionBackend: .codexAgent,
        model: "model",
        agentSandbox: .readOnly, provider: provider
      ),
      promptText: "prompt",
      executionIdentity: AdapterExecutionIdentity(
        workflowRunId: "run",
        workflowSessionId: "session",
        stepId: "worker"
      )
    ),
    context: AdapterExecutionContext()
  )
  let params = try #require(executor.params())
  #expect(params.vendor == .codex)
  #expect(params.providerName == "openrouter")
  #expect(params.apiKeyEnvironment == "OPENROUTER_API_KEY")
}

@Test func cliVendorForwardsCustomBaseURLAndCredentialEnvironment() async throws {
  let executor = GatewayStubExecutor()
  _ = try await AgentGatewayNodeAdapter(executorFactory: executor.factory).execute(
    AdapterExecutionInput(
      node: AgentNodePayload(
        id: "worker",
        executionBackend: .claudeCodeAgent,
        model: "",
        agentSandbox: .readOnly, baseURL: "https://api.kimi.example",
        apiKeyEnvironment: "KIMI_API_KEY"
      ),
      promptText: "prompt",
      executionIdentity: AdapterExecutionIdentity(
        workflowRunId: "run",
        workflowSessionId: "session",
        stepId: "worker"
      )
    ),
    context: AdapterExecutionContext()
  )
  let params = try #require(executor.params())
  #expect(params.vendor == .claudeCode)
  #expect(params.model == "custom")
  #expect(params.baseURL == "https://api.kimi.example")
  #expect(params.apiKeyEnvironment == "KIMI_API_KEY")
  #expect(params.providerName == nil)
}

@Test(arguments: ["gpt-6.3-astra", "gpt-6.2-sol", "gpt-6.1-terra"],
      [NodeReasoningEffort.low, .medium, .high, .xhigh, nil])
func gatewayAdapterForwardsCodexModelAndEffort(model: String, effort: NodeReasoningEffort?) async throws {
  let executor = GatewayStubExecutor(reportedModel: "")
  let output = try await AgentGatewayNodeAdapter(environment: ["PATH": ""], executorFactory: executor.factory).execute(
    .init(node: .init(id: "worker", executionBackend: .codexAgent, model: model, effort: effort,
      agentSandbox: .workspaceWrite, agentToolPolicy: AgentToolPolicy(codexArguments: ["--search"]),
      variables: ["codexAdditionalArgs": .array([.string("--ephemeral")])]), promptText: "fixture"),
    context: .init()
  )
  let params = try #require(executor.params())
  var expected: [String] = []
  if let effort { expected += ["-c", "model_reasoning_effort=\"\(effort.rawValue)\""] }
  expected += ["-c", "sandbox_mode=\"workspace-write\"", "--search", "--ephemeral", "--disable", "multi_agent"]
  #expect(params.vendor == .codex)
  #expect(params.model == model)
  #expect(vendorArguments(params) == expected)
  #expect(output.provider == "codex")
  #expect(output.model == model)
  let row = [model, effort?.rawValue ?? "absent", params.vendor.rawValue, params.model] + params.arguments
  let encodedRow = try #require(String(data: JSONEncoder().encode(row), encoding: .utf8))
  print("STUB " + encodedRow)
}

@Test(arguments: ["gpt-6.3-astra", "gpt-6.2-sol", "gpt-6.1-terra"])
func gatewayAdapterSurfacesCodexFailureAfterForwarding(model: String) async throws {
  let executor = GatewayStubExecutor(failure: GatewayRPCError(code: -32603, message: "fixture failure"))
  do {
    _ = try await AgentGatewayNodeAdapter(environment: ["PATH": ""], executorFactory: executor.factory).execute(
      .init(node: .init(id: "worker", executionBackend: .codexAgent, model: model, effort: .high),
            promptText: "fixture"), context: .init()
    )
    Issue.record("expected a provider error")
  } catch let error as AdapterExecutionError {
    #expect(error.message.contains("fixture failure"))
  }
  let params = try #require(executor.params())
  #expect(params.vendor == .codex)
  #expect(params.model == model)
  #expect(vendorArguments(params).prefix(2).elementsEqual(["-c", "model_reasoning_effort=\"high\""]))
}

@Test func gatewayAdapterPreservesCLIExecutionControls() async throws {
  let executor = GatewayStubExecutor()
  _ = try await AgentGatewayNodeAdapter(executorFactory: executor.factory).execute(
    AdapterExecutionInput(
      node: AgentNodePayload(
        id: "worker",
        executionBackend: .codexAgent,
        model: "gpt-5",
        effort: .high,
        agentSandbox: .workspaceWrite,
        agentToolPolicy: AgentToolPolicy(codexArguments: ["--search"]),
        variables: ["codexAdditionalArgs": .array([.string("--ephemeral")])]
      ),
      promptText: "prompt",
      executionIdentity: AdapterExecutionIdentity(
        workflowRunId: "run",
        workflowSessionId: "session",
        stepId: "worker"
      )
    ),
    context: AdapterExecutionContext()
  )
  let arguments = vendorArguments(try #require(executor.params()))
  #expect(arguments.contains(#"model_reasoning_effort="high""#))
  #expect(arguments.contains(#"sandbox_mode="workspace-write""#))
  #expect(!arguments.contains("--sandbox"))
  #expect(arguments.contains("--search"))
  #expect(arguments.contains("--ephemeral"))
  #expect(pairedValue(arguments, "--disable") == "multi_agent")
}

@Test func gatewayAdapterEnablesCodexSupervisorModeOnlyWhenRequested() async throws {
  let executor = GatewayStubExecutor()
  _ = try await AgentGatewayNodeAdapter(
    codexSupervisorModeEnabled: true,
    executorFactory: executor.factory
  ).execute(
    AdapterExecutionInput(
      node: AgentNodePayload(id: "worker", executionBackend: .codexAgent, model: "gpt-5", agentSandbox: .readOnly),
      promptText: "prompt"
    ),
    context: AdapterExecutionContext()
  )

  let arguments = vendorArguments(try #require(executor.params()))
  #expect(pairedValue(arguments, "--enable") == "multi_agent")
  #expect(!arguments.contains("--disable"))
}

@Test func gatewayAdapterReusesOnlyTheInheritedWorkflowSession() async throws {
  let store = AgentGatewaySessionStore()
  let first = GatewayStubExecutor(resultText: "first", vendorSessionId: "backend-session-1")
  _ = try await AgentGatewayNodeAdapter(executorFactory: first.factory, sessionStore: store).execute(
    AdapterExecutionInput(
      node: AgentNodePayload(id: "producer", executionBackend: .codexAgent, model: "gpt-5", agentSandbox: .readOnly),
      promptText: "first",
      executionIdentity: AdapterExecutionIdentity(
        workflowRunId: "run-1",
        workflowSessionId: "workflow-session-1",
        stepId: "producer"
      )
    ),
    context: AdapterExecutionContext()
  )
  #expect(first.params()?.sessionId == nil)
  #expect(first.params()?.sessionMode == .new)

  let second = GatewayStubExecutor(resultText: "second")
  _ = try await AgentGatewayNodeAdapter(executorFactory: second.factory, sessionStore: store).execute(
    AdapterExecutionInput(
      node: AgentNodePayload(id: "consumer", executionBackend: .codexAgent, model: "gpt-5", agentSandbox: .readOnly),
      promptText: "second",
      sessionPolicy: WorkflowStepSessionPolicy(mode: .reuse, inheritFromStepId: "producer"),
      executionIdentity: AdapterExecutionIdentity(
        workflowRunId: "run-1",
        workflowSessionId: "workflow-session-1",
        stepId: "consumer"
      )
    ),
    context: AdapterExecutionContext()
  )
  #expect(second.params()?.sessionId == "backend-session-1")
  #expect(second.params()?.sessionMode == .reuse)
  let resumedArguments = vendorArguments(try #require(second.params()))
  #expect(resumedArguments.contains(#"sandbox_mode="read-only""#))
  #expect(!resumedArguments.contains("--sandbox"))

  let isolatedKey = AgentGatewaySessionKey(
    workflowRunId: "run-1",
    workflowSessionId: "workflow-session-2",
    stepId: "producer"
  )
  #expect(store.sessionId(for: isolatedKey) == nil)
}

@Test func gatewayAdapterSurfacesACPErrorResponses() async throws {
  let executor = GatewayStubExecutor(
    failure: GatewayRPCError(code: -32011, message: "missing credential environment 'OPENAI_API_KEY'")
  )
  do {
    _ = try await AgentGatewayNodeAdapter(executorFactory: executor.factory).execute(
      AdapterExecutionInput(
        node: AgentNodePayload(id: "worker", executionBackend: .officialOpenAISDK, model: "gpt-5"),
        promptText: "prompt",
        executionIdentity: AdapterExecutionIdentity(
          workflowRunId: "run",
          workflowSessionId: "session",
          stepId: "worker"
        )
      ),
      context: AdapterExecutionContext()
    )
    Issue.record("expected a provider error")
  } catch let error as AdapterExecutionError {
    #expect(error.message.contains("-32011"))
    #expect(error.message.contains("missing credential"))
  }
}

@Test func gatewayAdapterFallsBackToAccumulatedChunksWithoutResultText() async throws {
  let executor = GatewayStubExecutor(steps: [.delta("hel"), .delta("lo")], resultText: "")
  let output = try await AgentGatewayNodeAdapter(executorFactory: executor.factory).execute(
    AdapterExecutionInput(
      node: AgentNodePayload(id: "worker", executionBackend: .codexAgent, model: "gpt-5", agentSandbox: .readOnly),
      promptText: "prompt",
      executionIdentity: AdapterExecutionIdentity(
        workflowRunId: "run",
        workflowSessionId: "session",
        stepId: "worker"
      )
    ),
    context: AdapterExecutionContext()
  )
  #expect(output.payload == ["text": .string("hello")])
}

@Test func gatewayAdapterTreatsMalformedBracePrefixedAnswerAsTextWithoutOutputContract() async throws {
  let executor = GatewayStubExecutor(resultText: "{malformed answer")
  let output = try await AgentGatewayNodeAdapter(executorFactory: executor.factory).execute(
    AdapterExecutionInput(
      node: AgentNodePayload(id: "worker", executionBackend: .codexAgent, model: "gpt-5", agentSandbox: .readOnly),
      promptText: "prompt"
    ),
    context: AdapterExecutionContext()
  )
  #expect(output.payload == ["text": .string("{malformed answer")])
}

@Test func gatewayAdapterKeepsDescriptionOnlyOutputOnStrictEnvelopePath() async throws {
  let executor = GatewayStubExecutor(resultText: "prose answer")
  do {
    _ = try await AgentGatewayNodeAdapter(executorFactory: executor.factory).execute(
      AdapterExecutionInput(
        node: AgentNodePayload(
          id: "worker", executionBackend: .codexAgent, model: "gpt-5",
          agentSandbox: .readOnly, output: NodeOutputContract(description: "Return an envelope")
        ),
        promptText: "prompt"
      ),
      context: AdapterExecutionContext()
    )
    Issue.record("expected validation rejection")
  } catch let error as WorkflowPublicationError {
    guard case .validationRejected = error else {
      Issue.record("unexpected publication error: \(error)")
      return
    }
  }
}

@Test func gatewayAdapterStreamsThoughtChunksOnTheThinkingChannel() async throws {
  let executor = GatewayStubExecutor(steps: [.thought("planning"), .delta("done")], resultText: "done")
  let events = GatewayEventStore()
  _ = try await AgentGatewayNodeAdapter(executorFactory: executor.factory).execute(
    AdapterExecutionInput(
      node: AgentNodePayload(id: "worker", executionBackend: .codexAgent, model: "gpt-5", agentSandbox: .readOnly),
      promptText: "prompt"
    ),
    context: AdapterExecutionContext { event in await events.append(event) }
  )
  let streamed = await events.values.filter { $0.channel == .assistant || $0.channel == .thinking }
  #expect(streamed.map(\.channel) == [.thinking, .assistant])
  #expect(streamed.map(\.eventType) == ["agent_thought_chunk", "agent_message_chunk"])
}

@Test func clientTurnRunsOneShotACPPromptAndParsesTypedResult() async throws {
  let executor = GatewayStubExecutor(
    steps: [.delta("partial")],
    resultText: "ocr text",
    usage: GatewayUsage(inputTokens: 10, outputTokens: 4, totalTokens: 14)
  )
  let turn = AgentGatewayClientTurn(executorFactory: executor.factory)

  let result = try await turn.run(AgentGatewayClientTurn.Request(
    vendor: .gemini,
    model: "gemini-3.5-flash",
    systemPrompt: "system",
    apiKeyEnvironment: "GOOGLE_API_KEY",
    workingDirectory: "/work",
    promptBlocks: [
      .text("read this"),
      .image(ACPImageContent(data: "cGRm", mimeType: "application/pdf"))
    ]
  ))

  #expect(result.stopReason == .endTurn)
  #expect(result.text == "ocr text")
  #expect(result.model == "gemini-3.5-flash")
  #expect(result.usage?.totalTokens == 14)
  let params = try #require(executor.params())
  #expect(params.vendor == .gemini)
  #expect(params.model == "gemini-3.5-flash")
  #expect(params.systemPrompt == "system")
  #expect(params.apiKeyEnvironment == "GOOGLE_API_KEY")
  #expect(params.workingDirectory == "/work")
  #expect(params.prompt == "read this")
  #expect(params.images == [GatewayImageInput(dataBase64: "cGRm", mimeType: "application/pdf")])
}

@Test func clientTurnSurfacesACPProtocolErrors() async throws {
  let executor = GatewayStubExecutor(failure: GatewayRPCError(code: -32603, message: "vendor exploded"))
  let turn = AgentGatewayClientTurn(executorFactory: executor.factory)

  await #expect(throws: AdapterExecutionError.self) {
    _ = try await turn.run(AgentGatewayClientTurn.Request(
      vendor: .gemini,
      model: "gemini-3.5-flash",
      promptBlocks: [.text("read this")]
    ))
  }
}

@Test func agentToolPolicyPresetEnablesSDKWebSearchForSupportedVendors() async throws {
  let openRouter = try AgentProviderConfiguration(
    name: "openrouter",
    baseUrl: "https://openrouter.ai/api/v1",
    apiKeyEnv: "OPENROUTER_API_KEY"
  )
  let cases: [(NodeExecutionBackend, AgentProviderConfiguration?)] = [
    (.officialOpenAISDK, nil),
    (.officialAnthropicSDK, nil),
    (.officialGeminiSDK, nil),
    (.officialOpenAISDK, openRouter)
  ]
  for (backend, provider) in cases {
    let executor = GatewayStubExecutor()
    _ = try await AgentGatewayNodeAdapter(executorFactory: executor.factory).execute(
      AdapterExecutionInput(
        node: AgentNodePayload(
          id: "worker", executionBackend: backend, model: "fixture",
          agentToolPolicy: AgentToolPolicy(preset: .webSearch), provider: provider
        ),
        promptText: "prompt"
      ),
      context: AdapterExecutionContext()
    )
    let params = try #require(executor.params())
    #expect(params.webSearch)
    if provider != nil { #expect(params.vendor == .openRouter) }
  }
}

@Test func agentToolPolicyPresetDisablesSDKWebSearchForNoneAndMissingPolicy() async throws {
  let openRouter = try AgentProviderConfiguration(
    name: "openrouter",
    baseUrl: "https://openrouter.ai/api/v1",
    apiKeyEnv: "OPENROUTER_API_KEY"
  )
  let cases: [(NodeExecutionBackend, AgentProviderConfiguration?)] = [
    (.officialOpenAISDK, nil),
    (.officialAnthropicSDK, nil),
    (.officialGeminiSDK, nil),
    (.officialOpenAISDK, openRouter)
  ]
  for policy in [AgentToolPolicy(preset: .noTools), AgentToolPolicy? .none] {
    for (backend, provider) in cases {
      let executor = GatewayStubExecutor()
      _ = try await AgentGatewayNodeAdapter(executorFactory: executor.factory).execute(
        AdapterExecutionInput(
          node: AgentNodePayload(
            id: "worker", executionBackend: backend, model: "fixture",
            agentToolPolicy: policy, provider: provider
          ),
          promptText: "prompt"
        ),
        context: AdapterExecutionContext()
      )
      #expect(try #require(executor.params()).webSearch == false)
    }
  }
}

@Test func agentToolPolicyPresetKeepsExpandedCLIArgumentsAndRejectsRawPreset() async throws {
  let cliCases: [(NodeExecutionBackend, [String])] = [
    (.codexAgent, ["--disable", "shell_tool"]),
    (.claudeCodeAgent, ["--tools", ""])
  ]
  for (backend, expectedArguments) in cliCases {
    let policy = backend == .codexAgent
      ? AgentToolPolicy(codexArguments: expectedArguments)
      : AgentToolPolicy(claudeArguments: expectedArguments)
    let executor = GatewayStubExecutor()
    _ = try await AgentGatewayNodeAdapter(executorFactory: executor.factory).execute(
      AdapterExecutionInput(
        node: AgentNodePayload(
          id: "worker", executionBackend: backend, model: "fixture", agentToolPolicy: policy
        ),
        promptText: "prompt"
      ),
      context: AdapterExecutionContext()
    )
    let params = try #require(executor.params())
    #expect(!params.webSearch)
    let args = vendorArguments(params)
    let index = try #require(args.firstIndex(of: expectedArguments[0]))
    #expect(Array(args[index..<(index + expectedArguments.count)]) == expectedArguments)
  }

  let executor = GatewayStubExecutor()
  do {
    _ = try await AgentGatewayNodeAdapter(executorFactory: executor.factory).execute(
      AdapterExecutionInput(
        node: AgentNodePayload(
          id: "worker", executionBackend: .codexAgent, model: "fixture",
          agentToolPolicy: AgentToolPolicy(preset: .webSearch)
        ),
        promptText: "prompt"
      ),
      context: AdapterExecutionContext()
    )
    Issue.record("unexpanded CLI tool-policy preset reached vendor")
  } catch let error as AdapterExecutionError {
    #expect(error.code == .invalidInput)
  }
  #expect(executor.params() == nil)
}

@Test func gatewayAdapterMapsAntigravityBackendAndSandboxArguments() async throws {
  let cases: [(AgentSandboxMode?, [String])] = [
    (.readOnly, ["--disable-slash-commands", "--effort", "high", "--sandbox", "--dangerously-skip-permissions"]),
    (.workspaceWrite, ["--disable-slash-commands", "--effort", "high", "--mode", "accept-edits", "--dangerously-skip-permissions"]),
    (.dangerFullAccess, ["--disable-slash-commands", "--effort", "high", "--dangerously-skip-permissions"])
  ]
  for (sandbox, expectedPrefix) in cases {
    let executor = GatewayStubExecutor()
    let output = try await AgentGatewayNodeAdapter(
      environment: ["RIELA_ANTIGRAVITY_AGENT_EXECUTABLE": "/custom/bin/agy"],
      executorFactory: executor.factory
    ).execute(
      AdapterExecutionInput(
        node: AgentNodePayload(
          id: "worker",
          executionBackend: .antigravityAgent,
          model: "gemini-4-neon",
          effort: .high,
          agentSandbox: sandbox
        ),
        promptText: "hello"
      ),
      context: AdapterExecutionContext()
    )
    let params = try #require(executor.params())
    #expect(params.vendor == .antigravity)
    #expect(params.model == "gemini-4-neon")
    #expect(params.executable == "/custom/bin/agy")
    #expect(vendorArguments(params) == expectedPrefix)
    #expect(output.provider == "antigravity")
    #expect(output.model == "gemini-4-neon")
  }
}

@Test func gatewayAdapterMapsMuseBackendAndSandboxArguments() async throws {
  let cases: [(AgentSandboxMode?, [String])] = [
    (.readOnly, ["--reasoning-effort", "high", "--disable-write", "--disable-shell", "--disable-approval", "--disable-request-user-input"]),
    (.workspaceWrite, ["--reasoning-effort", "high", "--disable-approval", "--disable-request-user-input", "--trust-workspace"]),
    (.dangerFullAccess, ["--reasoning-effort", "high", "--yolo", "--disable-request-user-input"]),
    (nil, ["--reasoning-effort", "high", "--disable-approval", "--disable-request-user-input"])
  ]
  for (sandbox, expectedPrefix) in cases {
    let executor = GatewayStubExecutor()
    let output = try await AgentGatewayNodeAdapter(
      environment: ["RIELA_MUSE_AGENT_EXECUTABLE": "/custom/bin/muse"],
      executorFactory: executor.factory
    ).execute(
      AdapterExecutionInput(
        node: AgentNodePayload(
          id: "worker",
          executionBackend: .museAgent,
          model: "muse-spark-1.3",
          effort: .high,
          agentSandbox: sandbox
        ),
        promptText: "hello"
      ),
      context: AdapterExecutionContext()
    )
    let params = try #require(executor.params())
    #expect(params.vendor == .muse)
    #expect(params.model == "muse-spark-1.3")
    #expect(params.executable == "/custom/bin/muse")
    #expect(vendorArguments(params) == expectedPrefix)
    #expect(output.provider == "muse")
    #expect(output.model == "muse-spark-1.3")
  }
}

private actor GatewayEventStore {
  var values: [AdapterBackendEvent] = []
  func append(_ event: AdapterBackendEvent) { values.append(event) }
}

private func pairedValue(_ arguments: [String], _ key: String) -> String? {
  guard let index = arguments.firstIndex(of: key), index + 1 < arguments.count else { return nil }
  return arguments[index + 1]
}
