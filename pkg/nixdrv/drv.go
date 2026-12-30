package nixdrv

import (
	"errors"
	"fmt"
	"strconv"
	"strings"
)

// Output describes a single output of a Nix derivation.
type Output struct {
	Name          string `json:"name"`
	Path          string `json:"path"`
	HashAlgorithm string `json:"hashAlgorithm,omitempty"`
	Hash          string `json:"hash,omitempty"`
}

// Derivation represents a parsed Nix ATerm .drv file.
type Derivation struct {
	Outputs   []Output            `json:"outputs"`
	InputDrvs map[string][]string `json:"inputDrvs"`
	InputSrcs []string            `json:"inputSrcs"`
	System    string              `json:"system"`
	Builder   string              `json:"builder"`
	Args      []string            `json:"args"`
	Env       map[string]string   `json:"env"`
}

// LockEntry captures a substitutable Nix store path in nix/nix.lock.json.
type LockEntry struct {
	StoreName   string   `json:"storeName"`
	StorePath   string   `json:"storePath"`
	URL         string   `json:"url"`
	Compression string   `json:"compression"`
	FileHash    string   `json:"fileHash"`
	FileSize    int64    `json:"fileSize"`
	NarHash     string   `json:"narHash"`
	NarSize     int64    `json:"narSize"`
	References  []string `json:"references"`
	Sig         string   `json:"sig"`
}

// LockFile is the schema consumed by Bazel's Bzlmod nix extension.
type LockFile struct {
	CacheURL      string               `json:"cacheUrl"`
	TrustedPubKey string               `json:"trustedPubKey"`
	Roots         []string             `json:"roots"`
	Packages      map[string]LockEntry `json:"packages"`
}

// ParseATerm parses a Nix .drv ATerm string:
// Derive([...outputs],[...inputDrvs],[...inputSrcs],system,builder,[...args],[...env])
func ParseATerm(src string) (*Derivation, error) {
	p := &parser{s: strings.TrimSpace(src)}
	if !p.consume("Derive(") {
		return nil, errors.New("expected Derive(")
	}
	drv := &Derivation{
		InputDrvs: make(map[string][]string),
		Env:       make(map[string]string),
	}

	// outputs: [("out","/nix/store/...","",""),...]
	if err := p.expect('['); err != nil {
		return nil, err
	}
	if !p.peek(']') {
		for {
			if err := p.expect('('); err != nil {
				return nil, err
			}
			name, err := p.readString()
			if err != nil {
				return nil, err
			}
			if err := p.expect(','); err != nil {
				return nil, err
			}
			outPath, err := p.readString()
			if err != nil {
				return nil, err
			}
			if err := p.expect(','); err != nil {
				return nil, err
			}
			hashAlgo, err := p.readString()
			if err != nil {
				return nil, err
			}
			if err := p.expect(','); err != nil {
				return nil, err
			}
			hash, err := p.readString()
			if err != nil {
				return nil, err
			}
			if err := p.expect(')'); err != nil {
				return nil, err
			}
			drv.Outputs = append(drv.Outputs, Output{
				Name:          name,
				Path:          outPath,
				HashAlgorithm: hashAlgo,
				Hash:          hash,
			})
			if !p.consume(",") {
				break
			}
		}
	}
	if err := p.expect(']'); err != nil {
		return nil, err
	}
	if err := p.expect(','); err != nil {
		return nil, err
	}

	// inputDrvs: [("/nix/store/...drv",["out","dev"]),...]
	if err := p.expect('['); err != nil {
		return nil, err
	}
	if !p.peek(']') {
		for {
			if err := p.expect('('); err != nil {
				return nil, err
			}
			drvPath, err := p.readString()
			if err != nil {
				return nil, err
			}
			if err := p.expect(','); err != nil {
				return nil, err
			}
			outs, err := p.readStringList()
			if err != nil {
				return nil, err
			}
			if err := p.expect(')'); err != nil {
				return nil, err
			}
			drv.InputDrvs[drvPath] = outs
			if !p.consume(",") {
				break
			}
		}
	}
	if err := p.expect(']'); err != nil {
		return nil, err
	}
	if err := p.expect(','); err != nil {
		return nil, err
	}

	// inputSrcs
	srcs, err := p.readStringList()
	if err != nil {
		return nil, err
	}
	drv.InputSrcs = srcs
	if err := p.expect(','); err != nil {
		return nil, err
	}

	// system
	sys, err := p.readString()
	if err != nil {
		return nil, err
	}
	drv.System = sys
	if err := p.expect(','); err != nil {
		return nil, err
	}

	// builder
	builder, err := p.readString()
	if err != nil {
		return nil, err
	}
	drv.Builder = builder
	if err := p.expect(','); err != nil {
		return nil, err
	}

	// args
	args, err := p.readStringList()
	if err != nil {
		return nil, err
	}
	drv.Args = args
	if err := p.expect(','); err != nil {
		return nil, err
	}

	// env: [("key","val"),...]
	if err := p.expect('['); err != nil {
		return nil, err
	}
	if !p.peek(']') {
		for {
			if err := p.expect('('); err != nil {
				return nil, err
			}
			k, err := p.readString()
			if err != nil {
				return nil, err
			}
			if err := p.expect(','); err != nil {
				return nil, err
			}
			v, err := p.readString()
			if err != nil {
				return nil, err
			}
			if err := p.expect(')'); err != nil {
				return nil, err
			}
			drv.Env[k] = v
			if !p.consume(",") {
				break
			}
		}
	}
	if err := p.expect(']'); err != nil {
		return nil, err
	}
	if err := p.expect(')'); err != nil {
		return nil, err
	}
	return drv, nil
}

type parser struct {
	s string
	i int
}

func (p *parser) consume(lit string) bool {
	if strings.HasPrefix(p.s[p.i:], lit) {
		p.i += len(lit)
		return true
	}
	return false
}

func (p *parser) peek(ch byte) bool {
	return p.i < len(p.s) && p.s[p.i] == ch
}

func (p *parser) expect(ch byte) error {
	if p.i >= len(p.s) || p.s[p.i] != ch {
		got := "EOF"
		if p.i < len(p.s) {
			got = strconv.QuoteRune(rune(p.s[p.i]))
		}
		return fmt.Errorf("at offset %d: expected %q, got %s", p.i, ch, got)
	}
	p.i++
	return nil
}

func (p *parser) readString() (string, error) {
	if err := p.expect('"'); err != nil {
		return "", err
	}
	var b strings.Builder
	for p.i < len(p.s) {
		ch := p.s[p.i]
		p.i++
		if ch == '"' {
			return b.String(), nil
		}
		if ch == '\\' {
			if p.i >= len(p.s) {
				return "", errors.New("unterminated escape sequence")
			}
			esc := p.s[p.i]
			p.i++
			switch esc {
			case 'n':
				b.WriteByte('\n')
			case 'r':
				b.WriteByte('\r')
			case 't':
				b.WriteByte('\t')
			case '\\', '"':
				b.WriteByte(esc)
			default:
				b.WriteByte(esc)
			}
			continue
		}
		b.WriteByte(ch)
	}
	return "", errors.New("unterminated string literal")
}

func (p *parser) readStringList() ([]string, error) {
	if err := p.expect('['); err != nil {
		return nil, err
	}
	var out []string
	if !p.peek(']') {
		for {
			s, err := p.readString()
			if err != nil {
				return nil, err
			}
			out = append(out, s)
			if !p.consume(",") {
				break
			}
		}
	}
	if err := p.expect(']'); err != nil {
		return nil, err
	}
	return out, nil
}
