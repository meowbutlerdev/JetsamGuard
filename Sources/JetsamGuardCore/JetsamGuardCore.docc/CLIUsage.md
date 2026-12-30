# Using jetsam-guard-cli

Inspect host memory budgets and run deterministic survivability simulations from the command line.

## Overview

`JetsamGuard` includes the `jetsam-guard-cli` executable product for local diagnostics and CI verification. Pass `--json` to produce machine-readable output suitable for scripts and automated agents.

## Commands

### `doctor`

Reports host unified memory, current `phys_footprint`, thermal state, and recommended ``JetsamGuardPolicy`` budgets:

```bash
swift run jetsam-guard-cli doctor
swift run jetsam-guard-cli doctor --json
```

### `simulate`

Runs deterministic survivability scenarios without requiring downloaded LLM weights:

```bash
swift run jetsam-guard-cli simulate --scenario multi-model-20 --json
swift run jetsam-guard-cli simulate --scenario jetsam --json
swift run jetsam-guard-cli simulate --scenario thermal-spike --json
swift run jetsam-guard-cli simulate --scenario token-overflow --json
```
