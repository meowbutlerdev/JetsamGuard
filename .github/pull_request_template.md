<!--
  PR title should follow Conventional Commits (e.g., `feat: add lease early-stop hook`, `fix: make releaseLease idempotent`).
  Target branch must be `main`.
-->

## Summary

<!-- Briefly explain what this PR changes and why. -->

## Related Issues

<!-- Link related issues, e.g., `Closes #123` or `Refs #456`. Remove if not applicable. -->

- Closes #

## Type of Change

- [ ] Bug fix (`fix:`)
- [ ] New feature (`feat:`)
- [ ] Performance improvement (`perf:`)
- [ ] Refactoring / Maintenance (`refactor:` / `chore:`)
- [ ] Documentation (`docs:`)
- [ ] Breaking change (add `!` to PR title or include `BREAKING CHANGE:` footer)

## Breaking Changes & Migration Notes

<!-- If this introduces a breaking change, describe the impact and how users should migrate. Otherwise leave blank or remove. -->

## How Has This Been Tested?

<!-- Describe the tests you ran and how reviewers can verify your changes. -->

- [ ] Unit / Integration tests (`swift test`)
- [ ] Build & Swift 6 Strict Concurrency check (`swift build`, 0 warnings)
- [ ] CLI verification (`swift run jetsam-guard-cli doctor --json` / `simulate`)
- [ ] Manual / On-device verification (describe steps below)

## Checklist

- [ ] Branch is cut from up-to-date `main` and targets `main`.
- [ ] PR is focused on a single, well-scoped change.
- [ ] `JetsamGuardCore` remains zero-dependency (`import Foundation` only).
- [ ] All tests and build checks pass locally with 0 Swift 6 warnings.
- [ ] Public docs ([README.md](https://github.com/meowbutlerdev/JetsamGuard/blob/main/README.md), all localized `README.*.md` if present, examples, and `skills/jetsam-guard/SKILL.md` as applicable) are kept in sync if public behavior changed.
- [ ] I did **not** manually edit version numbers or `CHANGELOG.md` (handled by Release Please).
