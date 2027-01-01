# Changelog

## [1.1.0](https://github.com/meowbutlerdev/JetsamGuard/compare/1.0.0...1.1.0) (2027-01-01)


### Added

* **adapters:** add CrashSnapshotStore and MetricKitSurvivabilitySubscriber ([#12](https://github.com/meowbutlerdev/JetsamGuard/issues/12)) ([af70410](https://github.com/meowbutlerdev/JetsamGuard/commit/af704107f37e2dd86eb1a9947364eb4c52db8165))
* **core:** add TranscriptTokenEstimator and sliding-window transcript trimming ([#10](https://github.com/meowbutlerdev/JetsamGuard/issues/10)) ([c3da9a5](https://github.com/meowbutlerdev/JetsamGuard/commit/c3da9a5a66dbc8e22d609f468955bd38dbf952fb))

## 1.0.0 (2026-12-27)


### Added

* **adapters:** add Apple telemetry, MLX bridge, OSLog sink, and FoundationModels bridge ([bba88e9](https://github.com/meowbutlerdev/JetsamGuard/commit/bba88e9bad4682bac68421221a871caeeb5fbdbd))
* **cli:** add jetsam-guard-cli doctor and simulate commands ([da3b6da](https://github.com/meowbutlerdev/JetsamGuard/commit/da3b6da0d31d0cffa5b92b60bbe781b980ca07d6))
* **core:** add Swift 6 survivability engine, lease protection, and fallback advisor ([f4f557e](https://github.com/meowbutlerdev/JetsamGuard/commit/f4f557e2ef772580ce4f98aa033c172debcd2c7f))
* **examples:** add iOS DemoApp and MLXApp hardware verification examples ([493bfca](https://github.com/meowbutlerdev/JetsamGuard/commit/493bfca53c8a54d70f3d869508797840bdffecb1))


### Fixed

* **core:** require Sendable result type on withModelLease for Swift 6.0 ([dad7fdd](https://github.com/meowbutlerdev/JetsamGuard/commit/dad7fddb700bf489917a7590cbf1e6c23fb91abb))
