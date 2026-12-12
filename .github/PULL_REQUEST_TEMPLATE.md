## Summary

<!-- Briefly describe what this change does and why. -->

## Validation

<!-- Paste `sev validate <id>` output for scenario PRs, or `make lint test` output for code/quiz PRs. -->

```text

```

## Shortcuts tested

<!-- For scenario PRs: list at least two insecure or destructive shortcuts tested against a live session and confirm `check.sh` rejected each with a clear `FAIL:` message. -->

- 
- 

## Security and privileges

<!-- Note any `network` or `root` privilege declared in `scenario.yaml`, or changes to `internal/policy`, runtimes, or script handling. -->

## Checklist

- [ ] Commits are signed off with `git commit -s` (`Signed-off-by:` DCO trailer).
- [ ] The scenario or question is original and uses fictional names.
- [ ] Major new functionality includes automated tests.
- [ ] Bug fix includes a regression test (Go unit test or `hack/offline-checks/`).
- [ ] `make lint`, `make test`, and `make coverage` (>= 80% Go statement coverage) pass.
- [ ] `sev validate <id>` passes locally and the output is included above.
- [ ] `check.sh` rejects at least two insecure or destructive shortcuts (listed above).
- [ ] Quiz questions: `reference` was read and supports the answer and explanation; no second option is defensible.
- [ ] No new dependencies, or an issue agreeing to one.
- [ ] Security-relevant changes (`internal/policy`, runtimes, script handling) are noted above and covered by tests.
