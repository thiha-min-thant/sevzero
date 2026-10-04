//go:build unix

package docker

import (
	"os"
	"os/signal"
	"syscall"

	"golang.org/x/term"
)

// onResize calls fn with the new height and width whenever the terminal is
// resized, and once immediately. The returned func stops the watcher.
func (t *terminal) onResize(fn func(h, w uint)) func() {
	if !t.isTTY {
		return func() {}
	}
	report := func() {
		w, h, err := term.GetSize(t.fd)
		if err == nil && w > 0 && h > 0 {
			fn(uint(h), uint(w))
		}
	}
	report()
	sigs := make(chan os.Signal, 1)
	signal.Notify(sigs, syscall.SIGWINCH)
	done := make(chan struct{})
	go func() {
		for {
			select {
			case <-sigs:
				report()
			case <-done:
				return
			}
		}
	}()
	return func() {
		signal.Stop(sigs)
		close(done)
	}
}
