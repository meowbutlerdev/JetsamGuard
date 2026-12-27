import Foundation
import JetsamGuardCore

#if canImport(FoundationModels)
import FoundationModels
#endif

/// Runtime availability status of Apple's on-device `SystemLanguageModel` (`FoundationModels`).
public enum SystemModelAvailability: Sendable, Codable, Equatable, Hashable {
    case available
    case unavailable(reason: String)

    public var isAvailable: Bool {
        if case .available = self {
            return true
        }
        return false
    }
}

/// Conditional bridge connecting Apple's `FoundationModels` (iOS 26+ / macOS 26+) to `FallbackAdvisor`
/// and `PortableTranscriptSnapshot` while remaining 100% build-compatible on iOS 17–18 / macOS 14–15.
public struct FoundationModelsBridge: Sendable {
    public init() {}

    /// Checks whether Apple's on-device `SystemLanguageModel` is available on the current OS and device.
    /// Safely returns `.unavailable(...)` on SDKs or OS versions prior to iOS 26 / macOS 26.
    public static func currentAvailability() -> SystemModelAvailability {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available:
                return .available
            case let .unavailable(reason):
                switch reason {
                case .deviceNotEligible:
                    return .unavailable(reason: "device_not_eligible")
                case .appleIntelligenceNotEnabled:
                    return .unavailable(reason: "apple_intelligence_not_enabled")
                case .modelNotReady:
                    return .unavailable(reason: "model_not_ready")
                @unknown default:
                    return .unavailable(reason: "unavailable_unknown")
                }
            }
        } else {
            return .unavailable(reason: "os_version_below_26")
        }
        #else
        return .unavailable(reason: "foundation_models_sdk_unavailable")
        #endif
    }

    /// Constructs an `InferenceRoute.appleSystemModel` candidate pre-populated with live availability
    /// (or an explicit `availabilityOverride` for deterministic testing).
    public static func candidateRoute(
        contextLimit: Int = 4096,
        supportsToolCalling: Bool = true,
        availabilityOverride: SystemModelAvailability? = nil
    ) -> InferenceRoute {
        let availability = availabilityOverride ?? currentAvailability()
        return .appleSystemModel(
            contextLimit: contextLimit,
            supportsToolCalling: supportsToolCalling,
            isAvailable: availability.isAvailable
        )
    }

    /// Creates a `PortableTranscriptSnapshot` ready for lossless escalation from `SystemLanguageModel`
    /// to a local MLX model or cloud route.
    public static func makeHandoffSnapshot(
        conversationID: String,
        messages: [PortableTranscriptMessage],
        estimatedTokenCount: Int,
        escalationReason: RouteRejectionReason? = .contextWindowExceeded,
        createdAt: Date = Date()
    ) -> PortableTranscriptSnapshot {
        PortableTranscriptSnapshot(
            conversationID: conversationID,
            createdAt: createdAt,
            sourceRouteID: InferenceRoute.appleSystemModel().routeID,
            escalationReason: escalationReason,
            estimatedTokenCount: estimatedTokenCount,
            messages: messages
        )
    }

    #if canImport(FoundationModels)
    /// Converts an Apple `FoundationModels.Transcript` into a `PortableTranscriptSnapshot` for lossless
    /// handoff when approaching or exceeding the 4,096-token `SystemLanguageModel` ceiling.
    @available(iOS 26.0, macOS 26.0, *)
    public static func makeHandoffSnapshot(
        from transcript: Transcript,
        conversationID: String,
        estimatedTokenCount: Int,
        escalationReason: RouteRejectionReason? = .contextWindowExceeded,
        createdAt: Date = Date()
    ) -> PortableTranscriptSnapshot {
        var portableMessages: [PortableTranscriptMessage] = []

        for entry in transcript {
            switch entry {
            case let .instructions(instructions):
                let text = extractText(from: instructions.segments)
                if !text.isEmpty {
                    portableMessages.append(
                        PortableTranscriptMessage(role: .system, content: text, timestamp: createdAt)
                    )
                }
            case let .prompt(prompt):
                let text = extractText(from: prompt.segments)
                if !text.isEmpty {
                    portableMessages.append(
                        PortableTranscriptMessage(role: .user, content: text, timestamp: createdAt)
                    )
                }
            case let .response(response):
                let text = extractText(from: response.segments)
                if !text.isEmpty {
                    portableMessages.append(
                        PortableTranscriptMessage(role: .assistant, content: text, timestamp: createdAt)
                    )
                }
            case let .toolOutput(toolOutput):
                let text = extractText(from: toolOutput.segments)
                if !text.isEmpty {
                    portableMessages.append(
                        PortableTranscriptMessage(
                            role: .tool,
                            content: text,
                            timestamp: createdAt,
                            toolCallID: toolOutput.id
                        )
                    )
                }
            case .toolCalls:
                continue
            default:
                continue
            }
        }

        return makeHandoffSnapshot(
            conversationID: conversationID,
            messages: portableMessages,
            estimatedTokenCount: estimatedTokenCount,
            escalationReason: escalationReason,
            createdAt: createdAt
        )
    }

    @available(iOS 26.0, macOS 26.0, *)
    private static func extractText(from segments: [Transcript.Segment]) -> String {
        segments.compactMap { segment -> String? in
            switch segment {
            case let .text(textSegment):
                return textSegment.content
            case let .structure(structuredSegment):
                return structuredSegment.content.jsonString
            default:
                return nil
            }
        }
        .joined(separator: "\n")
    }
    #endif
}
