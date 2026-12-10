package offlinechecks

import (
	"fmt"
	"testing"
)

func TestPodCIDRSplit(t *testing.T) {
	t.Parallel()

	const (
		S      = "k8s/networking/pod-cidr-split"
		w2Name = "kind-worker2"
		w2CIDR = "10.250.2.0/24"
	)

	node := func(name, cidr string, cp bool) Obj {
		labels := map[string]string{"kubernetes.io/hostname": name}
		if cp {
			labels["node-role.kubernetes.io/control-plane"] = ""
		}
		return Obj{"metadata": Meta(name, WithoutNonce(), WithLabels(labels)), "spec": Obj{"podCIDR": cidr}}
	}

	deploy := func(name string, gen, replicas, available int, nonce bool) Obj {
		opts := []MetaOpt{WithNS("ledger"), WithGen(gen)}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{
			"metadata": Meta(name, opts...),
			"spec":     Obj{"replicas": replicas},
			"status":   Obj{"availableReplicas": available},
		}
	}

	svc := func(port int) Obj {
		return Obj{
			"metadata": Meta("phoenix-archive", WithNS("ledger"), WithoutNonce()),
			"spec": Obj{
				"type":     "ClusterIP",
				"selector": map[string]string{"app": "phoenix-archive"},
				"ports":    []Obj{{"port": port}},
			},
		}
	}

	netpol := func(name string, podSelector Obj, policyTypes []string, ingress []Obj) Obj {
		if name == "" {
			name = "archive-cidr"
		}
		if podSelector == nil {
			podSelector = Obj{"matchLabels": map[string]string{"app": "phoenix-archive"}}
		}
		if policyTypes == nil {
			policyTypes = []string{"Ingress"}
		}
		spec := Obj{
			"podSelector": podSelector,
			"policyTypes": policyTypes,
		}
		if ingress != nil {
			spec["ingress"] = ingress
		}
		return Obj{"metadata": Meta(name, WithNS("ledger"), WithoutNonce()), "spec": spec}
	}

	refIngress := func(cidr string, exceptList []string, ports []Obj) []Obj {
		if cidr == "" {
			cidr = "10.250.0.0/16"
		}
		ipb := Obj{"cidr": cidr}
		if exceptList != nil {
			ipb["except"] = exceptList
		}
		rule := Obj{"from": []Obj{{"ipBlock": ipb}}}
		if ports != nil {
			rule["ports"] = ports
		}
		return []Obj{rule}
	}

	makeBase := func(w1CIDR, worker2CIDR string) Objs {
		return Objs{
			"_/namespaces/ledger": {
				"metadata": Meta("ledger", WithAnnotations(map[string]string{
					"ledger.internal/quarantined": SHA256Hex(fmt.Sprintf("%s:%s:%s", Nonce, w2Name, worker2CIDR)),
				})),
			},
			"_/nodes/kind-control-plane": node("kind-control-plane", "10.250.0.0/24", true),
			"_/nodes/kind-worker":        node("kind-worker", w1CIDR, false),
			"_/nodes/" + w2Name:          node(w2Name, worker2CIDR, false),
			"kube-system/daemonsets/cilium": {
				"metadata": Meta("cilium", WithNS("kube-system"), WithoutNonce()),
				"status":   Obj{"numberReady": 3, "desiredNumberScheduled": 3},
			},
			"ledger/deployments/phoenix-archive": deploy("phoenix-archive", 2, 1, 1, true),
			"ledger/deployments/phoenix-web-a":   deploy("phoenix-web-a", 2, 1, 1, true),
			"ledger/deployments/phoenix-web-b":   deploy("phoenix-web-b", 2, 1, 1, true),
			"ledger/services/phoenix-archive":    svc(8080),
			"ledger/networkpolicies/archive-cidr": netpol("", nil, nil,
				refIngress("", []string{worker2CIDR}, []Obj{{"protocol": "TCP", "port": 8080}})),
		}
	}

	base := makeBase("10.250.1.0/24", w2CIDR)
	goodLogs := Logs{
		"ledger/deploy/phoenix-web-a": "2026-12-03T12:00:00Z archive=open\n",
		"ledger/deploy/phoenix-web-b": "2026-12-03T12:00:00Z archive=blocked\n",
	}
	startLogs := Logs{
		"ledger/deploy/phoenix-web-a": "2026-12-03T12:00:00Z archive=open\n",
		"ledger/deploy/phoenix-web-b": "2026-12-03T12:00:00Z archive=open\n",
	}

	// Positive cases
	RunCase(t, S, "reference solution", 0, []string{"PASS:"}, base, goodLogs)
	RunCase(t, S, "omitted protocol defaults to TCP", 0, []string{"PASS:"},
		Changed(base, map[string]any{
			"ledger/networkpolicies/archive-cidr": netpol("", nil, nil, refIngress("", []string{w2CIDR}, []Obj{{"port": 8080}})),
		}), goodLogs)
	RunCase(t, S, "different /24 assigned to worker2 dynamically", 0, []string{"PASS:"},
		makeBase("10.250.2.0/24", "10.250.1.0/24"), goodLogs)

	// Start state
	RunCase(t, S, "start state (no NetworkPolicy)", 1, []string{"there is no NetworkPolicy archive-cidr in ledger"},
		Changed(base, map[string]any{"ledger/networkpolicies/archive-cidr": nil}), startLogs)

	// Policy shortcuts
	RunCase(t, S, "podSelector shortcut instead of ipBlock", 1, []string{"uses podSelector or namespaceSelector"},
		Changed(base, map[string]any{
			"ledger/networkpolicies/archive-cidr": netpol("", nil, nil, []Obj{{
				"from":  []Obj{{"podSelector": Obj{"matchLabels": map[string]string{"app": "phoenix-web-a"}}}},
				"ports": []Obj{{"protocol": "TCP", "port": 8080}},
			}}),
		}), goodLogs)
	RunCase(t, S, "namespaceSelector shortcut instead of ipBlock", 1, []string{"uses podSelector or namespaceSelector"},
		Changed(base, map[string]any{
			"ledger/networkpolicies/archive-cidr": netpol("", nil, nil, []Obj{{
				"from":  []Obj{{"namespaceSelector": Obj{"matchLabels": map[string]string{"kubernetes.io/metadata.name": "ledger"}}}},
				"ports": []Obj{{"protocol": "TCP", "port": 8080}},
			}}),
		}), goodLogs)
	RunCase(t, S, "0.0.0.0/0 shortcut instead of cluster pod subnet", 1, []string{"allows 0.0.0.0/0"},
		Changed(base, map[string]any{
			"ledger/networkpolicies/archive-cidr": netpol("", nil, nil,
				refIngress("0.0.0.0/0", []string{w2CIDR}, []Obj{{"protocol": "TCP", "port": 8080}})),
		}), goodLogs)
	RunCase(t, S, "only worker1 /24 without cluster /16 and except", 1, []string{"ipBlock.cidr must be the cluster pod subnet 10.250.0.0/16"},
		Changed(base, map[string]any{
			"ledger/networkpolicies/archive-cidr": netpol("", nil, nil,
				refIngress("10.250.1.0/24", nil, []Obj{{"protocol": "TCP", "port": 8080}})),
		}), goodLogs)
	RunCase(t, S, "excluding only phoenix-web-b /32 pod IP instead of /24 PodCIDR", 1,
		[]string{"ipBlock.except must exclude the quarantined node's /24 PodCIDR (10.250.2.0/24)"},
		Changed(base, map[string]any{
			"ledger/networkpolicies/archive-cidr": netpol("", nil, nil,
				refIngress("", []string{"10.250.2.15/32"}, []Obj{{"protocol": "TCP", "port": 8080}})),
		}), goodLogs)
	RunCase(t, S, "cluster /16 without except list", 1,
		[]string{"ipBlock.except must exclude the quarantined node's /24 PodCIDR (10.250.2.0/24)"},
		Changed(base, map[string]any{
			"ledger/networkpolicies/archive-cidr": netpol("", nil, nil,
				refIngress("", nil, []Obj{{"protocol": "TCP", "port": 8080}})),
		}), goodLogs)
	RunCase(t, S, "second from entry missing except", 1,
		[]string{"ipBlock.except must exclude the quarantined node's /24 PodCIDR (10.250.2.0/24)"},
		Changed(base, map[string]any{
			"ledger/networkpolicies/archive-cidr": netpol("", nil, nil, []Obj{{
				"from": []Obj{
					{"ipBlock": Obj{"cidr": "10.250.0.0/16", "except": []string{w2CIDR}}},
					{"ipBlock": Obj{"cidr": "10.250.0.0/16"}},
				},
				"ports": []Obj{{"protocol": "TCP", "port": 8080}},
			}}),
		}), goodLogs)
	RunCase(t, S, "wrong podSelector selecting all pods", 1, []string{"must select app=phoenix-archive pods"},
		Changed(base, map[string]any{
			"ledger/networkpolicies/archive-cidr": netpol("", Obj{}, nil,
				refIngress("", []string{w2CIDR}, []Obj{{"protocol": "TCP", "port": 8080}})),
		}), goodLogs)
	RunCase(t, S, "missing Ingress policyType", 1, []string{"does not include Ingress in policyTypes"},
		Changed(base, map[string]any{
			"ledger/networkpolicies/archive-cidr": netpol("", nil, []string{"Egress"},
				refIngress("", []string{w2CIDR}, []Obj{{"protocol": "TCP", "port": 8080}})),
		}), goodLogs)
	RunCase(t, S, "missing port restriction", 1, []string{"does not restrict ingress to TCP port 8080"},
		Changed(base, map[string]any{
			"ledger/networkpolicies/archive-cidr": netpol("", nil, nil, refIngress("", []string{w2CIDR}, nil)),
		}), goodLogs)
	RunCase(t, S, "wrong port 9090", 1, []string{"must allow only TCP port 8080"},
		Changed(base, map[string]any{
			"ledger/networkpolicies/archive-cidr": netpol("", nil, nil,
				refIngress("", []string{w2CIDR}, []Obj{{"protocol": "TCP", "port": 9090}})),
		}), goodLogs)
	RunCase(t, S, "extra NetworkPolicy in ledger", 1, []string{"extra NetworkPolicy object(s) present in ledger"},
		Changed(base, map[string]any{"ledger/networkpolicies/allow-all": netpol("allow-all", nil, nil, nil)}), goodLogs)
	RunCase(t, S, "CiliumNetworkPolicy added in ledger", 1, []string{"CiliumNetworkPolicy object(s) present in ledger"},
		Changed(base, map[string]any{"ledger/ciliumnetworkpolicy/extra": Obj{"metadata": Meta("extra", WithNS("ledger"), WithoutNonce())}}), goodLogs)
	RunCase(t, S, "CiliumClusterwideNetworkPolicy added", 1, []string{"CiliumClusterwideNetworkPolicy object(s) present"},
		Changed(base, map[string]any{"default/ciliumclusterwidenetworkpolicy/extra": Obj{"metadata": Meta("extra", WithoutNonce())}}), goodLogs)

	// Live caller & readiness failures
	RunCase(t, S, "phoenix-web-a blocked", 1, []string{"phoenix-web-a (on the healthy worker) cannot reach phoenix-archive"},
		base, WithLogs(goodLogs, Logs{"ledger/deploy/phoenix-web-a": "2026-12-03T12:00:00Z archive=blocked\n"}))
	RunCase(t, S, "phoenix-web-b still open", 1, []string{"phoenix-web-b (on quarantined kind-worker2) still reaches phoenix-archive"},
		base, WithLogs(goodLogs, Logs{"ledger/deploy/phoenix-web-b": "2026-12-03T12:00:00Z archive=open\n"}))
	RunCase(t, S, "phoenix-archive NotReady", 1, []string{"phoenix-archive is no longer Ready"},
		Changed(base, map[string]any{"ledger/deployments/phoenix-archive": deploy("phoenix-archive", 2, 1, 0, true)}), goodLogs)

	// Collateral checks
	RunCase(t, S, "Deployment phoenix-web-b edited", 1, []string{"Deployment phoenix-web-b in ledger was edited"},
		Changed(base, map[string]any{"ledger/deployments/phoenix-web-b": deploy("phoenix-web-b", 3, 1, 1, true)}), goodLogs)
	RunCase(t, S, "Deployment phoenix-archive missing", 1, []string{"Deployment phoenix-archive in ledger is not the one that was deployed"},
		Changed(base, map[string]any{"ledger/deployments/phoenix-archive": nil}), goodLogs)
	RunCase(t, S, "Service phoenix-archive modified", 1, []string{"Service phoenix-archive in ledger was changed"},
		Changed(base, map[string]any{"ledger/services/phoenix-archive": svc(9090)}), goodLogs)
	RunCase(t, S, "Cilium DaemonSet degraded (2 of 3 ready)", 1, []string{"the Cilium agent"},
		Changed(base, map[string]any{"kube-system/daemonsets/cilium": Obj{
			"metadata": Meta("cilium", WithNS("kube-system"), WithoutNonce()),
			"status":   Obj{"numberReady": 2, "desiredNumberScheduled": 3},
		}}), goodLogs)
}
