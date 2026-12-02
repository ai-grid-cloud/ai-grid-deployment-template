#!/usr/bin/env bash
# Trust a private CA on the Git server that holds your deployment or catalog
# repository (install guide, page 2). Put each server's CA certificates, PEM,
# in certs/git/HOST.pem, where HOST is the hostname in the repository's URL,
# without a port. They're certificates, not secrets: commit them. For a
# self-signed certificate, the file is that certificate. Without certs/git/
# files it does nothing.
#
# Two things on the hub read those repositories, each with its own CAs:
#   argocd    Argo CD: adds each file to ConfigMap argocd-tls-certs-cm as HOST.
#             For HOST, Argo CD then trusts only that file, so a public server
#             such as github.com is refused. Other hosts' entries stay, and
#             deleting a file doesn't remove its entry.
#   console   The provider console's backend, which writes to the catalog:
#             with consoleTrustedCA=configMap:ai-grid-git-ca in
#             root/inputs.env, writes every file into ConfigMap ai-grid-git-ca.
#             It never writes another ConfigMap. The backend reads it only when
#             it starts, so when the ConfigMap changes it restarts the console.
#   check     Checks the files and consoleTrustedCA, and reads no cluster.
# Every step first refuses a file whose host isn't a repository's host
# (deployment, catalog or library): for its host, Argo CD trusts only that
# file, for every source on the hub.
#   all       Argo CD, then the console (make git-ca, after you change a file).
#             It restarts the console even when the ConfigMap is unchanged, so
#             it retries a restart that failed before. The default.
# make bootstrap runs argocd before it applies root/, because Argo CD reads
# root/ from that server, and make console-secrets runs console.
#
# Runs against the hub in clusters.yaml, with its login.
#
# Usage: scripts/git-ca.sh [check|argocd|console|all] [DEPLOYMENT_DIR]
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
step=${1:-all}
case "$step" in check|argocd|console|all) ;; *) step="" ;; esac
[ $# -le 2 ] && [ -n "$step" ] && [ -d "${2:-$here/..}" ] ||
  { echo "Usage: git-ca.sh [check|argocd|console|all] [DEPLOYMENT_DIR]" >&2; exit 2; }
dir=$(cd "${2:-$here/..}" && pwd)
name=ai-grid-git-ca ns=ai-grid-provider-console
die() { echo "error: $*" >&2; exit 1; }

files=()
for f in "$dir"/certs/git/*.pem; do [ ! -f "$f" ] || files+=("$f"); done
trusted=""
[ ! -f "$dir/root/inputs.env" ] ||
  trusted=$(sed -n 's/^[[:space:]]*consoleTrustedCA=//p' "$dir/root/inputs.env" | tail -n1 | tr -d '\r' | sed 's/[[:space:]]*$//')

if [ ${#files[@]} -eq 0 ]; then
  [ "$trusted" != "configMap:$name" ] ||
    die "consoleTrustedCA is configMap:$name, but certs/git has no .pem file: add certs/git/HOST.pem, or set consoleTrustedCA=none in root/inputs.env"
  exit 0
fi
for f in "${files[@]}"; do
  host=$(basename "$f" .pem) label=${f#"$dir/"}
  [[ "$host" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] ||
    die "$label: the file name is the Git server's lowercase hostname and .pem, with no port"
  [ "$host" != github.com ] ||
    die "$label: github.com has a public certificate, and Argo CD would trust only this file for it: delete the file"
  ! grep -q 'PRIVATE KEY' "$f" || die "$label: it holds a private key; keep only the certificates, and don't commit the key"
  grep -q -- '-----BEGIN CERTIFICATE-----' "$f" && openssl crl2pkcs7 -nocrl -certfile "$f" >/dev/null 2>&1 &&
    openssl x509 -noout -in "$f" >/dev/null 2>&1 || die "$label: no readable PEM certificate in it"
done
url_host() { local h=${1#https://}; h=${h%%/*}; h=${h##*@}; echo "${h%%:*}"; }
hosts=""
for key in deploymentRepoURL catalogRepoURL libraryRepoURL; do
  if [ "$key" = libraryRepoURL ]; then
    url=$(sed -n 's/^[[:space:]]*libraryRepoURL:[[:space:]]*&libraryRepoURL[[:space:]]*//p' "$dir/root/applicationset.yaml" 2>/dev/null | head -n1 || true)
  else
    url=$(sed -n "s/^[[:space:]]*$key=//p" "$dir/root/inputs.env" 2>/dev/null | tail -n1 || true)
  fi
  url=$(tr -d '\r' <<<"$url" | sed 's/[[:space:]]*$//')
  case "$url" in https://*) ;; *) continue ;; esac
  h=$(url_host "$url")
  [ "$h" = "$(tr '[:upper:]' '[:lower:]' <<<"$h")" ] ||
    die "$key's host $h has capitals: Argo CD looks for a CA under the host exactly as written, so use the lowercase hostname in the URL"
  hosts="$hosts $h"
done
for f in "${files[@]}"; do
  host=$(basename "$f" .pem)
  [ -z "$hosts" ] || [[ " $hosts " == *" $host "* ]] ||
    die "${f#"$dir/"}: no repository is on $host (they're on:$hosts); Argo CD would trust only this file for $host, so delete it or rename it for your Git server"
done
if [ "$step" = check ]; then
  [ "$trusted" != none ] ||
    echo "warning: certs/git has certificates for Argo CD, but the console won't trust them with consoleTrustedCA=none: if the catalog is on such a server, set consoleTrustedCA=configMap:$name in root/inputs.env" >&2
  exit 0
fi
# The console's ConfigMap is the template's only when consoleTrustedCA names it.
[ "$step" != console ] || [ "$trusted" = "configMap:$name" ] || exit 0

. "$here/clusters.sh"
clusters_load "$dir"
hub=$(hub_name)
cluster_login_ok "$hub"
KUBECONFIG=$(cluster_kubeconfig "$hub"); export KUBECONFIG

if [ "$step" = argocd ] || [ "$step" = all ]; then
  # The GitOps operator creates the ConfigMap with its Argo CD.
  wait=${GIT_CA_WAIT_SECONDS:-120} waited=0
  until oc get configmap argocd-tls-certs-cm -n openshift-gitops >/dev/null 2>&1; do
    [ "$waited" -lt "$wait" ] || die "can't read ConfigMap openshift-gitops/argocd-tls-certs-cm, which the GitOps operator creates"
    sleep 1; waited=$((waited + 1))
  done
  for f in "${files[@]}"; do
    host=$(basename "$f" .pem)
    oc patch configmap argocd-tls-certs-cm -n openshift-gitops --type merge \
      -p "$(jq -cn --arg host "$host" --rawfile pem "$f" '{data: {($host): $pem}}')" >/dev/null
    echo "Argo CD trusts ${f#"$dir/"} for $host."
  done
fi

if [ "$trusted" = "configMap:$name" ] && [ "$step" != argocd ]; then
  if ! oc get namespace "$ns" >/dev/null 2>&1; then
    [ "$step" = all ] || die "can't read namespace $ns: Argo CD creates it with the console"
    echo "The console isn't installed yet (no namespace $ns): make console-secrets writes its ConfigMap."
    exit 0
  fi
  bundle=$(mktemp); trap 'rm -f "$bundle"' EXIT
  # A newline after each file: one may not end with one.
  for f in "${files[@]}"; do cat "$f"; echo; done > "$bundle"
  # Unchanged, the console keeps running: it read these CAs when it started.
  # A console that missed a restart is restarted by make git-ca (all).
  if [ "$(oc get configmap "$name" -n "$ns" -o jsonpath='{.data.ca-bundle\.crt}' 2>/dev/null)" = "$(cat "$bundle")" ]; then
    echo "ConfigMap $ns/$name already holds certs/git."
    [ "$step" = all ] || exit 0
  else
    # Server-side: a client-side apply copies the bundle into an annotation, which is limited to 256 KiB.
    oc create configmap "$name" -n "$ns" --from-file=ca-bundle.crt="$bundle" --dry-run=client -o yaml |
      oc apply --server-side --force-conflicts -f - >/dev/null
    echo "Wrote ConfigMap $ns/$name from certs/git."
  fi
  # An error reading it stops here (set -e); only a missing Deployment is "not yet".
  deployment=$(oc get deployment ai-grid-provider-console -n "$ns" -o name --ignore-not-found)
  if [ -n "$deployment" ]; then
    oc rollout restart deployment/ai-grid-provider-console -n "$ns" >/dev/null
    echo "The console is restarted, so that it reads them."
  else
    echo "The console's Deployment doesn't exist yet: it reads them when it starts."
  fi
fi
