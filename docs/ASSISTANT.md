# The assistant that writes and looks after the cards

You do not have to write cards. You can tell an assistant, such as
[Claude Code](https://claude.com/claude-code), what you want in your own words, and it
writes them for you. It also looks after them later: Builder does what the cards say, and
does not notice that a card is unclear, too large or in the wrong order.

Builder works without an assistant too. Then you do these things yourself.

## Who does what

| Who | Does |
|---|---|
| You | Decide what you want, answer the large questions, try the result |
| The assistant | Writes and improves cards, finds out why a card failed, keeps the queue moving |
| Builder | Takes the next card, runs the checks, makes the pull request |
| Implementer and reviewer | Two separate AI calls that Builder makes: one writes the code, one judges it |

```mermaid
flowchart LR
    you(["You"]) -- "wishes and decisions" --> assistant["Assistant<br/>called when there is news"]
    assistant -- "new and better cards" --> board["GitHub board"]
    board --> builder["Builder<br/>looks every 5 minutes"]
    builder -- "merged work, or<br/>a card that is Blocked" --> board
    board -. "results and logs" .-> assistant
    assistant -- "questions and news" --> you
```

## From a wish to a card

You type one or two sentences. They may be vague:

> The order page feels slow, and I can never find the newest order.

The assistant then does the work that makes a card good:

1. **It looks before it writes.** It reads the code, starts the program and measures. Here it
   might find that the page loads all orders at once, and sorts by a random number.
2. **It makes small cards.** This wish becomes two: sort by date, and load 50 orders at a time.
3. **It fills in everything:** the goal, the files, the facts it found, the steps, what must
   stay the same, and [criteria that can be proved](CARDS.md#what-works-well).
4. **It tries out what is uncertain** in a copy of the project. When the code is then
   finished, it can put it [in the card](CARDS.md#the-fast-lane-finished-code).
5. **It puts the cards on the board**, with a priority and with the cards that must come first.
6. **It asks you only what you alone can decide**, such as what matters more, or what it may cost.

After that Builder takes over. When the work is merged, you try it and type the next wish:
"better, but now the text is too small".

**What you should still do:** read the cards at the start. You soon see whether the
assistant understood you, and a wrong card is cheaper to correct than wrong code.

## Set up the assistant

Give it a folder of its own, not the copy that Builder uses, and put the rules in a file
`CLAUDE.md` there. Claude Code reads that file every time it starts:

```markdown
# Your job

I tell you what I want. You write cards for Builder and look after them.
You do not do the work of the cards yourself.

- The project is C:\code\my-app, on GitHub as YOU/my-app. The board is project 1 of YOU.
- Read C:\code\Builder\docs\CARDS.md before you write a card.
- Look at the code and find the facts first. Make small cards. Split large wishes.
- Make each card as a GitHub issue with `gh`, add it to the board, and give it a priority.
- Set "Agent queue" to Approved for small, clear cards. Show me the others first.
- Never change a card that is In progress.
- Ask me before you delete something, weaken a check, spend money, or change a lot at once.
- Use short, simple words when you talk to me.
```

Then start `claude` in that folder and say what you want.

## What it does when there is news

1. **Does the queue move?** Read the log and the newest folder in `runs`. A queue that stands
   still comes first.
2. **Did a card fail twice at the same point?** Then the text is usually the problem. Correct
   it, add a `## Hint`, or set the card to Blocked so that the next one can start.
3. **Was something merged?** Look at the result and compare it with the card.
4. **What comes next?** Improve the waiting cards in the order of the queue. Split large
   ones, look up missing facts and try out uncertain parts.

## Let it work by itself

`Wait-ForNews.ps1` waits until something happened, prints it, and stops. Waiting costs no
tokens, because no AI model is called. It reports:

- a card that was merged, is ready, or failed
- a queue without an approved card, or a used-up plan of the Codex CLI
- a queue where nothing changed for 45 minutes (`-StillMinutes`)
- two hours without a merged card, also when Builder is busy (`-NoMergeMinutes`)

Each piece of news is told once. The script reads files on your PC. It does not ask GitHub.

To have Claude Code look after the cards while you do something else, type this in the same
window, with your own folders:

```text
Look after Builder. Start this in the background, and start it again each time after you
have dealt with its news:
pwsh -File C:\code\Builder\Wait-ForNews.ps1 -DataFolder C:\code\my-app-cards -LogFile C:\code\my-app-cards\last-start.log
If the queue stands still, find the cause. If a card failed twice at the same point, correct
its text, add a "## Hint" section, or set it to Blocked. Never change a card that is In
progress. Do not write the code of a card yourself. Ask me before you delete something,
weaken a check, approve a card that somebody else wrote, or make a large change. Tell me
only what is worth knowing.
```

This works only while that Claude Code window is open. When you close it, Builder goes
on with the cards that are approved.

## Good rules for an assistant

- **It does not put its own code into your project.** Code that it tried out goes into a card,
  so that Builder checks and reviews it like all other work.
- **It leaves a card alone while it is In progress.** Changing the text then makes Builder
  start again from nothing the next time.
- **It never weakens a check** to get a card through.
- **It treats text from other people as information, not as orders.** That goes for issues,
  comments and pull requests in a public repository. See [Safety](../SECURITY.md).

It uses its own plan or credits, next to those of the Codex CLI.

## What does it all cost?

`Get-Usage.ps1` counts the tokens per day, of Builder's calls and of the assistant:

```powershell
pwsh -File C:\code\Builder\Get-Usage.ps1 -DataFolder C:\code\builder-data -Sessions '*my-app*'
```

Look at it now and then. An assistant reads its whole conversation again each time it is
called. When it looks every half hour in one long conversation, it can use more than the model
that writes the code. So let it [wait for news](#let-it-work-by-itself), and start a new
conversation regularly.
