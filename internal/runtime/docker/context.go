package docker

import (
	"archive/tar"
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/thiha-min-thant/sevzero/internal/scenario"
)

// BuildContext packs a scenario directory into a deterministic tar archive
// for docker build. solution.sh and dotfiles are never included, whatever
// depth they sit at, so a Dockerfile cannot copy the solution into the
// image even by accident. The returned hash identifies the content, which
// lets unchanged scenarios reuse their image.
func BuildContext(dir string) (archive []byte, hash string, err error) {
	var buf bytes.Buffer
	tw := tar.NewWriter(&buf)
	err = filepath.WalkDir(dir, func(path string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		rel, err := filepath.Rel(dir, path)
		if err != nil {
			return err
		}
		if rel == "." {
			return nil
		}
		name := d.Name()
		if strings.HasPrefix(name, ".") {
			if d.IsDir() {
				return fs.SkipDir
			}
			return nil
		}
		if name == scenario.FileSolution {
			return nil
		}
		info, err := d.Info()
		if err != nil {
			return err
		}
		link := ""
		if info.Mode()&fs.ModeSymlink != 0 {
			if link, err = os.Readlink(path); err != nil {
				return err
			}
		}
		hdr, err := tar.FileInfoHeader(info, link)
		if err != nil {
			return err
		}
		hdr.Name = filepath.ToSlash(rel)
		if d.IsDir() {
			hdr.Name += "/"
		}
		// Strip everything that varies between machines so the hash only
		// reflects content and permissions.
		hdr.ModTime = time.Unix(0, 0)
		hdr.AccessTime = time.Time{}
		hdr.ChangeTime = time.Time{}
		hdr.Uid, hdr.Gid = 0, 0
		hdr.Uname, hdr.Gname = "", ""
		hdr.Format = tar.FormatPAX
		if err := tw.WriteHeader(hdr); err != nil {
			return err
		}
		if !info.Mode().IsRegular() {
			return nil
		}
		f, err := os.Open(path)
		if err != nil {
			return err
		}
		defer f.Close()
		if _, err := io.Copy(tw, f); err != nil {
			return fmt.Errorf("add %s to build context: %w", rel, err)
		}
		return nil
	})
	if err != nil {
		return nil, "", fmt.Errorf("build context for %s: %w", dir, err)
	}
	if err := tw.Close(); err != nil {
		return nil, "", err
	}
	sum := sha256.Sum256(buf.Bytes())
	return buf.Bytes(), hex.EncodeToString(sum[:]), nil
}

// ImageTag names the image built for a scenario at a given content hash.
func ImageTag(spec *scenario.Spec, hash string) string {
	if len(hash) > 12 {
		hash = hash[:12]
	}
	return "sevzero/" + strings.ReplaceAll(spec.ID, "/", "-") + ":" + hash
}
