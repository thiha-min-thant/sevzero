#!/usr/bin/env bash
# shellcheck shell=bash
# The Gateway API add-on: the standard-channel CRDs and NGINX Gateway Fabric
# as their controller (GatewayClass "nginx"). Not a script to run: setup.sh
# of a scenario that needs a Gateway sources this file and calls
#
#   install_gateway_api <this directory>
#
# after it has defined k, budget, mark and die the way every k8s setup.sh
# does. Host side, bash 3.2, kubectl only. Versions and provenance of the
# manifests are in README.md next to this file.

# gateway_api_die MESSAGE: the caller's die, after showing what the
# controller's namespace looks like (the caller's die only knows its own).
gateway_api_die() {
  {
    echo "--- nginx-gateway"
    kubectl --request-timeout=10s -n nginx-gateway get pods,jobs,secrets 2>&1 || true
    kubectl --request-timeout=10s -n nginx-gateway get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 || true
    kubectl --request-timeout=10s -n nginx-gateway logs deploy/nginx-gateway --tail=20 2>&1 || true
    kubectl --request-timeout=10s get gatewayclass 2>&1 || true
  } >&2
  die "$1"
}

install_gateway_api() {
  local dir=$1 image phase i

  # The CRDs go in server-side: several are larger than the 256 KiB a
  # client-side apply can keep in its last-applied annotation.
  k apply --server-side --force-conflicts -f "$dir/00-gateway-api-crds.yaml" >/dev/null \
    || gateway_api_die "could not apply the Gateway API CRDs"
  k apply --server-side --force-conflicts -f "$dir/10-nginx-gateway-fabric-crds.yaml" >/dev/null \
    || gateway_api_die "could not apply the NGINX Gateway Fabric CRDs"
  kubectl wait --for=condition=Established --timeout="$(budget 60)s" \
    crd/gatewayclasses.gateway.networking.k8s.io crd/gateways.gateway.networking.k8s.io \
    crd/httproutes.gateway.networking.k8s.io crd/referencegrants.gateway.networking.k8s.io \
    crd/nginxgateways.gateway.nginx.org crd/nginxproxies.gateway.nginx.org >/dev/null \
    || gateway_api_die "the Gateway API CRDs were not established"

  # The controller. Its Deployment mounts a Secret that the cert-generator
  # Job in the same file writes, so the pod starts once the Job has run; the
  # Job removes itself thirty seconds later, which is why nothing waits on
  # the Job itself.
  k apply -f "$dir/20-nginx-gateway-fabric.yaml" >/dev/null \
    || gateway_api_die "could not apply NGINX Gateway Fabric"
  kubectl -n nginx-gateway rollout status deploy/nginx-gateway --timeout="$(budget 180)s" >/dev/null \
    || gateway_api_die "the gateway controller did not become available"
  kubectl wait --for=condition=Accepted --timeout="$(budget 60)s" gatewayclass/nginx >/dev/null \
    || gateway_api_die "GatewayClass nginx was not accepted by the controller"

  # The controller starts an NGINX pod for every Gateway, from a second
  # image. Pull it now, so that the trainee's first Gateway is programmed in
  # seconds and not after an image pull. A pod that prints the version and
  # exits is enough; failing to pre-pull is not fatal.
  image=$(k -n nginx-gateway get nginxproxy nginx-gateway-proxy-config \
    -o jsonpath='{.spec.kubernetes.deployment.container.image.repository}:{.spec.kubernetes.deployment.container.image.tag}' 2>/dev/null || true)
  if [ -n "$image" ] && [ "$image" != ":" ]; then
    k -n nginx-gateway run sev-prepull --image="$image" --restart=Never --command -- nginx -v >/dev/null 2>&1 || true
    i=0
    while [ "$i" -lt 40 ] && [ "$(date +%s)" -lt "$DEADLINE" ]; do
      phase=$(k -n nginx-gateway get pod sev-prepull -o jsonpath='{.status.phase}' 2>/dev/null || true)
      case "$phase" in Succeeded|Failed) break ;; esac
      sleep 3
      i=$(( i + 1 ))
    done
    k -n nginx-gateway delete pod sev-prepull --ignore-not-found --wait=false >/dev/null 2>&1 || true
  fi
  mark "Gateway API controller ready (GatewayClass nginx)"
}
