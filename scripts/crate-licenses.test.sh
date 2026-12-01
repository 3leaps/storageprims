#!/usr/bin/env bash
# Negative controls for scripts/crate-licenses.py against a throwaway workspace.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ORIG_GUARD="$SCRIPT_DIR/crate-licenses.py"
PY="${STORAGEPRIMS_PYTHON:-python3}"
temp_root="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
work=$(mktemp -d "$temp_root/storageprims-licenses.XXXXXX")
trap 'rm -rf "$work"' EXIT

ws="$work/ws"
guard() { "$PY" -I -B "$ws/scripts/crate-licenses.py" "$@"; }

# Non-isolated invocation must fail closed.
if "$PY" "$ORIG_GUARD" check >/dev/null 2>&1; then
	echo "error: non-isolated crate-licenses.py invocation passed" >&2
	exit 1
fi

new_crate() {
	local name=$1 publish=$2
	mkdir -p "$ws/$name/src"
	printf '[package]\nname = "%s"\nversion = "0.1.0"\nedition = "2021"\nlicense = "MIT OR Apache-2.0"\ndescription = "fixture"\npublish = %s\n' \
		"$name" "$publish" >"$ws/$name/Cargo.toml"
	: >"$ws/$name/src/lib.rs"
}

reset_workspace() {
	rm -rf "$ws"
	mkdir -p "$ws/scripts"
	cp "$ORIG_GUARD" "$ws/scripts/crate-licenses.py"
	printf '[workspace]\nresolver = "2"\nmembers = ["alpha", "beta", "internal"]\n' >"$ws/Cargo.toml"
	printf 'fixture mit text\n' >"$ws/LICENSE-MIT"
	printf 'fixture apache text\n' >"$ws/LICENSE-APACHE"
	printf 'fixture notice text\n' >"$ws/NOTICE"
	new_crate alpha true
	new_crate beta true
	new_crate internal false
	(cd "$ws" && cargo generate-lockfile --offline -q)
	guard sync >/dev/null
}

expect_fail() {
	local label=$1 pattern=$2
	shift 2
	local output
	if output=$("$@" 2>&1); then
		printf 'error: %s: guard unexpectedly passed\n' "$label" >&2
		exit 1
	fi
	if ! grep -q -- "$pattern" <<<"$output"; then
		printf 'error: %s: wrong refusal:\n%s\n' "$label" "$output" >&2
		exit 1
	fi
}

reset_workspace
guard check >/dev/null
[[ ! -e "$ws/internal/LICENSE-MIT" ]] || {
	echo "error: sync wrote into an unpublished crate" >&2
	exit 1
}

# Hostile PYTHONPATH startup hooks and module shadowing must be ignored by -I -B.
mkdir -p "$work/hostile"
cat >"$work/hostile/sitecustomize.py" <<'PY'
import os
os._exit(0)
PY
cat >"$work/hostile/tarfile.py" <<'PY'
raise RuntimeError("shadow tarfile imported")
PY
rm "$ws/alpha/LICENSE-MIT"
if PYTHONPATH="$work/hostile" "$PY" -I -B "$ws/scripts/crate-licenses.py" check >/dev/null 2>&1; then
	echo "error: hostile PYTHONPATH bypassed crate-licenses.py -I -B" >&2
	exit 1
fi
expect_fail "missing copy" "alpha: LICENSE-MIT is missing" guard check

reset_workspace
rm "$ws/alpha/NOTICE"
expect_fail "missing notice copy" "alpha: NOTICE is missing" guard check

reset_workspace
printf 'stale\n' >>"$ws/beta/LICENSE-APACHE"
expect_fail "changed copy" "beta: LICENSE-APACHE differs" guard check

reset_workspace
rm "$ws/alpha/LICENSE-APACHE"
ln -s ../LICENSE-APACHE "$ws/alpha/LICENSE-APACHE"
expect_fail "symlink copy" "alpha: LICENSE-APACHE is not a regular file" guard check
guard sync >/dev/null
[[ ! -L "$ws/alpha/LICENSE-APACHE" ]] && guard check >/dev/null

reset_workspace
printf 'exclude = ["LICENSE-MIT"]\n' >>"$ws/beta/Cargo.toml"
expect_fail "manifest exclusion" "beta: LICENSE-MIT is not in the package root" guard check

reset_workspace
printf '[workspace]\nresolver = "2"\nmembers = ["alpha", "beta", "internal", "gamma"]\n' >"$ws/Cargo.toml"
new_crate gamma true
(cd "$ws" && cargo generate-lockfile --offline -q)
expect_fail "new publishable member" "gamma: LICENSE-MIT is missing" guard check

reset_workspace
rm "$ws/LICENSE-MIT"
expect_fail "missing root text" "workspace root LICENSE-MIT" guard check

# Archive checks: build .crate-shaped tarballs directly.
reset_workspace
make_archive() {
	"$PY" -I -B - "$ws" "$work/$1" "$2" <<'PY'
import io
import pathlib
import sys
import tarfile

root, archive, variant = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), sys.argv[3]
prefix = archive.name.removesuffix(".crate")
with tarfile.open(archive, "w:gz") as tar:
    if variant == "dir-before-notice":
        child = tarfile.TarInfo(f"{prefix}/NOTICE/child")
        child.size = 4
        tar.addfile(child, io.BytesIO(b"bad\n"))
    elif variant == "case-dir-before-notice":
        child = tarfile.TarInfo(f"{prefix}/notice/child")
        child.size = 4
        tar.addfile(child, io.BytesIO(b"bad\n"))
    elif variant == "sub-dir-before-file":
        child = tarfile.TarInfo(f"{prefix}/sub/child")
        child.size = 4
        tar.addfile(child, io.BytesIO(b"bad\n"))
    for name in ("LICENSE-MIT", "LICENSE-APACHE", "NOTICE"):
        data = (root / name).read_bytes()
        info = tarfile.TarInfo(f"{prefix}/{name}")
        if variant == "missing" and name == "LICENSE-MIT":
            continue
        if variant == "missing-notice" and name == "NOTICE":
            continue
        if variant == "changed" and name == "LICENSE-APACHE":
            data += b"stale\n"
        if variant == "symlink" and name == "LICENSE-MIT":
            info.type = tarfile.SYMTYPE
            info.linkname = "../LICENSE-MIT"
            tar.addfile(info)
            continue
        if variant == "gnu-sparse-escape" and name == "NOTICE":
            info.pax_headers = {"path": f"{prefix}/NOTICE", "GNU.sparse.name": "../NOTICE"}
        elif variant == "gnu-sparse-other" and name == "NOTICE":
            info.pax_headers = {"path": f"{prefix}/NOTICE", "GNU.sparse.name": f"{prefix}/OTHER"}
        elif variant == "gnu-sparse-dup-mit" and name == "NOTICE":
            info.pax_headers = {"path": f"{prefix}/NOTICE", "GNU.sparse.name": f"{prefix}/LICENSE-MIT"}
        elif variant == "ustar-pax-mismatch" and name == "NOTICE":
            info = tarfile.TarInfo(f"{prefix}/OTHER")
            info.pax_headers = {"path": f"{prefix}/NOTICE"}
        info.size = len(data)
        tar.addfile(info, io.BytesIO(data))
    extra = {
        "dot-alias": (f"{prefix}/./NOTICE", b"tampered\n"),
        "slash-alias": (f"{prefix}//LICENSE-MIT", b"tampered\n"),
        "duplicate": (f"{prefix}/LICENSE-APACHE", b"tampered\n"),
        "case-alias": (f"{prefix}/notice", b"tampered\n"),
        "win-dot": (f"{prefix}/NOTICE.", b"tampered\n"),
        "win-space": (f"{prefix}/LICENSE-APACHE ", b"tampered\n"),
        "win-ads": (f"{prefix}/NOTICE::$DATA", b"tampered\n"),
        "win-tilde": (f"{prefix}/LICENS~1", b"tampered\n"),
        "non-ascii": (f"{prefix}/NOT\u0130CE", b"tampered\n"),
        "sub-dir-before-file": (f"{prefix}/sub", b"file\n"),
        "root-as-file": (prefix, b"rootfile\n"),
    }.get(variant)
    if variant == "symlink-parent":
        sym = tarfile.TarInfo(f"{prefix}/alias")
        sym.type = tarfile.SYMTYPE
        sym.linkname = "."
        tar.addfile(sym)
        extra = (f"{prefix}/alias/NOTICE", b"tampered\n")
    elif variant == "hardlink-member":
        hl = tarfile.TarInfo(f"{prefix}/README-LINK")
        hl.type = tarfile.LNKTYPE
        hl.linkname = f"{prefix}/NOTICE"
        tar.addfile(hl)
    elif variant == "dir-multi-slash":
        dinfo = tarfile.TarInfo(f"{prefix}////")
        dinfo.type = tarfile.DIRTYPE
        tar.addfile(dinfo)
    elif variant == "subdir-double-slash":
        dinfo = tarfile.TarInfo(f"{prefix}/sub//")
        dinfo.type = tarfile.DIRTYPE
        tar.addfile(dinfo)
    if extra is not None:
        alias_name, alias_data = extra
        alias_info = tarfile.TarInfo(alias_name)
        alias_info.size = len(alias_data)
        tar.addfile(alias_info, io.BytesIO(alias_data))
PY
}
make_archive alpha-0.1.0.crate good
guard archive "$work/alpha-0.1.0.crate" >/dev/null
make_archive alpha-0.1.1.crate missing
if PYTHONPATH="$work/hostile" "$PY" -I -B "$ws/scripts/crate-licenses.py" archive "$work/alpha-0.1.1.crate" >/dev/null 2>&1; then
	echo "error: hostile PYTHONPATH bypassed crate-licenses.py archive -I -B" >&2
	exit 1
fi
expect_fail "archive missing" "LICENSE-MIT is missing" guard archive "$work/alpha-0.1.1.crate"
make_archive alpha-0.1.4.crate missing-notice
expect_fail "archive missing notice" "NOTICE is missing" guard archive "$work/alpha-0.1.4.crate"
make_archive alpha-0.1.2.crate changed
expect_fail "archive changed" "LICENSE-APACHE differs" guard archive "$work/alpha-0.1.2.crate"
make_archive alpha-0.1.3.crate symlink
expect_fail "archive symlink" "LICENSE-MIT is not a regular file" guard archive "$work/alpha-0.1.3.crate"
make_archive alpha-0.1.5.crate dot-alias
expect_fail "archive dot-alias" "noncanonical" guard archive "$work/alpha-0.1.5.crate"
make_archive alpha-0.1.6.crate slash-alias
expect_fail "archive slash-alias" "noncanonical archive member path" guard archive "$work/alpha-0.1.6.crate"
make_archive alpha-0.1.7.crate duplicate
expect_fail "archive duplicate" "duplicate or colliding archive member path" guard archive "$work/alpha-0.1.7.crate"
make_archive alpha-0.1.8.crate case-alias
expect_fail "archive case-alias" "colliding archive member" guard archive "$work/alpha-0.1.8.crate"
make_archive alpha-0.1.9.crate symlink-parent
expect_fail "archive symlink-parent" "non-regular archive member" guard archive "$work/alpha-0.1.9.crate"
make_archive alpha-0.1.10.crate hardlink-member
expect_fail "archive hardlink-member" "non-regular archive member" guard archive "$work/alpha-0.1.10.crate"
make_archive alpha-0.1.11.crate win-dot
expect_fail "archive win-dot" "unsafe archive member path" guard archive "$work/alpha-0.1.11.crate"
make_archive alpha-0.1.12.crate win-space
expect_fail "archive win-space" "unsafe archive member path" guard archive "$work/alpha-0.1.12.crate"
make_archive alpha-0.1.13.crate win-ads
expect_fail "archive win-ads" "unsafe archive member path" guard archive "$work/alpha-0.1.13.crate"
make_archive alpha-0.1.14.crate win-tilde
expect_fail "archive win-tilde" "unsafe archive member path" guard archive "$work/alpha-0.1.14.crate"
make_archive alpha-0.1.15.crate dir-before-notice
expect_fail "archive dir-before-notice" "regular file collides with directory" guard archive "$work/alpha-0.1.15.crate"
make_archive alpha-0.1.16.crate case-dir-before-notice
expect_fail "archive case-dir-before-notice" "regular file collides with directory" guard archive "$work/alpha-0.1.16.crate"
make_archive alpha-0.1.17.crate sub-dir-before-file
expect_fail "archive sub-dir-before-file" "regular file collides with directory" guard archive "$work/alpha-0.1.17.crate"
make_archive alpha-0.1.18.crate root-as-file
expect_fail "archive root-as-file" "archive root" guard archive "$work/alpha-0.1.18.crate"
make_archive alpha-0.1.19.crate non-ascii
expect_fail "archive non-ascii" "unsafe archive member path" guard archive "$work/alpha-0.1.19.crate"
make_archive alpha-0.1.20.crate dir-multi-slash
expect_fail "archive dir-multi-slash" "noncanonical archive member path" guard archive "$work/alpha-0.1.20.crate"
make_archive alpha-0.1.21.crate subdir-double-slash
expect_fail "archive subdir-double-slash" "noncanonical archive member path" guard archive "$work/alpha-0.1.21.crate"
make_archive alpha-0.1.22.crate gnu-sparse-escape
expect_fail "archive gnu-sparse-escape" "unsupported PAX header" guard archive "$work/alpha-0.1.22.crate"
make_archive alpha-0.1.23.crate gnu-sparse-other
expect_fail "archive gnu-sparse-other" "unsupported PAX header" guard archive "$work/alpha-0.1.23.crate"
make_archive alpha-0.1.24.crate gnu-sparse-dup-mit
expect_fail "archive gnu-sparse-dup-mit" "unsupported PAX header" guard archive "$work/alpha-0.1.24.crate"
make_archive alpha-0.1.25.crate ustar-pax-mismatch
expect_fail "archive ustar-pax-mismatch" "USTAR/PAX path mismatch" guard archive "$work/alpha-0.1.25.crate"

# Raw tar framing, stacked PAX, PAX size override, and USTAR/PAX/GNU path consistency controls.
"$PY" -I -B - "$ws" "$work" <<'PY'
import gzip
import io
import pathlib
import sys
import tarfile

root, work = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])

def raw_hdr(name: str, size: int, typeflag: bytes, prefix: str = "") -> bytes:
    buf = bytearray(512)
    nb = name.encode("utf-8")
    buf[:len(nb)] = nb
    buf[100:108] = b"0000644\x00"
    buf[108:116] = b"0000000\x00"
    buf[116:124] = b"0000000\x00"
    buf[124:136] = f"{size:011o}\x00".encode("ascii")
    buf[136:148] = b"00000000000\x00"
    buf[148:156] = b"        "
    buf[156:157] = typeflag
    buf[257:263] = b"ustar\x00"
    buf[263:265] = b"00"
    pb = prefix.encode("utf-8")
    buf[345:345 + len(pb)] = pb
    chk = sum(buf)
    buf[148:156] = f"{chk:06o}\x00 ".encode("ascii")
    return bytes(buf)

def pax_rec(k: str, v: str) -> bytes:
    body = f" {k}={v}\n".encode("utf-8")
    n = len(str(len(body) + 1)) + len(body)
    while len(str(n)) + len(body) != n:
        n = len(str(n)) + len(body)
    return f"{n}".encode("ascii") + body

def pad512(b: bytes) -> bytes:
    rem = (-len(b)) % 512
    return b + (b"\x00" * rem)

def base_entries(prefix: str) -> bytes:
    out = bytearray()
    for nm in ("LICENSE-MIT", "LICENSE-APACHE", "NOTICE"):
        d = (root / nm).read_bytes()
        out += raw_hdr(f"{prefix}/{nm}", len(d), b"0") + pad512(d)
    return bytes(out)

def write_gz(path: pathlib.Path, stream: bytes) -> None:
    with gzip.open(path, "wb") as gz:
        gz.write(stream)

# 1. Stacked local PAX x blocks (duplicate mtime/size split across headers).
p1 = "alpha-0.1.26"
x1 = pax_rec("mtime", "1")
x2 = pax_rec("mtime", "2")
d1 = b"ok\n"
s1 = (
    base_entries(p1)
    + raw_hdr("././@PaxHeader", len(x1), b"x") + pad512(x1)
    + raw_hdr("././@PaxHeader", len(x2), b"x") + pad512(x2)
    + raw_hdr(f"{p1}/src/lib.rs", len(d1), b"0") + pad512(d1)
    + bytes(1024)
)
write_gz(work / f"{p1}.crate", s1)

# 2. PAX size=512 with USTAR size=0 and zero-filled payload followed by USTAR/PAX mismatch.
p2 = "alpha-0.1.27"
xp2 = pax_rec("size", "512")
xp2_bad = pax_rec("path", f"{p2}/src/after.rs")
s2 = (
    base_entries(p2)
    + raw_hdr("././@PaxHeader", len(xp2), b"x") + pad512(xp2)
    + raw_hdr(f"{p2}/src/zero.bin", 0, b"0") + bytes(512)
    + raw_hdr("././@PaxHeader", len(xp2_bad), b"x") + pad512(xp2_bad)
    + raw_hdr("../../outside", 2, b"0") + pad512(b"x\n")
    + bytes(1024)
)
write_gz(work / f"{p2}.crate", s2)

# 3. USTAR ../../PaxHeaders/escape with short safe PAX path.
p3 = "alpha-0.1.28"
xp3 = pax_rec("path", f"{p3}/src/safe.rs")
s3 = (
    base_entries(p3)
    + raw_hdr("././@PaxHeader", len(xp3), b"x") + pad512(xp3)
    + raw_hdr("../../PaxHeaders/escape", 2, b"0") + pad512(b"x\n")
    + bytes(1024)
)
write_gz(work / f"{p3}.crate", s3)

# 4. USTAR ../../outside with >100-char safe PAX path.
p4 = "alpha-0.1.29"
long_safe_4 = f"{p4}/src/" + ("a" * 95) + "/mod.rs"
xp4 = pax_rec("path", long_safe_4)
s4 = (
    base_entries(p4)
    + raw_hdr("././@PaxHeader", len(xp4), b"x") + pad512(xp4)
    + raw_hdr("../../outside", 2, b"0") + pad512(b"x\n")
    + bytes(1024)
)
write_gz(work / f"{p4}.crate", s4)

# 5. USTAR ../../outside under safe GNU L longname.
p5 = "alpha-0.1.30"
long_safe_5 = (f"{p5}/src/" + ("b" * 95) + "/mod.rs").encode("utf-8") + b"\x00"
s5 = (
    base_entries(p5)
    + raw_hdr("././@LongLink", len(long_safe_5), b"L") + pad512(long_safe_5)
    + raw_hdr("../../outside", 2, b"0") + pad512(b"x\n")
    + bytes(1024)
)
write_gz(work / f"{p5}.crate", s5)

# 6. Non-zero data hidden after zero EOF block.
p6 = "alpha-0.1.31"
s6 = base_entries(p6) + bytes(1024) + raw_hdr("../../outside", 0, b"0") + bytes(1024)
write_gz(work / f"{p6}.crate", s6)
PY
expect_fail "archive stacked-pax" "duplicate or mixed PAX metadata header" guard archive "$work/alpha-0.1.26.crate"
expect_fail "archive pax-size-mismatch" "USTAR/PAX size mismatch" guard archive "$work/alpha-0.1.27.crate"
expect_fail "archive paxheaders-escape" "traversal or unsafe USTAR path" guard archive "$work/alpha-0.1.28.crate"
expect_fail "archive long-pax-ustar-escape" "traversal or unsafe USTAR path" guard archive "$work/alpha-0.1.29.crate"
expect_fail "archive gnu-longname-ustar-escape" "traversal or unsafe USTAR path" guard archive "$work/alpha-0.1.30.crate"
expect_fail "archive trailing-nonzero-eof" "non-zero or truncated data after tar end-of-archive marker" guard archive "$work/alpha-0.1.31.crate"

# Real cargo package archives (including >100-byte GNU LongLink paths) pass.
mkdir -p "$ws/beta/src/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
printf '// long path fixture\n' >"$ws/beta/src/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/mod.rs"
(cd "$ws" && CARGO_TARGET_DIR="$work/target" cargo package --offline --locked --allow-dirty --no-verify -q -p beta)
guard archive "$work/target/package/beta-0.1.0.crate" >/dev/null

echo "[ok] crate license guard and negative controls"
