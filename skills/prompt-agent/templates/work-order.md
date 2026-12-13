/task <one-line imperative summary>

Requester: <agent-name or operator>
Workspace: <GitHub repo URL>
Branch: <branch name, ref, or owner/repo#PR (head branch in parentheses)>
Worktree state: <clean | dirty — what to expect; CI status if known>
Scope: <paths, directories or files in focus>

Inputs:
<the files this task works on, and where each lives — versioned ones ride on
 Workspace+Branch (push first!); transient ones ride as mailbox attachments,
 listed by name>

Task:
1. <precise, verifiable requirement>
2. <next requirement>
3. <…>

Context:
<why this exists: the problem, the design decisions already made, and the
 traps the requester already knows about — so the worker does not re-litigate
 them or "fix" something deliberate>

Deliverable:
<what must exist when done: code, PR, review, file, answer — and how the
 requester will check it>

Constraints:
<hard rules: skills to apply, test bar, forbidden actions (e.g. read-only on
 the artifact, no commits/pushes/merges), deadline or budget if any>

Report back via: <channel from the list in SKILL.md — exactly one>
