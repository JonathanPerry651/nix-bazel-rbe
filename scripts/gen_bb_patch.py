#!/usr/bin/env python3
"""Generate patches/bb_remote_execution/nix_store_runner.diff against cached bb_remote_execution."""
import os
import shutil
import subprocess
import tempfile

SRC = "/home/jonpe/.cache/bazel/_bazel_jonpe/44b62533cc5128cf422205c56d2ed8b4/external/com_github_buildbarn_bb_remote_execution+"
OUT = "/mnt/c/Users/jonpe/.gemini/antigravity/scratch/nix-bazel-rbe/patches/bb_remote_execution/nix_store_runner.diff"

FILES = {
    "pkg/runner/nix_nar.go": r'''package runner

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
	nixArchiveMagic = "nix-archive-1"
	nixBase32Chars  = "0123456789abcdfghijklmnpqrsvwxyz"
)

var nixStoreRefRe = regexp.MustCompile(`([0123456789abcdfghijklmnpqrsvwxyz]{32})-[0-9a-zA-Z+\-._?=]+`)

func nixEncodeBase32(src []byte) string {
	if len(src) == 0 {
		return ""
	}
	dstLen := (len(src)*8-1)/5 + 1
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

func nixWriteBytes(w io.Writer, b []byte) error {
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

func nixWriteString(w io.Writer, s string) error {
	return nixWriteBytes(w, []byte(s))
}

func nixReadString(r io.Reader) (string, error) {
	var lenBuf [8]byte
	if _, err := io.ReadFull(r, lenBuf[:]); err != nil {
		return "", err
	}
	n := binary.LittleEndian.Uint64(lenBuf[:])
	if n > 16*1024*1024 {
		return "", fmt.Errorf("NAR field length %d exceeds limit", n)
	}
	buf := make([]byte, n)
	if n > 0 {
		if _, err := io.ReadFull(r, buf); err != nil {
			return "", err
		}
	}
	if pad := (8 - n%8) % 8; pad > 0 {
		var zeros [8]byte
		if _, err := io.ReadFull(r, zeros[:pad]); err != nil {
			return "", err
		}
		for _, z := range zeros[:pad] {
			if z != 0 {
				return "", errors.New("non-zero NAR padding bytes")
			}
		}
	}
	return string(buf), nil
}

func nixExpect(r io.Reader, want string) error {
	got, err := nixReadString(r)
	if err != nil {
		return err
	}
	if got != want {
		return fmt.Errorf("NAR parse error: expected %q, got %q", want, got)
	}
	return nil
}

func nixExtractNAR(r io.Reader, destPath string) error {
	if err := nixExpect(r, nixArchiveMagic); err != nil {
		return err
	}
	return nixExtractNode(r, destPath)
}

func nixExtractNode(r io.Reader, destPath string) error {
	if err := nixExpect(r, "("); err != nil {
		return err
	}
	if err := nixExpect(r, "type"); err != nil {
		return err
	}
	typ, err := nixReadString(r)
	if err != nil {
		return err
	}
	switch typ {
	case "regular":
		tok, err := nixReadString(r)
		if err != nil {
			return err
		}
		execBit := false
		if tok == "executable" {
			execBit = true
			if err := nixExpect(r, ""); err != nil {
				return err
			}
			tok, err = nixReadString(r)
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
		mode := os.FileMode(0o444)
		if execBit {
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
		}
		return nixExpect(r, ")")

	case "symlink":
		if err := nixExpect(r, "target"); err != nil {
			return err
		}
		target, err := nixReadString(r)
		if err != nil {
			return err
		}
		// Preserve cross-derivation / dangling symlinks verbatim.
		if err := os.Symlink(target, destPath); err != nil {
			return err
		}
		return nixExpect(r, ")")

	case "directory":
		if err := os.Mkdir(destPath, 0o755); err != nil {
			return err
		}
		for {
			tok, err := nixReadString(r)
			if err != nil {
				return err
			}
			if tok == ")" {
				return nil
			}
			if tok != "entry" {
				return fmt.Errorf("NAR directory expected entry or ), got %q", tok)
			}
			if err := nixExpect(r, "("); err != nil {
				return err
			}
			if err := nixExpect(r, "name"); err != nil {
				return err
			}
			name, err := nixReadString(r)
			if err != nil {
				return err
			}
			if name == "" || name == "." || name == ".." || strings.ContainsRune(name, '/') {
				return fmt.Errorf("invalid NAR entry name %q", name)
			}
			if err := nixExpect(r, "node"); err != nil {
				return err
			}
			if err := nixExtractNode(r, filepath.Join(destPath, name)); err != nil {
				return err
			}
			if err := nixExpect(r, ")"); err != nil {
				return err
			}
		}

	default:
		return fmt.Errorf("unsupported NAR node type %q", typ)
	}
}

func nixWriteNAR(w io.Writer, rootPath string) (string, int64, error) {
	h := sha256.New()
	cw := &nixCountingWriter{w: io.MultiWriter(w, h)}
	if err := nixWriteString(cw, nixArchiveMagic); err != nil {
		return "", 0, err
	}
	if err := nixWriteNode(cw, rootPath); err != nil {
		return "", 0, err
	}
	return "sha256:" + nixEncodeBase32(h.Sum(nil)), cw.n, nil
}

type nixCountingWriter struct {
	w io.Writer
	n int64
}

func (c *nixCountingWriter) Write(p []byte) (int, error) {
	n, err := c.w.Write(p)
	c.n += int64(n)
	return n, err
}

func nixWriteNode(w io.Writer, p string) error {
	info, err := os.Lstat(p)
	if err != nil {
		return err
	}
	if err := nixWriteString(w, "("); err != nil {
		return err
	}
	if err := nixWriteString(w, "type"); err != nil {
		return err
	}
	switch mode := info.Mode(); {
	case mode&os.ModeSymlink != 0:
		target, err := os.Readlink(p)
		if err != nil {
			return err
		}
		if err := nixWriteString(w, "symlink"); err != nil {
			return err
		}
		if err := nixWriteString(w, "target"); err != nil {
			return err
		}
		if err := nixWriteString(w, target); err != nil {
			return err
		}
	case mode.IsRegular():
		if err := nixWriteString(w, "regular"); err != nil {
			return err
		}
		if mode&0o111 != 0 {
			if err := nixWriteString(w, "executable"); err != nil {
				return err
			}
			if err := nixWriteString(w, ""); err != nil {
				return err
			}
		}
		if err := nixWriteString(w, "contents"); err != nil {
			return err
		}
		f, err := os.Open(p)
		if err != nil {
			return err
		}
		defer f.Close()
		var lenBuf [8]byte
		size := uint64(info.Size())
		binary.LittleEndian.PutUint64(lenBuf[:], size)
		if _, err := w.Write(lenBuf[:]); err != nil {
			return err
		}
		if _, err := io.Copy(w, f); err != nil {
			return err
		}
		if pad := (8 - size%8) % 8; pad > 0 {
			var zeros [8]byte
			if _, err := w.Write(zeros[:pad]); err != nil {
				return err
			}
		}
	case mode.IsDir():
		if err := nixWriteString(w, "directory"); err != nil {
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
			if err := nixWriteString(w, "entry"); err != nil {
				return err
			}
			if err := nixWriteString(w, "("); err != nil {
				return err
			}
			if err := nixWriteString(w, "name"); err != nil {
				return err
			}
			if err := nixWriteString(w, entry.Name()); err != nil {
				return err
			}
			if err := nixWriteString(w, "node"); err != nil {
				return err
			}
			if err := nixWriteNode(w, filepath.Join(p, entry.Name())); err != nil {
				return err
			}
			if err := nixWriteString(w, ")"); err != nil {
				return err
			}
		}
	default:
		return fmt.Errorf("unsupported file type in NAR: %s (%v)", p, mode)
	}
	return nixWriteString(w, ")")
}

func nixFreezeTree(rootPath string) error {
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
	for i := len(dirs) - 1; i >= 0; i-- {
		if err := os.Chmod(dirs[i], 0o555); err != nil {
			return err
		}
	}
	return nil
}

func nixRemoveTreeWritable(rootPath string) error {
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

func nixScanReferences(rootPath string, storeDir string) ([]string, error) {
	prefix := strings.TrimRight(storeDir, "/") + "/"
	found := make(map[string]struct{})
	check := func(data []byte) {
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
			check([]byte(target))
			return nil
		}
		if d.IsDir() {
			return nil
		}
		data, err := os.ReadFile(p)
		if err != nil {
			return err
		}
		check(data)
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
''',
    "pkg/runner/nix_landlock_linux.go": r'''//go:build linux

package runner

import (
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"syscall"
	"unsafe"

	"golang.org/x/sys/unix"
)

const (
	landlockConfigEnv = "BB_NIX_LANDLOCK_CONFIG"

	sysLandlockCreateRuleset = 444
	sysLandlockAddRule       = 445
	sysLandlockRestrictSelf  = 446

	landlockCreateRulesetVersion = 1
	landlockRulePathBeneath      = 1

	llAccessFSExecute    uint64 = 1 << 0
	llAccessFSWriteFile  uint64 = 1 << 1
	llAccessFSReadFile   uint64 = 1 << 2
	llAccessFSReadDir    uint64 = 1 << 3
	llAccessFSRemoveDir  uint64 = 1 << 4
	llAccessFSRemoveFile uint64 = 1 << 5
	llAccessFSMakeChar   uint64 = 1 << 6
	llAccessFSMakeDir    uint64 = 1 << 7
	llAccessFSMakeReg    uint64 = 1 << 8
	llAccessFSMakeSock   uint64 = 1 << 9
	llAccessFSMakeFifo   uint64 = 1 << 10
	llAccessFSMakeBlock  uint64 = 1 << 11
	llAccessFSMakeSym    uint64 = 1 << 12

	llAllABIV1 uint64 = (1 << 13) - 1
	llRODir    uint64 = llAccessFSExecute | llAccessFSReadFile | llAccessFSReadDir
	llROFile   uint64 = llAccessFSExecute | llAccessFSReadFile
	llRWDir    uint64 = llAllABIV1
	llRWFile   uint64 = llAccessFSExecute | llAccessFSReadFile | llAccessFSWriteFile
)

type nixLandlockConfig struct {
	Arguments []string `json:"arguments"`
	Env       []string `json:"env"`
	PATH      string   `json:"path"`
	ROPaths   []string `json:"roPaths"`
	RWPaths   []string `json:"rwPaths"`
}

func nixLandlockSupported() bool {
	ver, _, errno := unix.Syscall(
		sysLandlockCreateRuleset,
		0,
		0,
		landlockCreateRulesetVersion,
	)
	return errno == 0 && int(ver) >= 1
}

// MaybeRunLandlockHelper checks if the current process was re-executed as an
// unprivileged Landlock sandbox wrapper for a build action. It must be called
// at the very start of main() before spawning background goroutines or servers.
func MaybeRunLandlockHelper() {
	cfgPath := os.Getenv(landlockConfigEnv)
	if cfgPath == "" {
		return
	}
	if err := runLandlockHelper(cfgPath); err != nil {
		fmt.Fprintf(os.Stderr, "bb_runner landlock helper: %v\n", err)
		os.Exit(126)
	}
}

func runLandlockHelper(cfgPath string) error {
	raw, err := os.ReadFile(cfgPath)
	if err != nil {
		return fmt.Errorf("read config %s: %w", cfgPath, err)
	}
	_ = os.Remove(cfgPath)

	var cfg nixLandlockConfig
	if err := json.Unmarshal(raw, &cfg); err != nil {
		return fmt.Errorf("decode config: %w", err)
	}
	if len(cfg.Arguments) == 0 {
		return errors.New("empty arguments in landlock config")
	}

	if err := applyLandlockRules(cfg.ROPaths, cfg.RWPaths); err != nil {
		if !errors.Is(err, unix.ENOSYS) && !errors.Is(err, unix.EOPNOTSUPP) {
			return err
		}
	}

	exe := cfg.Arguments[0]
	if !filepath.IsAbs(exe) && !containsSlash(exe) {
		found, err := lookPathInVar(exe, cfg.PATH)
		if err != nil {
			return err
		}
		exe = found
	}

	cleanEnv := make([]string, 0, len(cfg.Env))
	for _, e := range cfg.Env {
		if len(e) >= len(landlockConfigEnv)+1 && e[:len(landlockConfigEnv)+1] == landlockConfigEnv+"=" {
			continue
		}
		cleanEnv = append(cleanEnv, e)
	}
	return syscall.Exec(exe, cfg.Arguments, cleanEnv)
}

func containsSlash(s string) bool {
	for i := 0; i < len(s); i++ {
		if s[i] == '/' {
			return true
		}
	}
	return false
}

func lookPathInVar(file, pathVar string) (string, error) {
	for _, dir := range filepath.SplitList(pathVar) {
		if dir == "" {
			dir = "."
		}
		cand := filepath.Join(dir, file)
		if info, err := os.Stat(cand); err == nil && !info.IsDir() && info.Mode()&0o111 != 0 {
			return cand, nil
		}
	}
	return "", exec.ErrNotFound
}

func applyLandlockRules(roPaths, rwPaths []string) error {
	attr := struct {
		handledAccessFS uint64
	}{
		handledAccessFS: llAllABIV1,
	}
	fd, _, errno := unix.Syscall(
		sysLandlockCreateRuleset,
		uintptr(unsafe.Pointer(&attr)),
		unsafe.Sizeof(attr),
		0,
	)
	if errno != 0 {
		return errno
	}
	rulesetFD := int(fd)
	defer unix.Close(rulesetFD)

	for _, p := range roPaths {
		if err := addLandlockPathRule(rulesetFD, p, false); err != nil && !errors.Is(err, unix.ENOENT) {
			return fmt.Errorf("add RO rule %s: %w", p, err)
		}
	}
	for _, p := range rwPaths {
		if err := addLandlockPathRule(rulesetFD, p, true); err != nil && !errors.Is(err, unix.ENOENT) {
			return fmt.Errorf("add RW rule %s: %w", p, err)
		}
	}

	if err := unix.Prctl(unix.PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0); err != nil {
		return fmt.Errorf("PR_SET_NO_NEW_PRIVS: %w", err)
	}
	if _, _, errno := unix.Syscall(sysLandlockRestrictSelf, uintptr(rulesetFD), 0, 0); errno != 0 {
		return fmt.Errorf("landlock_restrict_self: %w", errno)
	}
	return nil
}

func addLandlockPathRule(rulesetFD int, p string, rw bool) error {
	fd, err := unix.Open(p, unix.O_PATH|unix.O_CLOEXEC, 0)
	if err != nil {
		return err
	}
	defer unix.Close(fd)

	var st unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil {
		return err
	}
	isDir := (st.Mode & unix.S_IFMT) == unix.S_IFDIR

	var access uint64
	switch {
	case isDir && rw:
		access = llRWDir
	case isDir && !rw:
		access = llRODir
	case !isDir && rw:
		access = llRWFile
	default:
		access = llROFile
	}

	// struct landlock_path_beneath_attr { __u64 allowed_access; __s32 parent_fd; } __attribute__((packed));
	var buf [12]byte
	binary.LittleEndian.PutUint64(buf[0:8], access)
	binary.LittleEndian.PutUint32(buf[8:12], uint32(int32(fd)))

	_, _, errno := unix.Syscall6(
		sysLandlockAddRule,
		uintptr(rulesetFD),
		landlockRulePathBeneath,
		uintptr(unsafe.Pointer(&buf[0])),
		0,
		0,
		0,
	)
	if errno != 0 {
		return errno
	}
	return nil
}
''',
    "pkg/runner/nix_landlock_other.go": r'''//go:build !linux

package runner

func nixLandlockSupported() bool {
	return false
}

// MaybeRunLandlockHelper is a no-op on non-Linux platforms.
func MaybeRunLandlockHelper() {}

type nixLandlockConfig struct {
	Arguments []string `json:"arguments"`
	Env       []string `json:"env"`
	PATH      string   `json:"path"`
	ROPaths   []string `json:"roPaths"`
	RWPaths   []string `json:"rwPaths"`
}

const landlockConfigEnv = "BB_NIX_LANDLOCK_CONFIG"
''',
    "pkg/runner/nix_store_resolving_runner.go": r'''package runner

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"

	"github.com/buildbarn/bb-remote-execution/pkg/proto/runner"
	"github.com/buildbarn/bb-storage/pkg/filesystem/path"
	"github.com/buildbarn/bb-storage/pkg/util"

	"google.golang.org/grpc/codes"
	"google.golang.org/protobuf/types/known/emptypb"
)

const (
	nixStoreMarkerDir = "__nix_store__"
	nixDrvOutputsEnv  = "BAZEL_NIX_DRV_OUTPUTS"
)

type nixDrvOutputSpec struct {
	EnvName   string
	StorePath string
	StoreName string
	RelNAR    string
	RelRefs   string
}

type nixStoreResolvingRunner struct {
	base               runner.RunnerServer
	buildDirectoryPath string
	storeDirectoryPath string
	enforceLandlock    bool
	landlockHelperPath string

	pathLocksMu sync.Mutex
	pathLocks   map[string]*sync.Mutex
}

// NewNixStoreResolvingRunner wraps a RunnerServer to transparently hydrate
// Nix Archive (__nix_store__/*.nar) inputs into a shared immutable store
// directory (e.g. an unprivileged GKE emptyDir mounted at /nix/store) and
// capture declared Nix derivation outputs back into Bazel output .nar files.
//
// Zero mount namespaces, user namespaces, or bind mounts are used. When
// enforceLandlock is true on a Landlock-capable Linux kernel, each action is
// sandboxed via unprivileged Landlock LSM so it can only access its declared
// store paths under storeDirectoryPath.
func NewNixStoreResolvingRunner(
	base runner.RunnerServer,
	buildDirectoryPath *path.Builder,
	storeDirectoryPath string,
	enforceLandlock bool,
	landlockHelperPath string,
) (runner.RunnerServer, error) {
	if storeDirectoryPath == "" {
		storeDirectoryPath = "/nix/store"
	}
	buildDirStr, err := path.LocalFormat.GetString(buildDirectoryPath)
	if err != nil {
		return nil, util.StatusWrap(err, "Failed to resolve build directory path")
	}
	if err := os.MkdirAll(storeDirectoryPath, 0o755); err != nil {
		return nil, util.StatusWrapf(err, "Failed to create Nix store directory %#v", storeDirectoryPath)
	}
	if enforceLandlock && landlockHelperPath == "" {
		exe, err := os.Executable()
		if err != nil {
			return nil, util.StatusWrap(err, "Failed to locate bb_runner executable for Landlock helper")
		}
		landlockHelperPath = exe
	}
	return &nixStoreResolvingRunner{
		base:               base,
		buildDirectoryPath: buildDirStr,
		storeDirectoryPath: filepath.Clean(storeDirectoryPath),
		enforceLandlock:    enforceLandlock && nixLandlockSupported(),
		landlockHelperPath: landlockHelperPath,
		pathLocks:          make(map[string]*sync.Mutex),
	}, nil
}

func (r *nixStoreResolvingRunner) lockForPath(storeName string) *sync.Mutex {
	r.pathLocksMu.Lock()
	defer r.pathLocksMu.Unlock()
	mu, ok := r.pathLocks[storeName]
	if !ok {
		mu = &sync.Mutex{}
		r.pathLocks[storeName] = mu
	}
	return mu
}

func (r *nixStoreResolvingRunner) CheckReadiness(ctx context.Context, req *runner.CheckReadinessRequest) (*emptypb.Empty, error) {
	return r.base.CheckReadiness(ctx, req)
}

func (r *nixStoreResolvingRunner) Run(ctx context.Context, req *runner.RunRequest) (*runner.RunResponse, error) {
	inputRootAbs := filepath.Join(r.buildDirectoryPath, filepath.FromSlash(req.InputRootDirectory))

	// 1. Discover and hydrate all __nix_store__/*.nar inputs into storeDirectoryPath.
	declaredInputPaths, err := r.hydrateInputs(inputRootAbs)
	if err != nil {
		return nil, util.StatusWrap(err, "Failed to hydrate Nix store inputs")
	}

	// 2. Parse optional derivation outputs requested via BAZEL_NIX_DRV_OUTPUTS.
	drvOutputs, err := parseNixDrvOutputs(req.EnvironmentVariables[nixDrvOutputsEnv], r.storeDirectoryPath)
	if err != nil {
		return nil, util.StatusWrapfWithCode(err, codes.InvalidArgument, "Invalid %s", nixDrvOutputsEnv)
	}

	// Clone RunRequest so we never mutate caller-owned maps/slices.
	childEnv := make(map[string]string, len(req.EnvironmentVariables)+len(drvOutputs)+2)
	for k, v := range req.EnvironmentVariables {
		childEnv[k] = v
	}

	var declaredOutputPaths []string
	for _, out := range drvOutputs {
		targetDir := filepath.Join(r.storeDirectoryPath, out.StoreName)
		mu := r.lockForPath(out.StoreName)
		mu.Lock()
		// Start clean if a previous failed attempt left a partial dir behind.
		_ = nixRemoveTreeWritable(targetDir)
		if err := os.MkdirAll(targetDir, 0o755); err != nil {
			mu.Unlock()
			return nil, util.StatusWrapf(err, "Failed to create Nix output path %#v", targetDir)
		}
		mu.Unlock()
		childEnv[out.EnvName] = out.StorePath
		declaredOutputPaths = append(declaredOutputPaths, targetDir)
	}

	childArgs := req.Arguments
	if r.enforceLandlock && len(req.Arguments) > 0 {
		cfgPath, cleanup, err := r.writeLandlockConfig(req, childEnv, inputRootAbs, declaredInputPaths, declaredOutputPaths)
		if err != nil {
			return nil, util.StatusWrap(err, "Failed to prepare Landlock sandbox config")
		}
		defer cleanup()
		childEnv[landlockConfigEnv] = cfgPath
		childArgs = []string{r.landlockHelperPath}
	}

	childReq := &runner.RunRequest{
		Arguments:            childArgs,
		EnvironmentVariables: childEnv,
		WorkingDirectory:     req.WorkingDirectory,
		StdoutPath:           req.StdoutPath,
		StderrPath:           req.StderrPath,
		InputRootDirectory:   req.InputRootDirectory,
		TemporaryDirectory:   req.TemporaryDirectory,
		ServerLogsDirectory:  req.ServerLogsDirectory,
	}

	// 3. Execute the underlying action.
	resp, err := r.base.Run(ctx, childReq)
	if err != nil {
		for _, out := range drvOutputs {
			_ = nixRemoveTreeWritable(filepath.Join(r.storeDirectoryPath, out.StoreName))
		}
		return nil, err
	}

	if resp.ExitCode != 0 {
		for _, out := range drvOutputs {
			_ = nixRemoveTreeWritable(filepath.Join(r.storeDirectoryPath, out.StoreName))
		}
		return resp, nil
	}

	// 4. Freeze declared derivation outputs, serialize into .nar, and emit .refs.json.
	for _, out := range drvOutputs {
		targetDir := filepath.Join(r.storeDirectoryPath, out.StoreName)
		if _, statErr := os.Lstat(targetDir); statErr != nil {
			return nil, util.StatusWrapfWithCode(statErr, codes.FailedPrecondition, "Nix builder did not produce output %#v", out.StorePath)
		}
		if err := r.captureOutput(inputRootAbs, targetDir, out); err != nil {
			return nil, util.StatusWrapf(err, "Failed to capture Nix output %#v", out.StorePath)
		}
	}

	return resp, nil
}

func (r *nixStoreResolvingRunner) hydrateInputs(inputRootAbs string) ([]string, error) {
	narFiles := make(map[string]string) // storeName -> narFilePath
	err := filepath.WalkDir(inputRootAbs, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if !d.IsDir() {
			return nil
		}
		if d.Name() != nixStoreMarkerDir {
			return nil
		}
		entries, err := os.ReadDir(p)
		if err != nil {
			return err
		}
		for _, e := range entries {
			if e.IsDir() || !strings.HasSuffix(e.Name(), ".nar") {
				continue
			}
			storeName := strings.TrimSuffix(e.Name(), ".nar")
			if storeName == "" || strings.ContainsRune(storeName, '/') || strings.ContainsRune(storeName, '\\') {
				continue
			}
			narFiles[storeName] = filepath.Join(p, e.Name())
		}
		return filepath.SkipDir
	})
	if err != nil {
		return nil, err
	}

	storeNames := make([]string, 0, len(narFiles))
	for name := range narFiles {
		storeNames = append(storeNames, name)
	}
	sort.Strings(storeNames)

	hydrated := make([]string, 0, len(storeNames))
	for _, storeName := range storeNames {
		dest := filepath.Join(r.storeDirectoryPath, storeName)
		if err := r.ensureStorePath(storeName, narFiles[storeName], dest); err != nil {
			return nil, err
		}
		hydrated = append(hydrated, dest)
	}
	return hydrated, nil
}

func (r *nixStoreResolvingRunner) ensureStorePath(storeName, narPath, dest string) error {
	// Fast path: already hydrated and immutable.
	if _, err := os.Lstat(dest); err == nil {
		return nil
	}
	mu := r.lockForPath(storeName)
	mu.Lock()
	defer mu.Unlock()
	if _, err := os.Lstat(dest); err == nil {
		return nil
	}

	var rnd [6]byte
	_, _ = rand.Read(rnd[:])
	tmpDest := filepath.Join(r.storeDirectoryPath, ".tmp-"+hex.EncodeToString(rnd[:])+"-"+storeName)
	defer func() { _ = nixRemoveTreeWritable(tmpDest) }()

	f, err := os.Open(narPath)
	if err != nil {
		return fmt.Errorf("open NAR %s: %w", narPath, err)
	}
	defer f.Close()

	if err := nixExtractNAR(f, tmpDest); err != nil {
		return fmt.Errorf("extract NAR %s to %s: %w", narPath, tmpDest, err)
	}
	if err := nixFreezeTree(tmpDest); err != nil {
		return fmt.Errorf("freeze %s: %w", tmpDest, err)
	}
	if err := os.Rename(tmpDest, dest); err != nil {
		// Another process on the same pod may have raced and won; accept if dest now exists.
		if _, statErr := os.Lstat(dest); statErr == nil {
			return nil
		}
		return fmt.Errorf("rename %s -> %s: %w", tmpDest, dest, err)
	}
	return nil
}

func (r *nixStoreResolvingRunner) captureOutput(inputRootAbs, targetDir string, out nixDrvOutputSpec) error {
	if err := nixFreezeTree(targetDir); err != nil {
		return fmt.Errorf("freeze output: %w", err)
	}

	narDst := filepath.Join(inputRootAbs, filepath.FromSlash(out.RelNAR))
	if err := os.MkdirAll(filepath.Dir(narDst), 0o755); err != nil {
		return fmt.Errorf("mkdir %s: %w", filepath.Dir(narDst), err)
	}
	f, err := os.Create(narDst)
	if err != nil {
		return fmt.Errorf("create %s: %w", narDst, err)
	}
	narHash, narSize, err := nixWriteNAR(f, targetDir)
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return fmt.Errorf("write NAR %s: %w", narDst, err)
	}

	refs, err := nixScanReferences(targetDir, r.storeDirectoryPath)
	if err != nil {
		return fmt.Errorf("scan references: %w", err)
	}
	meta := struct {
		StorePath  string   `json:"storePath"`
		StoreName  string   `json:"storeName"`
		NarHash    string   `json:"narHash"`
		NarSize    int64    `json:"narSize"`
		References []string `json:"references"`
	}{
		StorePath:  out.StorePath,
		StoreName:  out.StoreName,
		NarHash:    narHash,
		NarSize:    narSize,
		References: refs,
	}
	refsBytes, err := json.MarshalIndent(meta, "", "  ")
	if err != nil {
		return err
	}
	refsDst := filepath.Join(inputRootAbs, filepath.FromSlash(out.RelRefs))
	if err := os.MkdirAll(filepath.Dir(refsDst), 0o755); err != nil {
		return err
	}
	return os.WriteFile(refsDst, append(refsBytes, '\n'), 0o644)
}

func parseNixDrvOutputs(raw, storeDir string) ([]nixDrvOutputSpec, error) {
	if strings.TrimSpace(raw) == "" {
		return nil, nil
	}
	var out []nixDrvOutputSpec
	for _, entry := range strings.Split(raw, ";") {
		entry = strings.TrimSpace(entry)
		if entry == "" {
			continue
		}
		envName, rest, ok := strings.Cut(entry, "=")
		if !ok || envName == "" {
			return nil, fmt.Errorf("expected NAME=STORE_PATH:REL_NAR:REL_REFS, got %q", entry)
		}
		parts := strings.Split(rest, ":")
		if len(parts) != 3 {
			return nil, fmt.Errorf("expected STORE_PATH:REL_NAR:REL_REFS for %q, got %q", envName, rest)
		}
		storePath, relNAR, relRefs := parts[0], parts[1], parts[2]
		storeName := filepath.Base(storePath)
		if storeName == "" || storeName == "." || storeName == "/" {
			return nil, fmt.Errorf("invalid store path %q", storePath)
		}
		out = append(out, nixDrvOutputSpec{
			EnvName:   envName,
			StorePath: storePath,
			StoreName: storeName,
			RelNAR:    relNAR,
			RelRefs:   relRefs,
		})
	}
	return out, nil
}

func (r *nixStoreResolvingRunner) writeLandlockConfig(
	req *runner.RunRequest,
	envMap map[string]string,
	inputRootAbs string,
	roStorePaths []string,
	rwStorePaths []string,
) (string, func(), error) {
	envSlice := make([]string, 0, len(envMap))
	for k, v := range envMap {
		envSlice = append(envSlice, k+"="+v)
	}
	ro := append([]string{
		"/usr", "/bin", "/lib", "/lib64", "/etc", "/proc", "/var", "/run",
		r.landlockHelperPath,
	}, roStorePaths...)
	rw := append([]string{
		inputRootAbs,
		"/tmp",
		"/dev",
	}, rwStorePaths...)
	if req.TemporaryDirectory != "" {
		rw = append(rw, filepath.Join(r.buildDirectoryPath, filepath.FromSlash(req.TemporaryDirectory)))
	}

	cfg := nixLandlockConfig{
		Arguments: req.Arguments,
		Env:       envSlice,
		PATH:      envMap["PATH"],
		ROPaths:   ro,
		RWPaths:   rw,
	}
	data, err := json.Marshal(cfg)
	if err != nil {
		return "", nil, err
	}
	f, err := os.CreateTemp("", "bb-nix-landlock-*.json")
	if err != nil {
		return "", nil, err
	}
	if _, err := f.Write(data); err != nil {
		f.Close()
		_ = os.Remove(f.Name())
		return "", nil, err
	}
	if err := f.Close(); err != nil {
		_ = os.Remove(f.Name())
		return "", nil, err
	}
	return f.Name(), func() { _ = os.Remove(f.Name()) }, nil
}
''',
    "pkg/runner/nix_store_resolving_runner_test.go": r'''package runner_test

import (
	"context"
	"os"
	"path/filepath"
	"testing"

	"github.com/buildbarn/bb-remote-execution/pkg/proto/runner"
	bb_runner "github.com/buildbarn/bb-remote-execution/pkg/runner"
	"github.com/buildbarn/bb-storage/pkg/filesystem"
	"github.com/buildbarn/bb-storage/pkg/filesystem/path"
	"github.com/stretchr/testify/require"
)

func TestNixStoreResolvingRunnerHydrateAndCapture(t *testing.T) {
	ctx := context.Background()
	buildDir := t.TempDir()
	storeDir := t.TempDir()

	// Create a localRunner backed by buildDir.
	buildDirPath, scopeWalker := path.EmptyBuilder.Join(path.NewAbsoluteScopeWalker(path.VoidComponentWalker))
	require.NoError(t, path.Resolve(path.LocalFormat.NewParser(buildDir), scopeWalker))
	fsBuildDir, err := filesystem.NewLocalDirectory(buildDirPath)
	require.NoError(t, err)
	defer fsBuildDir.Close()

	base := bb_runner.NewLocalRunner(fsBuildDir, buildDirPath, bb_runner.NewPlainCommandCreator(nil), true)
	r, err := bb_runner.NewNixStoreResolvingRunner(base, buildDirPath, storeDir, false, "")
	require.NoError(t, err)

	inputRoot := filepath.Join(buildDir, "action-1", "root")
	nixInputDir := filepath.Join(inputRoot, "external", "pkg", "__nix_store__")
	require.NoError(t, os.MkdirAll(nixInputDir, 0o755))

	// Use the runner itself in a first action to create a store output with a dangling cross-drv symlink.
	outStoreName := "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-demo-drv-1.0"
	outStorePath := storeDir + "/" + outStoreName
	outRelNAR := "__nix_store__/" + outStoreName + ".nar"
	outRelRefs := "__nix_store__/" + outStoreName + ".refs.json"

	resp, err := r.Run(ctx, &runner.RunRequest{
		Arguments: []string{
			"/bin/sh", "-ec",
			`mkdir -p "$out/lib" && echo "hello-nix" > "$out/lib/data.txt" && ln -s /nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-other-1.0/lib/other.so "$out/lib/other.so"`,
		},
		EnvironmentVariables: map[string]string{
			"PATH":                  "/usr/bin:/bin",
			"BAZEL_NIX_DRV_OUTPUTS": "out=" + outStorePath + ":" + outRelNAR + ":" + outRelRefs,
		},
		InputRootDirectory: "action-1/root",
		StdoutPath:         "action-1/stdout",
		StderrPath:         "action-1/stderr",
		TemporaryDirectory: "action-1/tmp",
	})
	require.NoError(t, err)
	require.Equal(t, int64(0), resp.ExitCode)

	narBytes, err := os.ReadFile(filepath.Join(inputRoot, outRelNAR))
	require.NoError(t, err)
	require.Greater(t, len(narBytes), 32)

	// Wipe storeDir (unlocking frozen 0555 dirs first) and hydrate from the captured NAR in a second action.
	_ = filepath.WalkDir(storeDir, func(p string, d os.DirEntry, err error) error {
		if err == nil && d.IsDir() && d.Type()&os.ModeSymlink == 0 {
			_ = os.Chmod(p, 0o755)
		}
		return nil
	})
	t.Cleanup(func() {
		_ = filepath.WalkDir(storeDir, func(p string, d os.DirEntry, err error) error {
			if err == nil && d.IsDir() && d.Type()&os.ModeSymlink == 0 {
				_ = os.Chmod(p, 0o755)
			}
			return nil
		})
	})
	require.NoError(t, os.RemoveAll(storeDir))
	require.NoError(t, os.MkdirAll(storeDir, 0o755))

	inputRoot2 := filepath.Join(buildDir, "action-2", "root")
	nixInputDir2 := filepath.Join(inputRoot2, "__nix_store__")
	require.NoError(t, os.MkdirAll(nixInputDir2, 0o755))
	require.NoError(t, os.WriteFile(filepath.Join(nixInputDir2, outStoreName+".nar"), narBytes, 0o644))
	require.NoError(t, os.MkdirAll(filepath.Join(buildDir, "action-2", "tmp"), 0o755))

	resp2, err := r.Run(ctx, &runner.RunRequest{
		Arguments: []string{
			"/bin/sh", "-ec",
			`cat "$1/lib/data.txt" && readlink "$1/lib/other.so"`,
			"--", outStorePath,
		},
		EnvironmentVariables: map[string]string{"PATH": "/usr/bin:/bin"},
		InputRootDirectory:   "action-2/root",
		StdoutPath:           "action-2/stdout",
		StderrPath:           "action-2/stderr",
		TemporaryDirectory:   "action-2/tmp",
	})
	require.NoError(t, err)
	require.Equal(t, int64(0), resp2.ExitCode)

	stdout2, err := os.ReadFile(filepath.Join(buildDir, "action-2", "stdout"))
	require.NoError(t, err)
	require.Equal(t, "hello-nix\n/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-other-1.0/lib/other.so\n", string(stdout2))
}
''',
}


def patch_proto(content: str) -> str:
    anchor = "  map<string, string> apple_xcode_developer_directories = 14;\n}"
    assert anchor in content, "proto anchor missing"
    replacement = """  map<string, string> apple_xcode_developer_directories = 14;

  // Transparently hydrate __nix_store__/*.nar inputs into a shared immutable
  // Nix store directory (e.g. an unprivileged GKE emptyDir mounted at
  // /nix/store) and capture declared derivation outputs back into .nar files.
  NixStoreConfiguration nix_store = 15;
}

message NixStoreConfiguration {
  // Path to the shared immutable Nix store directory (default: /nix/store).
  string store_directory_path = 1;

  // Enforce per-action /nix/store access isolation using unprivileged Linux
  // Landlock LSM when supported by the host kernel (GKE COS Milestone 133+).
  bool enforce_landlock = 2;

  // Optional helper executable for Landlock wrapping (defaults to bb_runner
  // self-exec).
  string landlock_helper_path = 3;
}"""
    return content.replace(anchor, replacement, 1)


def patch_runner_build(content: str) -> str:
    old_srcs = '        "local_runner_windows.go",\n'
    new_srcs = (
        '        "local_runner_windows.go",\n'
        '        "nix_landlock_linux.go",\n'
        '        "nix_landlock_other.go",\n'
        '        "nix_nar.go",\n'
        '        "nix_store_resolving_runner.go",\n'
    )
    assert old_srcs in content, "runner BUILD srcs anchor missing"
    content = content.replace(old_srcs, new_srcs, 1)

    old_test_srcs = '        "local_runner_test.go",\n'
    new_test_srcs = (
        '        "local_runner_test.go",\n'
        '        "nix_store_resolving_runner_test.go",\n'
    )
    assert old_test_srcs in content, "runner_test srcs anchor missing"
    content = content.replace(old_test_srcs, new_test_srcs, 1)
    return content


def patch_bb_runner_main(content: str) -> str:
    old_main = "func main() {\n\tprogram.RunMain("
    new_main = "func main() {\n\trunner.MaybeRunLandlockHelper()\n\tprogram.RunMain("
    assert old_main in content, "main anchor missing"
    content = content.replace(old_main, new_main, 1)

    old_local = """\t\tr := runner.NewLocalRunner(
\t\t\tbuildDirectory,
\t\t\tbuildDirectoryPath,
\t\t\tcommandCreator,
\t\t\tconfiguration.SetTmpdirEnvironmentVariable,
\t\t)"""
    new_local = old_local + """

\t\tif configuration.NixStore != nil {
\t\t\tnixRunner, err := runner.NewNixStoreResolvingRunner(
\t\t\t\tr,
\t\t\t\tbuildDirectoryPath,
\t\t\t\tconfiguration.NixStore.StoreDirectoryPath,
\t\t\t\tconfiguration.NixStore.EnforceLandlock,
\t\t\t\tconfiguration.NixStore.LandlockHelperPath,
\t\t\t)
\t\t\tif err != nil {
\t\t\t\treturn util.StatusWrap(err, "Failed to initialize Nix store resolving runner")
\t\t\t}
\t\t\tr = nixRunner
\t\t}"""
    assert old_local in content, "NewLocalRunner anchor missing"
    content = content.replace(old_local, new_local, 1)
    return content


MODIFIED = {
    "pkg/proto/configuration/bb_runner/bb_runner.proto": patch_proto,
    "pkg/runner/BUILD.bazel": patch_runner_build,
    "cmd/bb_runner/main.go": patch_bb_runner_main,
}


def main():
    with tempfile.TemporaryDirectory() as td:
        a = os.path.join(td, "a")
        b = os.path.join(td, "b")
        os.makedirs(a)
        os.makedirs(b)
        for rel, fn in MODIFIED.items():
            src_file = os.path.join(SRC, rel)
            with open(src_file, "r", encoding="utf-8") as f:
                orig = f.read()
            dst_a = os.path.join(a, rel)
            dst_b = os.path.join(b, rel)
            os.makedirs(os.path.dirname(dst_a), exist_ok=True)
            os.makedirs(os.path.dirname(dst_b), exist_ok=True)
            with open(dst_a, "w", encoding="utf-8") as f:
                f.write(orig)
            with open(dst_b, "w", encoding="utf-8") as f:
                f.write(fn(orig))
        for rel, data in FILES.items():
            dst_b = os.path.join(b, rel)
            os.makedirs(os.path.dirname(dst_b), exist_ok=True)
            with open(dst_b, "w", encoding="utf-8") as f:
                f.write(data)
        res = subprocess.run(
            ["diff", "-ruN", "a", "b"],
            cwd=td,
            capture_output=True,
            text=True,
        )
        assert res.returncode in (0, 1), f"diff failed: {res.stderr}"
        os.makedirs(os.path.dirname(OUT), exist_ok=True)
        with open(OUT, "w", encoding="utf-8") as f:
            f.write(res.stdout)
        print(f"Wrote {OUT} ({len(res.stdout)} bytes)")


if __name__ == "__main__":
    main()
