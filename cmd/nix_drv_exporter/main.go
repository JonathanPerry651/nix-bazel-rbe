package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"strings"
	"time"

	"github.com/example/nix-bazel-rbe/pkg/nixcache"
	"github.com/example/nix-bazel-rbe/pkg/nixdrv"
)

func main() {
	var (
		cacheURL      = flag.String("cache-url", nixcache.DefaultCacheURL, "Binary cache base URL")
		trustedPubKey = flag.String("trusted-pub-key", nixcache.DefaultNixOSPublicKey, "Trusted binary cache Ed25519 public key")
		rootsFlag     = flag.String("roots", "", "Comma-separated /nix/store/<hash>-<name> or <hash>-<name> roots")
		outFile       = flag.String("out", "nix/nix.lock.json", "Output lock JSON path")
	)
	flag.Parse()

	if *rootsFlag == "" {
		fmt.Fprintln(os.Stderr, "nix_drv_exporter: --roots is required")
		os.Exit(2)
	}
	roots := strings.Split(*rootsFlag, ",")
	for i := range roots {
		roots[i] = strings.TrimSpace(roots[i])
	}

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()

	var trusted []string
	if *trustedPubKey != "" {
		trusted = []string{*trustedPubKey}
	}
	closure, err := nixcache.ResolveClosure(ctx, nil, *cacheURL, roots, trusted)
	if err != nil {
		fmt.Fprintf(os.Stderr, "nix_drv_exporter: resolve closure failed: %v\n", err)
		os.Exit(1)
	}

	lock := nixdrv.LockFile{
		CacheURL:      *cacheURL,
		TrustedPubKey: *trustedPubKey,
		Roots:         roots,
		Packages:      make(map[string]nixdrv.LockEntry, len(closure)),
	}
	for name, info := range closure {
		lock.Packages[name] = nixdrv.LockEntry{
			StoreName:   name,
			StorePath:   info.StorePath,
			URL:         info.URL,
			Compression: info.Compression,
			FileHash:    info.FileHash,
			FileSize:    info.FileSize,
			NarHash:     info.NarHash,
			NarSize:     info.NarSize,
			References:  info.References,
			Sig:         info.Sig,
		}
	}

	data, err := json.MarshalIndent(lock, "", "  ")
	if err != nil {
		fmt.Fprintf(os.Stderr, "nix_drv_exporter: marshal: %v\n", err)
		os.Exit(1)
	}
	if err := os.WriteFile(*outFile, append(data, '\n'), 0o644); err != nil {
		fmt.Fprintf(os.Stderr, "nix_drv_exporter: write %s: %v\n", *outFile, err)
		os.Exit(1)
	}
	fmt.Printf("Wrote %d verified packages to %s\n", len(lock.Packages), *outFile)
}
