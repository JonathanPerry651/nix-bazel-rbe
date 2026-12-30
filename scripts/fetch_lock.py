#!/usr/bin/env python3
"""Fetch verified cache.nixos.org closure and write nix/nix.lock.json."""
import json
import urllib.request

CACHE_URL = "https://cache.nixos.org"
TRUSTED_KEY = "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY="
ROOTS = [
    "m6aynasfq5cmfblwisgk2b449pjxqrrm-gcc-wrapper-14.2.0",
    "yswhm937rg2p3dm0xxbixkra8wb46fli-zlib-1.3.1-dev",
    "8qsf69rhrlc7vdywdmrdyhlbiar44zap-openjdk-headless-27.0.1.1+4",
    "ggjn1922ld9pw8rj7d9vmjr4p7g9f0x1-nix-static-x86_64-unknown-linux-musl-2.35.6+1",
]
OUT = "/mnt/c/Users/jonpe/.gemini/antigravity/scratch/nix-bazel-rbe/nix/nix.lock.json"

seen = {}
queue = list(ROOTS)
while queue:
    sp = queue.pop(0)
    if sp in seen:
        continue
    h = sp[:32]
    url = f"{CACHE_URL}/{h}.narinfo"
    text = urllib.request.urlopen(url, timeout=15).read().decode()
    info = {}
    for line in text.strip().splitlines():
        if ": " in line:
            k, v = line.split(": ", 1)
        else:
            k, v = line.rstrip(":"), ""
        info[k.strip()] = v.strip()
    refs = info.get("References", "").split()
    store_path = info["StorePath"]
    store_name = store_path.rsplit("/", 1)[-1]
    seen[store_name] = {
        "storeName": store_name,
        "storePath": store_path,
        "url": info["URL"],
        "compression": info.get("Compression", "xz"),
        "fileHash": info.get("FileHash", ""),
        "fileSize": int(info.get("FileSize", "0")),
        "narHash": info["NarHash"],
        "narSize": int(info.get("NarSize", "0")),
        "references": refs,
        "sig": info["Sig"],
    }
    for ref in refs:
        if ref not in seen:
            queue.append(ref)

lock = {
    "cacheUrl": CACHE_URL,
    "trustedPubKey": TRUSTED_KEY,
    "roots": ROOTS,
    "packages": dict(sorted(seen.items())),
}
with open(OUT, "w", encoding="utf-8") as f:
    json.dump(lock, f, indent=2)
    f.write("\n")
print(f"Wrote {len(seen)} packages to {OUT}")
