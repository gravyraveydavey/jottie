import Foundation
import Logging
import MCP

/// SDK 0.12.1 decodes experimental client capabilities as [String: String].
/// MCP permits arbitrary JSON there (including Codex's tool-search capability).
/// Jottie uses none of these extensions; omit only unsupported values before
/// SDK decoding, preserving all standard capabilities and every tool request.
actor CompatibleTransport: Transport {
    private let base: any Transport
    nonisolated let logger: Logger
    init(base: any Transport = StdioTransport(), logger: Logger = Logger(label: "jottie.mcp")) {
        self.base = base; self.logger = logger
    }
    func connect() async throws { try await base.connect() }
    func disconnect() async { await base.disconnect() }
    func send(_ data: Data) async throws { try await base.send(data) }
    func receive() -> AsyncThrowingStream<Data, any Error> {
        let base = base
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await data in await base.receive() { continuation.yield(try Self.normalise(data)) }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
    static func normalise(_ data: Data) throws -> Data {
        guard var message = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              message["method"] as? String == "initialize",
              var params = message["params"] as? [String: Any],
              var capabilities = params["capabilities"] as? [String: Any],
              let experimental = capabilities["experimental"] as? [String: Any] else { return data }
        capabilities["experimental"] = experimental.filter { $0.value is String }
        params["capabilities"] = capabilities; message["params"] = params
        return try JSONSerialization.data(withJSONObject: message)
    }
}
