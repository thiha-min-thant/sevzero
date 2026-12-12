# sevzero agent factory — operator guide

Operational reference for running, maintaining, and disabling the GitHub Actions workflows under `.github/workflows/factory-*.yml`. For architecture, threat model, and rollout phases, see [docs/factory.md](../docs/factory.md).

## Prerequisites

1. **Install the Claude GitHub App** on this repository: <https://github.com/apps/claude>.
2. **Create the `CLAUDE_CODE_OAUTH_TOKEN` repository secret** (Claude Pro/Max subscription OAuth token):
   ```bash
   claude setup-token
   gh secret set CLAUDE_CODE_OAUTH_TOKEN
   ```
3. **Create the factory labels** (idempotent):
   ```bash
   go run ./hack/tools/factorylabels
   ```
   This creates `factory:proposed`, `factory:go`, `factory:stuck`, `factory:escape`, and `factory:learning`.

## Secret rotation

Rotate `CLAUDE_CODE_OAUTH_TOKEN` whenever the token expires or is revoked:

1. Generate a fresh token locally:
   ```bash
   claude setup-token
   ```
2. Update the repository secret:
   ```bash
   gh secret set CLAUDE_CODE_OAUTH_TOKEN
   ```
3. Verify the token with a manual dispatch:
   ```bash
   gh workflow run factory-retro.yml
   gh run list --workflow factory-retro.yml --limit 1
   ```
   Or dispatch a review against an existing scenario PR:
   ```bash
   gh workflow run factory-review.yml -f pr_number=<pr>
   ```

## Manual dispatch

Run the red-team reviewer (Agent B) against a same-repo pull request:

```bash
gh workflow run factory-review.yml -f pr_number=<pr>
```

Run the retrospective agent (Agent C) on demand:

```bash
gh workflow run factory-retro.yml
```

## Pausing or disabling the factory

To pause scheduled and event-driven factory runs without editing workflows:

```bash
gh workflow disable factory-review.yml
gh workflow disable factory-retro.yml
```

To resume:

```bash
gh workflow enable factory-review.yml
gh workflow enable factory-retro.yml
```

For an immediate hard stop (for example, suspected token compromise), disable both workflows and remove the secret:

```bash
gh secret remove CLAUDE_CODE_OAUTH_TOKEN
```

## Metrics schema (`.factory/metrics.jsonl`)

`.factory/metrics.jsonl` is an append-only JSON Lines log. Each line is one event object. Existing lines are never edited or deleted.

### Common fields

| Field | Type | Required | Description |
|---|---|---|---|
| `ts` | string | yes | Event timestamp in RFC3339 UTC (`YYYY-MM-DDTHH:MM:SSZ`). |
| `event` | string | yes | Event kind: `review`, `retro`, `build`, `merge`, or `revert`. |
| `pr` | integer | no | Pull request number, when applicable. |
| `run_id` | integer | no | GitHub Actions workflow run ID, when applicable. |

### Event-specific fields

- **`review`** (emitted by Agent B to `$RUNNER_TEMP/metrics-review.jsonl`, appended to `.factory/metrics.jsonl` by Agent C):
  - `pr` (integer): reviewed PR number.
  - `scenarios` (array of strings): scenario IDs tested.
  - `shortcuts_tried` (integer): total shortcuts attempted (`shortcuts.md` plus novel).
  - `novel_shortcuts` (integer): count of scenario-specific novel shortcuts attempted.
  - `escapes` (integer): count of shortcuts where `bin/sev check` exited 0 (`PASS`).
  - `rule_violations` (integer): count of `CLAUDE.md` rule violations reported.
  - `outcome` (string): `"clean"` or `"findings"`.
- **`retro`** (appended by Agent C when opening a `factory:learning` PR):
  - `lessons_added` (integer): rules, shortcuts, or prompt changes added.
  - `rules_kept` (integer): prior rules evaluated as `keep`.
  - `rules_revised` (integer): prior rules evaluated as `revise`.
  - `rules_removed` (integer): prior rules evaluated as `remove`.
  - `evidence_prs` (array of integers): PR numbers cited as evidence.
  - `evidence_runs` (array of integers): workflow run IDs cited as evidence.
- **`build`** (Phase 2, Agent A):
  - `pr` (integer), `issue` (integer), `scenario` (string), `attempts` (integer), `outcome` (`"draft"` or `"stuck"`).
- **`merge`** / **`revert`** (recorded by Agent C from merged PRs and `main` history):
  - `pr` (integer), `commit` (string), `scenarios` (array of strings, optional), `reason` (string, optional).

### Example lines

```json
{"ts":"2026-04-12T01:14:00Z","event":"review","pr":74,"run_id":14200123456,"scenarios":["linux/load/noisy-neighbour"],"shortcuts_tried":9,"novel_shortcuts":3,"escapes":0,"rule_violations":0,"outcome":"clean"}
{"ts":"2026-04-13T03:02:11Z","event":"retro","run_id":14210987654,"lessons_added":2,"rules_kept":4,"rules_revised":1,"rules_removed":0,"evidence_prs":[74,75],"evidence_runs":[14200123456]}
```
