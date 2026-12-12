// Package vm runs Linux and Kubernetes VM scenarios in disposable Lima VMs.
//
// Every session gets its own isolated VM instance with no host mounts, no SSH
// agent forwarding, and no automatic port forwarding. Scripts (setup.sh,
// check.sh, solution.sh) are streamed over stdin through `limactl shell` and
// never written to the guest disk.
package vm

// GuestImage describes a digest-pinned cloud image for one CPU architecture.
type GuestImage struct {
	Location string
	Arch     string
	Digest   string
}

// DefaultImages returns the pinned Debian 13 (trixie) genericcloud images for
// amd64 (x86_64) and arm64 (aarch64). Digests are SHA-512 checksums from the
// official Debian cloud image release 20261103-2651.
func DefaultImages() []GuestImage {
	return []GuestImage{
		{
			Location: "https://cloud.debian.org/images/cloud/trixie/20261103-2651/debian-13-genericcloud-amd64-20261103-2651.qcow2",
			Arch:     "x86_64",
			Digest:   "sha512:d25999de0770d4cde1be72c299ba3ad94eac7ea8fd4d18f8cc86c69df69337e2e8a91d64465a9bfd8f2a78c566fcbcb0842eacc91c09efdef72d719d9f13b535",
		},
		{
			Location: "https://cloud.debian.org/images/cloud/trixie/20261103-2651/debian-13-genericcloud-arm64-20261103-2651.qcow2",
			Arch:     "aarch64",
			Digest:   "sha512:5d3ecec46fd29605db4084388a1e2eb82fd19a80202898f962840ea73793261de721e505e3877c829ae86c37fdd2f6c205b0b3b1337a89d0d4b98d9081adc0c2",
		},
	}
}
