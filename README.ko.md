<div align="center">

  <h1>JetsamGuard</h1>

  <p>Apple Silicon(iOS 17+ / macOS 14+) 환경의 온디바이스 LLM을 위한 경량 Swift 6 런타임 생존성 미들웨어</p>

  <p>
    <a href="https://github.com/meowbutlerdev/JetsamGuard/releases"><img src="https://img.shields.io/github/v/release/meowbutlerdev/JetsamGuard?style=flat" alt="Release" /></a>
    <a href="https://github.com/meowbutlerdev/JetsamGuard/actions"><img src="https://img.shields.io/github/actions/workflow/status/meowbutlerdev/JetsamGuard/ci.yml?style=flat" alt="Build Status" /></a>
    <a href="https://swiftpackageindex.com/meowbutlerdev/JetsamGuard"><img src="https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fmeowbutlerdev%2FJetsamGuard%2Fbadge%3Ftype%3Dswift-versions" alt="Swift Versions" /></a>
    <a href="https://swiftpackageindex.com/meowbutlerdev/JetsamGuard"><img src="https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fmeowbutlerdev%2FJetsamGuard%2Fbadge%3Ftype%3Dplatforms" alt="Platforms" /></a>
    <a href="https://github.com/meowbutlerdev/JetsamGuard/blob/main/LICENSE"><img src="https://img.shields.io/github/license/meowbutlerdev/JetsamGuard?style=flat" alt="License" /></a>
  </p>

  <p>
    <a href="https://github.com/meowbutlerdev/JetsamGuard/blob/main/README.ko.md#빠른-시작">빠른 시작</a> ·
    <a href="https://github.com/meowbutlerdev/JetsamGuard/blob/main/README.ko.md#사용법">사용법</a> ·
    <a href="https://swiftpackageindex.com/meowbutlerdev/JetsamGuard/documentation">Documentation</a> ·
    <a href="https://github.com/meowbutlerdev/JetsamGuard/issues">Issues</a> ·
    <a href="https://github.com/meowbutlerdev/JetsamGuard/blob/main/CHANGELOG.md">Changelog</a>
  </p>

  <p>
    <a href="https://github.com/meowbutlerdev/JetsamGuard/blob/main/README.md">English</a> · <strong>한국어</strong>
  </p>


</div>

`JetsamGuard`는 Apple `FoundationModels`, `AnyLanguageModel`, `mlx-swift` / `mlx-swift-lm` 옆에 나란히 배치되어 다음 문제를 방지합니다.
- 무제한 KV 캐시 및 Metal wired 메모리 증가로 인한 **Jetsam OOM 종료**
- LRU 상주 메모리 예산과 `unload` 후 `clearCache` Metal 회수를 통한 **연속 다중 모델 로드 크래시**(예: `mlx-swift-lm #498`)
- 활성 리스(lease) 보호와 해제 시 지연 퇴출(deferred eviction)을 통한 **추론 도중 모델 해제**
- **발열 스로틀링 멈춤**(`.serious` / `.critical`) 및 백그라운드 Jetsam 강제 종료
- 결정적 하이브리드 라우팅 및 무손실 대화 기록 핸드오프를 통한 **`SystemLanguageModel` 4,096 토큰 초과**

또 다른 LLM 래퍼나 프롬프트 프레임워크가 **아닙니다**. `JetsamGuardCore`는 **외부 의존성이 전혀 없으며**, **Swift 6 Strict Concurrency** 모드에서 경고 0개로 빌드됩니다.

---

## 실기기 검증 (iPhone 14 Pro)

실제 **iPhone 14 Pro**(물리 RAM 6 GB / 보고값 `5.53 GiB`, 실효 iOS Jetsam 상한 `~3.00 GiB`, `maxResidentModelBytes = 1.66 GiB`, `baselineCacheLimit = 271.8 MiB`)에서 `mlx-swift-lm` 3.x로 4-bit LLM을 구동해 검증했습니다.

### 1. 재시작 없는 3개 모델 연속 전환 (`mlx-swift-lm #498`)

중단 없는 단일 세션(총 `7.7s`)에서 **Qwen 2.5 0.5B → Llama 3.2 1B → Gemma 3 1B QAT**를 순차 로드했습니다.

| 단계  | 모델 (4-bit MLX)               | `phys_footprint`                | `MLX activeMemory` | `MLX cacheMemory` | 상주 모델           |
| --- | ---------------------------- | ------------------------------- | ------------------ | ----------------- | --------------- |
| 1/3 | `Qwen2.5-0.5B-Instruct-4bit` | `378.0 MiB`                     | `268.1 MiB`        | `6.7 MiB`         | 1 (`550.0 MiB`) |
| 2/3 | `Llama-3.2-1B-Instruct-4bit` | `1.07 GiB`                      | `931.2 MiB`        | `11.6 MiB`        | 2 (`1.46 GiB`)  |
| 3/3 | `gemma-3-1b-it-qat-4bit`     | `899.6 MiB` (안정화 후 `852.3 MiB`) | `701.8 MiB`        | `16.1 MiB`        | 1 (`900.0 MiB`) |

- Gemma 3 1B 로드 직전 `ensureBudget`이 Qwen과 Llama를 자동으로 LRU 퇴출하고 `MLX.Memory.clearCache()`를 호출해, Gemma 할당 전에 Metal 캐시 버퍼 **`272.0 MiB`**를 회수했습니다.
- **최대 `phys_footprint`: `1.07 GiB`**(~3.00 GiB iOS Jetsam 상한의 약 35%), 전 구간 `Pressure: nominal` 유지, 여유 메모리 **`2.17 GiB (72%)`**.

### 2. 실시간 OS 메모리 경고 퇴출 (`UIApplication.didReceiveMemoryWarning`)

`mlx-swift`는 `ModelContainer`가 해제될 때 반환된 `MLXArray` 버퍼를 `MLX.Memory.cacheMemory`로 이동시키므로, `JetsamGuard`는 항상 `clearCache()` **전에** `unload()`를 실행합니다.

| 모델 | 퇴출 후 `MLX.Memory.cacheMemory` | 회수된 Metal 캐시 | 퇴출 후 `phys_footprint` | 퇴출 후 여유 메모리 |
| --- | --- | --- | --- | --- |
| `Qwen2.5-0.5B-Instruct-4bit` | **`0.0 MiB`** | `71.7 MiB` | `87.4 MiB` | `2.91 GiB` (`97%`) |
| `Llama-3.2-1B-Instruct-4bit` | **`0.0 MiB`** | `141.3 MiB` | `98.0 MiB` | `2.90 GiB` (`96%`) |
| `gemma-3-1b-it-qat-4bit` | **`0.0 MiB`** | `160.3 MiB` | `132.6 MiB` | `2.87 GiB` (`95%`) |

### 3. 자동화 실버퍼 생존성 테스트 (`JetsamGuardDemoApp`)

- iPhone 14 Pro에서 **5/5 통과**:
  1. 프로세스별 iOS Jetsam 상한 텔레메트리 (`os_proc_available_memory + phys_footprint` ≈ `3.00 GiB`)
  2. `6 × 512 MiB` 순차 물리 버퍼 로드 (`peakFootprint = 1.71 GiB`, `peakResident = 1.50 GiB / 1.66 GiB`, LRU 퇴출 `3`회)
  3. OS 메모리 경고 중 활성 추론 리스 보호 (`protectedMidInference = true`, `pendingEviction = true`, `evictedOnRelease = true`)
  4. `FallbackAdvisor` 4,000 토큰 초과 라우팅 (`standard -> cloud_api`, `strictOnDevice -> JG_NO_ELIGIBLE_ROUTE`, `noCloudLeak = true`)
  5. 5초 히스테리시스 복구 (`critical -> nominal`, `cacheLimit`을 `271.8 MiB`로 복원)

---

## 아키텍처

| 타겟 / 예제 | 의존성 | 역할 |
| --- | --- | --- |
| `JetsamGuardCore` | **없음** | 4단계 압박 상태 머신, 히스테리시스, `ModelResidencyRegistry`(실측 상주량 보정 포함), `ResourceWatchdog`, 협력형 조기 중단 `LeaseContext`, `FallbackAdvisor`, `PortableTranscriptSnapshot` & `TranscriptTokenEstimator`, 구조화된 오류 및 `AsyncStream` 이벤트 |
| `JetsamGuardAdapters` | `JetsamGuardCore` | `AppleSystemTelemetryProvider`, `ClosureMLXMemoryController`, `OSLogEventSink`, `CrashSnapshotStore` 및 `MetricKitSurvivabilitySubscriber`, 조건부 `FoundationModelsBridge`(`#if canImport(FoundationModels)`) |
| `JetsamGuardCLI` | `JetsamGuardCore`, `JetsamGuardAdapters` | `jetsam-guard-cli doctor [--json]` 및 `jetsam-guard-cli simulate --scenario ... [--json]` |
| `Examples/JetsamGuardDemoApp` | 로컬 `JetsamGuard` | 실제 iOS 물리/Metal 버퍼 스트레스 테스트 및 5개 항목 자동 생존성 검증 앱 |
| `Examples/JetsamGuardMLXApp` | 로컬 `JetsamGuard` + `mlx-swift-lm` 3.x | 실제 온디바이스 MLX LLM 추론(Qwen / Llama / Gemma), OS 메모리 경고 퇴출, 3개 모델 연속 전환 테스트 앱 |

---

## 설치

### Swift Package Manager

`Package.swift`에 `JetsamGuard`를 추가하거나 Xcode → **Add Package Dependencies**로 추가하세요.

```swift
dependencies: [
    .package(url: "https://github.com/meowbutlerdev/JetsamGuard.git", from: "1.1.0") // x-release-please-version
]
```

> **참고:** SPM에서 `from: "1.0.0"`은 `1.0.0 ..< 2.0.0` 범위의 최신 호환 버전을 자동으로 선택합니다. 위 버전 번호는 `release-please`가 릴리즈 시 자동으로 갱신합니다.

이후 타겟 의존성에 `JetsamGuardCore`와 `JetsamGuardAdapters`를 추가하세요.

### 소스에서 빌드

```bash
git clone https://github.com/meowbutlerdev/JetsamGuard.git
cd JetsamGuard
swift build
swift test
```

---

## 빠른 시작

```swift
import MLX
import JetsamGuardCore
import JetsamGuardAdapters

let mlxBridge = ClosureMLXMemoryController(
    activeMemory: { UInt64(max(0, MLX.Memory.activeMemory)) },
    cacheMemory: { UInt64(max(0, MLX.Memory.cacheMemory)) },
    getCacheLimit: { UInt64(max(0, MLX.Memory.cacheLimit)) },
    setCacheLimit: { MLX.Memory.cacheLimit = Int(min($0, UInt64(Int.max))) },
    clearCache: { MLX.Memory.clearCache() }
)

let watchdog = ResourceWatchdog(
    policy: .recommendedForCurrentDevice(),
    memoryController: mlxBridge,
    telemetry: AppleSystemTelemetryProvider()
)
_ = OSLogEventSink().attach(to: watchdog)
await watchdog.startMonitoring()

// Swift 6 `#isolation` 상속으로 @MainActor 안전
// 선택 인자 `context`로 `.emergency` 압박 시 협력형 조기 중단 가능
let output = try await watchdog.withModelLease(localModelHandle) { context in
    let kvPolicy = await watchdog.currentKVCacheRecommendation
    return try await runLocalInference(kvPolicy: kvPolicy, shouldStop: { context.shouldStopGenerating })
}
```

---

## 5가지 핵심 생존성 불변 조건

1. **4단계 메모리 압박 & 히스테리시스**: 단순 물리 RAM이 아닌 실제 프로세스별 iOS Jetsam 상한(`os_proc_available_memory + phys_footprint`)을 기준으로 즉시 상향 전환(`.nominal -> .elevated -> .critical -> .emergency`)합니다. `cacheLimit`을 단계적으로 축소(`100% -> 50% -> 64 MiB -> 0`)하고, 해제된 Metal 버퍼가 `0 MiB`까지 비워지도록 `clearCache()` 전에 `unload()`를 실행하며, KV 정책을 `.unbounded -> .quantized(bits: 4) -> .rotating(maxTokens: 2048) -> .suspendLocal`로 강등합니다. 하향 복귀에는 플래핑 방지를 위해 일정 쿨다운(기본 `5s`)이 필요합니다.
2. **LRU 상주 예산 & 활성 리스 보호**: `withModelLease`는 `maxResidentModelBytes`를 초과하기 전에 가장 오래된 유휴 모델을 자동 퇴출합니다. 활성 모델(`activeLeaseCount > 0`)은 추론 도중 강제로 해제하지 않고 `pendingEviction`으로 표시한 뒤 마지막 리스가 종료되는 즉시 언로드 및 캐시 정리를 수행합니다.
3. **발열 & 라이프사이클 거버넌스**: `.serious` 발열 상태에서는 동시 실행 수를 `1`로 제한하고 양자화된 KV 캐시를 요구하며, `.critical` 상태에서는 새로운 로컬 MLX 워크로드를 차단하고 폴백 신호를 보냅니다. 백그라운드 진입 시 유휴 모델을 즉시 언로드하고 캐시를 비우며, 유휴 모델은 `idleUnloadIntervalSeconds`(기본 `120s`) 이후 자동으로 언로드됩니다.
4. **결정적 하이브리드 폴백**: `SystemLanguageModel`의 4,096 토큰 한도의 `80%`(`3,276` 토큰)를 넘으면 자동으로 상위 경로로 에스컬레이션하고, `maxResidentModelBytes`를 초과하거나 `.emergency` 압박 / `.critical` 발열 상태인 로컬 MLX 경로를 거부하며, `.strictOnDevice` / `requiresOffline` 설정 시 클라우드로 데이터가 유출되지 않도록 엄격히 보장합니다.
5. **자가 진단 오류 & 텔레메트리**: 모든 `JetsamGuardError`는 고정 `code`, 실측값/제한 바이트, 실행 가능한 `remediation`을 포함합니다. 모든 상태 전이는 `watchdog.events`를 통해 구조화된 `JetsamGuardEvent`로 방출됩니다.

---

## 예제 iOS 앱

- **`Examples/JetsamGuardDemoApp`**: 외부 다운로드가 필요 없는 독립 iOS 앱입니다. 실제 물리 메모리 할당, 활성 리스 보호, 폴백 라우팅, 히스테리시스 복구를 테스트합니다.
- **`Examples/JetsamGuardMLXApp`**: Qwen 2.5 0.5B, Llama 3.2 1B, Gemma 3 1B QAT 프리셋, 실시간 `MLX.Memory` 텔레메트리, OS 메모리 경고 트리거, 원탭 3개 모델 연속 전환 테스트를 제공하는 실제 `mlx-swift-lm` 3.x iOS 앱입니다.
  - *참고*: 포함된 Xcode 스킴은 실기기 iPhone에서 알려진 `mlx-swift` 디버그 전용 Metal assertion(`mlx-swift #504`)을 피하기 위해 Metal API Validation(`enableGPUValidationMode = "1"`)이 비활성화되어 있습니다.

---

## 사용법

### CLI

```bash
# 현재 Mac 통합 메모리, phys_footprint, 발열 상태, 안전한 MLX 예산 점검
swift run jetsam-guard-cli doctor --json

# 결정적 생존성 시뮬레이션 실행
swift run jetsam-guard-cli simulate --scenario multi-model-20 --json
swift run jetsam-guard-cli simulate --scenario jetsam --json
swift run jetsam-guard-cli simulate --scenario thermal-spike --json
swift run jetsam-guard-cli simulate --scenario token-overflow --json
```

---

## 빌드 & 테스트

```bash
swift build
swift test
```

**8개 스위트의 52개 Swift Testing 테스트**가 Swift 6 모드에서 **경고 0개**로 `< 0.1s` 만에 모두 통과합니다.

---

## 라이선스

[MIT License](https://github.com/meowbutlerdev/JetsamGuard/blob/main/LICENSE)를 따릅니다.

기여 가이드라인, 행동 강령 및 보안 정책은 [CONTRIBUTING.md](https://github.com/meowbutlerdev/JetsamGuard/blob/main/CONTRIBUTING.md), [CODE_OF_CONDUCT.md](https://github.com/meowbutlerdev/JetsamGuard/blob/main/CODE_OF_CONDUCT.md), [SECURITY.md](https://github.com/meowbutlerdev/JetsamGuard/blob/main/SECURITY.md)를 참고하세요.
