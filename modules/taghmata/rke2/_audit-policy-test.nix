# checks.rke2-audit-policy: a real etcd and kube-apiserver with our audit policy.
# A policy the apiserver refuses would keep a fabricator's API down, and a wrong
# rule could write a Secret's content to the logs.
{ pkgs }:
pkgs.runCommand "rke2-audit-policy"
  {
    nativeBuildInputs = [
      pkgs.etcd
      pkgs.kubernetes
      pkgs.kubectl
      pkgs.openssl
      pkgs.jq
      pkgs.curl
    ];
    policy = pkgs.writeText "policy.yaml" (builtins.toJSON (import ./_audit-policy.nix));
  }
  ''
    export HOME=$PWD
    openssl genrsa -out sa.key 2048 2>/dev/null
    cat > tokens.csv <<EOF
    admintoken,oidc:tester,1,"system:masters"
    nodetoken,system:node:n1,2,"system:nodes,system:masters"
    EOF
    sed -i 's/^ *//' tokens.csv
    etcd --data-dir etcd --listen-client-urls http://127.0.0.1:2379 \
      --advertise-client-urls http://127.0.0.1:2379 --listen-peer-urls http://127.0.0.1:2380 \
      >etcd.log 2>&1 &
    kube-apiserver --etcd-servers=http://127.0.0.1:2379 --secure-port=6443 --bind-address=127.0.0.1 \
      --advertise-address=192.0.2.1 --endpoint-reconciler-type=none --cert-dir=certs --token-auth-file=tokens.csv \
      --authorization-mode=RBAC --service-cluster-ip-range=10.0.0.0/24 \
      --service-account-issuer=https://test --service-account-key-file=sa.key \
      --service-account-signing-key-file=sa.key --disable-admission-plugins=ServiceAccount \
      --audit-policy-file=$policy --audit-log-path=- >audit.log 2>apiserver.log &
    api=$!
    k() { kubectl --server https://127.0.0.1:6443 --insecure-skip-tls-verify --token "$@"; }
    for _ in $(seq 90); do k admintoken get --raw /readyz >/dev/null 2>&1 && break; kill -0 $api || break; sleep 1; done
    k admintoken get --raw /readyz >/dev/null || { tail -20 apiserver.log; exit 1; }

    a="admintoken -n default"
    k $a create secret generic s1 --from-literal=password=SUPERSECRETVALUE
    k $a get secret s1 -o yaml >/dev/null
    k nodetoken -n default get secret s1 >/dev/null
    k $a patch secret s1 -p '{"stringData":{"password":"SUPERSECRETVALUE"}}'
    k $a create configmap c1 --from-literal=k=v
    k $a get configmap c1 >/dev/null
    k $a create serviceaccount sa1
    k $a create token sa1 > token
    k $a auth can-i get pods >/dev/null
    k $a delete configmap c1
    k $a apply -f - <<EOF
    {"apiVersion":"coordination.k8s.io/v1","kind":"Lease","metadata":{"name":"l1"}}
    EOF
    k $a apply -f - <<EOF
    {"apiVersion":"v1","kind":"Pod","metadata":{"name":"p1"},"spec":{"containers":[{"name":"c","image":"x"}]}}
    EOF
    # No node runs it, so this fails, but the attempt is what must be logged.
    k $a exec p1 -- id || true
    sleep 2

    jq -c 'select(.kind == "Event")' audit.log > events
    seen() { jq -r 'select(.user.username == "'"$1"'") | [.verb, .objectRef.resource, .objectRef.subresource // "-", .objectRef.name // "-"] | join(" ")' events; }
    seen oidc:tester | sort | uniq -c
    want() { seen oidc:tester | grep -qx -- "$1" || { echo "not logged: $1" >&2; exit 1; }; }
    never() { if seen "$1" | grep -E -- "$2"; then echo "logged, but should not be: $2" >&2; exit 1; fi; }
    want "create secrets - s1"
    want "get secrets - s1"
    want "patch secrets - s1"
    want "create configmaps - c1"
    want "delete configmaps - c1"
    seen oidc:tester | grep -qE '^(get|create) pods exec p1$'
    never oidc:tester "^(get|list|watch) (configmaps|pods -|serviceaccounts)"
    never oidc:tester "leases|selfsubject"
    never system:node:n1 "secrets"
    # No level above Metadata, and no content anywhere.
    test "$(jq -r .level events | sort -u)" = Metadata
    for s in SUPERSECRETVALUE "$(printf SUPERSECRETVALUE | base64)" "$(cut -c1-60 token)"; do
      test -n "$s"
      if grep -qF -- "$s" audit.log apiserver.log; then echo "a secret's content is in the log" >&2; exit 1; fi
    done
    touch $out
  ''
