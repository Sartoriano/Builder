# Safety

## What Builder does on your computer

- **It runs AI-written code.** The model itself works in the Codex sandbox. But your checks
  run outside it, with your own rights, and they run the code that the model just wrote.
  Use Builder only on a computer and for projects where you accept that. A separate
  Windows account or a virtual machine is safer.
- **It uses your GitHub login.** It makes branches, pull requests and comments, and changes
  the board. With `-AutoMerge` it also merges.
- **It follows the text of cards.** Whoever can write a card can steer the model.

## Rules for a safe setup

1. Approve only cards that you have read. In a public repository anyone can open an issue,
   and its author can still change the text after you approved it. So copy the idea into a
   card of your own instead of approving a stranger's issue.
2. List the files that judge the work under `protectedPaths`: your test script, the
   checks, and `.builder/config.json`. Builder puts them back if the model changes them.
3. Keep passwords and keys out of the project folder. Builder refuses to hand in a few
   well-known secret files, such as `.env`, but that is only a safety net.
4. Builder never updates itself. Read the changes before you run `git pull` in its folder. See [the setup guide](docs/SETUP.md#6-let-it-start-by-itself).

## Reporting a problem

Please do not open a public issue for a security problem. Use **Security > Report a
vulnerability** on the GitHub page of this repository.
