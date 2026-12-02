#!/usr/bin/env bash
# The hands-off install (make install): from blank OpenShift clusters to an
# installed hub, with no prompt and no browser. It chains the template's own
# scripts and, between them, waits on the readiness gates in scripts/gates.sh.
# Every step first checks whether its work is already done, so after a failure
# you fix the cause and run it again.
#
# Reads its settings from clusters.yaml at the root of this repository
# (catalog.url and options:; scripts/clusters.sh
# settings_lines) and stops before any cluster call when a REQUIRED- value is
# left in it, or a file it names doesn't exist. Relative paths in it are
# relative to this repository. A setting the file holds, even an empty one,
# wins over the environment's; one it leaves out comes from the environment,
# else its default. An install.env, which earlier versions read, stops it.
# Secrets come from scripts/clusters.sh's deployment_load: the environment,
# else the private .config/clusters.yaml, else the files of earlier versions.
# Each reaches the scripts as a file passed by path (DEPLOYMENT_TOKEN_FILE, which
# is optional, to scripts/git-push.sh, CATALOG_TOKEN_FILE to scripts/create-console-secrets.sh,
# QUAY_AUTH_FILE to scripts/bootstrap-hub.sh), never on a command line or in
# the output. It only checks, before anything is pushed, that QUAY_AUTH_FILE holds
# a quay.io/rhoai login, or that ALLOW_GENERIC_LOGIN=1 lets the general one stand in,
# and a registry.stage.redhat.io login.
#
# The hub phase, each step printing "== STEP":
#   login            scripts/login.sh --non-interactive
#   inputs           scripts/set-library.sh LIBRARY_REVISION (when set: a
#                    branch to follow, or a tag or SHA to pin),
#                    when root/inputs.env doesn't set hubCertManager,
#                    scripts/check-prerequisites.sh --step hub (it writes
#                    platform if the hub runs the platform's cert-manager),
#                    scripts/set-inputs.sh (make inputs), a check that
#                    root/inputs.env names the same catalog,
#                    scripts/check-public-repos.sh --network-warn (the hub
#                    reads the deployment and catalog repositories with no
#                    login, so a private one stops it; a network error only
#                    warns), then scripts/git-push.sh of root/
#   catalog          scripts/empty-catalog.sh --check: the catalog repository
#                    must hold nothing but its README; the install never empties it.
#                    Skipped when the hub's root ApplicationSet apps already names
#                    this catalog: a rerun on an installed hub, such as to add a
#                    site. The ready step then runs scripts/ready-check.sh --in-use.
#   bootstrap        scripts/bootstrap-hub.sh, unless Application deployment-root
#                    and the hub pull secret it seeds last
#                    (rhoai-prerequisites/rhoai-quay-pull-secret) both exist,
#                    when it runs only scripts/gateway-nodes.sh for the hub;
#                    then gate hub-root: deployment-root Synced at the pushed commit
#   acm              gate hub-acm: the MultiClusterHub is Running
#   console-secrets  scripts/create-console-secrets.sh, on every run: it's
#                    safe to rerun
#   hub-apps         gate hub-apps: every hub Application Synced and Healthy,
#                    except those waiting for a site
# The tenant portal's sign-in redirects need no step: the library Keycloak's
# CronJob keycloak-redirect-uris registers every ingress or combined site's.
# Then the sites phase, unless --hub-only. A site's MaaS gateway keeps the
# chart's internal certificate, and the library sets its hostname,
# maas.<apps domain> (docs/upstream-main-limits.md).
# Then for each site in clusters.yaml order:
#   site NAME        scripts/site-check.sh NAME, scripts/import-site.sh NAME --yes
#                    (which labels the site's Submariner gateway nodes),
#                    then gate site-NAME-import: ManagedCluster NAME available
# then gate hub-apps-final: every hub Application Synced and Healthy, except
# those waiting for a site. Last:
#   provider-admin   scripts/provider-admin.sh: the provider-admin
#                    ServiceAccount and its token in .config/provider-admin-token
#   ready            gate ready: scripts/ready-check.sh passes. It's a one-shot
#                    check, so the gate reruns it until it passes or
#                    GATE_READY_SECONDS (default 600) pass, for late Routes and
#                    endpoints. Each run's output goes to .install/ready-check.txt;
#                    on failure its FAIL lines are printed above the stop line.
# and prints "Installed. Outputs: .install/outputs.json".
#
# With --hub-only it stops after hub-apps: no sites, no provider-admin and no
# ready check, because the ready check asserts every site is imported.
#
# Without --hub-only, clusters.yaml must name at least one site: a hub that is
# also a site (an all-in-one) isn't supported (docs/upstream-main-limits.md,
# L18). With --hub-only, sites: [] is fine: you add the sites later.
#
# Before any cluster call it also checks that this checkout is on the branch
# root/inputs.env names as deploymentRevision (default main), the one the hub
# syncs.
#
# On a failed gate it runs scripts/install-report.sh, prints
# "make install stopped at GATE. Fix the cause, then run make install again."
# and exits 1. A failed step, or an oc error, stops the same way, naming the step.
#
# Usage: scripts/install.sh [--hub-only]
set -Eeuo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
dir="$(cd "$here/.." && pwd)"
hub_only=""
case "${1:-}" in
  "") ;;
  --hub-only) hub_only=1 ;;
  *) echo "usage: install.sh [--hub-only]" >&2; exit 2 ;;
esac

die() { echo "error: $*" >&2; exit 1; }
current=""
step() { current=$1; echo "== $1"; }
stopped() { # NAME: a step or gate stopped the install
  echo "make install stopped at $1. Fix the cause, then run make install again."
  exit 1
}
run_step() { # STEP SCRIPT [ARG...]: runs a script; stops the install at STEP when it fails
  local name=$1 script=$2; shift 2
  "$here/$script" "$@" || stopped "$name"
}

# --- settings ----------------------------------------------------------------

check_old_files() { # an install.env, which earlier versions read, stops the install
  [ ! -f "$dir/install.env" ] ||
    die "install.env is no longer read: move its settings into clusters.yaml (CATALOG_REPO_URL as catalog.url, LIBRARY_REVISION as options.LIBRARY, the rest under options:; see clusters-example.yaml), then delete install.env"
}

inputs_value() { # NAME: its value in root/inputs.env, empty when unset. Read as set-inputs.sh's
  # input_at reads it: spaces before NAME are skipped, and a trailing CR and trailing spaces
  # are dropped from the value; spaces right after the = stay part of the value
  [ -f "$dir/root/inputs.env" ] && sed -n "s/^[[:space:]]*$1=//p" "$dir/root/inputs.env" | tail -n1 | tr -d '\r' | sed 's/[[:space:]]*$//' || true
}

hub_cert_manager_check() { # MODE: check-prerequisites.sh --step hub on the hub; prints its report, fails on a usage error (exit 2)
  local out rc=0
  out=$("$here/check-prerequisites.sh" --step hub --cluster "$(hub_name)" --cert-manager "$1" 2>&1) || rc=$?
  if [ "$rc" = 2 ]; then
    printf '%s\n' "$out" >&2
    echo "error: check-prerequisites.sh couldn't check the hub's cert-manager (exit 2, --cert-manager '$1'). Likely causes: the hub login (make login), clusters.yaml not loading, or an invalid hubCertManager in root/inputs.env. Fix the cause above, then run make install again" >&2
    return 1
  fi
  printf '%s\n' "$out"
}

https_url() { # a git remote URL -> https://HOST/OWNER/REPO.git, as scripts/set-inputs.sh writes it
  local u=${1%/}
  case "$u" in
    git@*:*) u="${u#git@}"; u="https://${u/://}" ;;
    ssh://git@*) u="https://${u#ssh://git@}" ;;
  esac
  u=$(sed -E 's#^https://[^@/]+@#https://#' <<<"$u")
  [ "${u%.git}" = "$u" ] && u="$u.git"
  echo "$u"
}

check_branch() { # this checkout must be on deploymentRevision, the branch the hub syncs
  local want branch
  want=$(inputs_value deploymentRevision); want=${want:-main}
  branch=$(git -C "$dir" symbolic-ref --quiet --short HEAD) || branch="a detached HEAD"
  [ "$branch" = "$want" ] ||
    die "this checkout is on $branch, but root/inputs.env's deploymentRevision is $want, the branch the hub syncs: check out $want, or set deploymentRevision"
}

abs_path() { # PATH: absolute, relative to this repository; ~/ is your home
  case "$1" in
    /*) echo "$1" ;;
    "~/"*) echo "$HOME/${1#"~/"}" ;;
    *) echo "$dir/$1" ;;
  esac
}

check_sites() { # a full install needs a site; --hub-only adds them later
  [ -n "$hub_only" ] || [ -n "$(site_names)" ] ||
    die "clusters.yaml has no site: a hub needs at least one site; all-in-one isn't supported (docs/upstream-main-limits.md L18)"
}

check_settings() { # the values the hub phase needs, and the files they name
  [ -n "${CATALOG_REPO_URL:-}" ] || die "set catalog.url in ${CLUSTERS_FILE#"$dir/"}"
  case "${KEYCLOAK:-install}" in
    install) ;;
    *) die "KEYCLOAK=${KEYCLOAK} is not supported yet: only KEYCLOAK=install is" ;;
  esac
  local var
  for var in CATALOG_TOKEN_FILE QUAY_AUTH_FILE; do
    [ -n "${!var}" ] && [ -s "${!var}" ] || die "no ${var%_FILE}: $(secret_missing "$var")"
  done
  # The deployment token is optional: without one, git-push.sh uses your git login.
  [ -z "$DEPLOYMENT_TOKEN_FILE" ] || [ -s "$DEPLOYMENT_TOKEN_FILE" ] ||
    die "the deployment token file $DEPLOYMENT_TOKEN_FILE is missing or empty: $(secret_missing DEPLOYMENT_TOKEN_FILE)"
  # bootstrap-hub.sh's own login check, made here so a missing login stops the
  # install before the inputs step pushes anything. It reads which logins the
  # file holds, never a token.
  if ! jq -e '.auths["quay.io/rhoai"].auth' "$QUAY_AUTH_FILE" >/dev/null 2>&1; then
    [ "${ALLOW_GENERIC_LOGIN:-${RHOAI_QUAY_ALLOW_GENERIC_LOGIN:-}}" = 1 ] ||
      die "no quay.io/rhoai login in $QUAY_AUTH_FILE; add a robot token for quay.io/rhoai, or set ALLOW_GENERIC_LOGIN=1 to use the general quay.io login"
    jq -e '.auths["quay.io"].auth' "$QUAY_AUTH_FILE" >/dev/null 2>&1 || die "no quay.io login in $QUAY_AUTH_FILE"
  fi
  # Sites pull model runtimes only from registry.stage.redhat.io (docs/upstream-main-limits.md, L20).
  jq -e '.auths["registry.stage.redhat.io"].auth' "$QUAY_AUTH_FILE" >/dev/null 2>&1 ||
    die "no registry.stage.redhat.io login in $QUAY_AUTH_FILE; set stage.username and stage.password in .config/clusters.yaml, or add it to that auth file (docs/upstream-main-limits.md, L20)"
}

# --- hub phase ---------------------------------------------------------------

hub_gate() { # NAME TIMEOUT CHECK [ARG...]: waits on a gate; on failure, the report and stop
  local name=$1
  gate "$@" && return 0
  bash "$here/install-report.sh" "$name" || true
  stopped "$name"
}

exists() { # oc get ARG...: 0 when the object exists, 1 when not; stops on an oc error
  local out rc
  out=$(oc_read get "$@" -o name) && return 0 || rc=$?
  [ "$rc" = 1 ] && return 1
  echo "error: can't read the hub: ${out#oc error: }" >&2
  stopped "$current"
}

step_login() {
  step login
  run_step login login.sh --non-interactive
  KUBECONFIG=$(cluster_kubeconfig "$(hub_name)"); export KUBECONFIG
}

step_inputs() {
  step inputs
  # The catalog the hub uses, read before this run pushes anything, so a new
  # catalog in this push can't pass for the hub's own (step_catalog).
  hub_catalog_rc=0
  hub_catalog=$(oc_read get applicationsets.argoproj.io apps -n openshift-gitops \
    -o jsonpath='{.spec.generators[0].git.values.catalogRepoURL}') || hub_catalog_rc=$?
  [ -z "${LIBRARY_REVISION:-}" ] || run_step inputs set-library.sh "$LIBRARY_REVISION"
  # hubCertManager unset (or a REQUIRED- placeholder): the hub decides, read
  # before set-inputs.sh writes its default (library). check-prerequisites.sh
  # reports the platform's cert-manager OperatorGroup as FOUND, or OK for none
  # of the platform's; anything else stops here. platform is written right
  # after set-inputs.sh, even when set-inputs.sh then fails, so a stop never
  # leaves its library behind as if you had chosen it, and the file keeps
  # set-inputs.sh's header. A value that's set is never changed here.
  local cm_before pre detected="" si_rc=0 f="$dir/root/inputs.env"
  cm_before=$(inputs_value hubCertManager)
  if [[ -z "$cm_before" || "$cm_before" == REQUIRED-* ]]; then
    pre=$(hub_cert_manager_check library) || stopped inputs
    if grep -qE '^FOUND +cert-manager OperatorGroup' <<<"$pre"; then
      detected=platform
    elif grep -qE '^OK +cert-manager ' <<<"$pre"; then
      detected=library
      echo "checked the hub: no platform cert-manager; hubCertManager=library"
    else
      grep -E 'cert-manager' <<<"$pre" >&2 || true
      echo "error: can't tell which cert-manager the hub runs (no OK or FOUND line for it from check-prerequisites.sh): fix the read, or set hubCertManager in root/inputs.env, then run make install again" >&2
      stopped inputs
    fi
  fi
  "$here/set-inputs.sh" "$CATALOG_REPO_URL" || si_rc=$?
  # set-inputs.sh writes the whole file at once, so it has the line when it
  # wrote at all; when it didn't, the value is still unset and a rerun detects again.
  if [ "$detected" = platform ] && grep -q '^[[:space:]]*hubCertManager=' "$f" 2>/dev/null; then
    sed -i.bak 's/^[[:space:]]*hubCertManager=.*/hubCertManager=platform/' "$f" && rm -f "$f.bak"
    echo "set      root/inputs.env: hubCertManager: replaced library with platform (the hub runs the platform's cert-manager)"
  fi
  [ "$si_rc" = 0 ] || stopped inputs
  local have want
  have=$(https_url "$(inputs_value catalogRepoURL)") want=$(https_url "$CATALOG_REPO_URL")
  if [ "$have" != "$want" ]; then
    echo "error: root/inputs.env names the catalog $have, but clusters.yaml's catalog.url is $want; set-inputs.sh keeps a value that's set. Edit catalogRepoURL in root/inputs.env, or delete that line so set-inputs.sh writes it again." >&2
    stopped inputs
  fi
  # The hub's Argo CD reads the deployment and catalog repositories with no
  # login: a private one would pass every step here and then time out at
  # hub-root. Checked before anything is pushed or bootstrapped. A network
  # error only warns: Argo CD's own sync (gate hub-root) shows a real one.
  # bootstrap-hub.sh skips its own copy of the check.
  run_step inputs check-public-repos.sh --network-warn
  export PUBLIC_REPOS_CHECKED=1
  # hubCertManager=library adds the library's cert-manager OperatorGroup; a hub
  # that runs the platform's would then fail both (TooManyOperatorGroups). This
  # runs on every install, a rerun or an upgraded hub too, before the push. It's
  # skipped only when detection read the hub for library in this run.
  local cm_now; cm_now=$(inputs_value hubCertManager)
  if [ "$detected" != library ] || [ "$cm_now" != library ]; then
    pre=$(hub_cert_manager_check "$cm_now") || stopped inputs
    if grep -qE '^(FOUND|MISSING) +cert-manager OperatorGroup' <<<"$pre"; then
      grep -E '^(FOUND|MISSING) +cert-manager OperatorGroup' <<<"$pre" >&2
      echo "error: set hubCertManager=platform in root/inputs.env (or fix the read), commit it, then run make install again" >&2
      stopped inputs
    fi
  fi
  run_step inputs git-push.sh "install: inputs and library pin" root/ hub/catalog/
  pushed=$(git -C "$dir" rev-parse HEAD)
}

step_catalog() { # an empty catalog, unless the hub already runs this deployment with this catalog
  step catalog
  # A rerun on an installed hub (to add a site, say) finds the catalog the
  # console wrote to: ours, so not checked. Any other catalog must be empty.
  # hub_catalog was read in step_inputs, before its push.
  case "$hub_catalog_rc" in
    0) if [ -n "$hub_catalog" ] && [ "$(https_url "$hub_catalog")" = "$(https_url "$CATALOG_REPO_URL")" ]; then
         echo "the hub already uses the catalog $(https_url "$hub_catalog"): not checking that it's empty"
         in_use=1
         return 0
       fi ;;
    2) echo "error: can't read the hub: ${hub_catalog#oc error: }" >&2; stopped catalog ;;
  esac
  run_step catalog empty-catalog.sh --check
}

step_bootstrap() {
  step bootstrap
  # bootstrap-hub.sh seeds the pull secret (the library's
  # apps/rhoai-prerequisites/create-hub-secret.sh) after it applies
  # deployment-root, so both must exist for a finished bootstrap.
  if exists applications.argoproj.io deployment-root -n openshift-gitops &&
      exists secret rhoai-quay-pull-secret -n rhoai-prerequisites; then
    echo "deployment-root and the hub pull secret exist: the hub is bootstrapped."
    # A Git server's CA added or changed since (certs/git/).
    run_step bootstrap git-ca.sh argocd
    # bootstrap-hub.sh labels them; a hub bootstrapped before it did gets them here.
    # A hub-only install with no sites yet has no tunnel to carry, so there it
    # only warns.
    if [ -n "$(site_names)" ]; then
      run_step bootstrap gateway-nodes.sh "$(hub_name)"
    else
      "$here/gateway-nodes.sh" "$(hub_name)" ||
        echo "warning: no Submariner gateway nodes on the hub; the hub needs them before its first site joins" >&2
    fi
  else
    run_step bootstrap bootstrap-hub.sh
  fi
  hub_gate hub-root "$GATE_ROOT_SECONDS" root_synced_to "$pushed"
}

step_acm() {
  step acm
  hub_gate hub-acm "$GATE_MCH_SECONDS" mch_running
}

step_console_secrets() {
  step console-secrets
  run_step console-secrets create-console-secrets.sh
}

step_hub_apps() {
  step hub-apps
  hub_gate hub-apps "$GATE_HUB_APPS_SECONDS" apps_healthy ${in_use:+--in-use}
}

hub_phase() {
  step_login
  step_inputs
  step_catalog
  step_bootstrap
  step_acm
  step_console_secrets
  step_hub_apps
}

# --- sites phase -------------------------------------------------------------

step_site() { # NAME: check the site, import it into the hub's ACM, wait until it's available
  local name=$1
  step "site $name"
  # site-check.sh prints its own OK, MISSING, FOUND or WARN lines, a previous
  # install included; they stay above the stop line. A WARN doesn't stop it.
  run_step "site $name" site-check.sh "$name"
  # import-site.sh leaves a site that is already joined and available alone.
  run_step "site $name" import-site.sh "$name" --yes
  hub_gate "site-$name-import" "$GATE_SITE_IMPORT_SECONDS" managedcluster_available "$name"
}

# Each site from clusters.yaml, in file order, then the hub's Applications
# again. hub-apps-final, like the ready check (scripts/ready-check.sh), lets
# through the Applications that wait for a site: no site is in the grid yet.
sites_phase() {
  local name
  for name in $(site_names); do step_site "$name"; done
  hub_gate hub-apps-final "$GATE_HUB_APPS_SECONDS" apps_healthy ${in_use:+--in-use}
}

# --- end ---------------------------------------------------------------------

# Its output file is named from ready_out, a global: gate() has a local $dir of
# its own, which a check it calls would see instead of this script's.
ready_out="$dir/.install/ready-check.txt"
ready_now() { # a gate check: scripts/ready-check.sh passes; its output in $ready_out
  local f=$ready_out n
  mkdir -p "${ready_out%/*}"
  "$here/ready-check.sh" ${in_use:+--in-use} > "$f" 2>&1 && return 0
  n=$(grep -c '^FAIL' "$f" || true)
  if [ "$n" -gt 0 ]; then echo "$n FAIL; first: $(grep -m 1 '^FAIL' "$f")"
  else echo "ready-check.sh: $(grep . "$f" | tail -n 1)"; fi
  return 1
}

end_phase() {
  step provider-admin
  run_step provider-admin provider-admin.sh
  step ready
  gate ready "$GATE_READY_SECONDS" ready_now && return 0
  bash "$here/install-report.sh" ready || true
  echo "== the ready check's last run (.install/ready-check.txt)"
  grep -E '^(FAIL|WARN)' "$ready_out" || tail -n 5 "$ready_out"
  stopped ready
}

# --- main --------------------------------------------------------------------

cd "$dir"
. "$here/clusters.sh"
check_old_files
deployment_load "$dir" || exit 1
check_sites
check_settings
check_branch
. "$here/gates.sh"   # after the settings, so their GATE_* values win
pushed="" in_use="" hub_catalog="" hub_catalog_rc=1

hub_phase
if [ -n "$hub_only" ]; then
  echo "make install HUB_ONLY=1: the hub is installed (hub only: no sites, provider-admin or ready check)."
  exit 0
fi
sites_phase
end_phase
echo "Installed. Outputs: .install/outputs.json"
