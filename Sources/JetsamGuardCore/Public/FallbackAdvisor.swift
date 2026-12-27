import Foundation

/// Privacy boundary governing whether inference may leave the physical device.
public enum PrivacyClass: String, Sendable, Codable, Equatable, Hashable {
    /// Strict on-device execution only. Cloud and PCC routes are unconditionally forbidden.
    case strictOnDevice = "strict_on_device"
    /// On-device or Apple Private Cloud Compute allowed; third-party cloud APIs forbidden.
    case privateCloudAllowed = "private_cloud_allowed"
    /// Any eligible route (on-device, PCC, or third-party cloud API) is allowed.
    case standard = "standard"
}

/// Candidate inference route evaluated in priority order by `FallbackAdvisor`.
public enum InferenceRoute: Sendable, Codable, Equatable, Hashable {
    case appleSystemModel(
        contextLimit: Int = 4096,
        supportsToolCalling: Bool = true,
        isAvailable: Bool = true
    )
    case localMLX(
        modelID: String,
        estimatedMemoryBytes: UInt64,
        contextLimit: Int = 32_768,
        supportsToolCalling: Bool = true
    )
    case privateCloudCompute(
        modelID: String = "apple-pcc",
        contextLimit: Int = 128_000,
        supportsToolCalling: Bool = true
    )
    case cloudAPI(
        providerID: String,
        contextLimit: Int = 128_000,
        supportsToolCalling: Bool = true
    )

    public var routeID: String {
        switch self {
        case .appleSystemModel:
            return "apple_system_model"
        case let .localMLX(modelID, _, _, _):
            return "local_mlx:\(modelID)"
        case let .privateCloudCompute(modelID, _, _):
            return "private_cloud_compute:\(modelID)"
        case let .cloudAPI(providerID, _, _):
            return "cloud_api:\(providerID)"
        }
    }

    public var supportsToolCalling: Bool {
        switch self {
        case let .appleSystemModel(_, supports, _):
            return supports
        case let .localMLX(_, _, _, supports):
            return supports
        case let .privateCloudCompute(_, _, supports):
            return supports
        case let .cloudAPI(_, _, supports):
            return supports
        }
    }
}

/// Request constraints fed into `FallbackAdvisor` for deterministic routing.
public struct InferenceRequestDescriptor: Sendable, Codable, Equatable {
    public let estimatedPromptTokens: Int
    public let requiresOffline: Bool
    public let privacyClass: PrivacyClass
    public let requiresToolCalling: Bool

    public init(
        estimatedPromptTokens: Int,
        requiresOffline: Bool = false,
        privacyClass: PrivacyClass = .standard,
        requiresToolCalling: Bool = false
    ) {
        self.estimatedPromptTokens = max(0, estimatedPromptTokens)
        self.requiresOffline = requiresOffline
        self.privacyClass = privacyClass
        self.requiresToolCalling = requiresToolCalling
    }
}

/// Deterministic routing output returned by `FallbackAdvisor`.
public struct RouteDecision: Sendable, Codable, Equatable {
    public let selectedRoute: InferenceRoute
    public let rejections: [RouteRejection]
    public let kvCacheRecommendation: KVCacheRecommendation

    public init(
        selectedRoute: InferenceRoute,
        rejections: [RouteRejection],
        kvCacheRecommendation: KVCacheRecommendation
    ) {
        self.selectedRoute = selectedRoute
        self.rejections = rejections
        self.kvCacheRecommendation = kvCacheRecommendation
    }

    /// True if one or more higher-priority candidates were rejected before selecting `selectedRoute`.
    public var didFallback: Bool {
        !rejections.isEmpty
    }
}

/// Single message in a `PortableTranscriptSnapshot` for lossless handoff across routes.
public struct PortableTranscriptMessage: Sendable, Codable, Equatable {
    public enum Role: String, Sendable, Codable, Equatable {
        case system
        case user
        case assistant
        case tool
    }

    public let role: Role
    public let content: String
    public let timestamp: Date
    public let toolCallID: String?

    public init(
        role: Role,
        content: String,
        timestamp: Date = Date(),
        toolCallID: String? = nil
    ) {
        self.role = role
        self.content = content
        self.timestamp = timestamp
        self.toolCallID = toolCallID
    }
}

/// Lightweight, SDK-agnostic conversation snapshot for lossless escalation when switching routes
/// (e.g., from Apple `SystemLanguageModel` 4,096-token session to local MLX or cloud API).
public struct PortableTranscriptSnapshot: Sendable, Codable, Equatable {
    public let schemaVersion: Int
    public let conversationID: String
    public let createdAt: Date
    public let sourceRouteID: String
    public let escalationReason: RouteRejectionReason?
    public let estimatedTokenCount: Int
    public let messages: [PortableTranscriptMessage]

    public init(
        schemaVersion: Int = 1,
        conversationID: String,
        createdAt: Date = Date(),
        sourceRouteID: String,
        escalationReason: RouteRejectionReason? = nil,
        estimatedTokenCount: Int,
        messages: [PortableTranscriptMessage]
    ) {
        self.schemaVersion = schemaVersion
        self.conversationID = conversationID
        self.createdAt = createdAt
        self.sourceRouteID = sourceRouteID
        self.escalationReason = escalationReason
        self.estimatedTokenCount = estimatedTokenCount
        self.messages = messages
    }

    public func encodedJSON(prettyPrinted: Bool = false) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if prettyPrinted {
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        } else {
            encoder.outputFormatting = [.sortedKeys]
        }
        return try encoder.encode(self)
    }

    public static func decodedJSON(from data: Data) throws -> PortableTranscriptSnapshot {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(PortableTranscriptSnapshot.self, from: data)
    }
}

/// Deterministic hybrid routing advisor enforcing the 4,096-token Apple `SystemLanguageModel` ceiling,
/// Jetsam headroom budgets, thermal throttling, offline constraints, and strict on-device privacy.
public struct FallbackAdvisor: Sendable {
    public let policy: JetsamGuardPolicy

    public init(policy: JetsamGuardPolicy) {
        self.policy = policy
    }

    /// Evaluates `candidates` in order and returns the first eligible `InferenceRoute` along with
    /// structured rejection reasons for every skipped higher-priority candidate.
    public func recommendRoute(
        for request: InferenceRequestDescriptor,
        candidates: [InferenceRoute],
        pressureLevel: PressureLevel,
        thermalLevel: ThermalLevel,
        availableHeadroomBytes: UInt64,
        residentModelIDs: Set<String> = []
    ) throws -> RouteDecision {
        var rejections: [RouteRejection] = []
        let kvRecommendation = BudgetCalculator.recommendedKVCache(
            pressureLevel: pressureLevel,
            thermalLevel: thermalLevel,
            policy: policy
        )

        for candidate in candidates {
            if let rejection = evaluateRejection(
                candidate: candidate,
                request: request,
                pressureLevel: pressureLevel,
                thermalLevel: thermalLevel,
                availableHeadroomBytes: availableHeadroomBytes,
                residentModelIDs: residentModelIDs
            ) {
                rejections.append(rejection)
                continue
            }

            return RouteDecision(
                selectedRoute: candidate,
                rejections: rejections,
                kvCacheRecommendation: kvRecommendation
            )
        }

        throw JetsamGuardError.noEligibleRoute(rejections: rejections)
    }

    private func evaluateRejection(
        candidate: InferenceRoute,
        request: InferenceRequestDescriptor,
        pressureLevel: PressureLevel,
        thermalLevel: ThermalLevel,
        availableHeadroomBytes: UInt64,
        residentModelIDs: Set<String>
    ) -> RouteRejection? {
        if request.requiresToolCalling && !candidate.supportsToolCalling {
            return RouteRejection(
                routeID: candidate.routeID,
                reason: .toolCallingUnsupported,
                detail: "Route '\(candidate.routeID)' does not support required tool calling."
            )
        }

        switch candidate {
        case let .appleSystemModel(contextLimit, _, isAvailable):
            if !isAvailable {
                return RouteRejection(
                    routeID: candidate.routeID,
                    reason: .systemModelUnavailable,
                    detail: "Apple SystemLanguageModel is unavailable on this device or OS version."
                )
            }
            let effectiveHardLimit = min(contextLimit, policy.systemModelTokenLimit)
            let safeThreshold = Int(Double(effectiveHardLimit) * policy.systemModelSafetyRatio)
            if request.estimatedPromptTokens > safeThreshold {
                return RouteRejection(
                    routeID: candidate.routeID,
                    reason: .contextWindowExceeded,
                    detail: "Estimated \(request.estimatedPromptTokens) tokens exceeds safe SystemLanguageModel threshold \(safeThreshold) (limit \(effectiveHardLimit), safetyRatio \(policy.systemModelSafetyRatio))."
                )
            }
            return nil

        case let .localMLX(modelID, estimatedMemoryBytes, contextLimit, _):
            if request.estimatedPromptTokens > contextLimit {
                return RouteRejection(
                    routeID: candidate.routeID,
                    reason: .contextWindowExceeded,
                    detail: "Estimated \(request.estimatedPromptTokens) tokens exceeds local MLX context limit \(contextLimit)."
                )
            }
            if pressureLevel == .emergency {
                return RouteRejection(
                    routeID: candidate.routeID,
                    reason: .memoryEmergency,
                    detail: "Memory pressure is emergency; local MLX inference is suspended to avoid Jetsam termination."
                )
            }
            if thermalLevel == .critical && policy.rejectLocalMLXOnThermalCritical {
                return RouteRejection(
                    routeID: candidate.routeID,
                    reason: .thermalCritical,
                    detail: "Thermal state is critical; local MLX inference is blocked by policy."
                )
            }
            if !residentModelIDs.contains(modelID) {
                if estimatedMemoryBytes > policy.maxResidentModelBytes {
                    return RouteRejection(
                        routeID: candidate.routeID,
                        reason: .insufficientMemoryHeadroom,
                        detail: "Model requires \(estimatedMemoryBytes) bytes, exceeding policy maxResidentModelBytes (\(policy.maxResidentModelBytes) bytes)."
                    )
                }
                let requiredBytes = estimatedMemoryBytes &+ policy.modelLoadSafetyMarginBytes
                if availableHeadroomBytes < requiredBytes {
                    return RouteRejection(
                        routeID: candidate.routeID,
                        reason: .insufficientMemoryHeadroom,
                        detail: "Available headroom (\(availableHeadroomBytes) bytes) is below required model + safety margin (\(requiredBytes) bytes)."
                    )
                }
            }
            return nil

        case let .privateCloudCompute(_, contextLimit, _):
            if request.requiresOffline {
                return RouteRejection(
                    routeID: candidate.routeID,
                    reason: .offlineRequired,
                    detail: "Request requires offline execution; Private Cloud Compute is unavailable."
                )
            }
            if request.privacyClass == .strictOnDevice {
                return RouteRejection(
                    routeID: candidate.routeID,
                    reason: .privacyPolicyDisallowsCloud,
                    detail: "Privacy class strictOnDevice forbids off-device Private Cloud Compute."
                )
            }
            if request.estimatedPromptTokens > contextLimit {
                return RouteRejection(
                    routeID: candidate.routeID,
                    reason: .contextWindowExceeded,
                    detail: "Estimated \(request.estimatedPromptTokens) tokens exceeds PCC context limit \(contextLimit)."
                )
            }
            return nil

        case let .cloudAPI(_, contextLimit, _):
            if request.requiresOffline {
                return RouteRejection(
                    routeID: candidate.routeID,
                    reason: .offlineRequired,
                    detail: "Request requires offline execution; cloud API is unavailable."
                )
            }
            if request.privacyClass == .strictOnDevice || request.privacyClass == .privateCloudAllowed {
                return RouteRejection(
                    routeID: candidate.routeID,
                    reason: .privacyPolicyDisallowsCloud,
                    detail: "Privacy class '\(request.privacyClass.rawValue)' forbids third-party cloud API routing."
                )
            }
            if request.estimatedPromptTokens > contextLimit {
                return RouteRejection(
                    routeID: candidate.routeID,
                    reason: .contextWindowExceeded,
                    detail: "Estimated \(request.estimatedPromptTokens) tokens exceeds cloud API context limit \(contextLimit)."
                )
            }
            return nil
        }
    }
}
