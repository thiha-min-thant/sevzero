package policy

import (
	"strings"
	"testing"

	"github.com/moby/moby/api/types/container"
	"github.com/moby/moby/api/types/mount"
)

func TestHostConfigDefaults(t *testing.T) {
	hc := HostConfig(nil)

	if got := hc.CapDrop; len(got) != 1 || got[0] != "ALL" {
		t.Errorf("CapDrop = %v, want [ALL]", got)
	}
	if len(hc.CapAdd) != 0 {
		t.Errorf("CapAdd = %v, want none", hc.CapAdd)
	}
	if got := hc.SecurityOpt; len(got) != 1 || got[0] != "no-new-privileges:true" {
		t.Errorf("SecurityOpt = %v, want [no-new-privileges:true]", got)
	}
	if hc.Privileged {
		t.Error("Privileged = true, want false")
	}
	if !hc.NetworkMode.IsNone() {
		t.Errorf("NetworkMode = %q, want none", hc.NetworkMode)
	}
	if hc.PidsLimit == nil || *hc.PidsLimit != 256 {
		t.Errorf("PidsLimit = %v, want 256", hc.PidsLimit)
	}
	if hc.Memory != 512<<20 {
		t.Errorf("Memory = %d, want %d", hc.Memory, 512<<20)
	}
	if hc.MemorySwap != hc.Memory {
		t.Errorf("MemorySwap = %d, want %d (swap disabled)", hc.MemorySwap, hc.Memory)
	}
	if hc.NanoCPUs != 1_000_000_000 {
		t.Errorf("NanoCPUs = %d, want 1e9", hc.NanoCPUs)
	}
	if hc.Init == nil || !*hc.Init {
		t.Error("Init not enabled")
	}
	if len(hc.Binds) != 0 || len(hc.Mounts) != 0 || len(hc.VolumesFrom) != 0 {
		t.Errorf("mounts present: binds=%v mounts=%v volumesFrom=%v", hc.Binds, hc.Mounts, hc.VolumesFrom)
	}
	if len(hc.Devices) != 0 || len(hc.DeviceRequests) != 0 {
		t.Error("device access present")
	}
	if hc.PidMode.IsHost() || hc.IpcMode.IsHost() || hc.UTSMode.IsHost() || hc.UsernsMode.IsHost() {
		t.Error("a host namespace is shared")
	}
	if err := CheckHostConfig(hc, nil); err != nil {
		t.Errorf("CheckHostConfig(defaults) = %v, want nil", err)
	}
}

func TestHostConfigNetworkPrivilege(t *testing.T) {
	privs := []Privilege{PrivilegeNetwork}
	hc := HostConfig(privs)
	if hc.NetworkMode != NetworkBridge {
		t.Errorf("NetworkMode = %q, want bridge", hc.NetworkMode)
	}
	if err := CheckHostConfig(hc, privs); err != nil {
		t.Errorf("CheckHostConfig = %v, want nil", err)
	}
	// Declaring network must not loosen anything else.
	base := HostConfig(nil)
	hc.NetworkMode = base.NetworkMode
	if err := CheckHostConfig(hc, nil); err != nil {
		t.Errorf("network privilege changed more than NetworkMode: %v", err)
	}
}

func TestCheckHostConfigRejects(t *testing.T) {
	one := int64(1)
	tests := []struct {
		name   string
		mutate func(*container.HostConfig)
		privs  []Privilege
		want   string
	}{
		{"privileged", func(h *container.HostConfig) { h.Privileged = true }, nil, "privileged"},
		{"cap add", func(h *container.HostConfig) { h.CapAdd = []string{"SYS_ADMIN"} }, nil, "capabilities added"},
		{"cap drop missing", func(h *container.HostConfig) { h.CapDrop = nil }, nil, "not all dropped"},
		{"cap drop partial", func(h *container.HostConfig) { h.CapDrop = []string{"NET_RAW"} }, nil, "not all dropped"},
		{"no-new-privileges missing", func(h *container.HostConfig) { h.SecurityOpt = nil }, nil, "no-new-privileges"},
		{"seccomp unconfined", func(h *container.HostConfig) { h.SecurityOpt = append(h.SecurityOpt, "seccomp=unconfined") }, nil, "unconfined"},
		{"apparmor unconfined", func(h *container.HostConfig) { h.SecurityOpt = append(h.SecurityOpt, "apparmor=unconfined") }, nil, "unconfined"},
		{"network without privilege", func(h *container.HostConfig) { h.NetworkMode = "bridge" }, nil, "without the network privilege"},
		{"host network with privilege", func(h *container.HostConfig) { h.NetworkMode = "host" }, []Privilege{PrivilegeNetwork}, "host network"},
		{"container network", func(h *container.HostConfig) { h.NetworkMode = "container:abc" }, []Privilege{PrivilegeNetwork}, "shared with another container"},
		{"bind mount", func(h *container.HostConfig) { h.Binds = []string{"/var/run/docker.sock:/var/run/docker.sock"} }, nil, "bind mounts"},
		{"mount", func(h *container.HostConfig) {
			h.Mounts = []mount.Mount{{Type: mount.TypeBind, Source: "/etc", Target: "/host-etc"}}
		}, nil, "mount(s) present"},
		{"volumes from", func(h *container.HostConfig) { h.VolumesFrom = []string{"other"} }, nil, "volumes-from"},
		{"devices", func(h *container.HostConfig) { h.Devices = []container.DeviceMapping{{PathOnHost: "/dev/sda"}} }, nil, "device access"},
		{"host pid", func(h *container.HostConfig) { h.PidMode = "host" }, nil, "host PID"},
		{"host ipc", func(h *container.HostConfig) { h.IpcMode = "host" }, nil, "host IPC"},
		{"host uts", func(h *container.HostConfig) { h.UTSMode = "host" }, nil, "host UTS"},
		{"host userns", func(h *container.HostConfig) { h.UsernsMode = "host" }, nil, "host user namespace"},
		{"host cgroupns", func(h *container.HostConfig) { h.CgroupnsMode = "host" }, nil, "host cgroup"},
		{"pids nil", func(h *container.HostConfig) { h.PidsLimit = nil }, nil, "PID limit"},
		{"pids unlimited", func(h *container.HostConfig) { z := int64(0); h.PidsLimit = &z }, nil, "PID limit"},
		{"memory unlimited", func(h *container.HostConfig) { h.Memory = 0; h.MemorySwap = 0 }, nil, "memory limit"},
		{"swap enabled", func(h *container.HostConfig) { h.MemorySwap = -1 }, nil, "swap"},
		{"cpu unlimited", func(h *container.HostConfig) { h.NanoCPUs = 0 }, nil, "CPU limit"},
		{"init off", func(h *container.HostConfig) { h.Init = nil }, nil, "init"},
		{"pids one is fine but memory zero", func(h *container.HostConfig) { h.PidsLimit = &one; h.Memory = 0; h.MemorySwap = 0 }, nil, "memory limit"},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			hc := HostConfig(tc.privs)
			tc.mutate(hc)
			err := CheckHostConfig(hc, tc.privs)
			if err == nil {
				t.Fatalf("CheckHostConfig accepted a %s configuration", tc.name)
			}
			if !strings.Contains(err.Error(), tc.want) {
				t.Errorf("error %q does not mention %q", err, tc.want)
			}
		})
	}
	if err := CheckHostConfig(nil, nil); err == nil {
		t.Error("nil host config accepted")
	}
}

func TestCheckImageUser(t *testing.T) {
	tests := []struct {
		user    string
		privs   []Privilege
		wantErr bool
	}{
		{"", nil, true},
		{"root", nil, true},
		{"0", nil, true},
		{"0:0", nil, true},
		{"root:root", nil, true},
		{"sev", nil, false},
		{"1000", nil, false},
		{"1000:1000", nil, false},
		{"sev:sev", nil, false},
		{"", []Privilege{PrivilegeRoot}, false},
		{"root", []Privilege{PrivilegeRoot}, false},
	}
	for _, tc := range tests {
		err := CheckImageUser(tc.user, tc.privs)
		if (err != nil) != tc.wantErr {
			t.Errorf("CheckImageUser(%q, %v) = %v, wantErr %v", tc.user, tc.privs, err, tc.wantErr)
		}
	}
}

func TestParse(t *testing.T) {
	if p, err := Parse(" network "); err != nil || p != PrivilegeNetwork {
		t.Errorf("Parse(network) = %q, %v", p, err)
	}
	if _, err := Parse("sys-admin"); err == nil {
		t.Error("Parse accepted an unknown privilege")
	}
	if _, err := ParseAll([]string{"network", "network"}); err == nil {
		t.Error("ParseAll accepted a duplicate")
	}
	got, err := ParseAll([]string{"root", "network"})
	if err != nil || len(got) != 2 || got[0] != PrivilegeRoot || got[1] != PrivilegeNetwork {
		t.Errorf("ParseAll = %v, %v", got, err)
	}
	if got := All(); len(got) != 2 || got[0] != PrivilegeNetwork || got[1] != PrivilegeRoot {
		t.Errorf("All = %v", got)
	}
	for _, p := range All() {
		if p.Describe() == "" {
			t.Errorf("%s has no description", p)
		}
	}
	if len(Baseline()) == 0 {
		t.Error("Baseline is empty")
	}
}
