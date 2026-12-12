# Governance

This document describes how `sevzero` is governed, how decisions are made, and
the roles and responsibilities of project participants.

## Decision-making model

`sevzero` uses a maintainer-led governance model:

- **Day-to-day changes:** Proposals start as GitHub issues, Discussions, or
  draft pull requests. All changes to `main` land through squash-merged pull
  requests after automated CI checks pass.
- **Architectural and policy changes:** Changes affecting `internal/policy`,
  scenario format (`spec/scenario-format.md`), or CI/release workflows are
  documented in design records under `docs/` (for example `docs/factory.md`,
  `docs/exam-coverage.md`, `docs/chaos-engineering.md`) and reviewed before
  merge.
- **Branch protection:** `main` is protected by a GitHub Ruleset requiring
  up-to-date branches, passing required CI checks, and squash merges with no
  bypass actors.

## Roles and responsibilities

### Maintainers

Current maintainers (providing repository access continuity and pull request review coverage; see `.github/CODEOWNERS`):

- `@thiha-min-thant` (creator and lead maintainer)
- `@HtooEi1995` (co-maintainer)

Responsibilities:

- Reviews and merges pull requests, including all automated agent-factory pull
  requests (`docs/factory.md`).
- Triages community bug reports, grader-shortcut reports (`escape:reported`),
  and scenario proposals (`factory:proposed`).
- Cuts signed releases (`v*` tags), maintains `thiha-min-thant/homebrew-tap`,
  and responds to private security advisories (`SECURITY.md`).
- Enforces the [Code of Conduct](CODE_OF_CONDUCT.md).

### Contributors

Anyone who opens issues, participates in GitHub Discussions, reports grader
shortcuts, or submits pull requests:

- Follows [CONTRIBUTING.md](CONTRIBUTING.md) (originality rule, coding
  standards, and testing policy) and [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md).
- Tests changes locally (`make lint`, `make coverage`, and `sev validate` for
  scenarios) before requesting review.

### Automated agents (Agent Factory)

Automated workflows under `.github/workflows/factory-*.yml` operate strictly as
unprivileged assistants under human gates (`docs/factory.md`): they never merge,
approve, or mark pull requests ready, and cannot edit `.github/**`,
`internal/policy/**`, or vendored manifests.
