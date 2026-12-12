package vm

import (
	"fmt"
	"strings"

	"github.com/thiha-min-thant/sevzero/internal/scenario"
)

// TemplateParams controls the generated Lima instance YAML.
type TemplateParams struct {
	HostOS     string
	CPUs       int
	Memory     string
	Disk       string
	ExtraDisks []string // Lima disk names already created for this session
	Images     []GuestImage
}

// ParamsForSpec resolves TemplateParams from a scenario spec with safe defaults.
func ParamsForSpec(spec *scenario.Spec, hostOS string, diskNames []string) TemplateParams {
	p := TemplateParams{
		HostOS:     hostOS,
		CPUs:       scenario.DefaultVMCPUs,
		Memory:     scenario.DefaultVMMemory,
		Disk:       scenario.DefaultVMDisk,
		ExtraDisks: diskNames,
		Images:     DefaultImages(),
	}
	if spec != nil && spec.VM != nil {
		if spec.VM.CPUs > 0 {
			p.CPUs = spec.VM.CPUs
		}
		if spec.VM.Memory != "" {
			p.Memory = spec.VM.Memory
		}
		if spec.VM.Disk != "" {
			p.Disk = spec.VM.Disk
		}
	}
	return p
}

// RenderTemplate builds a hardened Lima YAML configuration with zero host
// mounts, disabled SSH agent forwarding, and disabled automatic port
// forwarding.
func RenderTemplate(p TemplateParams) string {
	vmType := "qemu"
	if p.HostOS == "darwin" {
		vmType = "vz"
	}
	images := p.Images
	if len(images) == 0 {
		images = DefaultImages()
	}

	var b strings.Builder
	b.WriteString("minimumLimaVersion: \"2.0.0\"\n")
	fmt.Fprintf(&b, "vmType: %q\n", vmType)
	b.WriteString("images:\n")
	for _, img := range images {
		fmt.Fprintf(&b, "  - location: %q\n", img.Location)
		fmt.Fprintf(&b, "    arch: %q\n", img.Arch)
		fmt.Fprintf(&b, "    digest: %q\n", img.Digest)
	}
	fmt.Fprintf(&b, "cpus: %d\n", p.CPUs)
	fmt.Fprintf(&b, "memory: %q\n", p.Memory)
	fmt.Fprintf(&b, "disk: %q\n", p.Disk)
	b.WriteString("mounts: []\n")
	b.WriteString("ssh:\n")
	b.WriteString("  forwardAgent: false\n")
	b.WriteString("portForwards:\n")
	b.WriteString("  - guestIP: \"0.0.0.0\"\n")
	b.WriteString("    ignore: true\n")
	b.WriteString("containerd:\n")
	b.WriteString("  system: false\n")
	b.WriteString("  user: false\n")

	if len(p.ExtraDisks) > 0 {
		b.WriteString("additionalDisks:\n")
		for _, name := range p.ExtraDisks {
			fmt.Fprintf(&b, "  - name: %q\n", name)
			b.WriteString("    format: false\n")
		}
	}

	b.WriteString(`provision:
  - mode: system
    script: |
      #!/usr/bin/env bash
      set -euo pipefail
      if ! id -u sev >/dev/null 2>&1; then
        useradd --create-home --shell /bin/bash sev
      fi
      if command -v systemctl >/dev/null 2>&1 && command -v resolvectl >/dev/null 2>&1; then
        mkdir -p /etc/systemd/resolved.conf.d
        printf '[Resolve]\nLLMNR=no\n' > /etc/systemd/resolved.conf.d/10-lima-disable-llmnr.conf
        systemctl daemon-reload
        systemctl restart systemd-resolved.service || true
      fi
`)
	return b.String()
}
