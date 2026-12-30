## Agent skills

### Issue tracker

Issues live as GitHub issues in `jonalm/ChainTables`, managed via the `gh` CLI. See `docs/agents/issue-tracker.md`.

### Triage labels

Default canonical labels, unchanged. See `docs/agents/triage-labels.md`.

### Domain docs

Single-context: `CONTEXT.md` + `docs/adr/` at the repo root. See `docs/agents/domain.md`.

### Julia style

Before writing, editing or reviewing Julia (`src/`, `test/`), load the `julia-style` skill. If it is not installed, stop and tell the user.

## Repo conventions

- Tests: `julia --project=test test/runtests.jl` (ParallelTestRunner; `test/` is a workspace project; a name argument filters, e.g. `test_sync`). Files are named after the source file they test (`src/Model/shape.jl` → `test_model_shape`): `test_<name>.jl` for its internals, `test_<name>_examples.jl` for its public API as a user calls it, `test_<topic>_workflow.jl` for a scenario across files; shared setup in `test/fixtures/`, included by path. `test/test_readme_workflow.jl` is the README's worked example: change both together.
- Live tests against AWS are a separate command, `test/live/run.sh`, never part of the offline suite (ADR-0030).
- Gateway (Python): `uv run --directory gateway pytest`.
- `CI.yml` pins one literal `transaction_hash` and `state_fingerprint` in every Julia job (Linux and Windows; macOS is only tested locally): a failure there is a chain break, not a flake (ADR-0022).
