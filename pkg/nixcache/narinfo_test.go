package nixcache

import (
	"strings"
	"testing"
)

func TestVerifyRealCacheNixOSNarInfoSignature(t *testing.T) {
	// Captured verbatim from https://cache.nixos.org/yswhm937rg2p3dm0xxbixkra8wb46fli.narinfo
	const sample = `StorePath: /nix/store/yswhm937rg2p3dm0xxbixkra8wb46fli-zlib-1.3.1-dev
URL: nar/12gpr2pmsipn8c1bqai4qp6cpknp0lczr8nw5sp0zj3w4rx1yn3x.nar.xz
Compression: xz
FileHash: sha256:12gpr2pmsipn8c1bqai4qp6cpknp0lczr8nw5sp0zj3w4rx1yn3x
FileSize: 27376
NarHash: sha256:141ac7yp6c861ih1cfac14r7496yjyfzaamgb4zjfjj7rma6n7cg
NarSize: 115240
References: b6mjyiadysqlh7nps52faznnqmp32604-zlib-1.3.1 yswhm937rg2p3dm0xxbixkra8wb46fli-zlib-1.3.1-dev
Deriver: lhfzf7qahmbsbslxyqjcbvnmsgajvw2x-zlib-1.3.1.drv
Sig: cache.nixos.org-1:FuW6EkyqgxJuEBbWSVngu8wNkLJsKUmNbXCLLt1kgApY7AsGHOaQfsSBscDo9t3wqThhP/nbFF4mfx7kWhHTCQ==
`
	info, err := ParseNarInfo(strings.NewReader(sample))
	if err != nil {
		t.Fatalf("ParseNarInfo failed: %v", err)
	}
	if info.StoreName() != "yswhm937rg2p3dm0xxbixkra8wb46fli-zlib-1.3.1-dev" {
		t.Fatalf("unexpected StoreName: %q", info.StoreName())
	}
	if err := VerifyNarInfoSignature(info, []string{DefaultNixOSPublicKey}); err != nil {
		t.Fatalf("VerifyNarInfoSignature failed on real cache.nixos.org narinfo: %v", err)
	}

	// Tampering with NarHash must fail signature verification.
	tampered := *info
	tampered.NarHash = "sha256:0000000000000000000000000000000000000000000000000000"
	if err := VerifyNarInfoSignature(&tampered, []string{DefaultNixOSPublicKey}); err == nil {
		t.Fatal("expected signature verification failure for tampered NarHash")
	}
}
