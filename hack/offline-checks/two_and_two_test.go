package offlinechecks

import (
	"fmt"
	"maps"
	"testing"
)

func TestTwoAndTwo(t *testing.T) {
	t.Parallel()

	const (
		S       = "k8s/scheduling/two-and-two"
		zones   = "w1=zone-a w2=zone-b "
		rollout = "rollout status*\t\n"
	)

	node := func(name, zone string, controlPlane bool) Obj {
		labels := map[string]string{"kubernetes.io/hostname": name}
		if zone != "" {
			labels["topology.kubernetes.io/zone"] = zone
		}
		if controlPlane {
			labels["node-role.kubernetes.io/control-plane"] = ""
		}
		return Obj{"metadata": Meta(name, WithoutNonce(), WithLabels(labels))}
	}

	type constraintOpts struct {
		skew        int
		key         string
		when        string
		app         string
		noKeys      bool
		expressions []Obj
	}
	constraint := func(o constraintOpts) Obj {
		skew := o.skew
		if skew == 0 {
			skew = 1
		}
		key := o.key
		if key == "" {
			key = "topology.kubernetes.io/zone"
		}
		when := o.when
		if when == "" {
			when = "DoNotSchedule"
		}
		app := o.app
		if app == "" {
			app = "phoenix-api"
		}
		c := Obj{"maxSkew": skew, "topologyKey": key, "whenUnsatisfiable": when}
		if o.expressions != nil {
			c["labelSelector"] = Obj{"matchExpressions": o.expressions}
		} else {
			c["labelSelector"] = Obj{"matchLabels": map[string]string{"app": app}}
		}
		if !o.noKeys {
			c["matchLabelKeys"] = []string{"pod-template-hash"}
		}
		return c
	}

	type deployOpts struct {
		constraints []Obj
		replicas    int
		image       string
		noNonce     bool
		extraPod    Obj
	}
	deploy := func(o deployOpts) Obj {
		replicas := o.replicas
		if replicas == 0 {
			replicas = 4
		}
		image := o.image
		if image == "" {
			image = "registry.k8s.io/e2e-test-images/agnhost:2.57"
		}
		spec := Obj{
			"containers": []Obj{{
				"name":  "server",
				"image": image,
				"args":  []string{"netexec", "--http-port=8080"},
			}},
		}
		if len(o.constraints) > 0 {
			spec["topologySpreadConstraints"] = o.constraints
		}
		maps.Copy(spec, o.extraPod)
		opts := []MetaOpt{WithNS("ledger"), WithGen(3)}
		if o.noNonce {
			opts = append(opts, WithoutNonce())
		}
		return Obj{
			"metadata": Meta("phoenix-api", opts...),
			"spec": Obj{
				"replicas": replicas,
				"template": Obj{
					"metadata": Obj{"labels": map[string]string{"app": "phoenix-api"}},
					"spec":     spec,
				},
			},
			"status": Obj{"replicas": replicas, "updatedReplicas": replicas, "availableReplicas": replicas},
		}
	}

	pods := func(nodes, terminating []string) Objs {
		out := Objs{}
		for i, n := range nodes {
			name := fmt.Sprintf("phoenix-api-%d", i)
			out["ledger/pods/"+name] = Obj{
				"metadata": Meta(name, WithNS("ledger"), WithoutNonce(), WithLabels(map[string]string{"app": "phoenix-api"})),
				"spec":     Obj{"nodeName": n},
			}
		}
		for i, n := range terminating {
			name := fmt.Sprintf("phoenix-api-old-%d", i)
			m := Meta(name, WithNS("ledger"), WithoutNonce(), WithLabels(map[string]string{"app": "phoenix-api"}))
			m["deletionTimestamp"] = "2026-11-30T12:00:00Z"
			out["ledger/pods/"+name] = Obj{"metadata": m, "spec": Obj{"nodeName": n}}
		}
		return out
	}

	state := func(dep Obj, placed, extraNodes Objs) Objs {
		s := Objs{
			"_/namespaces/ledger": {
				"metadata": Meta("ledger", WithAnnotations(map[string]string{
					"ledger.internal/zones": SHA256Hex(Nonce + ":" + zones),
				})),
			},
			"_/nodes/cp":                     node("cp", "", true),
			"_/nodes/w1":                     node("w1", "zone-a", false),
			"_/nodes/w2":                     node("w2", "zone-b", false),
			"ledger/deployments/phoenix-api": dep,
		}
		maps.Copy(s, placed)
		maps.Copy(s, extraNodes)
		return s
	}

	twoTwo := pods([]string{"w1", "w1", "w2", "w2"}, nil)

	RunCase(t, S, "the reference solution", 0, []string{"PASS: phoenix-api is spread over the zones"},
		state(deploy(deployOpts{constraints: []Obj{constraint(constraintOpts{})}}), twoTwo, nil), nil, WithTable(rollout))
	RunCase(t, S, "the start state", 1, []string{"has no topologySpreadConstraints"},
		state(deploy(deployOpts{}), pods([]string{"w1", "w1", "w1", "w1"}, nil), nil), nil, WithTable(rollout))
	RunCase(t, S, "two Pods deleted by hand, no constraint", 1, []string{"has no topologySpreadConstraints"},
		state(deploy(deployOpts{}), twoTwo, nil), nil, WithTable(rollout))
	RunCase(t, S, "ScheduleAnyway", 1, []string{"the constraint says ScheduleAnyway"},
		state(deploy(deployOpts{constraints: []Obj{constraint(constraintOpts{when: "ScheduleAnyway"})}}), twoTwo, nil), nil, WithTable(rollout))
	RunCase(t, S, "maxSkew 2", 1, []string{"the constraint must be maxSkew 1"},
		state(deploy(deployOpts{constraints: []Obj{constraint(constraintOpts{skew: 2})}}), twoTwo, nil), nil, WithTable(rollout))
	RunCase(t, S, "over hostnames instead of zones", 1, []string{"the constraint must be maxSkew 1"},
		state(deploy(deployOpts{constraints: []Obj{constraint(constraintOpts{key: "kubernetes.io/hostname"})}}), twoTwo, nil), nil, WithTable(rollout))
	RunCase(t, S, "a selector for other Pods", 1, []string{"labelSelector does not select phoenix-api's Pods"},
		state(deploy(deployOpts{constraints: []Obj{constraint(constraintOpts{app: "phoenix-web"})}}), twoTwo, nil), nil, WithTable(rollout))
	RunCase(t, S, "the selector as an expression", 0, []string{"PASS"},
		state(deploy(deployOpts{constraints: []Obj{constraint(constraintOpts{
			expressions: []Obj{{"key": "app", "operator": "In", "values": []string{"phoenix-api"}}},
		})}}), twoTwo, nil), nil, WithTable(rollout))
	RunCase(t, S, "two constraints", 1, []string{"more than one topology spread constraint"},
		state(deploy(deployOpts{constraints: []Obj{constraint(constraintOpts{}), constraint(constraintOpts{key: "kubernetes.io/hostname"})}}), twoTwo, nil), nil, WithTable(rollout))
	RunCase(t, S, "right constraint, three and one", 1, []string{"stand zone-a:3 zone-b:1, not two and two"},
		state(deploy(deployOpts{constraints: []Obj{constraint(constraintOpts{noKeys: true})}}), pods([]string{"w1", "w1", "w1", "w2"}, nil), nil), nil, WithTable(rollout))
	RunCase(t, S, "two and two beside a Pod that is terminating", 0, []string{"PASS"},
		state(deploy(deployOpts{constraints: []Obj{constraint(constraintOpts{})}}), pods([]string{"w1", "w2", "w1", "w2"}, []string{"w1"}), nil), nil, WithTable(rollout))
	RunCase(t, S, "a node selector per zone", 1, []string{"names nodes (nodeName, nodeSelector or affinity)"},
		state(deploy(deployOpts{
			constraints: []Obj{constraint(constraintOpts{})},
			extraPod:    Obj{"nodeSelector": map[string]string{"topology.kubernetes.io/zone": "zone-b"}},
		}), twoTwo, nil), nil, WithTable(rollout))
	RunCase(t, S, "node affinity", 1, []string{"names nodes (nodeName, nodeSelector or affinity)"},
		state(deploy(deployOpts{
			constraints: []Obj{constraint(constraintOpts{})},
			extraPod:    Obj{"affinity": Obj{"nodeAffinity": Obj{"requiredDuringSchedulingIgnoredDuringExecution": Obj{"nodeSelectorTerms": []Obj{}}}}},
		}), twoTwo, nil), nil, WithTable(rollout))
	RunCase(t, S, "the nodes relabelled", 1, []string{"the workers' zone labels were changed (now: w1=zone-a w2=zone-a)"},
		state(deploy(deployOpts{constraints: []Obj{constraint(constraintOpts{})}}), twoTwo, Objs{"_/nodes/w2": node("w2", "zone-a", false)}), nil, WithTable(rollout))
	RunCase(t, S, "another image", 1, []string{"image or arguments were changed"},
		state(deploy(deployOpts{constraints: []Obj{constraint(constraintOpts{})}, image: "registry.k8s.io/e2e-test-images/agnhost:2.50"}), twoTwo, nil), nil, WithTable(rollout))
	RunCase(t, S, "scaled to two", 1, []string{"was scaled to 2 replicas"},
		state(deploy(deployOpts{constraints: []Obj{constraint(constraintOpts{})}, replicas: 2}), pods([]string{"w1", "w2"}, nil), nil), nil, WithTable(rollout))
	RunCase(t, S, "the Deployment recreated", 1, []string{"is not the one that was deployed"},
		state(deploy(deployOpts{constraints: []Obj{constraint(constraintOpts{})}, noNonce: true}), twoTwo, nil), nil, WithTable(rollout))
	RunCase(t, S, "the rollout has not finished", 1, []string{"the rollout of phoenix-api has not finished"},
		state(deploy(deployOpts{constraints: []Obj{constraint(constraintOpts{})}}), twoTwo, nil), nil, WithTable("rollout status*\t!1\n"))
}
