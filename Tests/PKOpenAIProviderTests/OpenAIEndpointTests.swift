import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
@testable import PKOpenAIProvider
import PKContracts
import PKTestSupport
import PKUtilities
import Testing

@Suite("OpenAI endpoint paths")
struct OpenAIEndpointTests {
    @Test("Configured endpoints keep their path prefix for every operation", arguments: [
        // No prefix.
        ("https://api.openai.com", "https://api.openai.com"),
        ("https://gateway.example/", "https://gateway.example"),
        // A path prefix.
        ("https://openrouter.ai/api", "https://openrouter.ai/api"),
        ("https://gateway.example:8443/proxy/openai/", "https://gateway.example:8443/proxy/openai"),
        ("https://gateway.example/tenant%2Fa", "https://gateway.example/tenant%2Fa"),
        // A trailing version segment is not doubled, but only a whole segment counts.
        ("http://localhost:1234/v1", "http://localhost:1234"),
        ("https://gateway.example/proxy/v1/", "https://gateway.example/proxy"),
        ("https://gateway.example/proxyv1", "https://gateway.example/proxyv1"),
        // The port defaults from the scheme.
        ("http://localhost", "http://localhost"),
        ("http://localhost:443", "http://localhost:443"),
        // An endpoint without a host contributes nothing.
        ("not-a-url", "https://api.openai.com"),
    ])
    func endpointPathIsPreserved(endpoint: String, expectedBase: String) async throws {
        let transport = ScriptedProviderHTTPTransport(responses: [.dataResponse(Data(#"{"data":[]}"#.utf8))])
        let client = PKOpenAI.makeClient(
            configuration: .fixture(
                endpoint: endpoint, modelName: "gpt-4o", apiKey: "test", activeProvider: .openAI
            ),
            transport: transport
        )

        let messages = [LLMMessage(role: .user, content: "hello")]
        let chat = try client.makeChatRequest(
            messages: messages, tools: nil, toolChoice: nil, responseFormat: nil, generationParameters: nil,
            responseModalities: [.text], audioOutput: nil, stream: true
        )
        let responses = try client.makeResponsesRequest(
            messages: messages, tools: nil, toolChoice: nil, responseFormat: nil, generationParameters: nil,
            stream: true
        )
        _ = try await client.fetchAvailableModels()
        let models = await transport.requestURLs()

        #expect(chat.url?.absoluteString == "\(expectedBase)/v1/chat/completions")
        #expect(responses.url?.absoluteString == "\(expectedBase)/v1/responses")
        #expect(models.map(\.absoluteString) == ["\(expectedBase)/v1/models"])
    }
}
