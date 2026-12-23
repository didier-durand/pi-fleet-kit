# The hand-off — one archive, by path, with the report inside

Loaded from `SKILL.md` §*Deliverables*. The rule is one line: **everything the
requester asked for lives in `03-artifacts/`, and goes out as one archive with the
report inside it.** This file holds the mechanics and the reasons.

## Why one place, not a list of paths

A requester who receives *"the PDFs are in /workspace/out, the manifest is in
/tmp, and the diff is in the run dir"* has to reconstruct your run to find their
result — and reconstructing is exactly what the run record exists to avoid. One
archive is also the only hand-off that survives being forwarded, filed or moved:
a path is tied to a machine and a session, an archive is not.

Keep the two directories separate in meaning:

| Directory | Holds | Audience |
|---|---|---|
| `03-artifacts/` | what they **asked for** — the deliverable | the requester |
| `02-output/` | how it was produced — evidence | the audit, the ticket |

Mixing them is how a deliverable becomes a directory dump.

## `bundle.sh`

```bash
PI_RUN_DIR=$RUN scripts/bundle.sh <task-slug>
# → 06-bundle/<slug>-<YYYY-MM-DD>.tar.gz (+ .sha256)
```

It includes `03-artifacts/**`, `05-report.md` and any `02-output/*.head|.tail`
extracts, built from a sorted file list (`tar -T`, accepted by GNU tar and macOS
bsdtar alike). Three refusals and one withholding, each earned:

| Behaviour | Why |
|---|---|
| **requires** a non-empty `05-report.md` | a bundle without the report is an unreviewable pile of files |
| **excludes** full raw logs | they are audit evidence; the extracts plus the run-directory pointer carry the proof |
| **withholds** `*.env`, `*.key`, `*.pem`, `*.p12`, `*.pfx`, `*.crt`, `id_*`, `*_rsa` | a secret sitting in the wrong directory must not leave the workspace because it was in scope |
| **replaces** a previous archive | re-running after a fix must not leave two bundles with the same name |

Withheld files are listed loudly on stderr, and they belong in the report's
`Not delivered` line — a requester who cannot see that a file was deliberately
left out will assume it was forgotten.

Before bundling, manifest the deliverables so a reviewer can tell what you
produced from a later rebuild:

```bash
( cd 03-artifacts && { sha256sum * 2>/dev/null || shasum -a 256 *; } >MANIFEST.txt )
```

The manifest is included in the archive (it lives in `03-artifacts/`), so the
hashes travel with the files they describe.

## Deliver by path, not by content

An archive does not travel inside a message. Put it where the requester can read
it — `/exchange/<agent>/` for a mailbox reply — and cite it:

```text
Bundle: 06-bundle/migrate-users-2026-12-23.tar.gz (3 files, 48 KB, sha256 9f2c…)
Delivered: /exchange/pi-developer-1/migrate-users-2026-12-23.tar.gz
Not delivered: 03-artifacts/.env (credential-shaped), 02-output/01-build.out (full log)
```

The sha256 is for the requester, not for you: it is how they prove the archive
they opened is the one you produced.

## When there is nothing to archive

A task whose deliverable is a **change already in the world** — a PR, a deployed
service, a row in a database — has no files to bundle. Then the bundle carries the
report and the extracts alone, and the report's `Bundle:` line cites the durable
artifact instead: the PR URL, the service endpoint, the query. The rule does not
become "no bundle"; it becomes "one pointer plus the report".
