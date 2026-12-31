# Review rules

What the shared review checks here, on top of [`AGENTS.md`](AGENTS.md) and the
contract in [`claude-review.yml`](.github/workflows/claude-review.yml), which
owns what a finding is, its format, its evidence and the lenses. Each rule names
the failure it catches.

**Published contracts** here, each one every other repo runs from `main`: a
reusable workflow's or composite action's inputs, outputs and secrets; a check
name (`ci-gate`, `claude-review / claude-review`); the review's verdict line;
what a shared action fails on, the bundled zizmor policy included;
`.mergify.yml`'s rules; the plugin's skill names; org-rules.md and the stubs
its action checks.

## Do not flag

- A defect zizmor, actionlint, shellcheck or a `test.sh` case that
  [`ci.yml`](.github/workflows/ci.yml) runs already reports; pure style.
- Behavior documented where it is constrained: read the item's comments first.
- Risks that need unreachable preconditions.

## Correctness

- **Fails closed**: a gate here (require-jobs, the review's verdict step,
  org-rules) fails on an empty, missing or cancelled input, or a skip its caller
  didn't allow, instead of passing vacuously.
- **Security**: a secret in a command or log, event data spliced into a shell,
  or a permission the diff widens.

## Design

- **No repo's special case**: a branch here that serves one repo is a finding
  naming where that repo's own config holds it (its own Mergify rule, an
  inline zizmor ignore, its own step).

## Must-run

The review only reads, so the author runs each item the diff touches and
writes its result, for the head it ran at, into the PR body.

- **Plugin**: a change under `.claude-plugin/` or `plugins/` runs
  `claude plugin validate .`, which passes.
- **Review contract**: a change to the contract in `claude-review.yml`'s
  prompt, or to the design-reviewer's or the upkeep-reviewer's prompt or
  model, runs three reviews with that workflow as the change's head holds it,
  where the local-review skill takes `main`'s, since no check notices when a
  reviewer stops naming a fault. On pixtuoid/pixtuoid#2839 at ad22b815b, its
  body without the "Why not the browser's own ring" bullet, the
  design-reviewer returns an Approach finding on that ring. On
  pixtuoid/pixtuoid#2834 at 8024d569b it returns none on the approach. On
  pixtuoid/pixtuoid#2841 at 02831d445 the upkeep-reviewer returns one on the
  test that restates `is_task`.
