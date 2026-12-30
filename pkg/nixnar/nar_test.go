package nixnar

import (
	"bytes"
	"os"
	"path/filepath"
	"testing"
)

func TestNARCrossDerivationSymlinkRoundTrip(t *testing.T) {
	src := t.TempDir()
	// Create nested dirs, regular file, executable script, and dangling cross-derivation symlinks.
	if err := os.MkdirAll(filepath.Join(src, "lib"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(src, "bin"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(src, "lib", "pkg.pc"), []byte("prefix=/nix/store/b6mjyiadysqlh7nps52faznnqmp32604-zlib-1.3.1\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(src, "bin", "tool"), []byte("#!/nix/store/5mggl63y9gccnmhxhsdfdd9j4j4dgcsz-bash-5.2p37/bin/bash\necho ok\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	// Dangling symlink pointing across derivation boundary.
	wantTarget := "/nix/store/b6mjyiadysqlh7nps52faznnqmp32604-zlib-1.3.1/lib/libz.so.1.3.1"
	if err := os.Symlink(wantTarget, filepath.Join(src, "lib", "libz.so")); err != nil {
		t.Fatal(err)
	}
	// Relative dangling symlink.
	if err := os.Symlink("../nonexistent/file", filepath.Join(src, "bin", "rel-link")); err != nil {
		t.Fatal(err)
	}

	var buf1, buf2 bytes.Buffer
	if err := WriteNAR(&buf1, src); err != nil {
		t.Fatalf("WriteNAR #1 failed: %v", err)
	}
	if err := WriteNAR(&buf2, src); err != nil {
		t.Fatalf("WriteNAR #2 failed: %v", err)
	}
	if !bytes.Equal(buf1.Bytes(), buf2.Bytes()) {
		t.Fatal("WriteNAR is not deterministic")
	}

	hash, size, err := ValidateNAR(bytes.NewReader(buf1.Bytes()))
	if err != nil {
		t.Fatalf("ValidateNAR failed: %v", err)
	}
	if size != int64(buf1.Len()) {
		t.Fatalf("ValidateNAR size = %d, want %d", size, buf1.Len())
	}
	if len(hash) != len("sha256:")+52 {
		t.Fatalf("unexpected nix base32 hash %q", hash)
	}

	dst := filepath.Join(t.TempDir(), "unpacked")
	if err := ExtractNAR(bytes.NewReader(buf1.Bytes()), dst); err != nil {
		t.Fatalf("ExtractNAR failed: %v", err)
	}
	gotTarget, err := os.Readlink(filepath.Join(dst, "lib", "libz.so"))
	if err != nil {
		t.Fatalf("Readlink failed: %v", err)
	}
	if gotTarget != wantTarget {
		t.Fatalf("symlink target = %q, want %q", gotTarget, wantTarget)
	}
	gotRel, err := os.Readlink(filepath.Join(dst, "bin", "rel-link"))
	if err != nil || gotRel != "../nonexistent/file" {
		t.Fatalf("relative symlink = %q (err=%v)", gotRel, err)
	}
	info, err := os.Lstat(filepath.Join(dst, "bin", "tool"))
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode()&0o111 == 0 {
		t.Fatalf("expected executable bit preserved, got mode %v", info.Mode())
	}

	refs, err := ScanReferences(dst, []string{
		"b6mjyiadysqlh7nps52faznnqmp32604-zlib-1.3.1",
		"5mggl63y9gccnmhxhsdfdd9j4j4dgcsz-bash-5.2p37",
		"00000000000000000000000000000000-unused-1.0",
	})
	if err != nil {
		t.Fatalf("ScanReferences failed: %v", err)
	}
	if len(refs) != 2 || refs[0] != "5mggl63y9gccnmhxhsdfdd9j4j4dgcsz-bash-5.2p37" || refs[1] != "b6mjyiadysqlh7nps52faznnqmp32604-zlib-1.3.1" {
		t.Fatalf("unexpected refs: %v", refs)
	}
}

func TestEncodeNixBase32KnownVector(t *testing.T) {
	// `nix-hash --type sha256 --base32 --flat /dev/null` is:
	// 0mdqa9w1p6cmli6976v4wi0sw9r4p5prkj7lzfd1877wk11c9c73
	got := SHA256NixBase32(nil)
	want := "sha256:0mdqa9w1p6cmli6976v4wi0sw9r4p5prkj7lzfd1877wk11c9c73"
	if got != want {
		t.Fatalf("SHA256NixBase32(empty) = %q, want %q", got, want)
	}
}
