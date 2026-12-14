# 0021. Deliver the fleet sync through pull requests, not a ruleset bypass

- **Status:** Accepted
- **Date:** 2026-12-14
- **Deciders:** Adam Daniel (issue #277: "approved, skip the canary")

## Context

[ADR 0001](0001-bot-writes-results-branch-or-declared-bypass.md) made the
agents-md-sync GitHub App (App id 4268639) the fleet's one `defaults:`-level
bypass actor, `bypass_mode: always`, so `_agent-guidance`'s
`scripts/sync.sh` could push managed files (AGENTS.md, the CLAUDE.md bridge,
`agent-checks.yml`, `dependabot-auto-merge.yml`, hook scripts) straight onto
every managed repo's default branch. The alternative at the time, a PR per
repo, had left 18 unmergeable sync PRs open across the fleet.

Since then the delivery has changed under that decision:

- `sync.sh` already falls back to a PR when the push is refused. It opens or
  reuses `agents-md-sync/update` and runs `gh pr merge --auto --merge`.
  `repo-settings` has received its AGENTS.md that way since issue #93 dropped
  the bypass here.
- `gh pr merge --auto` *arms* auto-merge wherever a check is required. The
  fleet ruleset requires `agent-checks` on every managed repo (some require
  more), so an armed sync PR merges only when that repo's own required checks
  pass.
- The ruleset requires 0 approving reviews, and `allow_auto_merge: true` is a
  fleet default, so nothing waits on a person.

The bypass let a delivery skip the consumer's checks entirely. One consumer's
required check stayed red on `main` for 5.7 days after a template delivery
that no check had run against (issue 265, backlog B8).

## Decision

Remove the sync App from `defaults.ruleset.bypass_actors`. Every sync
delivery to a repo with an enforced ruleset arrives as a pull request that
merges itself once that repo's required checks pass.

## Consequences

- A template change lands only after the consumer's own checks have passed on
  it. A delivery that would break a consumer waits as an open PR instead of
  breaking `main`.
- There are no `always` bypass actors left in `defaults:`. The fleet's
  remaining `always` grants are per-repo and per-ruleset (the roster
  proposal ruleset's actors) plus the admin role's `admin_bypass`.
- Removing a bypass actor is a tightening, so `apply-auto` applies this
  within minutes of the merge, without the reviewed apply
  ([ADR 0019](0019-apply-tightening-changes-with-no-approval.md)).
- Cost: PR notifications. There is one sync PR per changed repo per sync
  run, reused while open, and it merges itself on green.
- Cost: a consumer whose `main` is already red holds its sync PR open until
  fixed. That is the intended outcome, but it is visible only in that PR and
  the sync log.
- Private repos without GitHub Pro have no enforced rulesets, so direct pushes
  still land there exactly as before.

## Why the two failures ADR 0001 recorded do not apply

- *Auto-merge firing on stub checks before the real run.* The required check
  here is `agent-checks` itself, the real check, not a stub. `gh pr merge
  --auto` waits for every required context.
- *A bot auto-merge chain deadlocking on a required approving review.* The
  fleet ruleset requires 0 approving reviews
  (`require_pull_request.required_approving_review_count: 0`). A repo that
  raises that number for itself must also give the sync a reviewer, or its
  sync PRs will wait.
- The 18 open PRs at the time of ADR 0001 came from PRs that were never armed
  to merge. Today's fallback arms every one.

## Alternatives considered

**Keep the bypass, but have `sync.sh` open a PR for workflow files only.** It
narrows the risk, but the bypass stays a standing hole any change to
`sync.sh` could use again. A ruleset enforces this; a script only promises it.

**Roll out on two canary repos first.** This was the plan's first step. Adam
skipped it: `repo-settings` has run on the fallback since issue #93, which
is the canary.

**Keep the bypass and fix consumers after the fact.** That is the status quo
that produced the 5.7-day red `main`. Rejected.

## How to verify

`tests/test_repo_settings.py` pins it:
- `FleetConfigTests` asserts no managed repo's default-branch ruleset grants
  App 4268639 a bypass.
- `AdminBypassFleetConfigTests` asserts every other enabled ruleset renders
  only the admin role's bypass.

## References

- Plan and decision: [repo-settings#277](https://github.com/Adam-S-Daniel/repo-settings/issues/277)
- Handoff: [repo-settings#265](https://github.com/Adam-S-Daniel/repo-settings/issues/265), owner decision f5
- Fallback code: `_agent-guidance/scripts/sync.sh`, the "Direct push rejected" path
- Amends: [ADR 0001](0001-bot-writes-results-branch-or-declared-bypass.md)
