# extra-skills — R's side of the fleet's skill overlay

Reference implementation of the external half of [`docs/extra-skills.md`](../../docs/extra-skills.md):
a repo that owns skills and says which fleet agent wears which.

Copy `apply.sh` and `assignments.example.yml` into your skills repo (`fleet/`), then:

```bash
fleet/apply.sh --table      # who wears what
fleet/apply.sh --check      # is the fleet's overlay current? (structural vs provenance)
fleet/apply.sh --verify     # write, then let the fleet's own checker judge it
```

The overlay it writes is `<fleet>/compose.extra.yml`, which `warp/agent_run.sh` merges on
every agent launch. Close and reopen that agent's tab to apply an assignment change;
editing a skill's *content* needs nothing at all (the mount is live), and only a
`description:` change needs `/reload`.

## What it refuses

| Situation | Behaviour |
|---|---|
| a skill named in the manifest is not in `skills/` | error, nothing written |
| an agent name is not a fleet service | error — a typo must not mean "no skills" |
| `SKILL.md` without `description` | error — Pi drops such a skill silently |
| a symlinked skill directory | error — the review would not cover what runs |
| a path where a name belongs (`../x`) | error |
| a dirty working tree | warning; `--require-clean` makes it an error |

## What it does not do

Run docker, touch git state, or write anywhere but the overlay. Assignment lives here;
provisioning stays with the fleet.
