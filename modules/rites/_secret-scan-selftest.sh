# checks.secret-scan (modules/rites/secret-scan.nix): the repository's own
# files must scan clean, and every rule must still fire on a throwaway
# positive. That guards against an allowlist grown so broad that it hides
# real secrets. The positives are generated here, at build time, from
# /dev/urandom and the real key tools; none is ever committed.
#
#   _secret-scan-selftest.sh <repository source>
set -euo pipefail

src=$1
fails=0
ok() { printf 'ok   %s\n' "$*"; }
bad() {
  printf 'FAIL %s\n' "$*"
  fails=$((fails + 1))
}
rand() { tr -dc "$1" </dev/urandom 2>/dev/null | head -c "$2" || true; }
b64url() { base64 -w0 | tr '+/' '-_' | tr -d '='; }

# 1. The repository itself.
if secret-scan tree "$src"; then ok "repository tree is clean"; else bad "repository tree has findings"; fi

# A scratch repository root carrying the real config.
fresh_root() {
  local r
  r=$(mktemp -d)
  cp "$src/.gitleaks.toml" "$r/"
  mkdir -p "$r/modules/rites"
  cp "$src/modules/rites/_secret-scan-reviewed.json" "$r/modules/rites/"
  touch "$r/modules/rites/secret-scan.nix"
  printf '%s\n' "$r"
}

# 2. gitleaks rules: one file per expected rule, all scanned at once.
root=$(fresh_root)
c="$root/cases"
mkdir -p "$c"
ssh-keygen -q -t ed25519 -N "" -C selftest -f "$c/private-key.key"
rm "$c/private-key.key.pub"
age-keygen -o "$c/age-secret-key.txt" 2>/dev/null
printf 'ghp_%s\n' "$(rand 'A-Za-z0-9' 36)" >"$c/github-pat.txt"
jwt_h=$(printf '{"alg":"HS256","typ":"JWT"}' | b64url)
jwt_p=$(printf '{"iss":"%s","iat":1764720000,"exp":2080080000}' "$(rand 'a-f0-9' 32)" | b64url)
jwt_s=$(head -c 32 /dev/urandom | b64url)
printf 'homeassistant:\n  token: %s.%s.%s\n' "$jwt_h" "$jwt_p" "$jwt_s" >"$c/jwt.yaml"
printf 'curl -u admin:%s https://example.internal/\n' "$(rand 'A-Za-z0-9' 20)" >"$c/curl-auth-user.sh"
printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: x\ndata:\n  password: %s\n' \
  "$(head -c 24 /dev/urandom | base64 -w0)" >"$c/kubernetes-secret-yaml.yaml"
printf 'url = "postgresql://app:%s@db.internal:5432/app";\n' "$(rand 'A-Za-z0-9' 24)" >"$c/omnissiah-basic-auth-url.nix"
printf 'FORGEJO_TOKEN=%s\n' "$(rand 'a-f0-9' 40)" >"$c/omnissiah-forgejo-token.env"
printf 'curl -H "X-API-KEY: %s" https://id.example/api/users\n' "$(rand 'A-Za-z0-9' 32)" >"$c/omnissiah-pocketid-api-key.sh"
printf 'ci.example.org-1:%s\n' "$(head -c 64 /dev/urandom | base64 -w0)" >"$c/omnissiah-nix-signing-key.txt"
printf '[Interface]\nPrivateKey = %s\n' "$(head -c 32 /dev/urandom | base64 -w0)" >"$c/omnissiah-wireguard-private-key.conf"
printf 'NTFY_TOKEN=tk_%s\n' "$(rand 'a-z0-9' 29)" >"$c/omnissiah-ntfy-token.env"
printf 'secret_access_key = "%s"\n' "$(rand 'a-f0-9' 64)" >"$c/omnissiah-s3-secret-key.toml"

# Shapes that must NOT fire: the allowlisted public and encrypted material.
n="$root/neg"
mkdir -p "$n"
enc() { printf 'ENC[AES256_GCM,data:%s,iv:%s,tag:%s,type:str]' \
  "$(head -c 30 /dev/urandom | base64 -w0)" "$(head -c 32 /dev/urandom | base64 -w0)" "$(head -c 16 /dev/urandom | base64 -w0)"; }
{
  printf 'spec:\n  secretTemplates:\n    - name: %s\n      stringData:\n' "$(enc)"
  printf '        token: %s\n        password: %s\n        api-key: %s\n' "$(enc)" "$(enc)" "$(enc)"
} >"$n/sopssecret.yaml"
printf '{"data": "%s", "sops": {"mac": "%s"}}\n' "$(enc)" "$(enc)" >"$n/var-secret.json"
printf 'metadata:\n  annotations:\n    checksum/secret: %s\n    checksum/config: "%s"\n' \
  "$(rand 'a-f0-9' 64)" "$(rand 'a-f0-9' 64)" >"$n/checksum.yaml"
printf 'containers:\n  - image: harbor.example/pilot/api:%s\n  - image: ghcr.io/x/y:1.2@sha256:%s\n' \
  "$(rand 'a-f0-9' 40)" "$(rand 'a-f0-9' 64)" >"$n/image.yaml"
age_pub=$(age-keygen 2>/dev/null | sed -n 's/^# public key: //p')
printf '{ ageKey = "%s"; hash = "sha256-%s"; }\n' "$age_pub" "$(head -c 32 /dev/urandom | base64 -w0)" >"$n/public.nix"
printf 'publicKey = "%s";\nprivateKeyFile = "/run/secrets/wg";\n' "$(head -c 32 /dev/urandom | base64 -w0)" >"$n/wireguard.nix"
printf 'trusted-public-keys = ci.example.org-1:%s\n' "$(head -c 32 /dev/urandom | base64 -w0)" >"$n/nix-public.conf"
printf 'url = "https://oauth2:${TOKEN}@github.com/x"; db = "postgresql://app@db:5432/app";\n' >"$n/urls.nix"
printf 'existingSecret = "harbor-admin-password-2";\n' >"$n/names.nix"

out=$(secret-scan tree "$root" 2>&1 || true)
for f in "$c"/*; do
  name=$(basename "$f")
  rule=${name%.*}
  if printf '%s\n' "$out" | grep -qF "FOUND cases/$name:" &&
    printf '%s\n' "$out" | grep -F "FOUND cases/$name:" | grep -qE " $rule( |$)"; then
    ok "$rule fires"
  else
    bad "$rule did not fire on cases/$name"
  fi
done
if printf '%s\n' "$out" | grep -q 'FOUND neg/'; then
  bad "allowlisted shapes fired: $(printf '%s\n' "$out" | grep 'FOUND neg/' | tr '\n' ' ')"
else
  ok "allowlisted shapes stay quiet"
fi

# 3. Structural lint: each case on its own root (one failure fails the run).
lint_case() { # description expected-message-fragment setup-function
  local r
  r=$(fresh_root)
  (cd "$r" && "$3")
  local o
  if o=$(secret-scan tree "$r" 2>&1); then
    bad "lint: $1 passed"
  elif printf '%s\n' "$o" | grep -qF "$2"; then
    ok "lint: $1"
  else
    bad "lint: $1 failed for another reason: $(printf '%s\n' "$o" | grep FOUND | head -3 | tr '\n' ' ')"
  fi
}
plain_var() {
  mkdir -p vars/per-machine/m/gen/file
  printf '{"data": "%s"}\n' "$(rand 'A-Za-z0-9' 16)" >vars/per-machine/m/gen/file/secret
}
half_var() {
  mkdir -p vars/shared/gen/file
  printf '{"data": "%s", "sops": {"mac": "%s", "age": [{"recipient": "x"}]}}\n' "$(rand 'A-Za-z0-9' 16)" "$(enc)" >vars/shared/gen/file/secret
}
plain_sopssecret() {
  mkdir -p modules/x
  printf 'apiVersion: isindir.github.com/v1alpha3\nkind: SopsSecret\nspec:\n  secretTemplates:\n    - name: %s\n      stringData:\n        token: %s\nsops:\n  mac: %s\n' \
    "$(enc)" "$(rand 'A-Za-z0-9' 16)" "$(enc)" >modules/x/SopsSecret-x.yaml
}
unencrypted_value() {
  mkdir -p vars/shared/gen/gen
  printf 'apiVersion: isindir.github.com/v1alpha3\nkind: SopsSecret\nspec:\n  secretTemplates:\n    - name: x\n      stringData:\n        token: "%s"\n' \
    "$(rand 'A-Za-z0-9' 16)" >vars/shared/gen/gen/value
}
new_secret() {
  mkdir -p modules/noosphere/taghmata/nixidy/manifests/prod/app
  printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: app\nstringData:\n  note: hello\n' \
    >modules/noosphere/taghmata/nixidy/manifests/prod/app/Secret-app.yaml
}
new_key() {
  local p=modules/noosphere/taghmata/nixidy/manifests/prod/ncps/Secret-ncps.yaml
  mkdir -p "$(dirname "$p")"
  printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: ncps\ndata:\n  database-url: cG9zdGdyZXM=\n  admin-password: aGVsbG8=\n' >"$p"
}
private_in_keyjson() {
  mkdir -p sops/users/someone
  printf '[{"publickey": "not-an-age-key", "type": "age"}]\n' >sops/users/someone/key.json
}
lint_case "plaintext clan var secret" "clan var secret is not sops-encrypted" plain_var
lint_case "var with a plaintext .data" "clan var secret is not sops-encrypted" half_var
lint_case "SopsSecret with a plaintext value" "SopsSecret with an unencrypted value" plain_sopssecret
lint_case "SopsSecret var value never encrypted" "SopsSecret with an unencrypted value" unencrypted_value
lint_case "unreviewed rendered Secret" "plaintext kind: Secret in the rendered manifests" new_secret
lint_case "reviewed Secret with a new key" "does not list: admin-password" new_key
lint_case "key.json without an age recipient" "must hold only age public keys" private_in_keyjson

# 4. Range mode on a real repository: a secret committed and then deleted
# inside the range still fails, and the base commit is outside it.
export GIT_AUTHOR_NAME=selftest GIT_AUTHOR_EMAIL=selftest@example.invalid
export GIT_COMMITTER_NAME=selftest GIT_COMMITTER_EMAIL=selftest@example.invalid
g=$(fresh_root)
(
  cd "$g"
  git init -q -b master .
  git add -A
  git commit -q -m base
  mkdir -p vars/shared/gen/file
  printf '{"data": "%s"}\n' "$(rand 'A-Za-z0-9' 16)" >vars/shared/gen/file/secret
  printf 'NTFY_TOKEN=tk_%s\n' "$(rand 'a-z0-9' 29)" >notes.env
  git add -A
  git commit -q -m leak
  git rm -q -r vars notes.env
  git commit -q -m "remove it again"
)
base=$(git -C "$g" rev-list --max-parents=0 HEAD)
o=$(cd "$g" && secret-scan range "$base" HEAD 2>&1 || true)
if printf '%s\n' "$o" | grep -q 'omnissiah-ntfy-token (commit' &&
  printf '%s\n' "$o" | grep -q 'clan var secret is not sops-encrypted'; then
  ok "range: a secret added and removed inside the range is caught"
else
  bad "range: missed the intermediate commit: $(printf '%s\n' "$o" | tail -3 | tr '\n' ' ')"
fi
if (cd "$g" && secret-scan range HEAD HEAD >/dev/null 2>&1); then
  ok "range: an empty range is clean"
else
  bad "range: an empty range failed"
fi
# The redaction promise: nothing of the leaked token is printed.
leaked=$(git -C "$g" show "HEAD~1:notes.env" | sed 's/^NTFY_TOKEN=//')
if printf '%s\n' "$o" | grep -qF "${leaked:3:12}"; then
  bad "range output contains part of the secret"
else
  ok "range output is redacted"
fi

if [ "$fails" != 0 ]; then
  printf '%d self-test failure(s)\n' "$fails"
  exit 1
fi
printf 'secret-scan self-test passed\n'
