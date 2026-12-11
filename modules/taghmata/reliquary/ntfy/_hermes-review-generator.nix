# Clan vars for Hermes' review approval notices (HOM-64, docs/manual.md "Hermes review loop"): a dedicated
# publish-only ntfy account, separate from `ntfy-access` (Alertmanager + phone), so neither rotation
# touches the other.
#
#   shared      `ntfy-hermes-review`: only the publisher token. Clan compares a shared generator's
#               definition across every machine of the flake (files' secret/deploy/neededFor, prompts,
#               dependencies, validation hash; owner/group/mode may differ), so it is the same
#               everywhere: ryza publishes with it, cerberus only needs it to derive the next one.
#   server      `ntfy-hermes-review-server` (cerberus only): the NTFY_AUTH_* lines for that token, a
#               bcrypt hash of a fresh password, and the ACL. ntfy-auth-compose joins them with
#               ntfy-access's at start (machines/cerberus/ntfy.nix).
#
# ACL: hermes-review may only write hermes-review-approvals; the phone account (apetrovic, from
# ntfy-access) may only read it. No wildcard, no read for the publisher.
#
# Generate (manjo): clan vars generate cerberus --generator ntfy-hermes-review-server
#   (generates the shared token first). Rotate: the same with --regenerate on both; deploy cerberus,
#   then ryza.
{ pkgs }:
{
  shared = {
    share = true;
    files.publisher-token = {
      secret = true;
      mode = "0400";
    };
    runtimeInputs = [
      pkgs.coreutils
      pkgs.ntfy-sh
    ];
    # ntfy validates provisioned tokens (tk_ + 29 chars); `token generate` mints one without storing it.
    script = ''
      ntfy token generate | tr -d '\n' > "$out/publisher-token"
    '';
  };

  server = {
    dependencies = [ "ntfy-hermes-review" ];
    files."server.env" = {
      secret = true;
      mode = "0400";
      restartUnits = [ "ntfy-sh.service" ];
    };
    runtimeInputs = [
      pkgs.coreutils
      pkgs.openssl
      (pkgs.python3.withPackages (ps: [ ps.bcrypt ]))
    ];
    # Same minting as ntfy-access (modules/taghmata/reliquary/ntfy/default.nix): hex password and a
    # bcrypt hash from Python (ntfy's own `user hash` is interactive).
    script = ''
      set -euo pipefail
      token="$(cat "$in/ntfy-hermes-review/publisher-token")"
      password="$(openssl rand -hex 24)"
      hash="$(python3 -c 'import bcrypt,sys; print(bcrypt.hashpw(sys.argv[1].encode(), bcrypt.gensalt(rounds=10)).decode())' "$password")"
      cat > "$out/server.env" <<EOF
      NTFY_AUTH_USERS='hermes-review:''${hash}:user'
      NTFY_AUTH_ACCESS='hermes-review:hermes-review-approvals:wo,apetrovic:hermes-review-approvals:ro'
      NTFY_AUTH_TOKENS='hermes-review:''${token}:Hermes review approval notices'
      EOF
    '';
  };
}
