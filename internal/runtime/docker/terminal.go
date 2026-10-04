package docker

import (
	"io"
	"os"

	"github.com/moby/moby/client"
	"golang.org/x/term"
)

// terminal wraps the user's stdin when it is a real terminal, giving Shell
// raw mode, the current size and resize notifications. When stdin is not a
// terminal (tests, pipes) every method is a harmless no-op.
type terminal struct {
	fd    int
	isTTY bool
}

func newTerminal(stdin io.Reader) *terminal {
	f, ok := stdin.(*os.File)
	if !ok {
		return &terminal{}
	}
	fd := int(f.Fd())
	return &terminal{fd: fd, isTTY: term.IsTerminal(fd)}
}

func (t *terminal) size() client.ConsoleSize {
	if !t.isTTY {
		return client.ConsoleSize{}
	}
	w, h, err := term.GetSize(t.fd)
	if err != nil || w <= 0 || h <= 0 {
		return client.ConsoleSize{}
	}
	return client.ConsoleSize{Height: uint(h), Width: uint(w)}
}

// makeRaw switches the terminal to raw mode and returns the restore func.
func (t *terminal) makeRaw() (func(), error) {
	if !t.isTTY {
		return func() {}, nil
	}
	state, err := term.MakeRaw(t.fd)
	if err != nil {
		return func() {}, err
	}
	return func() { _ = term.Restore(t.fd, state) }, nil
}
