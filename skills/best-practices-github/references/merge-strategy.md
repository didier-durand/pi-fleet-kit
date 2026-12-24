# Merge strategy is a signing decision

Loaded from `SKILL.md` §*Merge strategy*. The rule is one line: **merge commit, never
squash or rebase-merge.** This file holds the reasons, so they are available when the
choice is contested.

## Why the other two methods destroy the fleet's mandate

Both rewrite commits, and a rewritten commit is a **new** commit with no signature:

| Merge method | Commits | Signatures | Verdict |
|---|---|---|---|
| `--merge` | preserved | **preserved** | correct for a signed fleet |
| `--squash` | collapsed into one | **lost** — GitHub creates one unsigned commit, authored by GitHub | never, here |
| `--rebase` | replayed under new hashes | **lost** | never, here |

The fleet's mandate is two gates that must agree: every commit is **signed** (proves
the key) and carries a `Signed-off-by:` naming the same agent email (states
authorship). A squash merge keeps the message — so the trailer survives — while
dropping the signature, which produces the worst possible artefact: a commit that
*claims* an author and a sign-off with nothing cryptographic behind it.

## What the merge commit costs

A merge node in the history, and a `git log --first-parent` that reads slightly
differently. The benefit is that after the merge, `git log --show-signature` still
proves who wrote what, per commit, which is the entire point of signing.

## When a repository does not sign commits

It can choose freely — squash is a reasonable default for an unsigned repo. The rule
here is not a universal preference; it is a consequence of the signing mandate. Say
which regime you are in rather than arguing about taste.

## Verifying after the merge

```bash
git log --show-signature -3 origin/main        # every commit still signed
git log -1 --format='%an <%ae> | %GS'          # author vs signer agree
```

A merge that produced an unsigned commit shows `No signature` on that commit — which
is how a squash merge announces itself after the fact.
