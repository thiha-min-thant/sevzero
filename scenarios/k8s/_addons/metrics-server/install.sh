#!/usr/bin/env bash
# shellcheck shell=bash
# The metrics-server add-on: upstream kubernetes-sigs/metrics-server patched at
# install time for kind's self-signed kubelet certificates and 15-second scrapes.
# Not a script to run: setup.sh of a scenario that needs live resource metrics
# sources this file and calls
#
#   install_metrics_server <this directory>
#
# after it has defined k, budget, mark and die the way every k8s setup.sh
# does. Host side, bash 3.2, kubectl only. Version and provenance of the
# manifest are in README.md next to this file.

# metrics_server_die MESSAGE: the caller's die, after showing metrics-server's
# pod, logs and APIService status in kube-system.
metrics_server_die() {
  {
    echo "--- metrics-server (kube-system)"
    kubectl --request-timeout=10s -n kube-system get deploy,pods -l k8s-app=metrics-server 2>&1 || true
    kubectl --request-timeout=10s -n kube-system logs deploy/metrics-server --tail=30 2>&1 || true
    kubectl --request-timeout=10s get apiservice v1beta1.metrics.k8s.io -o wide 2>&1 || true
  } >&2
  die "$1"
}

install_metrics_server() {
  local dir=$1 args patch i top_out

  k apply -f "$dir/00-metrics-server.yaml" >/dev/null \
    || metrics_server_die "could not apply metrics-server"

  # kind's kubelets serve self-signed certificates without matching IP SANs;
  # patch the Deployment in-cluster to append --kubelet-insecure-tls and ensure
  # --metric-resolution=15s without modifying the vendored upstream manifest.
  args=$(k -n kube-system get deploy metrics-server -o jsonpath='{.spec.template.spec.containers[0].args}') \
    || metrics_server_die "could not read metrics-server container args"
  patch='['
  case "$args" in
    *'--kubelet-insecure-tls'*) ;;
    *) patch="$patch"'{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}' ;;
  esac
  case "$args" in
    *'--metric-resolution=15s'*) ;;
    *)
      if [ "$patch" != "[" ]; then patch="$patch,"; fi
      patch="$patch"'{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--metric-resolution=15s"}'
      ;;
  esac
  patch="$patch"']'
  if [ "$patch" != "[]" ]; then
    k -n kube-system patch deploy metrics-server --type=json -p "$patch" >/dev/null \
      || metrics_server_die "could not patch metrics-server args for kind"
  fi

  kubectl -n kube-system rollout status deploy/metrics-server --timeout="$(budget 180)s" >/dev/null \
    || metrics_server_die "metrics-server Deployment did not become available"

  kubectl wait --for=condition=Available --timeout="$(budget 60)s" apiservice/v1beta1.metrics.k8s.io >/dev/null \
    || metrics_server_die "APIService v1beta1.metrics.k8s.io did not become Available"

  # Poll kubectl top nodes until the first scrape completes and live CPU and
  # memory figures are served.
  for i in $(seq 1 30); do
    if [ "$(date +%s)" -ge "$DEADLINE" ]; then
      break
    fi
    top_out=$(k top nodes --no-headers 2>/dev/null || true)
    if [ -n "$top_out" ] && ! printf '%s\n' "$top_out" | grep '<unknown>' >/dev/null; then
      if printf '%s\n' "$top_out" | grep -E '[0-9]+m[[:space:]]+[0-9]+%[[:space:]]+[0-9]+' >/dev/null; then
        mark "metrics-server ready (kubectl top nodes serving live metrics)"
        return 0
      fi
    fi
    sleep 3
  done

  metrics_server_die "kubectl top nodes never returned live metrics (after ${i:-0} checks)"
}
