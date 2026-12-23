import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
import struct JSONSchema.Schema
import Logging
import PKContracts
import PKUtilities
import Synchronization

/// `LLMClientProtocol` adapter over the OpenRouter chat completions API.
public actor OpenRouterClient: LLMClientProtocol {
    /// Prepares structured-output requests using OpenRouter's native JSON Schema
    /// `response_format` support.
    public let structuredOutputAdapter: any StructuredOutputAdapter = NativeJSONSchemaStructuredOutputAdapter()

    /// Optional identification OpenRouter surfaces on its public leaderboards, sent as the
    /// `HTTP-Referer`/`X-Title` headers.
    public struct Attribution: Sendable, Equatable {
        /// Sent as the `HTTP-Referer` header, if set.
        public let applicationURL: String?
        /// Sent as the `X-Title` header, if set.
        public let applicationTitle: String?

        /// Creates an attribution header set.
        public init(applicationURL: String? = nil, applicationTitle: String? = nil) {
            self.applicationURL = applicationURL
            self.applicationTitle = applicationTitle
        }
    }

    private let apiKey: String
    private nonisolated let modelName: String
    private let endpoint: URL
    private let maxRetries: Int
    private let logger = Logger.module(named: "openrouter-client")
    private let timeoutInterval: TimeInterval
    private let transport: any ProviderHTTPTransport
    private let attribution: Attribution

    /// OpenRouter selects explicit Anthropic-style breakpoints for `anthropic/*` routes and
    /// relies on upstream automatic caching for every other model (#279).
    public nonisolated var promptCachingCapability: PromptCachingCapability {
        OpenRouterPromptCache.isAnthropicRouted(model: modelName)
            ? .explicit(maxBreakpoints: OpenRouterPromptCache.maxBreakpoints)
            : .automatic
    }

    private static let defaultBaseURL = URL(string: "https://openrouter.ai/api")!

    /// Decoder for streamed `LLMStreamChunk`s. Uses `.convertFromSnakeCase` because the OpenAI/
    /// OpenRouter SSE wire format is snake_case (`tool_calls`, `finish_reason`, `prompt_tokens`)
    /// while `LLMStreamChunk` and its nested types use camelCase properties with no explicit
    /// CodingKeys. Without this, those fields silently decode to nil (YAK-23).
    package static let streamChunkDecoder_DEPRECATED: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }()

    /// Creates a client that talks to the given OpenRouter-compatible endpoint over
    /// `URLSession`.
    ///
    /// - Parameters:
    ///   - apiKey: Sent as the bearer token on every request.
    ///   - modelName: The model to request completions from, in OpenRouter's `vendor/model`
    ///     form.
    ///   - host: The API host, overridable for self-hosted or proxy endpoints.
    ///   - port: The API port; omitted from the request URL when it's the scheme's default.
    ///   - scheme: The URL scheme (`https` or `http`).
    ///   - timeoutInterval: Per-request timeout, in seconds.
    ///   - maxRetries: Retry attempts for transient transport failures before any content has
    ///     streamed to the caller.
    ///   - attribution: Optional leaderboard identification headers.
    public init(
        apiKey: String,
        modelName: String = "openai/gpt-4o",
        host: String = "openrouter.ai",
        port: Int = 443,
        scheme: String = "https",
        timeoutInterval: TimeInterval = 60.0,
        maxRetries: Int = 3,
        attribution: Attribution = .init()
    ) {
        self.init(
            apiKey: apiKey,
            modelName: modelName,
            host: host,
            port: port,
            scheme: scheme,
            timeoutInterval: timeoutInterval,
            maxRetries: maxRetries,
            transport: URLSessionProviderHTTPTransport(timeoutIntervalForRequest: timeoutInterval),
            attribution: attribution
        )
    }

    package init(
        apiKey: String,
        modelName: String = "openai/gpt-4o",
        host: String = "openrouter.ai",
        port: Int = 443,
        scheme: String = "https",
        timeoutInterval: TimeInterval = 60.0,
        maxRetries: Int = 3,
        transport: any ProviderHTTPTransport,
        attribution: Attribution = .init()
    ) {
        self.init(
            apiKey: apiKey,
            modelName: modelName,
            baseURL: Self.baseURL(scheme: scheme, host: host, port: port),
            timeoutInterval: timeoutInterval,
            maxRetries: maxRetries,
            transport: transport,
            attribution: attribution
        )
    }

    package init(
        apiKey: String,
        modelName: String = "openai/gpt-4o",
        baseURL: URL,
        timeoutInterval: TimeInterval = 60.0,
        maxRetries: Int = 3,
        attribution: Attribution = .init()
    ) {
        self.init(
            apiKey: apiKey,
            modelName: modelName,
            baseURL: baseURL,
            timeoutInterval: timeoutInterval,
            maxRetries: maxRetries,
            transport: URLSessionProviderHTTPTransport(timeoutIntervalForRequest: timeoutInterval),
            attribution: attribution
        )
    }

    package init(
        apiKey: String,
        modelName: String = "openai/gpt-4o",
        baseURL: URL,
        timeoutInterval: TimeInterval = 60.0,
        maxRetries: Int = 3,
        transport: any ProviderHTTPTransport,
        attribution: Attribution = .init()
    ) {
        self.apiKey = apiKey
        self.modelName = modelName
        self.timeoutInterval = timeoutInterval
        self.maxRetries = maxRetries
        self.transport = transport
        self.attribution = attribution
        endpoint = Self.validatedBaseURL(baseURL)
    }

    /// Returns a normalized, validated OpenRouter API base URL while retaining any configured
    /// reverse-proxy path prefix.
    package static func validatedBaseURL(from endpoint: String) -> URL {
        guard let url = URL(string: endpoint) else { return defaultBaseURL }
        return validatedBaseURL(url)
    }

    private static func baseURL(scheme: String, host: String, port: Int) -> URL {
        var components = URLComponents()
        components.scheme = scheme
        ProviderURLComponents.setHost(host, on: &components)
        ProviderURLComponents.setPort(port, for: scheme, on: &components)
        components.path = "/api"
        return components.url ?? defaultBaseURL
    }

    private static func validatedBaseURL(_ url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty else { return defaultBaseURL }

        // Percent-encoded throughout, so an encoded slash in a prefix stays one path segment.
        var path = components.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        if path.isEmpty {
            path = "/api"
        } else {
            if !path.hasPrefix("/") { path.insert("/", at: path.startIndex) }
            let lastPathComponent = path.split(separator: "/").last.map(String.init)
            if lastPathComponent?.lowercased() != "api" {
                path += "/api"
            }
        }
        components.percentEncodedPath = path
        return components.url ?? defaultBaseURL
    }

    package var currentBaseURL: URL {
        endpoint
    }

    /// Streams a chat completion from the OpenRouter API with the default (text-only) output
    /// modality.
    public func chatStream(
        messages: [LLMMessage],
        tools: [LLMToolDefinition]?,
        toolChoice: LLMToolChoice?,
        responseFormat: LLMResponseFormat?,
        generationParameters: GenerationParameters?
    ) async -> AsyncThrowingStream<LLMStreamChunk, Error> {
        await chatStream(messages: messages, tools: tools, toolChoice: toolChoice, responseFormat: responseFormat, generationParameters: generationParameters, responseModalities: [.text], audioOutput: nil)
    }

    /// Streams a chat completion from the OpenRouter API with explicit output modalities.
    ///
    /// Retries transient transport failures up to `maxRetries` times, but only before any
    /// content has been yielded to the caller — once streaming has started, a retry would
    /// duplicate content, so failures after that point are surfaced instead.
    public func chatStream(
        messages: [LLMMessage],
        tools: [LLMToolDefinition]?,
        toolChoice: LLMToolChoice?,
        responseFormat: LLMResponseFormat?,
        generationParameters: GenerationParameters?,
        responseModalities: Set<ResponseModality>,
        audioOutput: AudioOutputOptions?
    ) async -> AsyncThrowingStream<LLMStreamChunk, Error> {
        await chatStream(
            messages: messages,
            tools: tools,
            toolChoice: toolChoice,
            responseFormat: responseFormat,
            generationParameters: generationParameters,
            responseModalities: responseModalities,
            audioOutput: audioOutput,
            promptCache: nil
        )
    }

    public func chatStream(
        messages: [LLMMessage],
        tools: [LLMToolDefinition]?,
        toolChoice: LLMToolChoice?,
        responseFormat: LLMResponseFormat?,
        generationParameters: GenerationParameters?,
        responseModalities: Set<ResponseModality>,
        audioOutput: AudioOutputOptions?,
        promptCache: PromptCacheDirective?
    ) async -> AsyncThrowingStream<LLMStreamChunk, Error> {
        let modelName = self.modelName
        let logger = self.logger
        let maxRetries = self.maxRetries
        let plan = promptCache.flatMap { directive in
            OpenRouterPromptCache.isAnthropicRouted(model: modelName)
                ? OpenRouterPromptCache.plan(directive, model: modelName)
                : nil
        }
        let chatMessages = plan.map {
            OpenRouterPromptCache.apply($0, to: messages.map { OpenRouterMessage($0, provider: .openRouter, logger: logger) })
        } ?? messages.map { OpenRouterMessage($0, provider: .openRouter, logger: logger) }
        let chatTools = tools?.map(OpenRouterTool.init)
        let chatResponseFormat = ChatCompletionsWire.mapResponseFormat(responseFormat)
        let chatToolChoice = ChatCompletionsWire.mapToolChoice(toolChoice, tools: tools)
        // The tool-call recovery request repeats the streamed one without streaming or audio.
        let makeQuery: @Sendable (Bool) -> OpenRouterChatRequest = { streaming in
            OpenRouterChatRequest(
                messages: chatMessages,
                model: modelName,
                frequencyPenalty: generationParameters?.frequencyPenalty,
                maxCompletionTokens: generationParameters?.maxTokens,
                presencePenalty: generationParameters?.presencePenalty,
                responseFormat: chatResponseFormat,
                seed: generationParameters?.seed,
                temperature: generationParameters?.temperature,
                toolChoice: chatToolChoice,
                tools: chatTools,
                topP: generationParameters?.topP,
                stream: streaming,
                streamOptions: streaming ? .init(includeUsage: true) : nil,
                modalities: streaming && responseModalities.contains(.audio) ? [.text, .audio] : nil,
                audio: streaming ? audioOutput : nil,
                sessionID: promptCache?.routingKey
            )
        }

        return CancellableAsyncThrowingStream.make(of: LLMStreamChunk.self) { continuation in
            let recoveryState = Mutex(LLMToolCallRecoveryState())

            do {
                let request = try self.buildChatRequest(query: makeQuery(true))
                try await RetryPolicy.retry(
                    maxRetries: maxRetries,
                    shouldRetry: { error in
                        recoveryState.withLock { $0.shouldRetryAfterError } && RetryPolicy.isTransient(error: error)
                    },
                    operation: {
                        try await self.streamChatResponse(
                            request: request,
                            recoveryState: recoveryState,
                            logger: logger,
                            continuation: continuation,
                            audioFormat: audioOutput?.format
                        )

                        // Summarize what the model returned, so a model that emits no tool call is
                        // distinguishable from a parse/recovery failure when debugging tool calling.
                        let summary = recoveryState.withLock {
                            (finished: $0.finishedWithToolCalls, streamed: $0.sawStreamedToolCalls, yielded: $0.hasYielded)
                        }
                        logger.debug(
                            "OpenRouter stream complete (model \(modelName)): finishedWithToolCalls=\(summary.finished) sawStreamedToolCalls=\(summary.streamed) yieldedAnything=\(summary.yielded) toolsAdvertised=\(tools?.count ?? 0)"
                        )

                        if !Task.isCancelled, recoveryState.withLock(\.shouldRecoverToolCalls) {
                            logger.warning("OpenRouter stream finished with tool_calls but no streamed delta.toolCalls were received. Recovering tool calls from non-stream response.")
                            let recoveryRequest = try self.buildChatRequest(query: makeQuery(false))
                            let recoveryResult = try await self.fetchChatResponse(request: recoveryRequest)
                            if !Task.isCancelled, let recoveryChunk = self.makeToolCallRecoveryChunk(from: recoveryResult) {
                                logger.debug("OpenRouter tool-call recovery succeeded: \(recoveryChunk.choices.first?.delta.toolCalls?.count ?? 0) tool call(s) recovered")
                                continuation.yield(recoveryChunk)
                            } else {
                                let error = LLMServiceError.unexpectedResponse(
                                    provider: "OpenRouter",
                                    reason: "tool-call recovery returned no usable tool calls"
                                )
                                logger.error("\(error.userFriendlyMessage)")
                                throw error
                            }
                        }
                    }
                )
                continuation.finish()
            } catch {
                logger.error("OpenRouter stream error: \(error.localizedDescription)")
                continuation.finish(throwing: error)
            }
        }
    }

    private nonisolated func buildChatRequest(query: OpenRouterChatRequest) throws -> URLRequest {
        let chatURL = endpoint
            .appendingPathComponent("v1")
            .appendingPathComponent("chat")
            .appendingPathComponent("completions")
        var request = URLRequest(url: chatURL)
        request.httpMethod = "POST"
        request.timeoutInterval = timeoutInterval
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let applicationURL = attribution.applicationURL {
            request.setValue(applicationURL, forHTTPHeaderField: "HTTP-Referer")
        }
        if let applicationTitle = attribution.applicationTitle {
            request.setValue(applicationTitle, forHTTPHeaderField: "X-Title")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        request.httpBody = try encoder.encode(query)
        return request
    }

    private func streamChatResponse(
        request: URLRequest,
        recoveryState: borrowing Mutex<LLMToolCallRecoveryState>,
        logger: Logger,
        continuation: AsyncThrowingStream<LLMStreamChunk, Error>.Continuation,
        audioFormat: AudioFormat? = nil
    ) async throws {
        let stream = try await HTTPHelpers.openLineStream(request, transport: transport, provider: "OpenRouter")
        for try await line in stream {
            if Task.isCancelled { break }
            processSSELine(
                line,
                recoveryState: recoveryState,
                logger: logger,
                continuation: continuation,
                audioFormat: audioFormat
            )
        }
        // A 2xx stream that yields neither content nor tool calls is abnormal (e.g. a model
        // returning an empty completion). Surface it so it isn't a silent dead end.
        if !recoveryState.withLock(\.hasYielded) {
            logger.warning("OpenRouter stream completed with no content and no tool calls")
        }
    }

    private func fetchChatResponse(request: URLRequest) async throws -> OpenRouterChatResponse {
        try await HTTPHelpers.fetchDecodable(
            OpenRouterChatResponse.self,
            for: request,
            transport: transport,
            provider: "OpenRouter"
        )
    }

    private nonisolated func processSSELine(
        _ line: String,
        recoveryState: borrowing Mutex<LLMToolCallRecoveryState>,
        logger: Logger,
        continuation: AsyncThrowingStream<LLMStreamChunk, Error>.Continuation,
        audioFormat: AudioFormat? = nil
    ) {
        guard let data = HTTPHelpers.extractSSEData(from: line) else { return }
        let dataString = String(decoding: data, as: UTF8.self)

        do {
            // The wire format is snake_case (`tool_calls`, `finish_reason`) but `LLMStreamChunk`'s
            // properties are camelCase with no explicit CodingKeys. Without convertFromSnakeCase
            // those fields silently decode to nil (they are optional), so every streamed tool call
            // and every finish_reason was being dropped — breaking tool calling for all models
            // via OpenRouter, and defeating the tool-call recovery path (YAK-23). We decode into
            // the provider-specific `OpenRouterStreamChunk` (which also captures `delta.reasoning`
            // for reasoning models — STAB-7) then convert into the transport-neutral
            // `LLMStreamChunk`, mapping `reasoning` → `thinking`.
            let raw = try ChatCompletionsWire.streamChunkDecoder.decode(OpenRouterStreamChunk.self, from: data)
            let result = raw.toLLMStreamChunk(audioFormat: audioFormat, continuationProvider: .openRouter)
            recoveryState.withLock {
                $0.observe(
                    yieldedContent: result.carriesConsumerOutput,
                    streamedToolCalls: result.choices.first?.delta.toolCalls != nil,
                    finishedWithToolCalls: result.choices.contains(where: { $0.finishReason == "tool_calls" })
                )
            }
            continuation.yield(result)
        } catch {
            logger.error("Failed to decode OpenRouter chunk: \(error.localizedDescription). payloadBytes=\(data.count) payloadHash=\(redactedHash(dataString))")
            continuation.finish(throwing: error)
        }
    }

    nonisolated func makeToolCallRecoveryChunk(from responseData: Data) throws -> LLMStreamChunk? {
        let response = try JSONDecoder().decode(OpenRouterChatResponse.self, from: responseData)
        return makeToolCallRecoveryChunk(from: response)
    }

    private nonisolated func makeToolCallRecoveryChunk(from response: OpenRouterChatResponse) -> LLMStreamChunk? {
        guard let choice = response.choices.first else { return nil }
        guard choice.finishReason == "tool_calls" else { return nil }
        guard let toolCalls = choice.message.toolCalls, !toolCalls.isEmpty else { return nil }

        let chunk = response.toLLMStreamChunk(continuationProvider: .openRouter)
        return LLMStreamChunk(id: chunk.id, model: chunk.model, choices: Array(chunk.choices.prefix(1)), usage: chunk.usage)
    }

    /// Sends a non-streaming chat completion to the OpenRouter API.
    public func chatCompletion(
        messages: [LLMMessage],
        tools: [LLMToolDefinition]?,
        toolChoice: LLMToolChoice?,
        responseFormat: LLMResponseFormat?,
        generationParameters: GenerationParameters?,
        responseModalities: Set<ResponseModality> = [.text],
        audioOutput: AudioOutputOptions? = nil
    ) async throws -> LLMStreamChunk {
        try await chatCompletion(
            messages: messages,
            tools: tools,
            toolChoice: toolChoice,
            responseFormat: responseFormat,
            generationParameters: generationParameters,
            responseModalities: responseModalities,
            audioOutput: audioOutput,
            promptCache: nil
        )
    }

    /// Sends a non-streaming chat completion with an optional prompt-cache directive.
    public func chatCompletion(
        messages: [LLMMessage],
        tools: [LLMToolDefinition]?,
        toolChoice: LLMToolChoice?,
        responseFormat: LLMResponseFormat?,
        generationParameters: GenerationParameters?,
        responseModalities: Set<ResponseModality>,
        audioOutput: AudioOutputOptions?,
        promptCache: PromptCacheDirective?
    ) async throws -> LLMStreamChunk {
        try validateLLMMessageHistory(messages)
        let plan = promptCache.flatMap { directive in
            OpenRouterPromptCache.isAnthropicRouted(model: modelName)
                ? OpenRouterPromptCache.plan(directive, model: modelName)
                : nil
        }
        let chatMessages = plan.map {
            OpenRouterPromptCache.apply($0, to: messages.map { OpenRouterMessage($0, provider: .openRouter, logger: logger) })
        } ?? messages.map { OpenRouterMessage($0, provider: .openRouter, logger: logger) }
        let requestBody = OpenRouterChatRequest(
            messages: chatMessages,
            model: modelName,
            frequencyPenalty: generationParameters?.frequencyPenalty,
            maxCompletionTokens: generationParameters?.maxTokens,
            presencePenalty: generationParameters?.presencePenalty,
            responseFormat: ChatCompletionsWire.mapResponseFormat(responseFormat),
            seed: generationParameters?.seed,
            temperature: generationParameters?.temperature,
            toolChoice: ChatCompletionsWire.mapToolChoice(toolChoice, tools: tools),
            tools: tools?.map(OpenRouterTool.init),
            topP: generationParameters?.topP,
            stream: false,
            streamOptions: nil,
            modalities: responseModalities.contains(.audio) ? [.text, .audio] : nil,
            audio: audioOutput,
            sessionID: promptCache?.routingKey
        )
        let request = try buildChatRequest(query: requestBody)
        let response = try await RetryPolicy.retry(maxRetries: maxRetries) {
            try await self.fetchChatResponse(request: request)
        }
        return response.toLLMStreamChunk(audioFormat: audioOutput?.format)
    }

    /// Fetches the model IDs available from the OpenRouter models API.
    ///
    /// Retries transient transport failures up to `maxRetries` times.
    public func fetchAvailableModels() async throws -> [String]? {
        let maxRetries = self.maxRetries
        let endpoint = self.endpoint
        return try await RetryPolicy.retry(maxRetries: maxRetries) {
            let url = endpoint
                .appendingPathComponent("v1")
                .appendingPathComponent("models")
            var request = URLRequest(url: url)
            request.timeoutInterval = self.timeoutInterval
            return try await HTTPHelpers.fetchDecodable(
                OpenRouterModelsResponse.self,
                for: request,
                transport: self.transport,
                provider: "OpenRouter"
            ).data.map(\.id).sorted()
        }
    }

}
