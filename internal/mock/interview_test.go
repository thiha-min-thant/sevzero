package mock

import (
	"math/rand"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/thiha-min-thant/sevzero/internal/scenario"
)

func sampleInterviewPool() []InterviewCandidate {
	return []InterviewCandidate{
		{ID: "linux/process/runaway-logger", Track: scenario.TrackLinux, Topic: "process", Type: scenario.TypeFix, Limit: 20 * time.Minute},
		{ID: "linux/disk/full-tmp", Track: scenario.TrackLinux, Topic: "disk", Type: scenario.TypeFix, Limit: 15 * time.Minute},
		{ID: "linux/network/blackhole", Track: scenario.TrackLinux, Topic: "network", Type: scenario.TypeFix, Limit: 15 * time.Minute},
		{ID: "linux/dns/broken-resolv", Track: scenario.TrackLinux, Topic: "dns", Type: scenario.TypeFix, Limit: 20 * time.Minute},
		{ID: "linux/limits/oom-worker", Track: scenario.TrackLinux, Topic: "limits", Type: scenario.TypeFix, Limit: 12 * time.Minute},
		{ID: "linux/supply-chain/sbom-task", Track: scenario.TrackLinux, Topic: "supply-chain", Type: scenario.TypeTask, Limit: 12 * time.Minute},

		{ID: "k8s/workloads/crashloop", Track: scenario.TrackK8s, Topic: "workloads", Type: scenario.TypeFix, Limit: 12 * time.Minute},
		{ID: "k8s/networking/blocked-svc", Track: scenario.TrackK8s, Topic: "networking", Type: scenario.TypeFix, Limit: 20 * time.Minute},
		{ID: "k8s/rbac/denied-sa", Track: scenario.TrackK8s, Topic: "rbac", Type: scenario.TypeFix, Limit: 15 * time.Minute},
		{ID: "k8s/security/priv-pod", Track: scenario.TrackK8s, Topic: "security", Type: scenario.TypeFix, Limit: 20 * time.Minute},
		{ID: "k8s/dns/coredns-loop", Track: scenario.TrackK8s, Topic: "dns", Type: scenario.TypeFix, Limit: 15 * time.Minute},
		{ID: "k8s/storage/build-pvc", Track: scenario.TrackK8s, Topic: "storage", Type: scenario.TypeTask, Limit: 10 * time.Minute},
	}
}

func TestDrawInterviewBalancesTracksAndRespectsBudget(t *testing.T) {
	pool := sampleInterviewPool()
	for _, length := range []time.Duration{45 * time.Minute, 60 * time.Minute, 90 * time.Minute} {
		budget := time.Duration(float64(length) * WorkShare)
		for seed := int64(1); seed <= 5; seed++ {
			items := DrawInterview(pool, length, rand.New(rand.NewSource(seed)), DrawOptions{})
			if len(items) < 2 {
				t.Fatalf("length=%s seed=%d: drew %d items, want >= 2", length, seed, len(items))
			}
			var total time.Duration
			var linuxN, k8sN int
			seen := map[string]bool{}
			for _, it := range items {
				if seen[it.Scenario] {
					t.Fatalf("duplicate scenario %s", it.Scenario)
				}
				seen[it.Scenario] = true
				total += time.Duration(it.Limit)
				if strings.HasPrefix(it.Scenario, "linux/") {
					linuxN++
				} else if strings.HasPrefix(it.Scenario, "k8s/") {
					k8sN++
				}
			}
			if total > budget {
				t.Fatalf("length=%s seed=%d: total %s > budget %s", length, seed, total, budget)
			}
			if linuxN == 0 || k8sN == 0 {
				t.Fatalf("length=%s seed=%d: expected both linux and k8s, got linux=%d k8s=%d", length, seed, linuxN, k8sN)
			}
			diff := linuxN - k8sN
			if diff < -1 || diff > 1 {
				t.Fatalf("length=%s seed=%d: imbalanced tracks linux=%d k8s=%d", length, seed, linuxN, k8sN)
			}
		}
	}
}

func TestDrawInterviewPrefersFixAndDistinctDomains(t *testing.T) {
	pool := []InterviewCandidate{
		{ID: "linux/network/net-fix", Track: scenario.TrackLinux, Topic: "network", Type: scenario.TypeFix, Limit: 15 * time.Minute},
		{ID: "linux/process/proc-fix", Track: scenario.TrackLinux, Topic: "process", Type: scenario.TypeFix, Limit: 15 * time.Minute},
		{ID: "linux/config/cfg-task", Track: scenario.TrackLinux, Topic: "config", Type: scenario.TypeTask, Limit: 15 * time.Minute},
		{ID: "k8s/networking/net-fix", Track: scenario.TrackK8s, Topic: "networking", Type: scenario.TypeFix, Limit: 15 * time.Minute},
		{ID: "k8s/rbac/rbac-fix", Track: scenario.TrackK8s, Topic: "rbac", Type: scenario.TypeFix, Limit: 15 * time.Minute},
		{ID: "k8s/workloads/wl-task", Track: scenario.TrackK8s, Topic: "workloads", Type: scenario.TypeTask, Limit: 15 * time.Minute},
	}

	// 40m -> 36m budget -> fits 2 scenarios (15m + 15m = 30m).
	// Both must be fix scenarios and must not share the normalized networking domain.
	for seed := int64(1); seed <= 20; seed++ {
		items := DrawInterview(pool, 40*time.Minute, rand.New(rand.NewSource(seed)), DrawOptions{})
		if len(items) != 2 {
			t.Fatalf("seed=%d: got %d items, want 2", seed, len(items))
		}
		domains := map[string]bool{}
		for _, it := range items {
			if strings.HasSuffix(it.Scenario, "-task") {
				t.Fatalf("seed=%d: picked task %s when fix scenarios were available", seed, it.Scenario)
			}
			parts := strings.Split(it.Domain, "/")
			norm := normalizeFailureDomain(parts[len(parts)-1])
			if domains[norm] {
				t.Fatalf("seed=%d: repeated normalized domain %q in %+v", seed, norm, items)
			}
			domains[norm] = true
		}
	}
}

func TestDrawInterviewShortOption(t *testing.T) {
	pool := []InterviewCandidate{
		{ID: "linux/process/long-fix", Track: scenario.TrackLinux, Topic: "process", Type: scenario.TypeFix, Limit: 25 * time.Minute},
		{ID: "linux/disk/short-fix", Track: scenario.TrackLinux, Topic: "disk", Type: scenario.TypeFix, Limit: 12 * time.Minute},
		{ID: "linux/config/short-task", Track: scenario.TrackLinux, Topic: "config", Type: scenario.TypeTask, Limit: 10 * time.Minute},
		{ID: "k8s/security/long-fix", Track: scenario.TrackK8s, Topic: "security", Type: scenario.TypeFix, Limit: 25 * time.Minute},
		{ID: "k8s/rbac/short-fix", Track: scenario.TrackK8s, Topic: "rbac", Type: scenario.TypeFix, Limit: 12 * time.Minute},
		{ID: "k8s/workloads/short-task", Track: scenario.TrackK8s, Topic: "workloads", Type: scenario.TypeTask, Limit: 10 * time.Minute},
	}

	items := DrawInterview(pool, 50*time.Minute, rand.New(rand.NewSource(7)), DrawOptions{Short: true})
	if len(items) < 3 {
		t.Fatalf("short draw returned %d items, want >= 3", len(items))
	}
	for _, it := range items {
		if time.Duration(it.Limit) > ShortLimit {
			t.Errorf("--short drew %s (%s > %s)", it.Scenario, time.Duration(it.Limit), ShortLimit)
		}
	}
}

func TestDrawInterviewDeterministicForSeed(t *testing.T) {
	pool := sampleInterviewPool()
	a := DrawInterview(pool, 60*time.Minute, rand.New(rand.NewSource(42)), DrawOptions{})
	b := DrawInterview(pool, 60*time.Minute, rand.New(rand.NewSource(42)), DrawOptions{})
	if len(a) != len(b) {
		t.Fatalf("lengths differ: %d vs %d", len(a), len(b))
	}
	for i := range a {
		if a[i] != b[i] {
			t.Fatalf("item %d differs: %+v vs %+v", i, a[i], b[i])
		}
	}
}

func TestInterviewCandidatesFiltersTypes(t *testing.T) {
	specs, err := scenario.Discover(filepath.Join("..", "..", "scenarios"))
	if err != nil {
		t.Fatalf("discover scenarios: %v", err)
	}
	candidates := InterviewCandidates(specs)
	if len(candidates) == 0 {
		t.Fatal("expected non-empty interview candidates from repository")
	}
	var hasLinux, hasK8s bool
	for _, c := range candidates {
		if c.Type != scenario.TypeFix && c.Type != scenario.TypeTask {
			t.Fatalf("unexpected scenario type %q in interview candidates (%s)", c.Type, c.ID)
		}
		if c.Track == scenario.TrackLinux {
			hasLinux = true
		}
		if c.Track == scenario.TrackK8s {
			hasK8s = true
		}
	}
	if !hasLinux || !hasK8s {
		t.Fatalf("expected both linux and k8s candidates (linux=%v k8s=%v)", hasLinux, hasK8s)
	}

	items := DrawInterview(candidates, time.Duration(DefaultInterviewMinutes)*time.Minute, rand.New(rand.NewSource(99)), DrawOptions{})
	if len(items) < 2 {
		t.Fatalf("expected >= 2 items in default 60m interview drill, got %d", len(items))
	}
	var linuxCount, k8sCount int
	var total time.Duration
	for _, it := range items {
		total += time.Duration(it.Limit)
		if strings.HasPrefix(it.Scenario, "linux/") {
			linuxCount++
		} else if strings.HasPrefix(it.Scenario, "k8s/") {
			k8sCount++
		}
	}
	if linuxCount == 0 || k8sCount == 0 {
		t.Fatalf("real catalog 60m interview drill missing a track: linux=%d k8s=%d (%+v)", linuxCount, k8sCount, items)
	}
	if budget := time.Duration(float64(DefaultInterviewMinutes*time.Minute) * WorkShare); total > budget {
		t.Fatalf("total %s > budget %s", total, budget)
	}
}
