# Sourced by the deployment scripts in this directory. Renders a deployment
# repository's root/ and reads one input from its generator values:
#   deployment_render DIR   sets $DEPLOYMENT_ROOT to the rendered root
#   deployment_input NAME   prints that input's value
deployment_render() {
  DEPLOYMENT_ROOT="$(oc kustomize "$1/root")" && return 0
  if grep -q 'inputs.env' "$1/root/kustomization.yaml" 2>/dev/null && [ ! -f "$1/root/inputs.env" ]; then
    echo "error: root/inputs.env is missing: run make inputs CATALOG=CATALOG_REPO_URL (install guide, page 2)" >&2
  elif [ -f "$1/root/inputs.env" ] && grep -q 'data.consoleTrustedCA' "$1/root/kustomization.yaml" &&
    ! grep -q '^[[:space:]]*consoleTrustedCA=' "$1/root/inputs.env"; then
    # An inputs.env from before this input: make update doesn't change it.
    echo "error: root/inputs.env doesn't set consoleTrustedCA: to keep what you have, add consoleTrustedCA=none to it and commit it before you push (install guide, page 2)" >&2
  else
    echo "error: oc kustomize $1/root failed" >&2
  fi
  return 1
}
deployment_input() { printf '%s\n' "$DEPLOYMENT_ROOT" | sed -n "s/^ *$1: *//p" | head -1 | tr -d "'\""; }
