import Foundation

/// Lightweight, zero-dependency heuristic token estimator for mixed Latin/ASCII and CJK/Hangul text.
///
/// Use `TranscriptTokenEstimator` to estimate prompt budgets for ``InferenceRequestDescriptor`` and
/// ``PortableTranscriptSnapshot`` without bundling a full BPE tokenizer inside `JetsamGuardCore`.
public struct TranscriptTokenEstimator: Sendable, Codable, Equatable, Hashable {
    /// Default balanced estimator (`4.0` Latin chars/token, `1.5` CJK/Hangul chars/token, `4` framing tokens/message).
    public static let `default` = TranscriptTokenEstimator()

    /// Average number of non-CJK Unicode scalars per token (clamped to `>= 0.5`).
    public let latinCharactersPerToken: Double
    /// Average number of CJK/Hangul/Kana Unicode scalars per token (clamped to `>= 0.5`).
    public let cjkCharactersPerToken: Double
    /// Per-message framing overhead (role tags and delimiters) added to each message.
    public let perMessageOverheadTokens: Int
    /// Fixed conversation-level framing overhead added when at least one message is present.
    public let conversationOverheadTokens: Int

    public init(
        latinCharactersPerToken: Double = 4.0,
        cjkCharactersPerToken: Double = 1.5,
        perMessageOverheadTokens: Int = 4,
        conversationOverheadTokens: Int = 2
    ) {
        self.latinCharactersPerToken = Self.sanitizeCharactersPerToken(latinCharactersPerToken, defaultValue: 4.0)
        self.cjkCharactersPerToken = Self.sanitizeCharactersPerToken(cjkCharactersPerToken, defaultValue: 1.5)
        self.perMessageOverheadTokens = max(0, perMessageOverheadTokens)
        self.conversationOverheadTokens = max(0, conversationOverheadTokens)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let latin = try container.decode(Double.self, forKey: .latinCharactersPerToken)
        let cjk = try container.decode(Double.self, forKey: .cjkCharactersPerToken)
        let perMessage = try container.decode(Int.self, forKey: .perMessageOverheadTokens)
        let conversation = try container.decode(Int.self, forKey: .conversationOverheadTokens)
        self.init(
            latinCharactersPerToken: latin,
            cjkCharactersPerToken: cjk,
            perMessageOverheadTokens: perMessage,
            conversationOverheadTokens: conversation
        )
    }

    /// Estimates the token count of a raw text string, accounting for denser CJK/Hangul tokenization.
    public func estimateTokens(for text: String) -> Int {
        guard !text.isEmpty else { return 0 }

        var cjkScalars = 0
        var otherScalars = 0

        for scalar in text.unicodeScalars {
            if Self.isCJKScalar(scalar) {
                cjkScalars += 1
            } else {
                otherScalars += 1
            }
        }

        let estimated = (Double(otherScalars) / latinCharactersPerToken)
            + (Double(cjkScalars) / cjkCharactersPerToken)
        let ceiling = ceil(estimated)
        guard ceiling.isFinite, ceiling < Double(Int.max) else {
            return Int.max
        }
        return max(1, Int(ceiling))
    }

    private static func sanitizeCharactersPerToken(_ value: Double, defaultValue: Double) -> Double {
        guard value.isFinite else { return defaultValue }
        return max(0.5, value)
    }

    /// Estimates the token count of a single ``PortableTranscriptMessage`` including role framing overhead.
    public func estimateTokens(for message: PortableTranscriptMessage) -> Int {
        let contentTokens = estimateTokens(for: message.content)
        let toolCallTokens = message.toolCallID.map { estimateTokens(for: $0) } ?? 0
        return perMessageOverheadTokens + contentTokens + toolCallTokens
    }

    /// Estimates the total token count for an ordered list of ``PortableTranscriptMessage`` entries.
    public func estimateTokens(for messages: [PortableTranscriptMessage]) -> Int {
        guard !messages.isEmpty else { return 0 }
        let messageTotal = messages.reduce(into: 0) { total, message in
            total += estimateTokens(for: message)
        }
        return conversationOverheadTokens + messageTotal
    }

    private static func isCJKScalar(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x1100...0x11FF, // Hangul Jamo
             0x3000...0x303F, // CJK Symbols and Punctuation
             0x3040...0x30FF, // Hiragana & Katakana
             0x3130...0x318F, // Hangul Compatibility Jamo
             0x3400...0x4DBF, // CJK Unified Ideographs Extension A
             0x4E00...0x9FFF, // CJK Unified Ideographs
             0xAC00...0xD7A3, // Hangul Syllables
             0xF900...0xFAFF, // CJK Compatibility Ideographs
             0xFF00...0xFFEF: // Halfwidth and Fullwidth Forms
            return true
        default:
            return false
        }
    }
}

/// Output produced when trimming a ``PortableTranscriptSnapshot`` to fit within a target token budget.
public struct TranscriptTrimmingResult: Sendable, Codable, Equatable {
    /// Trimmed snapshot with `estimatedTokenCount` recomputed from the retained messages.
    public let snapshot: PortableTranscriptSnapshot
    /// Number of messages dropped to satisfy the token budget.
    public let droppedMessageCount: Int
    /// `true` if one or more `.system` messages had to be dropped because they exceeded the budget.
    public let didTruncateSystemMessages: Bool

    public init(
        snapshot: PortableTranscriptSnapshot,
        droppedMessageCount: Int,
        didTruncateSystemMessages: Bool
    ) {
        self.snapshot = snapshot
        self.droppedMessageCount = max(0, droppedMessageCount)
        self.didTruncateSystemMessages = didTruncateSystemMessages
    }
}

public extension PortableTranscriptSnapshot {
    /// Creates a ``PortableTranscriptSnapshot`` with `estimatedTokenCount` computed automatically
    /// using ``TranscriptTokenEstimator``.
    static func estimatingTokens(
        schemaVersion: Int = 1,
        conversationID: String,
        createdAt: Date = Date(),
        sourceRouteID: String,
        escalationReason: RouteRejectionReason? = nil,
        messages: [PortableTranscriptMessage],
        estimator: TranscriptTokenEstimator = .default
    ) -> PortableTranscriptSnapshot {
        PortableTranscriptSnapshot(
            schemaVersion: schemaVersion,
            conversationID: conversationID,
            createdAt: createdAt,
            sourceRouteID: sourceRouteID,
            escalationReason: escalationReason,
            estimatedTokenCount: estimator.estimateTokens(for: messages),
            messages: messages
        )
    }

    /// Trims older conversation turns using a sliding window to fit within `maxTokens` while
    /// preserving `.system` messages (when `preserveSystemMessages` is `true`) and chronological order.
    ///
    /// When `maxTokens > 0` and `preserveLatestMessages > 0`, up to `preserveLatestMessages` most
    /// recent non-system messages are retained even if the latest turn alone exceeds `maxTokens`,
    /// avoiding an empty handoff that drops the active user prompt.
    func trimmed(
        toMaxTokens maxTokens: Int,
        preserveSystemMessages: Bool = true,
        preserveLatestMessages minimumTailCount: Int = 1,
        estimator: TranscriptTokenEstimator = .default
    ) -> TranscriptTrimmingResult {
        let budget = max(0, maxTokens)
        let minTail = max(0, minimumTailCount)

        if messages.isEmpty {
            let emptySnapshot = PortableTranscriptSnapshot(
                schemaVersion: schemaVersion,
                conversationID: conversationID,
                createdAt: createdAt,
                sourceRouteID: sourceRouteID,
                escalationReason: escalationReason,
                estimatedTokenCount: 0,
                messages: []
            )
            return TranscriptTrimmingResult(
                snapshot: emptySnapshot,
                droppedMessageCount: 0,
                didTruncateSystemMessages: false
            )
        }

        if budget == 0 {
            let hadSystem = messages.contains { $0.role == .system }
            let emptySnapshot = PortableTranscriptSnapshot(
                schemaVersion: schemaVersion,
                conversationID: conversationID,
                createdAt: createdAt,
                sourceRouteID: sourceRouteID,
                escalationReason: escalationReason,
                estimatedTokenCount: 0,
                messages: []
            )
            return TranscriptTrimmingResult(
                snapshot: emptySnapshot,
                droppedMessageCount: messages.count,
                didTruncateSystemMessages: hadSystem
            )
        }

        let currentTotal = estimator.estimateTokens(for: messages)
        if currentTotal <= budget {
            let unchanged = PortableTranscriptSnapshot(
                schemaVersion: schemaVersion,
                conversationID: conversationID,
                createdAt: createdAt,
                sourceRouteID: sourceRouteID,
                escalationReason: escalationReason,
                estimatedTokenCount: currentTotal,
                messages: messages
            )
            return TranscriptTrimmingResult(
                snapshot: unchanged,
                droppedMessageCount: 0,
                didTruncateSystemMessages: false
            )
        }

        let messageCosts = messages.map { estimator.estimateTokens(for: $0) }
        var keptIndices = Set<Int>()
        var usedTokens = estimator.conversationOverheadTokens

        var tailCandidateIndices: [Int] = []
        if preserveSystemMessages {
            var systemIndices: [Int] = []
            for (index, message) in messages.enumerated() {
                if message.role == .system {
                    systemIndices.append(index)
                } else {
                    tailCandidateIndices.append(index)
                }
            }

            // Retain system messages in chronological order while within budget.
            for index in systemIndices {
                let cost = messageCosts[index]
                if usedTokens + cost <= budget {
                    keptIndices.insert(index)
                    usedTokens += cost
                }
            }
        } else {
            tailCandidateIndices = Array(messages.indices)
        }

        // Walk newest-to-oldest to fill the sliding window from the tail.
        // Only non-system messages count toward `minimumTailCount` and receive the minimum-tail exemption.
        var keptNonSystemTailCount = 0
        for index in tailCandidateIndices.reversed() {
            let isSystem = messages[index].role == .system
            let cost = messageCosts[index]
            if usedTokens + cost <= budget {
                keptIndices.insert(index)
                usedTokens += cost
                if !isSystem {
                    keptNonSystemTailCount += 1
                }
            } else if !isSystem && keptNonSystemTailCount < minTail {
                keptIndices.insert(index)
                usedTokens += cost
                keptNonSystemTailCount += 1
            } else if keptNonSystemTailCount < minTail {
                continue
            } else {
                break
            }
        }

        let retainedMessages = keptIndices.sorted().map { messages[$0] }
        let didTruncateSystem = messages.enumerated().contains { index, message in
            message.role == .system && !keptIndices.contains(index)
        }
        let recomputedTokens = estimator.estimateTokens(for: retainedMessages)
        let trimmedSnapshot = PortableTranscriptSnapshot(
            schemaVersion: schemaVersion,
            conversationID: conversationID,
            createdAt: createdAt,
            sourceRouteID: sourceRouteID,
            escalationReason: escalationReason,
            estimatedTokenCount: recomputedTokens,
            messages: retainedMessages
        )

        return TranscriptTrimmingResult(
            snapshot: trimmedSnapshot,
            droppedMessageCount: messages.count - retainedMessages.count,
            didTruncateSystemMessages: didTruncateSystem
        )
    }

    /// Builds an ``InferenceRequestDescriptor`` from this snapshot for direct routing via ``FallbackAdvisor``.
    func requestDescriptor(
        requiresOffline: Bool = false,
        privacyClass: PrivacyClass = .standard,
        requiresToolCalling: Bool = false,
        estimator: TranscriptTokenEstimator? = nil
    ) -> InferenceRequestDescriptor {
        let tokenCount = estimator?.estimateTokens(for: messages) ?? estimatedTokenCount
        return InferenceRequestDescriptor(
            estimatedPromptTokens: tokenCount,
            requiresOffline: requiresOffline,
            privacyClass: privacyClass,
            requiresToolCalling: requiresToolCalling
        )
    }
}

public extension InferenceRequestDescriptor {
    /// Creates an ``InferenceRequestDescriptor`` by estimating prompt tokens directly from transcript messages.
    static func estimatingTokens(
        for messages: [PortableTranscriptMessage],
        requiresOffline: Bool = false,
        privacyClass: PrivacyClass = .standard,
        requiresToolCalling: Bool = false,
        estimator: TranscriptTokenEstimator = .default
    ) -> InferenceRequestDescriptor {
        InferenceRequestDescriptor(
            estimatedPromptTokens: estimator.estimateTokens(for: messages),
            requiresOffline: requiresOffline,
            privacyClass: privacyClass,
            requiresToolCalling: requiresToolCalling
        )
    }
}
