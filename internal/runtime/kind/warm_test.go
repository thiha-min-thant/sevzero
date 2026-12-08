package kind

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

func TestWarmCompatible(t *testing.T) {
	makeSpec := func(t *testing.T, track, topic, clusterYAML string, writeCluster bool) *scenario.Spec {
		t.Helper()
		dir := t.TempDir()
		if writeCluster {
			if err := os.WriteFile(filepath.Join(dir, scenario.FileCluster), []byte(clusterYAML), 0o644); err != nil {
				t.Fatal(err)
			}
		}
		return &scenario.Spec{
			ID:    track + "/" + topic + "/demo",
			Track: track,
			Topic: topic,
			Dir:   dir,
		}
	}

	tests := []struct {
		name         string
		track        string
		topic        string
		clusterYAML  string
		writeCluster bool
		want         bool
	}{
		{
			name:         "minimal default cluster.yaml",
			track:        scenario.TrackK8s,
			topic:        "workloads",
			clusterYAML:  "kind: Cluster\napiVersion: kind.x-k8s.io/v1alpha4\n",
			writeCluster: true,
			want:         true,
		},
		{
			name:  "standard single control-plane with pinned image",
			track: scenario.TrackK8s,
			topic: "storage",
			clusterYAML: `kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    image: kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
`,
			writeCluster: true,
			want:         true,
		},
		{
			name:         "missing cluster.yaml uses default",
			track:        scenario.TrackK8s,
			topic:        "rbac",
			writeCluster: false,
			want:         true,
		},
		{
			name:  "multi-node cluster is incompatible",
			track: scenario.TrackK8s,
			topic: "scheduling",
			clusterYAML: `kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
  - role: worker
`,
			writeCluster: true,
			want:         false,
		},
		{
			name:  "disableDefaultCNI (Cilium) is incompatible",
			track: scenario.TrackK8s,
			topic: "networking",
			clusterYAML: `kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
networking:
  disableDefaultCNI: true
nodes:
  - role: control-plane
`,
			writeCluster: true,
			want:         false,
		},
		{
			name:  "custom kubeProxyMode is incompatible",
			track: scenario.TrackK8s,
			topic: "networking",
			clusterYAML: `kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
networking:
  kubeProxyMode: iptables
nodes:
  - role: control-plane
`,
			writeCluster: true,
			want:         false,
		},
		{
			name:  "custom extraMounts on node is incompatible",
			track: scenario.TrackK8s,
			topic: "security",
			clusterYAML: `kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    extraMounts:
      - hostPath: /tmp/a
        containerPath: /a
`,
			writeCluster: true,
			want:         false,
		},
		{
			name:  "top-level featureGates is incompatible",
			track: scenario.TrackK8s,
			topic: "workloads",
			clusterYAML: `kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
featureGates:
  SomeFeature: true
`,
			writeCluster: true,
			want:         false,
		},
		{
			name:         "control-plane topic is incompatible",
			track:        scenario.TrackK8s,
			topic:        "control-plane",
			clusterYAML:  "kind: Cluster\napiVersion: kind.x-k8s.io/v1alpha4\n",
			writeCluster: true,
			want:         false,
		},
		{
			name:         "linux track is incompatible",
			track:        scenario.TrackLinux,
			topic:        "io",
			writeCluster: false,
			want:         false,
		},
		{
			name:         "malformed cluster.yaml fails closed",
			track:        scenario.TrackK8s,
			topic:        "workloads",
			clusterYAML:  "\t: [broken",
			writeCluster: true,
			want:         false,
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			spec := makeSpec(t, tc.track, tc.topic, tc.clusterYAML, tc.writeCluster)
			got, reason := WarmCompatible(spec)
			if got != tc.want {
				t.Fatalf("WarmCompatible() = (%v, %q), want %v", got, reason, tc.want)
			}
			if !got && reason == "" {
				t.Errorf("expected non-empty reason when incompatible")
			}
		})
	}
}

func TestCreateAndDeleteWarmCluster(t *testing.T) {
	home := t.TempDir()
	userKube := filepath.Join(home, ".kube", "config")
	warmKube := filepath.Join(home, "warm", "sev-mock-abcd1234", "kubeconfig")
	fr := &fakeRunner{}
	rt := newTestRuntime(t, fr, []string{"PATH=/usr/bin", "HOME=" + home, "KUBECONFIG=" + userKube})

	if err := rt.CreateWarmCluster(context.Background(), "sev-mock-abcd1234", warmKube); err != nil {
		t.Fatalf("CreateWarmCluster: %v", err)
	}
	if len(fr.commands) != 1 {
		t.Fatalf("commands = %d, want 1", len(fr.commands))
	}
	wantCmd := "kind create cluster --name sev-mock-abcd1234 --kubeconfig " + warmKube + " --wait 120s"
	if got := fr.commands[0].name + " " + strings.Join(fr.commands[0].args, " "); got != wantCmd {
		t.Errorf("create command:\n got %s\nwant %s", got, wantCmd)
	}
	for _, kv := range fr.commands[0].env {
		if strings.Contains(kv, userKube) {
			t.Errorf("leaked user kubeconfig %q into kind create", kv)
		}
	}
	info, err := os.Stat(warmKube)
	if err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("warm kubeconfig stat = %v, %v; want mode 0600", info, err)
	}

	// DeleteWarmCluster removes cluster, kubeconfig, and kube-cache.
	cacheDir := filepath.Join(filepath.Dir(warmKube), "kube-cache")
	if err := os.MkdirAll(cacheDir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := rt.DeleteWarmCluster(context.Background(), "sev-mock-abcd1234", warmKube); err != nil {
		t.Fatalf("DeleteWarmCluster: %v", err)
	}
	if len(fr.commands) != 2 {
		t.Fatalf("commands = %d, want 2", len(fr.commands))
	}
	wantDel := "kind delete cluster --name sev-mock-abcd1234 --kubeconfig " + warmKube
	if got := fr.commands[1].name + " " + strings.Join(fr.commands[1].args, " "); got != wantDel {
		t.Errorf("delete command:\n got %s\nwant %s", got, wantDel)
	}
	if _, err := os.Stat(warmKube); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("warm kubeconfig still exists: %v", err)
	}
	if _, err := os.Stat(cacheDir); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("warm kube-cache still exists: %v", err)
	}

	// Calling DeleteWarmCluster a second time is safe.
	if err := rt.DeleteWarmCluster(context.Background(), "sev-mock-abcd1234", warmKube); err != nil {
		t.Fatalf("second DeleteWarmCluster: %v", err)
	}
}

func TestCreateWarmClusterCleansUpOnFailure(t *testing.T) {
	warmKube := filepath.Join(t.TempDir(), "warm", "sev-mock-11112222", "kubeconfig")
	fr := &fakeRunner{exit: map[string]int{"kind create": 1}}
	rt := newTestRuntime(t, fr, []string{"PATH=/usr/bin"})

	err := rt.CreateWarmCluster(context.Background(), "sev-mock-11112222", warmKube)
	if err == nil || !strings.Contains(err.Error(), "kind create warm cluster exited 1") {
		t.Fatalf("CreateWarmCluster = %v", err)
	}
	if len(fr.commands) != 2 || fr.commands[1].args[0] != "delete" {
		t.Fatalf("expected create then delete cleanup, got %d commands", len(fr.commands))
	}
}

func TestResetWarmClusterDeletesOnlyNonSystemNamespaces(t *testing.T) {
	warmKube := filepath.Join(t.TempDir(), "kubeconfig")

	t.Run("deletes scenario namespaces and preserves system ones", func(t *testing.T) {
		fr := &fakeRunner{
			stdout: map[string]string{
				"kubectl get": "default kube-node-lease kube-public kube-system local-path-storage wren ledger app",
			},
		}
		rt := newTestRuntime(t, fr, []string{"PATH=/usr/bin"})
		if err := rt.ResetWarmCluster(context.Background(), "sev-mock-12345678", warmKube); err != nil {
			t.Fatalf("ResetWarmCluster: %v", err)
		}
		if len(fr.commands) != 2 {
			t.Fatalf("commands = %d, want get + delete", len(fr.commands))
		}
		if got := fr.commands[0].name + " " + strings.Join(fr.commands[0].args, " "); got != "kubectl get namespaces -o jsonpath={.items[*].metadata.name}" {
			t.Errorf("get command = %q", got)
		}
		wantDel := "kubectl delete namespace app ledger wren --ignore-not-found=true --wait=true --timeout=60s"
		if got := fr.commands[1].name + " " + strings.Join(fr.commands[1].args, " "); got != wantDel {
			t.Errorf("delete command:\n got %s\nwant %s", got, wantDel)
		}
		if v, _ := envValue(fr.commands[1].env, "KUBECONFIG"); v != warmKube {
			t.Errorf("KUBECONFIG = %q, want %q", v, warmKube)
		}
	})

	t.Run("no-op when only system namespaces exist", func(t *testing.T) {
		fr := &fakeRunner{
			stdout: map[string]string{
				"kubectl get": "default kube-system kube-public kube-node-lease local-path-storage",
			},
		}
		rt := newTestRuntime(t, fr, []string{"PATH=/usr/bin"})
		if err := rt.ResetWarmCluster(context.Background(), "sev-mock-12345678", warmKube); err != nil {
			t.Fatalf("ResetWarmCluster: %v", err)
		}
		if len(fr.commands) != 1 {
			t.Fatalf("commands = %d, want only kubectl get", len(fr.commands))
		}
	})

	t.Run("propagates kubectl delete failure", func(t *testing.T) {
		fr := &fakeRunner{
			stdout: map[string]string{"kubectl get": "default ledger"},
			exit:   map[string]int{"kubectl delete": 1},
		}
		rt := newTestRuntime(t, fr, []string{"PATH=/usr/bin"})
		if err := rt.ResetWarmCluster(context.Background(), "sev-mock-12345678", warmKube); err == nil || !strings.Contains(err.Error(), "kubectl delete namespaces exited 1") {
			t.Fatalf("ResetWarmCluster = %v", err)
		}
	})
}

func TestStartOnWarmClusterAndStopPreservesWarmCluster(t *testing.T) {
	spec := fixture(t)
	store := session.NewStore(t.TempDir())
	sess, err := store.Create(spec.ID, spec.Track, spec.Duration())
	if err != nil {
		t.Fatal(err)
	}
	warmKube := filepath.Join(t.TempDir(), "warm", "sev-mock-deadbeef", "kubeconfig")
	if err := os.MkdirAll(filepath.Dir(warmKube), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(warmKube, []byte("apiVersion: v1\nkind: Config\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	fr := &fakeRunner{
		stdout: map[string]string{
			"kubectl get": "default kube-system ledger",
		},
	}
	rt := newTestRuntime(t, fr, []string{"PATH=/usr/bin"})

	if err := rt.StartOnWarmCluster(context.Background(), spec, sess, "sev-mock-deadbeef", warmKube); err != nil {
		t.Fatalf("StartOnWarmCluster: %v", err)
	}
	// Expect: kubectl get, kubectl delete (ledger), bash -s (setup.sh). No kind create!
	if len(fr.commands) != 3 {
		t.Fatalf("commands = %d, want 3 (get, delete, setup)", len(fr.commands))
	}
	for _, c := range fr.commands {
		if c.name == "kind" {
			t.Fatalf("unexpected kind command during StartOnWarmCluster: %v", c.args)
		}
	}
	if !IsSharedCluster(sess) || SharedClusterName(sess) != "sev-mock-deadbeef" {
		t.Fatalf("session runtime = %v, want shared_cluster=true and cluster_name=sev-mock-deadbeef", sess.Runtime)
	}
	if sess.Runtime[keyKubeconfig] != warmKube {
		t.Fatalf("kubeconfig = %q, want %q", sess.Runtime[keyKubeconfig], warmKube)
	}

	// Stop on a shared cluster resets namespaces and does NOT run kind delete or remove warmKube.
	if err := rt.Stop(context.Background(), sess); err != nil {
		t.Fatalf("Stop(shared): %v", err)
	}
	if len(fr.commands) != 5 {
		t.Fatalf("commands after Stop = %d, want 5 (+get, +delete)", len(fr.commands))
	}
	for _, c := range fr.commands {
		if c.name == "kind" {
			t.Fatalf("Stop on shared cluster must not invoke kind: %v", c.args)
		}
	}
	if _, err := os.Stat(warmKube); err != nil {
		t.Fatalf("Stop on shared cluster removed warm kubeconfig: %v", err)
	}

	// If warm kubeconfig is already gone (after DeleteWarmCluster), Stop is a safe no-op.
	if err := os.Remove(warmKube); err != nil {
		t.Fatal(err)
	}
	before := len(fr.commands)
	if err := rt.Stop(context.Background(), sess); err != nil {
		t.Fatalf("Stop(shared, kubeconfig missing): %v", err)
	}
	if len(fr.commands) != before {
		t.Fatalf("expected no commands when warm kubeconfig is already gone, got %d new", len(fr.commands)-before)
	}
}

func TestStartOnWarmClusterSetupFailureDoesNotDeleteWarmCluster(t *testing.T) {
	spec := fixture(t)
	store := session.NewStore(t.TempDir())
	sess, _ := store.Create(spec.ID, spec.Track, spec.Duration())
	warmKube := filepath.Join(t.TempDir(), "kubeconfig")
	if err := os.WriteFile(warmKube, []byte("apiVersion: v1\nkind: Config\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	fr := &fakeRunner{
		stdout: map[string]string{"kubectl get": "default ledger"},
		exit:   map[string]int{"bash": 2},
	}
	rt := newTestRuntime(t, fr, []string{"PATH=/usr/bin"})

	err := rt.StartOnWarmCluster(context.Background(), spec, sess, "sev-mock-cafe0000", warmKube)
	if err == nil || !strings.Contains(err.Error(), "setup.sh exited 2") {
		t.Fatalf("StartOnWarmCluster = %v", err)
	}
	for _, c := range fr.commands {
		if c.name == "kind" {
			t.Fatalf("setup failure on warm cluster must not delete the warm cluster: %v", c.args)
		}
	}
	if _, err := os.Stat(warmKube); err != nil {
		t.Fatalf("warm kubeconfig was unexpectedly removed: %v", err)
	}
}
