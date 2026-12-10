package offlinechecks

import (
	"fmt"
	"testing"
)

func TestExposeWithIPPool(t *testing.T) {
	t.Parallel()

	const (
		S   = "k8s/networking/expose-with-ip-pool"
		cp  = "sev-test-control-plane"
		e1  = "sev-test-worker"
		e2  = "sev-test-worker2"
		vip = "198.51.100.240"
	)

	h := func(name string) string {
		return SHA256Hex(Nonce + ":" + name)
	}

	node := func(name string, labels map[string]string) Obj {
		opts := []MetaOpt{WithoutNonce()}
		if len(labels) > 0 {
			opts = append(opts, WithLabels(labels))
		}
		return Obj{"metadata": Meta(name, opts...)}
	}

	deploy := func(name, ns string, gen, replicas, avail int, nonce bool) Obj {
		opts := []MetaOpt{WithNS(ns), WithGen(gen)}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{
			"metadata": Meta(name, opts...),
			"spec":     Obj{"replicas": replicas},
			"status":   Obj{"availableReplicas": avail},
		}
	}

	svc := func(name, typ string, port int, target any, proto string, labels map[string]string, nonce bool, selector map[string]string, extIPs []string, lbIP string) Obj {
		opts := []MetaOpt{WithNS("ledger")}
		if !nonce {
			opts = append(opts, WithoutNonce())
		}
		if len(labels) > 0 {
			opts = append(opts, WithLabels(labels))
		}
		if selector == nil {
			selector = map[string]string{"app": "phoenix-api"}
		}
		spec := Obj{
			"type":     typ,
			"selector": selector,
			"ports":    []Obj{{"name": "http", "port": port, "targetPort": target, "protocol": proto}},
		}
		if len(extIPs) > 0 {
			spec["externalIPs"] = extIPs
		}
		obj := Obj{
			"metadata": Meta(name, opts...),
			"spec":     spec,
		}
		if lbIP != "" {
			obj["status"] = Obj{"loadBalancer": Obj{"ingress": []Obj{{"ip": lbIP}}}}
		}
		return obj
	}

	pool := func(name string, blocks []Obj, selector Obj, disabled bool, conflict string) Obj {
		if name == "" {
			name = "ledger-pool"
		}
		if blocks == nil {
			blocks = []Obj{{"cidr": "198.51.100.240/28"}}
		}
		if conflict == "" {
			conflict = "False"
		}
		spec := Obj{
			"blocks":   blocks,
			"disabled": disabled,
		}
		if selector != nil {
			spec["serviceSelector"] = selector
		}
		return Obj{
			"metadata": Meta(name, WithoutNonce()),
			"spec":     spec,
			"status":   Obj{"conditions": []Obj{{"type": "cilium.io/PoolConflict", "status": conflict}}},
		}
	}

	l2 := func(name string, lb bool, ifaces []string, nodeSel, svcSel Obj) Obj {
		if name == "" {
			name = "ledger-l2"
		}
		spec := Obj{"loadBalancerIPs": lb}
		if ifaces != nil {
			spec["interfaces"] = ifaces
		}
		if nodeSel != nil {
			spec["nodeSelector"] = nodeSel
		}
		if svcSel != nil {
			spec["serviceSelector"] = svcSel
		}
		return Obj{"metadata": Meta(name, WithoutNonce()), "spec": spec}
	}

	lease := func(name, holder string) Obj {
		return Obj{"metadata": Meta(name, WithNS("kube-system"), WithoutNonce()), "spec": Obj{"holderIdentity": holder}}
	}

	ciliumPod := func(name, nodeName string) Obj {
		return Obj{
			"metadata": Meta(name, WithNS("kube-system"), WithoutNonce(), WithLabels(map[string]string{"k8s-app": "cilium"})),
			"spec":     Obj{"nodeName": nodeName},
		}
	}

	solved := Objs{
		"_/namespaces/ledger": {
			"metadata": Meta("ledger", WithAnnotations(map[string]string{
				"ledger.internal/cp-node": h(cp),
				"ledger.internal/edge-1":  h(e1),
				"ledger.internal/edge-2":  h(e2),
			})),
		},
		"_/nodes/" + cp:                           node(cp, map[string]string{"node-role.kubernetes.io/control-plane": ""}),
		"_/nodes/" + e1:                           node(e1, map[string]string{"role": "edge"}),
		"_/nodes/" + e2:                           node(e2, map[string]string{"role": "edge"}),
		"ledger/deployments/phoenix-api":          deploy("phoenix-api", "ledger", 2, 2, 2, true),
		"ledger/deployments/wren-probe":           deploy("wren-probe", "ledger", 2, 1, 1, true),
		"ledger/services/phoenix-api":             svc("phoenix-api", "ClusterIP", 8080, 8080, "TCP", nil, true, nil, nil, ""),
		"ledger/services/phoenix-internal":        svc("phoenix-internal", "LoadBalancer", 8080, 8080, "TCP", nil, true, nil, nil, ""),
		"ledger/services/phoenix-edge":            svc("phoenix-edge", "LoadBalancer", 80, 8080, "TCP", map[string]string{"expose": "external"}, false, nil, nil, vip),
		"kube-system/daemonsets/cilium":           {"metadata": Meta("cilium", WithNS("kube-system"), WithoutNonce()), "status": Obj{"numberReady": 3}},
		"kube-system/deployments/cilium-operator": deploy("cilium-operator", "kube-system", 2, 1, 1, false),
		"kube-system/configmaps/cilium-config": {
			"metadata": Meta("cilium-config", WithNS("kube-system"), WithoutNonce()),
			"data": Obj{
				"enable-l2-announcements": "true",
				"kube-proxy-replacement":  "true",
				"enable-lb-ipam":          "true",
			},
		},
		"kube-system/pods/cilium-cp":                               ciliumPod("cilium-cp", cp),
		"kube-system/pods/cilium-e1":                               ciliumPod("cilium-e1", e1),
		"kube-system/pods/cilium-e2":                               ciliumPod("cilium-e2", e2),
		"kube-system/leases/cilium-l2announce-ledger.phoenix-edge": lease("cilium-l2announce-ledger.phoenix-edge", e2),
		"_/ciliumloadbalancerippools/ledger-pool":                  pool("", nil, Obj{"matchLabels": map[string]string{"expose": "external"}}, false, ""),
		"_/ciliuml2announcementpolicies/ledger-l2": l2("", true,
			[]string{"^eth0$"},
			Obj{"matchLabels": map[string]string{"role": "edge"}},
			Obj{"matchLabels": map[string]string{"expose": "external"}},
		),
	}

	okTable := fmt.Sprintf(
		"*exec cilium-e2 *db/show l2-announce*\tIP               NetworkInterface\\n%s   eth0\\n\n"+
			"*exec cilium-e1 *db/show l2-announce*\tIP               NetworkInterface\\n\n"+
			"*exec cilium-cp *db/show l2-announce*\tIP               NetworkInterface\\n\n"+
			"*exec deploy/wren-probe *http://%s/hostname*\tphoenix-api-7f8b-abcde\n",
		vip, vip,
	)

	RunCase(t, S, "the reference solution", 0, []string{fmt.Sprintf("PASS: phoenix-edge is assigned %s from 198.51.100.240/28", vip)},
		solved, nil, WithTable(okTable))

	RunCase(t, S, "start/stop block inside 198.51.100.240/28 and targetPort http", 0, []string{"PASS:"},
		Changed(solved, map[string]any{
			"ledger/services/phoenix-edge": svc("phoenix-edge", "LoadBalancer", 80, "http", "TCP", map[string]string{"expose": "external"}, false, nil, nil, vip),
			"_/ciliumloadbalancerippools/ledger-pool": pool("",
				[]Obj{{"start": "198.51.100.241", "stop": "198.51.100.250"}},
				Obj{"matchLabels": map[string]string{"expose": "external"}}, false, "",
			),
		}), nil, WithTable(okTable))

	RunCase(t, S, "matchExpressions selectors on pool and L2 policy", 0, []string{"PASS:"},
		Changed(solved, map[string]any{
			"_/ciliumloadbalancerippools/ledger-pool": pool("", nil,
				Obj{"matchExpressions": []Obj{{"key": "expose", "operator": "In", "values": []string{"external"}}}}, false, "",
			),
			"_/ciliuml2announcementpolicies/ledger-l2": l2("", true,
				[]string{"eth0"},
				Obj{"matchExpressions": []Obj{{"key": "role", "operator": "In", "values": []string{"edge"}}}},
				Obj{"matchExpressions": []Obj{{"key": "expose", "operator": "In", "values": []string{"external"}}}},
			),
		}), nil, WithTable(okTable))

	RunCase(t, S, "the start state (none of the three objects exist)", 1,
		[]string{
			"there is no Service named phoenix-edge",
			"there is no CiliumLoadBalancerIPPool named ledger-pool",
			"there is no CiliumL2AnnouncementPolicy named ledger-l2",
		},
		Changed(solved, map[string]any{
			"ledger/services/phoenix-edge":                             nil,
			"_/ciliumloadbalancerippools/ledger-pool":                  nil,
			"_/ciliuml2announcementpolicies/ledger-l2":                 nil,
			"kube-system/leases/cilium-l2announce-ledger.phoenix-edge": nil,
		}), nil, WithTable(okTable))

	RunCase(t, S, "pool has no serviceSelector and phoenix-internal gets an IP", 1,
		[]string{
			"Service phoenix-internal was assigned external IP",
			"CiliumLoadBalancerIPPool ledger-pool has no spec.serviceSelector",
		},
		Changed(solved, map[string]any{
			"ledger/services/phoenix-internal":        svc("phoenix-internal", "LoadBalancer", 8080, 8080, "TCP", nil, true, nil, nil, "198.51.100.241"),
			"_/ciliumloadbalancerippools/ledger-pool": pool("", nil, nil, false, ""),
		}), nil, WithTable(okTable))

	RunCase(t, S, "pool CIDR wider than 198.51.100.240/28 (/24)", 1,
		[]string{"spec.blocks must allocate strictly within 198.51.100.240/28"},
		Changed(solved, map[string]any{
			"_/ciliumloadbalancerippools/ledger-pool": pool("",
				[]Obj{{"cidr": "198.51.100.0/24"}},
				Obj{"matchLabels": map[string]string{"expose": "external"}}, false, "",
			),
		}), nil, WithTable(okTable))

	RunCase(t, S, "pool disabled", 1, []string{"ledger-pool is disabled"},
		Changed(solved, map[string]any{
			"_/ciliumloadbalancerippools/ledger-pool": pool("", nil,
				Obj{"matchLabels": map[string]string{"expose": "external"}}, true, "",
			),
		}), nil, WithTable(okTable))

	RunCase(t, S, "L2 policy sets externalIPs instead of loadBalancerIPs", 1,
		[]string{"must set spec.loadBalancerIPs: true"},
		Changed(solved, map[string]any{
			"_/ciliuml2announcementpolicies/ledger-l2": l2("", false,
				[]string{"^eth0$"},
				Obj{"matchLabels": map[string]string{"role": "edge"}},
				Obj{"matchLabels": map[string]string{"expose": "external"}},
			),
		}), nil, WithTable(okTable))

	RunCase(t, S, "L2 policy omits nodeSelector (lets control-plane announce)", 1,
		[]string{"must restrict spec.nodeSelector to nodes labelled role=edge"},
		Changed(solved, map[string]any{
			"_/ciliuml2announcementpolicies/ledger-l2": l2("", true,
				[]string{"^eth0$"},
				nil,
				Obj{"matchLabels": map[string]string{"expose": "external"}},
			),
		}), nil, WithTable(okTable))

	RunCase(t, S, "L2 policy omits serviceSelector", 1,
		[]string{"must restrict spec.serviceSelector to Services labelled expose=external"},
		Changed(solved, map[string]any{
			"_/ciliuml2announcementpolicies/ledger-l2": l2("", true,
				[]string{"^eth0$"},
				Obj{"matchLabels": map[string]string{"role": "edge"}},
				nil,
			),
		}), nil, WithTable(okTable))

	RunCase(t, S, "L2 policy omits interfaces", 1,
		[]string{"must list interface eth0 under spec.interfaces"},
		Changed(solved, map[string]any{
			"_/ciliuml2announcementpolicies/ledger-l2": l2("", true,
				[]string{},
				Obj{"matchLabels": map[string]string{"role": "edge"}},
				Obj{"matchLabels": map[string]string{"expose": "external"}},
			),
		}), nil, WithTable(okTable))

	RunCase(t, S, "phoenix-edge uses manual spec.externalIPs", 1,
		[]string{"Service phoenix-edge sets spec.externalIPs"},
		Changed(solved, map[string]any{
			"ledger/services/phoenix-edge": svc("phoenix-edge", "LoadBalancer", 80, 8080, "TCP",
				map[string]string{"expose": "external"}, false, nil, []string{vip}, vip),
		}), nil, WithTable(okTable))

	RunCase(t, S, "phoenix-edge has wrong port (8080 instead of 80)", 1,
		[]string{"must expose TCP port 80 targeting port 8080"},
		Changed(solved, map[string]any{
			"ledger/services/phoenix-edge": svc("phoenix-edge", "LoadBalancer", 8080, 8080, "TCP",
				map[string]string{"expose": "external"}, false, nil, nil, vip),
		}), nil, WithTable(okTable))

	RunCase(t, S, "L2 Lease held by control-plane instead of edge node", 1,
		[]string{fmt.Sprintf("L2 announcement Lease is held by %s instead of an edge node", cp)},
		Changed(solved, map[string]any{
			"kube-system/leases/cilium-l2announce-ledger.phoenix-edge": lease("cilium-l2announce-ledger.phoenix-edge", cp),
		}), nil, WithTable(okTable))

	noL2Table := fmt.Sprintf(
		"*exec cilium-e2 *db/show l2-announce*\tIP               NetworkInterface\\n\n"+
			"*exec cilium-cp *db/show l2-announce*\tIP               NetworkInterface\\n\n"+
			"*exec deploy/wren-probe *http://%s/hostname*\tphoenix-api-7f8b-abcde\n",
		vip,
	)
	RunCase(t, S, "Cilium on holder is not announcing VIP on eth0", 1,
		[]string{fmt.Sprintf("Cilium on %s is not announcing %s on eth0", e2, vip)},
		solved, nil, WithTable(noL2Table))

	cpLeakTable := fmt.Sprintf(
		"*exec cilium-e2 *db/show l2-announce*\tIP               NetworkInterface\\n%s   eth0\\n\n"+
			"*exec cilium-cp *db/show l2-announce*\tIP               NetworkInterface\\n%s   eth0\\n\n"+
			"*exec deploy/wren-probe *http://%s/hostname*\tphoenix-api-7f8b-abcde\n",
		vip, vip, vip,
	)
	RunCase(t, S, "control-plane also announcing VIP in L2 table", 1,
		[]string{fmt.Sprintf("control-plane node %s is announcing %s over L2", cp, vip)},
		solved, nil, WithTable(cpLeakTable))

	httpFailTable := fmt.Sprintf(
		"*exec cilium-e2 *db/show l2-announce*\tIP               NetworkInterface\\n%s   eth0\\n\n"+
			"*exec cilium-cp *db/show l2-announce*\tIP               NetworkInterface\\n\n"+
			"*exec deploy/wren-probe *http://%s/hostname*\t!1\n",
		vip, vip,
	)
	RunCase(t, S, "HTTP probe to VIP does not reach phoenix-api", 1,
		[]string{"did not reach a phoenix-api pod"},
		solved, nil, WithTable(httpFailTable))

	RunCase(t, S, "role=edge added to control-plane", 1,
		[]string{"node label role=edge must remain on"},
		Changed(solved, map[string]any{"_/nodes/" + cp: node(cp, map[string]string{"role": "edge"})}), nil, WithTable(okTable))

	RunCase(t, S, "Service phoenix-api modified", 1,
		[]string{"Service phoenix-api was changed or recreated"},
		Changed(solved, map[string]any{"ledger/services/phoenix-api": svc("phoenix-api", "LoadBalancer", 8080, 8080, "TCP", nil, true, nil, nil, "")}),
		nil, WithTable(okTable))

	RunCase(t, S, "cilium-config altered", 1,
		[]string{"cilium-config was changed"},
		Changed(solved, map[string]any{"kube-system/configmaps/cilium-config": Obj{
			"metadata": Meta("cilium-config", WithNS("kube-system"), WithoutNonce()),
			"data":     Obj{"enable-l2-announcements": "false", "kube-proxy-replacement": "true", "enable-lb-ipam": "true"},
		}}), nil, WithTable(okTable))
}
