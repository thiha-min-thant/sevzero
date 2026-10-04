package docker

import (
	"os"
	"os/exec"
	"strings"
)

// resolveHost decides which Docker endpoint to talk to. DOCKER_HOST wins.
// Otherwise the Docker CLI's current context is asked, so Colima, Docker
// Desktop and other setups with a non-default socket work without extra
// configuration. An empty result means "use the SDK default".
func resolveHost(getenv func(string) string, run func(name string, args ...string) ([]byte, error)) string {
	if h := strings.TrimSpace(getenv("DOCKER_HOST")); h != "" {
		return h
	}
	out, err := run("docker", "context", "inspect", "--format", `{{(index .Endpoints "docker").Host}}`)
	if err != nil {
		return ""
	}
	h := strings.TrimSpace(string(out))
	if !strings.Contains(h, "://") {
		return ""
	}
	return h
}

func runCommand(name string, args ...string) ([]byte, error) {
	return exec.Command(name, args...).Output()
}

func defaultHost() string {
	return resolveHost(os.Getenv, runCommand)
}
