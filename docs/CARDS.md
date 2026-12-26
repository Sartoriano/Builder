# Writing cards

You can write cards yourself, or [tell an assistant what you want](ASSISTANT.md#from-a-wish-to-a-card)
and let it write them. This page is for both.

A card is a GitHub issue on your board. The better the card, the fewer attempts it takes.
This is a complete example:

```markdown
## Goal

The order list shows the newest order first.

## Files

- src/Orders/OrderList.cs
- tests/OrderListTests.cs

## Facts

- Orders have a `CreatedUtc` field. `Id` is random, so do not sort by it.

## Steps

1. Sort in `OrderList.Load` by `CreatedUtc`, newest first.
2. Add the test `Newest_order_comes_first`.

## Acceptance criteria

- [ ] The newest order is first in the list.
- [ ] `Newest_order_comes_first` passes.

## Do not

- Do not change the database.

## Prerequisites

- #12
```

## What Builder reads

| Part | Meaning |
|---|---|
| `## Acceptance criteria` | Required. At least one open checkbox. The reviewer goes through them one by one. |
| `## Visual check` | The reviewer also gets pictures from before and after, if your project can make them. |
| `## Human check` | For you. It never stops the card. |
| `## Prerequisites` | Use one line per prerequisite, like `- #12`. To be eligible for `-ReleasePlanned`, a Backlog card needs the `agent-planned` label and at least one prerequisite. Every prerequisite must be closed and marked Done. Approve a card with no prerequisites yourself. |
| `## Hint` | Help for the next attempt. Adding it keeps the work so far and gives new attempts. |
| `## Finished code` | Code that is ready, in `diff` blocks. See below. |
| `Priority: 40` | The order. Lower goes first. If your cards have a GitHub issue field called Priority, Builder uses that field instead. |
| `Model: some-model` | Another model for this card. It must be listed under `cardModels` in the settings. |

## The fast lane: finished code

Has someone already written and tried the code? Put the output of `git diff` in the card:

````markdown
## Finished code

```diff
diff --git a/value.txt b/value.txt
...
```
````

Builder applies it and goes straight to the checks and the review. No model has to type the
code again. When a check fails or the reviewer finds something, the implementer takes over.
The same happens when the files have changed so much that the code does not fit any more.

Several cards with finished code can share one round of checks. See
[HOW-IT-WORKS.md](HOW-IT-WORKS.md#bundles).

Finished code is always reviewed by the normal model, also when `model.reviewer` is set: the
one who judges must not be the one who wrote it.

## What works well

- **Small cards.** One change with a clear end. Split large ones.
- **Facts instead of puzzles.** Name the files, the functions and the numbers. If you had to
  find something out, write it down.
- **Criteria that can be proved** by your checks, by the change itself or by a picture. The
  implementer cannot start your program.
- **Say what must stay the same** under `## Do not`.

If a card is Blocked, read the last comment on it. Changing the text of the card gives it
new attempts from a clean start. A `## Hint` keeps the work.
