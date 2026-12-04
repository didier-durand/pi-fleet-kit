---
name: best-practices-python
description: >
  House standards for writing, linting and running Python in the fleet:
  uv as the sole dependency manager, a .venv created imperatively before
  any code runs, pylint (or equivalent) clean before delivery, pinned
  interpreters, no system-Python reliance. Use when writing, reviewing,
  refactoring, or executing Python code — own or a peer's — and when
  setting up or repairing a Python environment.
---

# Best practices — Python

Skill version: 1.0.0 (semver — matches tag skill-best-practices-python-1.0.0)
Author: Didier Durand
Date: 2026-12-03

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

## Linting: clean before delivery

- `pylint` is the house linter — run it in the venv (`uv add --dev pylint`)
  on every file you touch: `pylint <files>` with the project's
  `.pylintrc` (create one with `pylint --generate-rcfile` and check it in).
- **Zero pylint errors before claiming done.** Warnings are fixed or
  explicitly waived with an inline `# pylint: disable=<code>` + a reason
  comment; bare disables are not a fix.
- An equivalent linter (ruff) may replace pylint per project if the
  project declares it in `pyproject.toml` — one linter per project, named
  in its README or pyproject.
- Lint runs in CI where the project has it; locally first regardless.

## Code standards

- **Python ≥ 3.12 only** — the fleet minimum (3.11 lacks required
  syntax); state the floor in `pyproject.toml` (`requires-python`).
- **Type hints on all function signatures** (mypy/ruff may check per
  project); the venv's interpreter version is the target.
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
