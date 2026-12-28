---
name: best-practices-python
description: >
  House standards for writing, linting and running Python in the fleet:
  uv as the sole dependency manager, a .venv created imperatively before
  any code runs, pylint and mypy clean before delivery,
  pytest-as-runner with tests shipped alongside behavior, pinned
  interpreters, no system-Python reliance. Use when writing, reviewing,
  refactoring, or executing Python code — own or a peer's — and when
  setting up or repairing a Python environment.
---

# Best practices — Python

Skill version: 3.0.0 (semver — matches tag skill-best-practices-python-3.0.0)
Author: Didier Durand
Date: 2026-12-04

## Pre-flight

| Check | Status | Action |
|---|---|---|
| `command -v uv` | missing | Install: `curl -LsSf https://astral.sh/uv/install.sh \| sh` and put `~/.local/bin` on PATH; stop until `uv --version` works |
| `command -v python3` and ≥ 3.12 | missing/older | Use `uv python install 3.12` (uv manages its own interpreters — no system reliance); stop until `python3 --version` matches |
| `.venv/` exists in the project | missing | Create it — see Environment below |
| `pyproject.toml` exists | missing | Create one (`uv init` or hand-written); never manage deps without it |

## Environment: imperative `.venv` before any code runs

Every Python invocation happens inside the project's `.venv` — **created
imperatively, at the top of any run**, never assumed:

```bash
cd <project-root>                       # the dir holding pyproject.toml
uv venv --python 3.12 .venv             # idempotent: recreates if missing
source .venv/bin/activate               # or prefix every command: .venv/bin/python
uv sync                                 # install exactly what is declared+locked
```

Rules:

- **No `.venv`, no run.** A script that "worked yesterday" is assumed
  stale: recreate imperatively before running anything.
- **No system or user-site installs** (`pip install --user`, bare `pip`
  outside the venv, apt/python.org site-packages) — a fleet machine is
  shared state; everything goes through the venv.
- **Never commit `.venv/`** — it is derived state (gitignore it).
- **`uv` manages everything in it**: `uv add` / `uv remove` / `uv sync`;
  bare `pip install` inside the venv only when a package has no lockable
  metadata, and follow it with `uv pip freeze > requirements.lock`
  discipline — prefer `uv add` instead.

## Linting and type checking: clean before delivery

Both gates apply to **every file you touch** — a change is not done until
both are clean.

- `pylint` is the house linter — run it in the venv (`uv add --dev pylint`)
  on every file you touch: `pylint <files>` with the project's
  `.pylintrc` (create one with `pylint --generate-rcfile` and check it in).
- `mypy` is the house type checker — `uv add --dev mypy`, then
  `mypy <files>` with the project's config (a `[tool.mypy]` block in
  `pyproject.toml`; start from `python_version` = the venv's minor, and
  `ignore_missing_imports` only where a dependency ships no stubs —
  record why in a comment).
- **Zero errors from both before claiming done.** A change is not done
  while either gate reports anything.
- **Fix the code; a waiver is the exception, and it is the last resort.**
  Work down this list and stop at the first rung that is genuinely true:
  1. **Fix the finding.** Most are right. This is the default and the
     only answer a reviewer should have to ask for.
  2. **If the rule is wrong for the whole project**, change `.pylintrc`
     once, with the reason in a comment there — one reviewed decision
     instead of fifty scattered disables.
  3. **Only a local, unavoidable exception earns a disable**: name the
     **specific** codes (`# pylint: disable=too-many-arguments`), put the
     reason on the same line or the line above, and keep it as narrow as
     the language allows — line over block, block over function, function
     over file.
- **Never**: a disable with no code list (that means "all"), a blanket
  file-level disable, or a waiver for a message the code does not
  currently emit — a stale suppression hides the day the finding comes
  back. Run `pylint --enable=useless-suppression` so stale waivers fail
  the gate instead of accumulating.
- **A waiver is part of the change, not a leftover.** Review asks *why is
  this waived*; if the answer is a shrug, it is a fix request. mypy
  follows the same ladder, with `# type: ignore[<code>]` and a reason
  (prefer `cast` or a typed boundary when the fix is available).
- **Hints without a checker are decoration**: mypy is what proves the
  annotations in §Code standards are true. A project that declares
  `disallow_untyped_defs` is expected to keep it on.
- **`pylint` is the only authorised linter.** No substitute, no
  equivalent, no per-project alternative: one linter fleet-wide means a
  finding means the same thing in every repository, and a waiver code
  (`# pylint: disable=…`) is portable rather than translating between
  tools. A project that wants a stricter profile tightens `.pylintrc`;
  it does not change the tool. **Migrating a ruff project**: add
  `pylint` to the dev group, generate a `.pylintrc`, and either fix what
  it reports or waive each finding with a reason — a conversion is not
  done while the old linter is what the project's CI runs.
- Both run in CI where the project has it; locally first regardless.

## Testing: pytest is the runner, green before delivery

- **`pytest` is the house test runner** — `uv add --dev pytest`; no
  `unittest` test classes, no second runner. Tests live in `tests/`
  mirroring the package layout.
- **New or changed behavior ships with its test.** The suite runs green
  before claiming done — the same "clean before delivery" discipline as
  the lint and type gates: `uv run pytest` (the venv is implicit, no
  activation).
- **Name tests by behavior, not by function**: `test_rejects_expired_token`
  over `test_validate` — a test that breaks when internals are renamed
  was testing the implementation, not the contract.
- **Coverage is declared and reported**, not chased: set a floor in
  `pyproject.toml` (`[tool.pytest.ini_options]` + `--cov-fail-under=`)
  with `uv add --dev pytest-cov`. Pick the floor the project can hold
  (the fleet's own extensions run 95% lines/branches); never lower it to
  make a delivery pass — fix or waive the gap explicitly.
- **No ambient dependence**: tests must not reach the network, the wall
  clock, or the host environment. Inject time and IO — a test that needs
  a fixed clock gets one injected, not mocked by monkeypatching the
  module under test.
- **Skips are waivers**: a `pytest.skip`/`xfail` carries a reason, and an
  `xfail` without a tracking issue is a silent regression in waiting.
- **Failure paths get exercised**, not just the happy path: the skill
  sections above exist because failures were hit — pre-flight errors,
  missing tools, wrong directories must each have a test asserting the
  LOUD failure (message + exit code), not just the success.

## Code standards

- **Python ≥ 3.12 only** — the fleet minimum (3.11 lacks required
  syntax); state the floor in `pyproject.toml` (`requires-python`).
- **Type hints on all function signatures**, verified by the mypy gate
  (§Linting and type checking) — hints are the contract, mypy proves it;
  the venv's interpreter version is the target.
- **Formatting**: one formatter per project (`black`), checked in
  config; never argue style in review — run the formatter.
- **No bare `except:`**; catch specific exceptions and handle or re-raise.
- **No mutable default arguments**, no wildcard imports, `pathlib` over
  string paths, f-strings over `%`/`.format`.

## Dependencies

- Declared in `pyproject.toml`, locked by uv (`.venv` + lockfile are
  derivable state — the lockfile is the source of truth, commit it).
- No undeclared imports: if the code imports it, the project declares it.
- Dev-only tools go to the dev group (`uv add --dev <pkg>`): `pylint`,
  `mypy`, `pytest`, `pytest-cov`, and one formatter.

## Running Python

```bash
.venv/bin/python script.py             # explicit venv interpreter
uv run script.py                       # uv resolves the project venv itself
```

- Prefer `uv run` — it guarantees the project venv without activation.
- Scripts never reach outside the venv for imports; if they must, that is
  a bug to fix, not an environment to patch.

## Depends on

- *(none)*

## Used by

- `run-live-tests`
