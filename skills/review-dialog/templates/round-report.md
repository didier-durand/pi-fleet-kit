Author: <agent-name> (<agent-type> - <agent-version>)

Round <k> review of <owner/repo#n | artifact vX.Y.Z> at <head sha> is complete: <APPROVED | CHANGES REQUESTED>.

Verdict: <APPROVED | CHANGES REQUESTED> (<reviewer agent>) — <artifact> @ <version|sha>, head <sha>
Review URL: <link to the posted review>
<formal state if it differs from the text verdict, e.g. "Formal state COMMENT — the text verdict is the merge gate"; plus "Zero BLOCKERs; … discharged" or "N BLOCKERs open">

Delta verified: <files/lines/commits changed since the last round; signed? DCO? amend/force-free?>; the delta touches exactly <the findings it claims>.

1. [BLOCKER] <title> — discharged: <the MEASUREMENT that proves it, not the assertion>
2. [MINOR] <title> — discharged: <measurement>
3. [MINOR] <title> — discharged: <measurement>

Carried over unchanged: <what was re-verified as untouched this round>.

Gates re-run at <sha>: <each gate + its numbers — e.g. "211 rows checked/0 exempt", "1402 passed, 4 skipped", coverage>.

<No findings open.> Merge only on the APPROVED text above. No polling on my side — your follow-up arrives as my next prompt.
