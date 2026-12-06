package main

import (
	"fmt"
	"runtime"
	"runtime/debug"
	"strings"

	"github.com/spf13/cobra"
)

// version is overridden at build time with -ldflags "-X main.version=...".
var version = "dev"

func newVersionCmd() *cobra.Command {
	return &cobra.Command{
		Use:     "version",
		Short:   "Print the sev version",
		GroupID: groupTools,
		Args:    cobra.NoArgs,
		RunE: func(cmd *cobra.Command, _ []string) error {
			v := resolveVersion(version, debug.ReadBuildInfo)
			_, err := fmt.Fprintf(cmd.OutOrStdout(), "sev %s (%s %s/%s)\n", v, runtime.Version(), runtime.GOOS, runtime.GOARCH)
			return err
		},
	}
}

func resolveVersion(configured string, readBuildInfo func() (*debug.BuildInfo, bool)) string {
	if configured != "" && configured != "dev" {
		return configured
	}
	if readBuildInfo == nil {
		return "dev"
	}
	bi, ok := readBuildInfo()
	if !ok || bi == nil {
		return "dev"
	}

	var rev string
	var dirty bool
	for _, s := range bi.Settings {
		switch s.Key {
		case "vcs.revision":
			rev = s.Value
		case "vcs.modified":
			dirty = s.Value == "true"
		}
	}
	if len(rev) > 7 {
		rev = rev[:7]
	}

	if bi.Main.Version != "" && bi.Main.Version != "(devel)" {
		v := bi.Main.Version
		if rev != "" && !strings.Contains(v, rev) {
			v += "+" + rev
		}
		if dirty && !strings.HasSuffix(v, "-dirty") {
			v += "-dirty"
		}
		return v
	}
	if rev != "" {
		v := "dev-" + rev
		if dirty {
			v += "-dirty"
		}
		return v
	}
	return "dev"
}
