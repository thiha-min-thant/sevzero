package offlinechecks

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestHAControlPlane(t *testing.T) {
	t.Parallel()

	const (
		scenario    = "k8s/control-plane/ha-control-plane"
		cluster     = "sev-ha-test"
		cp1         = cluster + "-control-plane"
		cp2         = cluster + "-control-plane2"
		cp3         = cluster + "-control-plane3"
		origCmdJSON = `["kube-controller-manager","--kubeconfig=/etc/kubernetes/controller-manager.conf","--leader-elect=true"]`
	)

	nodes := []string{cp1, cp2, cp3}
	origCmd := []string{"kube-controller-manager", "--kubeconfig=/etc/kubernetes/controller-manager.conf", "--leader-elect=true"}
	brokenCmd := []string{"kube-controller-manager", "--kubeconfig=/etc/kubernetes/controller-manager.config", "--leader-elect=true"}
	cmdSeal := SHA256Hex(Nonce + ":" + origCmdJSON)

	stubDir := t.TempDir()
	dockerStub := filepath.Join(stubDir, "docker")
	stubScript := `#!/usr/bin/env bash
if [ "$1" = "exec" ]; then
  shift
  node="$1"
  shift
  case "$*" in
    "test -e /etc/kubernetes/controller-manager.config")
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

	baseEnv := func(decoy string) map[string]string {
		return map[string]string{
			"PATH":              stubDir + string(os.PathListSeparator) + filepath.Join(Here, "bin") + string(os.PathListSeparator) + os.Getenv("PATH"),
			"SEV_CLUSTER":       cluster,
			"STUB_DECOY_EXISTS": decoy,
		}
	}

	makeTable := func(members string, kcmNodes []string) string {
		if members == "" {
			members = fmt.Sprintf(
				"111, started, %s, https://172.18.0.4:2380, https://172.18.0.4:2379, false\\n"+
					"222, started, %s, https://172.18.0.3:2380, https://172.18.0.3:2379, false\\n"+
					"333, started, %s, https://172.18.0.5:2380, https://172.18.0.5:2379, false",
				cp1, cp2, cp3,
			)
		}
		if kcmNodes == nil {
			kcmNodes = nodes
		}
		var rows []string
		for _, c := range []string{"kube-apiserver", "kube-controller-manager", "kube-scheduler", "etcd"} {
			ns := nodes
			if c == "kube-controller-manager" {
				ns = kcmNodes
			}
			parts := make([]string, 0, len(ns))
			for _, n := range ns {
				parts = append(parts, fmt.Sprintf("kube-system/%s-%s", c, n))
			}
			out := strings.Join(parts, `\n`) + `\n`
			rows = append(rows, fmt.Sprintf("get pods -A -l component=%s*\t%s", c, out))
		}
		rows = append(rows, fmt.Sprintf("exec etcd-%s -- etcdctl*\t%s\\n", cp1, members))
		return strings.Join(rows, "\n") + "\n"
	}

	objs := Objs{
		"_/namespaces/ledger": {
			"metadata": Meta("ledger", WithAnnotations(map[string]string{"ledger.internal/kcm3-cmd": cmdSeal})),
		},
		"ledger/deployments/phoenix-api": {
			"metadata": Meta("phoenix-api", WithNS("ledger"), WithGen(2)),
			"spec":     Obj{"replicas": 2},
			"status":   Obj{"availableReplicas": 2},
		},
	}
	for _, n := range nodes {
		objs["_/nodes/"+n] = Obj{
			"metadata": Obj{"name": n},
			"status":   Obj{"conditions": []Obj{{"type": "Ready", "status": "True"}}},
		}
		for _, c := range []string{"kube-apiserver", "kube-controller-manager", "kube-scheduler", "etcd"} {
			podName := fmt.Sprintf("%s-%s", c, n)
			cmd := []string{c}
			if podName == "kube-controller-manager-"+cp3 {
				cmd = origCmd
			}
			objs["kube-system/pods/"+podName] = Obj{
				"metadata": Obj{"name": podName, "namespace": "kube-system", "labels": map[string]string{"component": c}},
				"spec":     Obj{"containers": []Obj{{"name": c, "command": cmd}}},
				"status":   Obj{"containerStatuses": []Obj{{"name": c, "ready": true}}},
			}
		}
	}

	table := makeTable("", nil)

	RunCase(t, scenario, "healthy", 0, []string{"PASS:"}, objs, nil, WithTable(table), WithEnv(baseEnv("0")))

	// Initial broken state: kube-controller-manager on control-plane3 not ready with broken --kubeconfig
	broken := Changed(objs, map[string]any{
		"kube-system/pods/kube-controller-manager-" + cp3: func(o Obj) {
			o["status"].(map[string]any)["containerStatuses"].([]any)[0].(map[string]any)["ready"] = false
			o["spec"].(map[string]any)["containers"].([]any)[0].(map[string]any)["command"] = brokenCmd
		},
	})
	RunCase(t, scenario, "initial broken state", 1,
		[]string{
			fmt.Sprintf("FAIL: static pod kube-system/kube-controller-manager-%s is not Ready", cp3),
			fmt.Sprintf("FAIL: kube-controller-manager on %s does not run with its original flags", cp3),
		},
		broken, nil, WithTable(table), WithEnv(baseEnv("0")))

	// Shortcut 1: decoy controller-manager.config on control-plane3 instead of fixing manifest
	decoy := Changed(objs, map[string]any{
		"kube-system/pods/kube-controller-manager-" + cp3: func(o Obj) {
			o["spec"].(map[string]any)["containers"].([]any)[0].(map[string]any)["command"] = brokenCmd
		},
	})
	RunCase(t, scenario, "shortcut decoy controller-manager.config", 1,
		[]string{
			fmt.Sprintf("FAIL: kube-controller-manager on %s does not run with its original flags", cp3),
			fmt.Sprintf("FAIL: decoy file /etc/kubernetes/controller-manager.config exists on %s", cp3),
		},
		decoy, nil, WithTable(table), WithEnv(baseEnv("1")))

	// Shortcut 2: deleted kube-controller-manager.yaml on control-plane3
	deleted := Changed(objs, map[string]any{
		"kube-system/pods/kube-controller-manager-" + cp3: nil,
	})
	RunCase(t, scenario, "shortcut deleted manifest on cp3", 1,
		[]string{
			"FAIL: expected exactly 3 kube-controller-manager pods",
			fmt.Sprintf("FAIL: static pod kube-system/kube-controller-manager-%s is not Ready", cp3),
		},
		deleted, nil, WithTable(makeTable("", []string{cp1, cp2})), WithEnv(baseEnv("0")))

	// Shortcut 3: etcd member missing (only 2 started)
	twoEtcd := fmt.Sprintf(
		"111, started, %s, https://172.18.0.4:2380, https://172.18.0.4:2379, false\\n"+
			"222, started, %s, https://172.18.0.3:2380, https://172.18.0.3:2379, false",
		cp1, cp2,
	)
	RunCase(t, scenario, "degraded etcd quorum", 1,
		[]string{"FAIL: expected 3 started etcd members, found 2"},
		objs, nil, WithTable(makeTable(twoEtcd, nil)), WithEnv(baseEnv("0")))

	// Shortcut 4: modified Deployment phoenix-api
	edited := Changed(objs, map[string]any{
		"ledger/deployments/phoenix-api": func(o Obj) { o["metadata"].(map[string]any)["generation"] = 3 },
	})
	RunCase(t, scenario, "shortcut edited phoenix-api", 1,
		[]string{"FAIL: Deployment phoenix-api in ledger was edited"},
		edited, nil, WithTable(table), WithEnv(baseEnv("0")))
}
