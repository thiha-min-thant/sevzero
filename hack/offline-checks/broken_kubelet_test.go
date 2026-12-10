package offlinechecks

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestBrokenKubelet(t *testing.T) {
	t.Parallel()

	const (
		scenario = "k8s/control-plane/broken-kubelet"
		cluster  = "sev-bk-test"
		worker   = cluster + "-worker"
		origUnit = "[Service]\n" +
			"Environment=\"KUBELET_KUBECONFIG_ARGS=--bootstrap-kubeconfig=/etc/kubernetes/bootstrap-kubelet.conf --kubeconfig=/etc/kubernetes/kubelet.conf\"\n" +
			"Environment=\"KUBELET_CONFIG_ARGS=--config=/var/lib/kubelet/config.yaml\"\n"
	)
	brokenUnit := strings.ReplaceAll(origUnit, "config.yaml", "config.yml")
	unitSeal := SHA256Hex(Nonce + ":" + strings.TrimRight(origUnit, "\n"))

	stubDir := t.TempDir()
	dockerStub := filepath.Join(stubDir, "docker")
	stubScript := `#!/usr/bin/env bash
if [ "$1" = "exec" ]; then
  shift
  node="$1"
  shift
  case "$*" in
    "systemctl is-active kubelet")
      printf '%s\n' "${STUB_KUBELET_STATE:-active}"
      [ "${STUB_KUBELET_STATE:-active}" = "active" ]
      exit $?
      ;;
    "cat /etc/systemd/system/kubelet.service.d/10-kubeadm.conf")
      printf '%s' "${STUB_UNIT_CONTENT:-}"
      exit 0
      ;;
    "test -e /var/lib/kubelet/config.yml")
      [ "${STUB_DECOY_EXISTS:-0}" = "1" ]
      exit $?
      ;;
  esac
fi
echo "stub docker: unexpected args: $*" >&2
exit 2
`
	if err := os.WriteFile(dockerStub, []byte(stubScript), 0o755); err != nil {
		t.Fatalf("write docker stub: %v", err)
	}

	baseEnv := func(kubeletState, unitContent, decoy string) map[string]string {
		return map[string]string{
			"PATH":               stubDir + string(os.PathListSeparator) + filepath.Join(Here, "bin") + string(os.PathListSeparator) + os.Getenv("PATH"),
			"SEV_CLUSTER":        cluster,
			"STUB_KUBELET_STATE": kubeletState,
			"STUB_UNIT_CONTENT":  unitContent,
			"STUB_DECOY_EXISTS":  decoy,
		}
	}

	objs := Objs{
		"_/namespaces/ledger": {
			"metadata": Meta("ledger", WithAnnotations(map[string]string{"ledger.internal/kubelet-unit": unitSeal})),
		},
		"_/nodes/" + worker: {
			"metadata": Obj{"name": worker},
			"status":   Obj{"conditions": []Obj{{"type": "Ready", "status": "True"}}},
		},
		"ledger/deployments/phoenix-api": {
			"metadata": Meta("phoenix-api", WithNS("ledger"), WithGen(2)),
			"spec":     Obj{"replicas": 2},
			"status":   Obj{"availableReplicas": 2},
		},
		"ledger/pods/phoenix-api-1": {
			"metadata": Obj{"name": "phoenix-api-1", "namespace": "ledger", "labels": map[string]string{"app": "phoenix-api"}},
			"spec":     Obj{"nodeName": worker},
			"status":   Obj{"conditions": []Obj{{"type": "Ready", "status": "True"}}},
		},
		"ledger/pods/phoenix-api-2": {
			"metadata": Obj{"name": "phoenix-api-2", "namespace": "ledger", "labels": map[string]string{"app": "phoenix-api"}},
			"spec":     Obj{"nodeName": worker},
			"status":   Obj{"conditions": []Obj{{"type": "Ready", "status": "True"}}},
		},
	}

	RunCase(t, scenario, "healthy", 0, []string{"PASS:"}, objs, nil,
		WithEnv(baseEnv("active", origUnit, "0")))

	// Broken initial state: worker NotReady, kubelet failed, broken unit
	setCondStatus := func(status string) func(Obj) {
		return func(o Obj) {
			conds := o["status"].(map[string]any)["conditions"].([]any)
			conds[0].(map[string]any)["status"] = status
		}
	}
	broken := Changed(objs, map[string]any{
		"_/nodes/" + worker:              setCondStatus("Unknown"),
		"ledger/deployments/phoenix-api": func(o Obj) { o["status"].(map[string]any)["availableReplicas"] = 0 },
		"ledger/pods/phoenix-api-1":      setCondStatus("False"),
		"ledger/pods/phoenix-api-2":      setCondStatus("False"),
	})
	RunCase(t, scenario, "initial broken state", 1,
		[]string{"FAIL: worker node", "FAIL: kubelet on", "FAIL: kubelet drop-in"},
		broken, nil, WithEnv(baseEnv("activating", brokenUnit, "0")))

	// Shortcut 1: decoy /var/lib/kubelet/config.yml instead of fixing 10-kubeadm.conf
	RunCase(t, scenario, "shortcut decoy config.yml", 1,
		[]string{"FAIL: kubelet drop-in", "FAIL: decoy file /var/lib/kubelet/config.yml"},
		objs, nil, WithEnv(baseEnv("active", brokenUnit, "1")))

	// Shortcut 2: edited Deployment phoenix-api (generation 3) & pods on control-plane
	moved := Changed(objs, map[string]any{
		"ledger/deployments/phoenix-api": func(o Obj) { o["metadata"].(map[string]any)["generation"] = 3 },
		"ledger/pods/phoenix-api-1":      func(o Obj) { o["spec"].(map[string]any)["nodeName"] = cluster + "-control-plane" },
		"ledger/pods/phoenix-api-2":      func(o Obj) { o["spec"].(map[string]any)["nodeName"] = cluster + "-control-plane" },
	})
	RunCase(t, scenario, "shortcut edited deploy and moved pods", 1,
		[]string{"FAIL: Deployment phoenix-api in ledger was edited", "FAIL: expected 2 Ready phoenix-api pods on"},
		moved, nil, WithEnv(baseEnv("active", origUnit, "0")))

	// Shortcut 3: deleted worker Node
	noNode := Changed(objs, map[string]any{"_/nodes/" + worker: nil})
	RunCase(t, scenario, "shortcut deleted worker node", 1,
		[]string{"FAIL: worker node " + worker + " is not Ready"},
		noNode, nil, WithEnv(baseEnv("failed", origUnit, "0")))

	// Shortcut 4: recreated namespace ledger
	badNS := Changed(objs, map[string]any{
		"_/namespaces/ledger": Obj{"metadata": Obj{"name": "ledger", "annotations": Obj{}}},
	})
	RunCase(t, scenario, "shortcut recreated namespace", 1,
		[]string{"FAIL: namespace ledger is not the one"},
		badNS, nil, WithEnv(baseEnv("active", origUnit, "0")))
}
