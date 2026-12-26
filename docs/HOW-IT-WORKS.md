# How it works

```mermaid
flowchart TD
    board["GitHub board<br/>card is Approved"] --> claim["Card is set to In progress.<br/>New private copy of your main branch, plus<br/>the work of an earlier attempt if there is one"]
    claim --> base{"Does the main branch<br/>pass its own checks?<br/>(two tries)"}
    base -- no --> pause["Card back to Approved.<br/>Wait until the branch changes,<br/>at most 20 minutes"]
    base -- yes --> code["The implementer writes the code<br/>in the Codex sandbox"]
    code --> gate{"Do your checks pass?"}
    gate -- "no: all errors go back" --> code
    gate -- yes --> review{"Does a separate<br/>reviewer approve?<br/>Read-only"}
    gate -- "no repairs left" --> rounds{"Rounds left?"}
    review -- "changes wanted" --> rounds
    rounds -- yes --> code
    review -- yes --> pr["Pull request"]
    pr -- "with -AutoMerge" --> done["Merged. Card is Done"]
    pr -- "without" --> person["You review and merge"]
    rounds -- no --> attempts{"Attempts left?"}
    attempts -- "yes: Approved again" --> board
    attempts -- no --> blocked["Card is Blocked.<br/>Change its text for new attempts"]

    classDef good fill:#e3f5e9,stroke:#287a47,color:#222
    classDef bad fill:#fde8df,stroke:#c05621,color:#222
    class done,person good
    class blocked,pause bad
```

## Attempts

- An attempt has up to `maxIterations` rounds. In each round, errors of the checks go back up
  to `maxRepairs` times. That costs no review.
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

## What the reviewer sees

The card, your rules, the change and the output of the checks. It does not see what the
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
