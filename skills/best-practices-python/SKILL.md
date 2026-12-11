---
name: best-practices-python
description: >
  House standards for writing, linting and running Python in the fleet:
  uv as the sole dependency manager, a .venv created imperatively before
  any code runs, pylint (or ruff) and mypy clean before delivery, pinned
  interpreters, no system-Python reliance. Use when writing, reviewing,
  refactoring, or executing Python code — own or a peer's — and when
  setting up or repairing a Python environment.
---

# Best practices — Python

Skill version: 1.1.0 (semver — matches tag skill-best-practices-python-1.1.0)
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
- **Zero errors from both before claiming done.** Findings are fixed or
  explicitly waived: pylint via inline `# pylint: disable=<code>`, mypy
  via an inline `# type: ignore[<code>]` — **both require a reason
  comment on the same line or the line above**. Bare disables/ignores are
  not a fix.
- **Hints without a checker are decoration**: mypy is what proves the
  annotations in §Code standards are true. A project that declares
  `disallow_untyped_defs` is expected to keep it on.
- An equivalent linter (ruff) may replace pylint per project if the
  project declares it in `pyproject.toml` — one linter per project, named
  in its README or pyproject. The type-checker mandate stands regardless
  of which linter is chosen (ruff does not type-check).
- Both run in CI where the project has it; locally first regardless.

## Code standards

- **Python ≥ 3.12 only** — the fleet minimum (3.11 lacks required
  syntax); state the floor in `pyproject.toml` (`requires-python`).
- **Type hints on all function signatures**, verified by the mypy gate
  (§Linting and type checking) — hints are the contract, mypy proves it;
  the venv's interpreter version is the target.
- **Formatting**: one formatter per project (`ruff format` or `black`),
  checked in config; never argue style in review — run the formatter.
- **No bare `except:`**; catch specific exceptions and handle or re-raise.
- **No mutable default arguments**, no wildcard imports, `pathlib` over
  string paths, f-strings over `%`/`.format`.

## Dependencies

- Declared in `pyproject.toml`, locked by uv (`.venv` + lockfile are
  derivable state — the lockfile is the source of truth, commit it).
- No undeclared imports: if the code imports it, the project declares it.
- Dev-only tools (pylint, pytest, formatters) go to the dev group:
  `uv add --dev <pkg>`.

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

- *(none)*
