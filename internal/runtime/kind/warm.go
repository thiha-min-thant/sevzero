package kind

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"go.yaml.in/yaml/v3"

	"github.com/thiha-min-thant/sevzero/internal/runtime"
	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

// resetTimeout bounds namespace listing and deletion when resetting a shared
// warm cluster between scenarios.
const resetTimeout = 60 * time.Second

// systemNamespaces are preserved when resetting a shared warm cluster between
// scenarios. Every other namespace is deleted and waited on until terminated.
//
// Cluster-scoped resources (ClusterRole, ClusterRoleBinding, PV, CRD,
// StorageClass) are intentionally left untouched so kind's own system
// components cannot be broken; scenarios that need custom networking, extra
// nodes, or control-plane mutations run in isolated clusters instead (see
// WarmCompatible).
var systemNamespaces = map[string]bool{
	"default":            true,
	"kube-system":        true,
	"kube-public":        true,
	"kube-node-lease":    true,
	"local-path-storage": true,
}

// IsSharedCluster reports whether sess is attached to a shared warm kind
// cluster rather than its own throwaway cluster.
func IsSharedCluster(sess *session.Session) bool {
	return sess != nil && sess.Runtime[keySharedCluster] == "true"
}

// SharedClusterName returns the cluster name recorded on sess if it is
// attached to a shared warm cluster, or empty otherwise.
func SharedClusterName(sess *session.Session) string {
	if !IsSharedCluster(sess) {
		return ""
	}
	return sess.Runtime[keyCluster]
}

// WarmCompatible reports whether spec can safely run on a shared single-node
// warm kind cluster, along with a short human-readable reason when it cannot.
//
// A scenario is warm-cluster-compatible only when:
//   - it is a Kubernetes scenario (track == k8s)
//   - it is not a control-plane topic scenario (which mutates static pods,
//     etcd, or kubelet on the shared node)
//   - its cluster.yaml either does not exist or describes only a default
//     single-node control-plane kind cluster with no custom networking,
//     extra nodes, mounts, port mappings, patches, or feature gates.
func WarmCompatible(spec *scenario.Spec) (bool, string) {
	if spec == nil {
		return false, "missing scenario spec"
	}
	if spec.Track != scenario.TrackK8s {
		return false, "non-Kubernetes scenario"
	}
	if spec.Topic == "control-plane" {
		return false, "control-plane scenario requires an isolated cluster"
	}

	clusterFile := spec.Path(scenario.FileCluster)
	data, err := os.ReadFile(clusterFile)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return true, ""
		}
		return false, fmt.Sprintf("unreadable %s", scenario.FileCluster)
	}

	var raw map[string]any
	if err := yaml.Unmarshal(data, &raw); err != nil {
		return false, fmt.Sprintf("invalid %s", scenario.FileCluster)
	}
	for k := range raw {
		switch k {
		case "kind", "apiVersion", "name", "nodes", "networking":
		default:
			return false, fmt.Sprintf("custom cluster.yaml field %q", k)
		}
	}

	var cfg struct {
		Networking *struct {
			DisableDefaultCNI bool     `yaml:"disableDefaultCNI"`
			KubeProxyMode     string   `yaml:"kubeProxyMode"`
			PodSubnet         string   `yaml:"podSubnet"`
			ServiceSubnet     string   `yaml:"serviceSubnet"`
			IPFamily          string   `yaml:"ipFamily"`
			APIServerAddress  string   `yaml:"apiServerAddress"`
			APIServerPort     int      `yaml:"apiServerPort"`
			DNSSearch         []string `yaml:"dnsSearch"`
		} `yaml:"networking"`
		Nodes []struct {
			Role                         string            `yaml:"role"`
			Image                        string            `yaml:"image"`
			ExtraMounts                  []any             `yaml:"extraMounts"`
			ExtraPortMappings            []any             `yaml:"extraPortMappings"`
			KubeadmConfigPatches         []string          `yaml:"kubeadmConfigPatches"`
			KubeadmConfigPatchesJSON6902 []any             `yaml:"kubeadmConfigPatchesJSON6902"`
			Labels                       map[string]string `yaml:"labels"`
		} `yaml:"nodes"`
	}
	if err := yaml.Unmarshal(data, &cfg); err != nil {
		return false, fmt.Sprintf("invalid %s", scenario.FileCluster)
	}

	if cfg.Networking != nil {
		n := cfg.Networking
		if n.DisableDefaultCNI || n.KubeProxyMode != "" || n.PodSubnet != "" || n.ServiceSubnet != "" ||
			n.IPFamily != "" || n.APIServerAddress != "" || n.APIServerPort != 0 || len(n.DNSSearch) > 0 {
			return false, "custom cluster networking"
		}
	}
	if len(cfg.Nodes) > 1 {
		return false, "multi-node cluster"
	}
	if len(cfg.Nodes) == 1 {
		n := cfg.Nodes[0]
		if n.Role != "" && n.Role != "control-plane" {
			return false, fmt.Sprintf("custom node role %q", n.Role)
		}
		if len(n.ExtraMounts) > 0 || len(n.ExtraPortMappings) > 0 ||
			len(n.KubeadmConfigPatches) > 0 || len(n.KubeadmConfigPatchesJSON6902) > 0 ||
			len(n.Labels) > 0 {
			return false, "custom node configuration"
		}
	}
	return true, ""
}

// CreateWarmCluster provisions a default single-node kind cluster for a warm
// mock sitting and writes its private kubeconfig to kubeconfig. ~/.kube/config
// is never read or written.
func (r *Runtime) CreateWarmCluster(ctx context.Context, name, kubeconfig string) error {
	if name == "" || kubeconfig == "" {
		return fmt.Errorf("warm cluster name and kubeconfig are required")
	}
	if err := os.MkdirAll(filepath.Dir(kubeconfig), 0o700); err != nil {
		return fmt.Errorf("create warm kubeconfig directory: %w", err)
	}

	fmt.Fprintf(r.out, "creating warm kind cluster %s (this takes a minute)\n", name)
	res, err := r.run(ctx, command{
		name: r.kind,
		args: []string{"create", "cluster", "--name", name, "--kubeconfig", kubeconfig, "--wait", createWait},
		env:  r.scriptEnv(name, kubeconfig, "", nil),
	}, r.out)
	if err != nil {
		r.deleteWarmTeardown(ctx, name, kubeconfig)
		return fmt.Errorf("kind create warm cluster: %w", err)
	}
	if res.exitCode != 0 {
		r.deleteWarmTeardown(ctx, name, kubeconfig)
		return fmt.Errorf("kind create warm cluster exited %d:\n%s", res.exitCode, tail(res.stderr+res.stdout))
	}
	if err := os.Chmod(kubeconfig, 0o600); err != nil && !errors.Is(err, os.ErrNotExist) {
		r.deleteWarmTeardown(ctx, name, kubeconfig)
		return fmt.Errorf("protect warm kubeconfig: %w", err)
	}
	return nil
}

func (r *Runtime) deleteWarmTeardown(ctx context.Context, name, kubeconfig string) {
	tctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), teardownTimeout)
	defer cancel()
	_ = r.DeleteWarmCluster(tctx, name, kubeconfig)
}

// DeleteWarmCluster tears down a shared warm kind cluster and removes its
// private kubeconfig and kube-cache directory. Safe to call more than once.
func (r *Runtime) DeleteWarmCluster(ctx context.Context, name, kubeconfig string) error {
	if name == "" {
		return nil
	}
	args := []string{"delete", "cluster", "--name", name}
	if kubeconfig != "" {
		args = append(args, "--kubeconfig", kubeconfig)
	}
	res, err := r.run(ctx, command{
		name: r.kind,
		args: args,
		env:  r.scriptEnv(name, kubeconfig, "", nil),
	}, r.out)
	if err != nil {
		return fmt.Errorf("kind delete warm cluster: %w", err)
	}
	if res.exitCode != 0 {
		return fmt.Errorf("kind delete warm cluster exited %d:\n%s", res.exitCode, tail(res.stderr+res.stdout))
	}
	if kubeconfig != "" {
		if err := os.Remove(kubeconfig); err != nil && !errors.Is(err, os.ErrNotExist) {
			return fmt.Errorf("remove warm kubeconfig: %w", err)
		}
		_ = os.RemoveAll(filepath.Join(filepath.Dir(kubeconfig), "kube-cache"))
		_ = os.Remove(filepath.Dir(kubeconfig)) // removes empty warm/<cluster> dir if nothing else is in it
	}
	return nil
}

// ResetWarmCluster deletes all non-system namespaces on the warm cluster and
// waits for termination within a bounded timeout. System namespaces
// (default, kube-system, kube-public, kube-node-lease, local-path-storage)
// are preserved.
func (r *Runtime) ResetWarmCluster(ctx context.Context, clusterName, kubeconfig string) error {
	if clusterName == "" || kubeconfig == "" {
		return fmt.Errorf("warm cluster name and kubeconfig are required")
	}
	rctx, cancel := context.WithTimeout(ctx, resetTimeout)
	defer cancel()

	env := r.scriptEnv(clusterName, kubeconfig, "", nil)
	listRes, err := r.run(rctx, command{
		name: r.kubectl,
		args: []string{"get", "namespaces", "-o", "jsonpath={.items[*].metadata.name}"},
		env:  env,
	}, nil)
	if err != nil {
		return fmt.Errorf("list namespaces on %s: %w", clusterName, err)
	}
	if listRes.exitCode != 0 {
		return fmt.Errorf("kubectl get namespaces exited %d:\n%s", listRes.exitCode, tail(listRes.stderr+listRes.stdout))
	}

	var toDelete []string
	for _, ns := range strings.Fields(listRes.stdout) {
		if !systemNamespaces[ns] {
			toDelete = append(toDelete, ns)
		}
	}
	if len(toDelete) == 0 {
		return nil
	}
	sort.Strings(toDelete)

	args := append([]string{"delete", "namespace"}, toDelete...)
	args = append(args, "--ignore-not-found=true", "--wait=true", fmt.Sprintf("--timeout=%ds", int(resetTimeout/time.Second)))
	delRes, err := r.run(rctx, command{
		name: r.kubectl,
		args: args,
		env:  env,
	}, r.out)
	if err != nil {
		return fmt.Errorf("delete namespaces on %s: %w", clusterName, err)
	}
	if delRes.exitCode != 0 {
		return fmt.Errorf("kubectl delete namespaces exited %d:\n%s", delRes.exitCode, tail(delRes.stderr+delRes.stdout))
	}
	return nil
}

// StartOnWarmCluster implements runtime.WarmClusterRuntime: reset non-system
// namespaces on an existing warm cluster, attach sess to it (recording
// shared_cluster="true" so Stop cleans up namespaces without deleting the warm
// cluster), and run setup.sh.
func (r *Runtime) StartOnWarmCluster(ctx context.Context, spec *scenario.Spec, sess *session.Session, clusterName, kubeconfig string) error {
	if spec.Track != scenario.TrackK8s {
		return fmt.Errorf("kind runtime cannot run %s scenarios", spec.Track)
	}
	if clusterName == "" || kubeconfig == "" {
		return fmt.Errorf("warm cluster name and kubeconfig are required")
	}
	sess.SetRuntime(keyCluster, clusterName)
	sess.SetRuntime(keyKubeconfig, kubeconfig)
	sess.SetRuntime(keyScenarioDir, spec.Dir)
	sess.SetRuntime(keySharedCluster, "true")

	fmt.Fprintf(r.out, "reusing warm kind cluster %s (resetting namespaces)\n", clusterName)
	if err := r.ResetWarmCluster(ctx, clusterName, kubeconfig); err != nil {
		return fmt.Errorf("reset warm cluster %s: %w", clusterName, err)
	}

	fmt.Fprintln(r.out, "running setup.sh")
	setup, err := runtime.RunScript(ctx, r, spec, sess, scenario.FileSetup, "setup", runtime.SetupTimeoutK8s)
	if err != nil {
		r.stopTeardown(ctx, sess)
		return err
	}
	if setup.ExitCode != 0 {
		r.stopTeardown(ctx, sess)
		return fmt.Errorf("setup.sh exited %d:\n%s", setup.ExitCode, setup.Output())
	}
	return nil
}
