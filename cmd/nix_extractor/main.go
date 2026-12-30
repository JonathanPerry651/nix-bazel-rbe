package main

import (
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"

	"github.com/example/nix-bazel-rbe/pkg/nixnar"
)

type extractList []string

func (l *extractList) String() string { return strings.Join(*l, ",") }
func (l *extractList) Set(v string) error {
	*l = append(*l, v)
	return nil
}

func main() {
	var (
		narPath  = flag.String("nar", "", "Input canonical .nar archive")
		extracts extractList
	)
	flag.Var(&extracts, "extract", "REL_IN_NAR:DEST_PATH file to extract")
	flag.Parse()

	if *narPath == "" || len(extracts) == 0 {
		fmt.Fprintln(os.Stderr, "nix_extractor: --nar and at least one --extract are required")
		os.Exit(2)
	}

	tmpDir, err := os.MkdirTemp("", "nix-extract-*")
	if err != nil {
		fmt.Fprintf(os.Stderr, "nix_extractor: temp dir: %v\n", err)
		os.Exit(1)
	}
	defer func() { _ = nixnar.RemoveTreeWritable(tmpDir) }()

	f, err := os.Open(*narPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "nix_extractor: open %s: %v\n", *narPath, err)
		os.Exit(1)
	}
	dest := filepath.Join(tmpDir, "out")
	if err := nixnar.ExtractNAR(f, dest); err != nil {
		f.Close()
		fmt.Fprintf(os.Stderr, "nix_extractor: extract NAR %s: %v\n", *narPath, err)
		os.Exit(1)
	}
	_ = f.Close()

	for _, entry := range extracts {
		rel, dst, ok := strings.Cut(entry, ":")
		if !ok || rel == "" || dst == "" {
			fmt.Fprintf(os.Stderr, "nix_extractor: invalid --extract %q (want REL:DEST)\n", entry)
			os.Exit(2)
		}
		src := filepath.Join(dest, filepath.FromSlash(rel))
		if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
			fmt.Fprintf(os.Stderr, "nix_extractor: mkdir %s: %v\n", filepath.Dir(dst), err)
			os.Exit(1)
		}
		if err := copyFile(src, dst); err != nil {
			fmt.Fprintf(os.Stderr, "nix_extractor: copy %s -> %s: %v\n", src, dst, err)
			os.Exit(1)
		}
	}
}

func copyFile(src, dst string) error {
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	out, err := os.OpenFile(dst, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o644)
	if err != nil {
		return err
	}
	if _, err := io.Copy(out, in); err != nil {
		out.Close()
		return err
	}
	return out.Close()
}
