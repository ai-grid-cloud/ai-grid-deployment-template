#!/usr/bin/env bash
# Tests for scripts/install.sh (make install), the hub phase. Every script it
# calls is a fake that logs its name and arguments to $STUB_DIR/calls.log and
# answers from files: NAME.rc for its exit status, NAME.out for its output.
# A stub oc answers from files in $STUB_DIR, as in tests/status-test.sh.
set -Eeuo pipefail
cd "$(dirname "$0")/.."
SRC=$(pwd -P)
T=$(cd "$(mktemp -d)" && pwd -P); trap 'rm -rf "$T"' EXIT
total=0 fails=0
SENTINEL=$(printf '%s~%s' sha256 "fake-install-$RANDOM$RANDOM")   # built at runtime, not a literal
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GATE_INTERVAL=0
g() { git -c init.defaultBranch=main -c core.hooksPath=/dev/null "$@"; }
t() { # name condition...: passes when the condition (a command) succeeds
  local name=$1; shift
  total=$((total+1))
  if "$@"; then echo "   ok   $name"
  else fails=$((fails+1)); echo "   FAIL $name (rc=$rc; calls:)"; cat "$W/calls.log" 2>/dev/null; echo "(output:)"; echo "$out"; fi
}

# The stub oc logs its arguments and answers from files in $STUB_DIR; a missing
# file is NotFound. In deployment-root, @HEAD@ stands for the repository's HEAD.
mkdir -p "$T/bin"
cat > "$T/bin/oc" <<'STUB'
#!/bin/bash
d=$STUB_DIR; echo "$*" >> "$d/argv.log"; a=" $* "
ans() { # NAME: NAME.err is an oc error, a missing NAME is NotFound
  [ ! -f "$d/$1.err" ] || { cat "$d/$1.err" >&2; exit 1; }
  [ -f "$d/$1" ] || { echo "Error from server (NotFound): $1" >&2; exit 1; }; cat "$d/$1"; }
case "$a" in
  *" whoami "*) echo admin ;;
  *" get applications.argoproj.io deployment-root "*)
    ans deployment-root >/dev/null || exit 1
    sed "s/@HEAD@/$(git -C "$REPO" rev-parse HEAD)/" "$d/deployment-root" ;;
  *" get applications.argoproj.io "*) ans apps.json ;;
  *" get multiclusterhub "*) ans mch.json ;;
  *" get secret ai-grid-backend-git "*) ans console-secret ;;
  *" get secret rhoai-quay-pull-secret -n rhoai-prerequisites "*) ans hub-pull-secret ;;
  *" get managedclusters.cluster.open-cluster-management.io "*) set -- $*; ans "mc-$3.json" ;;
  *" get placements."*) echo '{"items":[]}' ;;
  *" get applicationsets.argoproj.io apps "*) ans appset-catalog ;;
  *) echo "stub oc: unexpected: $*" >&2; exit 2 ;;
esac
STUB
chmod +x "$T/bin/oc"
# The stub git answers ls-remote (scripts/check-public-repos.sh, which runs git
# with a clean environment, so the stub's directory is baked in): it fails with
# $T/git-stub/err when that file exists, else lists main. Anything else goes to
# the real git.
mkdir -p "$T/git-stub"
cat > "$T/bin/git" <<STUB
#!/bin/bash
case " \$* " in
  *" ls-remote "*) echo "\${!#}" >> "$T/git-stub/ls-remote.log"
    [ ! -f "$T/git-stub/err" ] || { cat "$T/git-stub/err" >&2; exit 128; }
    printf '%040d\trefs/heads/main\n' 0 ;;
  *) exec "$(command -v git)" "\$@" ;;
esac
STUB
chmod +x "$T/bin/git"

# A fake for each script install.sh calls. bootstrap-hub.sh creates
# deployment-root, Synced at HEAD, and the hub pull secret; git-push.sh
# commits, as a push would, unless $STUB_DIR/nothing-to-push exists.
# site-check.sh NAME exits with $STUB_DIR/site-check-NAME.rc when it exists;
# import-site.sh NAME creates ManagedCluster NAME, joined and available.
fake() { # NAME [EXTRA]
  cat > "$D/scripts/$1" <<EOF
#!/bin/bash
echo "$1 \$*" >> "\$STUB_DIR/calls.log"
${2:-}
[ ! -f "\$STUB_DIR/$1.out" ] || cat "\$STUB_DIR/$1.out"
exit \$(cat "\$STUB_DIR/$1.rc" 2>/dev/null || echo 0)
EOF
  chmod +x "$D/scripts/$1"
}
mc_available='{"status":{"conditions":[{"type":"ManagedClusterJoined","status":"True"},{"type":"ManagedClusterConditionAvailable","status":"True"}]}}'
root_at_head='{"metadata":{"name":"deployment-root"},"status":{"sync":{"status":"Synced","revision":"@HEAD@"},"health":{"status":"Healthy"}}}'

setup() { # NAME: a deployment repository $D and a stub directory $W, for one case
  D="$T/$1/repo" W="$T/$1/stub"; mkdir -p "$W" "$D/.config"
  cp -R "$SRC/scripts" "$D/"
  for s in login.sh set-library.sh check-deployment.sh empty-catalog.sh \
      install-report.sh provider-admin.sh check-prerequisites.sh gateway-nodes.sh git-ca.sh; do fake "$s"; done
  # As the real one: writes its default hubCertManager=library when the file doesn't set it.
  fake set-inputs.sh 'grep -q "^[[:space:]]*hubCertManager=" "$REPO/root/inputs.env" 2>/dev/null || echo hubCertManager=library >> "$REPO/root/inputs.env"'
  fake ready-check.sh '[ ! -f "$STUB_DIR/ready-check.sh.rc" ] || { echo "OK   hub Applications"; echo "FAIL site site-a: not available"; echo "Not ready: see FAIL above."; }'
  fake create-console-secrets.sh '[ -z "${CATALOG_TOKEN_FILE:-}" ] || cat "$CATALOG_TOKEN_FILE" > "$STUB_DIR/catalog-token-seen"'
  fake git-push.sh 'cat "$DEPLOYMENT_TOKEN_FILE" > "$STUB_DIR/deployment-token-seen"; echo "$DEPLOYMENT_TOKEN_FILE" > "$STUB_DIR/deployment-token-path"
    if [ -f "$STUB_DIR/nothing-to-push" ]; then echo "nothing to push"
    else git -C "$REPO" -c core.hooksPath=/dev/null commit -q --allow-empty -m pushed; fi'
  fake site-check.sh '[ ! -f "$STUB_DIR/site-check-$1.out" ] || cat "$STUB_DIR/site-check-$1.out"
    [ ! -f "$STUB_DIR/site-check-$1.rc" ] || exit "$(cat "$STUB_DIR/site-check-$1.rc")"'
  fake import-site.sh "[ -f \"\$STUB_DIR/mc-\$1.json\" ] || printf '%s' '$mc_available' > \"\$STUB_DIR/mc-\$1.json\""
  fake bootstrap-hub.sh "printf '%s' '$root_at_head' > \"\$STUB_DIR/deployment-root\"; echo '{}' > \"\$STUB_DIR/hub-pull-secret\"
    echo \"\${PUBLIC_REPOS_CHECKED:-}\" > \"\$STUB_DIR/public-repos-checked\""
  # sites: comes last, so a test can append a site.
  cat > "$D/clusters.yaml" <<'YAML'
apiVersion: ai-grid.dev/v1alpha1
kind: Clusters
hub: {api: "https://api.hub.example.com:6443"}
catalog:
  url: https://github.com/acme/catalog.git
options:
  LIBRARY: ""
sites:
- {name: site-a, api: "https://api.site-a.example.com:6443"}
YAML
  for f in deployment-token catalog-token; do printf '%s\n' "$SENTINEL" > "$D/.config/$f"; done
  printf '{"auths":{"quay.io/rhoai":{"auth":"%s"},"registry.stage.redhat.io":{"auth":"%s"}}}\n' "$SENTINEL" "$SENTINEL" > "$D/.config/quay-auth.json"
  mkdir -p "$D/.config/hub"; printf "users:\n- user: {token: '%s'}\n" "$SENTINEL" > "$D/.config/hub/kubeconfig"
  mkdir -p "$D/root"; printf '%s\n' deploymentRevision=main 'catalogRepoURL=https://github.com/acme/catalog' > "$D/root/inputs.env"
  g -C "$D" init -q && g -C "$D" add clusters.yaml root && g -C "$D" commit -qm seed
  echo '{"items":[{"status":{"phase":"Running"}}]}' > "$W/mch.json"
  echo '{"items":[{"metadata":{"name":"acm"},"status":{"sync":{"status":"Synced"},"health":{"status":"Healthy"}}}]}' > "$W/apps.json"
  : > "$W/calls.log"; : > "$W/argv.log"; rm -f "$T/git-stub/err" "$T/git-stub/ls-remote.log"
  # check-prerequisites.sh's line for a hub without the platform's cert-manager.
  echo "OK       cert-manager                             the root installs the library's (hubCertManager=library)" > "$W/check-prerequisites.sh.out"
}
opt() { # KEY VALUE: adds an options: entry to clusters.yaml
  sed -i.bak "s#^options:\$#options:\\
  $1: $2#" "$D/clusters.yaml"; rm "$D/clusters.yaml.bak"
}
run() { # [ARG...]: runs install.sh in $D; sets rc and out, and keeps all output for the leak check
  out=$(cd "$D" && env PATH="$T/bin:$PATH" STUB_DIR="$W" REPO="$D" scripts/install.sh "$@" 2>"$W/stderr") && rc=0 || rc=$?
  out+=$'\n'"$(cat "$W/stderr")"
  all_out+="$out"$'\n'
  [ ! -d "$D/.install" ] || all_out+="$(cat "$D/.install"/* 2>/dev/null)"$'\n'
}
calls() { sed 's/ *$//' "$W/calls.log" | tr '\n' ';'; }
all_out=""

setup fresh; run
t "fresh: runs every hub step in order" eval '[ "$rc" = 0 ] &&
  [ "$(calls)" = "login.sh --non-interactive;check-prerequisites.sh --step hub --cluster hub --cert-manager library;set-inputs.sh https://github.com/acme/catalog.git;git-push.sh install: inputs and library pin root/ hub/catalog/;empty-catalog.sh --check;bootstrap-hub.sh;create-console-secrets.sh;site-check.sh site-a;import-site.sh site-a --yes;provider-admin.sh;ready-check.sh;" ]'

t "end: provider-admin then ready-check, then the outputs line" eval '[ "$rc" = 0 ] &&
  [ "$(grep -E "^(== (provider-admin|ready)|gate (hub-apps-final|ready))" <<<"$out" | sed -E "s/ after .*//" | tr "\n" ";")" = "gate hub-apps-final: passed;== provider-admin;== ready;gate ready: passed;" ] &&
  [ "$(grep . <<<"$out" | tail -n 1)" = "Installed. Outputs: .install/outputs.json" ]'

t "fresh: checks the catalog with an anonymous ls-remote" eval '[ "$rc" = 0 ] &&
  grep -qx "https://github.com/acme/catalog" "$T/git-stub/ls-remote.log" &&
  grep -qE "^ok +catalog repository +https://github.com/acme/catalog: readable with no login" <<<"$out"'
t "  ... and tells bootstrap-hub.sh not to check again" grep -qx 1 "$W/public-repos-checked"

setup readyfail
echo 1 > "$W/ready-check.sh.rc"
GATE_READY_SECONDS=0 run
t "ready check fails: its FAIL lines, the report, exit 1" eval '[ "$rc" = 1 ] &&
  grep -qE "^gate ready: FAILED after [0-9]+s: 1 FAIL; first: FAIL site site-a: not available" <<<"$out" &&
  grep -qx "FAIL site site-a: not available" <<<"$out" && grep -qx "install-report.sh ready" "$W/calls.log" &&
  grep -qx "make install stopped at ready. Fix the cause, then run make install again." <<<"$out" &&
  [ "$(cat "$D/.install/failed-gate")" = ready ] && ! grep -q "^Installed" <<<"$out"'

setup privaterepo
printf '%s\n' "remote: Repository not found." "fatal: Authentication failed for 'https://github.com/acme/catalog/'" > "$T/git-stub/err"
run
t "catalog not public: stops at inputs, before the push and bootstrap" eval '[ "$rc" = 1 ] &&
  grep -q "is private or doesn.t exist: the hub reads this repository without a login: make it public (gh repo edit acme/catalog --visibility public --accept-visibility-change-consequences); private repositories aren.t supported" <<<"$out" &&
  grep -qx "make install stopped at inputs. Fix the cause, then run make install again." <<<"$out" &&
  ! grep -qE "^(git-push|empty-catalog|bootstrap-hub)" "$W/calls.log"'
setup netrepo
echo "fatal: unable to access 'https://github.com/acme/catalog/': Failed to connect to github.com port 443" > "$T/git-stub/err"
run
t "network error: a WARN, and the install goes on" eval '[ "$rc" = 0 ] &&
  grep -qE "^WARN +catalog repository +.*can.t reach github.com .*a network error, not a login one" <<<"$out" &&
  ! grep -q "make it public" <<<"$out" && grep -q "^bootstrap-hub" "$W/calls.log"'

setup hubonly; run --hub-only
t "--hub-only: no sites, no provider-admin, no ready check" eval '[ "$rc" = 0 ] &&
  ! grep -qE "^(site-check|import-site|provider-admin|ready-check)" "$W/calls.log" &&
  ! grep -q "^Installed" <<<"$out" && grep -q "hub only" <<<"$out"'

setup rerun
printf '%s' "$root_at_head" > "$W/deployment-root"; echo '{}' > "$W/console-secret"; echo '{}' > "$W/hub-pull-secret"
run
t "rerun: every step already done; console-secrets always reruns" eval '[ "$rc" = 0 ] && ! grep -q "^bootstrap-hub" "$W/calls.log" &&
  grep -q "^create-console-secrets.sh" "$W/calls.log" &&
  grep -q "^== bootstrap" <<<"$out"'
t "rerun: still gives Argo CD your Git servers' CAs" eval '[ "$rc" = 0 ] && grep -qx "git-ca.sh argocd" "$W/calls.log"'
t "rerun: still labels the hub's Submariner gateway nodes" eval '[ "$rc" = 0 ] && grep -qx "gateway-nodes.sh hub" "$W/calls.log"'
setup rerun-gw
printf '%s' "$root_at_head" > "$W/deployment-root"; echo '{}' > "$W/console-secret"; echo '{}' > "$W/hub-pull-secret"
echo 1 > "$W/gateway-nodes.sh.rc"; run
t "rerun: gateway nodes it can't label stop the install at bootstrap" eval '[ "$rc" = 1 ] && grep -q "stopped at bootstrap" <<<"$out" &&
  ! grep -q "^create-console-secrets" "$W/calls.log"'
nosites() { sed -i.bak 's#^sites:$#sites: []#; /^- {name: site-a/d' "$D/clusters.yaml"; rm "$D/clusters.yaml.bak"; g -C "$D" commit -qam "no sites"; }
setup nosite; nosites; run
t "no site without --hub-only: stops before any cluster call" eval '[ "$rc" = 1 ] &&
  grep -qxF "error: clusters.yaml has no site: a hub needs at least one site; all-in-one isn'"'"'t supported (docs/upstream-main-limits.md L18)" <<<"$out" &&
  [ ! -s "$W/calls.log" ] && [ ! -s "$W/argv.log" ]'
setup nosite-hubonly; nosites; run --hub-only
t "--hub-only with sites: []: installs the hub" eval '[ "$rc" = 0 ] && grep -q "^bootstrap-hub" "$W/calls.log" &&
  ! grep -qE "^(site-check|import-site|provider-admin|ready-check)" "$W/calls.log" && grep -q "hub only" <<<"$out"'
setup nosite-gw; nosites
printf '%s' "$root_at_head" > "$W/deployment-root"; echo '{}' > "$W/console-secret"; echo '{}' > "$W/hub-pull-secret"
echo 1 > "$W/gateway-nodes.sh.rc"; run --hub-only
t "--hub-only rerun with no sites yet: gateway nodes it can't label only warn" eval '[ "$rc" = 0 ] && grep -qx "gateway-nodes.sh hub" "$W/calls.log" &&
  grep -q "warning: no Submariner gateway nodes on the hub; the hub needs them before its first site joins" <<<"$out" &&
  ! grep -q "all-in-one" <<<"$out" && grep -q "^create-console-secrets" "$W/calls.log"'

setup required
sed -i.bak 's#^  url: .*#  url: REQUIRED-catalogRepoURL#' "$D/clusters.yaml"; rm "$D/clusters.yaml.bak"
run
t "catalog placeholder left in clusters.yaml: stops before any cluster call" eval '[ "$rc" = 1 ] &&
  grep -q "set catalog.url" <<<"$out" && [ ! -s "$W/calls.log" ] && [ ! -s "$W/argv.log" ]'

setup gatefail
echo '{"items":[{"status":{"phase":"Installing"}}]}' > "$W/mch.json"
GATE_MCH_SECONDS=0 run
t "gate fails: report and exit 1" eval '[ "$rc" = 1 ] && grep -q "^install-report.sh" "$W/calls.log" &&
  grep -qx "make install stopped at hub-acm. Fix the cause, then run make install again." <<<"$out" &&
  [ "$(cat "$D/.install/failed-gate")" = hub-acm ] && ! grep -q "^create-console-secrets" "$W/calls.log"'

setup catalog
echo 1 > "$W/empty-catalog.sh.rc"
echo "error: the catalog https://github.com/acme/catalog.git (main) isn't empty" > "$W/empty-catalog.sh.out"
run
t "catalog not empty: stops" eval '[ "$rc" = 1 ] && grep -q "isn.t empty" <<<"$out" &&
  grep -q "stopped at catalog" <<<"$out" && ! grep -q "^bootstrap-hub" "$W/calls.log"'

setup partial
printf '%s' "$root_at_head" > "$W/deployment-root"
run
t "partial bootstrap: deployment-root but no hub pull secret reruns bootstrap" eval '[ "$rc" = 0 ] &&
  grep -q "^bootstrap-hub.sh" "$W/calls.log"'

setup catalogurl
sed -i.bak 's#^catalogRepoURL=.*#catalogRepoURL=https://github.com/acme/other.git#' "$D/root/inputs.env"; rm "$D/root/inputs.env.bak"
run
t "changed CATALOG_REPO_URL: stops and names both" eval '[ "$rc" = 1 ] &&
  grep -q "https://github.com/acme/other.git" <<<"$out" && grep -q "https://github.com/acme/catalog.git" <<<"$out" &&
  grep -q "root/inputs.env" <<<"$out" && ! grep -q "^git-push.sh" "$W/calls.log"'

setup quoted
sed -i.bak 's%^  url: .*%  url: "https://github.com/acme/catalog.git #frag" # a comment%' "$D/clusters.yaml"; rm "$D/clusters.yaml.bak"
sed -i.bak 's#^catalogRepoURL=.*#catalogRepoURL=https://github.com/acme/catalog.git \#frag#' "$D/root/inputs.env"; rm "$D/root/inputs.env.bak"
run
t "clusters.yaml: a quoted value keeps its #" eval '[ "$rc" = 0 ] &&
  grep -qF "set-inputs.sh https://github.com/acme/catalog.git #frag" "$W/calls.log"'

setup gatevalue
opt GATE_ROOT_SECONDS 5x
run
t "clusters.yaml: GATE_ROOT_SECONDS: 5x stops" eval '[ "$rc" = 1 ] && grep -q "GATE_ROOT_SECONDS" <<<"$out" && [ ! -s "$W/calls.log" ]'

setup nocatalog
sed -i.bak 's#^  url: .*#  url: ""#' "$D/clusters.yaml"; rm "$D/clusters.yaml.bak"
run
t "no catalog in clusters.yaml: stops and names the key" eval '[ "$rc" = 1 ] && [ ! -s "$W/calls.log" ] &&
  grep -q "set catalog.url in clusters.yaml" <<<"$out"'

# The private file: secrets from .config/clusters.yaml, the environment over it.
private() { # moves $D's clusters.yaml to .config/ with a secrets block, mode 600; drops the legacy files
  mv "$D/clusters.yaml" "$D/.config/clusters.yaml"; g -C "$D" rm -q --cached clusters.yaml; g -C "$D" commit -qm private
  SENTINEL=$SENTINEL perl -i -pe '$_ .= "  token: \"$ENV{SENTINEL}-catalog\"\n" if /^  url: /' "$D/.config/clusters.yaml"
  cat >> "$D/.config/clusters.yaml" <<YAML
deployment: {token: "$SENTINEL-deploy"}
quay: {username: "rhoai+robot", password: "$SENTINEL-quay"}
stage: {username: "stage-user", password: "$SENTINEL-stage"}
YAML
  chmod 600 "$D/.config/clusters.yaml"; rm -f "$D/.config/deployment-token" "$D/.config/catalog-token" "$D/.config/quay-auth.json"
}
setup private; private
run
t "private file: installs" eval '[ "$rc" = 0 ]'
t "  ... git-push gets the deployment token in a file" grep -qx "$SENTINEL-deploy" "$W/deployment-token-seen"
t "  ... console-secrets gets the catalog token in a file" grep -qx "$SENTINEL-catalog" "$W/catalog-token-seen"
t "  ... the token file is .config/generated/deployment-token, mode 600" bash -c '[ "$(cat "$0/deployment-token-path")" = "$1/.config/generated/deployment-token" ] &&
  [ "$(stat -f %Lp "$1/.config/generated/deployment-token" 2>/dev/null || stat -c %a "$1/.config/generated/deployment-token")" = 600 ]' "$W" "$D"
t "  ... .config/generated/quay-auth.json built for quay.io/rhoai, mode 600" bash -c '
  [ "$(jq -r ".auths[\"quay.io/rhoai\"].auth" "$0/.config/generated/quay-auth.json" | base64 -d)" = "rhoai+robot:$1-quay" ] &&
  [ "$(stat -f %Lp "$0/.config/generated/quay-auth.json" 2>/dev/null || stat -c %a "$0/.config/generated/quay-auth.json")" = 600 ]' "$D" "$SENTINEL"
t "  ... with the registry.stage.redhat.io login from stage:" bash -c '
  [ "$(jq -r ".auths[\"registry.stage.redhat.io\"].auth" "$0/.config/generated/quay-auth.json" | base64 -d)" = "stage-user:$1-stage" ]' "$D" "$SENTINEL"

setup privateenv; private
AI_GRID_DEPLOYMENT_TOKEN="$SENTINEL-env" run
t "AI_GRID_DEPLOYMENT_TOKEN beats the file" grep -qx "$SENTINEL-env" "$W/deployment-token-seen"

setup privatemissing; private
sed -i.bak '/^deployment:/d' "$D/.config/clusters.yaml"; rm "$D/.config/clusters.yaml.bak"
run
t "no deployment token: installs, git-push uses your git login" eval '[ "$rc" = 0 ] && [ -z "$(cat "$W/deployment-token-path")" ]'
setup privatenocatalog; private
sed -i.bak '/^  token: /d' "$D/.config/clusters.yaml"; rm "$D/.config/clusters.yaml.bak"
run
t "no catalog token: stops before any cluster call, naming the key" eval '[ "$rc" = 1 ] && [ ! -s "$W/calls.log" ] &&
  grep -q "catalog.token in .config/clusters.yaml" <<<"$out"'

setup droppedoption; opt DEPLOYMENT_TOKEN_FILE .config/deployment-token
run
t "a dropped *_FILE option: stops with where it goes now" eval '[ "$rc" = 1 ] && grep -q "options.DEPLOYMENT_TOKEN_FILE is no longer read: put the token in deployment.token" <<<"$out"'

setup oldenv
printf 'CATALOG_REPO_URL=https://github.com/acme/catalog.git\n' > "$D/install.env"
run
t "an install.env stops, with the migration" eval '[ "$rc" = 1 ] && [ ! -s "$W/calls.log" ] &&
  grep -q "install.env is no longer read: move its settings into clusters.yaml" <<<"$out"'

setup envfallback
GATE_ROOT_SECONDS=5x run
t "a setting the file leaves out comes from the environment" eval '[ "$rc" = 1 ] && grep -q "GATE_ROOT_SECONDS" <<<"$out"'

setup filewins
opt GATE_ROOT_SECONDS 600; g -C "$D" commit -qam gate
GATE_ROOT_SECONDS=5x run
t "the file's setting wins over the environment" eval '[ "$rc" = 0 ]'

setup ocerror
printf '%s' "$root_at_head" > "$W/deployment-root"
echo "error: You must be logged in to the server (Unauthorized)" > "$W/hub-pull-secret.err"
run
t "oc error: stops with the make install line" eval '[ "$rc" = 1 ] && grep -q "Unauthorized" <<<"$out" &&
  grep -qx "make install stopped at bootstrap. Fix the cause, then run make install again." <<<"$out"'

setup quaylogin
printf '{"auths":{"quay.io":{"auth":"%s"}}}\n' "$SENTINEL" > "$D/.config/quay-auth.json"
run
t "general quay.io login without ALLOW_GENERIC_LOGIN: stops before the inputs push" eval '[ "$rc" = 1 ] &&
  grep -qF "no quay.io/rhoai login in $D/.config/quay-auth.json; add a robot token for quay.io/rhoai, or set ALLOW_GENERIC_LOGIN=1 to use the general quay.io login" <<<"$out" &&
  ! grep -q "^git-push.sh" "$W/calls.log" && [ ! -s "$W/argv.log" ]'

setup nostage
printf '{"auths":{"quay.io/rhoai":{"auth":"%s"}}}\n' "$SENTINEL" > "$D/.config/quay-auth.json"
run
t "no registry.stage.redhat.io login: stops before the inputs push" eval '[ "$rc" = 1 ] &&
  grep -qF "no registry.stage.redhat.io login in $D/.config/quay-auth.json" <<<"$out" &&
  ! grep -q "^git-push.sh" "$W/calls.log" && [ ! -s "$W/argv.log" ]'

setup quaygeneric
printf '{"auths":{"quay.io":{"auth":"%s"},"registry.stage.redhat.io":{"auth":"%s"}}}\n' "$SENTINEL" "$SENTINEL" > "$D/.config/quay-auth.json"
opt ALLOW_GENERIC_LOGIN 1; g -C "$D" commit -qam generic
run
t "general quay.io login with ALLOW_GENERIC_LOGIN=1: installs" eval '[ "$rc" = 0 ] && grep -q "^bootstrap-hub.sh" "$W/calls.log"'

setup branch
g -C "$D" checkout -qb feature
run
t "checkout not on deploymentRevision: stops with both names" eval '[ "$rc" = 1 ] &&
  grep -q "feature" <<<"$out" && grep -q "main" <<<"$out" && [ ! -s "$W/calls.log" ]'

setup nopush
printf '%s' "$root_at_head" > "$W/deployment-root"; echo '{}' > "$W/console-secret"; echo '{}' > "$W/hub-pull-secret"
: > "$W/nothing-to-push"
before=$(git -C "$D" rev-parse HEAD)
GATE_ROOT_SECONDS=0 run
t "rerun, nothing to push: no new commit, hub-root gates on HEAD" eval '[ "$rc" = 0 ] &&
  grep -q "nothing to push" <<<"$out" && [ "$(git -C "$D" rev-parse HEAD)" = "$before" ] &&
  grep -q "gate hub-root: passed" <<<"$out"'

two_sites() { # adds site-b, an inference site, to clusters.yaml
  printf '%s\n' '- {name: site-b, api: "https://api.site-b.example.com:6443"}' >> "$D/clusters.yaml"
  g -C "$D" commit -qam "site-b"
}

setup twosites; two_sites; run
t "two sites: check, import and gate each, in order" eval '[ "$rc" = 0 ] &&
  [ "$(grep -E "^(site-check|import-site)" "$W/calls.log" | sed "s/ *\$//" | tr "\n" ";")" = "site-check.sh site-a;import-site.sh site-a --yes;site-check.sh site-b;import-site.sh site-b --yes;" ] &&
  [ "$(grep -E "^(== site |gate (site-|hub-apps-final))" <<<"$out" | sed -E "s/ after .*//" | tr "\n" ";")" = "== site site-a;gate site-site-a-import: passed;== site site-b;gate site-site-b-import: passed;gate hub-apps-final: passed;" ] &&
  grep -qx "Installed. Outputs: .install/outputs.json" <<<"$out"'

setup siterun
printf '%s' "$root_at_head" > "$W/deployment-root"; echo '{}' > "$W/console-secret"; echo '{}' > "$W/hub-pull-secret"
printf '%s' "$mc_available" > "$W/mc-site-a.json"
echo "site-a is already imported; nothing to do." > "$W/import-site.sh.out"
GATE_SITE_IMPORT_SECONDS=0 run
t "rerun: site already imported" eval '[ "$rc" = 0 ] && grep -q "already imported" <<<"$out" &&
  grep -q "gate site-site-a-import: passed" <<<"$out" && grep -q "gate hub-apps-final: passed" <<<"$out"'

setup sitecheck; two_sites
echo 1 > "$W/site-check-site-b.rc"
echo "FOUND    previous AI Grid install            namespace ai-grid-site" > "$W/site-check-site-b.out"
run
t "site-check fails: stops and names the site" eval '[ "$rc" = 1 ] && grep -q "FOUND    previous AI Grid install" <<<"$out" &&
  grep -qx "make install stopped at site site-b. Fix the cause, then run make install again." <<<"$out" &&
  grep -q "^import-site.sh site-a --yes" "$W/calls.log" && ! grep -q "^import-site.sh site-b" "$W/calls.log" &&
  ! grep -q "hub-apps-final" <<<"$out"'

setup rerun-catalog
echo "git@github.com:acme/catalog" > "$W/appset-catalog"
run
t "rerun on a hub that uses this catalog: no emptiness check" eval '[ "$rc" = 0 ] && grep -q "the hub already uses the catalog https://github.com/acme/catalog.git" <<<"$out" &&
  ! grep -q "^empty-catalog.sh" "$W/calls.log" && grep -q "^import-site.sh site-a" "$W/calls.log" &&
  grep -qx "ready-check.sh --in-use" "$W/calls.log"'
setup inuse-model
echo "git@github.com:acme/catalog" > "$W/appset-catalog"
echo '{"items":[{"metadata":{"name":"acm"},"status":{"sync":{"status":"Synced"},"health":{"status":"Healthy"}}},{"metadata":{"name":"acm-models-catalog-models-site-a"},"status":{"sync":{"status":"Synced"},"health":{"status":"Degraded"}}}]}' > "$W/apps.json"
run
t "rerun on a hub in use: a console model not Healthy doesn't stop it" eval '[ "$rc" = 0 ] && grep -q "gate hub-apps: passed" <<<"$out" && grep -q "gate hub-apps-final: passed" <<<"$out"'
setup fresh-model
echo '{"items":[{"metadata":{"name":"acm"},"status":{"sync":{"status":"Synced"},"health":{"status":"Healthy"}}},{"metadata":{"name":"acm-models-catalog-models-site-a"},"status":{"sync":{"status":"Synced"},"health":{"status":"Degraded"}}}]}' > "$W/apps.json"
GATE_HUB_APPS_SECONDS=0 run
t "a first install: the same Application stops it at hub-apps" eval '[ "$rc" = 1 ] && grep -q "acm-models-catalog-models-site-a (Synced Degraded)" <<<"$out"'
setup empty-appset
: > "$W/appset-catalog"
run
t "an ApplicationSet with no catalog: checked" eval '[ "$rc" = 0 ] && grep -q "^empty-catalog.sh --check" "$W/calls.log" && grep -qx "ready-check.sh *" "$W/calls.log"'
setup other-catalog
echo "https://github.com/acme/other.git" > "$W/appset-catalog"
echo 1 > "$W/empty-catalog.sh.rc"
run
t "a hub on another catalog: checked, and a full one stops" eval '[ "$rc" = 1 ] && grep -q "^empty-catalog.sh --check" "$W/calls.log" &&
  grep -qx "make install stopped at catalog. Fix the cause, then run make install again." <<<"$out"'
setup catalog-oc-error
echo "error: Unauthorized" > "$W/appset-catalog.err"
run
t "a hub it can't read: stops at catalog" eval '[ "$rc" = 1 ] && grep -q "can.t read the hub" <<<"$out" && ! grep -q "^empty-catalog.sh" "$W/calls.log" &&
  grep -qx "make install stopped at catalog. Fix the cause, then run make install again." <<<"$out"'
setup platformcm
echo hubCertManager=library >> "$D/root/inputs.env"; g -C "$D" commit -qam library
echo "FOUND    cert-manager OperatorGroup                   cert-manager-operator-og: the hub runs the platform's cert-manager" > "$W/check-prerequisites.sh.out"
run
t "the platform's cert-manager with hubCertManager=library: stops at inputs, before the push" eval '[ "$rc" = 1 ] &&
  grep -q "^FOUND .*cert-manager-operator-og" <<<"$out" && grep -q "set hubCertManager=platform" <<<"$out" &&
  grep -qx "make install stopped at inputs. Fix the cause, then run make install again." <<<"$out" &&
  ! grep -q "^git-push.sh" "$W/calls.log"'
t "  ... and the value that's set stays" grep -qx hubCertManager=library "$D/root/inputs.env"

# hubCertManager unset: the hub decides, through the real set-inputs.sh.
detect() { # NAME: setup with the real set-inputs.sh
  setup "$1"
  cp "$SRC/scripts/set-inputs.sh" "$D/scripts/set-inputs.sh"; cp -R "$SRC/hub" "$D/"
  g -C "$D" remote add origin https://github.com/acme/deploy.git
  # As the real one: only --cert-manager library reads the OperatorGroup.
  fake check-prerequisites.sh '[ "${!#}" = library ] || exit 0'
}
detect cm-detect-platform
echo "FOUND    cert-manager OperatorGroup                   cert-manager-operator-og: the hub runs the platform's cert-manager" > "$W/check-prerequisites.sh.out"
run
t "hubCertManager unset, the hub runs the platform's cert-manager: writes platform and pushes" eval '[ "$rc" = 0 ] &&
  [ "$(grep -c "^hubCertManager=" "$D/root/inputs.env")" = 1 ] && grep -qx hubCertManager=platform "$D/root/inputs.env" &&
  grep -q "replaced library with platform" <<<"$out" && grep -q "^git-push.sh" "$W/calls.log"'
: > "$W/calls.log"; run
t "  ... a rerun keeps platform" eval '[ "$rc" = 0 ] && grep -qx hubCertManager=platform "$D/root/inputs.env" &&
  grep -q "^check-prerequisites.sh .*--cert-manager platform" "$W/calls.log"'
detect cm-detect-library
echo "OK       cert-manager                             the root installs the library's (hubCertManager=library)" > "$W/check-prerequisites.sh.out"
run
t "hubCertManager unset, no platform cert-manager: library, says so, reads the hub once" eval '[ "$rc" = 0 ] &&
  grep -qx hubCertManager=library "$D/root/inputs.env" && grep -q "^check-prerequisites.sh .*--cert-manager library" "$W/calls.log" &&
  [ "$(grep -c "^check-prerequisites.sh" "$W/calls.log")" = 1 ] &&
  grep -qx "checked the hub: no platform cert-manager; hubCertManager=library" <<<"$out"'
detect cm-library-stop
echo 1 > "$W/check-deployment.sh.rc"; run
t "library detected, then a stop inside set-inputs.sh: library is written" eval '[ "$rc" = 1 ] && grep -qx hubCertManager=library "$D/root/inputs.env"'
rm "$W/check-deployment.sh.rc"; : > "$W/calls.log"; run
t "  ... the rerun takes the final check, for the value that's now set" eval '[ "$rc" = 0 ] &&
  [ "$(grep -E "^(check-deployment|check-prerequisites)\.sh" "$W/calls.log" | cut -d" " -f1 | tr "\n" ";")" = "check-deployment.sh;check-prerequisites.sh;" ] &&
  grep -q "^check-prerequisites.sh .*--cert-manager library$" "$W/calls.log" && ! grep -q "checked the hub" <<<"$out"'
detect cm-early-existing
g -C "$D" remote remove origin
echo "FOUND    cert-manager OperatorGroup                   cert-manager-operator-og: the hub runs the platform's cert-manager" > "$W/check-prerequisites.sh.out"
run
t "platform detected, set-inputs.sh stops before it writes: nothing appended" eval '[ "$rc" = 1 ] && ! grep -q "hubCertManager" "$D/root/inputs.env"'
g -C "$D" remote add origin https://github.com/acme/deploy.git; : > "$W/calls.log"; run
t "  ... the rerun detects again and replaces library with platform" eval '[ "$rc" = 0 ] && grep -qx hubCertManager=platform "$D/root/inputs.env" &&
  grep -q "replaced library with platform" <<<"$out"'
detect cm-detect-noline
echo "MISSING  OpenShift 4.21 or later                  unreadable" > "$W/check-prerequisites.sh.out"; echo 1 > "$W/check-prerequisites.sh.rc"
run
t "hubCertManager unset, the check exits 1 with no cert-manager line: stops, nothing written" eval '[ "$rc" = 1 ] &&
  grep -q "no OK or FOUND line for it" <<<"$out" && ! grep -q "^hubCertManager=" "$D/root/inputs.env" &&
  ! grep -q "^set-inputs.sh" "$W/calls.log" && ! grep -q "^git-push.sh" "$W/calls.log"'
detect cm-first-run
g -C "$D" rm -q root/inputs.env && g -C "$D" commit -qm "no inputs" && mkdir -p "$D/root"
echo "FOUND    cert-manager OperatorGroup                   cert-manager-operator-og: the hub runs the platform's cert-manager" > "$W/check-prerequisites.sh.out"
echo 1 > "$W/check-deployment.sh.rc"; run
t "first run, no inputs.env, a stop inside set-inputs.sh: its header stays, with platform" eval '[ "$rc" = 1 ] &&
  head -n1 "$D/root/inputs.env" | grep -q "^# Your deployment.s inputs" && grep -qx hubCertManager=platform "$D/root/inputs.env" &&
  [ "$(grep -c "^hubCertManager=" "$D/root/inputs.env")" = 1 ]'
detect cm-first-run-early
g -C "$D" rm -q root/inputs.env && g -C "$D" commit -qm "no inputs" && mkdir -p "$D/root" && g -C "$D" remote remove origin
echo "FOUND    cert-manager OperatorGroup                   cert-manager-operator-og: the hub runs the platform's cert-manager" > "$W/check-prerequisites.sh.out"
run
t "  ... set-inputs.sh stops before it writes: no header-less inputs.env" eval '[ "$rc" = 1 ] && [ ! -e "$D/root/inputs.env" ]'
detect cm-detect-unread
echo "MISSING  cert-manager OperatorGroup                   can.t read OperatorGroups in cert-manager-operator: Forbidden" > "$W/check-prerequisites.sh.out"
run
t "hubCertManager unset, the hub can't be read: stops at inputs, nothing written" eval '[ "$rc" = 1 ] &&
  ! grep -q "^hubCertManager=" "$D/root/inputs.env" && ! grep -q "^set-inputs.sh" "$W/calls.log" &&
  grep -qx "make install stopped at inputs. Fix the cause, then run make install again." <<<"$out"'
echo "FOUND    cert-manager OperatorGroup                   cert-manager-operator-og: the hub runs the platform's cert-manager" > "$W/check-prerequisites.sh.out"
: > "$W/calls.log"; run
t "  ... a rerun that reads the platform's: writes platform and goes on" eval '[ "$rc" = 0 ] &&
  grep -qx hubCertManager=platform "$D/root/inputs.env" && grep -q "^git-push.sh" "$W/calls.log"'
detect cm-detect-after-stop
echo "FOUND    cert-manager OperatorGroup                   cert-manager-operator-og: the hub runs the platform's cert-manager" > "$W/check-prerequisites.sh.out"
echo 1 > "$W/check-deployment.sh.rc"; run
t "a run that stops after the inputs are written: platform is already there" eval '[ "$rc" = 1 ] &&
  grep -qx hubCertManager=platform "$D/root/inputs.env"'
rm "$W/check-deployment.sh.rc"; : > "$W/calls.log"; run
t "  ... the rerun keeps it and goes on" eval '[ "$rc" = 0 ] && grep -qx hubCertManager=platform "$D/root/inputs.env" &&
  grep -q "^git-push.sh" "$W/calls.log"'
detect cm-placeholder
echo hubCertManager=REQUIRED-hubCertManager >> "$D/root/inputs.env"; g -C "$D" commit -qam placeholder
echo "FOUND    cert-manager OperatorGroup                   cert-manager-operator-og: the hub runs the platform's cert-manager" > "$W/check-prerequisites.sh.out"
run
t "a REQUIRED- placeholder counts as unset: platform replaces it" eval '[ "$rc" = 0 ] &&
  [ "$(grep -c "^hubCertManager=" "$D/root/inputs.env")" = 1 ] && grep -qx hubCertManager=platform "$D/root/inputs.env"'
detect cm-set-library
echo hubCertManager=library >> "$D/root/inputs.env"; g -C "$D" commit -qam library
echo "FOUND    cert-manager OperatorGroup                   cert-manager-operator-og: the hub runs the platform's cert-manager" > "$W/check-prerequisites.sh.out"
run
t "hubCertManager=library set, the platform's cert-manager: not overwritten, stops" eval '[ "$rc" = 1 ] &&
  grep -qx hubCertManager=library "$D/root/inputs.env" && grep -q "set hubCertManager=platform" <<<"$out" &&
  ! grep -q "^git-push.sh" "$W/calls.log"'
detect cm-indented
printf '  hubCertManager=library\n' >> "$D/root/inputs.env"; g -C "$D" commit -qam indented
echo "FOUND    cert-manager OperatorGroup                   cert-manager-operator-og: the hub runs the platform's cert-manager" > "$W/check-prerequisites.sh.out"
run
t "an indented hubCertManager=library counts as set: not overwritten, stops" eval '[ "$rc" = 1 ] &&
  grep -qx "  hubCertManager=library" "$D/root/inputs.env" && ! grep -qx hubCertManager=platform "$D/root/inputs.env" &&
  grep -q "^check-prerequisites.sh .*--cert-manager library" "$W/calls.log" && grep -q "set hubCertManager=platform" <<<"$out"'
setup cm-usage-final
echo hubCertManager=platform >> "$D/root/inputs.env"; g -C "$D" commit -qam platform
echo 2 > "$W/check-prerequisites.sh.rc"; echo "error: no kubeconfig for hub" > "$W/check-prerequisites.sh.out"
run
t "a set value, the final check exits 2: stops with the likely causes, before the push" eval '[ "$rc" = 1 ] &&
  grep -q "exit 2, --cert-manager .platform.).*hub login" <<<"$out" && grep -q "no kubeconfig for hub" <<<"$out" &&
  grep -q "^set-inputs.sh" "$W/calls.log" && ! grep -q "^git-push.sh" "$W/calls.log"'
detect cm-crlf
printf 'hubCertManager=platform\r\n' >> "$D/root/inputs.env"; g -C "$D" commit -qam crlf
run
t "a CRLF hubCertManager=platform line: read as platform" eval '[ "$rc" = 0 ] &&
  [ "$(grep -c "cert-manager" "$W/calls.log")" = 1 ] && grep -q "^check-prerequisites.sh .*--cert-manager platform\$" "$W/calls.log"'
setup cm-usage
echo 2 > "$W/check-prerequisites.sh.rc"; echo "--cert-manager must be library, platform or site" > "$W/check-prerequisites.sh.out"
run
t "check-prerequisites.sh exits 2: stops at inputs with the cause, before the push" eval '[ "$rc" = 1 ] &&
  grep -q "couldn.t check the hub.s cert-manager (exit 2" <<<"$out" && grep -q "cert-manager must be library, platform or site" <<<"$out" &&
  grep -qx "make install stopped at inputs. Fix the cause, then run make install again." <<<"$out" &&
  ! grep -q "^set-inputs.sh" "$W/calls.log" && ! grep -q "^git-push.sh" "$W/calls.log"'

setup maascert
sed -i.bak 's/name: site-a,/name: site-a, maasCertificate: {issuer: le-dns},/' "$D/clusters.yaml"; rm "$D/clusters.yaml.bak"
g -C "$D" commit -qam maascert
run
t "a site's maasCertificate: named as removed, nothing runs" eval '[ "$rc" = 1 ] && grep -q "sites\[site-a\].maasCertificate: remove it" <<<"$out" && [ ! -s "$W/calls.log" ]'

setup issuerkey
sed -i.bak 's/name: site-a,/name: site-a, issuer: acme-prod,/' "$D/clusters.yaml"; rm "$D/clusters.yaml.bak"
g -C "$D" commit -qam issuer
run
t "an issuer: site key is an unknown key now" eval '[ "$rc" = 1 ] && grep -q "unknown keys (typos?): sites\[site-a\].issuer" <<<"$out" && [ ! -s "$W/calls.log" ]'

# The real set-inputs.sh: keycloakOverlay=default after origin's main had core.
setup overlay
cp "$SRC/scripts/set-inputs.sh" "$D/scripts/set-inputs.sh"; cp -R "$SRC/hub" "$D/"
g -C "$D" remote add origin https://github.com/acme/deploy.git
printf '%s\n' deploymentRevision=main catalogRepoURL=https://github.com/acme/catalog.git keycloakOverlay=core > "$D/root/inputs.env"
g -C "$D" commit -qam core && g -C "$D" update-ref refs/remotes/origin/main HEAD
sed -i.bak 's/^keycloakOverlay=core$/keycloakOverlay=default/' "$D/root/inputs.env"; rm "$D/root/inputs.env.bak"
run
t "keycloakOverlay core pushed, now default: stops at inputs, before the push" eval '[ "$rc" = 1 ] &&
  grep -q "origin.s main has core" <<<"$out" && grep -q "KEYCLOAK_OVERLAY_CHANGE=1" <<<"$out" &&
  grep -qx "make install stopped at inputs. Fix the cause, then run make install again." <<<"$out" &&
  ! grep -q "^git-push.sh" "$W/calls.log"'
: > "$W/calls.log"
KEYCLOAK_OVERLAY_CHANGE=1 run
t "  ... with KEYCLOAK_OVERLAY_CHANGE=1: notes the re-import and pushes" eval '[ "$rc" = 0 ] &&
  grep -q "re-import realm saas" <<<"$out" && grep -q "^git-push.sh" "$W/calls.log"'

t "no token value in any output" eval '[ -n "$all_out" ] && ! grep -qF "$SENTINEL" <<<"$all_out" &&
  ! grep -rqF "$SENTINEL" "$T"/*/repo/.install "$T"/*/stub/calls.log "$T"/*/stub/argv.log 2>/dev/null'

echo "install tests: $((total-fails)) ok, $fails failed"; exit "$fails"
