//
//  LanguageModelService.swift
//  PocketAI
//
//  Created by devon jerothe on 5/23/25.
//

import Foundation
import SwiftLLMSDK

@Observable
final class LanguageModelService {
    private var runtimeConnectionSettings: ConnectionSettingsModel
    var koboldManager: APIManager<KoboldAPI>?
    var openRouterManager: APIManager<OpenRouterAPI>?
    var openAICustom: APIManager<OpenAPI>?
    var contextBuilder: ContextManager?

    var selectedModel: String?
    var availableModels: [OpenRouterModel] = []
    var availableOpenAIModels: [OpenAIModel] = []
    var maxContextLength: Int = 26000

    /// Session for API requests. Its request timeout tracks the connection's configured
    /// timeout so a long prompt-processing phase isn't cut off by the session default.
    @ObservationIgnored private var requestSession: URLSession?
    @ObservationIgnored private var requestSessionTimeout: TimeInterval?

    init(initialConnectionSettings: ConnectionSettingsModel) {
        var normalizedSettings = initialConnectionSettings
        normalizedSettings.ensureNonEmptySequences()
        self.runtimeConnectionSettings = normalizedSettings

        setupManagers()
    }

    /// Returns a session whose per-request (idle) timeout matches `timeout`, reusing the
    /// current one when unchanged. Replaced sessions finish in-flight tasks before invalidating.
    private func session(forTimeout timeout: TimeInterval) -> URLSession {
        if let requestSession, requestSessionTimeout == timeout {
            return requestSession
        }

        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = timeout
        let session = URLSession(configuration: configuration)

        requestSession?.finishTasksAndInvalidate()
        requestSession = session
        requestSessionTimeout = timeout
        return session
    }

    private func setupManagers() {
        // Applies to generation (streaming and non-streaming) and is the longest gap allowed
        // without data, which includes the wait for the first token.
        let timeout = TimeInterval(runtimeConnectionSettings.activeRequestTimeout)
        let urlSession = session(forTimeout: timeout)

        if let host = runtimeConnectionSettings.activeHost,
            let port = runtimeConnectionSettings.activePort
        {
            self.koboldManager = .init(
                forService: KoboldAPI(
                    urlSession: urlSession,
                    host: host,
                    port: port,
                    timeoutInterval: timeout
                )
            )
        } else {
            self.koboldManager = nil
        }

        let openAISettings = runtimeConnectionSettings.openAISettings
        self.openAICustom = .init(
            forService: OpenAPI(
                urlSession: urlSession,
                timeoutInterval: timeout,
                baseURL: openAISettings?.baseURL ?? "",
                selectedModel: openAISettings?.selectedModel ?? "",
                apiKey: openAISettings?.apiKey
            )
        )

        self.openRouterManager = .init(
            forService: OpenRouterAPI(
                urlSession: urlSession,
                timeoutInterval: timeout,
                selectedModel: runtimeConnectionSettings.openRouterSettings?.selectedModel,
                apiKey: runtimeConnectionSettings.openRouterSettings?.apiKey
            )
        )

        if runtimeConnectionSettings.connectionType == .OpenRouter
            || runtimeConnectionSettings.connectionType == .OpenAI
        {
            self.selectedModel = runtimeConnectionSettings.activeSelectedModel
        }
    }

    private func contextManager(for chatModel: ChatModel) async -> ContextManager {
        // Ensure both the context manager is active, and contains the current chat
        if let contextBuilder, contextBuilder.chat.id == chatModel.id {
            contextBuilder.syncSettigns(runtimeConnectionSettings)
            return contextBuilder
        }

        let manager = ContextManager(
            from: chatModel,
            runtimeConnectionSettings
        )
        await manager.prepare()
        self.contextBuilder = manager
        return manager
    }

    func connect() async -> Bool {
        print("Connecting to \(runtimeConnectionSettings.connectionType)")
        print("Current Context Length: \(runtimeConnectionSettings.activeContextLength ?? 0)")
        switch runtimeConnectionSettings.connectionType {
        case .KoboldAPI:
            let result = await koboldManager?.connect()
            switch result {
            case .success(let name):

                // Set Max Context Length
                let result = await getMaxContextLength()
                self.maxContextLength = result ?? 26000

                self.selectedModel = name
                return true
            case .failure(let error):
                print("Error: \(error)")
            case .none:
                print("ERROR: Unexpected Error")
            }
        case .OpenRouter:
            let result = await openRouterManager?.connect()
            switch result {
            case .success(_):
                return true
            case .failure(let error):
                print("Error: \(error)")
            case .none:
                print("ERROR: Unexpected Error")
            }
        case .OpenAI:
            let result = await openAICustom?.connect()
            switch result {
            case .success(let model):
                self.selectedModel = model
                return true
            case .failure(let error):
                print("ERROR: \(error)")
            case .none:
                print("ERROR: Unexpected Error")
            }
        }
        return false
    }

    func disconnect() {
        selectedModel = nil
    }

    func initContextManager(
        chatModel: ChatModel
    ) async {
        _ = await contextManager(for: chatModel)
    }

    func sendStreamedMessage(
        chatModel: ChatModel,
        userPersona: UserPersonaModel?,
        continued: Bool = false,
        // trimmedPrompt: String
    ) async -> AsyncStream<ModelResponse> {
        let contextBuilder = await contextManager(for: chatModel)

        let connectionType = runtimeConnectionSettings.connectionType
        // `forceThinking` only applies to KoboldAPI Text Completion. ChatCompletion
        // APIs toggle reasoning via `reasoningEffort` on the request builder instead.
        let forceThinking = runtimeConnectionSettings.forceThinkingEnabled
        // For ChatCompletion, reasoning is enabled by passing `.medium` and disabled by
        // passing `.none`. `disableReasoning` is the user-facing toggle for these APIs.
        let reasoningEffort: OpenRouterReasoningEffort =
            connectionType == .KoboldAPI
            ? .medium
            : (runtimeConnectionSettings.disableReasoning ? .none : .medium)

        let contextResult = await contextBuilder.buildContext(
            chat: chatModel,
            continued: continued,
            forceThinking: forceThinking
        )

        let (stream, continuation) = AsyncStream<ModelResponse>.makeStream()
        var streamResponse: AsyncStream<Result<ModelResponse, APIError>>

        switch runtimeConnectionSettings.connectionType {
        case .KoboldAPI:
            guard let koboldManager = koboldManager else {
                streamResponse = AsyncStream { continuation in
                    continuation.yield(.failure(.invalidService))
                    continuation.finish()
                }
                break
            }

            if let contextMessages = contextResult?.chatCompletion {
                streamResponse = koboldManager.streamMessage(
                    builder: koboldChatRequestBuilder(messages: contextMessages.messages)
                )
            } else if let contextPrompt = contextResult?.textCompletion {
                streamResponse = koboldManager.streamMessage(
                    builder: koboldTextRequestBuilder(
                        prompt: contextPrompt.prompt,
                        memory: contextPrompt.memory
                    )
                )
            } else {
                streamResponse = AsyncStream { continuation in
                    continuation.yield(.failure(.invalidService))
                    continuation.finish()
                }
            }
        case .OpenRouter:
            guard let openRouterManager = openRouterManager else {
                streamResponse = AsyncStream { continuation in
                    continuation.yield(.failure(.invalidService))
                    continuation.finish()
                }
                break
            }

            guard let contextMessages = contextResult?.chatCompletion else {
                streamResponse = AsyncStream { continuation in
                    continuation.yield(.failure(.invalidService))
                    continuation.finish()
                }
                break
            }

            guard let selectedModel = self.selectedModel else {
                streamResponse = AsyncStream { continuation in
                    continuation.yield(.failure(.invalidService))
                    continuation.finish()
                }
                break
            }

            let promptBuilder = OpenRouterRequestBuilder(
                model: selectedModel,
                messages: contextMessages.messages,
                stop: stopSequences,
                temperature: runtimeConnectionSettings.temperature,
                topP: runtimeConnectionSettings.topP,
                minP: runtimeConnectionSettings.minP,
                topA: runtimeConnectionSettings.topA,
                topK: runtimeConnectionSettings.topK,
                maxTokens: runtimeConnectionSettings.activeResponseLength ?? 240,
                repetitionPenalty: runtimeConnectionSettings.repetitionPenalty,
                stream: true,
                excludeThinking: false,
                reasoningEffort: reasoningEffort
            )

            streamResponse = openRouterManager.streamMessage(builder: promptBuilder)
        case .OpenAI:
            guard let openAICustom = openAICustom else {
                streamResponse = AsyncStream { continuation in
                    continuation.yield(.failure(.invalidService))
                    continuation.finish()
                }
                break
            }

            guard let contextMessages = contextResult?.chatCompletion else {
                streamResponse = AsyncStream { continuation in
                    continuation.yield(.failure(.invalidService))
                    continuation.finish()
                }
                break
            }

            guard let selectedModel = runtimeConnectionSettings.activeSelectedModel else {
                streamResponse = AsyncStream { continuation in
                    continuation.yield(.failure(.invalidService))
                    continuation.finish()
                }
                break
            }

            let promptBuilder = ChatCompletionRequestBuilder(
                model: selectedModel,
                messages: contextMessages.messages,
                stop: stopSequences,
                temperature: runtimeConnectionSettings.temperature,
                topP: runtimeConnectionSettings.topP,
                maxTokens: runtimeConnectionSettings.activeResponseLength ?? 240,
                stream: true,
                reasoningEffort: reasoningEffort
            )

            streamResponse = openAICustom.streamMessage(builder: promptBuilder)
        }
        let forwardingTask = Task(priority: .medium) {
            defer { continuation.finish() }

            for await response in streamResponse {
                switch response {
                case .success(let modelResponse):
                    continuation.yield(modelResponse)
                case .failure(let error):
                    // A user-initiated stop is not an error; just end the stream.
                    if Task.isCancelled || Self.isCancellation(error) {
                        return
                    }
                    let displayError = AppLLMErrorDisplay.from(
                        error,
                        provider: currentLLMProvider
                    )
                    logAPIError(error)
                    let errorResponse = ModelResponse(
                        role: "assistant",
                        disconnect: true,
                        error: displayError.asLLMError(provider: currentLLMProvider)
                    )
                    continuation.yield(errorResponse)
                    return
                }
            }
        }
        // When the consumer stops listening (e.g. the user taps Stop), stop forwarding
        // so the SDK stream is terminated and its network request can be cancelled.
        continuation.onTermination = { termination in
            if case .cancelled = termination {
                forwardingTask.cancel()
            }
        }
        return stream
    }

    // Put all context switching of service type in this class and out of the view models.
    func sendMessage(chatModel: ChatModel, continued: Bool = false) async -> ModelResponse? {
        let contextBuilder = await contextManager(for: chatModel)

        let connectionType = runtimeConnectionSettings.connectionType
        // `forceThinking` only applies to KoboldAPI Text Completion. ChatCompletion
        // APIs toggle reasoning via `reasoningEffort` on the request builder instead.
        let forceThinking = runtimeConnectionSettings.forceThinkingEnabled
        // For ChatCompletion, reasoning is enabled by passing `.medium` and disabled by
        // passing `.none`. `disableReasoning` is the user-facing toggle for these APIs.
        let reasoningEffort: OpenRouterReasoningEffort =
            connectionType == .KoboldAPI
            ? .medium
            : (runtimeConnectionSettings.disableReasoning ? .none : .medium)

        let contextResult = await contextBuilder.buildContext(
            chat: chatModel,
            continued: continued,
            forceThinking: forceThinking
        )

        var serviceResponse: Result<ModelResponse, APIError>?

        switch runtimeConnectionSettings.connectionType {
        case .KoboldAPI:

            if let contextMessages = contextResult?.chatCompletion {
                serviceResponse = await koboldManager?.sendMessage(
                    builder: koboldChatRequestBuilder(messages: contextMessages.messages)
                )
            } else if let contextPrompt = contextResult?.textCompletion {
                serviceResponse = await koboldManager?.sendMessage(
                    builder: koboldTextRequestBuilder(
                        prompt: contextPrompt.prompt,
                        memory: contextPrompt.memory
                    )
                )
            } else {
                return ModelResponse(
                    role: "assistant",
                    disconnect: true, 
                    error: LLMError(
                        message: "Failed to load context manager", 
                        provider: .kobold, 
                        source: .sdk, 
                        category: .unknown
                    )
                )
            }
        case .OpenRouter:
            guard let contextMessages = contextResult?.chatCompletion else {
                return ModelResponse(
                    role: "assistant",
                    disconnect: true, 
                    error: LLMError(
                        message: "Failed to load context manager", 
                        provider: .openRouter, 
                        source: .sdk, 
                        category: .unknown
                    )
                )
            }

            guard let selectedModel = self.selectedModel else {
                return ModelResponse(
                    role: "assistant",
                    disconnect: true, 
                    error: LLMError(
                        message: "No Model Selected", 
                        provider: .openRouter, 
                        source: .sdk, 
                        category: .invalidRequest
                    )
                )
            }

            let promptBuilder = OpenRouterRequestBuilder(
                model: selectedModel,
                messages: contextMessages.messages,
                stop: stopSequences,
                temperature: runtimeConnectionSettings.temperature,
                topP: runtimeConnectionSettings.topP,
                minP: runtimeConnectionSettings.minP,
                topA: runtimeConnectionSettings.topA,
                topK: runtimeConnectionSettings.topK,
                maxTokens: runtimeConnectionSettings.activeResponseLength ?? 240,
                repetitionPenalty: runtimeConnectionSettings.repetitionPenalty,
                stream: false,
                reasoningEffort: reasoningEffort
            )

            serviceResponse = await openRouterManager?.sendMessage(builder: promptBuilder)
        case .OpenAI:
            guard let contextMessages = contextResult?.chatCompletion else {
                return ModelResponse(
                    role: "assistant",
                    disconnect: true, 
                    error: LLMError(
                        message: "Failed to load context manager", 
                        provider: .openAICompatible, 
                        source: .sdk, 
                        category: .unknown
                    )
                )
            }

            guard let selectedModel = runtimeConnectionSettings.activeSelectedModel else {
                return ModelResponse(
                    role: "assistant",
                    disconnect: true, 
                    error: LLMError(
                        message: "No Model Selected", 
                        provider: .openAICompatible, 
                        source: .sdk, 
                        category: .invalidRequest
                    )
                )
            }

            let promptBuilder = ChatCompletionRequestBuilder(
                model: selectedModel,
                messages: contextMessages.messages,
                stop: stopSequences,
                temperature: runtimeConnectionSettings.temperature,
                topP: runtimeConnectionSettings.topP,
                maxTokens: runtimeConnectionSettings.activeResponseLength ?? 240,
                stream: false,
                reasoningEffort: reasoningEffort
            )

            serviceResponse = await openAICustom?.sendMessage(builder: promptBuilder)
        }

        switch serviceResponse {
        case .success(let model):
            return model
        case .failure(let error):
            let displayError = AppLLMErrorDisplay.from(
                error,
                provider: currentLLMProvider
            )
            logAPIError(error)
            let errorResponse = ModelResponse(
                role: "assistant",
                disconnect: true,
                error: displayError.asLLMError(provider: currentLLMProvider)
            )
            return errorResponse
        default:
            return ModelResponse(
                role: "assistant",
                disconnect: true, 
                error: LLMError(
                    message: "There was an error processing your request. Please try again later.", 
                    provider: .unknown, 
                    source: .sdk, 
                    category: .unknown
                )
            )
        }
    }

    /// Updates the service's runtime settings and refreshes API managers when the
    /// connection identity changes.
    func updateConnectionSettings(_ newConnectionSettings: ConnectionSettingsModel) {
        var normalizedSettings = newConnectionSettings
        normalizedSettings.ensureNonEmptySequences()

        let shouldRebuildManagers =
            normalizedSettings.activeHost != runtimeConnectionSettings.activeHost
            || normalizedSettings.activePort != runtimeConnectionSettings.activePort
            || normalizedSettings.openRouterSettings?.apiKey
                != runtimeConnectionSettings.openRouterSettings?.apiKey
            || normalizedSettings.openRouterSettings?.selectedModel
                != runtimeConnectionSettings.openRouterSettings?.selectedModel
            || normalizedSettings.openAISettings?.baseURL
                != runtimeConnectionSettings.openAISettings?.baseURL
            || normalizedSettings.openAISettings?.apiKey
                != runtimeConnectionSettings.openAISettings?.apiKey
            || normalizedSettings.openAISettings?.selectedModel
                != runtimeConnectionSettings.openAISettings?.selectedModel
            || normalizedSettings.connectionType != runtimeConnectionSettings.connectionType
            || normalizedSettings.activeRequestTimeout
                != runtimeConnectionSettings.activeRequestTimeout

        self.runtimeConnectionSettings = normalizedSettings
        contextBuilder?.syncSettigns(normalizedSettings)

        if shouldRebuildManagers {
            setupManagers()
        }
    }

    /// Single source for Kobold sampler settings so text and chat completion
    /// generate with identical samplers.
    private func koboldTextRequestBuilder(prompt: String, memory: String?) -> KoboldRequestBuilder {
        KoboldRequestBuilder(
            prompt: prompt,
            memory: memory,
            maxContextLength: runtimeConnectionSettings.activeContextLength ?? 4096,
            maxLength: runtimeConnectionSettings.activeResponseLength ?? 240,
            temperature: runtimeConnectionSettings.temperature,
            tfs: runtimeConnectionSettings.tfs,
            topA: runtimeConnectionSettings.topA,
            topK: runtimeConnectionSettings.topK,
            topP: runtimeConnectionSettings.topP,
            minP: runtimeConnectionSettings.minP,
            typical: Int(runtimeConnectionSettings.typicalP),
            repetitionPenalty: runtimeConnectionSettings.repetitionPenalty,
            repetitionRange: runtimeConnectionSettings.repetitionRange,
            repetitionSlope: runtimeConnectionSettings.repetitionSlope,
            stopSequence: stopSequences,
            samplerOrder: runtimeConnectionSettings.samplerOrder
        )
    }

    /// Chat completion keeps the text-completion samplers. Memory is already part of
    /// `messages` as system messages, so no prompt or memory is copied over.
    private func koboldChatRequestBuilder(messages: [RequestBodyMessages]) -> KoboldChatRequestBuilder {
        KoboldChatRequestBuilder(
            messages: messages,
            samplersFrom: koboldTextRequestBuilder(prompt: "", memory: nil)
        )
    }

    private var stopSequences: [String] {
        [
            runtimeConnectionSettings.userStopSequence,
            runtimeConnectionSettings.botStopSequence,
            runtimeConnectionSettings.systemStopSequence,
        ]
        .filter { $0.isEmpty == false }
    }

    /// Asks the backend to stop generating. Client-side cancellation (cancelling the
    /// consuming task) closes the connection for every provider; KoboldCPP keeps
    /// generating server-side unless it is explicitly aborted.
    func abortGeneration() async {
        guard runtimeConnectionSettings.connectionType == .KoboldAPI,
            let host = runtimeConnectionSettings.activeHost,
            let port = runtimeConnectionSettings.activePort,
            let url = URL(string: "http://\(host):\(port)/api/extra/abort")
        else {
            return
        }

        // TODO: Replace with `koboldManager?.abortGeneration()` once the app depends on a
        // SwiftLLMSDK release that includes it (branch `jax39-stream-cancellation`).
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("{}".utf8)

        do {
            _ = try await URLSession.shared.data(for: request)
        } catch {
            print("Failed to abort Kobold generation: \(error)")
        }
    }

    static func isCancellation(_ error: APIError) -> Bool {
        if case .llmError(let llmError) = error {
            return llmError.category == .cancelled || llmError.source == .cancellation
        }
        return false
    }

    private var currentLLMProvider: LLMProvider {
        switch runtimeConnectionSettings.connectionType {
        case .KoboldAPI:
            return .kobold
        case .OpenRouter:
            return .openRouter
        case .OpenAI:
            return .openAICompatible
        }
    }

    private func logAPIError(_ error: APIError) {
        let displayError = AppLLMErrorDisplay.from(error, provider: currentLLMProvider)
        print("LLM error \(displayError.debugSummary) message=\(displayError.message)")

        if case .llmError(let llmError) = error {
            if let rawBody = llmError.rawBody {
                print("LLM raw body: \(rawBody)")
            }

            if let rawEvent = llmError.rawEvent {
                print("LLM raw event: \(rawEvent)")
            }
        }
    }

    private var defaultRolePlayPrompt: String {
        TemplatePrompts().defaultRolePlayPrompt(
            thinkingStartSequence: runtimeConnectionSettings.thinkingStartSequence,
            thinkingStopSequence: runtimeConnectionSettings.thinkingStopSequence
        )
    }

    // MARK: - Kobold Functions
    func getMaxContextLength() async -> Int? {
        guard let manager = koboldManager, runtimeConnectionSettings.connectionType == .KoboldAPI
        else {
            print("No Kobold Manager")
            return nil
        }
        let result = await manager.getMaxContextLength()
        switch result {
        case .success(let maxContextLength):
            return maxContextLength
        case .failure(let error):
            print("Error: \(error)")
            return nil
        }
    }

    func getTokenCount(string: String) async -> Int {
        guard let manager = koboldManager, runtimeConnectionSettings.connectionType == .KoboldAPI
        else {
            print("No Kobold Manager")
            return 0
        }
        let result = await manager.countTokens(text: string)
        switch result {
        case .success(let tokenCount):
            return tokenCount
        case .failure(let error):
            print("Error: \(error)")
            return 0
        }
    }

    // MARK: - Chat Completion Functions
    func getAvailableModels() async {
        switch runtimeConnectionSettings.connectionType {
        case .OpenRouter:
            guard let manager = openRouterManager else {
                print("No OpenRouter Manager")
                return
            }
            let result = await manager.getAvailableModels()
            switch result {
            case .success(let models):
                self.availableModels = models
            case .failure(let error):
                print("Error: \(error)")
            }
        case .OpenAI:
            guard let manager = openAICustom else {
                print("No OpenAI Manager")
                return
            }
            let result = await manager.getAvailableModels()
            switch result {
            case .success(let models):
                self.availableOpenAIModels = models
            case .failure(let error):
                print("Error: \(error)")
            }
        case .KoboldAPI:
            return
        }
    }
}
