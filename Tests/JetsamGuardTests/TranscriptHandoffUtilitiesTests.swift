import Foundation
import Testing
@testable import JetsamGuardCore

@Suite("Transcript Handoff & Token Estimator Tests")
struct TranscriptHandoffUtilitiesTests {
    private let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)

    @Test("Estimates empty, Latin, and denser Korean/CJK text deterministically")
    func estimatesLatinAndCJKTokens() {
        let estimator = TranscriptTokenEstimator.default

        #expect(estimator.estimateTokens(for: "") == 0)
        // 20 ASCII chars / 4.0 = 5 tokens
        #expect(estimator.estimateTokens(for: "12345678901234567890") == 5)
        // 15 Hangul chars / 1.5 = 10 tokens (denser than Latin)
        let korean = "온디바이스모델메모리보호테스트"
        #expect(korean.unicodeScalars.count == 15)
        #expect(estimator.estimateTokens(for: korean) == 10)
        #expect(estimator.estimateTokens(for: korean) > estimator.estimateTokens(for: "abcdefghijklmno"))
    }

    @Test("Includes per-message and conversation framing overhead in message list estimation")
    func includesFramingOverhead() {
        let estimator = TranscriptTokenEstimator(
            latinCharactersPerToken: 4.0,
            cjkCharactersPerToken: 1.5,
            perMessageOverheadTokens: 4,
            conversationOverheadTokens: 2
        )

        #expect(estimator.estimateTokens(for: [PortableTranscriptMessage]()) == 0)

        let messages = [
            PortableTranscriptMessage(role: .system, content: "12345678", timestamp: fixedDate), // 4 + 2 = 6
            PortableTranscriptMessage(role: .user, content: "1234", timestamp: fixedDate),       // 4 + 1 = 5
        ]
        // 2 (conversation) + 6 + 5 = 13
        #expect(estimator.estimateTokens(for: messages) == 13)
    }

    @Test("Sliding-window trimming preserves system prompt and latest turns while dropping oldest turns")
    func slidingWindowPreservesSystemAndLatestTurns() {
        let estimator = TranscriptTokenEstimator.default
        let messages = [
            PortableTranscriptMessage(role: .system, content: "System rule.", timestamp: fixedDate),
            PortableTranscriptMessage(role: .user, content: String(repeating: "a", count: 80), timestamp: fixedDate),
            PortableTranscriptMessage(role: .assistant, content: String(repeating: "b", count: 80), timestamp: fixedDate),
            PortableTranscriptMessage(role: .user, content: String(repeating: "c", count: 80), timestamp: fixedDate),
            PortableTranscriptMessage(role: .assistant, content: String(repeating: "d", count: 80), timestamp: fixedDate),
            PortableTranscriptMessage(role: .user, content: "Latest prompt.", timestamp: fixedDate),
        ]

        let snapshot = PortableTranscriptSnapshot.estimatingTokens(
            conversationID: "conv-trim",
            createdAt: fixedDate,
            sourceRouteID: "apple_system_model",
            escalationReason: .contextWindowExceeded,
            messages: messages,
            estimator: estimator
        )

        // System (~7) + latest user (~8) + one prior turn (~24) + overhead (2) = ~41 tokens
        let result = snapshot.trimmed(toMaxTokens: 45, estimator: estimator)

        #expect(result.droppedMessageCount == 3)
        #expect(!result.didTruncateSystemMessages)
        #expect(result.snapshot.messages.first?.role == .system)
        #expect(result.snapshot.messages.last?.content == "Latest prompt.")
        #expect(result.snapshot.estimatedTokenCount <= 45)
        #expect(result.snapshot.estimatedTokenCount == estimator.estimateTokens(for: result.snapshot.messages))
    }

    @Test("Preserves at least minimumTailCount latest non-system message when single turn exceeds budget")
    func preservesMinimumTailMessageWhenOversized() {
        let estimator = TranscriptTokenEstimator.default
        let hugePrompt = String(repeating: "x", count: 400) // ~100 tokens
        let snapshot = PortableTranscriptSnapshot.estimatingTokens(
            conversationID: "conv-oversized-tail",
            createdAt: fixedDate,
            sourceRouteID: "apple_system_model",
            messages: [
                PortableTranscriptMessage(role: .system, content: "Brief.", timestamp: fixedDate),
                PortableTranscriptMessage(role: .user, content: "Old turn.", timestamp: fixedDate),
                PortableTranscriptMessage(role: .user, content: hugePrompt, timestamp: fixedDate),
            ],
            estimator: estimator
        )

        let result = snapshot.trimmed(
            toMaxTokens: 30,
            preserveSystemMessages: true,
            preserveLatestMessages: 1,
            estimator: estimator
        )

        #expect(result.snapshot.messages.first?.role == .system)
        #expect(result.snapshot.messages.last?.content == hugePrompt)
        #expect(result.droppedMessageCount == 1)
    }

    @Test("Zero token budget drops all messages and flags system truncation when system message existed")
    func zeroBudgetDropsAllMessages() {
        let snapshot = PortableTranscriptSnapshot.estimatingTokens(
            conversationID: "conv-zero",
            createdAt: fixedDate,
            sourceRouteID: "apple_system_model",
            messages: [
                PortableTranscriptMessage(role: .system, content: "Rule", timestamp: fixedDate),
                PortableTranscriptMessage(role: .user, content: "Hello", timestamp: fixedDate),
            ]
        )

        let result = snapshot.trimmed(toMaxTokens: 0)
        #expect(result.snapshot.messages.isEmpty)
        #expect(result.snapshot.estimatedTokenCount == 0)
        #expect(result.droppedMessageCount == 2)
        #expect(result.didTruncateSystemMessages)
    }

    @Test("Snapshot and descriptor helpers integrate directly with FallbackAdvisor 4,096-token escalation")
    func integratesWithFallbackAdvisor() throws {
        let policy = JetsamGuardPolicy.recommended(for: .iOS)
        let advisor = FallbackAdvisor(policy: policy)
        let gib: UInt64 = 1024 * 1024 * 1024

        // ~6,000 Hangul chars -> ~4,000 tokens -> exceeds SystemLanguageModel 3,276 threshold
        let longKoreanPrompt = String(repeating: "가나다라마바사아자차", count: 600)
        let messages = [
            PortableTranscriptMessage(role: .system, content: "간결하게 답변하세요.", timestamp: fixedDate),
            PortableTranscriptMessage(role: .user, content: longKoreanPrompt, timestamp: fixedDate),
        ]

        let descriptor = InferenceRequestDescriptor.estimatingTokens(for: messages)
        #expect(descriptor.estimatedPromptTokens > 3_276)

        let decision = try advisor.recommendRoute(
            for: descriptor,
            candidates: [
                .appleSystemModel(contextLimit: 4096),
                .localMLX(modelID: "qwen2.5-1.5b-4bit", estimatedMemoryBytes: 1 * gib, contextLimit: 32_768),
            ],
            pressureLevel: .nominal,
            thermalLevel: .nominal,
            availableHeadroomBytes: 3 * gib
        )
        #expect(decision.selectedRoute == .localMLX(modelID: "qwen2.5-1.5b-4bit", estimatedMemoryBytes: 1 * gib, contextLimit: 32_768))

        // After trimming down to fit inside SystemLanguageModel safe window, route stays on appleSystemModel
        let snapshot = PortableTranscriptSnapshot.estimatingTokens(
            conversationID: "conv-handoff",
            createdAt: fixedDate,
            sourceRouteID: "apple_system_model",
            messages: [
                PortableTranscriptMessage(role: .system, content: "간결하게 답변하세요.", timestamp: fixedDate),
                PortableTranscriptMessage(role: .user, content: longKoreanPrompt, timestamp: fixedDate),
                PortableTranscriptMessage(role: .user, content: "방금 내용 한 줄 요약해줘.", timestamp: fixedDate),
            ]
        )
        let trimmed = snapshot.trimmed(toMaxTokens: 2_000)
        let trimmedDescriptor = trimmed.snapshot.requestDescriptor()
        let retryDecision = try advisor.recommendRoute(
            for: trimmedDescriptor,
            candidates: [
                .appleSystemModel(contextLimit: 4096),
                .localMLX(modelID: "qwen2.5-1.5b-4bit", estimatedMemoryBytes: 1 * gib, contextLimit: 32_768),
            ],
            pressureLevel: .nominal,
            thermalLevel: .nominal,
            availableHeadroomBytes: 3 * gib
        )
        #expect(retryDecision.selectedRoute == .appleSystemModel(contextLimit: 4096))
    }

    @Test("Decodable normalizes zero and negative config values without trapping or returning negative tokens")
    func decodableNormalizesInvalidConfigValues() throws {
        let json = """
        {
          "latinCharactersPerToken": 0,
          "cjkCharactersPerToken": -1.0,
          "perMessageOverheadTokens": -10,
          "conversationOverheadTokens": -5
        }
        """
        let decoded = try JSONDecoder().decode(TranscriptTokenEstimator.self, from: Data(json.utf8))

        #expect(decoded.latinCharactersPerToken == 0.5)
        #expect(decoded.cjkCharactersPerToken == 0.5)
        #expect(decoded.perMessageOverheadTokens == 0)
        #expect(decoded.conversationOverheadTokens == 0)
        #expect(decoded.estimateTokens(for: "hello") == 10)

        let messages = [
            PortableTranscriptMessage(role: .user, content: "hello", timestamp: fixedDate),
        ]
        #expect(decoded.estimateTokens(for: messages) == 10)
    }

    @Test("Non-finite character ratios fall back to defaults instead of underestimating long prompts")
    func nonFiniteRatiosFallBackToDefaults() {
        let estimator = TranscriptTokenEstimator(
            latinCharactersPerToken: .infinity,
            cjkCharactersPerToken: .nan
        )

        #expect(estimator.latinCharactersPerToken == 4.0)
        #expect(estimator.cjkCharactersPerToken == 1.5)

        let longLatin = String(repeating: "a", count: 1_000)
        let longKorean = String(repeating: "가", count: 150)
        #expect(estimator.estimateTokens(for: longLatin) == 250)
        #expect(estimator.estimateTokens(for: longKorean) == 100)
    }

    @Test("Counts only non-system messages toward minimumTailCount when preserveSystemMessages is false")
    func countsOnlyNonSystemMessagesTowardProtectedTail() {
        let longUser = String(repeating: "x", count: 400)
        let snapshot = PortableTranscriptSnapshot.estimatingTokens(
            conversationID: "conv-tail-non-system",
            createdAt: fixedDate,
            sourceRouteID: "apple_system_model",
            messages: [
                PortableTranscriptMessage(role: .user, content: longUser, timestamp: fixedDate),
                PortableTranscriptMessage(role: .system, content: "x", timestamp: fixedDate),
            ]
        )

        let result = snapshot.trimmed(
            toMaxTokens: 10,
            preserveSystemMessages: false,
            preserveLatestMessages: 1
        )

        #expect(result.snapshot.messages.contains { $0.role == .user && $0.content == longUser })
        #expect(!result.didTruncateSystemMessages)
    }

    @Test("Reports didTruncateSystemMessages when system messages are dropped with preserveSystemMessages false")
    func reportsDroppedSystemMessagesWhenPreservationDisabled() {
        let snapshot = PortableTranscriptSnapshot.estimatingTokens(
            conversationID: "conv-dropped-system",
            createdAt: fixedDate,
            sourceRouteID: "apple_system_model",
            messages: [
                PortableTranscriptMessage(role: .system, content: String(repeating: "x", count: 400), timestamp: fixedDate),
                PortableTranscriptMessage(role: .user, content: "x", timestamp: fixedDate),
            ]
        )

        let trimmed = snapshot.trimmed(
            toMaxTokens: 10,
            preserveSystemMessages: false,
            preserveLatestMessages: 1
        )
        #expect(trimmed.droppedMessageCount == 1)
        #expect(trimmed.didTruncateSystemMessages)

        let zeroTrimmed = snapshot.trimmed(
            toMaxTokens: 0,
            preserveSystemMessages: false
        )
        #expect(zeroTrimmed.droppedMessageCount == 2)
        #expect(zeroTrimmed.didTruncateSystemMessages)
    }
}
