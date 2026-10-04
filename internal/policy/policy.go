// Package policy defines the security baseline every sevzero environment
// runs under and the small set of extra privileges a scenario may request.
//
// The baseline is deliberately boring: a non-root user, no capabilities,
// no-new-privileges, hard resource limits, no network and nothing from the
// host mounted in. Scenarios opt out of individual pieces only by declaring
// a Privilege in scenario.yaml, which sev prints to the user before start.
package policy

import (
	"fmt"
	"sort"
	"strings"

	"github.com/moby/moby/api/types/container"
)

// Resource limits applied to every scenario container.
const (
	MemoryBytes int64 = 512 << 20     // 512 MiB, swap disabled
	NanoCPUs    int64 = 1_000_000_000 // one CPU
	PidsLimit   int64 = 256
)

// Security options applied to every scenario container.
const (
	NoNewPrivileges = "no-new-privileges:true"
	CapDropAll      = "ALL"

	NetworkNone   container.NetworkMode = "none"
	NetworkBridge container.NetworkMode = "bridge"
)

// Privilege is a named deviation from the baseline. Only the values returned
// by All are valid.
type Privilege string

const (
	// PrivilegeNetwork attaches the container to Docker's default bridge
	// network so it has egress.
	PrivilegeNetwork Privilege = "network"
	// PrivilegeRoot runs execs and the shell as uid 0. Capabilities are
	// still dropped, so this is "root in name" for scenarios that need to
	// edit root-owned files.
	PrivilegeRoot Privilege = "root"
)

var descriptions = map[Privilege]string{
	PrivilegeNetwork: "network: the container is attached to Docker's bridge network and can reach the internet",
	PrivilegeRoot:    "root: the shell and scripts run as uid 0 inside the container (capabilities stay dropped)",
}

// All returns every valid privilege in a stable order.
func All() []Privilege {
	out := make([]Privilege, 0, len(descriptions))
	for p := range descriptions {
		out = append(out, p)
	}
	sort.Slice(out, func(i, j int) bool { return out[i] < out[j] })
	return out
}

// Parse validates a single privilege name.
func Parse(s string) (Privilege, error) {
	p := Privilege(strings.TrimSpace(s))
	if _, ok := descriptions[p]; !ok {
		return "", fmt.Errorf("unknown privilege %q (valid: %s)", s, joinPrivileges(All()))
	}
	return p, nil
}

// ParseAll validates a list of privilege names, rejecting unknown names and
// duplicates.
func ParseAll(values []string) ([]Privilege, error) {
	seen := make(map[Privilege]bool, len(values))
	out := make([]Privilege, 0, len(values))
	for _, v := range values {
		p, err := Parse(v)
		if err != nil {
			return nil, err
		}
		if seen[p] {
			return nil, fmt.Errorf("privilege %q listed twice", p)
		}
		seen[p] = true
		out = append(out, p)
	}
	return out, nil
}

// Has reports whether p is in privs.
func Has(privs []Privilege, p Privilege) bool {
	for _, q := range privs {
		if q == p {
			return true
		}
	}
	return false
}

// Describe returns the one-line explanation shown to the user before start.
func (p Privilege) Describe() string {
	return descriptions[p]
}

// Baseline returns the human-readable description of the defaults, printed
// before every start so the user knows what the sandbox does.
func Baseline() []string {
	return []string{
		"runs as the image's non-root user",
		"all Linux capabilities dropped, no-new-privileges set",
		fmt.Sprintf("%d CPU, %d MiB memory (swap disabled), %d processes", NanoCPUs/1_000_000_000, MemoryBytes>>20, PidsLimit),
		"no network",
		"no host mounts, no volumes, no devices, no Docker socket",
	}
}

// HostConfig builds the Docker host configuration for a scenario container.
// Everything not mentioned here keeps Docker's default, which is already
// private namespaces and the default seccomp and AppArmor profiles.
func HostConfig(privs []Privilege) *container.HostConfig {
	pids := PidsLimit
	useInit := true
	hc := &container.HostConfig{
		CapDrop:     []string{CapDropAll},
		SecurityOpt: []string{NoNewPrivileges},
		NetworkMode: NetworkNone,
		Init:        &useInit,
		Resources: container.Resources{
			Memory:     MemoryBytes,
			MemorySwap: MemoryBytes, // equal to Memory means no swap
			NanoCPUs:   NanoCPUs,
			PidsLimit:  &pids,
		},
	}
	if Has(privs, PrivilegeNetwork) {
		hc.NetworkMode = NetworkBridge
	}
	return hc
}

// CheckHostConfig verifies that hc still honours the baseline, given the
// privileges the scenario declared. The Docker runtime calls it right before
// creating a container as a guard against future refactors loosening the
// defaults by accident.
func CheckHostConfig(hc *container.HostConfig, privs []Privilege) error {
	if hc == nil {
		return fmt.Errorf("host config violates the security baseline: no host config")
	}
	var problems []string
	add := func(format string, args ...any) {
		problems = append(problems, fmt.Sprintf(format, args...))
	}

	if hc.Privileged {
		add("privileged mode is enabled")
	}
	if len(hc.CapAdd) > 0 {
		add("capabilities added: %s", strings.Join(hc.CapAdd, ","))
	}
	if !containsFold(hc.CapDrop, CapDropAll) {
		add("capabilities are not all dropped")
	}
	if !containsFold(hc.SecurityOpt, NoNewPrivileges) && !containsFold(hc.SecurityOpt, "no-new-privileges") {
		add("no-new-privileges is not set")
	}
	for _, opt := range hc.SecurityOpt {
		if strings.Contains(strings.ToLower(opt), "unconfined") {
			add("security profile disabled via %q", opt)
		}
	}

	switch {
	case hc.NetworkMode.IsHost():
		add("host network is enabled")
	case hc.NetworkMode.IsContainer():
		add("network namespace is shared with another container")
	case !Has(privs, PrivilegeNetwork) && !hc.NetworkMode.IsNone():
		add("network %q is enabled without the network privilege", hc.NetworkMode)
	}

	if len(hc.Binds) > 0 {
		add("bind mounts present: %s", strings.Join(hc.Binds, ","))
	}
	if len(hc.Mounts) > 0 {
		add("%d mount(s) present", len(hc.Mounts))
	}
	if len(hc.VolumesFrom) > 0 {
		add("volumes-from present")
	}
	if len(hc.Devices) > 0 || len(hc.DeviceRequests) > 0 || len(hc.DeviceCgroupRules) > 0 {
		add("device access present")
	}
	if hc.PidMode.IsHost() {
		add("host PID namespace is shared")
	}
	if hc.IpcMode.IsHost() {
		add("host IPC namespace is shared")
	}
	if hc.UTSMode.IsHost() {
		add("host UTS namespace is shared")
	}
	if hc.UsernsMode.IsHost() {
		add("host user namespace is shared")
	}
	if hc.CgroupnsMode.IsHost() {
		add("host cgroup namespace is shared")
	}

	if hc.PidsLimit == nil || *hc.PidsLimit <= 0 {
		add("PID limit is not set")
	}
	if hc.Memory <= 0 {
		add("memory limit is not set")
	}
	if hc.MemorySwap != hc.Memory {
		add("swap is not disabled")
	}
	if hc.NanoCPUs <= 0 {
		add("CPU limit is not set")
	}
	if hc.Init == nil || !*hc.Init {
		add("init process is not enabled")
	}

	if len(problems) > 0 {
		return fmt.Errorf("host config violates the security baseline: %s", strings.Join(problems, "; "))
	}
	return nil
}

// CheckImageUser verifies that an image's USER is a non-root account, unless
// the scenario declared the root privilege.
func CheckImageUser(user string, privs []Privilege) error {
	if Has(privs, PrivilegeRoot) {
		return nil
	}
	user = strings.TrimSpace(user)
	if user == "" {
		return fmt.Errorf("image does not set USER; scenario images must run as a non-root user")
	}
	name := user
	if i := strings.IndexByte(user, ':'); i >= 0 {
		name = user[:i]
	}
	if name == "root" || name == "0" {
		return fmt.Errorf("image runs as root (USER %q); declare the root privilege or use a non-root user", user)
	}
	return nil
}

func containsFold(list []string, want string) bool {
	for _, v := range list {
		if strings.EqualFold(strings.TrimSpace(v), want) {
			return true
		}
	}
	return false
}

func joinPrivileges(privs []Privilege) string {
	parts := make([]string, len(privs))
	for i, p := range privs {
		parts[i] = string(p)
	}
	return strings.Join(parts, ", ")
}
