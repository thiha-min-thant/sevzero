package vm

import (
	"bytes"
	"context"
	"errors"
	"io"
	"os/exec"
)

type command struct {
	name  string
	args  []string
	env   []string
	stdin io.Reader
}

type result struct {
	exitCode int
	stdout   string
	stderr   string
}

type runner func(ctx context.Context, c command, stream io.Writer) (result, error)

func execRunner(ctx context.Context, c command, stream io.Writer) (result, error) {
	cmd := exec.CommandContext(ctx, c.name, c.args...)
	cmd.Env = c.env
	cmd.Stdin = c.stdin
	var stdout, stderr bytes.Buffer
	if stream != nil {
		cmd.Stdout = io.MultiWriter(&stdout, stream)
		cmd.Stderr = io.MultiWriter(&stderr, stream)
	} else {
		cmd.Stdout = &stdout
		cmd.Stderr = &stderr
	}
	err := cmd.Run()
	res := result{stdout: stdout.String(), stderr: stderr.String()}
	if err == nil {
		return res, nil
	}
	var exitErr *exec.ExitError
	if errors.As(err, &exitErr) {
		res.exitCode = exitErr.ExitCode()
		return res, nil
	}
	return res, err
}
