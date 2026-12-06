package docker

import (
	"context"
	"os"
	"os/exec"
	"strings"
	"time"
)

const hostProbeTimeout = 5 * time.Second

// resolveHost decides which Docker endpoint to talk to. DOCKER_HOST wins.
// Otherwise the Docker CLI's current context is asked, so Colima, Docker
// Desktop and other setups with a non-default socket work without extra
// configuration. An empty result means "use the SDK default".
func resolveHost(ctx context.Context, getenv func(string) string, run func(ctx context.Context, name string, args ...string) ([]byte, error)) string {
	if h := strings.TrimSpace(getenv("DOCKER_HOST")); h != "" {
		return h
	}
	tctx, cancel := context.WithTimeout(ctx, hostProbeTimeout)
	defer cancel()
	out, err := run(tctx, "docker", "context", "inspect", "--format", `{{(index .Endpoints "docker").Host}}`)
	if err != nil {
		return ""
	}
	h := strings.TrimSpace(string(out))
	if !strings.Contains(h, "://") {
		return ""
	}
	return h
}

func runCommand(ctx context.Context, name string, args ...string) ([]byte, error) {
	return exec.CommandContext(ctx, name, args...).Output()
}

func defaultHost(ctx context.Context) string {
	return resolveHost(ctx, os.Getenv, runCommand)
}
