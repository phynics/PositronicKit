import Foundation
import PKContracts
import PKUtilities

/// Entry point for configuring PKRuntime against OpenAI or an OpenAI-compatible endpoint.
public enum PKOpenAI: LLMProviderFactory {
    /// Creates a configured OpenAI provider for the common runtime setup path.
    public static func makeConfiguredProvider(
        apiKey: String,
        model: String = "gpt-4o",
        endpoint: String? = nil
    ) -> ConfiguredLLMProvider {
        var configuration = LLMConfiguration.openAI
        configuration.activeProviderConfiguration.apiKey = apiKey
        configuration.activeProviderConfiguration.modelName = model
        configuration.activeProviderConfiguration.utilityModel = model
        configuration.activeProviderConfiguration.fastModel = model
        if let endpoint {
            configuration.activeProviderConfiguration.endpoint = endpoint
        }
        return ConfiguredLLMProvider(
            configuration: configuration,
            client: makeClient(configuration: configuration)
        )
    }

    /// Creates an OpenAI or OpenAI-compatible client with its structured-output adapter.
    ///
    /// A path in the configured endpoint is kept as a prefix, and a trailing `/v1` is optional:
    /// `https://gateway.example/proxy` and `https://gateway.example/proxy/v1` both send chat
    /// requests to `https://gateway.example/proxy/v1/chat/completions`.
    public static func makeClient(
        configuration: LLMConfiguration
    ) -> OpenAIClient {
        makeClient(
            configuration: configuration,
            transport: URLSessionProviderHTTPTransport(
                timeoutIntervalForRequest: configuration.activeProviderConfiguration.timeoutInterval
            )
        )
    }

    package static func makeClient(
        configuration: LLMConfiguration,
        transport: any ProviderHTTPTransport
    ) -> OpenAIClient {
        let providerConfig = configuration.activeProviderConfiguration
        let endpoint = URL(string: providerConfig.endpoint)
            .flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
            .flatMap { $0.host?.isEmpty == false ? $0 : nil }
        let scheme = endpoint?.scheme ?? "https"
        return OpenAIClient(
            apiKey: providerConfig.apiKey,
            modelName: providerConfig.modelName,
            host: endpoint?.host ?? "api.openai.com",
            port: endpoint?.port ?? (scheme.lowercased() == "http" ? 80 : 443),
            scheme: scheme,
            basePath: endpoint.map(OpenAIClient.basePath(of:)) ?? "",
            timeoutInterval: providerConfig.timeoutInterval,
            maxRetries: providerConfig.maxRetries,
            transport: transport,
            structuredOutputAdapter: configuration.activeProvider == .openAI
                ? NativeJSONSchemaStructuredOutputAdapter()
                : PromptAugmentedJSONSchemaAdapter()
        )
    }

    /// Creates an embedding client for the OpenAI `/v1/embeddings` endpoint.
    ///
    /// Embedding is a separate capability from chat. The runtime never calls this client; a host
    /// uses it inside its own `AgentContextSource` or `TurnContextSource`.
    @_spi(Experimental)
    public static func makeEmbeddingClient(
        apiKey: String,
        model: String = "text-embedding-3-small",
        host: String = "api.openai.com",
        port: Int = 443,
        scheme: String = "https",
        timeoutInterval: TimeInterval = 60.0,
        maxRetries: Int = 3
    ) -> OpenAIEmbeddingClient {
        OpenAIEmbeddingClient(
            apiKey: apiKey,
            modelName: model,
            host: host,
            port: port,
            scheme: scheme,
            timeoutInterval: timeoutInterval,
            maxRetries: maxRetries
        )
    }
}
