package main

import (
	"crypto/sha256"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"

	"github.com/example/nix-bazel-rbe/pkg/nixnar"
)

type fileMappingFlag []string

func (f *fileMappingFlag) String() string { return strings.Join(*f, ",") }
func (f *fileMappingFlag) Set(v string) error {
	*f = append(*f, v)
	return nil
}

func main() {
	var (
		storePath = flag.String("store-path", "", "Logical /nix/store/<hash>-<name> path")
		outNAR    = flag.String("out-nar", "", "Output .nar file path")
		outRefs   = flag.String("out-refs", "", "Output .refs.json file path")
		files     fileMappingFlag
		symlinks  fileMappingFlag
	)
	flag.Var(&files, "file", "SRC:DEST_REL[:exec] mapping to pack into the store path")
	flag.Var(&symlinks, "symlink", "TARGET:DEST_REL symlink to create inside the store path")
	flag.Parse()

	if *storePath == "" || *outNAR == "" || *outRefs == "" {
		fmt.Fprintln(os.Stderr, "nix_packer: --store-path, --out-nar, and --out-refs are required")
		os.Exit(2)
	}

	stageDir, err := os.MkdirTemp("", "nix-packer-*")
	if err != nil {
		fmt.Fprintf(os.Stderr, "nix_packer: temp dir: %v\n", err)
		os.Exit(1)
	}
	defer os.RemoveAll(stageDir)

	for _, entry := range files {
		parts := strings.Split(entry, ":")
		if len(parts) < 2 || len(parts) > 3 {
			fmt.Fprintf(os.Stderr, "nix_packer: invalid --file %q (want SRC:DEST_REL[:exec])\n", entry)
			os.Exit(2)
		}
		src, rel := parts[0], parts[1]
		execFlag := len(parts) == 3 && parts[2] == "exec"
		dst := filepath.Join(stageDir, filepath.FromSlash(rel))
		if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
			fmt.Fprintf(os.Stderr, "nix_packer: mkdir %s: %v\n", dst, err)
			os.Exit(1)
		}
		if err := copyFile(src, dst, execFlag); err != nil {
			fmt.Fprintf(os.Stderr, "nix_packer: copy %s -> %s: %v\n", src, dst, err)
			os.Exit(1)
		}
	}

	for _, entry := range symlinks {
		target, rel, ok := strings.Cut(entry, ":")
		if !ok {
			fmt.Fprintf(os.Stderr, "nix_packer: invalid --symlink %q (want TARGET:DEST_REL)\n", entry)
			os.Exit(2)
		}
		dst := filepath.Join(stageDir, filepath.FromSlash(rel))
		if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
			fmt.Fprintf(os.Stderr, "nix_packer: mkdir %s: %v\n", dst, err)
			os.Exit(1)
		}
		if err := os.Symlink(target, dst); err != nil {
			fmt.Fprintf(os.Stderr, "nix_packer: symlink %s -> %s: %v\n", dst, target, err)
			os.Exit(1)
		}
	}

	if err := os.MkdirAll(filepath.Dir(*outNAR), 0o755); err != nil {
		fmt.Fprintf(os.Stderr, "nix_packer: mkdir %s: %v\n", filepath.Dir(*outNAR), err)
		os.Exit(1)
	}
	if err := os.MkdirAll(filepath.Dir(*outRefs), 0o755); err != nil {
		fmt.Fprintf(os.Stderr, "nix_packer: mkdir %s: %v\n", filepath.Dir(*outRefs), err)
		os.Exit(1)
	}
	outFile, err := os.Create(*outNAR)
	if err != nil {
		fmt.Fprintf(os.Stderr, "nix_packer: create %s: %v\n", *outNAR, err)
		os.Exit(1)
	}
	h := sha256.New()
	cw := &countingWriter{w: io.MultiWriter(outFile, h)}
	if err := nixnar.WriteNAR(cw, stageDir); err != nil {
		outFile.Close()
		fmt.Fprintf(os.Stderr, "nix_packer: WriteNAR: %v\n", err)
		os.Exit(1)
	}
	if err := outFile.Close(); err != nil {
		fmt.Fprintf(os.Stderr, "nix_packer: close %s: %v\n", *outNAR, err)
		os.Exit(1)
	}

	refs, err := nixnar.ScanReferences(stageDir, nil)
	if err != nil {
		fmt.Fprintf(os.Stderr, "nix_packer: ScanReferences: %v\n", err)
		os.Exit(1)
	}
	storeName := *storePath
	if idx := strings.LastIndexByte(storeName, '/'); idx >= 0 {
		storeName = storeName[idx+1:]
	}
	meta := struct {
		StorePath  string   `json:"storePath"`
		StoreName  string   `json:"storeName"`
		NarHash    string   `json:"narHash"`
		NarSize    int64    `json:"narSize"`
		References []string `json:"references"`
	}{
		StorePath:  *storePath,
		StoreName:  storeName,
		NarHash:    "sha256:" + nixnar.EncodeNixBase32(h.Sum(nil)),
		NarSize:    cw.n,
		References: refs,
	}
	refsBytes, err := json.MarshalIndent(meta, "", "  ")
	if err != nil {
		fmt.Fprintf(os.Stderr, "nix_packer: marshal refs: %v\n", err)
		os.Exit(1)
	}
	if err := os.WriteFile(*outRefs, append(refsBytes, '\n'), 0o644); err != nil {
		fmt.Fprintf(os.Stderr, "nix_packer: write %s: %v\n", *outRefs, err)
		os.Exit(1)
	}
}

type countingWriter struct {
	w io.Writer
	n int64
}

func (c *countingWriter) Write(p []byte) (int, error) {
	n, err := c.w.Write(p)
	c.n += int64(n)
	return n, err
}

func copyFile(src, dst string, forceExec bool) error {
	info, err := os.Stat(src)
	if err != nil {
		return err
	}
	mode := os.FileMode(0o444)
	if forceExec || info.Mode()&0o111 != 0 {
		mode = 0o555
	}
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	out, err := os.OpenFile(dst, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, mode)
	if err != nil {
		return err
	}
	if _, err := io.Copy(out, in); err != nil {
		out.Close()
		return err
	}
	return out.Close()
}
