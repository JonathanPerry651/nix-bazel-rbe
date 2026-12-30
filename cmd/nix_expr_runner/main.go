package main

import (
	"bytes"
	"flag"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"

	"github.com/example/nix-bazel-rbe/pkg/nixdrv"
)

type kvList []string

func (l *kvList) String() string { return strings.Join(*l, ",") }
func (l *kvList) Set(v string) error {
	*l = append(*l, v)
	return nil
}

func main() {
	var (
		nixInstantiate = flag.String("nix-instantiate", "", "Path to real nix-instantiate binary (e.g. from nix-static)")
		exprPath       = flag.String("expr", "", "Path to .nix expression file")
		storePath      = flag.String("store-path", "", "Logical /nix/store/<hash>-<name> output path")
		argsFlag       kvList
	)
	flag.Var(&argsFlag, "arg", "KEY=VALUE string argument passed to the Nix lambda via --argstr")
	flag.Parse()

	if *nixInstantiate == "" || *exprPath == "" {
		fmt.Fprintln(os.Stderr, "nix_expr_runner: --nix-instantiate and --expr are required")
		os.Exit(2)
	}
	argsMap := make(map[string]string, len(argsFlag))
	for _, entry := range argsFlag {
		k, v, ok := strings.Cut(entry, "=")
		if !ok || k == "" {
			fmt.Fprintf(os.Stderr, "nix_expr_runner: invalid --arg %q (want KEY=VALUE)\n", entry)
			os.Exit(2)
		}
		argsMap[k] = v
	}

	absExpr, err := filepath.Abs(*exprPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "nix_expr_runner: resolve expr %s: %v\n", *exprPath, err)
		os.Exit(1)
	}

	// Create an ephemeral rootless local Nix store for `nix-instantiate` to write
	// the evaluated ATerm `.drv` file without mutating host /nix.
	tmpRoot, err := os.MkdirTemp("", "nix-inst-*")
	if err != nil {
		fmt.Fprintf(os.Stderr, "nix_expr_runner: temp dir: %v\n", err)
		os.Exit(1)
	}
	defer os.RemoveAll(tmpRoot)

	homeDir := filepath.Join(tmpRoot, "home")
	confDir := filepath.Join(tmpRoot, "etc")
	if err := os.MkdirAll(homeDir, 0o755); err != nil {
		fmt.Fprintf(os.Stderr, "nix_expr_runner: mkdir home: %v\n", err)
		os.Exit(1)
	}
	if err := os.MkdirAll(confDir, 0o755); err != nil {
		fmt.Fprintf(os.Stderr, "nix_expr_runner: mkdir conf: %v\n", err)
		os.Exit(1)
	}
	if err := os.WriteFile(filepath.Join(confDir, "nix.conf"), []byte("build-users-group =\nsandbox = false\n"), 0o644); err != nil {
		fmt.Fprintf(os.Stderr, "nix_expr_runner: write nix.conf: %v\n", err)
		os.Exit(1)
	}

	sortedKeys := make([]string, 0, len(argsMap))
	for k := range argsMap {
		sortedKeys = append(sortedKeys, k)
	}
	sort.Strings(sortedKeys)

	instArgs := []string{
		"--store", "local?root=" + tmpRoot,
		"--option", "build-users-group", "",
		"--option", "sandbox", "false",
	}
	for _, k := range sortedKeys {
		instArgs = append(instArgs, "--argstr", k, argsMap[k])
	}
	instArgs = append(instArgs, absExpr)

	var stdoutBuf, stderrBuf bytes.Buffer
	instCmd := exec.Command(*nixInstantiate, instArgs...)
	instCmd.Stdout = &stdoutBuf
	instCmd.Stderr = &stderrBuf
	instCmd.Env = []string{
		"HOME=" + homeDir,
		"NIX_CONF_DIR=" + confDir,
		"NIX_REMOTE=",
		"PATH=/usr/bin:/bin",
	}
	if err := instCmd.Run(); err != nil {
		fmt.Fprintf(os.Stderr, "nix_expr_runner: nix-instantiate failed: %v\nstderr:\n%s\nstdout:\n%s\n", err, stderrBuf.String(), stdoutBuf.String())
		os.Exit(1)
	}

	drvLine := strings.TrimSpace(stdoutBuf.String())
	if nl := strings.IndexByte(drvLine, '\n'); nl >= 0 {
		drvLine = strings.TrimSpace(drvLine[:nl])
	}
	// Strip optional `!out` output selector emitted by newer Nix versions.
	if bang := strings.IndexByte(drvLine, '!'); bang >= 0 {
		drvLine = drvLine[:bang]
	}
	if drvLine == "" {
		fmt.Fprintf(os.Stderr, "nix_expr_runner: nix-instantiate returned empty derivation path\nstderr:\n%s\n", stderrBuf.String())
		os.Exit(1)
	}

	drvFile := filepath.Join(tmpRoot, strings.TrimPrefix(drvLine, "/"))
	drvBytes, err := os.ReadFile(drvFile)
	if err != nil {
		fmt.Fprintf(os.Stderr, "nix_expr_runner: read evaluated .drv %s: %v\n", drvFile, err)
		os.Exit(1)
	}
	drv, err := nixdrv.ParseATerm(string(drvBytes))
	if err != nil {
		fmt.Fprintf(os.Stderr, "nix_expr_runner: parse ATerm %s: %v\ncontents:\n%s\n", drvFile, err, string(drvBytes))
		os.Exit(1)
	}

	// Build derivation builder environment from the real evaluated .drv, overriding
	// output paths with bb_runner's declared $out (or --store-path fallback).
	outPath := os.Getenv("out")
	if outPath == "" {
		outPath = *storePath
	}
	envMap := make(map[string]string, len(drv.Env)+8)
	for k, v := range drv.Env {
		envMap[k] = v
	}
	if outPath != "" {
		envMap["out"] = outPath
		for _, o := range drv.Outputs {
			if o.Name != "" {
				envMap[o.Name] = outPath
			}
		}
	}
	for _, keep := range []string{"NIX_STORE", "NIX_BUILD_TOP", "TMPDIR", "HOME"} {
		if val, ok := os.LookupEnv(keep); ok && val != "" {
			envMap[keep] = val
		}
	}

	cmd := exec.Command(drv.Builder, drv.Args...)
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	cmd.Env = make([]string, 0, len(envMap))
	for k, v := range envMap {
		cmd.Env = append(cmd.Env, k+"="+v)
	}

	if err := cmd.Run(); err != nil {
		if exitErr, ok := err.(*exec.ExitError); ok {
			os.Exit(exitErr.ExitCode())
		}
		fmt.Fprintf(os.Stderr, "nix_expr_runner: failed to exec builder %s: %v\n", drv.Builder, err)
		os.Exit(1)
	}
}
