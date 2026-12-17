import enum ApelinProtocol.AgentContextBudget
import struct ApelinProtocol.AgentModelLimits
import enum ApelinProtocol.AgentToolName
import struct ApelinToolCore.ToolManifestPolicy
import Foundation
import KWWKAgent
import KWWKAI

/// Immutable session settings filled by the host from app preferences and the project record.
struct AgentSessionConfiguration: Sendable {
    var id: String = UUID().uuidString
    var project: ProjectIdentity
    var temporaryID: String?
    var provider: ProviderConfiguration
    var approval: ApprovalPolicy
    var dataRoot: ApelinDataRoot = .current
    var thinking: ThinkingLevel = .off
    var serviceTier: ServiceTier?
    var modelLimits: AgentModelLimits?
    var automaticCompactionTokens: Int?
    var maxTurns: Int?
    var installRoot: String?
    var systemState: SystemStateSource = .device
    var network: NetworkPath = .system
    var hostRestarted = false
    var toolExtensionPolicy = ToolManifestPolicy()
}

extension AgentModelLimits {
    /// Applies user context window / max output overrides to `model` (#68), capping automatic output at
    /// a quarter of a custom window and sending explicit output limits on wires that omit automatic ones.
    func applied(to model: Model) -> Model {
        var model = model
        if let window = contextWindow {
            model.contextWindow = window
            if maxOutputTokens == nil, model.maxTokens > 0, let capped = Self.automaticOutput(model.maxTokens, window: window) {
                model.maxTokens = capped
            }
        }
        if let output = maxOutputTokens {
            model.maxTokens = output
            var compat = model.compat ?? ModelCompat()
            compat.omitsAutomaticOutputLimit = false
            model.compat = compat
        }
        return model
    }

    static func automatic(of model: Model) -> AgentModelLimits {
        AgentModelLimits(contextWindow: model.contextWindow > 0 ? model.contextWindow : nil, maxOutputTokens: OutputTokenPolicy.automaticLimit(for: model))
    }
}

/// Emits one-shot `<context-usage>` tool-result notes as usage crosses `AgentContextBudget.suggestions`,
/// resetting thresholds whenever usage drops back below them (e.g. after compaction).
struct ContextNote {
    private(set) var told = 0
    private(set) var automaticThreshold: Double
    private(set) var targetTokens: Int?
    static let tag = "context-usage"
    static let automaticPercent = Int((AgentContextBudget.automaticCompaction * 100).rounded())
    static let customTokenRange = 10_000 ... 10_000_000
    static let automaticCompactionCap = 0.95

    init(threshold: Double = AgentContextBudget.automaticCompaction, targetTokens: Int? = nil) {
        automaticThreshold = threshold
        self.targetTokens = targetTokens
    }

    /// Maps the app's absolute token target to kwwk's ratio threshold.
    /// Invalid or unusable values preserve the legacy 75% safety net.
    static func automaticCompactionRatio(tokens: Int?, contextWindow: Int?) -> Double {
        guard let tokens, customTokenRange.contains(tokens), let contextWindow, contextWindow > 0 else {
            return AgentContextBudget.automaticCompaction
        }
        return min(Double(tokens) / Double(contextWindow), automaticCompactionCap)
    }

    static func automaticCompactionPercent(tokens: Int?, contextWindow: Int?) -> Int {
        Int((automaticCompactionRatio(tokens: tokens, contextWindow: contextWindow) * 100).rounded())
    }

    var automaticPercent: Int { Int((automaticThreshold * 100).rounded()) }

    mutating func note(percent: Int) -> String? {
        told = AgentContextBudget.suggestions.last { $0 <= percent && $0 <= told } ?? 0
        guard percent < automaticPercent,
              let due = AgentContextBudget.suggestions.last(where: { $0 <= percent }), due > told
        else { return nil }
        told = due
        return Self.text(percent: percent, automaticPercent: automaticPercent, targetTokens: targetTokens)
    }

    static func text(percent: Int, automaticPercent: Int? = nil, targetTokens: Int? = nil) -> String {
        let automaticPercent = automaticPercent ?? Self.automaticPercent
        let tool = AgentToolName.conversationCompact.rawValue
        let threshold = targetTokens.map { "around \($0) tokens" } ?? "\(automaticPercent)%"
        return "\n\n<\(tag)>The context is \(percent)% full. At a good stopping point, consider calling \(tool) to save space; at \(threshold) Apelin compacts it automatically.</\(tag)>"
    }

    static func removing(_ note: String, from content: [ToolResultBlock]) -> [ToolResultBlock] {
        guard case let .text(last)? = content.last, last.text == note else { return content }
        return Array(content.dropLast())
    }

    static func percent(_ usage: AgentContextUsage) -> Int {
        usage.window > 0 ? Int((Double(usage.tokens) * 100 / Double(usage.window)).rounded(.down)) : 0
    }
}
