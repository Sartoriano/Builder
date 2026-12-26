# Setup guide

This takes about 20 minutes. The commands are for PowerShell 7. The example project is in
`C:\code\my-app`, and Builder goes to `C:\code\Builder`.

## 1. Install the tools

| Tool | Install | Check |
|---|---|---|
| PowerShell 7 | `winget install Microsoft.PowerShell` | `pwsh --version` |
| Git | `winget install Git.Git` | `git --version` |
| GitHub CLI | `winget install GitHub.cli` | `gh --version` |
| Codex CLI | See [the Codex page](https://developers.openai.com/codex/cli) | `codex --version` |

Open a new terminal after installing.

## 2. Log in

```powershell
gh auth login
gh auth refresh --scopes project
codex login
```

The second line gives the GitHub CLI access to boards. Without it, Builder cannot read the
queue.

## 3. Get Builder

```powershell
git clone https://github.com/Sartoriano/Builder C:\code\Builder
```

## 4. Prepare your project

Your project must be on GitHub, with at least one commit.

**Rules for the model.** Make a file `AGENTS.md` in your project with what everyone who
writes code there must know. Ten lines are enough to start.

**The board.** This command makes a private board, the label `agent-planned` and the file
`.builder\config.json`. Without `-Yes` it only shows what it would do:

```powershell
cd C:\code\Builder
pwsh -File New-Board.ps1 -ProjectRoot C:\code\my-app
pwsh -File New-Board.ps1 -ProjectRoot C:\code\my-app -Yes
```

The board has a field **Agent queue**. This field, and not the **Status** field that GitHub
adds by itself, tells Builder what to do:

| Agent queue | Meaning |
|---|---|
| Backlog | Not yet. Builder leaves it alone, unless you use `-ReleasePlanned`. |
| Approved | Builder may start it. |
| In progress | Builder is working on it or has opened a pull request for you to merge. |
| Blocked | The run needs your attention. Read the latest comment on the issue. |
| Done | Merged. |

To see the queue as columns, open the board on GitHub, choose **New view**, then **Board**,
and set **Column by** to **Agent queue**.

**Your checks.** Open `.builder\config.json` and replace `YOUR_TEST_COMMAND`. For example:

```json
{ "name": "tests", "command": "npm.cmd", "arguments": ["test"] }
```

```json
{ "name": "tests", "command": "dotnet", "arguments": ["test", "--nologo"] }
```

Add your test files or test script to `protectedPaths` if the model must not change them.
Then commit both files and push them. All other settings are in [Settings](SETTINGS.md).

**Check the setup:**

```powershell
pwsh -File run.ps1 -ProjectRoot C:\code\my-app -CheckOnly
```

It ends with `Builder setup check passed.`, or says what is wrong.
This confirms the configured check commands are available. During a card run, Builder
[checks the base branch or reuses a recent pass](HOW-IT-WORKS.md#checks-that-are-not-repeated).

## 5. Your first card

1. Make an issue in your repository, with [the card guide](CARDS.md) next to it. Start with
   something small. Or let [an assistant](ASSISTANT.md) do steps 1 to 3 for you.
2. Add it to the board: on the page of the issue, under **Projects**.
3. Set **Agent queue** to **Approved**.
4. Start Builder:

```powershell
pwsh -File run.ps1 -ProjectRoot C:\code\my-app -Once
```

A small card takes a few minutes. Then there is a pull request for you to look at. Read it
carefully. If you merge it yourself, set **Agent queue** to **Done** on the issue. If the
pull request covers several cards, mark each one Done. A card can count as a prerequisite
only once its issue is closed and its queue status is Done.

When you trust the results, add `-AutoMerge` to let Builder merge the pull request and
mark the cards Done.

## 6. Let it start by itself

Only do this when you have read [Safety](../SECURITY.md).

**Your copy of Builder changes only when you update it.** Builder never updates itself. So
nothing that others change on GitHub reaches your computer until you run `git pull`. Do
not try out changes to Builder in the folder that the Windows task uses. Make them in
[a second working folder](../CONTRIBUTING.md#work-on-builder-while-it-runs).

**Use a separate copy of your project.** Builder waits as long as a copy has uncommitted
changes. So give it one in which you do not work:

```powershell
git clone https://github.com/YOU/my-app C:\code\my-app-builder
```

**Keep your own things apart from Builder.** Make a folder for the runs and the private
copies of this project. Then the Builder folder holds nothing of yours, and you can work
on several projects with one Builder:

```powershell
New-Item -ItemType Directory C:\code\my-app-cards
```

**Add a Windows task** that starts Builder every five minutes. Only one runs at a time.
The window stays hidden, and the output goes to a file:

```powershell
$command = "& 'C:\code\Builder\run.ps1' -ProjectRoot 'C:\code\my-app-builder' -DataFolder 'C:\code\my-app-cards' -Once -AutoMerge -ReleasePlanned *> 'C:\code\my-app-cards\last-start.log'"
$action = New-ScheduledTaskAction -Execute (Get-Command pwsh).Source -Argument "-NoProfile -NonInteractive -WindowStyle Hidden -Command `"$command`""
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 5)
$settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 1)
Register-ScheduledTask -TaskName 'Builder my-app' -Action $action -Trigger $trigger -Settings $settings
```

To stop it: `Disable-ScheduledTask -TaskName 'Builder my-app'`.

**Update** when you want to. Read what changed first:

```powershell
git -C C:\code\Builder fetch
git -C C:\code\Builder log -p HEAD..origin/main
git -C C:\code\Builder pull --ff-only
```

Somebody should also keep an eye on the cards. An assistant can do that for you:
[The assistant that looks after the cards](ASSISTANT.md).

## When something is wrong

| What you see | What to do |
|---|---|
| `Required command was not found` | Install the tool, then open a new terminal. |
| `does not have the configured status field` | The field on the board has another name than `statusField` in `.builder\config.json`. |
| `Git remote ... points to` | The owner or name in `.builder\config.json` is wrong. |
| `Skipping #12` | The card has no open checkbox under `## Acceptance criteria`. |
| `has local changes` | Commit or put aside your changes, or use a separate copy. |
| `failed its own checks` | Your main branch is broken. Repair it; the card did nothing wrong. |
| `No approved actionable issue is waiting` | No card is Approved. Did you change **Status** instead of **Agent queue**? |
| `push declined due to email privacy restrictions` | GitHub protects your email address. In your project, use the private one from **Settings > Emails**: `git config user.email "ID+NAME@users.noreply.github.com"`. |
| Anything else | Look at `error.log` in the newest folder under `runs`. |
