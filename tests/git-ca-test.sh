#!/usr/bin/env bash
# Tests for scripts/git-ca.sh with a stub oc: what it writes to Argo CD's list
# of CAs and to the console's ConfigMap, and what it refuses. The certificates
# are made here; their keys are thrown away.
set -Eeuo pipefail
cd "$(dirname "$0")/.."
SRC=$(pwd -P)
T=$(cd "$(mktemp -d)" && pwd -P); trap 'rm -rf "$T"' EXIT
total=0 fails=0

t() { # name want_rc expect_grep cmd...
  local name=$1 want=$2 expect=$3; shift 3; local rc out
  total=$((total+1))
  out=$("$@" 2>&1) && rc=0 || rc=$?
  if [ "$rc" = "$want" ] && grep -qE -- "$expect" <<<"$out"; then echo "   ok   $name"
  else fails=$((fails+1)); echo "   FAIL $name (rc=$rc, wanted $want; output:)"; echo "$out"; fi
}
check() { # name condition...
  total=$((total+1)); if "${@:2}"; then echo "   ok   $1"; else fails=$((fails+1)); echo "   FAIL $1"; fi
}
cert() { openssl req -x509 -newkey rsa:2048 -nodes -keyout /dev/null -out "$1" -days 2 -subj "/CN=$2" >/dev/null 2>&1; }

mkdir -p "$T/bin"
cat > "$T/bin/oc" <<'STUB'
#!/bin/bash
echo "oc $*" >> "$STUB_DIR/oc.log"
a=" $* "
case "$a" in
  *" whoami "*) echo admin ;;
  *" get configmap argocd-tls-certs-cm "*) [ ! -f "$STUB_DIR/no-argocd" ] || { echo NotFound >&2; exit 1; } ;;
  *" get namespace ai-grid-provider-console "*) [ ! -f "$STUB_DIR/no-console" ] || { echo NotFound >&2; exit 1; } ;;
  *" get deployment ai-grid-provider-console "*) [ ! -f "$STUB_DIR/deploy-error" ] || { echo "Forbidden" >&2; exit 1; }; echo deployment.apps/ai-grid-provider-console ;;
  *" patch configmap argocd-tls-certs-cm "*) printf '%s\n' "${!#}" >> "$STUB_DIR/patches" ;;
  *" get configmap ai-grid-git-ca "*) [ -f "$STUB_DIR/existing" ] || { echo NotFound >&2; exit 1; }; cat "$STUB_DIR/existing" ;;
  *" create configmap "*) for x in "$@"; do case "$x" in --from-file=ca-bundle.crt=*) cp "${x#--from-file=ca-bundle.crt=}" "$STUB_DIR/bundle" ;; esac; done; echo "kind: ConfigMap" ;;
  *" apply "*) cat > "$STUB_DIR/applied" ;;
  *" rollout restart "*) ;;
  *) echo "stub oc: unexpected: $*" >&2; exit 2 ;;
esac
STUB
chmod +x "$T/bin/oc"

repo() { # name consoleTrustedCA -> a deployment copy
  local d="$T/$1"; mkdir -p "$d/root" "$d/certs/git" "$d/.config/hub" "$d/stub"
  cp -R "$SRC/scripts" "$d/"; : > "$d/.config/hub/kubeconfig"
  printf 'consoleTrustedCA=%s\n' "$2" > "$d/root/inputs.env"
  printf 'apiVersion: ai-grid.dev/v1alpha1\nkind: Clusters\nhub: {api: "https://api.hub.example.com:6443"}\n' > "$d/clusters.yaml"
  : > "$d/stub/oc.log"; echo "$d"
}
run() { local d=$1; shift; env PATH="$T/bin:$PATH" STUB_DIR="$d/stub" "$d/scripts/git-ca.sh" "$@"; }

d=$(repo empty none)
t "no certs/git files: nothing to do" 0 "^$" run "$d" argocd
check "  ... and no oc call" eval '[ ! -s "$d/stub/oc.log" ]'

d=$(repo two configMap:ai-grid-git-ca)
cert "$d/certs/git/git.example.com.pem" one; cert "$d/certs/git/forge.example.org.pem" two
t "check accepts both" 0 "^$" run "$d" check
t "argocd names each host" 0 "git.example.com" run "$d" argocd
check "  ... one merge patch each, so other hosts' entries stay" eval '[ "$(wc -l < "$d/stub/patches" | tr -d " ")" = 2 ] && grep -q -- "--type merge" "$d/stub/oc.log"'
check "  ... the key is the hostname, the value its file" eval \
  '[ "$(jq -rs ".[] | .data[\"git.example.com\"] // empty" "$d/stub/patches")" = "$(cat "$d/certs/git/git.example.com.pem")" ]'
t "console writes the ConfigMap" 0 "ai-grid-git-ca" run "$d" console
check "  ... with every certificate" eval '[ "$(grep -c "BEGIN CERTIFICATE" "$d/stub/bundle")" = 2 ]'
check "  ... server-side, so a large bundle doesn't hit the annotation limit" grep -q "apply --server-side --force-conflicts" "$d/stub/oc.log"
check "  ... and restarts the console, which reads its CAs only when it starts" grep -q "rollout restart deployment/ai-grid-provider-console" "$d/stub/oc.log"
cp "$d/stub/bundle" "$d/stub/existing"; : > "$d/stub/oc.log"
t "console, ConfigMap already the same: says so" 0 "already" run "$d" console
check "  ... and doesn't restart the console" eval '! grep -q "rollout restart" "$d/stub/oc.log"'
: > "$d/stub/oc.log"
t "all, ConfigMap already the same: restarts anyway (a restart that failed before is retried)" 0 "restarted" run "$d"
check "  ... with a rollout restart" grep -q "rollout restart" "$d/stub/oc.log"
touch "$d/stub/deploy-error"; : > "$d/stub/oc.log"; rm -f "$d/stub/existing"
t "an error reading the console's Deployment stops it, not 'doesn't exist yet'" 1 "Forbidden" run "$d" console
check "  ... and it neither restarts nor says the Deployment is missing" eval '! grep -q "rollout restart" "$d/stub/oc.log" && ! run "$d" console 2>&1 | grep -q "exist yet"'
rm -f "$d/stub/deploy-error"
rm -f "$d/stub/existing"; : > "$d/stub/oc.log"
t "all: both, then restarts the console" 0 "restarted" run "$d"
check "  ... with a rollout restart" grep -q "rollout restart deployment/ai-grid-provider-console" "$d/stub/oc.log"

# A last line with no newline must not run into the next certificate.
d=$(repo join configMap:ai-grid-git-ca)
cert "$T/a.pem" a; printf '%s' "$(cat "$T/a.pem")" > "$d/certs/git/a.example.com.pem"; cert "$d/certs/git/b.example.com.pem" b
run "$d" console >/dev/null 2>&1 || true
check "files with no final newline are joined on separate lines" eval '[ "$(grep -cx -- "-----BEGIN CERTIFICATE-----" "$d/stub/bundle")" = 2 ]'

d=$(repo early configMap:ai-grid-git-ca); cert "$d/certs/git/git.example.com.pem" x; touch "$d/stub/no-console"
t "all, before the console's namespace exists: Argo CD only, and says so" 0 "console.*make console-secrets" run "$d"
check "  ... Argo CD is patched" eval '[ -s "$d/stub/patches" ]'

d=$(repo noargo none); cert "$d/certs/git/git.example.com.pem" x; touch "$d/stub/no-argocd"
t "no argocd-tls-certs-cm: an error, not a pass" 1 "argocd-tls-certs-cm" env GIT_CA_WAIT_SECONDS=1 PATH="$T/bin:$PATH" STUB_DIR="$d/stub" "$d/scripts/git-ca.sh" argocd

# The template only writes its own ConfigMap: yours, and inject, are left alone.
for v in none inject configMap:my-ca; do
  d=$(repo "own-${v//:/-}" "$v"); cert "$d/certs/git/git.example.com.pem" x
  t "consoleTrustedCA=$v: console succeeds" 0 "" run "$d" console
  check "  ... and writes no ConfigMap" eval '[ ! -f "$d/stub/applied" ]'
done
d=$(repo missing configMap:ai-grid-git-ca)
t "configMap:ai-grid-git-ca with no file: check fails, or the console's pod would wait for good" 1 "certs/git has no .pem file" run "$d" check

d=$(repo github none); cert "$d/certs/git/github.com.pem" x
t "github.com is refused: it would replace Argo CD's trust for GitHub" 1 "certs/git/github.com.pem.*public" run "$d" check
d=$(repo badname none); cert "$d/certs/git/git.example.com:3000.pem" x
t "a port in the name is refused" 1 "the file name.*hostname.*no port" run "$d" check
d=$(repo notcert none); echo hello > "$d/certs/git/git.example.com.pem"
t "a file with no certificate is refused" 1 "git.example.com.pem: .*certificate" run "$d" check
d=$(repo key none); cert "$d/certs/git/git.example.com.pem" x
printf -- '-----BEGIN %s KEY-----\n' PRIVATE >> "$d/certs/git/git.example.com.pem"
t "a private key is refused" 1 "git.example.com.pem: .*private key" run "$d" check
t "  ... by argocd too, before it writes" 1 "private key" run "$d" argocd
check "  ... and nothing was written" eval '[ ! -f "$d/stub/patches" ]'
d=$(repo other-host none); cert "$d/certs/git/gitlab.example.com.pem" x
printf '%s\n' deploymentRepoURL=https://git.example.com/acme/deploy.git catalogRepoURL=https://git.example.com:3000/acme/catalog.git >> "$d/root/inputs.env"
t "a file for a host no repository is on: refused, by name" 1 "certs/git/gitlab.example.com.pem: .*git.example.com" run "$d" check
t "  ... by argocd too, before it writes" 1 "gitlab.example.com" run "$d" argocd
check "  ... and nothing was written" eval '[ ! -f "$d/stub/patches" ]'
mv "$d/certs/git/gitlab.example.com.pem" "$d/certs/git/git.example.com.pem"
check "  ... the repositories' host, port dropped: accepted" eval 'run "$d" check >/dev/null 2>&1'
printf '  libraryRepoURL: &libraryRepoURL https://git.example.org/mirror/ai-grid-cluster-gitops.git\n' > "$d/root/applicationset.yaml"
cert "$d/certs/git/git.example.org.pem" y
check "  ... the library's host counts too" eval 'run "$d" check >/dev/null 2>&1'
d=$(repo upper none); cert "$d/certs/git/git.example.com.pem" x
printf '%s\n' deploymentRepoURL=https://Git.Example.com/acme/deploy.git >> "$d/root/inputs.env"
t "a URL with capitals: refused, since Argo CD matches the host exactly" 1 "Git.Example.com.*lowercase" run "$d" check
d=$(repo ca-none none); cert "$d/certs/git/git.example.com.pem" x
t "all with consoleTrustedCA=none: Argo CD only" 0 "Argo CD trusts" run "$d"
check "  ... no console call" eval '! grep -qE "ai-grid-provider-console|ai-grid-git-ca" "$d/stub/oc.log"'
t "an unknown step is a usage error" 2 "Usage" run "$d" nonsense

echo "git-ca tests: $((total-fails)) ok, $fails failed"; exit "$fails"
