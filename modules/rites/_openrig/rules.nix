# The Forgejo rules every seat reads (README "OpenRig", rules): appended to
# OpenRig's CULTURE-default.md by overlay.nix, which OpenRig merges as a
# managed block into every seat's CLAUDE.md or AGENTS.md, the kernel's
# included. Field notes from the trial (pilot #11) are folded in: title and
# description on the first AGit push only, explicit staging, `fj` for later
# edits, and two seat traps.
#
#   import ./rules.nix { inherit lib; } { host; account; integrationRef; }
{ lib }:
{
  host,
  account,
  integrationRef,
  # Whether rig-fj-login logs `fj` in (forgejo.cli).
  fjLogin ? true,
}:
let
  ref = integrationRef;
  # What `fj -H` takes: a host, or a URL in the VM test's stub.
  forgeName = lib.removePrefix "https://" (lib.removePrefix "http://" host);
  fjState =
    if fjLogin then "`fj` is already logged in as you" else "log `fj` in yourself if you need it";
in
''
  ## Forge: Forgejo, not GitHub

  - The forge is ${forgeName} (Forgejo). There is no GitHub here: never use `gh`. Use `git`, and `fj` (forgejo-cli) for the forge's API; ${fjState}.
  - You are `${account}`, a restricted account: you can read the repositories you were granted, and you can't push branches or fork. You open pull requests by AGit push (over SSH).
  - Open a pull request with ONE push that also sets its title and description; Forgejo reads `-o title=` and `-o description=` only when the push creates the pull request, and ignores them on later pushes:
    `git push origin HEAD:refs/for/${ref} -o topic=<topic> -o title="<title>" -o description="{base64}$(base64 -w0 < <file>)"`
    The `{base64}` form carries a multi-line description. Write it before the push: what changed and why, what you verified (the commands you ran and their results), and open questions.
  - Update an open pull request by pushing again with the SAME topic (another topic opens another pull request). Change its title or description afterwards with `fj pr edit <n> title "<title>"` and `fj pr edit <n> body "<text>"`; comment with `fj pr comment <n> --body-file <file>`; read it with `fj pr view <n>`, `fj pr view <n> comments` and `fj pr status <n>`.
  - The integration ref is `${ref}`: in every mission.yaml set `arrangement.source.integration_ref: ${ref}`.
  - Runs of your pull requests wait for the owner's approval: pending is not failed.
  - Stage explicit paths only (`git add <file>...`; never `git add -A`, `git add .` or `git commit -a`). Never commit OpenRig's managed blocks in CLAUDE.md or AGENTS.md, or its projection files (`.mcp.json`, `.claude/`, `.codex/`, `.openrig/`); the global git excludes hide most of them, so check `git status` and `git diff --cached` before each commit.
  - If a repository's checks need tools that aren't on your PATH, use its development shell (`nix develop`) rather than installing them.

  ## Seats

  - `claude auth status` can report `loggedIn: false` inside a seat although the seat's CLAUDE_CODE_OAUTH_TOKEN works. Ignore it; test with a real call instead.
  - Never type `exit` in a seat's pane, yours or another's: it ends the seat, and a seat that exits cleanly is not relaunched, even with keep_alive. Recovery: `rig launch <rig> <seat>`.
''
