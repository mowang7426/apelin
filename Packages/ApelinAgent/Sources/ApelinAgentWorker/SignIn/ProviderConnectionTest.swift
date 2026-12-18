import ApelinProtocol
import Foundation
import KWWKAI

/// One real round trip against a configured endpoint. The probe sends a tiny
/// completion request and only reports a local verdict, never the body.
enum ProviderConnectionTest {
    static func probe(
        endpoint: URL, modelsEndpoint: URL, key: String, model: String?, format: String,
        headers raw: String?, userAgent: String?,
        fetch: ProviderBalance.Fetch = ProviderBalance.fetch,
    ) async -> AgentConnectionTestResponse {
        guard !key.isEmpty, key.count <= 4096, !key.contains("\r"), !key.contains("\n") else {
            return AgentConnectionTestResponse(succeeded: false, message: "Enter a valid API key without spaces or line breaks.")
        }

        var selectedModel = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if selectedModel.isEmpty {
            let discovery = await discoverModel(
                endpoint: modelsEndpoint, key: key, headers: raw, userAgent: userAgent, fetch: fetch,
            )
            guard let discovered = discovery.model else {
                return discovery.failure ?? AgentConnectionTestResponse(
                    succeeded: false, message: String(localized: "Enter the model ID accepted by this provider."),
                )
            }
            selectedModel = discovered
        }

        let body: [String: Any] = format == "responses"
            ? ["model": selectedModel, "input": "Reply with OK.", "max_output_tokens": 1]
            : ["model": selectedModel, "messages": [["role": "user", "content": "Reply with OK."]], "max_tokens": 1]
        guard let payload = try? JSONSerialization.data(withJSONObject: body) else {
            return AgentConnectionTestResponse(succeeded: false, message: "Unable to build the test request.")
        }
        var request = makeRequest(endpoint, method: "POST", key: key, headers: raw, userAgent: userAgent)
        request.httpBody = payload
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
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
                    succeeded: recognized,
                    message: recognized ? nil : "The endpoint answered, but not with a completion. Check the API format.",
                    model: selectedModel,
                )
            case 401, 403: return AgentConnectionTestResponse(succeeded: false, message: "The endpoint rejected this API key.")
            case 404: return AgentConnectionTestResponse(succeeded: false, message: String(localized: "The endpoint could not find the selected model or API route. Check the model ID, base URL and API format."))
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

    private static func discoverModel(
        endpoint: URL, key: String, headers: String?, userAgent: String?, fetch: ProviderBalance.Fetch,
    ) async -> (model: String?, failure: AgentConnectionTestResponse?) {
        let request = makeRequest(endpoint, method: "GET", key: key, headers: headers, userAgent: userAgent)
        do {
            let (data, response) = try await fetch(request)
            guard response.url == request.url else {
                return (nil, AgentConnectionTestResponse(succeeded: false, message: "The endpoint answered from a different address. Check the base URL."))
            }
            guard response.statusCode == 200, data.count <= 4 * 1024 * 1024,
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                let message: String
                switch response.statusCode {
                case 401, 403: message = "The endpoint rejected this API key."
                case 404: message = String(localized: "Enter the model ID accepted by this provider.")
                case 429: message = "The endpoint is rate limiting requests right now."
                default: message = String(localized: "Enter the model ID accepted by this provider.")
                }
                return (nil, AgentConnectionTestResponse(succeeded: false, message: message))
            }
            let entries = (root["data"] as? [[String: Any]])
                ?? (root["models"] as? [[String: Any]])
                ?? (root["items"] as? [[String: Any]])
                ?? []
            let model = entries.compactMap { ($0["id"] ?? $0["name"]) as? String }
                .first { !$0.isEmpty && $0.count <= 256 && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }
            guard let model else {
                return (nil, AgentConnectionTestResponse(succeeded: false, message: String(localized: "Enter the model ID accepted by this provider.")))
            }
            return (model, nil)
        } catch let error as URLError where error.code == .timedOut {
            return (nil, AgentConnectionTestResponse(succeeded: false, message: "The endpoint did not answer in time."))
        } catch {
            return (nil, AgentConnectionTestResponse(succeeded: false, message: "The endpoint could not be reached."))
        }
    }

    private static func makeRequest(_ endpoint: URL, method: String, key: String, headers raw: String?, userAgent: String?) -> URLRequest {
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = method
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
        return request
    }
}
