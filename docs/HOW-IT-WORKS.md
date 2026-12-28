# How it works

```mermaid
flowchart TD
    board["GitHub board<br/>card is Approved"] --> claim["Card is set to In progress.<br/>New private copy of your main branch, plus<br/>the work of an earlier attempt if there is one"]
    claim --> base{"Does the main branch<br/>pass its own checks?<br/>(two tries; skipped when this<br/>version passed in the last 24 hours)"}
    base -- no --> pause["Card back to Approved.<br/>Wait until the branch changes,<br/>at most 20 minutes"]
    base -- yes --> code["The implementer writes the code<br/>in the Codex sandbox"]
    code --> gate{"Do the checks before<br/>the review pass?"}
    gate -- "no: all errors go back" --> code
    gate -- yes --> review{"Does a separate<br/>reviewer approve?<br/>Read-only"}
    gate -- "no repairs left" --> rounds{"Rounds left?"}
    review -- "changes wanted" --> rounds
    rounds -- yes --> code
    review -- yes --> late{"Do the slow checks pass?<br/>Only checks with afterReview"}
    late -- "no: errors go back" --> rounds
    late -- yes --> pr["Pull request"]
    pr -- "with -AutoMerge" --> done["Merged. Card is Done"]
    pr -- "without" --> person["You review and merge,<br/>then mark the card Done"]
    rounds -- no --> attempts{"AutoMerge enabled<br/>and attempts left?"}
    attempts -- "yes: Approved again" --> board
    attempts -- no --> blocked["Card is Blocked.<br/>Change its text for new attempts"]

    classDef good fill:#e3f5e9,stroke:#287a47,color:#222
    classDef bad fill:#fde8df,stroke:#c05621,color:#222
    class done,person good
    class blocked,pause bad
```

## Attempts

- An attempt has up to `maxIterations` rounds. In each round, errors of the checks go back up
  to `maxRepairs` times. That costs no review. A slow check that fails after the review uses up
  the round.
- After a failed attempt, Builder puts the card back in Approved only when `-AutoMerge`
  is enabled and there are attempts left. Otherwise the card is Blocked.
- The next attempt continues from the code of the last one and gets the reviewer's findings.
  If that code no longer fits the main branch, it gets the findings only.
- The last attempt uses the stronger model `escalated`, if you have set one.
- These do not count as an attempt: a main branch that fails its own checks, a used-up Codex
  plan, and the first `freeContinuations` times that the time runs out.
- Changing the text of a card starts the count again, from a clean copy. Adding or changing a
  `## Hint` section also starts the count again, but keeps the code.

## The fast lane

A card may bring its own [finished code](CARDS.md#the-fast-lane-finished-code). Then Builder
skips the implementer and starts with the checks.

## Slow checks after the review

Without other settings, all checks run before the review. When they take long, that time is lost
each time the reviewer wants a change. Mark a slow check with `"afterReview": true` in the
`gates` of your `config.json`:

```json
"gates": [
  { "name": "quick", "command": "YOUR_QUICK_COMMAND", "arguments": [] },
  { "name": "tests", "command": "YOUR_TEST_COMMAND", "arguments": [], "afterReview": true }
]
```

1. The checks without the mark run first. Keep at least one that builds the project, so that
   nobody reviews code that does not build.
2. Then come the pictures and the review. The reviewer is told which checks still have to run.
3. When the reviewer approves, the slow checks run. Only when they pass is there a pull request.
4. When a slow check fails, the errors go back to the implementer. The quick checks run again, the
   reviewer judges the repair, and then the slow checks run again.

Nothing is merged without all checks. The first round on the main branch also runs all of them.

## Checks that are not repeated

Before a card starts, Builder checks the main branch, so that a card is never blamed for an
old mistake. After a merge, the main branch is usually exactly the version that Builder has
just tested. This is off at first: every card starts with a round of checks. Set
`workflow.testedVersionHours` to 24, for example, to skip it. Builder remembers the fingerprint of all files (the Git tree) of every version
that passed, in `tested-versions.txt` in the folder with the runs. It skips the first round of
checks when the fingerprint is the same and not older than that. One changed file, by
anybody, gives another fingerprint, and then all checks run.

A project with pictures or a quick compile needs `speedCheck.prepare` in its `config.json` for
this: the steps that make a new copy ready without running the checks. Without them, Builder
always checks.

## Bundles

Testing often takes longer than writing. Bundles are off at first. With `workflow.cardsPerBundle` set to 3, up to three
cards share one round of checks, pictures and review, and one pull request that closes them all.

- Only cards with [finished code](CARDS.md#the-fast-lane-finished-code) can share a run. The
  next cards in the queue join when their code fits on top of the first one. A card may join
  when its prerequisites are done or in the same bundle.
- The speed limit of the first card counts for the whole bundle.
- When a check fails, before or after the review, or the reviewer finds something, the bundle is split. The first card goes
  on alone in the same run. The others go back to their place, and each of them runs alone
  next time. So one bad card never takes the others down.
- The price: one pull request holds more than one change, so undoing only one takes more work.
- It only saves time when most bundles pass. A bundle that is split has done its checks for
  nothing. In one project one of three bundles passed: it saved 17 minutes, and the two others
  lost 28. Leave bundles off when your cards often need a second round.

## Writing ahead

The model writes on a server, while the checks need your computer. With `workflow.writeAhead` set
to `true`, Builder does both at once: while it builds and tests one card, a second process writes
the next one in a private copy of its own. Checks, pictures, review and merge stay one at a time.

- The next card must be ready to start and must have a `## Files` list. It may not share a code
  file with the card that is being built. Markdown and JSON files do not count, because nearly
  every card adds a line to them. A file with a note such as `(one line)` behind it does not
  count either.
- The draft changes nothing on GitHub, and it is not an attempt. The next run of that card takes
  it over, puts it on top of the new main branch, and starts with the checks.
- When both cards changed the same place, the implementer gets the files with the marks of Git.
  When the draft does not fit at all, the card is written again.
- With `workflow.draftsAtOnce` set to 3, up to three cards are written at the same time. None of
  them shares a code file with another one.
- Builder waits for the drafts before it stops. What they printed is in `runs/draft.log`,
  `runs/draft-2.log` and so on.

## What the reviewer sees

The card, your rules, the change and the output of the checks that have run. After a repair for a
slow check it also sees what changed since its approval. It does not see what the
implementer said. A finding marked blocker, high or medium sends the card back. A low one
does not.

The reviewer is the same model in a separate call, or a Claude model when you set
`model.reviewer`. See [SETTINGS.md](SETTINGS.md#optional-a-reviewer-from-another-company).

## A used-up Codex plan

The card goes back to the queue. Builder waits until the limit ends, at most six hours at a
time. Delete `usage-limit-until.txt` in the folder with the runs to start again sooner.

## Too many calls to GitHub

GitHub allows a number of calls per hour and refuses short bursts. Builder then waits a minute
and asks again, up to five times. Change `workflow.githubWaitSeconds` for another waiting time.

GitHub gives every question a price and allows 5000 points per hour. The ready-made command
`gh project item-list` costs about 100 points for every 100 cards, because it fetches every field.
Builder asks for the board in one question of its own that costs 1 point per 100 cards. Use a
question like it in your own scripts too (`Read-Board` in `run.ps1`): all programs that use your
account share the 5000 points.

## What Builder changes in your own copy

At every start it brings your main branch up to date and deletes the local branches of its
own finished runs. It never touches uncommitted changes, commits that the main branch does
not have, or branches it did not make. It does not start while you have uncommitted changes.

## Limits

- Only one Builder per project should run. On one computer it makes sure of that itself.
  Two computers with the same board can take the same card.
- It runs on Windows only.

## Where to look

Each run has a folder in `runs`. The most useful files are `error.log`, and in each
`iteration-*` folder the output of the checks, `implementer-prompt.md` and `review.json`.
The result of the slow checks is in `validation-after-review.json`.
