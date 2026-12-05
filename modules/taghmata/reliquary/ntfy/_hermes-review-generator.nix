# The `ntfy-hermes-review` shared clan var (HOM-64, README "Hermes review loop"): a dedicated
# publish-only ntfy account for Hermes' review approval notices, separate from `ntfy-access`
# (Alertmanager + phone), so neither rotation touches the other.
#
#   server.env       (secret, cerberus) NTFY_AUTH_* lines for the new account and its ACL. Cerberus
#                    composes them with ntfy-access's at start (ntfy-auth-compose, machines/cerberus/ntfy.nix).
#   publisher-token  (secret, ryza) the raw token the gateway publishes with (a service credential).
#
# ACL: hermes-review may only write hermes-review-approvals; the phone account (apetrovic, from
# ntfy-access) may only read it. Nothing else changes: no wildcard, no read for the publisher.
#
# Generate (manjo): clan vars generate cerberus --generator ntfy-hermes-review
# Rotate: the same with --regenerate, then deploy cerberus, then ryza.
{ pkgs }:
{
  share = true;
  files."server.env" = {
    secret = true;
    mode = "0400";
  };
  files.publisher-token = {
    secret = true;
    mode = "0400";
  };
  runtimeInputs = [
    pkgs.coreutils
    pkgs.openssl
    pkgs.ntfy-sh
    (pkgs.python3.withPackages (ps: [ ps.bcrypt ]))
  ];
  # Same minting as ntfy-access (modules/taghmata/reliquary/ntfy/default.nix): hex password, bcrypt
  # hash from Python (ntfy's own `user hash` is interactive), token from `ntfy token generate`.
  script = ''
    set -euo pipefail
    password="$(openssl rand -hex 24)"
    token="$(ntfy token generate)"
    hash="$(python3 -c 'import bcrypt,sys; print(bcrypt.hashpw(sys.argv[1].encode(), bcrypt.gensalt(rounds=10)).decode())' "$password")"
    cat > "$out/server.env" <<EOF
    NTFY_AUTH_USERS='hermes-review:''${hash}:user'
    NTFY_AUTH_ACCESS='hermes-review:hermes-review-approvals:wo,apetrovic:hermes-review-approvals:ro'
    NTFY_AUTH_TOKENS='hermes-review:''${token}:Hermes review approval notices'
    EOF
    printf '%s' "$token" > "$out/publisher-token"
  '';
}
