#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Enforce .fulmen/repo.yaml leaf: true and Profile B dependency boundaries
# against the repository containing this script (no root or metadata bypasses):
# - No Cargo manifest or resolved (--all-features) dependency on another *prims
#   crate or rsfulmen.
# - When root go.mod is present: no vendor/, go.work, nested go.mod, .syso, or
#   replace/exclude directives; all declared and resolved Go modules match the
#   allowlist (no sibling *prims, gofulmen, or unapproved third-party modules);
#   every Go source file across all build tags has zero import "C", zero
#   unapproved imports, and zero non-s3/ github.com/aws/* imports; CGO_ENABLED=0/1
#   builds contain zero CgoFiles; and no Go package outside s3/ (including root,
#   s3.test/, arbitrary subdirectories, and *_test.go graphs) imports github.com/aws/*.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd -P)"
exec python3 -I -B - "$root" <<'PY'
from __future__ import annotations

import fnmatch
import json
import os
from pathlib import Path
import posixpath
import re
import subprocess
import sys
import tomllib

ROOT = Path(sys.argv[1]).resolve()
OWN_MODULE = "github.com/3leaps/storageprims"
FORBIDDEN_RUST = re.compile(r"^(?:[a-z0-9_-]*prims|rsfulmen)(?:[-_][a-z0-9_-]*)?$")
ALLOWED_GO_MOD = re.compile(
    r"^(?:github\.com/3leaps/storageprims"
    r"|golang\.org/x/sys"
    r"|github\.com/aws/aws-sdk-go-v2(?:/[a-z0-9_./-]+)?"
    r"|github\.com/aws/smithy-go)$"
)
ALLOWED_GO_PKG = re.compile(
    r"^(?:github\.com/3leaps/storageprims(?:/[a-z0-9_./-]+)?"
    r"|golang\.org/x/sys(?:/[a-z0-9_./-]+)?"
    r"|github\.com/aws/(?:aws-sdk-go-v2|smithy-go)(?:/[a-z0-9_./-]+)?)$"
)
AWS_PKG = re.compile(r"^github\.com/aws(?:/|$)", re.IGNORECASE)
S3_OWN_PKG = re.compile(r"^github\.com/3leaps/storageprims/s3(?:/|$)", re.IGNORECASE)
ALLOWED_GOFLAG_TOKEN = re.compile(r"^(?:-mod=readonly|-tags=[A-Za-z0-9_,.]+)$")
PLATFORMS = (
    ("linux", "amd64"),
    ("linux", "arm64"),
    ("darwin", "arm64"),
    ("windows", "amd64"),
    ("windows", "arm64"),
)
TAG_SETS: tuple[tuple[str, ...], ...] = ((), ("-tags=integration",))
TOML_KEYS = (
    "dependencies",
    "dev-dependencies",
    "dev_dependencies",
    "build-dependencies",
    "build_dependencies",
)
SIMPLE_ESCAPES = {
    "a": "\a",
    "b": "\b",
    "f": "\f",
    "n": "\n",
    "r": "\r",
    "t": "\t",
    "v": "\v",
    "\\": "\\",
    '"': '"',
}
GO_NO_SEMI_KEYWORDS = frozenset(
    {
        "case",
        "chan",
        "const",
        "default",
        "defer",
        "else",
        "for",
        "func",
        "go",
        "goto",
        "if",
        "import",
        "interface",
        "map",
        "package",
        "range",
        "select",
        "struct",
        "switch",
        "type",
        "var",
    }
)


OWN_RUST_CRATE_MANIFESTS: dict[str, str] = {
    "storageprims-core": "crates/storageprims-core/Cargo.toml",
    "storageprims-local": "crates/storageprims-local/Cargo.toml",
    "storageprims-ops": "crates/storageprims-ops/Cargo.toml",
    "storageprims-s3": "crates/storageprims-s3/Cargo.toml",
    "storageprims-ffi": "ffi/storageprims-ffi/Cargo.toml",
}


def canonical_own_rust_manifest(name: str) -> Path | None:
    rel = OWN_RUST_CRATE_MANIFESTS.get(name.lower())
    if rel is None:
        return None
    cur = ROOT
    for part in Path(rel).parts:
        cur = cur / part
        if cur.is_symlink():
            return None
    if not cur.is_file():
        return None
    try:
        with cur.open("rb") as handle:
            doc = tomllib.load(handle)
    except (OSError, tomllib.TOMLDecodeError):
        return None
    pkg_name = str((doc.get("package") or {}).get("name", "")).lower()
    if pkg_name != name.lower():
        return None
    return cur.resolve()


def iter_tables(doc: dict):
    for key in TOML_KEYS:
        yield key, doc.get(key, {})
    for target, spec in doc.get("target", {}).items():
        if isinstance(spec, dict):
            for key in TOML_KEYS:
                yield f"target.{target}.{key}", spec.get(key, {})


def is_s3_pkg(pkg: str) -> bool:
    # Classify ordinary package import paths from `go list ./...` without any
    # `.test` or `_test` suffix normalization so directories like `s3.test/` or
    # `s3_test/` remain subject to non-s3 AWS isolation; fold ASCII case so `S3`
    # cannot alias `s3` on case-insensitive filesystems.
    folded = pkg.casefold()
    own_folded = OWN_MODULE.casefold()
    return folded == f"{own_folded}/s3" or folded.startswith(f"{own_folded}/s3/")


def canonical_import_path(line: str) -> str:
    # `go list -deps -test -f '{{if not .Standard}}{{.ImportPath}}\t{{.ForTest}}{{end}}'`
    # emits canonical ImportPath plus ForTest when recompiled or external-tested.
    parts = line.split("\t", 1)
    raw_pkg = parts[0].split(" [", 1)[0].strip()
    for_test = parts[1].strip() if len(parts) > 1 else ""
    if for_test and raw_pkg == f"{for_test}_test":
        return for_test
    if raw_pkg == f"{OWN_MODULE}.test":
        return OWN_MODULE
    return raw_pkg


def decode_go_interpreted_string(raw: str) -> str:
    out: list[str] = []
    i = 0
    n = len(raw)
    while i < n:
        ch = raw[i]
        if ch != "\\":
            out.append(ch)
            i += 1
            continue
        i += 1
        if i >= n:
            raise ValueError("unterminated escape in Go string literal")
        esc = raw[i]
        if esc in SIMPLE_ESCAPES:
            out.append(SIMPLE_ESCAPES[esc])
            i += 1
        elif esc == "x":
            if i + 2 >= n:
                raise ValueError("short \\x escape in Go string literal")
            out.append(chr(int(raw[i + 1 : i + 3], 16)))
            i += 3
        elif esc == "u":
            if i + 4 >= n:
                raise ValueError("short \\u escape in Go string literal")
            out.append(chr(int(raw[i + 1 : i + 5], 16)))
            i += 5
        elif esc == "U":
            if i + 8 >= n:
                raise ValueError("short \\U escape in Go string literal")
            out.append(chr(int(raw[i + 1 : i + 9], 16)))
            i += 9
        elif "0" <= esc <= "7":
            if i + 2 >= n or not all("0" <= c <= "7" for c in raw[i : i + 3]):
                raise ValueError("invalid octal escape in Go string literal")
            val = int(raw[i : i + 3], 8)
            if val > 255:
                raise ValueError("octal escape > 255 in Go string literal")
            out.append(chr(val))
            i += 3
        else:
            raise ValueError(f"invalid escape \\{esc} in Go string literal")
    return "".join(out)


def tokenize_go(src: str) -> list[tuple[str, str]]:
    if src.startswith("\ufeff"):
        src = src[1:]
    tokens: list[tuple[str, str]] = []
    i = 0
    n = len(src)

    def maybe_insert_semi() -> None:
        if not tokens:
            return
        kind, val = tokens[-1]
        if (
            (kind == "IDENT" and val not in GO_NO_SEMI_KEYWORDS)
            or kind in ("STRING", "NUM", "RUNE", "INCDEC")
            or (kind == "PUNCT" and val in (")", "]", "}"))
        ):
            tokens.append(("PUNCT", ";"))

    while i < n:
        ch = src[i]
        if ch == "\n":
            maybe_insert_semi()
            i += 1
            continue
        if ch in (" ", "\t", "\r", "\f", "\v"):
            i += 1
            continue
        if ch == "/" and i + 1 < n and src[i + 1] == "/":
            nl = src.find("\n", i + 2)
            if nl == -1:
                break
            maybe_insert_semi()
            i = nl + 1
            continue
        if ch == "/" and i + 1 < n and src[i + 1] == "*":
            end = src.find("*/", i + 2)
            if end == -1:
                raise ValueError("unterminated block comment")
            if "\n" in src[i + 2 : end]:
                maybe_insert_semi()
            i = end + 2
            continue
        if ch == "`":
            end = src.find("`", i + 1)
            if end == -1:
                raise ValueError("unterminated raw string literal")
            tokens.append(("STRING", src[i + 1 : end].replace("\r", "")))
            i = end + 1
            continue
        if ch == '"':
            j = i + 1
            while j < n:
                if src[j] == "\\":
                    j += 2
                    continue
                if src[j] == '"':
                    break
                if src[j] == "\n":
                    raise ValueError("newline in interpreted string literal")
                j += 1
            else:
                raise ValueError("unterminated interpreted string literal")
            tokens.append(("STRING", decode_go_interpreted_string(src[i + 1 : j])))
            i = j + 1
            continue
        if ch == "'":
            j = i + 1
            while j < n:
                if src[j] == "\\":
                    j += 2
                    continue
                if src[j] == "'":
                    break
                if src[j] == "\n":
                    raise ValueError("newline in rune literal")
                j += 1
            else:
                raise ValueError("unterminated rune literal")
            tokens.append(("RUNE", "'"))
            i = j + 1
            continue
        if ch in ("+", "-") and i + 1 < n and src[i + 1] == ch:
            tokens.append(("INCDEC", src[i : i + 2]))
            i += 2
            continue
        if ch.isdigit():
            j = i + 1
            while j < n and (src[j].isalnum() or src[j] in ("_", ".")):
                j += 1
            tokens.append(("NUM", src[i:j]))
            i = j
            continue
        if ch.isalpha() or ch == "_":
            j = i + 1
            while j < n and (src[j].isalnum() or src[j] == "_"):
                j += 1
            tokens.append(("IDENT", src[i:j]))
            i = j
            continue
        if src.startswith("...", i):
            tokens.append(("PUNCT", "..."))
            i += 3
            continue
        if src.startswith(":=", i) or src.startswith("<-", i):
            tokens.append(("PUNCT", src[i : i + 2]))
            i += 2
            continue
        if src.startswith(("<<=", ">>=", "&^="), i):
            tokens.append(("ASSIGN_OP", src[i : i + 3]))
            i += 3
            continue
        if src[i : i + 2] in ("==", "!=", "<=", ">="):
            tokens.append(("CMP", src[i : i + 2]))
            i += 2
            continue
        if src[i : i + 2] in ("+=", "-=", "*=", "/=", "%=", "&=", "|=", "^="):
            tokens.append(("ASSIGN_OP", src[i : i + 2]))
            i += 2
            continue
        if ch in ("(", ")", "{", "}", "[", "]", ";", ":", ".", ",", "=", "*", "|", "&"):
            tokens.append(("PUNCT", ch))
            i += 1
            continue
        tokens.append(("OTHER", ch))
        i += 1
    maybe_insert_semi()
    return tokens


def parse_go_import_specs(tokens: list[tuple[str, str]]) -> tuple[list[str], bool]:
    imports: list[str] = []
    has_dot_import = False
    idx = 0
    total = len(tokens)

    def parse_spec(pos: int) -> tuple[str | None, str, int]:
        alias: str | None = None
        if pos < total and (
            tokens[pos] == ("PUNCT", ".") or tokens[pos][0] == "IDENT"
        ):
            alias = tokens[pos][1]
            pos += 1
        if pos >= total or tokens[pos][0] != "STRING":
            raise ValueError("expected string literal in Go import specification")
        return alias, tokens[pos][1], pos + 1

    def record(alias: str | None, imp: str) -> None:
        nonlocal has_dot_import
        imports.append(imp)
        if alias == "." and (AWS_PKG.match(imp) or S3_OWN_PKG.match(imp)):
            has_dot_import = True

    # `import` is a reserved Go keyword: outside comments and literals, every
    # `IDENT == "import"` token in a valid Go source file is an ImportDecl.
    while idx < total:
        if tokens[idx] != ("IDENT", "import"):
            idx += 1
            continue
        idx += 1
        if idx >= total:
            raise ValueError("truncated import declaration")
        if tokens[idx] == ("PUNCT", "("):
            idx += 1
            while idx < total and tokens[idx] != ("PUNCT", ")"):
                if tokens[idx] == ("PUNCT", ";"):
                    idx += 1
                    continue
                alias, imp, idx = parse_spec(idx)
                record(alias, imp)
                if idx < total and tokens[idx] == ("PUNCT", ";"):
                    idx += 1
            if idx >= total or tokens[idx] != ("PUNCT", ")"):
                raise ValueError("unterminated parenthesized import declaration")
            idx += 1
        else:
            alias, imp, idx = parse_spec(idx)
            record(alias, imp)
    return imports, has_dot_import


def scan_go_sources(std_pkgs: set[str], errors: list[str]) -> None:
    pkg_imports: dict[str, set[str]] = {}
    for dirpath, dirnames, filenames in os.walk(ROOT, followlinks=False):
        current = Path(dirpath)
        kept_dirs: list[str] = []
        for d in sorted(dirnames):
            if current == ROOT and d.lower() == ".git":
                continue
            dpath = current / d
            if d.lower() == "vendor":
                errors.append(
                    f"{dpath.relative_to(ROOT).as_posix()}: Go vendor directory is forbidden"
                )
                continue
            if dpath.is_symlink():
                errors.append(
                    f"{dpath.relative_to(ROOT).as_posix()}: symlinked directory is forbidden"
                )
                continue
            kept_dirs.append(d)
        dirnames[:] = kept_dirs

        for fname in sorted(filenames):
            fpath = current / fname
            rel = fpath.relative_to(ROOT)
            rel_str = rel.as_posix()
            fname_l = fname.lower()
            if fname_l == "go.work":
                errors.append(f"{rel_str}: go.work is forbidden in repository tree")
                continue
            if fname_l == "go.mod":
                if current != ROOT:
                    errors.append(f"{rel_str}: nested {fname} is forbidden")
                elif fname != "go.mod":
                    errors.append(f"{rel_str}: noncanonical go.mod filename casing is forbidden")
                continue
            if current == ROOT and fname_l == "go.sum" and fname != "go.sum":
                errors.append(f"{rel_str}: noncanonical go.sum filename casing is forbidden")
                continue
            if fname_l.endswith(".syso"):
                errors.append(f"{rel_str}: precompiled .syso object is forbidden")
                continue
            if not fname_l.endswith(".go"):
                continue
            if not fname.endswith(".go"):
                errors.append(f"{rel_str}: noncanonical .go filename casing is forbidden")
                continue
            if fpath.is_symlink():
                errors.append(f"{rel_str}: symlinked Go source file is forbidden")
                continue
            try:
                # Decode raw UTF-8 bytes directly so lone CR (`\r`) is preserved
                # as Go whitespace rather than translated into `\n` by universal
                # newlines (`// c\r/*\nimport "C"\n// */\n`).
                raw_src = fpath.read_bytes().decode("utf-8")
                imports, has_dot_import = parse_go_import_specs(tokenize_go(raw_src))
            except (OSError, UnicodeDecodeError, ValueError) as exc:
                errors.append(f"{rel_str}: failed to parse Go imports: {exc}")
                continue

            rel_dir = rel.parent.as_posix()
            own_pkg = (OWN_MODULE if rel_dir == "." else f"{OWN_MODULE}/{rel_dir}").casefold()
            if rel_dir != "." and rel_dir != rel_dir.lower():
                errors.append(f"{rel_str}: uppercase Go package directory path is forbidden")
            pkg_imports.setdefault(own_pkg, set()).update(imp.casefold() for imp in imports)
            in_s3 = is_s3_pkg(own_pkg)
            if has_dot_import:
                errors.append(f"{rel_str}: dot-import of AWS/Smithy or s3 package is forbidden")
            for imp in imports:
                if imp == "C":
                    errors.append(f'{rel_str}: forbidden cgo import "C"')
                    continue
                if in_s3 and imp in ("reflect", "unsafe"):
                    errors.append(f"{rel_str}: forbidden {imp} import in s3 package")
                    continue
                if imp not in std_pkgs and not ALLOWED_GO_PKG.match(imp):
                    errors.append(f"{rel_str}: unapproved Go source import: {imp}")
                if not in_s3 and AWS_PKG.match(imp):
                    errors.append(
                        f"{rel_str}: non-s3 Go source file imports AWS SDK: {imp}"
                    )
                if not in_s3 and S3_OWN_PKG.match(imp):
                    errors.append(
                        f"{rel_str}: non-s3 Go source file imports s3 package: {imp}"
                    )

    own_folded = OWN_MODULE.casefold()
    for start_pkg in sorted(pkg_imports):
        if is_s3_pkg(start_pkg):
            continue
        visited = {start_pkg}
        queue = [start_pkg]
        while queue:
            cur = queue.pop(0)
            for dep in sorted(pkg_imports.get(cur, ())):
                if AWS_PKG.match(dep) or S3_OWN_PKG.match(dep):
                    if cur != start_pkg:
                        errors.append(
                            f"{start_pkg}: non-s3 Go package transitively reaches S3/AWS ({dep}) via {cur}"
                        )
                    queue.clear()
                    break
                if (dep == own_folded or dep.startswith(f"{own_folded}/")) and dep not in visited:
                    visited.add(dep)
                    queue.append(dep)


def is_verified_own_dep_spec(
    manifest_path: Path,
    table: str,
    alias: str,
    pkg_l: str,
    spec: object,
) -> bool:
    own_m = canonical_own_rust_manifest(pkg_l)
    if own_m is None or not isinstance(spec, dict):
        return False
    if (
        spec.get("git") is not None
        or spec.get("registry") is not None
        or spec.get("registry-index") is not None
    ):
        return False
    if spec.get("path") and not spec.get("workspace"):
        dep_cand = manifest_path.parent / str(spec["path"]) / "Cargo.toml"
        return not dep_cand.is_symlink() and dep_cand.resolve() == own_m
    if spec.get("workspace") is True and not table.startswith("workspace."):
        root_ws = ROOT / "Cargo.toml"
        if root_ws.is_symlink() or not root_ws.is_file():
            return False
        try:
            with manifest_path.open("rb") as mh:
                mdoc = tomllib.load(mh)
        except (OSError, tomllib.TOMLDecodeError):
            return False
        pkg_ws = (mdoc.get("package") or {}).get("workspace")
        if isinstance(pkg_ws, str) and pkg_ws:
            ws_cand: Path | None = manifest_path.parent / pkg_ws / "Cargo.toml"
        else:
            ws_cand = None
            for anc in manifest_path.parent.parents:
                am = anc / "Cargo.toml"
                if am.is_file():
                    try:
                        with am.open("rb") as ah:
                            adoc = tomllib.load(ah)
                    except (OSError, tomllib.TOMLDecodeError):
                        return False
                    if isinstance(adoc.get("workspace"), dict):
                        ws_cand = am
                        break
        if (
            ws_cand is None
            or ws_cand.is_symlink()
            or ws_cand.resolve() != root_ws.resolve()
        ):
            return False
        try:
            with root_ws.open("rb") as wh:
                wdoc = tomllib.load(wh)
        except (OSError, tomllib.TOMLDecodeError):
            return False
        ws_deps = (wdoc.get("workspace") or {}).get("dependencies")
        if not isinstance(ws_deps, dict):
            return False
        wspec = ws_deps.get(alias)
        if not isinstance(wspec, dict):
            return False
        wpkg = str(wspec.get("package", alias)).lower()
        if wpkg != pkg_l:
            return False
        return is_verified_own_dep_spec(
            root_ws.resolve(), "workspace.dependencies", alias, pkg_l, wspec
        )
    return False


def inspect_cargo_manifest_tree(start_manifests: list[Path], errors: list[str]) -> None:
    visited: set[Path] = set()
    queue: list[Path] = list(start_manifests)
    while queue:
        raw_path = queue.pop(0)
        if raw_path.is_symlink():
            errors.append(f"{raw_path}: symlinked Cargo.toml is forbidden")
            continue
        path = raw_path.resolve()
        if path in visited:
            continue
        if not path.is_file():
            errors.append(f"referenced Cargo path-dependency manifest missing: {raw_path}")
            continue
        visited.add(path)
        try:
            rel = path.relative_to(ROOT).as_posix()
        except ValueError:
            rel = str(path)
        try:
            with path.open("rb") as handle:
                doc = tomllib.load(handle)
        except (OSError, tomllib.TOMLDecodeError) as exc:
            errors.append(f"{rel}: failed to read Cargo.toml: {exc}")
            continue

        pkg_name = str((doc.get("package") or {}).get("name", "")).lower()
        if pkg_name and FORBIDDEN_RUST.match(pkg_name):
            own_m = canonical_own_rust_manifest(pkg_name)
            if own_m is None or path != own_m:
                errors.append(f"{rel}: forbidden Cargo package manifest: {pkg_name}")

        if doc.get("replace"):
            errors.append(f"{rel}: [replace] table is forbidden")
        patch_tbl = doc.get("patch")
        if isinstance(patch_tbl, dict):
            for src_key, src_patches in patch_tbl.items():
                if not isinstance(src_patches, dict):
                    continue
                for alias, spec in src_patches.items():
                    pkg = spec.get("package", alias) if isinstance(spec, dict) else alias
                    pkg_l = str(pkg).lower()
                    if FORBIDDEN_RUST.match(pkg_l):
                        errors.append(f"{rel}: [patch.{src_key}] {alias} -> {pkg_l}")
                    if isinstance(spec, dict) and spec.get("path"):
                        queue.append(path.parent / str(spec["path"]) / "Cargo.toml")

        sources = list(iter_tables(doc)) + [
            (f"workspace.{k}", v) for k, v in iter_tables(doc.get("workspace", {}))
        ]
        for table, deps in sources:
            if not isinstance(deps, dict):
                continue
            for alias, spec in deps.items():
                pkg = spec.get("package", alias) if isinstance(spec, dict) else alias
                pkg_l = str(pkg).lower()
                if FORBIDDEN_RUST.match(pkg_l) and not is_verified_own_dep_spec(
                    path, table, str(alias), pkg_l, spec
                ):
                    errors.append(f"{rel}: [{table}] {alias} -> {pkg_l}")
                if isinstance(spec, dict) and spec.get("path"):
                    dep_manifest = path.parent / str(spec["path"]) / "Cargo.toml"
                    queue.append(dep_manifest)
                elif isinstance(spec, dict) and spec.get("workspace") is True:
                    for anc in path.parent.parents:
                        ws_manifest = anc / "Cargo.toml"
                        if ws_manifest.is_file():
                            queue.append(ws_manifest)
                            break


def inspect_cargo_lock(lock_path: Path, rel_label: str, errors: list[str]) -> None:
    if lock_path.is_symlink() or not lock_path.is_file():
        errors.append(f"{rel_label}: missing or non-regular Cargo.lock")
        return
    try:
        with lock_path.open("rb") as handle:
            lock_doc = tomllib.load(handle)
    except (OSError, tomllib.TOMLDecodeError) as exc:
        errors.append(f"{rel_label}: failed to parse Cargo.lock: {exc}")
        return
    locked_hits: set[str] = set()
    seen_own_pkgs: set[str] = set()
    verified_local_own: set[str] = set()
    for pkg in lock_doc.get("package", []):
        if not isinstance(pkg, dict):
            continue
        pname = str(pkg.get("name", "")).lower()
        if FORBIDDEN_RUST.match(pname):
            own_m = canonical_own_rust_manifest(pname)
            if (
                own_m is None
                or pname in seen_own_pkgs
                or pkg.get("source") is not None
                or pkg.get("checksum") is not None
            ):
                locked_hits.add(pname)
                verified_local_own.discard(pname)
            else:
                seen_own_pkgs.add(pname)
                verified_local_own.add(pname)
    for pkg in lock_doc.get("package", []):
        if not isinstance(pkg, dict):
            continue
        for dep_entry in pkg.get("dependencies", []) or []:
            parts = str(dep_entry).split()
            if not parts:
                continue
            dep_name = parts[0].lower()
            has_ext_src = any(p.startswith("(") for p in parts[1:])
            if FORBIDDEN_RUST.match(dep_name):
                if (
                    dep_name not in verified_local_own
                    or has_ext_src
                    or dep_name in locked_hits
                ):
                    locked_hits.add(dep_name)
    if locked_hits:
        errors.append(
            f"{rel_label}: forbidden package(s) in Cargo.lock: {', '.join(sorted(locked_hits))}"
        )


def cargo_glob_matches(rel_posix: str, pattern: str) -> bool:
    pat = posixpath.normpath(pattern.strip("/"))
    if not pat or pat == ".":
        return rel_posix == "."
    rel_parts = rel_posix.split("/")
    pat_parts = pat.split("/")

    def match_at(ri: int, pi: int) -> bool:
        if pi == len(pat_parts):
            return ri == len(rel_parts)
        if pat_parts[pi] == "**":
            return match_at(ri, pi + 1) or (
                ri < len(rel_parts) and match_at(ri + 1, pi)
            )
        if ri < len(rel_parts) and fnmatch.fnmatchcase(rel_parts[ri], pat_parts[pi]):
            return match_at(ri + 1, pi + 1)
        return False

    return match_at(0, 0)


def discover_cargo_meta_roots(manifests: list[Path], errors: list[str]) -> list[Path]:
    docs: dict[Path, dict] = {}
    norm_to_manifest: dict[str, Path] = {}
    ordered = sorted(manifests, key=lambda p: (len(p.parts), p.as_posix()))
    for manifest in ordered:
        if manifest.is_symlink():
            errors.append(
                f"{manifest.relative_to(ROOT).as_posix()}: symlinked Cargo.toml is forbidden"
            )
            continue
        try:
            with manifest.open("rb") as handle:
                docs[manifest] = tomllib.load(handle)
            norm_to_manifest[os.path.normpath(manifest)] = manifest
        except (OSError, tomllib.TOMLDecodeError) as exc:
            errors.append(
                f"{manifest.relative_to(ROOT).as_posix()}: failed to parse Cargo.toml: {exc}"
            )

    owned_members: set[Path] = set()
    for ws_manifest, ws_doc in docs.items():
        ws = ws_doc.get("workspace")
        if not isinstance(ws, dict):
            continue
        ws_dir = ws_manifest.parent
        members = [
            posixpath.normpath(str(m).strip("/"))
            for m in (ws.get("members") or [])
            if str(m).strip("/")
        ]
        excludes = [
            posixpath.normpath(str(e).strip("/"))
            for e in (ws.get("exclude") or [])
            if str(e).strip("/")
        ]

        def is_excluded(rel_dir: str) -> bool:
            return any(
                rel_dir == ex
                or rel_dir.startswith(f"{ex}/")
                or cargo_glob_matches(rel_dir, ex)
                for ex in excludes
                if ex and ex != "."
            )

        ws_owned: set[Path] = {ws_manifest}
        ws_norm = os.path.normpath(ws_manifest)
        for cand, cdoc in docs.items():
            if cand == ws_manifest or isinstance(cdoc.get("workspace"), dict):
                continue
            pkg_ws = (cdoc.get("package") or {}).get("workspace")
            if isinstance(pkg_ws, str) and pkg_ws:
                target_norm = os.path.normpath(cand.parent / pkg_ws / "Cargo.toml")
                if target_norm == ws_norm:
                    ws_owned.add(cand)
                continue
            try:
                rel_dir = cand.parent.relative_to(ws_dir).as_posix()
            except ValueError:
                continue
            if rel_dir == "." or is_excluded(rel_dir):
                continue
            if any(cargo_glob_matches(rel_dir, m) for m in members):
                ws_owned.add(cand)

        # Cargo also implicitly enrolls in-workspace `path = ...` dependencies
        # (transitively, even when `workspace.members` is explicit) unless
        # matched by `workspace.exclude` or rooted by their own `[workspace]`.
        queue = list(ws_owned)
        while queue:
            cur_m = queue.pop(0)
            cur_doc = docs.get(cur_m, {})
            sources = list(iter_tables(cur_doc)) + [
                (f"workspace.{k}", v) for k, v in iter_tables(cur_doc.get("workspace", {}))
            ]
            for _, deps in sources:
                if not isinstance(deps, dict):
                    continue
                for spec in deps.values():
                    if not isinstance(spec, dict) or not spec.get("path"):
                        continue
                    dep_norm = os.path.normpath(
                        cur_m.parent / str(spec["path"]) / "Cargo.toml"
                    )
                    dep_cand = norm_to_manifest.get(dep_norm)
                    if (
                        dep_cand is None
                        or dep_cand in ws_owned
                        or isinstance(docs[dep_cand].get("workspace"), dict)
                    ):
                        continue
                    pkg_ws = (docs[dep_cand].get("package") or {}).get("workspace")
                    if isinstance(pkg_ws, str) and pkg_ws:
                        if os.path.normpath(dep_cand.parent / pkg_ws / "Cargo.toml") != ws_norm:
                            continue
                    try:
                        rel_dep = dep_cand.parent.relative_to(ws_dir).as_posix()
                    except ValueError:
                        continue
                    if rel_dep != "." and not is_excluded(rel_dep):
                        ws_owned.add(dep_cand)
                        queue.append(dep_cand)

        owned_members.update(ws_owned - {ws_manifest})

    return [
        manifest
        for manifest, doc in docs.items()
        if isinstance(doc.get("workspace"), dict) or manifest not in owned_members
    ]


def check_rust(errors: list[str]) -> None:
    manifests: list[Path] = []
    lockfiles: list[Path] = []
    for dirpath, dirnames, filenames in os.walk(ROOT, followlinks=False):
        current = Path(dirpath)
        kept_dirs: list[str] = []
        for d in sorted(dirnames):
            if current == ROOT and d.lower() == ".git":
                continue
            dpath = current / d
            if dpath.is_symlink():
                errors.append(
                    f"{dpath.relative_to(ROOT).as_posix()}: symlinked directory is forbidden"
                )
                continue
            kept_dirs.append(d)
        dirnames[:] = kept_dirs
        for fname in sorted(filenames):
            fpath = current / fname
            fname_l = fname.lower()
            if fname_l == "cargo.toml":
                if fname != "Cargo.toml":
                    errors.append(
                        f"{fpath.relative_to(ROOT).as_posix()}: noncanonical Cargo.toml casing"
                    )
                else:
                    manifests.append(fpath)
            elif fname_l == "cargo.lock":
                if fname != "Cargo.lock":
                    errors.append(
                        f"{fpath.relative_to(ROOT).as_posix()}: noncanonical Cargo.lock casing"
                    )
                else:
                    lockfiles.append(fpath)
    if not manifests:
        errors.append(f"no Cargo manifests found under {ROOT}")
        return

    inspected_locks: set[Path] = set()
    for lock_path in lockfiles:
        lock_rel = lock_path.relative_to(ROOT).as_posix()
        inspect_cargo_lock(lock_path, lock_rel, errors)
        inspected_locks.add(lock_path)

    extra_manifests: list[Path] = []
    meta_roots = discover_cargo_meta_roots(manifests, errors)
    root_ws_res = (ROOT / "Cargo.toml").resolve()
    for manifest in meta_roots:
        rel = manifest.relative_to(ROOT).as_posix()
        lock_path = manifest.parent / "Cargo.lock"
        if lock_path not in inspected_locks:
            lock_rel = lock_path.relative_to(ROOT).as_posix()
            inspect_cargo_lock(lock_path, lock_rel, errors)
            inspected_locks.add(lock_path)

        proc = subprocess.run(
            [
                "cargo",
                "metadata",
                "--manifest-path",
                str(manifest),
                "--locked",
                "--all-features",
                "--format-version",
                "1",
            ],
            cwd=ROOT,
            capture_output=True,
            text=True,
        )
        if proc.returncode != 0:
            detail = proc.stderr.strip().splitlines()[:3]
            errors.append(
                f"cargo metadata --all-features failed for {rel}: {' | '.join(detail)}"
            )
            continue
        data = json.loads(proc.stdout)
        ws_members = set(data.get("workspace_members") or [])
        is_root_ws = manifest.resolve() == root_ws_res
        names: set[str] = set()
        for p in data.get("packages", []):
            pname = str(p.get("name", "")).lower()
            mpath = p.get("manifest_path")
            mpath_res = Path(mpath).resolve() if mpath else None
            if FORBIDDEN_RUST.match(pname):
                own_m = canonical_own_rust_manifest(pname)
                if (
                    own_m is None
                    or p.get("source") is not None
                    or mpath_res != own_m
                    or (is_root_ws and p.get("id") not in ws_members)
                ):
                    names.add(pname)
            if mpath:
                extra_manifests.append(Path(mpath))
            for d in p.get("dependencies", []) or []:
                dname = str(d.get("name", "")).lower()
                dpath = d.get("path")
                if FORBIDDEN_RUST.match(dname):
                    own_m = canonical_own_rust_manifest(dname)
                    dep_m = (Path(str(dpath)) / "Cargo.toml").resolve() if dpath else None
                    if (
                        own_m is None
                        or d.get("source") is not None
                        or d.get("registry") is not None
                        or dep_m != own_m
                    ):
                        names.add(dname)
                if dpath:
                    extra_manifests.append(Path(str(dpath)) / "Cargo.toml")
        if names:
            errors.append(
                f"{rel}: forbidden resolved Cargo package(s): {', '.join(sorted(names))}"
            )

    # Traverse all repository manifests, resolved package manifests, and recursive
    # local `path = ...` dependencies (including unselected multi-hop optional
    # path helpers omitted from Cargo.lock and workspace `--all-features`).
    inspect_cargo_manifest_tree([*manifests, *extra_manifests], errors)


def run_go(
    args: list[str],
    *,
    goos: str | None = None,
    goarch: str | None = None,
    cgo: str | None = None,
) -> tuple[int, str, str]:
    env = os.environ.copy()
    env["GOENV"] = "off"
    env["GOWORK"] = "off"
    env["GOFLAGS"] = ""
    if goos is not None:
        env["GOOS"] = goos
    if goarch is not None:
        env["GOARCH"] = goarch
    if cgo is not None:
        env["CGO_ENABLED"] = cgo
    proc = subprocess.run(
        ["go", *args],
        cwd=ROOT,
        env=env,
        capture_output=True,
        text=True,
    )
    return proc.returncode, proc.stdout, proc.stderr


def scan_absent_gomod_tree(errors: list[str]) -> None:
    for dirpath, dirnames, filenames in os.walk(ROOT, followlinks=False):
        current = Path(dirpath)
        kept_dirs: list[str] = []
        for d in sorted(dirnames):
            if current == ROOT and d.lower() == ".git":
                continue
            dpath = current / d
            if d.lower() == "vendor":
                errors.append(
                    f"{dpath.relative_to(ROOT).as_posix()}: Go vendor directory is forbidden without root go.mod"
                )
                continue
            if dpath.is_symlink():
                errors.append(
                    f"{dpath.relative_to(ROOT).as_posix()}: symlinked directory is forbidden"
                )
                continue
            kept_dirs.append(d)
        dirnames[:] = kept_dirs

        for fname in sorted(filenames):
            rel_str = (current / fname).relative_to(ROOT).as_posix()
            fname_l = fname.lower()
            if fname_l in ("go.mod", "go.work") or fname_l.endswith((".go", ".syso")):
                errors.append(
                    f"{rel_str}: Go artifact present without canonical root go.mod"
                )


def check_go(errors: list[str]) -> None:
    root_entries = {entry.name: entry for entry in os.scandir(ROOT)}
    for name in sorted(root_entries):
        if name.lower() == "go.mod" and name != "go.mod":
            errors.append(f"{name}: noncanonical root go.mod filename casing is forbidden")
            return
        if name.lower() == "go.work":
            errors.append(f"{name}: go.work is forbidden in repository tree")
            return
    gomod = ROOT / "go.mod"
    if gomod.is_symlink():
        errors.append("go.mod must not be a symlink")
        return
    if not gomod.is_file():
        scan_absent_gomod_tree(errors)
        return
    if (ROOT / "go.sum").is_symlink():
        errors.append("go.sum must not be a symlink")
        return

    goenv = os.environ.get("GOENV", "").strip()
    if goenv not in ("", "off"):
        errors.append(f"GOENV override is forbidden (must be unset or 'off'): {goenv!r}")
        return

    goflags = os.environ.get("GOFLAGS", "")
    extra_tags: list[tuple[str, ...]] = []
    for tok in goflags.split():
        if not ALLOWED_GOFLAG_TOKEN.match(tok):
            errors.append(
                f"GOFLAGS contains forbidden flag (only -mod=readonly and -tags=... permitted): {goflags!r}"
            )
            return
        if tok.startswith("-tags=") and (tok,) not in TAG_SETS and (tok,) not in extra_tags:
            extra_tags.append((tok,))
    active_tag_sets = (*TAG_SETS, *extra_tags)

    rc, out, err = run_go(["mod", "edit", "-json", str(gomod)])
    if rc != 0:
        errors.append(f"go mod edit -json failed: {err.strip()}")
        return
    mod_doc = json.loads(out)
    mod_path = (mod_doc.get("Module") or {}).get("Path")
    if mod_path != OWN_MODULE:
        errors.append(f"go.mod module path must be {OWN_MODULE!r}, got {mod_path!r}")
    if mod_doc.get("Replace"):
        errors.append("go.mod must have no replace directives")
    if mod_doc.get("Exclude"):
        errors.append("go.mod must have no exclude directives")
    for req in mod_doc.get("Require") or []:
        path = req.get("Path", "")
        if not ALLOWED_GO_MOD.match(path):
            errors.append(f"go.mod declares unapproved module requirement: {path}")

    rc, out, err = run_go(["list", "-mod=readonly", "-m", "-f", "{{.Path}}", "all"])
    if rc != 0:
        errors.append(f"go list -mod=readonly -m all failed: {err.strip()}")
        return
    for mod in [line.strip() for line in out.splitlines() if line.strip()]:
        if mod in ("go", "toolchain"):
            continue
        if not ALLOWED_GO_MOD.match(mod):
            errors.append(f"resolved Go module graph contains unapproved module: {mod}")

    std_pkgs: set[str] = set()
    for goos, goarch in (("linux", "amd64"), ("darwin", "arm64"), ("windows", "amd64")):
        rc, std_out, err = run_go(
            ["list", "-mod=readonly", "std"], goos=goos, goarch=goarch, cgo="0"
        )
        if rc != 0:
            errors.append(
                f"go list -mod=readonly std failed under GOOS={goos} GOARCH={goarch}: {err.strip()}"
            )
            return
        std_pkgs.update(line.strip() for line in std_out.splitlines() if line.strip())

    # Inspect every *.go file on disk regardless of build tags or OS/arch suffixes.
    scan_go_sources(std_pkgs, errors)

    for goos, goarch in PLATFORMS:
        for cgo in ("0", "1"):
            for tag_args in active_tag_sets:
                tag_label = f" {tag_args[0]}" if tag_args else ""
                cell = f"GOOS={goos} GOARCH={goarch} CGO_ENABLED={cgo}{tag_label}"
                rc, pkgs_out, err = run_go(
                    ["list", "-mod=readonly", *tag_args, "-f", "{{.ImportPath}}", "./..."],
                    goos=goos,
                    goarch=goarch,
                    cgo=cgo,
                )
                if rc != 0:
                    errors.append(f"go list ./... failed under {cell}: {err.strip()}")
                    continue
                all_pkgs = [line.strip() for line in pkgs_out.splitlines() if line.strip()]
                if not all_pkgs:
                    errors.append(f"go list ./... returned no packages under {cell}")
                    continue

                cgo_fmt = (
                    '{{if .CgoFiles}}{{.ImportPath}}: {{join .CgoFiles " "}}{{end}}'
                    if cgo == "0"
                    else '{{if and (not .Standard) .CgoFiles}}{{.ImportPath}}: {{join .CgoFiles " "}}{{end}}'
                )
                rc, cgo_out, err = run_go(
                    [
                        "list",
                        "-mod=readonly",
                        *tag_args,
                        "-deps",
                        "-test",
                        "-f",
                        cgo_fmt,
                        "./...",
                    ],
                    goos=goos,
                    goarch=goarch,
                    cgo=cgo,
                )
                if rc != 0:
                    errors.append(f"go list -deps -test CgoFiles failed under {cell}: {err.strip()}")
                    continue
                cgo_hits = [line.strip() for line in cgo_out.splitlines() if line.strip()]
                if cgo_hits:
                    errors.append(
                        f"Go module uses cgo under {cell}: {'; '.join(cgo_hits[:3])}"
                    )

                rc, deps_out, err = run_go(
                    [
                        "list",
                        "-mod=readonly",
                        *tag_args,
                        "-deps",
                        "-test",
                        "-f",
                        "{{if not .Standard}}{{.ImportPath}}\t{{.ForTest}}{{end}}",
                        "./...",
                    ],
                    goos=goos,
                    goarch=goarch,
                    cgo=cgo,
                )
                if rc != 0:
                    errors.append(f"go list -deps -test ./... failed under {cell}: {err.strip()}")
                    continue
                for raw in deps_out.splitlines():
                    dep = canonical_import_path(raw)
                    if not dep or dep == "main":
                        continue
                    if not ALLOWED_GO_PKG.match(dep):
                        errors.append(f"unapproved Go package import under {cell}: {dep}")
                        break

                non_s3_pkgs = [pkg for pkg in all_pkgs if not is_s3_pkg(pkg)]
                if non_s3_pkgs:
                    rc, non_s3_out, err = run_go(
                        [
                            "list",
                            "-mod=readonly",
                            *tag_args,
                            "-deps",
                            "-test",
                            "-f",
                            "{{if not .Standard}}{{.ImportPath}}\t{{.ForTest}}{{end}}",
                            *non_s3_pkgs,
                        ],
                        goos=goos,
                        goarch=goarch,
                        cgo=cgo,
                    )
                    if rc != 0:
                        errors.append(
                            f"go list -deps -test on non-s3 packages failed under {cell}: {err.strip()}"
                        )
                        continue
                    for raw in non_s3_out.splitlines():
                        dep = canonical_import_path(raw)
                        if AWS_PKG.match(dep):
                            errors.append(
                                f"non-s3 Go package or test imports AWS SDK under {cell}: {dep}"
                            )
                            break


def main() -> int:
    errors: list[str] = []
    check_rust(errors)
    check_go(errors)
    for err in errors:
        print(f"deps-check: {err}", file=sys.stderr)
    if errors:
        return 1
    print("[ok] deps-check: leaf and dependency boundaries verified")
    return 0


if __name__ == "__main__":
    sys.exit(main())
PY
