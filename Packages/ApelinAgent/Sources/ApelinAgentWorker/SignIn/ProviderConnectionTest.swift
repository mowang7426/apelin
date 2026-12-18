import ApelinProtocol
import Foundation
import KWWKAI

/// One real round trip against a configured endpoint. The probe sends a tiny
/// completion request and only reports a local verdict, never the body.
enum ProviderConnectionTest {
    static func probe(
        endpoint: URL, key: String, model: String, format: String,
        headers raw: String?, userAgent: String?,
        fetch: ProviderBalance.Fetch = ProviderBalance.fetch,
    ) async -> AgentConnectionTestResponse {
        guard !key.isEmpty, key.count <= 4096, !key.contains("\r"), !key.contains("\n") else {
            return AgentConnectionTestResponse(succeeded: false, message: "Enter a valid API key without spaces or line breaks.")
        }
        let body: [String: Any] = format == "responses"
            ? ["model": model, "input": "Reply with OK.", "max_output_tokens": 16]
            : ["model": model, "messages": [["role": "user", "content": "Reply with OK."]], "max_tokens": 16]
        guard let payload = try? JSONSerialization.data(withJSONObject: body) else {
            return AgentConnectionTestResponse(succeeded: false, message: "Unable to build the test request.")
        }
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.httpBody = payload
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        if let userAgent, !userAgent.isEmpty, !userAgent.contains("\r"), !userAgent.contains("\n") {
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }
        if let raw, let data = raw.data(using: .utf8),
           let custom = try? JSONDecoder().decode([String: String].self, from: data) {
            for (name, value) in custom.prefix(64) where !name.isEmpty && !value.contains("\r") && !value.contains("\n") {
                request.setValue(value, forHTTPHeaderField: name)
            }
        }
        do {
            let (data, response) = try await fetch(request)
            guard response.url == request.url else {
                return AgentConnectionTestResponse(succeeded: false, message: "The endpoint answered from a different address. Check the base URL.")
            }
            switch response.statusCode {
            case 200:
                guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    return AgentConnectionTestResponse(succeeded: false, message: "The endpoint answered, but not with a completion. Check the API format.")
                }
                guard object["error"] == nil else {
                    return AgentConnectionTestResponse(succeeded: false, message: "The endpoint returned an error for this key and model.")
                }
                let recognized = format == "responses" ? object["output"] != nil : object["choices"] != nil
                return AgentConnectionTestResponse(
                    succeeded: recognized, model: model,
                    message: recognized ? nil : "The endpoint answered, but not with a completion. Check the API format.",
                )
            case 401, 403: return AgentConnectionTestResponse(succeeded: false, message: "The endpoint rejected this API key.")
            case 404: return AgentConnectionTestResponse(succeeded: false, message: "No completion API answered at this base URL.")
            case 429: return AgentConnectionTestResponse(succeeded: false, message: "The endpoint is rate limiting requests right now.")
            case 400, 422: return AgentConnectionTestResponse(succeeded: false, message: "The endpoint rejected the test request. Check the model ID and API format.")
            default: return AgentConnectionTestResponse(succeeded: false, message: "The endpoint answered with an error.")
            }
        } catch let error as URLError where error.code == .timedOut {
            return AgentConnectionTestResponse(succeeded: false, message: "The endpoint did not answer in time.")
        } catch {
            return AgentConnectionTestResponse(succeeded: false, message: "The endpoint could not be reached.")
        }
    }
}