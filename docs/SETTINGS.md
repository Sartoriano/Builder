# All settings

There are two files. One belongs to Builder and one to your project.

## Builder: `config/settings.json`

These values are for this computer. To use your own, write only the values that differ in
`builder-settings.json` in your data folder (`-DataFolder`). Without a data folder, use
`config/settings.local.json`, which Git ignores:

```json
{
  "model": { "reasoningEffort": "high" },
  "workflow": { "cardsPerLaunch": 1 }
}
```

| Setting | Meaning |
|---|---|
| `model.preferred` | The model for every card. If it is not available, the card fails; Builder never takes another one by itself. |
| `model.reasoningEffort` | How long the model thinks. |
| `model.escalated` | The model for the last attempt at a card. Empty: the same model. |
| `model.cardModels` | Models that a card may ask for with a `Model:` line. |
| `model.reviewer` | Optional. A Claude model that reviews instead, such as `claude-haiku-5-5`. Empty: the model that writes also reviews, in a separate call. |
| `model.reviewerEffort` | How long the Claude reviewer thinks. |
| `workflow.maxIterations` | Rounds of writing and reviewing in one attempt. |
| `workflow.maxRepairs` | How often errors of the checks before the review go back in one round. |
| `workflow.maxAttempts` | Maximum attempts per card text. Builder retries failed attempts automatically with `-AutoMerge`. |
| `workflow.batchMinutes` | After this many minutes no new step starts. The next start continues the work. |
| `workflow.freeContinuations` | How often running out of time does not count as an attempt. |
| `workflow.cardsPerLaunch` | Cards per start with `-Once`. |
| `workflow.cardsPerBundle` | How many cards with finished code may share one run. 1 means: every card has a run of its own. See [HOW-IT-WORKS.md](HOW-IT-WORKS.md#bundles). |
| `workflow.writeAhead` | `true`: while one card is tested, a second process writes the next card. Off at first. See [HOW-IT-WORKS.md](HOW-IT-WORKS.md#writing-ahead). |
| `workflow.draftsAtOnce` | How many cards are written ahead at the same time. Needs `writeAhead`. Each one uses the limit of the model. |
| `workflow.testedVersionHours` | For how many hours a passed test of exactly the same files counts, so that the first round of checks is skipped. 0 means: always check. See [HOW-IT-WORKS.md](HOW-IT-WORKS.md#checks-that-are-not-repeated). |
| `workflow.minutesNeededPerCard` | Another card is taken only when this much time is left. |
| `workflow.minutesToFinish` | When all checks pass near the end of `batchMinutes`, the run gets this much time for the pictures and the review, and once more for the slow checks after the review. Once each for each start. |
| `workflow.speedCheckMinutes` | Time that must be left to measure the speed again. |
| `workflow.implementerTimeoutSeconds` | Limit for one writing pass. |
| `workflow.gateTimeoutSeconds` | Limit for one check. |
| `workflow.githubWaitSeconds` | Wait before asking again when GitHub gets too many calls. Default 60. |
| `workflow.pollIntervalSeconds` | How often Builder looks at the board without `-Once`. |
| `storage.logs`, `storage.worktrees` | Where runs and private copies are kept, inside the data folder. A full path works too. |

### Optional: a reviewer from another company

A model easily overlooks its own kind of mistakes. With `model.reviewer`, Claude judges the
code that the other model wrote. It needs the
[Claude Code CLI](https://code.claude.com/docs/en/setup), logged in once with `claude`:

```json
{ "model": { "reviewer": "claude-haiku-5-5" } }
```

- The calls count against the limits of your Claude plan. When the variable
  `ANTHROPIC_API_KEY` is set, they are paid per use instead.
- The reviewer gets the card, the change, the results of the checks and the pictures. It has no
  tools, so it cannot open other files or change anything.
- When Claude gives no answer, for example because your limit is used up, the normal model
  reviews. `reviewer-claude-error.log` in the folder of the run says why.

## Your project: `.builder/config.json`

`New-Board.ps1` makes this file. Commit it to your project.

| Setting | Meaning |
|---|---|
| `repository` | Owner, name, remote, main branch and the prefix of new branches. |
| `repository.solution` | Optional. A file that must exist, such as `App.sln`. |
| `githubProject` | The board, its status field, and three of its options. `Backlog` and `Done` have fixed names. |
| `taskPolicy.requireAcceptanceChecklist` | Skip cards without open acceptance criteria. |
| `context.files` | Files that the implementer and the reviewer always get, such as your coding rules. |
| `context.maxFileBytes`, `maxDiffBytes` | Limits for what is sent to the model. |
| `gates` | Your checks, in order. Exit code 0 means passed. All of them run every time. Give a slow check `"afterReview": true`: it then runs once the reviewer has approved the work, and before anything is merged. If it fails, the reviewer sees the repair again. See [HOW-IT-WORKS.md](HOW-IT-WORKS.md#slow-checks-after-the-review). |
| `protectedPaths` | Files that the implementer may not change. |
| `implementerRules` | Extra lines for the implementer, such as `"Never edit generated files."` |
| `lineEndingNoise` | Files that your tools rewrite with other line endings only, such as `"*.import"`. Builder puts them back. |

### Optional: a fast compile for C#

The Codex sandbox often cannot run `dotnet build`. With this setting Builder prepares a
script that calls only the compiler, so that the model finds its own mistakes in seconds.
The folder must be ignored by Git, and there must be exactly one `.csproj` in the root.

```json
"quickCompile": { "directory": "obj/compile" }
```

### Optional: pictures and speed

For cards with `## Visual check`, Builder runs this command before and after the change
and gives the pictures to the reviewer:

```json
"capture": { "command": "pwsh", "arguments": ["-File", "scripts/pictures.ps1"], "outputDirectory": "out/pictures" }
```

The command writes PNG files. It may also write `views.json`, with the time for each view:

```json
{ "views": [ { "name": "start", "gpuMs": 12.4 } ] }
```

With `speedCheck`, Builder measures the old and the new version again, in turns, when a
view looks slower than `milliseconds`, or slower than the card allows ("0.5 ms slower").
`prepare` builds the copy of the old version. When the same version gives very different
times, both are measured a third time and the middle value counts.

```json
"speedCheck": { "milliseconds": 1.0, "prepare": [ { "command": "pwsh", "arguments": ["-File", "scripts/build.ps1"] } ] }
```

With many views, measuring all of them again takes minutes. Give `viewsVariable` the name of an
environment variable, and Builder sets it to the names of the views that it needs, separated by
commas. Your picture command must then make only those. Builder asks for every view that may be
slower, and three ordinary ones as a control. It still measures all views when many look slower,
when most look faster, or when the average is above 90% of `maxAverageMilliseconds`.

```json
"speedCheck": { "milliseconds": 1.0, "viewsVariable": "PICTURE_VIEWS" }
```

`maxAverageMilliseconds` is a limit for the program as a whole. Many cards that each cost a
little can make it slow. When the average of all views is over this limit, Builder sends back
every change that adds cost, whatever the reviewer says.

```json
"speedCheck": { "milliseconds": 1.0, "maxAverageMilliseconds": 20 }
```

Run nothing heavy on the computer while Builder measures.
