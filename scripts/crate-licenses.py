#!/usr/bin/env python3
"""Keep the license and notice texts in every publishable crate identical to the root copies.

check            every publishable workspace member has LICENSE-MIT,
                 LICENSE-APACHE, and NOTICE as regular files byte-identical to
                 the workspace root copies, and `cargo package --list` puts all
                 three at the package root
archive CRATE    the packaged .crate carries all three texts as regular files
                 byte-identical to the workspace root copies
sync             copy the root texts into every publishable member (explicit
                 maintenance step; check and archive never rewrite files)

Publishable members are discovered from Cargo metadata, so a new crate is
covered without editing this script.
"""

import sys

if not sys.flags.isolated:
    sys.exit("error: crate-licenses.py must run under python3 -I -B")

import dataclasses
import json
import os
import pathlib
import posixpath
import re
import stat
import subprocess
import tarfile
import unicodedata

if sys.version_info < (3, 11):
    sys.exit("error: license checks require Python 3.11 or newer")

LICENSES = ("LICENSE-MIT", "LICENSE-APACHE", "NOTICE")
WIN_RESERVED_CHARS = frozenset('<>:"|?*\\/~')
WIN_RESERVED_STEMS = frozenset(
    {
        "CON",
        "PRN",
        "AUX",
        "NUL",
        *(f"COM{i}" for i in range(1, 10)),
        *(f"LPT{i}" for i in range(1, 10)),
        "COM\xb9",
        "COM\xb2",
        "COM\xb3",
        "LPT\xb9",
        "LPT\xb2",
        "LPT\xb3",
    }
)


def valid_archive_segment(part: str) -> bool:
    if part in ("", ".", "..") or part.endswith((".", " ")):
        return False
    if any(
        ord(ch) < 0x20 or ord(ch) >= 0x7F or ch in WIN_RESERVED_CHARS for ch in part
    ):
        return False
    return part.split(".", 1)[0].upper() not in WIN_RESERVED_STEMS


def metadata(root):
    return json.loads(
        subprocess.check_output(
            ["cargo", "metadata", "--no-deps", "--format-version", "1", "--locked"],
            cwd=root,
        )
    )


def canonical(workspace_root):
    texts = {}
    for name in LICENSES:
        path = workspace_root / name
        if path.is_symlink() or not path.is_file():
            raise ValueError(f"workspace root {name} must be a regular file")
        texts[name] = path.read_bytes()
        if not texts[name].strip():
            raise ValueError(f"workspace root {name} is empty")
    return texts


def publishable(meta):
    members = set(meta["workspace_members"])
    found = []
    for package in meta["packages"]:
        if package["id"] in members and package.get("publish") != []:
            found.append(
                (package["name"], pathlib.Path(package["manifest_path"]).parent)
            )
    if not found:
        raise ValueError("no publishable workspace members found")
    return sorted(found)


def check(root):
    meta = metadata(root)
    workspace_root = pathlib.Path(meta["workspace_root"])
    texts = canonical(workspace_root)
    errors = []
    crates = publishable(meta)
    for name, crate_dir in crates:
        for license_name in LICENSES:
            path = crate_dir / license_name
            try:
                mode = os.lstat(path).st_mode
            except FileNotFoundError:
                errors.append(f"{name}: {license_name} is missing")
                continue
            if not stat.S_ISREG(mode):
                errors.append(f"{name}: {license_name} is not a regular file")
            elif path.read_bytes() != texts[license_name]:
                errors.append(
                    f"{name}: {license_name} differs from the workspace root copy"
                )
        listed = subprocess.run(
            ["cargo", "package", "--list", "--locked", "--allow-dirty", "-p", name],
            cwd=workspace_root,
            capture_output=True,
            text=True,
        )
        if listed.returncode != 0:
            errors.append(
                f"{name}: cargo package --list failed: {listed.stderr.strip()}"
            )
            continue
        entries = set(listed.stdout.splitlines())
        for license_name in LICENSES:
            if license_name not in entries:
                errors.append(f"{name}: {license_name} is not in the package root")
    if errors:
        raise ValueError("\n".join(errors))
    print(f"[ok] License and notice texts match in {len(crates)} publishable crates")


def fold_archive_path(path: str) -> str:
    return unicodedata.normalize("NFC", path).casefold()


ALLOWED_PAX_KEYS = frozenset(
    {"path", "mtime", "atime", "ctime", "uid", "gid", "uname", "gname", "size"}
)
ALLOWED_RAW_MEMBER_TYPES = frozenset(
    {b"\x00", b"0", b"1", b"2", b"3", b"4", b"5", b"6"}
)
DECIMAL_ASCII_RE = re.compile(r"^[0-9]+$")


@dataclasses.dataclass(frozen=True)
class RawTarEntry:
    entry_start_offset: int
    member_hdr_offset: int
    data_offset: int
    effective_size: int
    typeflag: bytes
    pax_headers: dict[str, str]
    gnu_longname: str | None
    ustar_name: str
    ustar_prefix: str
    ustar_path: str


def decode_cstr_zero_padded(field: bytes, archive_name: str, label: str) -> str:
    head, _, tail = field.partition(b"\x00")
    if any(tail):
        raise ValueError(f"{archive_name}: non-zero trailing bytes in {label}")
    try:
        return head.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise ValueError(f"{archive_name}: non-UTF-8 {label}") from exc


def parse_raw_octal_field(field: bytes, archive_name: str, label: str) -> int:
    if field and (field[0] & 0x80):
        raise ValueError(f"{archive_name}: binary base-256 {label} is forbidden")
    trimmed = field.rstrip(b"\x00 ").lstrip(b" ")
    if trimmed and not all(0x30 <= b <= 0x37 for b in trimmed):
        raise ValueError(f"{archive_name}: malformed octal {label}")
    return int(trimmed, 8) if trimmed else 0


def verify_raw_header_checksum(hdr: bytes, archive_name: str) -> None:
    expected = parse_raw_octal_field(hdr[148:156], archive_name, "header checksum")
    actual = sum(hdr[:148]) + (8 * 0x20) + sum(hdr[156:])
    if expected != actual:
        raise ValueError(f"{archive_name}: tar header checksum mismatch")


def validate_raw_ustar_no_traversal(
    raw_path: str, archive_name: str, label: str
) -> None:
    if (
        not raw_path
        or raw_path.startswith("/")
        or "\\" in raw_path
        or any(ord(ch) < 0x20 or ord(ch) >= 0x7F or ch in ':~<>|?*"' for ch in raw_path)
    ):
        raise ValueError(f"{archive_name}: unsafe {label} {raw_path!r}")
    parts = [p for p in raw_path.rstrip("/").split("/") if p != ""]
    if not parts or any(p in (".", "..") for p in parts):
        raise ValueError(f"{archive_name}: traversal or unsafe {label} {raw_path!r}")


def parse_raw_pax_records(payload: bytes, archive_name: str) -> list[tuple[str, str]]:
    pos = 0
    total = len(payload)
    records: list[tuple[str, str]] = []
    while pos < total:
        sp = payload.find(b" ", pos)
        if sp <= pos:
            raise ValueError(f"{archive_name}: malformed PAX header record")
        len_b = payload[pos:sp]
        if not len_b or not all(0x30 <= b <= 0x39 for b in len_b):
            raise ValueError(f"{archive_name}: invalid PAX record length")
        rec_len = int(len_b.decode("ascii"))
        if rec_len <= (sp - pos) + 1 or pos + rec_len > total:
            raise ValueError(f"{archive_name}: truncated PAX header record")
        rec = payload[sp + 1 : pos + rec_len]
        if not rec.endswith(b"\n") or b"=" not in rec:
            raise ValueError(f"{archive_name}: malformed PAX key=value record")
        key_b, val_b = rec[:-1].split(b"=", 1)
        try:
            key = key_b.decode("utf-8")
            val = val_b.decode("utf-8")
        except UnicodeDecodeError as exc:
            raise ValueError(f"{archive_name}: non-UTF-8 PAX header record") from exc
        records.append((key, val))
        pos += rec_len
    return records


def scan_raw_tar_entries(
    packaged: tarfile.TarFile, archive_name: str
) -> list[RawTarEntry]:
    if packaged.pax_headers:
        raise ValueError(f"{archive_name}: global PAX headers are forbidden")
    fobj = packaged.fileobj
    if fobj is None:
        raise ValueError(f"{archive_name}: missing underlying tar stream")
    saved = fobj.tell()
    try:
        fobj.seek(0)
        raw_stream = fobj.read()
    finally:
        fobj.seek(saved)

    total_len = len(raw_stream)
    if total_len < 1024 or total_len % 512 != 0:
        raise ValueError(f"{archive_name}: malformed or truncated tar stream")

    entries: list[RawTarEntry] = []
    pending_pax_seen = False
    pending_pax_dict: dict[str, str] = {}
    pending_gnu_longname: str | None = None
    entry_start_offset: int | None = None
    saw_eof_zeros = False
    pos = 0

    while pos < total_len:
        hdr = raw_stream[pos : pos + 512]
        if hdr == b"\x00" * 512:
            if pending_pax_seen or pending_gnu_longname is not None:
                raise ValueError(
                    f"{archive_name}: dangling metadata header at end of archive"
                )
            rem_len = total_len - pos
            if rem_len < 1024 or any(raw_stream[pos:]):
                raise ValueError(
                    f"{archive_name}: non-zero or truncated data after tar end-of-archive marker"
                )
            saw_eof_zeros = True
            break

        verify_raw_header_checksum(hdr, archive_name)
        if entry_start_offset is None:
            entry_start_offset = pos

        typeflag = hdr[156:157]
        ustar_size = parse_raw_octal_field(hdr[124:136], archive_name, "member size")
        ustar_name = decode_cstr_zero_padded(hdr[:100], archive_name, "USTAR name")
        magic = hdr[257:263]
        ustar_prefix = (
            decode_cstr_zero_padded(hdr[345:500], archive_name, "USTAR prefix")
            if magic in (b"ustar\x00", b"ustar ")
            else ""
        )
        ustar_path = f"{ustar_prefix}/{ustar_name}" if ustar_prefix else ustar_name

        if typeflag in (b"g", b"X"):
            raise ValueError(
                f"{archive_name}: global or extended PAX header block {typeflag!r} is forbidden"
            )
        if typeflag == b"K":
            raise ValueError(f"{archive_name}: GNU longlink header block is forbidden")

        if typeflag == b"L":
            if pending_gnu_longname is not None or pending_pax_seen:
                raise ValueError(
                    f"{archive_name}: duplicate or mixed GNU/PAX metadata header"
                )
            if ustar_prefix != "" or ustar_name != "././@LongLink":
                raise ValueError(
                    f"{archive_name}: noncanonical GNU longname header {ustar_path!r}"
                )
            if ustar_size <= 0:
                raise ValueError(f"{archive_name}: empty GNU longname payload")
            blocks = (ustar_size + 511) // 512
            data_start = pos + 512
            data_end = data_start + ustar_size
            padded_end = data_start + blocks * 512
            if padded_end > total_len or any(raw_stream[data_end:padded_end]):
                raise ValueError(
                    f"{archive_name}: truncated or improperly padded GNU longname block"
                )
            pending_gnu_longname = decode_cstr_zero_padded(
                raw_stream[data_start:data_end], archive_name, "GNU longname"
            )
            if not pending_gnu_longname:
                raise ValueError(f"{archive_name}: empty GNU longname value")
            pos = padded_end
            continue

        if typeflag == b"x":
            if pending_pax_seen or pending_gnu_longname is not None:
                raise ValueError(
                    f"{archive_name}: duplicate or mixed PAX metadata header"
                )
            if ustar_path != "././@PaxHeader":
                validate_raw_ustar_no_traversal(
                    ustar_path, archive_name, "PAX header block path"
                )
            if ustar_size <= 0:
                raise ValueError(f"{archive_name}: empty PAX header payload")
            blocks = (ustar_size + 511) // 512
            data_start = pos + 512
            data_end = data_start + ustar_size
            padded_end = data_start + blocks * 512
            if padded_end > total_len or any(raw_stream[data_end:padded_end]):
                raise ValueError(
                    f"{archive_name}: truncated or improperly padded PAX header block"
                )
            for pkey, pval in parse_raw_pax_records(
                raw_stream[data_start:data_end], archive_name
            ):
                if pkey not in ALLOWED_PAX_KEYS:
                    raise ValueError(f"{archive_name}: unsupported PAX header {pkey!r}")
                if pkey in pending_pax_dict:
                    raise ValueError(f"{archive_name}: duplicate PAX header {pkey!r}")
                if pkey == "size" and not DECIMAL_ASCII_RE.match(pval):
                    raise ValueError(
                        f"{archive_name}: invalid PAX size header {pval!r}"
                    )
                pending_pax_dict[pkey] = pval
            pending_pax_seen = True
            pos = padded_end
            continue

        if typeflag not in ALLOWED_RAW_MEMBER_TYPES:
            raise ValueError(
                f"{archive_name}: unsupported tar member typeflag {typeflag!r}"
            )

        if "size" in pending_pax_dict:
            pax_size = int(pending_pax_dict["size"])
            if pax_size != ustar_size:
                raise ValueError(
                    f"{archive_name}: USTAR/PAX size mismatch ({ustar_size} vs {pax_size})"
                )
            effective_size = pax_size
        else:
            effective_size = ustar_size

        if typeflag not in (b"\x00", b"0") and effective_size != 0:
            raise ValueError(
                f"{archive_name}: non-regular tar member has non-zero payload size"
            )

        blocks = (effective_size + 511) // 512
        data_start = pos + 512
        data_end = data_start + effective_size
        padded_end = data_start + blocks * 512
        if padded_end > total_len or any(raw_stream[data_end:padded_end]):
            raise ValueError(
                f"{archive_name}: truncated or improperly padded tar member payload"
            )

        entries.append(
            RawTarEntry(
                entry_start_offset=entry_start_offset,
                member_hdr_offset=pos,
                data_offset=data_start,
                effective_size=effective_size,
                typeflag=typeflag,
                pax_headers=dict(pending_pax_dict),
                gnu_longname=pending_gnu_longname,
                ustar_name=ustar_name,
                ustar_prefix=ustar_prefix,
                ustar_path=ustar_path,
            )
        )
        pending_pax_seen = False
        pending_pax_dict = {}
        pending_gnu_longname = None
        entry_start_offset = None
        pos = padded_end

    if not saw_eof_zeros:
        raise ValueError(f"{archive_name}: missing tar end-of-archive zero blocks")
    return entries


def inspect_raw_tar_member(
    entry: RawTarEntry,
    member: tarfile.TarInfo,
    archive_name: str,
) -> str:
    if (
        member.offset not in (entry.entry_start_offset, entry.member_hdr_offset)
        or member.offset_data != entry.data_offset
        or member.size != entry.effective_size
    ):
        raise ValueError(
            f"{archive_name}: raw tar header offset/size mismatch on {member.name!r}"
        )
    for pax_key in member.pax_headers:
        if pax_key not in ALLOWED_PAX_KEYS:
            raise ValueError(
                f"{archive_name}: unsupported PAX header {pax_key!r} on {member.name!r}"
            )
    if dict(member.pax_headers) != entry.pax_headers:
        raise ValueError(
            f"{archive_name}: parsed PAX headers disagree with raw PAX headers on {member.name!r}"
        )

    pax_path = entry.pax_headers.get("path")
    gnu_longname = entry.gnu_longname
    ustar_path = entry.ustar_path
    if pax_path is not None and gnu_longname is not None:
        raise ValueError(
            f"{archive_name}: conflicting PAX path and GNU longname on {member.name!r}"
        )

    if pax_path is not None:
        raw_name = pax_path
    elif gnu_longname is not None:
        raw_name = gnu_longname
    else:
        raw_name = ustar_path

    expected_resolved = (
        raw_name[:-1] if (member.isdir() and raw_name.endswith("/")) else raw_name
    )
    if "//" in raw_name or (not member.isdir() and raw_name.endswith("/")):
        return raw_name
    if member.name != expected_resolved:
        raise ValueError(
            f"{archive_name}: resolved member path {member.name!r} disagrees with raw header {raw_name!r}"
        )
    return raw_name


def verify_raw_ustar_matches_canonical(
    entry: RawTarEntry, raw_name: str, archive_name: str
) -> None:
    pax_path = entry.pax_headers.get("path")
    gnu_longname = entry.gnu_longname
    ustar_path = entry.ustar_path
    if pax_path is not None:
        validate_raw_ustar_no_traversal(ustar_path, archive_name, "USTAR path")
        if ustar_path != raw_name and not (
            len(raw_name) > 100
            and entry.ustar_prefix == ""
            and len(entry.ustar_name) == 100
            and raw_name.startswith(entry.ustar_name)
        ):
            raise ValueError(
                f"{archive_name}: USTAR/PAX path mismatch ({ustar_path!r} vs {pax_path!r})"
            )
    elif gnu_longname is not None:
        validate_raw_ustar_no_traversal(ustar_path, archive_name, "USTAR path")
        if ustar_path != raw_name and not (
            len(raw_name) > 100
            and entry.ustar_prefix == ""
            and len(entry.ustar_name) == 100
            and raw_name.startswith(entry.ustar_name)
        ):
            raise ValueError(
                f"{archive_name}: USTAR/GNU longname path mismatch ({ustar_path!r} vs {gnu_longname!r})"
            )


def check_archive(root, archive):
    texts = canonical(pathlib.Path(metadata(root)["workspace_root"]))
    archive = pathlib.Path(archive)
    if not archive.name.endswith(".crate"):
        raise ValueError(f"{archive}: not a .crate archive")
    prefix = archive.name.removesuffix(".crate")
    if not valid_archive_segment(prefix):
        raise ValueError(f"{archive.name}: invalid archive prefix {prefix!r}")
    protected_exact = {f"{prefix}/{name}": name for name in LICENSES}
    protected_folded = {
        fold_archive_path(path): name for path, name in protected_exact.items()
    }
    seen_folded = set()
    seen_folded_files = set()
    seen_folded_dirs = {fold_archive_path(prefix)}
    matched = {}
    with tarfile.open(archive) as packaged:
        raw_entries = scan_raw_tar_entries(packaged, archive.name)
        members = packaged.getmembers()
        if not members:
            raise ValueError(f"{archive.name}: archive is empty")
        if len(members) != len(raw_entries):
            raise ValueError(
                f"{archive.name}: member count mismatch ({len(members)} vs {len(raw_entries)})"
            )
        for raw_entry, member in zip(raw_entries, members, strict=True):
            raw_name = inspect_raw_tar_member(raw_entry, member, archive.name)
            if "//" in member.name or (
                not member.isdir() and member.name.endswith("/")
            ):
                raw_name = member.name
            if not (member.isreg() or member.isdir()):
                fid = protected_folded.get(fold_archive_path(raw_name.rstrip("/")))
                if fid is not None:
                    raise ValueError(f"{archive.name}: {fid} is not a regular file")
                raise ValueError(
                    f"{archive.name}: non-regular archive member {raw_name!r}"
                )
            if not raw_name or "\\" in raw_name or raw_name.startswith("/"):
                raise ValueError(
                    f"{archive.name}: noncanonical archive member path {raw_name!r}"
                )
            trimmed = raw_name[:-1] if raw_name.endswith("/") else raw_name
            if (
                not trimmed
                or "//" in raw_name
                or trimmed.endswith("/")
                or (not member.isdir() and raw_name != trimmed)
            ):
                raise ValueError(
                    f"{archive.name}: noncanonical archive member path {raw_name!r}"
                )
            parts = trimmed.split("/")
            if not all(valid_archive_segment(part) for part in parts):
                raise ValueError(
                    f"{archive.name}: noncanonical or unsafe archive member path {raw_name!r}"
                )
            norm = posixpath.normpath(trimmed)
            if norm != trimmed or (
                norm != prefix and not norm.startswith(f"{prefix}/")
            ):
                raise ValueError(
                    f"{archive.name}: unexpected archive member path {raw_name!r}"
                )
            if norm == prefix and not member.isdir():
                raise ValueError(
                    f"{archive.name}: archive root {raw_name!r} must be a directory"
                )
            verify_raw_ustar_matches_canonical(raw_entry, raw_name, archive.name)
            folded = fold_archive_path(norm)
            folded_parts = folded.split("/")
            for depth in range(1, len(folded_parts)):
                anc = "/".join(folded_parts[:depth])
                if anc in seen_folded_files:
                    raise ValueError(
                        f"{archive.name}: colliding archive ancestor path {raw_name!r}"
                    )
                seen_folded_dirs.add(anc)
            if member.isdir():
                if folded in seen_folded_files:
                    raise ValueError(
                        f"{archive.name}: directory collides with file {raw_name!r}"
                    )
                seen_folded_dirs.add(folded)
            elif folded in seen_folded_dirs:
                raise ValueError(
                    f"{archive.name}: regular file collides with directory {raw_name!r}"
                )
            if folded in seen_folded:
                if (
                    folded in protected_folded
                    and raw_name != f"{prefix}/{protected_folded[folded]}"
                ):
                    raise ValueError(
                        f"{archive.name}: colliding archive member {raw_name!r} for {protected_folded[folded]}"
                    )
                raise ValueError(
                    f"{archive.name}: duplicate or colliding archive member path {raw_name!r}"
                )
            seen_folded.add(folded)
            if member.isreg():
                seen_folded_files.add(folded)

            folded_hit = protected_folded.get(folded)
            if folded_hit is not None:
                expected_path = f"{prefix}/{folded_hit}"
                if raw_name != expected_path or folded_hit in matched:
                    raise ValueError(
                        f"{archive.name}: colliding archive member {raw_name!r} for {folded_hit}"
                    )
                if not member.isreg():
                    raise ValueError(
                        f"{archive.name}: {folded_hit} is not a regular file"
                    )
                extracted = packaged.extractfile(member)
                if extracted is None or extracted.read() != texts[folded_hit]:
                    raise ValueError(
                        f"{archive.name}: {folded_hit} differs from the workspace root copy"
                    )
                matched[folded_hit] = True
        for license_name in LICENSES:
            if license_name not in matched:
                raise ValueError(f"{archive.name}: {license_name} is missing")
    print(f"[ok] {archive.name} carries license and notice texts")


def sync(root):
    meta = metadata(root)
    texts = canonical(pathlib.Path(meta["workspace_root"]))
    for name, crate_dir in publishable(meta):
        for license_name in LICENSES:
            path = crate_dir / license_name
            if path.is_symlink():
                path.unlink()
            if not path.exists() or path.read_bytes() != texts[license_name]:
                path.write_bytes(texts[license_name])
                print(f"updated {name}/{license_name}")


def main(argv):
    root = pathlib.Path(__file__).resolve().parent.parent
    if argv == ["check"]:
        check(root)
    elif len(argv) == 2 and argv[0] == "archive":
        check_archive(root, argv[1])
    elif argv == ["sync"]:
        sync(root)
    else:
        raise ValueError("usage: crate-licenses.py check | archive CRATE | sync")


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (
        ValueError,
        OSError,
        subprocess.CalledProcessError,
        tarfile.TarError,
    ) as error:
        sys.exit(f"error: {error}")
