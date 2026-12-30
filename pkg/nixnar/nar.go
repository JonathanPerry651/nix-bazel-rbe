package nixnar

import (
	"crypto/sha256"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
)

const (
	// nixArchiveMagic is the header written at the start of every NAR stream.
	nixArchiveMagic = "nix-archive-1"

	// nixBase32Chars is the custom base32 alphabet used by Nix (omits e, o, u, t).
	nixBase32Chars = "0123456789abcdfghijklmnpqrsvwxyz"

	// DefaultStoreDir is the standard Nix store path prefix.
	DefaultStoreDir = "/nix/store"
)

// nixStoreRefRe matches /nix/store/<32-char-nix-base32>-<name> references.
var nixStoreRefRe = regexp.MustCompile(`([0123456789abcdfghijklmnpqrsvwxyz]{32})-[0-9a-zA-Z+\-._?=]+`)

// EncodeNixBase32 encodes raw bytes using Nix's reverse-order base32 alphabet.
// For a 32-byte SHA-256 digest this returns a 52-character string matching
// `nix-hash --type sha256 --base32`.
func EncodeNixBase32(src []byte) string {
	dstLen := (len(src)*8 - 1) / 5 + 1
	if len(src) == 0 {
		return ""
	}
	var out strings.Builder
	out.Grow(dstLen)
	for n := dstLen - 1; n >= 0; n-- {
		b := n * 5
		i := b / 8
		j := b % 8
		c := src[i] >> j
		if i+1 < len(src) {
			c |= src[i+1] << (8 - j)
		}
		out.WriteByte(nixBase32Chars[c&0x1f])
	}
	return out.String()
}

// SHA256NixBase32 computes the Nix-formatted "sha256:<nix-base32>" digest of data.
func SHA256NixBase32(data []byte) string {
	sum := sha256.Sum256(data)
	return "sha256:" + EncodeNixBase32(sum[:])
}

// writeString writes a NAR-framed string: 8-byte LE length, payload, zero-padding to 8 bytes.
func writeString(w io.Writer, s string) error {
	return writeBytes(w, []byte(s))
}

func writeBytes(w io.Writer, b []byte) error {
	var lenBuf [8]byte
	binary.LittleEndian.PutUint64(lenBuf[:], uint64(len(b)))
	if _, err := w.Write(lenBuf[:]); err != nil {
		return err
	}
	if len(b) > 0 {
		if _, err := w.Write(b); err != nil {
			return err
		}
	}
	if pad := (8 - len(b)%8) % 8; pad > 0 {
		var zeros [8]byte
		if _, err := w.Write(zeros[:pad]); err != nil {
			return err
		}
	}
	return nil
}

func readBytes(r io.Reader, maxLen uint64) ([]byte, error) {
	var lenBuf [8]byte
	if _, err := io.ReadFull(r, lenBuf[:]); err != nil {
		return nil, err
	}
	n := binary.LittleEndian.Uint64(lenBuf[:])
	if n > maxLen {
		return nil, fmt.Errorf("NAR field length %d exceeds limit %d", n, maxLen)
	}
	buf := make([]byte, n)
	if n > 0 {
		if _, err := io.ReadFull(r, buf); err != nil {
			return nil, err
		}
	}
	if pad := (8 - n%8) % 8; pad > 0 {
		var zeros [8]byte
		if _, err := io.ReadFull(r, zeros[:pad]); err != nil {
			return nil, err
		}
		for _, z := range zeros[:pad] {
			if z != 0 {
				return nil, errors.New("non-zero NAR padding bytes")
			}
		}
	}
	return buf, nil
}

func readString(r io.Reader) (string, error) {
	b, err := readBytes(r, 16*1024*1024)
	if err != nil {
		return "", err
	}
	return string(b), nil
}

func expectToken(r io.Reader, want string) error {
	got, err := readString(r)
	if err != nil {
		return err
	}
	if got != want {
		return fmt.Errorf("NAR parse error: expected %q, got %q", want, got)
	}
	return nil
}

// WriteNAR serializes rootPath into canonical deterministic nix-archive-1 format.
// Symlinks are preserved verbatim via os.Readlink without dereferencing targets,
// so cross-derivation / dangling symlinks are faithfully archived.
func WriteNAR(w io.Writer, rootPath string) error {
	if err := writeString(w, nixArchiveMagic); err != nil {
		return err
	}
	return writeNode(w, rootPath)
}

func writeNode(w io.Writer, p string) error {
	info, err := os.Lstat(p)
	if err != nil {
		return err
	}
	if err := writeString(w, "("); err != nil {
		return err
	}
	if err := writeString(w, "type"); err != nil {
		return err
	}

	switch mode := info.Mode(); {
	case mode&os.ModeSymlink != 0:
		target, err := os.Readlink(p)
		if err != nil {
			return err
		}
		if err := writeString(w, "symlink"); err != nil {
			return err
		}
		if err := writeString(w, "target"); err != nil {
			return err
		}
		if err := writeString(w, target); err != nil {
			return err
		}

	case mode.IsRegular():
		if err := writeString(w, "regular"); err != nil {
			return err
		}
		if mode&0o111 != 0 {
			if err := writeString(w, "executable"); err != nil {
				return err
			}
			if err := writeString(w, ""); err != nil {
				return err
			}
		}
		if err := writeString(w, "contents"); err != nil {
			return err
		}
		if err := writeFileContents(w, p, uint64(info.Size())); err != nil {
			return err
		}

	case mode.IsDir():
		if err := writeString(w, "directory"); err != nil {
			return err
		}
		entries, err := os.ReadDir(p)
		if err != nil {
			return err
		}
		sort.Slice(entries, func(i, j int) bool {
			return entries[i].Name() < entries[j].Name()
		})
		for _, entry := range entries {
			if err := writeString(w, "entry"); err != nil {
				return err
			}
			if err := writeString(w, "("); err != nil {
				return err
			}
			if err := writeString(w, "name"); err != nil {
				return err
			}
			if err := writeString(w, entry.Name()); err != nil {
				return err
			}
			if err := writeString(w, "node"); err != nil {
				return err
			}
			if err := writeNode(w, filepath.Join(p, entry.Name())); err != nil {
				return err
			}
			if err := writeString(w, ")"); err != nil {
				return err
			}
		}

	default:
		return fmt.Errorf("unsupported file type in NAR: %s (%v)", p, mode)
	}

	return writeString(w, ")")
}

func writeFileContents(w io.Writer, p string, size uint64) error {
	f, err := os.Open(p)
	if err != nil {
		return err
	}
	defer f.Close()

	var lenBuf [8]byte
	binary.LittleEndian.PutUint64(lenBuf[:], size)
	if _, err := w.Write(lenBuf[:]); err != nil {
		return err
	}
	n, err := io.Copy(w, f)
	if err != nil {
		return err
	}
	if uint64(n) != size {
		return fmt.Errorf("file %s changed size during NAR serialization (%d != %d)", p, n, size)
	}
	if pad := (8 - size%8) % 8; pad > 0 {
		var zeros [8]byte
		if _, err := w.Write(zeros[:pad]); err != nil {
			return err
		}
	}
	return nil
}

// ExtractNAR unpacks a canonical nix-archive-1 stream to destPath.
// Symlinks are recreated verbatim via os.Symlink regardless of whether their
// targets currently exist on disk.
func ExtractNAR(r io.Reader, destPath string) error {
	if err := expectToken(r, nixArchiveMagic); err != nil {
		return err
	}
	return extractNode(r, destPath)
}

func extractNode(r io.Reader, destPath string) error {
	if err := expectToken(r, "("); err != nil {
		return err
	}
	if err := expectToken(r, "type"); err != nil {
		return err
	}
	typ, err := readString(r)
	if err != nil {
		return err
	}

	switch typ {
	case "regular":
		tok, err := readString(r)
		if err != nil {
			return err
		}
		exec := false
		if tok == "executable" {
			exec = true
			if err := expectToken(r, ""); err != nil {
				return err
			}
			tok, err = readString(r)
			if err != nil {
				return err
			}
		}
		if tok != "contents" {
			return fmt.Errorf("NAR regular file expected contents, got %q", tok)
		}
		if err := extractFileContents(r, destPath, exec); err != nil {
			return err
		}
		return expectToken(r, ")")

	case "symlink":
		if err := expectToken(r, "target"); err != nil {
			return err
		}
		target, err := readString(r)
		if err != nil {
			return err
		}
		if err := os.Symlink(target, destPath); err != nil {
			return err
		}
		return expectToken(r, ")")

	case "directory":
		if err := os.Mkdir(destPath, 0o755); err != nil {
			return err
		}
		for {
			tok, err := readString(r)
			if err != nil {
				return err
			}
			if tok == ")" {
				return nil
			}
			if tok != "entry" {
				return fmt.Errorf("NAR directory expected entry or ), got %q", tok)
			}
			if err := expectToken(r, "("); err != nil {
				return err
			}
			if err := expectToken(r, "name"); err != nil {
				return err
			}
			name, err := readString(r)
			if err != nil {
				return err
			}
			if name == "" || name == "." || name == ".." || strings.ContainsRune(name, '/') || strings.ContainsRune(name, 0) {
				return fmt.Errorf("invalid NAR directory entry name %q", name)
			}
			if err := expectToken(r, "node"); err != nil {
				return err
			}
			if err := extractNode(r, filepath.Join(destPath, name)); err != nil {
				return err
			}
			if err := expectToken(r, ")"); err != nil {
				return err
			}
		}

	default:
		return fmt.Errorf("unsupported NAR node type %q", typ)
	}
}

func extractFileContents(r io.Reader, destPath string, executable bool) error {
	var lenBuf [8]byte
	if _, err := io.ReadFull(r, lenBuf[:]); err != nil {
		return err
	}
	size := binary.LittleEndian.Uint64(lenBuf[:])
	mode := os.FileMode(0o444)
	if executable {
		mode = 0o555
	}
	f, err := os.OpenFile(destPath, os.O_CREATE|os.O_WRONLY|os.O_EXCL, mode)
	if err != nil {
		return err
	}
	if size > 0 {
		if _, err := io.CopyN(f, r, int64(size)); err != nil {
			f.Close()
			return err
		}
	}
	if err := f.Close(); err != nil {
		return err
	}
	if pad := (8 - size%8) % 8; pad > 0 {
		var zeros [8]byte
		if _, err := io.ReadFull(r, zeros[:pad]); err != nil {
			return err
		}
		for _, z := range zeros[:pad] {
			if z != 0 {
				return errors.New("non-zero NAR file padding bytes")
			}
		}
	}
	return nil
}

// ValidateNAR parses a NAR stream completely without writing to disk,
// returning the Nix-base32 SHA-256 hash and uncompressed byte size.
func ValidateNAR(r io.Reader) (narHash string, narSize int64, err error) {
	h := sha256.New()
	cr := &countingReader{r: io.TeeReader(r, h)}
	if err := expectToken(cr, nixArchiveMagic); err != nil {
		return "", 0, err
	}
	if err := skipNode(cr); err != nil {
		return "", 0, err
	}
	// Drain any trailing bytes to ensure stream integrity (should be 0).
	var extra [1]byte
	if n, err := cr.Read(extra[:]); n > 0 || (err != nil && err != io.EOF) {
		if n > 0 {
			return "", 0, errors.New("unexpected trailing bytes after NAR archive")
		}
		return "", 0, err
	}
	return "sha256:" + EncodeNixBase32(h.Sum(nil)), cr.n, nil
}

type countingReader struct {
	r io.Reader
	n int64
}

func (c *countingReader) Read(p []byte) (int, error) {
	n, err := c.r.Read(p)
	c.n += int64(n)
	return n, err
}

func skipNode(r io.Reader) error {
	if err := expectToken(r, "("); err != nil {
		return err
	}
	if err := expectToken(r, "type"); err != nil {
		return err
	}
	typ, err := readString(r)
	if err != nil {
		return err
	}
	switch typ {
	case "regular":
		tok, err := readString(r)
		if err != nil {
			return err
		}
		if tok == "executable" {
			if err := expectToken(r, ""); err != nil {
				return err
			}
			tok, err = readString(r)
			if err != nil {
				return err
			}
		}
		if tok != "contents" {
			return fmt.Errorf("NAR regular file expected contents, got %q", tok)
		}
		var lenBuf [8]byte
		if _, err := io.ReadFull(r, lenBuf[:]); err != nil {
			return err
		}
		size := binary.LittleEndian.Uint64(lenBuf[:])
		if size > 0 {
			if _, err := io.CopyN(io.Discard, r, int64(size)); err != nil {
				return err
			}
		}
		if pad := (8 - size%8) % 8; pad > 0 {
			var zeros [8]byte
			if _, err := io.ReadFull(r, zeros[:pad]); err != nil {
				return err
			}
		}
		return expectToken(r, ")")

	case "symlink":
		if err := expectToken(r, "target"); err != nil {
			return err
		}
		if _, err := readString(r); err != nil {
			return err
		}
		return expectToken(r, ")")

	case "directory":
		for {
			tok, err := readString(r)
			if err != nil {
				return err
			}
			if tok == ")" {
				return nil
			}
			if tok != "entry" {
				return fmt.Errorf("NAR directory expected entry or ), got %q", tok)
			}
			if err := expectToken(r, "("); err != nil {
				return err
			}
			if err := expectToken(r, "name"); err != nil {
				return err
			}
			if _, err := readString(r); err != nil {
				return err
			}
			if err := expectToken(r, "node"); err != nil {
				return err
			}
			if err := skipNode(r); err != nil {
				return err
			}
			if err := expectToken(r, ")"); err != nil {
				return err
			}
		}

	default:
		return fmt.Errorf("unsupported NAR node type %q", typ)
	}
}

// FreezeTree makes all regular files read-only (preserving executable bits) and
// directories 0555, matching Nix's immutable store invariants. Symlinks are untouched.
func FreezeTree(rootPath string) error {
	var dirs []string
	err := filepath.WalkDir(rootPath, func(p string, d os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.Type()&os.ModeSymlink != 0 {
			return nil
		}
		if d.IsDir() {
			dirs = append(dirs, p)
			return nil
		}
		info, err := d.Info()
		if err != nil {
			return err
		}
		mode := os.FileMode(0o444)
		if info.Mode()&0o111 != 0 {
			mode = 0o555
		}
		return os.Chmod(p, mode)
	})
	if err != nil {
		return err
	}
	// Chmod directories bottom-up so parent remains writable while children are processed.
	for i := len(dirs) - 1; i >= 0; i-- {
		if err := os.Chmod(dirs[i], 0o555); err != nil {
			return err
		}
	}
	return nil
}

// RemoveTreeWritable recursively makes directories writable before removing them.
func RemoveTreeWritable(rootPath string) error {
	_ = filepath.WalkDir(rootPath, func(p string, d os.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if d.IsDir() && d.Type()&os.ModeSymlink == 0 {
			_ = os.Chmod(p, 0o755)
		}
		return nil
	})
	return os.RemoveAll(rootPath)
}

// ScanReferences scans all regular file contents and symlink targets under rootPath
// for store-path references matching candidateStoreNames (base names like "<hash>-<name>").
// If candidateStoreNames is empty, it returns all unique "<32-char-hash>-<name>" matches
// appearing after "/nix/store/".
func ScanReferences(rootPath string, candidateStoreNames []string) ([]string, error) {
	byHash := make(map[string]string, len(candidateStoreNames))
	for _, name := range candidateStoreNames {
		if len(name) >= 33 && name[32] == '-' {
			byHash[name[:32]] = name
		}
	}
	found := make(map[string]struct{})
	checkBytes := func(data []byte) {
		if len(byHash) > 0 {
			for hash, fullName := range byHash {
				if _, ok := found[fullName]; ok {
					continue
				}
				if strings.Contains(string(data), hash) {
					found[fullName] = struct{}{}
				}
			}
			return
		}
		prefix := DefaultStoreDir + "/"
		s := string(data)
		offset := 0
		for {
			idx := strings.Index(s[offset:], prefix)
			if idx < 0 {
				break
			}
			start := offset + idx + len(prefix)
			rest := s[start:]
			if len(rest) > 256 {
				rest = rest[:256]
			}
			if m := nixStoreRefRe.FindString(rest); m != "" && strings.HasPrefix(rest, m) {
				found[m] = struct{}{}
			}
			offset = start
		}
	}

	err := filepath.WalkDir(rootPath, func(p string, d os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.Type()&os.ModeSymlink != 0 {
			target, err := os.Readlink(p)
			if err != nil {
				return err
			}
			checkBytes([]byte(target))
			return nil
		}
		if d.IsDir() {
			return nil
		}
		data, err := os.ReadFile(p)
		if err != nil {
			return err
		}
		checkBytes(data)
		return nil
	})
	if err != nil {
		return nil, err
	}

	refs := make([]string, 0, len(found))
	for ref := range found {
		refs = append(refs, ref)
	}
	sort.Strings(refs)
	return refs, nil
}
