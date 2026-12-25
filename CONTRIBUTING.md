# Helping with Builder

Thank you for looking at this. Bug reports, ideas and pull requests are welcome.

## Before you start

For a small fix, just open a pull request. For anything larger, open an issue first, so
that we agree on the idea before you spend time on it.

## Making a pull request

1. Press **Fork** on the GitHub page and clone your fork.
2. Make a branch, change something, and run the tests.
3. Push the branch to your fork and open a pull request against `main`.

## Work on Builder while it runs

If a Windows task uses your copy of Builder, do not change files in that folder. The task
would run your half-finished work. Use a second working folder:

```powershell
git worktree add -b my-change C:\code\Builder-change
```

## Tests

```text
pwsh -File tests/Test-Builder.ps1
pwsh -File tests/Test-Builder.ps1 -Only hint
```

The tests run Builder from start to end with stand-ins for GitHub and Codex. They need no
account, no network and no AI model, and take one to two minutes. GitHub runs them for
every pull request.

A change in what Builder does needs a test that fails without it.

## Style

- One script, no modules, nothing to install. Please keep it so.
- Builder must stay general. Whatever belongs to one kind of project goes into that
  project's `.builder/config.json`.
- Every function has a short comment that says what it is for. Inside, comments say why, not what.
- Update the documents in the same pull request.

## What happens to your pull request

The tests must pass, and the owner reads and merges it. When it is your first pull request,
the tests start only after the owner has approved them. By contributing you agree that
your work falls under the [MIT licence](LICENSE).
