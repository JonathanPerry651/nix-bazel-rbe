"""Pure-Starlark Nix store-path hashing and $(nix_store_path ...) substitution.

Computes deterministic /nix/store/<32-char-nix-base32>-<name> paths using
FIPS 180-4 SHA-256 + Nix's compressHash(digest, 20) + reverse-order Nix base32
(matching pkg/nixnar/nar.go's EncodeNixBase32), so upstream hash ticks propagate
automatically to every downstream Bazel-built Nix derivation and store path.
"""

_MASK32 = 0xffffffff

_NIX_BASE32_CHARS = "0123456789abcdfghijklmnpqrsvwxyz"

_SHA256_H0 = [
    0x6a09e667,
    0xbb67ae85,
    0x3c6ef372,
    0xa54ff53a,
    0x510e527f,
    0x9b05688c,
    0x1f83d9ab,
    0x5be0cd19,
]

_SHA256_K = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
]

_ASCII_PRINTABLE = (
    " !\"#$%&'()*+,-./0123456789:;<=>?@" +
    "ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`" +
    "abcdefghijklmnopqrstuvwxyz{|}~"
)

_ALLOWED_STORE_NAME_CHARS = (
    "abcdefghijklmnopqrstuvwxyz" +
    "ABCDEFGHIJKLMNOPQRSTUVWXYZ" +
    "0123456789+._?=-"
)

_UPPER_MAP = {
    "a": "A", "b": "B", "c": "C", "d": "D", "e": "E", "f": "F", "g": "G",
    "h": "H", "i": "I", "j": "J", "k": "K", "l": "L", "m": "M", "n": "N",
    "o": "O", "p": "P", "q": "Q", "r": "R", "s": "S", "t": "T", "u": "U",
    "v": "V", "w": "W", "x": "X", "y": "Y", "z": "Z",
}

def _build_byte_map():
    m = {
        "\t": 9,
        "\n": 10,
        "\r": 13,
    }
    chars = _ASCII_PRINTABLE.elems()
    for i in range(len(chars)):
        m[chars[i]] = 32 + i
    return m

_BYTE_MAP = _build_byte_map()

def _string_to_bytes(s):
    out = []
    for ch in s.elems():
        b = _BYTE_MAP.get(ch)
        if b != None:
            out.append(b)
        else:
            # Deterministic non-ASCII fallback using hash of char code string.
            out.append(0x3f)
            for hch in ("%x" % hash(ch)).elems():
                out.append(_BYTE_MAP.get(hch, 0x30))
    return out

def _rotr(x, n):
    return ((x >> n) | (x << (32 - n))) & _MASK32

def sha256_bytes(data):
    """Pure-Starlark FIPS 180-4 SHA-256 returning a list of 32 byte ints (0..255)."""
    msg = _string_to_bytes(data) if type(data) == "string" else list(data)
    bit_len = len(msg) * 8

    msg.append(0x80)
    pad_len = (56 - (len(msg) % 64)) % 64
    msg.extend([0] * pad_len)
    for shift in [56, 48, 40, 32, 24, 16, 8, 0]:
        msg.append((bit_len >> shift) & 0xff)

    h0, h1, h2, h3, h4, h5, h6, h7 = _SHA256_H0

    for chunk_start in range(0, len(msg), 64):
        w = [0] * 64
        for i in range(16):
            idx = chunk_start + i * 4
            w[i] = (msg[idx] << 24) | (msg[idx + 1] << 16) | (msg[idx + 2] << 8) | msg[idx + 3]
        for i in range(16, 64):
            s0 = _rotr(w[i - 15], 7) ^ _rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
            s1 = _rotr(w[i - 2], 17) ^ _rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
            w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & _MASK32

        a, b, c, d, e, f, g, h = h0, h1, h2, h3, h4, h5, h6, h7
        for i in range(64):
            s1 = _rotr(e, 6) ^ _rotr(e, 11) ^ _rotr(e, 25)
            ch = (e & f) ^ ((e ^ _MASK32) & g)
            temp1 = (h + s1 + ch + _SHA256_K[i] + w[i]) & _MASK32
            s0 = _rotr(a, 2) ^ _rotr(a, 13) ^ _rotr(a, 22)
            maj = (a & b) ^ (a & c) ^ (b & c)
            temp2 = (s0 + maj) & _MASK32

            h = g
            g = f
            f = e
            e = (d + temp1) & _MASK32
            d = c
            c = b
            b = a
            a = (temp1 + temp2) & _MASK32

        h0 = (h0 + a) & _MASK32
        h1 = (h1 + b) & _MASK32
        h2 = (h2 + c) & _MASK32
        h3 = (h3 + d) & _MASK32
        h4 = (h4 + e) & _MASK32
        h5 = (h5 + f) & _MASK32
        h6 = (h6 + g) & _MASK32
        h7 = (h7 + h) & _MASK32

    digest = []
    for word in [h0, h1, h2, h3, h4, h5, h6, h7]:
        digest.append((word >> 24) & 0xff)
        digest.append((word >> 16) & 0xff)
        digest.append((word >> 8) & 0xff)
        digest.append(word & 0xff)
    return digest

def nix_compress_hash_20(digest_32):
    """Compresses a 32-byte SHA-256 digest to 20 bytes via Nix's XOR fold."""
    out = [0] * 20
    for i in range(len(digest_32)):
        out[i % 20] = out[i % 20] ^ digest_32[i]
    return out

def encode_nix_base32(raw_bytes):
    """Encodes bytes using Nix's reverse-order base32 alphabet (matches pkg/nixnar)."""
    if not raw_bytes:
        return ""
    out_len = (len(raw_bytes) * 8 - 1) // 5 + 1
    out = []
    for n in range(out_len - 1, -1, -1):
        b = n * 5
        i = b // 8
        j = b % 8
        c = raw_bytes[i] >> j
        if i + 1 < len(raw_bytes):
            c = c | (raw_bytes[i + 1] << (8 - j))
        out.append(_NIX_BASE32_CHARS[c & 0x1f])
    return "".join(out)

def sanitize_store_name(name):
    """Normalizes a target/store name to Nix store-path-safe characters."""
    out = []
    for ch in name.elems():
        if ch in _ALLOWED_STORE_NAME_CHARS:
            out.append(ch)
        else:
            out.append("-")
    res = "".join(out).strip("-")
    return res if res else "drv"

def compute_nix_store_path(kind, label, store_name, parts):
    """Computes a deterministic /nix/store/<hash32>-<name> path."""
    sname = sanitize_store_name(store_name)
    fingerprint = "\n".join(["nix-bazel-v1", kind, str(label), sname] + [str(p) for p in parts])
    hash20 = nix_compress_hash_20(sha256_bytes(fingerprint))
    return "/nix/store/{}-{}".format(encode_nix_base32(hash20), sname)

def make_var_name(target_name):
    """Returns the Make variable name emitted via TemplateVariableInfo."""
    out = []
    for ch in target_name.elems():
        if ch in ["-", ".", "+", "/"]:
            out.append("_")
        elif ch in _UPPER_MAP:
            out.append(_UPPER_MAP[ch])
        else:
            out.append(ch)
    return "NIX_STORE_PATH_" + "".join(out)

def _parse_label_ref(ctx, raw):
    """Parses a raw Bazel label string into (repo, pkg, name)."""
    raw = raw.strip()
    if raw.startswith(":"):
        return (ctx.label.repo_name, ctx.label.package, raw[1:])

    repo = ""
    rest = raw
    if rest.startswith("@@"):
        rest = rest[2:]
        idx = rest.find("//")
        if idx < 0:
            fail("Invalid $(nix_store_path {}) label: missing //".format(raw))
        repo = rest[:idx]
        rest = rest[idx:]
    elif rest.startswith("@"):
        rest = rest[1:]
        idx = rest.find("//")
        if idx < 0:
            fail("Invalid $(nix_store_path {}) label: missing //".format(raw))
        repo = rest[:idx]
        rest = rest[idx:]

    if not rest.startswith("//"):
        fail("Invalid $(nix_store_path {}) label: expected :name, //pkg:name, or @repo//pkg:name".format(raw))
    rest = rest[2:]
    if ":" in rest:
        pkg, name = rest.split(":", 1)
        return (repo, pkg, name)
    if not rest:
        fail("Invalid $(nix_store_path {}) label: empty package/target".format(raw))
    return (repo, rest, rest.rsplit("/", 1)[-1])

def _repo_matches(want_repo, actual_repo):
    if want_repo == "":
        return actual_repo == ""
    return (
        actual_repo == want_repo or
        actual_repo.endswith("+" + want_repo) or
        actual_repo.endswith("~" + want_repo)
    )

def expand_nix_store_paths(ctx, text, dep_targets, NixStoreInfo):
    """Expands every $(nix_store_path <label>) token in text using dep_targets."""
    marker = "$(nix_store_path "
    if marker not in text:
        return text

    result = []
    pos = 0
    max_iters = text.count(marker) + 1
    for _ in range(max_iters):
        start = text.find(marker, pos)
        if start < 0:
            result.append(text[pos:])
            break
        result.append(text[pos:start])
        end = text.find(")", start + len(marker))
        if end < 0:
            fail("Unterminated $(nix_store_path ...) substitution in target {}".format(ctx.label))
        raw_label = text[start + len(marker):end].strip()
        want_repo, want_pkg, want_name = _parse_label_ref(ctx, raw_label)

        matches = []
        for d in dep_targets:
            if (
                d.label.package == want_pkg and
                d.label.name == want_name and
                _repo_matches(want_repo, d.label.repo_name)
            ):
                matches.append(d)

        if len(matches) == 0:
            available = ", ".join(sorted([str(d.label) for d in dep_targets]))
            fail(
                "In {}: $(nix_store_path {}) did not match any declared Nix dependency. Available: [{}]".format(
                    ctx.label, raw_label, available,
                ),
            )
        if len(matches) > 1:
            matched_labels = ", ".join([str(d.label) for d in matches])
            fail(
                "In {}: $(nix_store_path {}) was ambiguous across: [{}]".format(
                    ctx.label, raw_label, matched_labels,
                ),
            )

        result.append(matches[0][NixStoreInfo].store_path)
        pos = end + 1

    return "".join(result)
