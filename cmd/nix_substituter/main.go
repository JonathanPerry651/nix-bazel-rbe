package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"github.com/example/nix-bazel-rbe/pkg/nixcache"
	"github.com/example/nix-bazel-rbe/pkg/nixnar"
	"github.com/klauspost/compress/zstd"
)

func main() {
	var (
		cacheURL      = flag.String("cache-url", nixcache.DefaultCacheURL, "Binary cache base URL")
		storePath     = flag.String("store-path", "", "Expected /nix/store/<hash>-<name> path")
		narURL        = flag.String("url", "", "Relative NAR URL from .narinfo")
		compression   = flag.String("compression", "xz", "NAR compression (xz or none)")
		fileHash      = flag.String("file-hash", "", "Expected compressed FileHash (sha256:<nix-base32>)")
		narHash       = flag.String("nar-hash", "", "Expected uncompressed NarHash (sha256:<nix-base32>)")
		narSize       = flag.Int64("nar-size", 0, "Expected uncompressed NarSize")
		references    = flag.String("references", "", "Comma-separated runtime reference store names")
		sig           = flag.String("sig", "", "Ed25519 signature from .narinfo")
		trustedPubKey = flag.String("trusted-pub-key", nixcache.DefaultNixOSPublicKey, "Trusted binary cache public key")
		outNAR        = flag.String("out-nar", "", "Output .nar file path")
		outRefs       = flag.String("out-refs", "", "Output .refs.json file path")
	)
	flag.Parse()

	if *storePath == "" || *narURL == "" || *narHash == "" || *outNAR == "" || *outRefs == "" {
		fmt.Fprintln(os.Stderr, "nix_substituter: --store-path, --url, --nar-hash, --out-nar, and --out-refs are required")
		os.Exit(2)
	}

	var refs []string
	if *references != "" {
		for _, r := range strings.Split(*references, ",") {
			if r = strings.TrimSpace(r); r != "" {
				refs = append(refs, r)
			}
		}
	}

	info := &nixcache.NarInfo{
		StorePath:   *storePath,
		URL:         *narURL,
		Compression: *compression,
		FileHash:    *fileHash,
		NarHash:     *narHash,
		NarSize:     *narSize,
		References:  refs,
		Sig:         *sig,
	}

	if *trustedPubKey != "" {
		if err := nixcache.VerifyNarInfoSignature(info, []string{*trustedPubKey}); err != nil {
			fmt.Fprintf(os.Stderr, "nix_substituter: signature verification failed: %v\n", err)
			os.Exit(1)
		}
	}

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Minute)
	defer cancel()

	fullURL := strings.TrimRight(*cacheURL, "/") + "/" + strings.TrimLeft(*narURL, "/")
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, fullURL, nil)
	if err != nil {
		fmt.Fprintf(os.Stderr, "nix_substituter: bad request: %v\n", err)
		os.Exit(1)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		fmt.Fprintf(os.Stderr, "nix_substituter: fetch %s failed: %v\n", fullURL, err)
		os.Exit(1)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		fmt.Fprintf(os.Stderr, "nix_substituter: GET %s returned HTTP %d\n", fullURL, resp.StatusCode)
		os.Exit(1)
	}

	// Stream compressed download to a temp file while hashing FileHash.
	tmpCompressed, err := os.CreateTemp("", "nix-sub-compressed-*")
	if err != nil {
		fmt.Fprintf(os.Stderr, "nix_substituter: temp file: %v\n", err)
		os.Exit(1)
	}
	defer os.Remove(tmpCompressed.Name())
	defer tmpCompressed.Close()

	fileHasher := sha256.New()
	if _, err := io.Copy(io.MultiWriter(tmpCompressed, fileHasher), resp.Body); err != nil {
		fmt.Fprintf(os.Stderr, "nix_substituter: download failed: %v\n", err)
		os.Exit(1)
	}
	if *fileHash != "" {
		gotFileHash := "sha256:" + nixnar.EncodeNixBase32(fileHasher.Sum(nil))
		if gotFileHash != *fileHash {
			fmt.Fprintf(os.Stderr, "nix_substituter: FileHash mismatch for %s: got %s, want %s\n", *storePath, gotFileHash, *fileHash)
			os.Exit(1)
		}
	}
	if _, err := tmpCompressed.Seek(0, io.SeekStart); err != nil {
		fmt.Fprintf(os.Stderr, "nix_substituter: seek failed: %v\n", err)
		os.Exit(1)
	}

	if err := os.MkdirAll(filepath.Dir(*outNAR), 0o755); err != nil {
		fmt.Fprintf(os.Stderr, "nix_substituter: mkdir %s: %v\n", filepath.Dir(*outNAR), err)
		os.Exit(1)
	}
	if err := os.MkdirAll(filepath.Dir(*outRefs), 0o755); err != nil {
		fmt.Fprintf(os.Stderr, "nix_substituter: mkdir %s: %v\n", filepath.Dir(*outRefs), err)
		os.Exit(1)
	}
	outFile, err := os.Create(*outNAR)
	if err != nil {
		fmt.Fprintf(os.Stderr, "nix_substituter: create %s: %v\n", *outNAR, err)
		os.Exit(1)
	}

	var narStream io.Reader
	var cmd *exec.Cmd
	var stderrBuf bytes.Buffer
	switch *compression {
	case "", "none":
		narStream = tmpCompressed
	case "xz":
		xzPath, err := exec.LookPath("xz")
		if err != nil {
			xzPath = "/usr/bin/xz"
		}
		cmd = exec.CommandContext(ctx, xzPath, "-dc")
		cmd.Stdin = tmpCompressed
		cmd.Stderr = &stderrBuf
		stdout, err := cmd.StdoutPipe()
		if err != nil {
			outFile.Close()
			fmt.Fprintf(os.Stderr, "nix_substituter: xz pipe: %v\n", err)
			os.Exit(1)
		}
		if err := cmd.Start(); err != nil {
			outFile.Close()
			fmt.Fprintf(os.Stderr, "nix_substituter: start %s: %v\n", xzPath, err)
			os.Exit(1)
		}
		narStream = stdout
	case "zstd", "zst":
		zr, err := zstd.NewReader(tmpCompressed)
		if err != nil {
			outFile.Close()
			fmt.Fprintf(os.Stderr, "nix_substituter: zstd reader: %v\n", err)
			os.Exit(1)
		}
		defer zr.Close()
		narStream = zr
	default:
		outFile.Close()
		fmt.Fprintf(os.Stderr, "nix_substituter: unsupported compression %q\n", *compression)
		os.Exit(1)
	}

	// Validate NAR structure and compute uncompressed NarHash/NarSize while writing outFile.
	gotNarHash, gotNarSize, err := nixnar.ValidateNAR(io.TeeReader(narStream, outFile))
	if cmd != nil {
		if waitErr := cmd.Wait(); waitErr != nil {
			outFile.Close()
			fmt.Fprintf(os.Stderr, "nix_substituter: xz failed: %v (%s)\n", waitErr, stderrBuf.String())
			os.Exit(1)
		}
	}
	if err != nil {
		outFile.Close()
		fmt.Fprintf(os.Stderr, "nix_substituter: invalid NAR for %s: %v\n", *storePath, err)
		os.Exit(1)
	}
	if err := outFile.Close(); err != nil {
		fmt.Fprintf(os.Stderr, "nix_substituter: close %s: %v\n", *outNAR, err)
		os.Exit(1)
	}

	if gotNarHash != *narHash {
		fmt.Fprintf(os.Stderr, "nix_substituter: NarHash mismatch for %s: got %s, want %s\n", *storePath, gotNarHash, *narHash)
		os.Exit(1)
	}
	if *narSize > 0 && gotNarSize != *narSize {
		fmt.Fprintf(os.Stderr, "nix_substituter: NarSize mismatch for %s: got %d, want %d\n", *storePath, gotNarSize, *narSize)
		os.Exit(1)
	}

	meta := struct {
		StorePath  string   `json:"storePath"`
		StoreName  string   `json:"storeName"`
		NarHash    string   `json:"narHash"`
		NarSize    int64    `json:"narSize"`
		References []string `json:"references"`
	}{
		StorePath:  info.StorePath,
		StoreName:  info.StoreName(),
		NarHash:    gotNarHash,
		NarSize:    gotNarSize,
		References: info.References,
	}
	refsBytes, err := json.MarshalIndent(meta, "", "  ")
	if err != nil {
		fmt.Fprintf(os.Stderr, "nix_substituter: marshal refs: %v\n", err)
		os.Exit(1)
	}
	if err := os.WriteFile(*outRefs, append(refsBytes, '\n'), 0o644); err != nil {
		fmt.Fprintf(os.Stderr, "nix_substituter: write %s: %v\n", *outRefs, err)
		os.Exit(1)
	}
}
