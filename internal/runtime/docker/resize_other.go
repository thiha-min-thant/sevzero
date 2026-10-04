//go:build !unix

package docker

// onResize is a no-op where SIGWINCH does not exist.
func (t *terminal) onResize(fn func(h, w uint)) func() {
	return func() {}
}
