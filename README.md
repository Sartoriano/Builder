# Builder

Builder turns cards on a GitHub board into tested pull requests, on your own Windows PC.

**[Set up Builder](docs/SETUP.md)** · **[See a completed run](#see-it-work)**

```mermaid
flowchart LR
    card["<b>1. Card</b><br/>Written by you<br/>or your assistant"] --> code["<b>2. Implementer</b><br/>An AI model<br/>writes the code"]
    code --> checks["<b>3. Checks</b><br/>Your own tests<br/>must pass"]
    checks --> review["<b>4. Reviewer</b><br/>A second AI call<br/>judges the work"]
    review --> done["<b>5. Pull request</b><br/>Merged by you<br/>or by Builder"]
    checks -. "errors" .-> code
    review -. "findings" .-> code
    code -. "no automatic retry" .-> blocked["<b>Blocked</b><br/>The card needs you"]

    classDef person fill:#e8e4f8,stroke:#6b5bb5,color:#222
    classDef ai fill:#e1effc,stroke:#2b6cb0,color:#222
    classDef test fill:#fdf3d6,stroke:#b7791f,color:#222
    classDef good fill:#e3f5e9,stroke:#287a47,color:#222
    classDef bad fill:#fde8df,stroke:#c05621,color:#222
    class card person
    class code,review ai
    class checks test
    class done good
    class blocked bad
```

## See it work

In [Neon Pong](https://github.com/Sartoriano/Pong), Builder took a card asking for new colours
every five returns, ran six tests, passed a separate AI review, and merged the change as PR #5.

![Animated recap of the Neon Pong run: Builder picks up card #1, six tests pass, the AI reviewer approves the change, and PR #5 merges.](docs/builder-demo.gif)

[Read the original card](https://github.com/Sartoriano/Pong/issues/1) ·
[See the merged code](https://github.com/Sartoriano/Pong/commit/de209014ad5c7a18b99d4b1000871ab91a47d683)

## How it works

A card says what should change. Builder makes a private copy of your project, lets an AI model write the
code, runs your own checks, and asks a second AI call, if you like from another company, to review the result. Only work that
passes both becomes a pull request. If you want, Builder also merges it.

It is one PowerShell script. It uses the [Codex CLI](https://developers.openai.com/codex/cli)
for the AI work and the [GitHub CLI](https://cli.github.com) for the board.

## What happens to a card

1. Builder takes the approved card with the lowest priority number.
2. It checks that your main branch passes its own checks.
3. The implementer writes the code. If a check fails, the error text goes straight back.
4. A separate reviewer compares the change with the acceptance criteria of the card.
5. Slow checks can wait until the review is good, so no time is lost on code that still changes.
   See [slow checks](docs/HOW-IT-WORKS.md#slow-checks-after-the-review).
6. If the checks and review pass, Builder opens a pull request. After a failed attempt,
   Builder retries only with `-AutoMerge` and attempts left. Otherwise it marks the card Blocked.

[How it works](docs/HOW-IT-WORKS.md) shows every step, with attempts and time limits.

## Two ways to get cards

**You say what you want, and an assistant writes the card.** You type a wish in your own
words, such as "the start page is too slow" or "the fire does not look real". An assistant
such as Claude Code looks at your project, finds the files and the facts, and fills in the
whole card: goal, steps, how to prove it, priority. It also corrects cards that fail and
keeps the queue moving. You answer its questions and try the result. This is how Builder is
used every day by the person who made it.
[How to set up the assistant](docs/ASSISTANT.md)

**You write the cards yourself.** Builder needs no assistant. This works well when you know
the code and like to decide the details. [How to write a card](docs/CARDS.md)

You can mix the two. Builder does not see who wrote a card.

## Is it for you?

It works well when your project has automatic checks that run with one command. Without
them, nothing stops wrong code except the reviewer.

You need Windows, [PowerShell 7](https://aka.ms/powershell), Git, the GitHub CLI, and the
Codex CLI with an account. The AI calls use the plan or the credits of that account.

**Read [Safety](SECURITY.md) first.** Builder runs AI-written code on your computer.

## Start

1. Follow [the setup guide](docs/SETUP.md).
2. Get your first card: [tell an assistant what you want](docs/ASSISTANT.md), or [write it yourself](docs/CARDS.md).
3. Let Builder do one card: `pwsh -File run.ps1 -ProjectRoot C:\code\my-app -Once`

| Option | What it does |
|---|---|
| `-DataFolder` | A folder of your own for the runs, the private copies and `builder-settings.json`. Without it they are kept in the Builder folder. |
| `-CheckOnly` | Checks the setup, including whether the test commands are available. Stops before running the tests or taking a card. |
| `-Once` | Does a few waiting cards (`cardsPerLaunch`), one after another, and stops. |
| `-AutoMerge` | Merges work that passed the checks and the review. |
| `-ReleasePlanned` | When no approved card is ready, approves the next eligible Backlog card with the `agent-planned` label and at least one prerequisite. Every prerequisite must be closed and marked Done. |

Without `-Once`, Builder keeps watching the board until its time is over
(`batchMinutes`) or you press Ctrl+C.

## More

- [Setup guide](docs/SETUP.md)
- [How many tokens it uses](docs/ASSISTANT.md#what-does-it-all-cost)
- [Writing cards](docs/CARDS.md)
- [An assistant that writes and looks after the cards](docs/ASSISTANT.md)
- [All settings](docs/SETTINGS.md)
- [How it works](docs/HOW-IT-WORKS.md)
- [Helping with Builder](CONTRIBUTING.md)

Licence: [MIT](LICENSE).
