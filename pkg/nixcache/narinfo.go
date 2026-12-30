package nixcache

import (
	"bufio"
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"net/http"
	"sort"
	"strconv"
	"strings"
)

// DefaultCacheURL is the upstream NixOS binary cache URL.
const DefaultCacheURL = "https://cache.nixos.org"

// DefaultNixOSPublicKey is the official Ed25519 signing key for cache.nixos.org.
const DefaultNixOSPublicKey = "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY="

// NarInfo represents a parsed Nix binary cache .narinfo file.
type NarInfo struct {
	StorePath   string   `json:"storePath"`
	URL         string   `json:"url"`
	Compression string   `json:"compression"`
	FileHash    string   `json:"fileHash"`
	FileSize    int64    `json:"fileSize"`
	NarHash     string   `json:"narHash"`
	NarSize     int64    `json:"narSize"`
	References  []string `json:"references"`
	Deriver     string   `json:"deriver,omitempty"`
	Sig         string   `json:"sig"`
}

// StoreName returns the basename of StorePath (e.g. "<hash>-<name>").
func (n *NarInfo) StoreName() string {
	if idx := strings.LastIndexByte(n.StorePath, '/'); idx >= 0 {
		return n.StorePath[idx+1:]
	}
	return n.StorePath
}

// ParseNarInfo parses a .narinfo text payload.
func ParseNarInfo(r io.Reader) (*NarInfo, error) {
	info := &NarInfo{}
	scanner := bufio.NewScanner(r)
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" {
			continue
		}
		key, val, ok := strings.Cut(line, ":")
		if !ok {
			return nil, fmt.Errorf("malformed narinfo line %q", line)
		}
		key = strings.TrimSpace(key)
		val = strings.TrimSpace(val)
		switch key {
		case "StorePath":
			info.StorePath = val
		case "URL":
			info.URL = val
		case "Compression":
			info.Compression = val
		case "FileHash":
			info.FileHash = val
		case "FileSize":
			sz, err := strconv.ParseInt(val, 10, 64)
			if err != nil {
				return nil, fmt.Errorf("invalid FileSize %q: %w", val, err)
			}
			info.FileSize = sz
		case "NarHash":
			info.NarHash = val
		case "NarSize":
			sz, err := strconv.ParseInt(val, 10, 64)
			if err != nil {
				return nil, fmt.Errorf("invalid NarSize %q: %w", val, err)
			}
			info.NarSize = sz
		case "References":
			if val != "" {
				info.References = strings.Fields(val)
			}
		case "Deriver":
			info.Deriver = val
		case "Sig":
			info.Sig = val
		}
	}
	if err := scanner.Err(); err != nil {
		return nil, err
	}
	if info.StorePath == "" || info.URL == "" || info.NarHash == "" {
		return nil, errors.New("narinfo missing required StorePath, URL, or NarHash")
	}
	return info, nil
}

// Fingerprint returns the canonical Nix binary-cache signature fingerprint:
// "1;<storePath>;<narHash>;<narSize>;<comma-joined-sorted-full-ref-paths>".
func (n *NarInfo) Fingerprint() string {
	storeDir := "/nix/store"
	if idx := strings.LastIndexByte(n.StorePath, '/'); idx > 0 {
		storeDir = n.StorePath[:idx]
	}
	refs := make([]string, 0, len(n.References))
	for _, ref := range n.References {
		if strings.HasPrefix(ref, "/") {
			refs = append(refs, ref)
		} else {
			refs = append(refs, storeDir+"/"+ref)
		}
	}
	sort.Strings(refs)
	return fmt.Sprintf("1;%s;%s;%d;%s", n.StorePath, n.NarHash, n.NarSize, strings.Join(refs, ","))
}

// VerifyNarInfoSignature verifies info.Sig against trustedPubKeys (format "<name>:<base64-ed25519-pub>").
func VerifyNarInfoSignature(info *NarInfo, trustedPubKeys []string) error {
	if info.Sig == "" {
		return errors.New("narinfo has empty Sig field")
	}
	sigName, sigB64, ok := strings.Cut(info.Sig, ":")
	if !ok {
		return fmt.Errorf("malformed Sig %q", info.Sig)
	}
	sigBytes, err := base64.StdEncoding.DecodeString(sigB64)
	if err != nil {
		return fmt.Errorf("invalid base64 signature: %w", err)
	}
	if len(sigBytes) != ed25519.SignatureSize {
		return fmt.Errorf("invalid Ed25519 signature length %d", len(sigBytes))
	}
	fp := []byte(info.Fingerprint())

	for _, pkEntry := range trustedPubKeys {
		pkName, pkB64, ok := strings.Cut(pkEntry, ":")
		if !ok || pkName != sigName {
			continue
		}
		pkBytes, err := base64.StdEncoding.DecodeString(pkB64)
		if err != nil {
			return fmt.Errorf("invalid base64 public key for %q: %w", pkName, err)
		}
		if len(pkBytes) != ed25519.PublicKeySize {
			return fmt.Errorf("invalid Ed25519 public key length %d for %q", len(pkBytes), pkName)
		}
		if ed25519.Verify(ed25519.PublicKey(pkBytes), fp, sigBytes) {
			return nil
		}
		return fmt.Errorf("Ed25519 signature verification failed for key %q on %s", pkName, info.StorePath)
	}
	return fmt.Errorf("no trusted public key matching %q", sigName)
}

// FetchNarInfo fetches and parses <cacheURL>/<hash>.narinfo.
func FetchNarInfo(ctx context.Context, client *http.Client, cacheURL, hash string) (*NarInfo, error) {
	url := strings.TrimRight(cacheURL, "/") + "/" + hash + ".narinfo"
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return nil, err
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("GET %s returned HTTP %d", url, resp.StatusCode)
	}
	return ParseNarInfo(resp.Body)
}

// ResolveClosure performs BFS from roots (store names "<hash>-<name>" or hashes)
// against cacheURL, verifying each .narinfo signature if trustedPubKeys is non-empty.
func ResolveClosure(ctx context.Context, client *http.Client, cacheURL string, roots []string, trustedPubKeys []string) (map[string]*NarInfo, error) {
	if client == nil {
		client = http.DefaultClient
	}
	seen := make(map[string]*NarInfo)
	queue := make([]string, 0, len(roots))
	for _, r := range roots {
		name := r
		if idx := strings.LastIndexByte(name, '/'); idx >= 0 {
			name = name[idx+1:]
		}
		if len(name) < 32 {
			return nil, fmt.Errorf("invalid store path or hash %q", r)
		}
		queue = append(queue, name[:32])
	}

	seenHashes := make(map[string]bool)
	for len(queue) > 0 {
		h := queue[0]
		queue = queue[1:]
		if seenHashes[h] {
			continue
		}
		seenHashes[h] = true

		info, err := FetchNarInfo(ctx, client, cacheURL, h)
		if err != nil {
			return nil, err
		}
		if len(trustedPubKeys) > 0 {
			if err := VerifyNarInfoSignature(info, trustedPubKeys); err != nil {
				return nil, err
			}
		}
		seen[info.StoreName()] = info
		for _, ref := range info.References {
			if len(ref) >= 32 && !seenHashes[ref[:32]] {
				queue = append(queue, ref[:32])
			}
		}
	}
	return seen, nil
}
