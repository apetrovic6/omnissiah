# The Forgejo rules every seat reads (docs/manual.md "OpenRig", rules): appended to
# OpenRig's CULTURE-default.md by overlay.nix, which OpenRig merges as a
# managed block into every seat's CLAUDE.md or AGENTS.md, the kernel's
# included. Field notes from the trial (pilot #11) are folded in: title and
# description on the first AGit push only (the rig-pr-open helper does
# that push), explicit staging, `fj` for later edits, and two seat traps.
# The commands it names are the ones Claude Code's managed policy allows
# (guest.nix), written as they must be run to match.
#
#   import ./rules.nix { } { host; account; integrationRef; }
# The first line is the marker overlay.nix checks appears exactly once.
_:
{
  host,
  account,
  integrationRef,
  # Whether rig-fj-login logs `fj` in (forgejo.cli).
  fjLogin ? true,
}:
let
  ref = integrationRef;
  fjState =
    if fjLogin then
      "`fj` is logged in as you when this instance has a Forgejo token: check with `fj whoami`, and if it fails you have no forge API access, so say so rather than work around it"
    else
      "`fj` is not logged in here, so you have no forge API access";
in
''
  ## Forge: Forgejo, not GitHub

  - The forge is ${host} (Forgejo). There is no GitHub here: never use `gh`. Use `git`, the `rig-pr-*` commands below, and `fj` (forgejo-cli) for the forge's API; ${fjState}.
  - You are `${account}`, a restricted account: you can read the repositories you were granted, and you can't push branches or fork. You open pull requests by AGit push (over SSH), only through the commands below.
  - Run git, `rig-pr-*` and `fj` commands as bare commands from the checkout's root: no `cd <dir> &&`, no `git -C`, no `VAR=value` prefixes, no `$(…)`, pipes or `&&` chains. Those forms are not pre-approved and stop you at a permission prompt.
  - Open a pull request with ONE command, which also sets its title and description (Forgejo reads them only on the push that creates the pull request, and ignores them later). Write the description to a file first: what changed and why, what you verified (the commands you ran and their results), and open questions. Then:
    `rig-pr-open --topic <topic> --title "<title>" --description-file <file>`
    It pushes HEAD to `refs/for/${ref}` on origin; the topic is letters, digits, `.`, `_` and `-`.
  - Update an open pull request by committing on top (don't rewrite its history) and running `rig-pr-update --topic <topic>` with the SAME topic (another topic opens another pull request).
  - Change a pull request's title or description afterwards with `rig-pr-edit --pr <n> --title "<title>"` or `rig-pr-edit --pr <n> --description-file <file>`. Comment with `fj pr comment <n> --body-file <file>` (or the text as one quoted argument). Always give `fj` the text or a file: without it, it opens an editor and hangs. Read with `fj pr view <n>`, `fj pr view <n> comments` and `fj pr status <n>`.
  - The integration ref is `${ref}`: in every mission.yaml set `arrangement.source.integration_ref: ${ref}`.
  - Runs of your pull requests wait for the owner's approval: pending is not failed.
  - Stage explicit paths only (`git add <file>...`; never `git add -A`, `git add .` or `git commit -a`). Never commit OpenRig's managed blocks in CLAUDE.md or AGENTS.md, or its projection files (`.mcp.json`, `.claude/`, `.codex/`, `.openrig/`); the global git excludes hide most of them, so check `git status` and `git diff --cached` before each commit. Fetch with `git fetch origin`.
  - If a repository's checks need tools that aren't on your PATH, use its development shell (`nix develop`) rather than installing them. `typos` and `typos -w` work on the current directory.

  ## Seats

  - `claude auth status` can report `loggedIn: false` inside a seat although the seat's CLAUDE_CODE_OAUTH_TOKEN works. Ignore it; test with a real call instead.
  - Never type `exit` in a seat's pane, yours or another's: it ends the seat, and a seat that exits cleanly is not relaunched, even with keep_alive. Recovery: `rig launch <rig> <seat>`.
''
