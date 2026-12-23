# Commit gates — signing and DCO

Both gates are mandatory; they answer different questions and must name the
same agent identity. Detail behind §4 of the skill.

- **Every commit ends with a `Signed-off-by:` trailer** — the DCO gate. Most
  repositories here run the DCO check on PRs, and it fails the whole PR if a
  single commit lacks the line:

  ```
  Author: pi-coding-1 (Pi Agent - 1.9.0) fix: drop the empty-default trap

  <body…>

  Signed-off-by: Didier Durand <durand.didier+pi-coding-1@gmail.com>
  ```

  - **Produce it with `git commit -s`**, never by hand: git fills name and email
    from the commit identity, so the trailer always matches the author.
  - **The email must be the agent's own** (`durand.didier+pi-<agent>@gmail.com`,
    the identity the entrypoint configures). A trailer naming another address
    defeats the purpose: DCO is the statement *this identity* authored and may
    submit the change.
  - **A missing trailer is fixed by amending, not by a follow-up commit**: on a
    PR branch, `git commit --amend -s` (or `git rebase --signoff` for several
    commits), then push with `--force-with-lease`. DCO re-runs on the new head.
    Never rewrite a shared branch to fix DCO.
  - No DCO check in the repo? The trailer is still harmless — `git commit -s`
    costs nothing.
- **Signing and DCO are different gates, both mandatory**:
  - the **signature** (GPG or SSH) proves the commit came from a key the
    committer holds; GitHub shows *Verified* only when the **author email is a
    uid on that key** (§1). A valid signature under an email that is not a uid
    renders as `unknown_key` — the signature is fine, the attribution is not.
  - the **DCO trailer** is the submitter's statement of authorship and of the
    right to contribute.
  - Both must name the **same agent identity**: if `git log --format='%ae'` and
    the trailer disagree, one is wrong — fix it before pushing.
