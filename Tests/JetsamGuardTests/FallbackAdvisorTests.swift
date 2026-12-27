import Foundation
import Testing
@testable import JetsamGuardCore

@Suite("FallbackAdvisor & Hybrid Routing Tests")
struct FallbackAdvisorTests {
    private let gib: UInt64 = 1024 * 1024 * 1024
    private let mib: UInt64 = 1024 * 1024

    private var defaultCandidates: [InferenceRoute] {
        [
            .appleSystemModel(contextLimit: 4096),
            .localMLX(modelID: "qwen2.5-3b-4bit", estimatedMemoryBytes: 2 * gib, contextLimit: 32_768),
            .privateCloudCompute(modelID: "apple-pcc", contextLimit: 128_000),
            .cloudAPI(providerID: "gemini-2.5-flash", contextLimit: 1_000_000),
        ]
    }

    @Test("Selects Apple SystemLanguageModel when prompt is within 80% safety ceiling (<= 3,276 tokens)")
    func selectsAppleSystemModelWithinSafeThreshold() throws {
        let policy = JetsamGuardPolicy.recommended(for: .iOS)
        let advisor = FallbackAdvisor(policy: policy)
        let request = InferenceRequestDescriptor(estimatedPromptTokens: 3_276)

        let decision = try advisor.recommendRoute(
            for: request,
            candidates: defaultCandidates,
            pressureLevel: .nominal,
            thermalLevel: .nominal,
            availableHeadroomBytes: 4 * gib
        )

        #expect(decision.selectedRoute == .appleSystemModel(contextLimit: 4096))
        #expect(decision.rejections.isEmpty)
        #expect(!decision.didFallback)
    }

    @Test("Escalates past Apple SystemLanguageModel when prompt exceeds 3,276 tokens (4,096 * 0.80)")
    func escalatesPastSystemLanguageModelOnTokenOverflow() throws {
        let policy = JetsamGuardPolicy.recommended(for: .iOS)
        let advisor = FallbackAdvisor(policy: policy)
        let request = InferenceRequestDescriptor(estimatedPromptTokens: 3_500)

        let decision = try advisor.recommendRoute(
            for: request,
            candidates: defaultCandidates,
            pressureLevel: .nominal,
            thermalLevel: .nominal,
            availableHeadroomBytes: 4 * gib
        )

        #expect(decision.selectedRoute == .localMLX(modelID: "qwen2.5-3b-4bit", estimatedMemoryBytes: 2 * gib, contextLimit: 32_768))
        #expect(decision.didFallback)
        #expect(decision.rejections.count == 1)
        #expect(decision.rejections[0].reason == .contextWindowExceeded)
    }

    @Test("Falls back to cloud API when prompt overflows SystemLanguageModel AND memory is in emergency")
    func fallsBackToCloudOnJetsamEmergency() throws {
        let policy = JetsamGuardPolicy.recommended(for: .iOS)
        let advisor = FallbackAdvisor(policy: policy)
        let request = InferenceRequestDescriptor(
            estimatedPromptTokens: 4_500,
            requiresOffline: false,
            privacyClass: .standard
        )

        let decision = try advisor.recommendRoute(
            for: request,
            candidates: [
                .appleSystemModel(contextLimit: 4096),
                .localMLX(modelID: "qwen2.5-3b-4bit", estimatedMemoryBytes: 2 * gib, contextLimit: 32_768),
                .cloudAPI(providerID: "gemini-2.5-flash", contextLimit: 1_000_000),
            ],
            pressureLevel: .emergency,
            thermalLevel: .nominal,
            availableHeadroomBytes: 180 * mib
        )

        #expect(decision.selectedRoute == .cloudAPI(providerID: "gemini-2.5-flash", contextLimit: 1_000_000))
        #expect(decision.rejections.map(\.reason) == [.contextWindowExceeded, .memoryEmergency])
        #expect(decision.kvCacheRecommendation == .suspendLocal)
    }

    @Test("Strict on-device privacy NEVER leaks to cloud API even when all local routes are unavailable")
    func strictOnDeviceNeverLeaksToCloud() {
        let policy = JetsamGuardPolicy.recommended(for: .iOS)
        let advisor = FallbackAdvisor(policy: policy)
        let request = InferenceRequestDescriptor(
            estimatedPromptTokens: 5_000,
            requiresOffline: false,
            privacyClass: .strictOnDevice
        )

        do {
            _ = try advisor.recommendRoute(
                for: request,
                candidates: defaultCandidates,
                pressureLevel: .emergency,
                thermalLevel: .critical,
                availableHeadroomBytes: 150 * mib
            )
            Issue.record("Expected noEligibleRoute when strictOnDevice has no viable local route")
        } catch let error as JetsamGuardError {
            #expect(error.code == "JG_NO_ELIGIBLE_ROUTE")
            if case let .noEligibleRoute(rejections) = error {
                #expect(rejections.count == 4)
                #expect(rejections[0].reason == .contextWindowExceeded)
                #expect(rejections[1].reason == .memoryEmergency)
                #expect(rejections[2].reason == .privacyPolicyDisallowsCloud)
                #expect(rejections[3].reason == .privacyPolicyDisallowsCloud)
            } else {
                Issue.record("Unexpected error case: \(error)")
            }
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test("Offline mode blocks cloud routes and returns noEligibleRoute when local headroom is insufficient")
    func offlineModeBlocksCloudRoutes() {
        let policy = JetsamGuardPolicy.recommended(for: .iOS)
        let advisor = FallbackAdvisor(policy: policy)
        let request = InferenceRequestDescriptor(
            estimatedPromptTokens: 4_200,
            requiresOffline: true,
            privacyClass: .standard
        )

        do {
            _ = try advisor.recommendRoute(
                for: request,
                candidates: defaultCandidates,
                pressureLevel: .elevated,
                thermalLevel: .nominal,
                availableHeadroomBytes: 1 * gib // < 2 GiB + safety margin
            )
            Issue.record("Expected noEligibleRoute in offline mode without local headroom")
        } catch let error as JetsamGuardError {
            if case let .noEligibleRoute(rejections) = error {
                #expect(rejections.map(\.reason) == [
                    .contextWindowExceeded,
                    .insufficientMemoryHeadroom,
                    .offlineRequired,
                    .offlineRequired,
                ])
            } else {
                Issue.record("Unexpected error case: \(error)")
            }
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test("PortableTranscriptSnapshot round-trips losslessly through JSON for route escalation")
    func portableTranscriptSnapshotRoundTrip() throws {
        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
        let snapshot = PortableTranscriptSnapshot(
            conversationID: "conv-4096-escalation",
            createdAt: fixedDate,
            sourceRouteID: "apple_system_model",
            escalationReason: .contextWindowExceeded,
            estimatedTokenCount: 3_600,
            messages: [
                PortableTranscriptMessage(role: .system, content: "You are a concise assistant.", timestamp: fixedDate),
                PortableTranscriptMessage(role: .user, content: "Summarize this 10-page spec.", timestamp: fixedDate),
                PortableTranscriptMessage(role: .assistant, content: "Escalating to local MLX...", timestamp: fixedDate),
            ]
        )

        let data = try snapshot.encodedJSON(prettyPrinted: true)
        let decoded = try PortableTranscriptSnapshot.decodedJSON(from: data)
        #expect(decoded == snapshot)
    }

    @Test("Rejects localMLX exceeding policy.maxResidentModelBytes even when raw headroom appears larger")
    func rejectsLocalMLXExceedingPolicyMaxResidentBudget() throws {
        // Real iPhone 14 Pro case: physical RAM 5.53 GiB -> maxResident ~1.66 GiB, available headroom 2.96 GiB.
        let policy = JetsamGuardPolicy.recommended(for: .iOS, physicalMemoryBytes: UInt64(5.53 * Double(gib)))
        let advisor = FallbackAdvisor(policy: policy)
        let request = InferenceRequestDescriptor(
            estimatedPromptTokens: 4_000,
            requiresOffline: false,
            privacyClass: .standard
        )

        let decision = try advisor.recommendRoute(
            for: request,
            candidates: [
                .appleSystemModel(contextLimit: 4096),
                .localMLX(modelID: "qwen2.5-3b-4bit", estimatedMemoryBytes: 2 * gib, contextLimit: 32_768),
                .cloudAPI(providerID: "gemini-2.5-flash", contextLimit: 1_000_000),
            ],
            pressureLevel: .nominal,
            thermalLevel: .nominal,
            availableHeadroomBytes: UInt64(2.96 * Double(gib))
        )

        #expect(decision.selectedRoute == .cloudAPI(providerID: "gemini-2.5-flash", contextLimit: 1_000_000))
        #expect(decision.rejections.map(\.reason) == [.contextWindowExceeded, .insufficientMemoryHeadroom])
    }
}
