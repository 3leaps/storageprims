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

from dataclasses import dataclass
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


def default_go_import_ident(imp: str) -> str:
    segs = [s for s in imp.rstrip("/").split("/") if s]
    if len(segs) >= 2 and re.fullmatch(r"v[0-9]+", segs[-1]):
        return segs[-2]
    return segs[-1] if segs else ""


def parse_go_import_bindings(
    tokens: list[tuple[str, str]],
) -> tuple[
    str,
    list[str],
    set[str],
    set[str],
    bool,
    list[tuple[str | None, str]],
    list[tuple[str | None, str]],
    bool,
]:
    pkg_name = ""
    imports: list[str] = []
    explicit_aws_aliases: set[str] = set()
    guessed_aws_aliases: set[str] = set()
    has_unaliased_aws = False
    s3_repo_specs: list[tuple[str | None, str]] = []
    non_aws_specs: list[tuple[str | None, str]] = []
    has_dot_import = False
    idx = 0
    total = len(tokens)

    while idx < total:
        if (
            tokens[idx] == ("IDENT", "package")
            and idx + 1 < total
            and tokens[idx + 1][0] == "IDENT"
        ):
            pkg_name = tokens[idx + 1][1]
            break
        idx += 1
    idx = 0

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
        nonlocal has_dot_import, has_unaliased_aws
        imports.append(imp)
        if AWS_PKG.match(imp):
            if alias == ".":
                has_dot_import = True
            elif alias == "_":
                return
            elif alias:
                explicit_aws_aliases.add(alias)
            else:
                has_unaliased_aws = True
                last = default_go_import_ident(imp)
                for cand in (
                    last,
                    last.removesuffix("-v2").removesuffix("-go"),
                    last.removesuffix("-go"),
                    last.replace("-", "_"),
                ):
                    if cand:
                        guessed_aws_aliases.add(cand)
        elif S3_OWN_PKG.match(imp):
            if alias == ".":
                has_dot_import = True
            elif alias != "_":
                s3_repo_specs.append((alias, imp.casefold()))
        else:
            if alias == ".":
                has_dot_import = True
            elif alias != "_":
                non_aws_specs.append((alias, imp))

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
    return (
        pkg_name,
        imports,
        explicit_aws_aliases,
        guessed_aws_aliases,
        has_unaliased_aws,
        s3_repo_specs,
        non_aws_specs,
        has_dot_import,
    )


def parse_go_imports(src: str) -> list[str]:
    _, imports, _, _, _, _, _, _ = parse_go_import_bindings(tokenize_go(src))
    return imports


@dataclass(frozen=True)
class FileImportCtx:
    aws_aliases: frozenset[str]
    has_unaliased_aws: bool
    repo_imports: dict[str, set[str]]
    known_non_aws_idents: frozenset[str]
    std_bindings: dict[str, str]
    pkg_types: set[str] | frozenset[str] = frozenset()


GO_NON_TYPE_KEYWORDS = frozenset(
    {
        "break",
        "case",
        "const",
        "continue",
        "default",
        "defer",
        "else",
        "fallthrough",
        "for",
        "go",
        "goto",
        "if",
        "import",
        "package",
        "range",
        "return",
        "select",
        "switch",
        "type",
        "var",
    }
)
GO_TYPE_ONLY_KEYWORDS = frozenset({"struct", "interface", "func", "map", "chan"})
FMT_WRAP_VERB_RE = re.compile(r"(?<!%)%(?:%%)*[^%a-zA-Z]*w")
PRIMITIVE_NON_CARRIER_TYPES = frozenset(
    {
        "bool",
        "byte",
        "complex64",
        "complex128",
        "float32",
        "float64",
        "int",
        "int8",
        "int16",
        "int32",
        "int64",
        "rune",
        "string",
        "uint",
        "uint8",
        "uint16",
        "uint32",
        "uint64",
        "uintptr",
    }
)
AWS_SCALAR_PTR_HELPERS = frozenset(
    {
        "String",
        "ToString",
        "StringSlice",
        "ToStringSlice",
        "StringMap",
        "ToStringMap",
        "Int",
        "ToInt",
        "IntSlice",
        "ToIntSlice",
        "IntMap",
        "ToIntMap",
        "Int8",
        "ToInt8",
        "Int16",
        "ToInt16",
        "Int32",
        "ToInt32",
        "Int64",
        "ToInt64",
        "Uint",
        "ToUint",
        "Uint8",
        "ToUint8",
        "Uint16",
        "ToUint16",
        "Uint32",
        "ToUint32",
        "Uint64",
        "ToUint64",
        "Float32",
        "ToFloat32",
        "Float64",
        "ToFloat64",
        "Bool",
        "ToBool",
        "BoolSlice",
        "ToBoolSlice",
        "BoolMap",
        "ToBoolMap",
        "Time",
        "ToTime",
        "TimeSlice",
        "ToTimeSlice",
        "TimeMap",
        "ToTimeMap",
        "MillisecondsTimeValue",
        "SecondsTimeValue",
    }
)
S3_CLIENT_OPS = frozenset(
    {
        "HeadObject",
        "GetObject",
        "PutObject",
        "DeleteObject",
        "DeleteObjects",
        "CopyObject",
        "ListObjectsV2",
        "ListObjects",
        "ListObjectVersions",
        "HeadBucket",
        "CreateMultipartUpload",
        "UploadPart",
        "UploadPartCopy",
        "CompleteMultipartUpload",
        "AbortMultipartUpload",
        "ListParts",
        "ListMultipartUploads",
        "GetObjectAttributes",
    }
)
S3_OUTPUT_TYPE_NAMES = frozenset(f"{op}Output" for op in S3_CLIENT_OPS)
S3_SAFE_OUTPUT_SCALAR_FIELDS = frozenset(
    {
        "ContentLength",
        "ContentType",
        "ContentEncoding",
        "ContentDisposition",
        "ContentLanguage",
        "ContentRange",
        "CacheControl",
        "ETag",
        "LastModified",
        "Expires",
        "ExpiresString",
        "VersionId",
        "DeleteMarker",
        "MissingMeta",
        "Metadata",
        "PartsCount",
        "PartNumber",
        "AcceptRanges",
        "ChecksumCRC32",
        "ChecksumCRC32C",
        "ChecksumCRC64NVME",
        "ChecksumSHA1",
        "ChecksumSHA256",
        "IsTruncated",
        "KeyCount",
        "MaxKeys",
        "Name",
        "Prefix",
        "Delimiter",
        "StartAfter",
        "Marker",
        "NextMarker",
        "ContinuationToken",
        "NextContinuationToken",
        "UploadId",
    }
)
S3_SAFE_OBJECT_ITEM_FIELDS = frozenset({"Key", "Size", "ETag", "LastModified"})
S3_SAFE_COMMON_PREFIX_FIELDS = frozenset({"Prefix"})


def find_matching_delim(
    tokens: list[tuple[str, str]], open_idx: int, open_ch: str, close_ch: str
) -> int:
    depth = 0
    for j in range(open_idx, len(tokens)):
        if tokens[j] == ("PUNCT", open_ch):
            depth += 1
        elif tokens[j] == ("PUNCT", close_ch):
            depth -= 1
            if depth == 0:
                return j
    return len(tokens) - 1


def find_matching_open_delim(
    tokens: list[tuple[str, str]], close_idx: int, open_ch: str, close_ch: str
) -> int:
    depth = 0
    for j in range(close_idx, -1, -1):
        if tokens[j] == ("PUNCT", close_ch):
            depth += 1
        elif tokens[j] == ("PUNCT", open_ch):
            depth -= 1
            if depth == 0:
                return j
    return 0


def find_matching_brace(tokens: list[tuple[str, str]], open_idx: int) -> int:
    return find_matching_delim(tokens, open_idx, "{", "}")


def split_top_level(
    tokens: list[tuple[str, str]], sep: tuple[str, str]
) -> list[list[tuple[str, str]]]:
    parts: list[list[tuple[str, str]]] = []
    cur: list[tuple[str, str]] = []
    brace = paren = bracket = 0
    for tok in tokens:
        if brace == 0 and paren == 0 and bracket == 0 and tok == sep:
            parts.append(cur)
            cur = []
            continue
        if tok == ("PUNCT", "{"):
            brace += 1
        elif tok == ("PUNCT", "}"):
            brace = max(0, brace - 1)
        elif tok == ("PUNCT", "("):
            paren += 1
        elif tok == ("PUNCT", ")"):
            paren = max(0, paren - 1)
        elif tok == ("PUNCT", "["):
            bracket += 1
        elif tok == ("PUNCT", "]"):
            bracket = max(0, bracket - 1)
        cur.append(tok)
    parts.append(cur)
    return parts


def strip_edge_semis(toks: list[tuple[str, str]]) -> list[tuple[str, str]]:
    s = 0
    e = len(toks)
    while s < e and toks[s] == ("PUNCT", ";"):
        s += 1
    while e > s and toks[e - 1] == ("PUNCT", ";"):
        e -= 1
    return toks[s:e]


def strip_generic_instantiation(
    callee_toks: list[tuple[str, str]],
) -> list[tuple[str, str]]:
    ct = strip_edge_semis(callee_toks)
    if len(ct) >= 3 and ct[-1] == ("PUNCT", "]"):
        ob = find_matching_open_delim(ct, len(ct) - 1, "[", "]")
        if ob > 0:
            return strip_edge_semis(ct[:ob])
    return ct


def can_start_go_type(toks: list[tuple[str, str]], idx: int) -> bool:
    if idx >= len(toks):
        return False
    kind, val = toks[idx]
    if kind == "PUNCT" and val in ("*", "[", "(", "<-"):
        return True
    if kind == "IDENT" and val not in GO_NON_TYPE_KEYWORDS:
        return True
    return False


def consume_one_type(
    toks: list[tuple[str, str]], idx: int
) -> tuple[list[tuple[str, str]], int]:
    n = len(toks)
    if idx >= n:
        return [], idx
    tok = toks[idx]
    if tok == ("PUNCT", "*"):
        sub, j = consume_one_type(toks, idx + 1)
        return [tok] + sub, j
    if tok == ("PUNCT", "["):
        end_b = find_matching_delim(toks, idx, "[", "]")
        sub, j = consume_one_type(toks, end_b + 1)
        return toks[idx : end_b + 1] + sub, j
    if tok == ("IDENT", "map") and idx + 1 < n and toks[idx + 1] == ("PUNCT", "["):
        end_b = find_matching_delim(toks, idx + 1, "[", "]")
        sub, j = consume_one_type(toks, end_b + 1)
        return toks[idx : end_b + 1] + sub, j
    if tok == ("PUNCT", "<-") and idx + 1 < n and toks[idx + 1] == ("IDENT", "chan"):
        sub, j = consume_one_type(toks, idx + 2)
        return toks[idx : idx + 2] + sub, j
    if tok == ("IDENT", "chan"):
        next_i = idx + 2 if (idx + 1 < n and toks[idx + 1] == ("PUNCT", "<-")) else idx + 1
        sub, j = consume_one_type(toks, next_i)
        return toks[idx:next_i] + sub, j
    if tok == ("PUNCT", "("):
        end_p = find_matching_delim(toks, idx, "(", ")")
        return toks[idx : end_p + 1], end_p + 1
    if (
        tok[0] == "IDENT"
        and tok[1] in ("struct", "interface")
        and idx + 1 < n
        and toks[idx + 1] == ("PUNCT", "{")
    ):
        end_b = find_matching_brace(toks, idx + 1)
        return toks[idx : end_b + 1], end_b + 1
    if tok == ("IDENT", "func"):
        j = idx + 1
        if j < n and toks[j] == ("PUNCT", "["):
            j = find_matching_delim(toks, j, "[", "]") + 1
        if j < n and toks[j] == ("PUNCT", "("):
            j = find_matching_delim(toks, j, "(", ")") + 1
        if j < n and can_start_go_type(toks, j):
            if toks[j] == ("PUNCT", "("):
                j = find_matching_delim(toks, j, "(", ")") + 1
            else:
                _, j = consume_one_type(toks, j)
        return toks[idx:j], j
    if tok[0] == "IDENT":
        j = idx + 1
        if j + 1 < n and toks[j] == ("PUNCT", ".") and toks[j + 1][0] == "IDENT":
            j += 2
        if j < n and toks[j] == ("PUNCT", "["):
            j = find_matching_delim(toks, j, "[", "]") + 1
        return toks[idx:j], j
    return [tok], idx + 1


def is_named_param_item(d: list[tuple[str, str]], always_named: bool = False) -> bool:
    if len(d) < 2 or d[0][0] != "IDENT":
        return False
    if always_named:
        return True
    if d[0][1] in GO_TYPE_ONLY_KEYWORDS or d[0][1] in GO_NON_TYPE_KEYWORDS:
        return False
    if d[1] == ("PUNCT", "."):
        return False
    if d[1] == ("PUNCT", "["):
        close_b = find_matching_delim(d, 1, "[", "]")
        return close_b < len(d) - 1
    return True


def extract_paren_param_slots(
    inner_toks: list[tuple[str, str]], always_named: bool = False
) -> tuple[list[tuple[str, str]], list[tuple[str | None, list[tuple[str, str]]]]]:
    raw_items = [
        strip_edge_semis(part) for part in split_top_level(inner_toks, ("PUNCT", ","))
    ]
    items = [it for it in raw_items if it]
    if not items:
        return [], []
    list_is_named = always_named or any(is_named_param_item(it, always_named) for it in items)
    combined_types: list[tuple[str, str]] = []
    slots: list[tuple[str | None, list[tuple[str, str]]]] = []
    if not list_is_named:
        for it in items:
            tt_base = it[1:] if it and it[0] == ("PUNCT", "...") else it
            slots.append((None, it))
            if tt_base:
                combined_types.extend(tt_base)
                combined_types.append(("PUNCT", ";"))
        return combined_types, slots

    parsed_groups: list[tuple[str, list[tuple[str, str]]]] = []
    for it in items:
        if len(it) == 1 and it[0][0] == "IDENT":
            parsed_groups.append((it[0][1], []))
        elif len(it) >= 2 and it[0][0] == "IDENT":
            parsed_groups.append((it[0][1], it[1:]))
        else:
            parsed_groups.append(("", it))

    last_type: list[tuple[str, str]] = []
    resolved_rev: list[tuple[str | None, list[tuple[str, str]]]] = []
    for pname, ptype in reversed(parsed_groups):
        if ptype:
            last_type = ptype
        resolved_rev.append((pname or None, last_type))
    slots = list(reversed(resolved_rev))
    for _, ptype in slots:
        pt_base = ptype[1:] if ptype and ptype[0] == ("PUNCT", "...") else ptype
        if pt_base:
            combined_types.extend(pt_base)
            combined_types.append(("PUNCT", ";"))
    return combined_types, slots


def split_type_spec_rest(
    rest_toks: list[tuple[str, str]],
) -> tuple[list[tuple[str, str]], set[str], list[tuple[str, str]]]:
    r = strip_edge_semis(rest_toks)
    if not r:
        return [], set(), []
    if r[0] == ("PUNCT", "="):
        return [], set(), strip_edge_semis(r[1:])
    if r[0] == ("PUNCT", "["):
        cb = find_matching_delim(r, 0, "[", "]")
        inner = strip_edge_semis(r[1:cb])
        after = strip_edge_semis(r[cb + 1 :])
        if inner and after:
            parts = [
                strip_edge_semis(p)
                for p in split_top_level(inner, ("PUNCT", ","))
                if strip_edge_semis(p)
            ]
            if (
                parts
                and len(parts[-1]) >= 2
                and parts[-1][0][0] == "IDENT"
                and (can_start_go_type(parts[-1], 1) or parts[-1][1] == ("PUNCT", "~"))
                and all(
                    p[0][0] == "IDENT"
                    and (
                        len(p) == 1
                        or can_start_go_type(p, 1)
                        or p[1] == ("PUNCT", "~")
                    )
                    for p in parts[:-1]
                )
            ):
                tp_types, tp_slots = extract_paren_param_slots(inner, always_named=True)
                tp_names = {nm for nm, _ in tp_slots if nm}
                body = (
                    strip_edge_semis(after[1:])
                    if after[0] == ("PUNCT", "=")
                    else after
                )
                return tp_types, tp_names, body
    return [], set(), r


def extract_result_slots(
    result_toks: list[tuple[str, str]],
) -> tuple[list[tuple[str, str]], list[tuple[str | None, list[tuple[str, str]]]]]:
    rtoks = strip_edge_semis(result_toks)
    if not rtoks:
        return [], []
    if rtoks[0] == ("PUNCT", "("):
        end_p = find_matching_delim(rtoks, 0, "(", ")")
        if end_p == len(rtoks) - 1:
            return extract_paren_param_slots(rtoks[1:end_p], always_named=False)
    return rtoks, [(None, rtoks)]


def resolve_named_type_refs(
    type_toks: list[tuple[str, str]],
    cur_pkg: str,
    fctx: FileImportCtx,
) -> set[tuple[str, str]]:
    tt = strip_edge_semis(type_toks)
    while tt and tt[0] == ("PUNCT", "*"):
        tt = tt[1:]
    if tt and tt[0] == ("PUNCT", "("):
        end_p = find_matching_delim(tt, 0, "(", ")")
        if end_p == len(tt) - 1:
            return resolve_named_type_refs(tt[1:end_p], cur_pkg, fctx)
    if not tt or tt[0][0] != "IDENT":
        return set()
    if tt[0][1] in GO_TYPE_ONLY_KEYWORDS or tt[0][1] in GO_NON_TYPE_KEYWORDS:
        return set()
    if len(tt) == 1 or (
        len(tt) >= 2
        and tt[1] == ("PUNCT", "[")
        and find_matching_delim(tt, 1, "[", "]") == len(tt) - 1
    ):
        if (
            tt[0][1] in PRIMITIVE_NON_CARRIER_TYPES or tt[0][1] in ("error", "any")
        ) and tt[0][1] not in fctx.pkg_types:
            return set()
        return {(cur_pkg, tt[0][1])}
    if (
        len(tt) >= 3
        and tt[1] == ("PUNCT", ".")
        and tt[2][0] == "IDENT"
        and (
            len(tt) == 3
            or (
                len(tt) >= 4
                and tt[3] == ("PUNCT", "[")
                and find_matching_delim(tt, 3, "[", "]") == len(tt) - 1
            )
        )
    ):
        targets = fctx.repo_imports.get(tt[0][1], set())
        return {(tpkg, tt[2][1]) for tpkg in targets}
    return set()


def extract_instantiated_type_args(
    type_toks: list[tuple[str, str]],
) -> list[list[tuple[str, str]]]:
    tt = strip_edge_semis(type_toks)
    while tt and tt[0] == ("PUNCT", "*"):
        tt = tt[1:]
    if len(tt) >= 3 and tt[0][0] == "IDENT" and tt[0][1] not in GO_TYPE_ONLY_KEYWORDS:
        b_start = -1
        if tt[1] == ("PUNCT", "[") and find_matching_delim(tt, 1, "[", "]") == len(tt) - 1:
            b_start = 1
        elif (
            len(tt) >= 5
            and tt[1] == ("PUNCT", ".")
            and tt[2][0] == "IDENT"
            and tt[3] == ("PUNCT", "[")
            and find_matching_delim(tt, 3, "[", "]") == len(tt) - 1
        ):
            b_start = 3
        if b_start != -1:
            return [
                strip_edge_semis(a)
                for a in split_top_level(tt[b_start + 1 : -1], ("PUNCT", ","))
                if strip_edge_semis(a)
            ]
    return []


def parse_struct_fields(
    body_toks: list[tuple[str, str]],
) -> list[tuple[bool, list[str], list[tuple[str, str]]]]:
    raw_fields = [
        strip_edge_semis(part) for part in split_top_level(body_toks, ("PUNCT", ";"))
    ]
    out: list[tuple[bool, list[str], list[tuple[str, str]]]] = []
    for ftoks in raw_fields:
        if len(ftoks) >= 2 and ftoks[-1][0] == "STRING":
            ftoks = ftoks[:-1]
        if not ftoks:
            continue
        stripped = ftoks[1:] if ftoks[0] == ("PUNCT", "*") else ftoks
        embedded_name: str | None = None
        if len(stripped) == 1 and stripped[0][0] == "IDENT":
            embedded_name = stripped[0][1]
        elif (
            len(stripped) >= 3
            and stripped[0][0] == "IDENT"
            and stripped[1] == ("PUNCT", ".")
            and stripped[2][0] == "IDENT"
            and (
                len(stripped) == 3
                or (
                    stripped[3] == ("PUNCT", "[")
                    and find_matching_delim(stripped, 3, "[", "]") == len(stripped) - 1
                )
            )
        ):
            embedded_name = stripped[2][1]
        elif (
            len(stripped) >= 2
            and stripped[0][0] == "IDENT"
            and stripped[1] == ("PUNCT", "[")
            and find_matching_delim(stripped, 1, "[", "]") == len(stripped) - 1
        ):
            embedded_name = stripped[0][1]
        if embedded_name is not None:
            out.append((True, [embedded_name], stripped))
            continue
        names: list[str] = []
        pos = 0
        while pos < len(ftoks) and ftoks[pos][0] == "IDENT":
            names.append(ftoks[pos][1])
            pos += 1
            if pos < len(ftoks) and ftoks[pos] == ("PUNCT", ","):
                pos += 1
            else:
                break
        if names:
            out.append((False, names, ftoks[pos:]))
    return out


def is_aws_pkg_qualifier(
    ident: str,
    cur_pkg: str,
    fctx: FileImportCtx,
    pkg_all_declared: dict[str, set[str]],
    shadowed_locals: set[str],
) -> bool:
    if ident in shadowed_locals or ident in pkg_all_declared.get(cur_pkg, ()):
        return False
    if ident in fctx.aws_aliases:
        return True
    if fctx.has_unaliased_aws and ident not in fctx.known_non_aws_idents:
        return True
    return False


def is_aws_config_type_toks(
    type_toks: list[tuple[str, str]],
    cur_pkg: str,
    fctx: FileImportCtx,
    pkg_all_declared: dict[str, set[str]],
    aws_config_aliases: set[tuple[str, str]],
) -> bool:
    tt = strip_edge_semis(type_toks)
    while tt and tt[0] == ("PUNCT", "*"):
        tt = tt[1:]
    if len(tt) == 3 and tt[0][0] == "IDENT" and tt[1] == ("PUNCT", ".") and tt[2] == (
        "IDENT",
        "Config",
    ):
        if is_aws_pkg_qualifier(tt[0][1], cur_pkg, fctx, pkg_all_declared, set()):
            return True
    for ref in resolve_named_type_refs(tt, cur_pkg, fctx):
        if ref in aws_config_aliases:
            return True
    return False


def is_smithy_api_error_type_toks(
    type_toks: list[tuple[str, str]],
    cur_pkg: str,
    fctx: FileImportCtx,
    pkg_all_declared: dict[str, set[str]],
) -> bool:
    tt = strip_edge_semis(type_toks)
    if (
        len(tt) == 3
        and tt[0][0] == "IDENT"
        and tt[1] == ("PUNCT", ".")
        and tt[2] == ("IDENT", "APIError")
    ):
        return is_aws_pkg_qualifier(tt[0][1], cur_pkg, fctx, pkg_all_declared, set())
    return False


def is_smithy_err_carrier_type_toks(
    type_toks: list[tuple[str, str]],
    cur_pkg: str,
    fctx: FileImportCtx,
    pkg_all_declared: dict[str, set[str]],
) -> bool:
    tt = unwrap_outer_parens(strip_edge_semis(type_toks))
    while tt and tt[0] == ("PUNCT", "*"):
        tt = unwrap_outer_parens(strip_edge_semis(tt[1:]))
    if (
        len(tt) == 1
        and tt[0][0] == "IDENT"
        and tt[0][1] in ("error", "any")
        and tt[0][1] not in pkg_all_declared.get(cur_pkg, ())
    ):
        return True
    if tt and tt[0] == ("IDENT", "interface"):
        return True
    if (
        len(tt) == 3
        and tt[0][0] == "IDENT"
        and tt[1] == ("PUNCT", ".")
        and tt[2][0] == "IDENT"
        and tt[2][1] in ("APIError", "GenericAPIError")
    ):
        return is_aws_pkg_qualifier(tt[0][1], cur_pkg, fctx, pkg_all_declared, set())
    return False


def is_aws_config_comp_lit(
    expr_toks: list[tuple[str, str]],
    cur_pkg: str,
    fctx: FileImportCtx,
    pkg_all_declared: dict[str, set[str]],
    aws_config_aliases: set[tuple[str, str]],
    shadowed_locals: set[str],
) -> bool:
    et = strip_edge_semis(expr_toks)
    while (
        len(et) >= 2
        and et[0] == ("PUNCT", "(")
        and find_matching_delim(et, 0, "(", ")") == len(et) - 1
    ):
        et = strip_edge_semis(et[1:-1])
    if et and et[0] == ("PUNCT", "&"):
        et = et[1:]
    if (
        len(et) >= 4
        and et[0] == ("IDENT", "new")
        and et[1] == ("PUNCT", "(")
        and find_matching_delim(et, 1, "(", ")") == len(et) - 1
        and "new" not in shadowed_locals
    ):
        nt = strip_edge_semis(et[2:-1])
        if (
            len(nt) in (1, 3)
            and nt[0][0] == "IDENT"
            and nt[0][1] not in shadowed_locals
        ):
            return is_aws_config_type_toks(
                nt, cur_pkg, fctx, pkg_all_declared, aws_config_aliases
            )
    if et and et[-1] == ("PUNCT", "}"):
        ob = find_matching_open_delim(et, len(et) - 1, "{", "}")
        if ob > 0:
            ct = strip_edge_semis(et[:ob])
            if (
                len(ct) == 3
                and ct[0][0] == "IDENT"
                and ct[0][1] not in shadowed_locals
            ):
                return is_aws_config_type_toks(
                    ct, cur_pkg, fctx, pkg_all_declared, aws_config_aliases
                )
            if len(ct) == 1 and ct[0][0] == "IDENT" and ct[0][1] not in shadowed_locals:
                return is_aws_config_type_toks(
                    ct, cur_pkg, fctx, pkg_all_declared, aws_config_aliases
                )
    return False


def extract_aws_config_comp_lit_region(
    expr_toks: list[tuple[str, str]],
    cur_pkg: str,
    fctx: FileImportCtx,
    pkg_all_declared: dict[str, set[str]],
    aws_config_aliases: set[tuple[str, str]],
    shadowed_locals: set[str],
) -> tuple[bool, list[tuple[str, str]] | None, list[list[tuple[str, str]]]]:
    if not is_aws_config_comp_lit(
        expr_toks, cur_pkg, fctx, pkg_all_declared, aws_config_aliases, shadowed_locals
    ):
        return False, None, []
    et = unwrap_outer_parens(strip_edge_semis(expr_toks))
    if et and et[0] == ("PUNCT", "&"):
        et = unwrap_outer_parens(strip_edge_semis(et[1:]))
    if not et or et[-1] != ("PUNCT", "}"):
        return True, None, []
    ob = find_matching_open_delim(et, len(et) - 1, "{", "}")
    if ob <= 0:
        return True, None, []
    reg_val: list[tuple[str, str]] | None = None
    other_vals: list[list[tuple[str, str]]] = []
    pos_idx = 0
    for elem in split_top_level(et[ob + 1 : -1], ("PUNCT", ",")):
        ec = strip_edge_semis(elem)
        if not ec:
            continue
        kv = split_top_level(ec, ("PUNCT", ":"))
        if len(kv) == 2:
            k_toks = strip_edge_semis(kv[0])
            v_toks = strip_edge_semis(kv[1])
            if k_toks == [("IDENT", "Region")]:
                reg_val = v_toks
            elif v_toks:
                other_vals.append(v_toks)
        else:
            if pos_idx == 0:
                reg_val = ec
            else:
                other_vals.append(ec)
            pos_idx += 1
    return True, reg_val, other_vals


def is_s3_named_sdk_type_toks(
    type_toks: list[tuple[str, str]],
    allowed_names: frozenset[str],
    cur_pkg: str,
    fctx: FileImportCtx,
    pkg_all_declared: dict[str, set[str]],
    shadowed_locals: set[str] | None = None,
) -> bool:
    tt = unwrap_outer_parens(strip_edge_semis(type_toks))
    while tt and tt[0] == ("PUNCT", "*"):
        tt = unwrap_outer_parens(strip_edge_semis(tt[1:]))
    if (
        len(tt) == 3
        and tt[0][0] == "IDENT"
        and tt[1] == ("PUNCT", ".")
        and tt[2][0] == "IDENT"
        and tt[2][1] in allowed_names
    ):
        return is_aws_pkg_qualifier(
            tt[0][1], cur_pkg, fctx, pkg_all_declared, shadowed_locals or set()
        )
    return False


def is_smithy_generic_api_error_lit(
    ctype_toks: list[tuple[str, str]],
    cur_pkg: str,
    fctx: FileImportCtx,
    pkg_all_declared: dict[str, set[str]],
    shadowed_locals: set[str] | None = None,
) -> bool:
    return is_s3_named_sdk_type_toks(
        ctype_toks,
        frozenset({"GenericAPIError"}),
        cur_pkg,
        fctx,
        pkg_all_declared,
        shadowed_locals,
    )


def collect_declared_types_in_tokens(
    toks: list[tuple[str, str]],
    cur_pkg: str,
    fctx: FileImportCtx,
    declared_types: set[tuple[str, str]],
) -> set[tuple[str, str]]:
    found: set[tuple[str, str]] = set()
    n = len(toks)
    idx = 0
    while idx < n:
        tk = toks[idx]
        if (
            tk[0] == "IDENT"
            and idx + 2 < n
            and toks[idx + 1] == ("PUNCT", ".")
            and toks[idx + 2][0] == "IDENT"
            and not (idx > 0 and toks[idx - 1] == ("PUNCT", "."))
        ):
            for tpkg in fctx.repo_imports.get(tk[1], ()):
                if (tpkg, toks[idx + 2][1]) in declared_types:
                    found.add((tpkg, toks[idx + 2][1]))
            idx += 3
            continue
        if (
            tk[0] == "IDENT"
            and not (idx > 0 and toks[idx - 1] == ("PUNCT", "."))
            and not (idx + 1 < n and toks[idx + 1] == ("PUNCT", ":"))
        ):
            if (cur_pkg, tk[1]) in declared_types:
                found.add((cur_pkg, tk[1]))
        idx += 1
    return found


def type_tokens_expose_sdk(
    toks: list[tuple[str, str]],
    fctx: FileImportCtx,
    cur_pkg: str,
    leaky_types: dict[str, set[str]],
    pkg_all_declared: dict[str, set[str]],
    bound_type_params: set[str] | None = None,
    local_leaky_types: set[str] | None = None,
) -> bool:
    n = len(toks)
    idx = 0
    bound = set(bound_type_params or ())
    loc_leaky = local_leaky_types or set()
    while idx < n:
        kind, val = toks[idx]
        if (
            kind == "IDENT"
            and val == "struct"
            and idx + 1 < n
            and toks[idx + 1] == ("PUNCT", "{")
        ):
            end_idx = find_matching_brace(toks, idx + 1)
            for is_emb, names, ftype in parse_struct_fields(toks[idx + 2 : end_idx]):
                if is_emb or any(nm[:1].isupper() for nm in names):
                    if type_tokens_expose_sdk(
                        ftype,
                        fctx,
                        cur_pkg,
                        leaky_types,
                        pkg_all_declared,
                        bound,
                        loc_leaky,
                    ):
                        return True
            idx = end_idx + 1
            continue
        if (
            kind == "IDENT"
            and val == "interface"
            and idx + 1 < n
            and toks[idx + 1] == ("PUNCT", "{")
        ):
            end_idx = find_matching_brace(toks, idx + 1)
            for spec in split_top_level(toks[idx + 2 : end_idx], ("PUNCT", ";")):
                spec = strip_edge_semis(spec)
                if not spec:
                    continue
                is_method = False
                p_idx = 1
                if len(spec) >= 2 and spec[0][0] == "IDENT":
                    if spec[1] == ("PUNCT", "("):
                        is_method = True
                    elif spec[1] == ("PUNCT", "["):
                        cb = find_matching_delim(spec, 1, "[", "]")
                        if cb + 1 < len(spec) and spec[cb + 1] == ("PUNCT", "("):
                            is_method = True
                            p_idx = cb + 1
                if is_method:
                    local_bound = set(bound)
                    if p_idx > 1:
                        tp_types, tp_slots = extract_paren_param_slots(
                            spec[2 : p_idx - 1], always_named=True
                        )
                        local_bound.update(nm for nm, _ in tp_slots if nm)
                        if type_tokens_expose_sdk(
                            tp_types,
                            fctx,
                            cur_pkg,
                            leaky_types,
                            pkg_all_declared,
                            local_bound,
                            loc_leaky,
                        ):
                            return True
                    cp = find_matching_delim(spec, p_idx, "(", ")")
                    ptypes, _ = extract_paren_param_slots(spec[p_idx + 1 : cp])
                    rtypes, _ = extract_result_slots(spec[cp + 1 :])
                    if type_tokens_expose_sdk(
                        ptypes + [("PUNCT", ";")] + rtypes,
                        fctx,
                        cur_pkg,
                        leaky_types,
                        pkg_all_declared,
                        local_bound,
                        loc_leaky,
                    ):
                        return True
                else:
                    if type_tokens_expose_sdk(
                        spec,
                        fctx,
                        cur_pkg,
                        leaky_types,
                        pkg_all_declared,
                        bound,
                        loc_leaky,
                    ):
                        return True
            idx = end_idx + 1
            continue
        if kind == "IDENT" and val == "func":
            ft_toks, next_idx = consume_one_type(toks, idx)
            j = 1
            local_bound = set(bound)
            if j < len(ft_toks) and ft_toks[j] == ("PUNCT", "["):
                cb = find_matching_delim(ft_toks, j, "[", "]")
                tp_types, tp_slots = extract_paren_param_slots(
                    ft_toks[j + 1 : cb], always_named=True
                )
                local_bound.update(nm for nm, _ in tp_slots if nm)
                if type_tokens_expose_sdk(
                    tp_types,
                    fctx,
                    cur_pkg,
                    leaky_types,
                    pkg_all_declared,
                    local_bound,
                    loc_leaky,
                ):
                    return True
                j = cb + 1
            if j < len(ft_toks) and ft_toks[j] == ("PUNCT", "("):
                cp = find_matching_delim(ft_toks, j, "(", ")")
                ptypes, _ = extract_paren_param_slots(ft_toks[j + 1 : cp])
                rtypes, _ = extract_result_slots(ft_toks[cp + 1 :])
                if type_tokens_expose_sdk(
                    ptypes + [("PUNCT", ";")] + rtypes,
                    fctx,
                    cur_pkg,
                    leaky_types,
                    pkg_all_declared,
                    local_bound,
                    loc_leaky,
                ):
                    return True
            idx = next_idx
            continue
        if (
            kind == "IDENT"
            and idx + 2 < n
            and toks[idx + 1] == ("PUNCT", ".")
            and toks[idx + 2][0] == "IDENT"
        ):
            sym = toks[idx + 2][1]
            if is_aws_pkg_qualifier(val, cur_pkg, fctx, pkg_all_declared, bound):
                return True
            targets = fctx.repo_imports.get(val, set())
            if any(sym in leaky_types.get(tpkg, ()) for tpkg in targets):
                return True
            idx += 3
            continue
        if kind == "IDENT" and not (idx > 0 and toks[idx - 1] == ("PUNCT", ".")):
            if val in bound:
                idx += 1
                continue
            if val in loc_leaky or val in leaky_types.get(cur_pkg, ()):
                return True
        idx += 1
    return False


def func_type_parts_expose_sdk(
    ftype: list[tuple[str, str]],
    fctx: FileImportCtx,
    cur_pkg: str,
    leaky_types: dict[str, set[str]],
    pkg_all_declared: dict[str, set[str]],
) -> tuple[bool, bool]:
    ft = strip_edge_semis(ftype)
    if not ft or ft[0] != ("IDENT", "func"):
        return False, False
    j = 1
    local_bound: set[str] = set()
    tp_leaks = False
    if j < len(ft) and ft[j] == ("PUNCT", "["):
        cb = find_matching_delim(ft, j, "[", "]")
        tp_types, tp_slots = extract_paren_param_slots(ft[j + 1 : cb], always_named=True)
        local_bound.update(nm for nm, _ in tp_slots if nm)
        tp_leaks = type_tokens_expose_sdk(
            tp_types, fctx, cur_pkg, leaky_types, pkg_all_declared, local_bound
        )
        j = cb + 1
    if j < len(ft) and ft[j] == ("PUNCT", "("):
        cp = find_matching_delim(ft, j, "(", ")")
        ptypes, _ = extract_paren_param_slots(ft[j + 1 : cp])
        rtypes, _ = extract_result_slots(ft[cp + 1 :])
        pleak = tp_leaks or type_tokens_expose_sdk(
            ptypes, fctx, cur_pkg, leaky_types, pkg_all_declared, local_bound
        )
        rleak = type_tokens_expose_sdk(
            rtypes, fctx, cur_pkg, leaky_types, pkg_all_declared, local_bound
        )
        return pleak, rleak
    return tp_leaks, False


def extract_primary_before_dot(
    toks: list[tuple[str, str]], dot_idx: int
) -> list[tuple[str, str]]:
    pos = dot_idx
    while pos > 0:
        prev = toks[pos - 1]
        if prev == ("PUNCT", ")"):
            pos = find_matching_open_delim(toks, pos - 1, "(", ")")
            if pos > 0 and toks[pos - 1] == ("PUNCT", "."):
                pos -= 1
            continue
        if prev == ("PUNCT", "]"):
            pos = find_matching_open_delim(toks, pos - 1, "[", "]")
            continue
        if prev == ("PUNCT", "}"):
            pos = find_matching_open_delim(toks, pos - 1, "{", "}")
            for k_ct in range(pos):
                if toks[k_ct] in (
                    ("PUNCT", "["),
                    ("IDENT", "map"),
                    ("IDENT", "struct"),
                ) or (
                    toks[k_ct][0] == "IDENT"
                    and toks[k_ct][1] not in GO_NON_TYPE_KEYWORDS
                ):
                    _, end_ct = consume_one_type(toks, k_ct)
                    if end_ct == pos:
                        pos = k_ct
                        while pos > 0 and toks[pos - 1] == ("PUNCT", "&"):
                            pos -= 1
                        break
            continue
        if prev[0] == "IDENT" and prev[1] not in GO_NON_TYPE_KEYWORDS:
            pos -= 1
            if pos > 0 and toks[pos - 1] == ("PUNCT", "."):
                pos -= 1
                continue
            while pos > 0 and toks[pos - 1] in (("PUNCT", "&"), ("PUNCT", "*")):
                pos -= 1
            break
        break
    return toks[pos:dot_idx]


def _unwrap_elem_type_toks(ftoks: list[tuple[str, str]], mode: str) -> list[tuple[str, str]]:
    ft = unwrap_outer_parens(strip_edge_semis(ftoks))
    while ft and ft[0] == ("PUNCT", "*"):
        ft = unwrap_outer_parens(strip_edge_semis(ft[1:]))
    if mode == "index":
        if ft and ft[0] == ("PUNCT", "["):
            cb = find_matching_delim(ft, 0, "[", "]")
            return strip_edge_semis(ft[cb + 1 :])
        if len(ft) >= 2 and ft[0] == ("IDENT", "map") and ft[1] == ("PUNCT", "["):
            cb = find_matching_delim(ft, 1, "[", "]")
            return strip_edge_semis(ft[cb + 1 :])
    elif mode == "recv":
        if len(ft) >= 2 and ft[0] == ("PUNCT", "<-") and ft[1] == ("IDENT", "chan"):
            return strip_edge_semis(ft[2:])
        if ft and ft[0] == ("IDENT", "chan"):
            return (
                strip_edge_semis(ft[2:])
                if (len(ft) >= 2 and ft[1] == ("PUNCT", "<-"))
                else strip_edge_semis(ft[1:])
            )
    return []


def _expand_type_body_candidates(
    cands: set[tuple[str, str]],
    declared_types: set[tuple[str, str]],
    type_body_map: dict[
        tuple[str, str], list[tuple[set[str], list[tuple[str, str]], FileImportCtx]]
    ]
    | None,
) -> set[tuple[str, str]]:
    if not type_body_map:
        return set(cands)
    out = set(cands)
    queue = list(cands)
    while queue:
        cur_t = queue.pop(0)
        for _, ref_body, ref_fctx in type_body_map.get(cur_t, ()):
            rb = unwrap_outer_parens(strip_edge_semis(ref_body))
            if not rb:
                continue
            if rb[0] == ("IDENT", "struct") and len(rb) >= 2 and rb[1] == ("PUNCT", "{"):
                eb_r = find_matching_brace(rb, 1)
                for is_emb, _, ftype in parse_struct_fields(rb[2:eb_r]):
                    if is_emb:
                        for er in resolve_named_type_refs(ftype, cur_t[0], ref_fctx) & declared_types:
                            if er not in out:
                                out.add(er)
                                queue.append(er)
            else:
                for ar in resolve_named_type_refs(rb, cur_t[0], ref_fctx) & declared_types:
                    if ar not in out:
                        out.add(ar)
                        queue.append(ar)
    return out


def _lookup_struct_field_type_entries(
    base_types: set[tuple[str, str]],
    field_name: str,
    declared_types: set[tuple[str, str]],
    type_body_map: dict[
        tuple[str, str], list[tuple[set[str], list[tuple[str, str]], FileImportCtx]]
    ]
    | None,
) -> list[tuple[str, list[tuple[str, str]], FileImportCtx]]:
    if not type_body_map:
        return []
    matches: list[tuple[str, list[tuple[str, str]], FileImportCtx]] = []
    for bt in _expand_type_body_candidates(base_types, declared_types, type_body_map):
        for _, ref_body, ref_fctx in type_body_map.get(bt, ()):
            rb = unwrap_outer_parens(strip_edge_semis(ref_body))
            if rb and rb[0] == ("IDENT", "struct") and len(rb) >= 2 and rb[1] == ("PUNCT", "{"):
                eb_s = find_matching_brace(rb, 1)
                for _, fnames, ftype in parse_struct_fields(rb[2:eb_s]):
                    if field_name in fnames:
                        matches.append((bt[0], ftype, ref_fctx))
    return matches


def infer_expr_named_types(
    expr_toks: list[tuple[str, str]],
    cur_pkg: str,
    fctx: FileImportCtx,
    declared_types: set[tuple[str, str]],
    var_known_types: dict[tuple[str, str], set[tuple[str, str]]],
    func_return_types: dict[tuple[str, str | None, str], set[tuple[str, str]]],
    shadowed_locals: dict[str, set[tuple[str, str]]] | None = None,
    type_body_map: dict[
        tuple[str, str], list[tuple[set[str], list[tuple[str, str]], FileImportCtx]]
    ]
    | None = None,
) -> set[tuple[str, str]]:
    et = strip_edge_semis(expr_toks)
    changed = True
    while changed and et:
        changed = False
        if et[0] == ("PUNCT", "(") and find_matching_delim(et, 0, "(", ")") == len(et) - 1:
            et = strip_edge_semis(et[1:-1])
            changed = True
        elif et[0] in (("PUNCT", "&"), ("PUNCT", "*")):
            et = et[1:]
            changed = True
    if not et:
        return set()
    if et[0] == ("PUNCT", "<-") and type_body_map is not None:
        ch_expr = unwrap_outer_parens(strip_edge_semis(et[1:]))
        out_ch: set[tuple[str, str]] = set()
        for ct in _expand_type_body_candidates(
            infer_expr_named_types(
                ch_expr,
                cur_pkg,
                fctx,
                declared_types,
                var_known_types,
                func_return_types,
                shadowed_locals,
                type_body_map,
            ),
            declared_types,
            type_body_map,
        ):
            for _, rbody, rfctx in type_body_map.get(ct, ()):
                elem_t = _unwrap_elem_type_toks(rbody, "recv")
                if elem_t:
                    out_ch |= resolve_named_type_refs(elem_t, ct[0], rfctx) & declared_types
        if len(ch_expr) >= 3 and ch_expr[-2] == ("PUNCT", ".") and ch_expr[-1][0] == "IDENT":
            b_ts = infer_expr_named_types(
                ch_expr[:-2],
                cur_pkg,
                fctx,
                declared_types,
                var_known_types,
                func_return_types,
                shadowed_locals,
                type_body_map,
            )
            for fpkg, ftype, ffctx in _lookup_struct_field_type_entries(
                b_ts, ch_expr[-1][1], declared_types, type_body_map
            ):
                elem_t = _unwrap_elem_type_toks(ftype, "recv")
                if elem_t:
                    out_ch |= resolve_named_type_refs(elem_t, fpkg, ffctx) & declared_types
        return out_ch
    if len(et) == 1 and et[0][0] == "IDENT":
        nm = et[0][1]
        if shadowed_locals is not None and nm in shadowed_locals:
            return set(shadowed_locals[nm])
        if (cur_pkg, nm) in declared_types:
            return {(cur_pkg, nm)}
        return set(var_known_types.get((cur_pkg, nm), ()))
    if len(et) == 3 and et[0][0] == "IDENT" and et[1] == ("PUNCT", ".") and et[2][0] == "IDENT":
        if shadowed_locals is None or et[0][1] not in shadowed_locals:
            out_r: set[tuple[str, str]] = set()
            for tpkg in fctx.repo_imports.get(et[0][1], ()):
                if (tpkg, et[2][1]) in declared_types:
                    out_r.add((tpkg, et[2][1]))
                out_r.update(var_known_types.get((tpkg, et[2][1]), ()))
            if out_r:
                return out_r
    if et[-1] == ("PUNCT", "}"):
        open_b = find_matching_open_delim(et, len(et) - 1, "{", "}")
        if open_b > 0:
            return resolve_named_type_refs(et[:open_b], cur_pkg, fctx)
    if (
        type_body_map is not None
        and et[-1] == ("PUNCT", "]")
        and not is_slice_or_array_type_start(et, 0)
    ):
        ob_idx = find_matching_open_delim(et, len(et) - 1, "[", "]")
        if ob_idx > 0:
            arr_expr = unwrap_outer_parens(strip_edge_semis(et[:ob_idx]))
            out_idx: set[tuple[str, str]] = set()
            for ct in _expand_type_body_candidates(
                infer_expr_named_types(
                    arr_expr,
                    cur_pkg,
                    fctx,
                    declared_types,
                    var_known_types,
                    func_return_types,
                    shadowed_locals,
                    type_body_map,
                ),
                declared_types,
                type_body_map,
            ):
                for _, rbody, rfctx in type_body_map.get(ct, ()):
                    elem_t = _unwrap_elem_type_toks(rbody, "index")
                    if elem_t:
                        out_idx |= resolve_named_type_refs(elem_t, ct[0], rfctx) & declared_types
            if len(arr_expr) >= 3 and arr_expr[-2] == ("PUNCT", ".") and arr_expr[-1][0] == "IDENT":
                b_ts = infer_expr_named_types(
                    arr_expr[:-2],
                    cur_pkg,
                    fctx,
                    declared_types,
                    var_known_types,
                    func_return_types,
                    shadowed_locals,
                    type_body_map,
                )
                for fpkg, ftype, ffctx in _lookup_struct_field_type_entries(
                    b_ts, arr_expr[-1][1], declared_types, type_body_map
                ):
                    elem_t = _unwrap_elem_type_toks(ftype, "index")
                    if elem_t:
                        out_idx |= resolve_named_type_refs(elem_t, fpkg, ffctx) & declared_types
            if out_idx:
                return out_idx
    if et[-1] == ("PUNCT", ")"):
        open_p = find_matching_open_delim(et, len(et) - 1, "(", ")")
        if open_p == 1 and et[0] == ("IDENT", "new"):
            return resolve_named_type_refs(et[2:-1], cur_pkg, fctx)
        callee = strip_generic_instantiation(et[:open_p])
        if len(callee) == 1 and callee[0][0] == "IDENT":
            if shadowed_locals is None or callee[0][1] not in shadowed_locals:
                return set(func_return_types.get((cur_pkg, None, callee[0][1]), ()))
        if (
            len(callee) == 3
            and callee[0][0] == "IDENT"
            and callee[1] == ("PUNCT", ".")
            and callee[2][0] == "IDENT"
            and (shadowed_locals is None or callee[0][1] not in shadowed_locals)
        ):
            targets = fctx.repo_imports.get(callee[0][1], set())
            if targets:
                out_f: set[tuple[str, str]] = set()
                for tpkg in targets:
                    out_f.update(func_return_types.get((tpkg, None, callee[2][1]), ()))
                return out_f
        if len(callee) >= 3 and callee[-2] == ("PUNCT", ".") and callee[-1][0] == "IDENT":
            recv_ts = infer_expr_named_types(
                callee[:-2],
                cur_pkg,
                fctx,
                declared_types,
                var_known_types,
                func_return_types,
                shadowed_locals,
                type_body_map,
            )
            out_m: set[tuple[str, str]] = set()
            for rpkg, rtype in _expand_type_body_candidates(
                recv_ts, declared_types, type_body_map
            ):
                out_m.update(func_return_types.get((rpkg, rtype, callee[-1][1]), ()))
            return out_m
    if (
        type_body_map is not None
        and len(et) >= 3
        and et[-2] == ("PUNCT", ".")
        and et[-1][0] == "IDENT"
    ):
        base_ts = infer_expr_named_types(
            et[:-2],
            cur_pkg,
            fctx,
            declared_types,
            var_known_types,
            func_return_types,
            shadowed_locals,
            type_body_map,
        )
        out_fld: set[tuple[str, str]] = set()
        for fpkg, ftype, ffctx in _lookup_struct_field_type_entries(
            base_ts, et[-1][1], declared_types, type_body_map
        ):
            out_fld |= resolve_named_type_refs(ftype, fpkg, ffctx) & declared_types
        if out_fld:
            return out_fld
    return set()


def is_neutral_aws_config_region_proj(
    recv_toks: list[tuple[str, str]],
    member: str,
    is_call: bool,
    followed_by_dot: bool,
    cur_pkg: str,
    fctx: FileImportCtx,
    pkg_all_declared: dict[str, set[str]],
    aws_config_aliases: set[tuple[str, str]],
    declared_types: set[tuple[str, str]],
    var_known_types: dict[tuple[str, str], set[tuple[str, str]]],
    func_return_types: dict[tuple[str, str | None, str], set[tuple[str, str]]],
    aws_config_fields: dict[tuple[str, str], set[str]],
    pkg_aws_config_vars: set[tuple[str, str]],
    shadowed_locals: dict[str, set[tuple[str, str]]] | None,
    local_aws_config_names: set[str],
    type_body_map: dict[
        tuple[str, str], list[tuple[set[str], list[tuple[str, str]], FileImportCtx]]
    ]
    | None = None,
    tainted_pkg_cfg_region: set[tuple[str, str]] | None = None,
    tainted_field_cfg_region: dict[tuple[str, str], set[str]] | None = None,
) -> bool:
    if member != "Region" or is_call or followed_by_dot:
        return False
    rt = unwrap_outer_parens(strip_edge_semis(recv_toks))
    while rt and rt[0] == ("PUNCT", "*"):
        rt = unwrap_outer_parens(strip_edge_semis(rt[1:]))
    sh_names = set(shadowed_locals.keys()) if shadowed_locals else set()
    if len(rt) == 1 and rt[0][0] == "IDENT":
        nm = rt[0][1]
        if nm in local_aws_config_names:
            return True
        if (
            nm not in sh_names
            and (cur_pkg, nm) in pkg_aws_config_vars
            and (cur_pkg, nm) not in (tainted_pkg_cfg_region or ())
        ):
            return True
    is_lit, reg_val, other_vals = extract_aws_config_comp_lit_region(
        rt, cur_pkg, fctx, pkg_all_declared, aws_config_aliases, sh_names
    )
    if is_lit and not other_vals:
        if reg_val is None:
            return True
        rv_u = unwrap_outer_parens(reg_val)
        if len(rv_u) == 1 and rv_u[0][0] == "STRING":
            return True
    if len(rt) >= 3 and rt[-2] == ("PUNCT", ".") and rt[-1][0] == "IDENT":
        fld = rt[-1][1]
        holder_ts = _expand_type_body_candidates(
            infer_expr_named_types(
                rt[:-2],
                cur_pkg,
                fctx,
                declared_types,
                var_known_types,
                func_return_types,
                shadowed_locals,
                type_body_map,
            ),
            declared_types,
            type_body_map,
        )
        if (
            holder_ts
            and all(fld in aws_config_fields.get(ht, ()) for ht in holder_ts)
            and not any(
                fld in (tainted_field_cfg_region or {}).get(ht, ()) for ht in holder_ts
            )
        ):
            return True
    return False


def expr_tokens_expose_sdk(
    toks: list[tuple[str, str]],
    fctx: FileImportCtx,
    cur_pkg: str,
    leaky_types: dict[str, set[str]],
    leaky_vals: dict[str, set[str]],
    leaky_func_vals: dict[str, set[str]],
    pkg_all_declared: dict[str, set[str]],
    aws_config_aliases: set[tuple[str, str]],
    declared_types: set[tuple[str, str]],
    var_known_types: dict[tuple[str, str], set[tuple[str, str]]],
    func_return_types: dict[tuple[str, str | None, str], set[tuple[str, str]]],
    type_leaky_val_members: dict[tuple[str, str], set[str]],
    type_leaky_fn_members: dict[tuple[str, str], set[str]],
    all_leaky_val_members: set[str],
    all_leaky_fn_members: set[str],
    aws_config_fields: dict[tuple[str, str], set[str]],
    pkg_aws_config_vars: set[tuple[str, str]],
    shadowed_locals: dict[str, set[tuple[str, str]]] | None = None,
    local_aws_config_names: set[str] | None = None,
    type_body_map: dict[
        tuple[str, str], list[tuple[set[str], list[tuple[str, str]], FileImportCtx]]
    ]
    | None = None,
    tainted_pkg_cfg_region: set[tuple[str, str]] | None = None,
    tainted_field_cfg_region: dict[tuple[str, str], set[str]] | None = None,
) -> bool:
    n = len(toks)
    idx = 0
    sh_names = set(shadowed_locals.keys()) if shadowed_locals else set()
    loc_cfg = local_aws_config_names or set()
    while idx < n:
        kind, val = toks[idx]
        if kind == "IDENT" and val == "func" and idx + 1 < n:
            ft_slice, next_ft = consume_one_type(toks, idx)
            if type_tokens_expose_sdk(
                ft_slice, fctx, cur_pkg, leaky_types, pkg_all_declared
            ):
                return True
            if next_ft < n and toks[next_ft] == ("PUNCT", "{"):
                idx = find_matching_brace(toks, next_ft) + 1
                continue
            idx = next_ft
            continue
        if (
            kind == "IDENT"
            and val in ("struct", "interface")
            and idx + 1 < n
            and toks[idx + 1] == ("PUNCT", "{")
        ):
            end_idx = find_matching_brace(toks, idx + 1)
            if type_tokens_expose_sdk(
                toks[idx : end_idx + 1], fctx, cur_pkg, leaky_types, pkg_all_declared
            ):
                return True
            idx = end_idx + 1
            continue
        if (
            toks[idx] == ("PUNCT", ".")
            and idx + 1 < n
            and toks[idx + 1][0] == "IDENT"
        ):
            member = toks[idx + 1][1]
            is_call = idx + 2 < n and toks[idx + 2] == ("PUNCT", "(")
            followed_by_dot = idx + 2 < n and toks[idx + 2] == ("PUNCT", ".")
            recv_toks = extract_primary_before_dot(toks, idx)
            if is_neutral_aws_config_region_proj(
                recv_toks,
                member,
                is_call,
                followed_by_dot,
                cur_pkg,
                fctx,
                pkg_all_declared,
                aws_config_aliases,
                declared_types,
                var_known_types,
                func_return_types,
                aws_config_fields,
                pkg_aws_config_vars,
                shadowed_locals,
                loc_cfg,
                type_body_map,
                tainted_pkg_cfg_region,
                tainted_field_cfg_region,
            ):
                idx += 2
                continue
            if (
                followed_by_dot
                and idx + 3 < n
                and toks[idx + 3] == ("IDENT", "Region")
                and not (idx + 4 < n and toks[idx + 4] in (("PUNCT", "("), ("PUNCT", ".")))
                and is_neutral_aws_config_region_proj(
                    toks[idx - len(recv_toks) : idx + 2],
                    "Region",
                    False,
                    False,
                    cur_pkg,
                    fctx,
                    pkg_all_declared,
                    aws_config_aliases,
                    declared_types,
                    var_known_types,
                    func_return_types,
                    aws_config_fields,
                    pkg_aws_config_vars,
                    shadowed_locals,
                    loc_cfg,
                    type_body_map,
                    tainted_pkg_cfg_region,
                    tainted_field_cfg_region,
                )
            ):
                idx += 2
                continue

            if len(recv_toks) == 1 and recv_toks[0][0] == "IDENT":
                rname = recv_toks[0][1]
                if is_aws_pkg_qualifier(
                    rname, cur_pkg, fctx, pkg_all_declared, sh_names
                ):
                    if is_call and member in AWS_SCALAR_PTR_HELPERS:
                        idx += 2
                        continue
                    return True
                if rname not in sh_names and rname not in pkg_all_declared.get(cur_pkg, ()):
                    targets = fctx.repo_imports.get(rname, set())
                    if targets:
                        for target in targets:
                            if member in leaky_types.get(
                                target, ()
                            ) or member in leaky_vals.get(target, ()):
                                return True
                            if not is_call and member in leaky_func_vals.get(target, ()):
                                return True
                        idx += 2
                        continue
                    if rname in fctx.std_bindings:
                        idx += 2
                        continue
                if rname not in sh_names and (
                    rname in leaky_types.get(cur_pkg, ())
                    or rname in leaky_vals.get(cur_pkg, ())
                ):
                    return True
            recv_named_set = _expand_type_body_candidates(
                infer_expr_named_types(
                    recv_toks,
                    cur_pkg,
                    fctx,
                    declared_types,
                    var_known_types,
                    func_return_types,
                    shadowed_locals,
                    type_body_map,
                ),
                declared_types,
                type_body_map,
            )
            if recv_named_set:
                for recv_named in recv_named_set:
                    if member in type_leaky_val_members.get(recv_named, ()):
                        return True
                    if not is_call and member in type_leaky_fn_members.get(recv_named, ()):
                        return True
            else:
                if member in all_leaky_val_members:
                    return True
                if not is_call and member in all_leaky_fn_members:
                    return True
            idx += 2
            continue
        if kind == "IDENT" and not (idx > 0 and toks[idx - 1] == ("PUNCT", ".")):
            if idx + 1 < n and toks[idx + 1] == ("PUNCT", ":"):
                idx += 1
                continue
            if (
                idx + 2 < n
                and toks[idx + 1] == ("PUNCT", ".")
                and toks[idx + 2] == ("IDENT", "Region")
                and not (idx + 3 < n and toks[idx + 3] in (("PUNCT", "("), ("PUNCT", ".")))
                and is_neutral_aws_config_region_proj(
                    [toks[idx]],
                    "Region",
                    False,
                    False,
                    cur_pkg,
                    fctx,
                    pkg_all_declared,
                    aws_config_aliases,
                    declared_types,
                    var_known_types,
                    func_return_types,
                    aws_config_fields,
                    pkg_aws_config_vars,
                    shadowed_locals,
                    loc_cfg,
                    type_body_map,
                    tainted_pkg_cfg_region,
                    tainted_field_cfg_region,
                )
            ):
                idx += 1
                continue
            if (
                idx + 3 < n
                and toks[idx + 1] == ("PUNCT", ".")
                and toks[idx + 2][0] == "IDENT"
                and toks[idx + 2][1] in AWS_SCALAR_PTR_HELPERS
                and toks[idx + 3] == ("PUNCT", "(")
                and is_aws_pkg_qualifier(
                    val, cur_pkg, fctx, pkg_all_declared, sh_names
                )
            ):
                idx += 3
                continue
            if val in sh_names:
                idx += 1
                continue
            if val in fctx.aws_aliases and val not in pkg_all_declared.get(cur_pkg, ()):
                return True
            is_call = idx + 1 < n and toks[idx + 1] in (("PUNCT", "("), ("PUNCT", "["))
            if val in leaky_types.get(cur_pkg, ()) or val in leaky_vals.get(cur_pkg, ()):
                return True
            if not is_call and val in leaky_func_vals.get(cur_pkg, ()):
                return True
        idx += 1
    return False


def consume_until_top_semi(
    tokens: list[tuple[str, str]], start: int, stop_close_paren: bool = False
) -> tuple[list[tuple[str, str]], int]:
    out: list[tuple[str, str]] = []
    i = start
    n = len(tokens)
    brace = paren = bracket = 0
    while i < n:
        tok = tokens[i]
        if brace == 0 and paren == 0 and bracket == 0:
            if tok == ("PUNCT", ";"):
                return out, i + 1
            if stop_close_paren and tok == ("PUNCT", ")"):
                return out, i
        if tok == ("PUNCT", "{"):
            brace += 1
        elif tok == ("PUNCT", "}"):
            brace = max(0, brace - 1)
        elif tok == ("PUNCT", "("):
            paren += 1
        elif tok == ("PUNCT", ")"):
            paren = max(0, paren - 1)
        elif tok == ("PUNCT", "["):
            bracket += 1
        elif tok == ("PUNCT", "]"):
            bracket = max(0, bracket - 1)
        out.append(tok)
        i += 1
    return out, i


def type_is_func_type(
    tt: list[tuple[str, str]],
    cur_pkg: str,
    fctx: FileImportCtx,
    type_body_map: dict[
        tuple[str, str], list[tuple[set[str], list[tuple[str, str]], FileImportCtx]]
    ]
    | None = None,
    local_types: dict[str, list[tuple[set[str], list[tuple[str, str]]]]] | None = None,
    visited: set[tuple[str, str]] | None = None,
) -> bool:
    s = unwrap_outer_parens(tt)
    if not s:
        return False
    if s[0] == ("IDENT", "func"):
        return True
    seen = set(visited or ())
    if (
        local_types
        and s[0][0] == "IDENT"
        and (len(s) == 1 or (s[1] == ("PUNCT", "[") and find_matching_delim(s, 1, "[", "]") == len(s) - 1))
        and s[0][1] in local_types
    ):
        lref = ("#loc", s[0][1])
        if lref not in seen:
            for _, lbody in local_types[s[0][1]]:
                if type_is_func_type(
                    lbody, cur_pkg, fctx, type_body_map, local_types, seen | {lref}
                ):
                    return True
        return False
    if type_body_map is not None:
        for ref in resolve_named_type_refs(s, cur_pkg, fctx):
            if ref in seen:
                continue
            for _, rbody, rfctx in type_body_map.get(ref, ()):
                if type_is_func_type(
                    rbody, ref[0], rfctx, type_body_map, None, seen | {ref}
                ):
                    return True
    return False


def func_param_can_receive_sdk(
    tt: list[tuple[str, str]],
    cur_pkg: str,
    fctx: FileImportCtx,
    iface_or_err_types: set[tuple[str, str]],
    type_body_map: dict[
        tuple[str, str], list[tuple[set[str], list[tuple[str, str]], FileImportCtx]]
    ],
    bound_type_params: set[str] | None = None,
    types_with_exported_getter: set[tuple[str, str]] | None = None,
    local_types: dict[str, list[tuple[set[str], list[tuple[str, str]]]]] | None = None,
    visited: set[tuple[str, str]] | None = None,
) -> bool:
    s = unwrap_outer_parens(tt)
    if not s:
        return False
    if s[0] == ("IDENT", "func"):
        j = 1
        local_tp = set(bound_type_params or ())
        if j < len(s) and s[j] == ("PUNCT", "["):
            cb = find_matching_delim(s, j, "[", "]")
            _, tp_slots = extract_paren_param_slots(s[j + 1 : cb], always_named=True)
            local_tp.update(nm for nm, _ in tp_slots if nm)
            j = cb + 1
        if j < len(s) and s[j] == ("PUNCT", "("):
            cp = find_matching_delim(s, j, "(", ")")
            _, pslots = extract_paren_param_slots(s[j + 1 : cp])
            return any(
                type_can_carry_text_or_sdk(
                    pt,
                    cur_pkg,
                    fctx,
                    iface_or_err_types,
                    type_body_map,
                    include_private_fields=True,
                    bound_type_params=local_tp,
                    types_with_exported_getter=types_with_exported_getter,
                    local_types=local_types,
                    visited=visited,
                )
                for _, pt in pslots
            )
        return False
    seen = set(visited or ())
    if (
        local_types
        and s[0][0] == "IDENT"
        and (len(s) == 1 or (s[1] == ("PUNCT", "[") and find_matching_delim(s, 1, "[", "]") == len(s) - 1))
        and s[0][1] in local_types
    ):
        lref = ("#loc", s[0][1])
        if lref not in seen:
            for ltps, lbody in local_types[s[0][1]]:
                if func_param_can_receive_sdk(
                    lbody,
                    cur_pkg,
                    fctx,
                    iface_or_err_types,
                    type_body_map,
                    set(ltps),
                    types_with_exported_getter,
                    local_types,
                    seen | {lref},
                ):
                    return True
        return False
    for ref in resolve_named_type_refs(s, cur_pkg, fctx):
        if ref in seen:
            continue
        for ref_tps, rbody, rfctx in type_body_map.get(ref, ()):
            if func_param_can_receive_sdk(
                rbody,
                ref[0],
                rfctx,
                iface_or_err_types,
                type_body_map,
                set(ref_tps),
                types_with_exported_getter,
                None,
                seen | {ref},
            ):
                return True
    return False


def type_is_mutable_or_cb(
    tt: list[tuple[str, str]],
    cur_pkg: str = "",
    fctx: FileImportCtx | None = None,
    type_body_map: dict[
        tuple[str, str], list[tuple[set[str], list[tuple[str, str]], FileImportCtx]]
    ]
    | None = None,
    local_types: dict[str, list[tuple[set[str], list[tuple[str, str]]]]] | None = None,
    visited: set[tuple[str, str]] | None = None,
) -> bool:
    s = unwrap_outer_parens(tt)
    if not s:
        return False
    if s[0] in (
        ("PUNCT", "*"),
        ("PUNCT", "["),
        ("PUNCT", "<-"),
        ("PUNCT", "..."),
        ("IDENT", "map"),
        ("IDENT", "chan"),
        ("IDENT", "func"),
        ("IDENT", "interface"),
    ):
        return True
    if s[0] == ("IDENT", "struct") and len(s) >= 2 and s[1] == ("PUNCT", "{"):
        eb = find_matching_brace(s, 1)
        return any(
            type_is_mutable_or_cb(
                ftype, cur_pkg, fctx, type_body_map, local_types, visited
            )
            for _, _, ftype in parse_struct_fields(s[2:eb])
        )
    seen = set(visited or ())
    if (
        local_types
        and s[0][0] == "IDENT"
        and (len(s) == 1 or (s[1] == ("PUNCT", "[") and find_matching_delim(s, 1, "[", "]") == len(s) - 1))
        and s[0][1] in local_types
    ):
        lref = ("#loc", s[0][1])
        if lref not in seen:
            for _, lbody in local_types[s[0][1]]:
                if type_is_mutable_or_cb(
                    lbody, cur_pkg, fctx, type_body_map, local_types, seen | {lref}
                ):
                    return True
        return False
    if type_body_map is not None and fctx is not None:
        for ref in resolve_named_type_refs(s, cur_pkg, fctx):
            if ref in seen:
                continue
            for _, rbody, rfctx in type_body_map.get(ref, ()):
                if type_is_mutable_or_cb(
                    rbody, ref[0], rfctx, type_body_map, None, seen | {ref}
                ):
                    return True
    if (
        len(s) >= 3
        and s[0][0] == "IDENT"
        and s[1] == ("PUNCT", ".")
        and s[2][0] == "IDENT"
        and (fctx is None or s[0][1] not in fctx.repo_imports)
    ):
        return True
    return False


def type_can_carry_dynamic_sdk(
    slot_type_toks: list[tuple[str, str]],
    cur_pkg: str,
    fctx: FileImportCtx,
    iface_or_err_types: set[tuple[str, str]],
    type_body_map: dict[
        tuple[str, str], list[tuple[set[str], list[tuple[str, str]], FileImportCtx]]
    ],
    include_private_fields: bool = False,
    bound_type_params: set[str] | None = None,
    types_with_exported_getter: set[tuple[str, str]] | None = None,
    local_types: dict[str, list[tuple[set[str], list[tuple[str, str]]]]] | None = None,
    visited: set[tuple[str, str]] | None = None,
) -> bool:
    tt = unwrap_outer_parens(slot_type_toks)
    if not tt:
        return False
    if tt[0] == ("PUNCT", "..."):
        tt = [("PUNCT", "["), ("PUNCT", "]"), *tt[1:]]
        if len(tt) <= 2:
            return False
    if (
        len(tt) == 1
        and tt[0][0] == "IDENT"
        and tt[0][1] in ("error", "any")
        and tt[0][1] not in (local_types or ())
        and tt[0][1] not in fctx.pkg_types
    ):
        return True
    if (
        bound_type_params
        and len(tt) == 1
        and tt[0][0] == "IDENT"
        and tt[0][1] in bound_type_params
    ):
        return True
    if tt[0] == ("PUNCT", "*"):
        return type_can_carry_dynamic_sdk(
            tt[1:],
            cur_pkg,
            fctx,
            iface_or_err_types,
            type_body_map,
            include_private_fields,
            bound_type_params,
            types_with_exported_getter,
            local_types,
            visited,
        )
    if tt[0] == ("PUNCT", "["):
        cb = find_matching_delim(tt, 0, "[", "]")
        return type_can_carry_dynamic_sdk(
            tt[cb + 1 :],
            cur_pkg,
            fctx,
            iface_or_err_types,
            type_body_map,
            include_private_fields,
            bound_type_params,
            types_with_exported_getter,
            local_types,
            visited,
        )
    if tt[0] == ("IDENT", "map") and len(tt) >= 2 and tt[1] == ("PUNCT", "["):
        cb = find_matching_delim(tt, 1, "[", "]")
        return type_can_carry_dynamic_sdk(
            tt[2:cb],
            cur_pkg,
            fctx,
            iface_or_err_types,
            type_body_map,
            include_private_fields,
            bound_type_params,
            types_with_exported_getter,
            local_types,
            visited,
        ) or type_can_carry_dynamic_sdk(
            tt[cb + 1 :],
            cur_pkg,
            fctx,
            iface_or_err_types,
            type_body_map,
            include_private_fields,
            bound_type_params,
            types_with_exported_getter,
            local_types,
            visited,
        )
    if tt[0] == ("PUNCT", "<-") and len(tt) >= 2 and tt[1] == ("IDENT", "chan"):
        return type_can_carry_dynamic_sdk(
            tt[2:],
            cur_pkg,
            fctx,
            iface_or_err_types,
            type_body_map,
            include_private_fields,
            bound_type_params,
            types_with_exported_getter,
            local_types,
            visited,
        )
    if tt[0] == ("IDENT", "chan"):
        rest_c = tt[2:] if (len(tt) >= 2 and tt[1] == ("PUNCT", "<-")) else tt[1:]
        return type_can_carry_dynamic_sdk(
            rest_c,
            cur_pkg,
            fctx,
            iface_or_err_types,
            type_body_map,
            include_private_fields,
            bound_type_params,
            types_with_exported_getter,
            local_types,
            visited,
        )
    if tt[0] == ("IDENT", "interface"):
        return True
    if tt[0] == ("IDENT", "func"):
        j = 1
        local_tp = set(bound_type_params or ())
        if j < len(tt) and tt[j] == ("PUNCT", "["):
            cb = find_matching_delim(tt, j, "[", "]")
            _, tp_slots = extract_paren_param_slots(tt[j + 1 : cb], always_named=True)
            local_tp.update(nm for nm, _ in tp_slots if nm)
            j = cb + 1
        if j < len(tt) and tt[j] == ("PUNCT", "("):
            cp = find_matching_delim(tt, j, "(", ")")
            _, pslots = extract_paren_param_slots(tt[j + 1 : cp])
            _, rslots = extract_result_slots(tt[cp + 1 :])
            if any(
                type_can_carry_dynamic_sdk(
                    rt,
                    cur_pkg,
                    fctx,
                    iface_or_err_types,
                    type_body_map,
                    include_private_fields,
                    local_tp,
                    types_with_exported_getter,
                    local_types,
                    visited,
                )
                for _, rt in rslots
            ):
                return True
            if any(
                type_is_mutable_or_cb(
                    pt, cur_pkg, fctx, type_body_map, local_types, visited
                )
                and type_can_carry_dynamic_sdk(
                    pt,
                    cur_pkg,
                    fctx,
                    iface_or_err_types,
                    type_body_map,
                    include_private_fields,
                    local_tp,
                    types_with_exported_getter,
                    local_types,
                    visited,
                )
                for _, pt in pslots
            ):
                return True
        return False
    if tt[0] == ("IDENT", "struct") and len(tt) >= 2 and tt[1] == ("PUNCT", "{"):
        eb = find_matching_brace(tt, 1)
        for is_emb, fnames, ftype in parse_struct_fields(tt[2:eb]):
            if (
                not is_emb
                and fnames
                and all(nm[:1].islower() for nm in fnames)
                and is_s3_named_sdk_type_toks(
                    ftype, frozenset({"Client"}), cur_pkg, fctx, {}
                )
            ):
                continue
            if include_private_fields or is_emb or any(
                nm[:1].isupper() for nm in fnames
            ):
                if type_can_carry_dynamic_sdk(
                    ftype,
                    cur_pkg,
                    fctx,
                    iface_or_err_types,
                    type_body_map,
                    include_private_fields,
                    bound_type_params,
                    types_with_exported_getter,
                    local_types,
                    visited,
                ):
                    return True
        return False

    inst_args = extract_instantiated_type_args(tt)
    any_arg_carries = any(
        type_can_carry_dynamic_sdk(
            ia,
            cur_pkg,
            fctx,
            iface_or_err_types,
            type_body_map,
            include_private_fields,
            bound_type_params,
            types_with_exported_getter,
            local_types,
            visited,
        )
        for ia in inst_args
    )

    seen = set(visited or ())
    if (
        local_types
        and tt[0][0] == "IDENT"
        and (
            len(tt) == 1
            or (
                tt[1] == ("PUNCT", "[")
                and find_matching_delim(tt, 1, "[", "]") == len(tt) - 1
            )
        )
        and tt[0][1] in local_types
    ):
        lref = ("#loc", tt[0][1])
        if lref not in seen:
            for ltps, lbody in local_types[tt[0][1]]:
                sub_tp_l = (
                    set(ltps)
                    if (inst_args and any_arg_carries)
                    else (set(ltps) & set(bound_type_params or ()) if not inst_args else set())
                )
                if type_can_carry_dynamic_sdk(
                    lbody,
                    cur_pkg,
                    fctx,
                    iface_or_err_types,
                    type_body_map,
                    include_private_fields,
                    sub_tp_l,
                    types_with_exported_getter,
                    local_types,
                    seen | {lref},
                ):
                    return True
        return False

    getter_types = types_with_exported_getter or set()
    named_refs = resolve_named_type_refs(tt, cur_pkg, fctx)
    if (
        not named_refs
        and len(tt) >= 3
        and tt[0][0] == "IDENT"
        and tt[1] == ("PUNCT", ".")
        and tt[2][0] == "IDENT"
        and tt[0][1] not in fctx.repo_imports
        and (
            len(tt) == 3
            or (
                tt[3] == ("PUNCT", "[")
                and find_matching_delim(tt, 3, "[", "]") == len(tt) - 1
            )
        )
    ):
        return True
    for ref in named_refs:
        if ref in iface_or_err_types:
            return True
        if ref in seen:
            continue
        next_seen = seen | {ref}
        inc_priv = include_private_fields or (ref in getter_types)
        for ref_tps, ref_body, ref_fctx in type_body_map.get(ref, ()):
            sub_tp = (
                set(ref_tps)
                if (inst_args and any_arg_carries)
                else (set(ref_tps) & set(bound_type_params or ()) if not inst_args else set())
            )
            if type_can_carry_dynamic_sdk(
                ref_body,
                ref[0],
                ref_fctx,
                iface_or_err_types,
                type_body_map,
                inc_priv,
                sub_tp,
                types_with_exported_getter,
                None,
                next_seen,
            ):
                return True
    return False


def type_tokens_may_be_interface(
    type_toks: list[tuple[str, str]],
    cur_pkg: str,
    fctx: FileImportCtx,
    iface_or_err_types: set[tuple[str, str]],
    type_body_map: dict[
        tuple[str, str], list[tuple[set[str], list[tuple[str, str]], FileImportCtx]]
    ],
    local_types: dict[str, list[tuple[set[str], list[tuple[str, str]]]]] | None = None,
    visited: set[tuple[str, str]] | None = None,
) -> bool:
    tt = unwrap_outer_parens(strip_edge_semis(type_toks))
    if not tt:
        return False
    if tt[0] == ("IDENT", "interface"):
        return True
    if (
        len(tt) == 1
        and tt[0][0] == "IDENT"
        and tt[0][1] in ("any", "error")
        and tt[0][1] not in (local_types or ())
        and tt[0][1] not in fctx.pkg_types
    ):
        return True
    seen = set(visited or ())
    if local_types and len(tt) == 1 and tt[0][0] == "IDENT" and tt[0][1] in local_types:
        lref = ("#loc", tt[0][1])
        if lref not in seen:
            for _, lbody in local_types[tt[0][1]]:
                if type_tokens_may_be_interface(
                    lbody,
                    cur_pkg,
                    fctx,
                    iface_or_err_types,
                    type_body_map,
                    local_types,
                    seen | {lref},
                ):
                    return True
    for ref in resolve_named_type_refs(tt, cur_pkg, fctx):
        if ref in iface_or_err_types:
            return True
        if ref in seen:
            continue
        for _, ref_body, ref_fctx in type_body_map.get(ref, ()):
            if type_tokens_may_be_interface(
                ref_body,
                ref[0],
                ref_fctx,
                iface_or_err_types,
                type_body_map,
                None,
                seen | {ref},
            ):
                return True
    return False


def type_resolves_to_byte_or_rune(
    type_toks: list[tuple[str, str]],
    cur_pkg: str,
    fctx: FileImportCtx,
    type_body_map: dict[
        tuple[str, str], list[tuple[set[str], list[tuple[str, str]], FileImportCtx]]
    ],
    local_types: dict[str, list[tuple[set[str], list[tuple[str, str]]]]] | None = None,
    visited: set[tuple[str, str]] | None = None,
) -> bool:
    tt = unwrap_outer_parens(strip_edge_semis(type_toks))
    if not tt:
        return False
    if (
        len(tt) == 1
        and tt[0][0] == "IDENT"
        and tt[0][1] in ("byte", "uint8", "rune", "int32")
        and tt[0][1] not in (local_types or ())
        and tt[0][1] not in fctx.pkg_types
    ):
        return True
    seen = set(visited or ())
    if local_types and len(tt) == 1 and tt[0][0] == "IDENT" and tt[0][1] in local_types:
        lref = ("#loc", tt[0][1])
        if lref not in seen:
            for _, lbody in local_types[tt[0][1]]:
                if type_resolves_to_byte_or_rune(
                    lbody, cur_pkg, fctx, type_body_map, local_types, seen | {lref}
                ):
                    return True
    for ref in resolve_named_type_refs(tt, cur_pkg, fctx):
        if ref in seen:
            continue
        for _, ref_body, ref_fctx in type_body_map.get(ref, ()):
            if type_resolves_to_byte_or_rune(
                ref_body, ref[0], ref_fctx, type_body_map, None, seen | {ref}
            ):
                return True
    return False


def type_can_carry_text_or_sdk(
    type_toks: list[tuple[str, str]],
    cur_pkg: str,
    fctx: FileImportCtx,
    iface_or_err_types: set[tuple[str, str]],
    type_body_map: dict[
        tuple[str, str], list[tuple[set[str], list[tuple[str, str]], FileImportCtx]]
    ],
    include_private_fields: bool = True,
    bound_type_params: set[str] | None = None,
    types_with_exported_getter: set[tuple[str, str]] | None = None,
    local_types: dict[str, list[tuple[set[str], list[tuple[str, str]]]]] | None = None,
    visited: set[tuple[str, str]] | None = None,
) -> bool:
    if type_can_carry_dynamic_sdk(
        type_toks,
        cur_pkg,
        fctx,
        iface_or_err_types,
        type_body_map,
        include_private_fields=include_private_fields,
        bound_type_params=bound_type_params,
        types_with_exported_getter=types_with_exported_getter,
        local_types=local_types,
        visited=visited,
    ):
        return True
    tt = unwrap_outer_parens(strip_edge_semis(type_toks))
    if not tt:
        return False
    if tt[0] == ("PUNCT", "..."):
        tt = [("PUNCT", "["), ("PUNCT", "]"), *tt[1:]]
        if len(tt) <= 2:
            return False
    if len(tt) == 1 and tt[0][0] == "IDENT":
        nm = tt[0][1]
        if bound_type_params and nm in bound_type_params:
            return True
        if nm not in (local_types or ()) and nm not in fctx.pkg_types:
            if nm == "string" or nm in PRIMITIVE_NON_CARRIER_TYPES:
                return True
    if tt[0] == ("PUNCT", "*"):
        return type_can_carry_text_or_sdk(
            tt[1:],
            cur_pkg,
            fctx,
            iface_or_err_types,
            type_body_map,
            include_private_fields,
            bound_type_params,
            types_with_exported_getter,
            local_types,
            visited,
        )
    if tt[0] == ("PUNCT", "["):
        cb = find_matching_delim(tt, 0, "[", "]")
        elem = unwrap_outer_parens(strip_edge_semis(tt[cb + 1 :]))
        if type_resolves_to_byte_or_rune(
            elem, cur_pkg, fctx, type_body_map, local_types, visited
        ):
            return True
        return type_can_carry_text_or_sdk(
            elem,
            cur_pkg,
            fctx,
            iface_or_err_types,
            type_body_map,
            include_private_fields,
            bound_type_params,
            types_with_exported_getter,
            local_types,
            visited,
        )
    if tt[0] == ("IDENT", "map") and len(tt) >= 2 and tt[1] == ("PUNCT", "["):
        cb = find_matching_delim(tt, 1, "[", "]")
        return type_can_carry_text_or_sdk(
            tt[2:cb],
            cur_pkg,
            fctx,
            iface_or_err_types,
            type_body_map,
            include_private_fields,
            bound_type_params,
            types_with_exported_getter,
            local_types,
            visited,
        ) or type_can_carry_text_or_sdk(
            tt[cb + 1 :],
            cur_pkg,
            fctx,
            iface_or_err_types,
            type_body_map,
            include_private_fields,
            bound_type_params,
            types_with_exported_getter,
            local_types,
            visited,
        )
    if tt[0] == ("PUNCT", "<-") and len(tt) >= 2 and tt[1] == ("IDENT", "chan"):
        return type_can_carry_text_or_sdk(
            tt[2:],
            cur_pkg,
            fctx,
            iface_or_err_types,
            type_body_map,
            include_private_fields,
            bound_type_params,
            types_with_exported_getter,
            local_types,
            visited,
        )
    if tt[0] == ("IDENT", "chan"):
        rest_c = tt[2:] if (len(tt) >= 2 and tt[1] == ("PUNCT", "<-")) else tt[1:]
        return type_can_carry_text_or_sdk(
            rest_c,
            cur_pkg,
            fctx,
            iface_or_err_types,
            type_body_map,
            include_private_fields,
            bound_type_params,
            types_with_exported_getter,
            local_types,
            visited,
        )
    if tt[0] == ("IDENT", "func"):
        j = 1
        local_tp = set(bound_type_params or ())
        if j < len(tt) and tt[j] == ("PUNCT", "["):
            cb = find_matching_delim(tt, j, "[", "]")
            _, tp_slots = extract_paren_param_slots(tt[j + 1 : cb], always_named=True)
            local_tp.update(nm for nm, _ in tp_slots if nm)
            j = cb + 1
        if j < len(tt) and tt[j] == ("PUNCT", "("):
            cp = find_matching_delim(tt, j, "(", ")")
            _, pslots = extract_paren_param_slots(tt[j + 1 : cp])
            _, rslots = extract_result_slots(tt[cp + 1 :])
            if any(
                type_can_carry_text_or_sdk(
                    rt,
                    cur_pkg,
                    fctx,
                    iface_or_err_types,
                    type_body_map,
                    include_private_fields,
                    local_tp,
                    types_with_exported_getter,
                    local_types,
                    visited,
                )
                for _, rt in rslots
            ):
                return True
            if any(
                type_is_mutable_or_cb(
                    pt, cur_pkg, fctx, type_body_map, local_types, visited
                )
                and type_can_carry_text_or_sdk(
                    pt,
                    cur_pkg,
                    fctx,
                    iface_or_err_types,
                    type_body_map,
                    True,
                    local_tp,
                    types_with_exported_getter,
                    local_types,
                    visited,
                )
                for _, pt in pslots
            ):
                return True
            if any(
                func_param_can_receive_sdk(
                    pt,
                    cur_pkg,
                    fctx,
                    iface_or_err_types,
                    type_body_map,
                    local_tp,
                    types_with_exported_getter,
                    local_types,
                    visited,
                )
                for _, pt in pslots
            ):
                return True
        return False
    if tt[0] == ("IDENT", "struct") and len(tt) >= 2 and tt[1] == ("PUNCT", "{"):
        eb = find_matching_brace(tt, 1)
        for is_emb, fnames, ftype in parse_struct_fields(tt[2:eb]):
            if (
                not is_emb
                and fnames
                and all(nm[:1].islower() for nm in fnames)
                and is_s3_named_sdk_type_toks(
                    ftype, frozenset({"Client"}), cur_pkg, fctx, {}
                )
            ):
                continue
            if include_private_fields or is_emb or any(
                nm[:1].isupper() for nm in fnames
            ):
                if type_can_carry_text_or_sdk(
                    ftype,
                    cur_pkg,
                    fctx,
                    iface_or_err_types,
                    type_body_map,
                    include_private_fields,
                    bound_type_params,
                    types_with_exported_getter,
                    local_types,
                    visited,
                ):
                    return True
        return False
    inst_args = extract_instantiated_type_args(tt)
    any_arg_text = any(
        type_can_carry_text_or_sdk(
            ia,
            cur_pkg,
            fctx,
            iface_or_err_types,
            type_body_map,
            include_private_fields,
            bound_type_params,
            types_with_exported_getter,
            local_types,
            visited,
        )
        for ia in inst_args
    )
    seen = set(visited or ())
    if (
        local_types
        and tt[0][0] == "IDENT"
        and (
            len(tt) == 1
            or (
                tt[1] == ("PUNCT", "[")
                and find_matching_delim(tt, 1, "[", "]") == len(tt) - 1
            )
        )
        and tt[0][1] in local_types
    ):
        lref = ("#loc", tt[0][1])
        if lref not in seen:
            for ltps, lbody in local_types[tt[0][1]]:
                sub_tp_l = (
                    set(ltps)
                    if (inst_args and any_arg_text)
                    else (set(ltps) & set(bound_type_params or ()) if not inst_args else set())
                )
                if type_can_carry_text_or_sdk(
                    lbody,
                    cur_pkg,
                    fctx,
                    iface_or_err_types,
                    type_body_map,
                    include_private_fields,
                    sub_tp_l,
                    types_with_exported_getter,
                    local_types,
                    seen | {lref},
                ):
                    return True
        return False
    getter_types = types_with_exported_getter or set()
    for ref in resolve_named_type_refs(tt, cur_pkg, fctx):
        if ref in iface_or_err_types:
            return True
        if ref in seen:
            continue
        if ref not in type_body_map:
            return True
        inc_priv = include_private_fields or (ref in getter_types)
        for ref_tps, ref_body, ref_fctx in type_body_map.get(ref, ()):
            sub_tp = (
                set(ref_tps)
                if (inst_args and any_arg_text)
                else (set(ref_tps) & set(bound_type_params or ()) if not inst_args else set())
            )
            if type_can_carry_text_or_sdk(
                ref_body,
                ref[0],
                ref_fctx,
                iface_or_err_types,
                type_body_map,
                inc_priv,
                sub_tp,
                types_with_exported_getter,
                None,
                seen | {ref},
            ):
                return True
    return False


def is_struct_composite_type(
    ctype: list[tuple[str, str]],
    cur_pkg: str,
    fctx: FileImportCtx,
    type_body_map: dict[
        tuple[str, str], list[tuple[set[str], list[tuple[str, str]], FileImportCtx]]
    ],
    local_types: dict[str, list[tuple[set[str], list[tuple[str, str]]]]] | None = None,
    visited: set[tuple[str, str]] | None = None,
) -> bool:
    ct = strip_edge_semis(ctype)
    while ct and ct[0] in (("PUNCT", "*"), ("PUNCT", "(")):
        if ct[0] == ("PUNCT", "("):
            cp = find_matching_delim(ct, 0, "(", ")")
            if cp == len(ct) - 1:
                ct = strip_edge_semis(ct[1:-1])
                continue
            break
        ct = ct[1:]
    if not ct:
        return False
    if ct[0] == ("IDENT", "struct"):
        return True
    if ct[0] in (("IDENT", "map"), ("PUNCT", "["), ("IDENT", "interface")):
        return False
    seen = set(visited or ())
    if (
        local_types
        and ct[0][0] == "IDENT"
        and (
            len(ct) == 1
            or (
                ct[1] == ("PUNCT", "[")
                and find_matching_delim(ct, 1, "[", "]") == len(ct) - 1
            )
        )
        and ct[0][1] in local_types
    ):
        lref = ("#loc", ct[0][1])
        if lref in seen:
            return False
        entries_l = local_types[ct[0][1]]
        return bool(entries_l) and all(
            is_struct_composite_type(
                lbody, cur_pkg, fctx, type_body_map, local_types, seen | {lref}
            )
            for _, lbody in entries_l
        )
    refs = resolve_named_type_refs(ct, cur_pkg, fctx)
    if not refs:
        return False
    found_any = False
    for ref in refs:
        if ref in seen:
            continue
        entries = type_body_map.get(ref, [])
        if not entries:
            return False
        for _, rbody, rfctx in entries:
            found_any = True
            if not is_struct_composite_type(
                rbody, ref[0], rfctx, type_body_map, None, seen | {ref}
            ):
                return False
    return found_any


def unwrap_outer_parens(toks: list[tuple[str, str]]) -> list[tuple[str, str]]:
    et = strip_edge_semis(toks)
    while (
        len(et) >= 2
        and et[0] == ("PUNCT", "(")
        and find_matching_delim(et, 0, "(", ")") == len(et) - 1
    ):
        et = strip_edge_semis(et[1:-1])
    return et


def is_func_type_prefix(toks: list[tuple[str, str]], idx: int) -> bool:
    return idx > 0 and toks[idx - 1] in (
        ("PUNCT", "]"),
        ("PUNCT", "*"),
        ("IDENT", "chan"),
        ("PUNCT", "<-"),
    )


def extract_lhs_root_ident(lhs_item: list[tuple[str, str]]) -> str | None:
    lt = strip_edge_semis(lhs_item)
    while lt and lt[0] in (
        ("PUNCT", "*"),
        ("PUNCT", "&"),
        ("PUNCT", "<-"),
        ("PUNCT", "("),
    ):
        if lt[0] == ("PUNCT", "("):
            cp = find_matching_delim(lt, 0, "(", ")")
            if cp == len(lt) - 1:
                lt = strip_edge_semis(lt[1:-1])
                continue
            lt = lt[1:]
        else:
            lt = lt[1:]
    if lt and lt[0][0] == "IDENT" and lt[0][1] != "_":
        return lt[0][1]
    return None


def extract_addr_targets(arg_toks: list[tuple[str, str]]) -> list[str]:
    out: list[str] = []
    n = len(arg_toks)
    for i in range(n - 1):
        if arg_toks[i] == ("PUNCT", "&"):
            root = extract_lhs_root_ident(arg_toks[i + 1 :])
            if root:
                out.append(root)
    return out


def extract_shared_storage_roots(expr_toks: list[tuple[str, str]]) -> list[str]:
    et = unwrap_outer_parens(expr_toks)
    out = list(extract_addr_targets(et))
    if not et:
        return out
    if len(et) == 1 and et[0][0] == "IDENT" and et[0][1] != "_":
        out.append(et[0][1])
    elif et[-1] == ("PUNCT", "]"):
        ob = find_matching_open_delim(et, len(et) - 1, "[", "]")
        if ob > 0:
            root = extract_lhs_root_ident(et[:ob])
            if root:
                out.append(root)
            out.extend(extract_shared_storage_roots(et[:ob]))
    elif len(et) >= 3 and et[-2] == ("PUNCT", ".") and et[-1][0] == "IDENT":
        root = extract_lhs_root_ident(et[:-2])
        if root:
            out.append(root)
    return out


def is_slice_or_array_type_start(toks: list[tuple[str, str]], idx: int) -> bool:
    if idx >= len(toks) or toks[idx] != ("PUNCT", "["):
        return False
    if idx == 0:
        return True
    prev = toks[idx - 1]
    if prev in (("PUNCT", ")"), ("PUNCT", "]"), ("PUNCT", "}")):
        return False
    if (
        prev[0] == "IDENT"
        and prev[1] not in GO_NON_TYPE_KEYWORDS
        and prev[1] not in GO_TYPE_ONLY_KEYWORDS
    ):
        return False
    return True


def extract_call_chain_storage_roots(expr_toks: list[tuple[str, str]]) -> list[str]:
    et = unwrap_outer_parens(expr_toks)
    out = list(extract_shared_storage_roots(et))
    if not et:
        return out
    if et[0] in (("PUNCT", "*"), ("PUNCT", "&"), ("PUNCT", "<-")):
        out.extend(extract_call_chain_storage_roots(et[1:]))
    if et[-1] == ("PUNCT", "]"):
        ob_i = find_matching_open_delim(et, len(et) - 1, "[", "]")
        if ob_i > 0:
            out.extend(extract_call_chain_storage_roots(et[:ob_i]))
    if et[-1] == ("PUNCT", "}") and et[0] != ("IDENT", "func"):
        ob_c = find_matching_open_delim(et, len(et) - 1, "{", "}")
        if ob_c >= 0:
            for elem_c in split_top_level(et[ob_c + 1 : -1], ("PUNCT", ",")):
                ec = strip_edge_semis(elem_c)
                if not ec:
                    continue
                kv_c = split_top_level(ec, ("PUNCT", ":"))
                val_c = strip_edge_semis(kv_c[1]) if len(kv_c) == 2 else ec
                out.extend(extract_call_chain_storage_roots(val_c))
    if et[-1] == ("PUNCT", ")"):
        op = find_matching_open_delim(et, len(et) - 1, "(", ")")
        if op > 0:
            cal = strip_generic_instantiation(unwrap_outer_parens(et[:op]))
            cargs = [
                strip_edge_semis(a)
                for a in split_top_level(et[op + 1 : -1], ("PUNCT", ","))
                if strip_edge_semis(a)
            ]
            if len(cal) >= 3 and cal[-2] == ("PUNCT", ".") and cal[-1][0] == "IDENT":
                mn = cal[-1][1]
                rp = cal[:-2]
                out.extend(extract_call_chain_storage_roots(rp))
                if mn in (
                    "ValueOf",
                    "Indirect",
                    "NewAt",
                    "Pointer",
                    "Slice",
                    "SliceData",
                    "Select",
                ):
                    for ca in cargs:
                        out.extend(extract_call_chain_storage_roots(ca))
            elif len(cal) == 1 and cal[0][0] == "IDENT":
                if cal[0][1] in (
                    "ValueOf",
                    "Indirect",
                    "NewAt",
                    "Pointer",
                    "Slice",
                    "Select",
                ):
                    for ca in cargs:
                        out.extend(extract_call_chain_storage_roots(ca))
    return out


def extract_closures_in_expr(
    expr_toks: list[tuple[str, str]],
) -> list[tuple[list[tuple[str, str]], list[tuple[str, str]], int]]:
    out: list[tuple[list[tuple[str, str]], list[tuple[str, str]], int]] = []
    idx = 0
    n = len(expr_toks)
    while idx < n:
        if is_slice_or_array_type_start(expr_toks, idx):
            end_b = find_matching_delim(expr_toks, idx, "[", "]")
            for s_ft, s_bd, s_pos in extract_closures_in_expr(
                expr_toks[idx + 1 : end_b]
            ):
                out.append((s_ft, s_bd, idx + 1 + s_pos))
            _, next_ct = consume_one_type(expr_toks, idx)
            idx = next_ct
            continue
        if expr_toks[idx] in (
            ("IDENT", "map"),
            ("IDENT", "struct"),
            ("IDENT", "interface"),
            ("IDENT", "chan"),
        ):
            _, next_ct = consume_one_type(expr_toks, idx)
            idx = next_ct
            continue
        if expr_toks[idx] == ("IDENT", "func") and idx + 1 < n:
            ft_s, next_ft = consume_one_type(expr_toks, idx)
            if is_func_type_prefix(expr_toks, idx):
                idx = next_ft
                continue
            if next_ft < n and expr_toks[next_ft] == ("PUNCT", "{"):
                cb = find_matching_brace(expr_toks, next_ft)
                is_iife = cb + 1 < n and expr_toks[cb + 1] == ("PUNCT", "(")
                if not is_iife:
                    out.append((ft_s, expr_toks[next_ft + 1 : cb], idx))
                for sub_ft, sub_body, sub_pos in extract_closures_in_expr(
                    expr_toks[next_ft + 1 : cb]
                ):
                    out.append((sub_ft, sub_body, next_ft + 1 + sub_pos))
                idx = cb + 1
                continue
            idx = next_ft
            continue
        idx += 1
    return out


def extract_bracket_exprs(toks: list[tuple[str, str]]) -> list[list[tuple[str, str]]]:
    out: list[list[tuple[str, str]]] = []
    i = 0
    while i < len(toks):
        if toks[i] == ("PUNCT", "["):
            cb = find_matching_delim(toks, i, "[", "]")
            inner = strip_edge_semis(toks[i + 1 : cb])
            if inner:
                out.append(inner)
            i = cb + 1
            continue
        i += 1
    return out


def check_s3_exported_api(
    s3_pkg_files: dict[
        str,
        list[
            tuple[
                str,
                str,
                list[tuple[str, str]],
                set[str],
                set[str],
                bool,
                list[tuple[str | None, str]],
                list[tuple[str | None, str]],
            ]
        ],
    ],
    all_pkg_decl_names: dict[str, set[str]],
    std_pkgs: set[str],
    errors: list[str],
) -> None:
    type_specs: list[
        tuple[str, str, bool, str, list[tuple[str, str]], FileImportCtx]
    ] = []
    func_decls: list[
        tuple[
            str,
            str,
            bool,
            str | None,
            str | None,
            str,
            list[tuple[str, str]],
            list[tuple[str, str]],
            list[tuple[str, str]],
            list[tuple[str, str]],
            bool,
            FileImportCtx,
        ]
    ] = []
    var_specs: list[
        tuple[
            str,
            str,
            bool,
            list[str],
            list[tuple[str, str]],
            list[tuple[str, str]],
            FileImportCtx,
        ]
    ] = []
    func_ptr_recvs: set[tuple[str, str, str]] = set()
    pkg_type_names_map: dict[str, set[str]] = {pkg: set() for pkg in s3_pkg_files}

    def split_var_rhs(
        raw_rhs: list[tuple[str, str]],
    ) -> tuple[list[tuple[str, str]], list[tuple[str, str]]]:
        parts = split_top_level(raw_rhs, ("PUNCT", "="))
        if len(parts) >= 2:
            joined_init: list[tuple[str, str]] = []
            for idx_p, seg in enumerate(parts[1:]):
                if idx_p > 0:
                    joined_init.append(("PUNCT", "="))
                joined_init.extend(seg)
            return strip_edge_semis(parts[0]), strip_edge_semis(joined_init)
        return strip_edge_semis(raw_rhs), []

    for cur_pkg, files in sorted(s3_pkg_files.items()):
        rel_pkg = cur_pkg[len(OWN_MODULE) :].lstrip("/")
        is_public_pkg = (
            "/internal/" not in f"/{rel_pkg}/" and not rel_pkg.endswith("/internal")
        )
        for (
            rel_str,
            _,
            tokens,
            explicit_aws_aliases,
            guessed_aws_aliases,
            has_unaliased_aws,
            s3_repo_specs,
            non_aws_specs,
        ) in files:
            repo_imports: dict[str, set[str]] = {}
            for alias, target_pkg in s3_repo_specs:
                if alias:
                    repo_imports.setdefault(alias, set()).add(target_pkg)
                else:
                    fallback = target_pkg.rstrip("/").rsplit("/", 1)[-1]
                    for cand_name in all_pkg_decl_names.get(target_pkg, set()) | {
                        fallback
                    }:
                        if cand_name:
                            repo_imports.setdefault(cand_name, set()).add(target_pkg)

            known_non_aws_idents: set[str] = set(repo_imports.keys())
            std_bindings: dict[str, str] = {}
            unaliased_std_names: set[str] = set()
            for alias, imp in non_aws_specs:
                if alias:
                    known_non_aws_idents.add(alias)
                    if imp in std_pkgs:
                        std_bindings[alias] = imp
                else:
                    def_nm = default_go_import_ident(imp)
                    if def_nm:
                        known_non_aws_idents.add(def_nm)
                    if imp.casefold() in all_pkg_decl_names:
                        known_non_aws_idents.update(all_pkg_decl_names[imp.casefold()])
                    if imp in std_pkgs and def_nm:
                        std_bindings[def_nm] = imp
                        unaliased_std_names.add(def_nm)

            eff_aws_aliases = set(explicit_aws_aliases) | (
                set(guessed_aws_aliases) - unaliased_std_names
            )

            fctx = FileImportCtx(
                aws_aliases=frozenset(eff_aws_aliases),
                has_unaliased_aws=has_unaliased_aws,
                repo_imports=repo_imports,
                known_non_aws_idents=frozenset(known_non_aws_idents),
                std_bindings=std_bindings,
                pkg_types=pkg_type_names_map[cur_pkg],
            )

            i = 0
            n = len(tokens)
            brace = paren = bracket = 0
            while i < n:
                tok = tokens[i]
                if brace == 0 and paren == 0 and bracket == 0:
                    if tok == ("IDENT", "type") and i + 1 < n:
                        i += 1
                        if tokens[i] == ("PUNCT", "("):
                            i += 1
                            while i < n and tokens[i] != ("PUNCT", ")"):
                                if tokens[i] == ("PUNCT", ";"):
                                    i += 1
                                    continue
                                spec_toks, i = consume_until_top_semi(tokens, i, True)
                                if spec_toks and spec_toks[0][0] == "IDENT":
                                    type_specs.append(
                                        (
                                            cur_pkg,
                                            rel_str,
                                            is_public_pkg,
                                            spec_toks[0][1],
                                            spec_toks[1:],
                                            fctx,
                                        )
                                    )
                            if i < n and tokens[i] == ("PUNCT", ")"):
                                i += 1
                            continue
                        spec_toks, i = consume_until_top_semi(tokens, i)
                        if spec_toks and spec_toks[0][0] == "IDENT":
                            type_specs.append(
                                (
                                    cur_pkg,
                                    rel_str,
                                    is_public_pkg,
                                    spec_toks[0][1],
                                    spec_toks[1:],
                                    fctx,
                                )
                            )
                        continue

                    if tok == ("IDENT", "func") and i + 1 < n:
                        i += 1
                        recv_var: str | None = None
                        recv_type: str | None = None
                        recv_is_ptr = False
                        recv_tparams: list[tuple[str, str]] = []
                        if tokens[i] == ("PUNCT", "("):
                            recv_toks: list[tuple[str, str]] = []
                            pdepth = 0
                            while i < n:
                                if tokens[i] == ("PUNCT", "("):
                                    pdepth += 1
                                elif tokens[i] == ("PUNCT", ")"):
                                    pdepth -= 1
                                    if pdepth == 0:
                                        i += 1
                                        break
                                if pdepth >= 1:
                                    recv_toks.append(tokens[i])
                                i += 1
                            recv_inner = strip_edge_semis(recv_toks[1:])
                            recv_is_ptr = ("PUNCT", "*") in recv_inner
                            r_idents: list[str] = []
                            bdepth_r = 0
                            for rtok in recv_inner:
                                if rtok == ("PUNCT", "["):
                                    bdepth_r += 1
                                elif rtok == ("PUNCT", "]"):
                                    bdepth_r = max(0, bdepth_r - 1)
                                elif bdepth_r == 0 and rtok[0] == "IDENT":
                                    r_idents.append(rtok[1])
                                elif (
                                    bdepth_r == 1
                                    and rtok[0] == "IDENT"
                                    and rtok[1] != "_"
                                ):
                                    if recv_tparams:
                                        recv_tparams.append(("PUNCT", ","))
                                    recv_tparams.extend(
                                        [("IDENT", rtok[1]), ("IDENT", "any")]
                                    )
                            if len(r_idents) >= 2:
                                recv_var = r_idents[0]
                                recv_type = r_idents[-1]
                            elif len(r_idents) == 1:
                                recv_type = r_idents[0]
                        if i < n and tokens[i][0] == "IDENT":
                            fname = tokens[i][1]
                            i += 1
                            tparam_toks: list[tuple[str, str]] = list(recv_tparams)
                            if i < n and tokens[i] == ("PUNCT", "["):
                                end_tb = find_matching_delim(tokens, i, "[", "]")
                                extra_tp = tokens[i + 1 : end_tb]
                                if extra_tp:
                                    if tparam_toks:
                                        tparam_toks.append(("PUNCT", ","))
                                    tparam_toks.extend(extra_tp)
                                i = end_tb + 1
                            param_toks: list[tuple[str, str]] = []
                            if i < n and tokens[i] == ("PUNCT", "("):
                                end_pp = find_matching_delim(tokens, i, "(", ")")
                                param_toks = tokens[i + 1 : end_pp]
                                i = end_pp + 1
                            result_toks: list[tuple[str, str]] = []
                            pdepth = bdepth = 0
                            while i < n:
                                ct = tokens[i]
                                if pdepth == 0 and bdepth == 0:
                                    if ct == ("PUNCT", ";"):
                                        break
                                    if ct == ("PUNCT", "{"):
                                        if result_toks and result_toks[-1] in (
                                            ("IDENT", "struct"),
                                            ("IDENT", "interface"),
                                        ):
                                            end_b = find_matching_brace(tokens, i)
                                            result_toks.extend(tokens[i : end_b + 1])
                                            i = end_b + 1
                                            continue
                                        break
                                if ct == ("PUNCT", "("):
                                    pdepth += 1
                                elif ct == ("PUNCT", ")"):
                                    pdepth = max(0, pdepth - 1)
                                elif ct == ("PUNCT", "["):
                                    bdepth += 1
                                elif ct == ("PUNCT", "]"):
                                    bdepth = max(0, bdepth - 1)
                                result_toks.append(ct)
                                i += 1
                            body_toks: list[tuple[str, str]] = []
                            has_body = False
                            if i < n and tokens[i] == ("PUNCT", "{"):
                                end_fb = find_matching_brace(tokens, i)
                                body_toks = tokens[i + 1 : end_fb]
                                has_body = True
                                i = end_fb + 1
                            if recv_type is not None and recv_is_ptr:
                                func_ptr_recvs.add((cur_pkg, recv_type, fname))
                            func_decls.append(
                                (
                                    cur_pkg,
                                    rel_str,
                                    is_public_pkg,
                                    recv_var,
                                    recv_type,
                                    fname,
                                    tparam_toks,
                                    param_toks,
                                    result_toks,
                                    body_toks,
                                    has_body,
                                    fctx,
                                )
                            )
                            continue

                    if tok[0] == "IDENT" and tok[1] in ("var", "const") and i + 1 < n:
                        is_const = tok[1] == "const"
                        i += 1
                        if tokens[i] == ("PUNCT", "("):
                            i += 1
                            prev_const_type: list[tuple[str, str]] = []
                            prev_const_init: list[tuple[str, str]] = []
                            while i < n and tokens[i] != ("PUNCT", ")"):
                                if tokens[i] == ("PUNCT", ";"):
                                    i += 1
                                    continue
                                spec_toks, i = consume_until_top_semi(tokens, i, True)
                                names: list[str] = []
                                pos = 0
                                while pos < len(spec_toks) and spec_toks[pos][0] == "IDENT":
                                    names.append(spec_toks[pos][1])
                                    pos += 1
                                    if pos < len(spec_toks) and spec_toks[pos] == ("PUNCT", ","):
                                        pos += 1
                                    else:
                                        break
                                rhs = spec_toks[pos:]
                                vtype, vinit = split_var_rhs(rhs)
                                if is_const:
                                    if rhs:
                                        prev_const_type, prev_const_init = vtype, vinit
                                    else:
                                        vtype, vinit = prev_const_type, prev_const_init
                                if names:
                                    var_specs.append(
                                        (
                                            cur_pkg,
                                            rel_str,
                                            is_public_pkg,
                                            names,
                                            vtype,
                                            vinit,
                                            fctx,
                                        )
                                    )
                            if i < n and tokens[i] == ("PUNCT", ")"):
                                i += 1
                            continue
                        spec_toks, i = consume_until_top_semi(tokens, i)
                        names = []
                        pos = 0
                        while pos < len(spec_toks) and spec_toks[pos][0] == "IDENT":
                            names.append(spec_toks[pos][1])
                            pos += 1
                            if pos < len(spec_toks) and spec_toks[pos] == ("PUNCT", ","):
                                pos += 1
                            else:
                                break
                        if names:
                            vtype, vinit = split_var_rhs(spec_toks[pos:])
                            var_specs.append(
                                (
                                    cur_pkg,
                                    rel_str,
                                    is_public_pkg,
                                    names,
                                    vtype,
                                    vinit,
                                    fctx,
                                )
                            )
                        continue

                if tok == ("PUNCT", "{"):
                    brace += 1
                elif tok == ("PUNCT", "}"):
                    brace = max(0, brace - 1)
                elif tok == ("PUNCT", "("):
                    paren += 1
                elif tok == ("PUNCT", ")"):
                    paren = max(0, paren - 1)
                elif tok == ("PUNCT", "["):
                    bracket += 1
                elif tok == ("PUNCT", "]"):
                    bracket = max(0, bracket - 1)
                i += 1

    pkg_all_declared: dict[str, set[str]] = {pkg: set() for pkg in s3_pkg_files}
    pkg_vars_and_consts: dict[str, set[str]] = {pkg: set() for pkg in s3_pkg_files}
    declared_types: set[tuple[str, str]] = set()
    iface_or_err_types: set[tuple[str, str]] = set()
    type_body_map: dict[
        tuple[str, str], list[tuple[set[str], list[tuple[str, str]], FileImportCtx]]
    ] = {}
    type_exported_fields: dict[tuple[str, str], set[str]] = {}
    type_links: list[tuple[tuple[str, str], tuple[str, str]]] = []
    aws_config_aliases: set[tuple[str, str]] = set()

    for cur_pkg, _, _, tname, rest, _ in type_specs:
        pkg_all_declared[cur_pkg].add(tname)
        pkg_type_names_map[cur_pkg].add(tname)
        declared_types.add((cur_pkg, tname))
    for cur_pkg, _, _, _, recv_type, fname, _, _, _, _, _, _ in func_decls:
        if recv_type is None and fname != "init":
            pkg_all_declared[cur_pkg].add(fname)
    for cur_pkg, _, _, names, _, _, _ in var_specs:
        for nm in names:
            if nm != "_":
                pkg_all_declared[cur_pkg].add(nm)
                pkg_vars_and_consts[cur_pkg].add(nm)

    for cur_pkg, _, _, tname, rest, fctx in type_specs:
        _, tp_names_set, body = split_type_spec_rest(rest)
        type_body_map.setdefault((cur_pkg, tname), []).append(
            (tp_names_set, body, fctx)
        )
        if (
            body in ([("IDENT", "error")], [("IDENT", "any")])
            and body[0][1] not in pkg_type_names_map[cur_pkg]
        ) or (body and body[0] == ("IDENT", "interface")):
            iface_or_err_types.add((cur_pkg, tname))
        if body and body[0] == ("IDENT", "struct") and len(body) >= 2 and body[1] == (
            "PUNCT",
            "{",
        ):
            eb = find_matching_brace(body, 1)
            for is_emb, fnames, _ in parse_struct_fields(body[2:eb]):
                for fnm in fnames:
                    if is_emb or fnm[:1].isupper():
                        type_exported_fields.setdefault((cur_pkg, tname), set()).add(
                            fnm
                        )
        for ref in resolve_named_type_refs(body, cur_pkg, fctx):
            type_links.append(((cur_pkg, tname), ref))

    cfg_alias_changed = True
    while cfg_alias_changed:
        cfg_alias_changed = False
        for cur_pkg, _, _, tname, rest, fctx in type_specs:
            if (cur_pkg, tname) in aws_config_aliases:
                continue
            body = rest[1:] if (rest and rest[0] == ("PUNCT", "=")) else rest
            if is_aws_config_type_toks(
                body, cur_pkg, fctx, pkg_all_declared, aws_config_aliases
            ):
                aws_config_aliases.add((cur_pkg, tname))
                cfg_alias_changed = True

    aws_config_fields: dict[tuple[str, str], set[str]] = {}
    smithy_err_fields: dict[tuple[str, str], set[str]] = {}
    for cur_pkg, _, _, tname, rest, fctx in type_specs:
        _, _, body = split_type_spec_rest(rest)
        if body and body[0] == ("IDENT", "struct") and len(body) >= 2 and body[1] == (
            "PUNCT",
            "{",
        ):
            eb = find_matching_brace(body, 1)
            for is_emb, fnames, ftype in parse_struct_fields(body[2:eb]):
                if not is_emb and is_aws_config_type_toks(
                    ftype, cur_pkg, fctx, pkg_all_declared, aws_config_aliases
                ):
                    aws_config_fields.setdefault((cur_pkg, tname), set()).update(fnames)
                if not is_emb and is_smithy_err_carrier_type_toks(
                    ftype, cur_pkg, fctx, pkg_all_declared
                ):
                    smithy_err_fields.setdefault((cur_pkg, tname), set()).update(fnames)

    func_return_types: dict[tuple[str, str | None, str], set[tuple[str, str]]] = {}
    func_has_body: set[tuple[str, str | None, str]] = set()
    for (
        cur_pkg,
        _,
        _,
        _,
        recv_type,
        fname,
        _,
        _,
        result_toks,
        _,
        has_body,
        fctx,
    ) in func_decls:
        if has_body:
            func_has_body.add((cur_pkg, recv_type, fname))
        if recv_type is not None and fname in ("Error", "Unwrap"):
            iface_or_err_types.add((cur_pkg, recv_type))
        _, rslots = extract_result_slots(result_toks)
        if len(rslots) == 1:
            rrefs = resolve_named_type_refs(rslots[0][1], cur_pkg, fctx)
            if rrefs:
                func_return_types.setdefault(
                    (cur_pkg, recv_type, fname), set()
                ).update(rrefs)

    link_changed = True
    while link_changed:
        link_changed = False
        for dst, src in type_links:
            if src in iface_or_err_types and dst not in iface_or_err_types:
                iface_or_err_types.add(dst)
                link_changed = True
            if src in aws_config_fields:
                cur_set = aws_config_fields.setdefault(dst, set())
                if not aws_config_fields[src].issubset(cur_set):
                    cur_set.update(aws_config_fields[src])
                    link_changed = True
            if src in smithy_err_fields:
                cur_se = smithy_err_fields.setdefault(dst, set())
                if not smithy_err_fields[src].issubset(cur_se):
                    cur_se.update(smithy_err_fields[src])
                    link_changed = True

    var_known_types: dict[tuple[str, str], set[tuple[str, str]]] = {}
    pkg_aws_config_vars: set[tuple[str, str]] = set()
    pkg_iface_vars: set[tuple[str, str]] = set()
    for cur_pkg, _, _, names, vtype, vinit, fctx in var_specs:
        if vtype and type_tokens_may_be_interface(
            vtype, cur_pkg, fctx, iface_or_err_types, type_body_map
        ):
            for vname in names:
                pkg_iface_vars.add((cur_pkg, vname))
        if (
            vtype
            and is_aws_config_type_toks(
                vtype, cur_pkg, fctx, pkg_all_declared, aws_config_aliases
            )
        ) or (
            not vtype
            and vinit
            and is_aws_config_comp_lit(
                vinit, cur_pkg, fctx, pkg_all_declared, aws_config_aliases, set()
            )
        ):
            for vname in names:
                pkg_aws_config_vars.add((cur_pkg, vname))
        inferred: set[tuple[str, str]] = set()
        if vtype:
            inferred |= resolve_named_type_refs(vtype, cur_pkg, fctx)
        if vinit:
            inferred |= infer_expr_named_types(
                vinit,
                cur_pkg,
                fctx,
                declared_types,
                var_known_types,
                func_return_types,
                None,
                type_body_map,
            )
        if inferred:
            for vname in names:
                var_known_types.setdefault((cur_pkg, vname), set()).update(inferred)

    methods_by_name: dict[str, set[tuple[str, str]]] = {}
    for mpkg, mrecv, mfn in func_has_body:
        if mrecv is not None:
            methods_by_name.setdefault(mfn, set()).add((mpkg, mrecv))

    def expand_receiver_types(
        cands: set[tuple[str, str]],
    ) -> set[tuple[str, str]]:
        out = set(cands)
        queue = list(cands)
        while queue:
            cur_t = queue.pop(0)
            for _, ref_body, ref_fctx in type_body_map.get(cur_t, ()):
                rb = unwrap_outer_parens(strip_edge_semis(ref_body))
                if not rb:
                    continue
                if rb[0] == ("IDENT", "struct") and len(rb) >= 2 and rb[1] == ("PUNCT", "{"):
                    eb_r = find_matching_brace(rb, 1)
                    for is_emb, _, ftype in parse_struct_fields(rb[2:eb_r]):
                        if is_emb:
                            for er in resolve_named_type_refs(ftype, cur_t[0], ref_fctx) & declared_types:
                                if er not in out:
                                    out.add(er)
                                    queue.append(er)
                else:
                    for ar in resolve_named_type_refs(rb, cur_t[0], ref_fctx) & declared_types:
                        if ar not in out:
                            out.add(ar)
                            queue.append(ar)
        return out

    def struct_ordered_fields(
        tkey: tuple[str, str],
    ) -> list[tuple[str, list[tuple[str, str]], FileImportCtx]]:
        fields_out: list[tuple[str, list[tuple[str, str]], FileImportCtx]] = []
        for cand_t in expand_receiver_types({tkey}):
            for _, ref_body, ref_fctx in type_body_map.get(cand_t, ()):
                rb = unwrap_outer_parens(strip_edge_semis(ref_body))
                if (
                    rb
                    and rb[0] == ("IDENT", "struct")
                    and len(rb) >= 2
                    and rb[1] == ("PUNCT", "{")
                ):
                    eb_s = find_matching_brace(rb, 1)
                    for _, fnames, ftype in parse_struct_fields(rb[2:eb_s]):
                        for fnm in fnames:
                            fields_out.append((fnm, ftype, ref_fctx))
        return fields_out

    leaky_types: dict[str, set[str]] = {pkg: set() for pkg in s3_pkg_files}
    leaky_vals: dict[str, set[str]] = {pkg: set() for pkg in s3_pkg_files}
    tainted_pkg_vals: dict[str, set[str]] = {pkg: set() for pkg in s3_pkg_files}
    leaky_func_vals: dict[str, set[str]] = {pkg: set() for pkg in s3_pkg_files}
    type_leaky_val_members: dict[tuple[str, str], set[str]] = {}
    type_leaky_fn_members: dict[tuple[str, str], set[str]] = {}
    anon_leaky_val_members: set[str] = set()
    anon_leaky_fn_members: set[str] = set()
    leaky_err_funcs: set[tuple[str, str | None, str]] = set()
    tainted_ret_funcs: set[tuple[str, str | None, str]] = set()
    passthrough_err_funcs: set[tuple[str, str | None, str]] = set()
    passthrough_ret_funcs: set[tuple[str, str | None, str]] = set()
    types_with_exported_getter: set[tuple[str, str]] = set()
    ptr_mutating_sdk_funcs: set[tuple[str, str | None, str]] = set()
    callee_mut_sdk_funcs: set[tuple[str, str | None, str]] = set()
    cb_invoking_sdk_funcs: set[tuple[str, str | None, str]] = set()
    panicking_sdk_funcs: set[tuple[str, str | None, str]] = set()
    param_to_pkg_var_funcs: dict[tuple[str, str | None, str], set[tuple[str, str]]] = {}
    func_invokes_params: dict[
        tuple[str, str | None, str],
        set[tuple[int, tuple[tuple[bool, bool, tuple[int, ...]], ...]]],
    ] = {}
    pkg_var_func_targets: dict[
        tuple[str, str], set[tuple[str, str | None, str, str | None]]
    ] = {}
    func_returned_targets: dict[
        tuple[str, str | None, str], set[tuple[str, str | None, str, str | None]]
    ] = {}
    variadic_param_idx: dict[tuple[str, str | None, str], int] = {}
    func_param_to_pkg_callable: dict[
        tuple[str, str | None, str], set[tuple[int, str, str]]
    ] = {}
    func_param_to_param_callable: dict[
        tuple[str, str | None, str], set[tuple[int, int]]
    ] = {}
    closure_invokes_cap_params: dict[
        tuple[str, str | None, str],
        set[tuple[int, tuple[tuple[bool, bool, tuple[int, ...]], ...]]],
    ] = {}
    closure_cap_param_to_pkg_callable: dict[
        tuple[str, str | None, str], set[tuple[int, str, str]]
    ] = {}
    bound_cl_pkg_callable_writes: dict[
        tuple[str, str | None, str],
        set[tuple[str, str, tuple[str, str | None, str, str | None]]],
    ] = {}
    bound_cl_invokes_caller_param: dict[
        tuple[str, str | None, str],
        set[tuple[int, tuple[tuple[bool, bool, tuple[int, ...]], ...]]],
    ] = {}
    bound_cl_invokes_caller_cap_param: dict[
        tuple[str, str | None, str],
        set[tuple[int, tuple[tuple[bool, bool, tuple[int, ...]], ...]]],
    ] = {}
    func_writes_cap_closure_to_pkg: dict[
        tuple[str, str | None, str],
        set[tuple[str, str, tuple[str, str | None, str, str | None]]],
    ] = {}
    func_writes_cap_closure_to_param: dict[
        tuple[str, str | None, str],
        set[tuple[int, tuple[str, str | None, str, str | None]]],
    ] = {}
    func_param_to_type_fields: dict[
        tuple[str, str | None, str], set[tuple[int, str, str, str]]
    ] = {}
    func_param_to_mut_param: dict[
        tuple[str, str | None, str], set[tuple[int, int]]
    ] = {}
    tainted_pkg_cfg_region: set[tuple[str, str]] = set()
    tainted_field_cfg_region: dict[tuple[str, str], set[str]] = {}
    cfg_region_ret_funcs: dict[tuple[str, str | None, str], set[int]] = {}
    func_taints_param_cfg_region: dict[tuple[str, str | None, str], set[int]] = {}
    func_param_to_cfg_region: dict[
        tuple[str, str | None, str], set[tuple[int, int]]
    ] = {}
    func_returns_tainted_cfg_region: set[tuple[str, str | None, str]] = set()
    func_param_to_ret_cfg_region: dict[tuple[str, str | None, str], set[int]] = {}
    func_param_to_field_cfg_region: dict[
        tuple[str, str | None, str], set[tuple[int, str, str, str]]
    ] = {}
    func_param_to_pkg_cfg_region: dict[
        tuple[str, str | None, str], set[tuple[int, str, str]]
    ] = {}
    tainted_pkg_errcode: set[tuple[str, str]] = set()
    tainted_field_errcode: dict[tuple[str, str], set[str]] = {}
    errcode_ret_funcs: dict[tuple[str, str | None, str], set[int]] = {}
    func_taints_param_errcode: dict[tuple[str, str | None, str], set[int]] = {}
    func_param_to_errcode: dict[
        tuple[str, str | None, str], set[tuple[int, int]]
    ] = {}
    func_returns_tainted_errcode: set[tuple[str, str | None, str]] = set()
    func_param_to_ret_errcode: dict[tuple[str, str | None, str], set[int]] = {}
    func_returns_param_cfg_region_ptr: dict[tuple[str, str | None, str], set[int]] = {}
    func_returns_param_errcode_ptr: dict[tuple[str, str | None, str], set[int]] = {}
    func_param_to_field_errcode: dict[
        tuple[str, str | None, str], set[tuple[int, str, str, str]]
    ] = {}
    func_param_to_pkg_errcode: dict[
        tuple[str, str | None, str], set[tuple[int, str, str]]
    ] = {}

    def closure_ft_has_unbound_caps(
        ft_item: tuple[str, str | None, str, str | None],
        _seen: set[tuple[str, str | None, str]] | None = None,
    ) -> bool:
        fp_c, fr_c, ff_c, fbr_c = ft_item
        if fbr_c and fbr_c.startswith("#mut_param:"):
            return True
        if fr_c not in ("#cl", "#cl_bound"):
            return False
        ck_c = (fp_c, fr_c, ff_c)
        if (
            ck_c in closure_invokes_cap_params
            or ck_c in closure_cap_param_to_pkg_callable
            or ck_c in func_writes_cap_closure_to_pkg
            or ck_c in func_writes_cap_closure_to_param
        ):
            return True
        seen_s = _seen if _seen is not None else set()
        if ck_c in seen_s:
            return False
        seen_s.add(ck_c)
        return any(
            closure_ft_has_unbound_caps(ch, seen_s)
            for ch in func_returned_targets.get(ck_c, ())
        )

    def inspect_anonymous_structs(
        toks: list[tuple[str, str]],
        cur_pkg: str,
        fctx: FileImportCtx,
    ) -> tuple[set[str], set[str]]:
        v_mem: set[str] = set()
        f_mem: set[str] = set()
        idx = 0
        while idx < len(toks):
            if (
                toks[idx] == ("IDENT", "struct")
                and idx + 1 < len(toks)
                and toks[idx + 1] == ("PUNCT", "{")
            ):
                end_b = find_matching_brace(toks, idx + 1)
                for is_emb, fnames, ftype in parse_struct_fields(toks[idx + 2 : end_b]):
                    if not is_emb and ftype and ftype[0] == ("IDENT", "func"):
                        pleak, rleak = func_type_parts_expose_sdk(
                            ftype, fctx, cur_pkg, leaky_types, pkg_all_declared
                        )
                        if rleak:
                            v_mem.update(fnames)
                        if pleak:
                            f_mem.update(fnames)
                    elif type_tokens_expose_sdk(
                        ftype, fctx, cur_pkg, leaky_types, pkg_all_declared
                    ):
                        v_mem.update(fnames)
                idx = end_b + 1
                continue
            idx += 1
        return v_mem, f_mem

    def find_stmt_body_brace(
        toks_slice: list[tuple[str, str]], start_i: int
    ) -> int:
        k = start_i
        ns = len(toks_slice)
        while k < ns:
            tk = toks_slice[k]
            if tk == ("PUNCT", "("):
                k = find_matching_delim(toks_slice, k, "(", ")") + 1
                continue
            if tk == ("IDENT", "func") and not is_func_type_prefix(toks_slice, k):
                _, next_k = consume_one_type(toks_slice, k)
                if next_k < ns and toks_slice[next_k] == ("PUNCT", "{"):
                    k = find_matching_brace(toks_slice, next_k) + 1
                    continue
                k = next_k
                continue
            if tk in (
                ("PUNCT", "["),
                ("IDENT", "map"),
                ("IDENT", "struct"),
                ("IDENT", "interface"),
            ):
                _, next_k = consume_one_type(toks_slice, k)
                if next_k < ns and toks_slice[next_k] == ("PUNCT", "{"):
                    k = find_matching_brace(toks_slice, next_k) + 1
                    continue
                k = next_k
                continue
            if tk == ("PUNCT", "{"):
                return k
            k += 1
        return -1

    def analyze_func_body(
        cur_pkg: str,
        recv_var: str | None,
        recv_type: str | None,
        bound_tp: set[str],
        param_slots: list[tuple[str | None, list[tuple[str, str]]]],
        result_slots: list[tuple[str | None, list[tuple[str, str]]]],
        body_toks: list[tuple[str, str]],
        fctx: FileImportCtx,
        all_val_members: set[str],
        all_fn_members: set[str],
        recv_is_ptr: bool = False,
        scope_prefix: str = "root",
        outer_env_init: dict[str, str] | None = None,
        outer_var_types: dict[str, set[tuple[str, str]]] | None = None,
        outer_aws_cfg_vids: set[str] | None = None,
        outer_smithy_err_vids: set[str] | None = None,
        outer_sdk_init: set[str] | None = None,
        outer_prm_init: set[str] | None = None,
        outer_local_types: dict[str, list[tuple[set[str], list[tuple[str, str]]]]]
        | None = None,
        outer_local_leaky_types: set[str] | None = None,
        outer_mut_param_map: dict[str, int] | None = None,
        outer_func_targets: dict[str, set[tuple[str, str | None, str, str | None]]]
        | None = None,
        outer_closures: dict[
            str,
            list[
                tuple[list[tuple[str, str]], list[tuple[str, str]], dict[str, str], str]
            ],
        ]
        | None = None,
        outer_alias_peers: dict[str, set[str]] | None = None,
        outer_pointee_of: dict[str, set[str]] | None = None,
        outer_active_closure_vids: set[str] | None = None,
        outer_active_eval_ckeys: set[tuple[str, frozenset[str], frozenset[str]]]
        | None = None,
        outer_active_fkey_states: set[
            tuple[tuple[str, str | None, str], str | None, frozenset[str], frozenset[str]]
        ]
        | None = None,
        outer_active_fkey_depth: dict[tuple[tuple[str, str | None, str], str | None], int]
        | None = None,
        outer_vid_field_targets: dict[str, set[tuple[str, str, str]]] | None = None,
        outer_tainted_cfg_region_vids: set[str] | None = None,
        outer_tainted_errcode_vids: set[str] | None = None,
        outer_s3_output_vids: set[str] | None = None,
        outer_s3_list_item_vids: set[str] | None = None,
        outer_s3_common_prefix_vids: set[str] | None = None,
        outer_s3_body_vids: set[str] | None = None,
        outer_tainted_s3_output_vids: set[str] | None = None,
        closure_cap_out: dict[str, object] | None = None,
    ) -> tuple[
        bool,
        bool,
        bool,
        bool,
        bool,
        bool,
        bool,
        set[tuple[str, str]],
        set[tuple[str, str]],
        set[tuple[int, tuple[tuple[bool, bool, tuple[int, ...]], ...]]],
        set[tuple[str, str | None, str, str | None]],
        dict[tuple[str, str], set[tuple[str, str | None, str, str | None]]],
        set[tuple[int, str, str]],
        set[tuple[int, int]],
        set[int],
    ]:
        # Returns:
        # (leaks_carrier_sdk, passes_carrier_param, leaks_any_ret_sdk, passes_any_ret_param,
        #  mutates_ptr_sdk, calls_param_cb_sdk, panics_sdk,
        #  mutated_pkg_sdk_vars, param_written_pkg_vars, invoked_param_calls,
        #  returned_func_targets, written_pkg_func_targets,
        #  param_to_pkg_cb, param_to_param_cb, mutated_outer_params)
        base_env: dict[str, str] = (
            dict(outer_env_init)
            if outer_env_init is not None
            else {
                nm: f"pkg:{cur_pkg}:{nm}" for nm in pkg_vars_and_consts.get(cur_pkg, ())
            }
        )
        vid_types: dict[str, set[tuple[str, str]]] = dict(outer_var_types or {})
        aws_cfg_vids: set[str] = set(outer_aws_cfg_vids or ())
        smithy_err_vids: set[str] = set(outer_smithy_err_vids or ())
        smithy_code_carrier_vids: set[str] = set(outer_smithy_err_vids or ())
        tainted_cfg_region_vids: set[str] = set(outer_tainted_cfg_region_vids or ())
        tainted_errcode_vids: set[str] = set(outer_tainted_errcode_vids or ())
        s3_output_vids: set[str] = set(outer_s3_output_vids or ())
        s3_list_item_vids: set[str] = set(outer_s3_list_item_vids or ())
        s3_common_prefix_vids: set[str] = set(outer_s3_common_prefix_vids or ())
        s3_body_vids: set[str] = set(outer_s3_body_vids or ())
        s3_derived_owner_vids: dict[str, set[str]] = {}
        tainted_s3_output_vids: set[str] = set(outer_tainted_s3_output_vids or ())
        vid_field_targets: dict[str, set[tuple[str, str, str]]] = {
            k: set(v) for k, v in (outer_vid_field_targets or {}).items()
        }
        addr_taken_field_targets: dict[str, set[tuple[str, str, str]]] = {}
        cfg_region_ptr_targets: dict[str, set[str]] = {}
        cfg_region_holder_ptr_targets: dict[str, set[tuple[tuple[str, str], str]]] = {}
        errcode_ptr_targets: dict[str, set[str]] = {}
        init_sdk: set[str] = set(outer_sdk_init or ())
        init_prm: set[str] = set(outer_prm_init or ())
        local_types: dict[str, list[tuple[set[str], list[tuple[str, str]]]]] = {
            k: list(v) for k, v in (outer_local_types or {}).items()
        }
        local_leaky_types: set[str] = set(outer_local_leaky_types or ())
        mutable_param_vids: set[str] = set()
        immutable_val_vids: set[str] = set()
        cb_param_vids: set[str] = set()
        param_vid_to_idx: dict[str, int] = {}
        param_origins: dict[str, set[int]] = {}
        iface_vids: set[str] = set()
        recv_vid_self: str | None = None
        var_func_targets: dict[
            str, set[tuple[str, str | None, str, str | None]]
        ] = {}

        for (p_pkg, p_nm), ft_set in pkg_var_func_targets.items():
            var_func_targets.setdefault(f"pkg:{p_pkg}:{p_nm}", set()).update(ft_set)
        for iv_pkg, iv_nm in pkg_iface_vars:
            iface_vids.add(f"pkg:{iv_pkg}:{iv_nm}")

        for gnm in leaky_vals.get(cur_pkg, set()) | tainted_pkg_vals.get(cur_pkg, set()):
            init_sdk.add(f"pkg:{cur_pkg}:{gnm}")
        for pv_pkg, pv_nm in pkg_aws_config_vars:
            if pv_pkg == cur_pkg:
                aws_cfg_vids.add(f"pkg:{cur_pkg}:{pv_nm}")
        for tp_pkg, tp_nm in tainted_pkg_cfg_region:
            if tp_pkg == cur_pkg:
                tainted_cfg_region_vids.add(f"pkg:{cur_pkg}:{tp_nm}")
        for ep_pkg, ep_nm in tainted_pkg_errcode:
            if ep_pkg == cur_pkg:
                tainted_errcode_vids.add(f"pkg:{cur_pkg}:{ep_nm}")

        if recv_var and recv_var != "_" and recv_type:
            rvid = f"recv:{scope_prefix}:{recv_var}"
            recv_vid_self = rvid
            base_env[recv_var] = rvid
            vid_types[rvid] = {(cur_pkg, recv_type)}
            var_func_targets.setdefault(rvid, set()).add(
                ("#param", None, "-1", None)
            )
            if type_can_carry_text_or_sdk(
                [("IDENT", recv_type)],
                cur_pkg,
                fctx,
                iface_or_err_types,
                type_body_map,
                bound_type_params=bound_tp,
                types_with_exported_getter=types_with_exported_getter,
                local_types=local_types,
            ):
                init_prm.add(rvid)
            if (
                recv_is_ptr
                or type_is_mutable_or_cb(
                    [("IDENT", recv_type)], cur_pkg, fctx, type_body_map, local_types
                )
            ) and type_can_carry_text_or_sdk(
                [("IDENT", recv_type)],
                cur_pkg,
                fctx,
                iface_or_err_types,
                type_body_map,
                include_private_fields=True,
                bound_type_params=bound_tp,
                types_with_exported_getter=types_with_exported_getter,
                local_types=local_types,
            ):
                mutable_param_vids.add(rvid)

        for idx_ps, (pname, ptype) in enumerate(param_slots):
            if not pname or pname == "_":
                continue
            pvid = f"param:{scope_prefix}:{pname}"
            base_env[pname] = pvid
            param_vid_to_idx[pvid] = idx_ps
            param_origins[pvid] = {idx_ps}
            var_func_targets.setdefault(pvid, set()).add(
                ("#param", None, str(idx_ps), None)
            )
            if type_tokens_may_be_interface(
                ptype, cur_pkg, fctx, iface_or_err_types, type_body_map, local_types
            ):
                iface_vids.add(pvid)
            prefs = resolve_named_type_refs(ptype, cur_pkg, fctx)
            if prefs:
                vid_types[pvid] = prefs
            if is_aws_config_type_toks(
                ptype, cur_pkg, fctx, pkg_all_declared, aws_config_aliases
            ):
                aws_cfg_vids.add(pvid)
            if is_smithy_api_error_type_toks(
                ptype, cur_pkg, fctx, pkg_all_declared
            ):
                smithy_err_vids.add(pvid)
                smithy_code_carrier_vids.add(pvid)
            elif is_smithy_err_carrier_type_toks(
                ptype, cur_pkg, fctx, pkg_all_declared
            ):
                smithy_code_carrier_vids.add(pvid)
            if is_s3_named_sdk_type_toks(
                ptype, S3_OUTPUT_TYPE_NAMES, cur_pkg, fctx, pkg_all_declared
            ):
                s3_output_vids.add(pvid)
            elif is_s3_named_sdk_type_toks(
                ptype, frozenset({"Object"}), cur_pkg, fctx, pkg_all_declared
            ):
                s3_list_item_vids.add(pvid)
            elif is_s3_named_sdk_type_toks(
                ptype, frozenset({"CommonPrefix"}), cur_pkg, fctx, pkg_all_declared
            ):
                s3_common_prefix_vids.add(pvid)
            pt_clean = strip_edge_semis(ptype)
            if type_is_func_type(
                pt_clean, cur_pkg, fctx, type_body_map, local_types
            ):
                if func_param_can_receive_sdk(
                    pt_clean,
                    cur_pkg,
                    fctx,
                    iface_or_err_types,
                    type_body_map,
                    bound_tp,
                    types_with_exported_getter,
                    local_types,
                ):
                    cb_param_vids.add(pvid)
            elif type_is_mutable_or_cb(
                pt_clean, cur_pkg, fctx, type_body_map, local_types
            ):
                if type_tokens_expose_sdk(
                    pt_clean,
                    fctx,
                    cur_pkg,
                    leaky_types,
                    pkg_all_declared,
                    bound_tp,
                    local_leaky_types,
                ) or type_can_carry_text_or_sdk(
                    pt_clean,
                    cur_pkg,
                    fctx,
                    iface_or_err_types,
                    type_body_map,
                    include_private_fields=True,
                    bound_type_params=bound_tp,
                    types_with_exported_getter=types_with_exported_getter,
                    local_types=local_types,
                ):
                    mutable_param_vids.add(pvid)
            elif not type_tokens_may_be_interface(
                pt_clean, cur_pkg, fctx, iface_or_err_types, type_body_map, local_types
            ):
                immutable_val_vids.add(pvid)
            if type_tokens_expose_sdk(
                ptype,
                fctx,
                cur_pkg,
                leaky_types,
                pkg_all_declared,
                bound_tp,
                local_leaky_types,
            ):
                init_sdk.add(pvid)
            elif type_can_carry_text_or_sdk(
                ptype,
                cur_pkg,
                fctx,
                iface_or_err_types,
                type_body_map,
                bound_type_params=bound_tp,
                types_with_exported_getter=types_with_exported_getter,
                local_types=local_types,
            ):
                init_prm.add(pvid)

        named_res_vids: list[tuple[str, list[tuple[str, str]]]] = []
        for rname, rtype in result_slots:
            if rname and rname != "_":
                rvid = f"res:{scope_prefix}:{rname}"
                base_env[rname] = rvid
                if type_tokens_may_be_interface(
                    rtype, cur_pkg, fctx, iface_or_err_types, type_body_map, local_types
                ):
                    iface_vids.add(rvid)
                rrefs = resolve_named_type_refs(rtype, cur_pkg, fctx)
                if rrefs:
                    vid_types[rvid] = rrefs
                named_res_vids.append((rvid, rtype))

        has_goto = ("IDENT", "goto") in body_toks
        alias_peers: dict[str, set[str]] = {
            k: set(v) for k, v in (outer_alias_peers or {}).items()
        }
        pointee_of: dict[str, set[str]] = {
            k: set(v) for k, v in (outer_pointee_of or {}).items()
        }
        var_closures: dict[
            str,
            list[
                tuple[list[tuple[str, str]], list[tuple[str, str]], dict[str, str], str]
            ],
        ] = {}
        var_closure_sigs: dict[str, set[tuple[str, frozenset[tuple[str, str]]]]] = {}
        active_closure_vids: set[str] = set(outer_active_closure_vids or ())
        active_defers: dict[
            str,
            tuple[
                list[tuple[str, str]],
                dict[str, str],
                list[tuple[bool, bool]],
                list[tuple[list[tuple[str, str]], list[tuple[str, str]], dict[str, str], str]],
                set[tuple[str, str | None, str, str | None]],
            ],
        ] = {}
        leaks_sdk = False
        passes_param = False
        leaks_any_ret = False
        passes_any_ret = False
        mutates_ptr_sdk = False
        calls_param_cb_sdk = False
        calls_param_cb_prm = False
        panics_sdk = False
        panics_prm = False
        mutated_pkg_sdk: set[tuple[str, str]] = set()
        param_pkg_vars: set[tuple[str, str]] = set()
        invoked_param_calls: set[
            tuple[int, tuple[tuple[bool, bool, tuple[int, ...]], ...]]
        ] = set()
        invoked_cap_param_calls: set[
            tuple[int, tuple[tuple[bool, bool, tuple[int, ...]], ...]]
        ] = set()
        returned_func_targets: set[tuple[str, str | None, str, str | None]] = set()
        written_pkg_func_targets: dict[
            tuple[str, str], set[tuple[str, str | None, str, str | None]]
        ] = {}
        param_to_pkg_cb: set[tuple[int, str, str]] = set()
        cap_param_to_pkg_cb: set[tuple[int, str, str]] = set()
        param_to_param_cb: set[tuple[int, int]] = set()
        pkg_cap_closures: set[
            tuple[str, str, tuple[str, str | None, str, str | None]]
        ] = set()
        param_cap_closures: set[
            tuple[int, tuple[str, str | None, str, str | None]]
        ] = set()
        closure_mut_outer_params: dict[str, set[int]] = {}
        closure_mut_outer_vids: dict[str, set[str]] = {}
        called_fkeys: set[tuple[str, str | None, str]] = set()
        mutated_type_fields: set[tuple[str, str, str]] = set()
        anon_mutated_val_members: set[str] = set()
        param_mutated_type_fields: set[tuple[int, str, str, str]] = set()
        mutated_pkg_cfg_region_local: set[tuple[str, str]] = set()
        mutated_field_cfg_region_local: dict[tuple[str, str], set[str]] = {}
        param_mutated_field_cfg_region: set[tuple[int, str, str, str]] = set()
        param_to_pkg_cfg_region_local: set[tuple[int, str, str]] = set()
        reads_param_cfg_region: set[int] = set()
        taints_param_cfg_region: set[int] = set()
        param_to_cfg_region_local: set[tuple[int, int]] = set()
        returns_tainted_cfg_region = False
        param_to_ret_cfg_region: set[int] = set()
        returns_param_cfg_region_ptr: set[int] = set()
        returns_param_errcode_ptr: set[int] = set()
        clean_s3_client_vids: set[str] = set()
        mutated_pkg_errcode_local: set[tuple[str, str]] = set()
        mutated_field_errcode_local: dict[tuple[str, str], set[str]] = {}
        param_mutated_field_errcode: set[tuple[int, str, str, str]] = set()
        param_to_pkg_errcode_local: set[tuple[int, str, str]] = set()
        reads_param_errcode: set[int] = set()
        taints_param_errcode: set[int] = set()
        param_to_errcode_local: set[tuple[int, int]] = set()
        returns_tainted_errcode = False
        param_to_ret_errcode: set[int] = set()
        errcode_holder_ptr_targets: dict[str, set[tuple[tuple[str, str], str]]] = {}
        active_eval_ckeys: set[tuple[str, frozenset[str], frozenset[str]]] = set(
            outer_active_eval_ckeys or ()
        )
        active_fkey_states: set[
            tuple[tuple[str, str | None, str], str | None, frozenset[str], frozenset[str]]
        ] = set(outer_active_fkey_states or ())
        active_fkey_depth: dict[tuple[tuple[str, str | None, str], str | None], int] = (
            dict(outer_active_fkey_depth or {})
        )

        def add_closure_to_vid(
            tvid: str,
            entry: tuple[
                list[tuple[str, str]], list[tuple[str, str]], dict[str, str], str
            ],
        ) -> None:
            sig_id = (entry[3], frozenset(entry[2].items()))
            s_set = var_closure_sigs.setdefault(tvid, set())
            if sig_id not in s_set:
                s_set.add(sig_id)
                var_closures.setdefault(tvid, []).append(entry)

        if outer_closures:
            for ok_v, ocl_list in outer_closures.items():
                for oce in ocl_list:
                    add_closure_to_vid(ok_v, oce)
        if outer_func_targets:
            for ok_v, oft_set in outer_func_targets.items():
                mapped_oft: set[tuple[str, str | None, str, str | None]] = set()
                for oft in oft_set:
                    if oft[0] == "#param":
                        mapped_oft.add(("#cap_param", None, oft[2], None))
                    elif oft[0] not in ("#ret_param", "#ret_cap_param"):
                        mapped_oft.add(oft)
                if mapped_oft:
                    var_func_targets.setdefault(ok_v, set()).update(mapped_oft)

        def add_func_targets_to_vid(
            tvid: str, fts: set[tuple[str, str | None, str, str | None]]
        ) -> None:
            if not fts:
                return
            var_func_targets.setdefault(tvid, set()).update(fts)
            if tvid.startswith("pkg:"):
                _, ppkg, pnm = tvid.split(":", 2)
                for ft in fts:
                    if ft[0] == "#param":
                        param_to_pkg_cb.add((int(ft[2]), ppkg, pnm))
                    elif ft[0] == "#cap_param":
                        cap_param_to_pkg_cb.add((int(ft[2]), ppkg, pnm))
                    elif closure_ft_has_unbound_caps(ft):
                        pkg_cap_closures.add((ppkg, pnm, ft))
                clean_fts = {
                    ft
                    for ft in fts
                    if ft[0]
                    not in ("#param", "#cap_param", "#ret_param", "#ret_cap_param")
                    and (ft[3] is None or ft[3].startswith("pkg:"))
                    and not closure_ft_has_unbound_caps(ft)
                }
                if clean_fts:
                    written_pkg_func_targets.setdefault((ppkg, pnm), set()).update(
                        clean_fts
                    )
            cand_dst_vids = (
                {tvid}
                | alias_peers.get(tvid, set())
                | pointee_of.get(tvid, set())
            )
            for cv in cand_dst_vids:
                if cv in param_vid_to_idx:
                    dst_i = param_vid_to_idx[cv]
                    for ft in fts:
                        if ft[0] == "#param" and int(ft[2]) != dst_i:
                            param_to_param_cb.add((dst_i, int(ft[2])))
                        elif closure_ft_has_unbound_caps(ft) or (
                            ft[0]
                            not in ("#param", "#cap_param", "#ret_param", "#ret_cap_param")
                            and (
                                ft[3] is None
                                or ft[3].startswith(("pkg:", "#mut_param:"))
                            )
                        ):
                            param_cap_closures.add((dst_i, ft))
                elif recv_vid_self and cv == recv_vid_self:
                    for ft in fts:
                        if ft[0] == "#param" and int(ft[2]) != -1:
                            param_to_param_cb.add((-1, int(ft[2])))
                        elif closure_ft_has_unbound_caps(ft) or (
                            ft[0]
                            not in ("#param", "#cap_param", "#ret_param", "#ret_cap_param")
                            and (
                                ft[3] is None
                                or ft[3].startswith(("pkg:", "#mut_param:"))
                            )
                        ):
                            param_cap_closures.add((-1, ft))

        def expr_param_origins(
            etoks: list[tuple[str, str]], cur_env: dict[str, str]
        ) -> set[int]:
            origs: set[int] = set()
            for idx_o, tk_o in enumerate(etoks):
                if tk_o[0] == "IDENT" and not (
                    idx_o > 0 and etoks[idx_o - 1] == ("PUNCT", ".")
                ):
                    if idx_o + 1 < len(etoks) and etoks[idx_o + 1] == ("PUNCT", ":"):
                        continue
                    ovid = cur_env.get(tk_o[1])
                    if ovid:
                        origs.update(param_origins.get(ovid, ()))
                        for ap in alias_peers.get(ovid, set()) | pointee_of.get(
                            ovid, set()
                        ):
                            origs.update(param_origins.get(ap, ()))
            return origs

        def expr_may_be_interface(
            r_part: list[tuple[str, str]], cur_env: dict[str, str]
        ) -> bool:
            ru = unwrap_outer_parens(strip_edge_semis(r_part))
            if not ru:
                return False
            if len(ru) == 1 and ru[0][0] == "IDENT":
                rvid = cur_env.get(ru[0][1])
                if rvid and rvid in iface_vids:
                    return True
                for t_cand in var_known_types.get((cur_pkg, ru[0][1]), ()):
                    if t_cand in iface_or_err_types:
                        return True
            if ru[-1] == ("PUNCT", ")"):
                op_i = find_matching_open_delim(ru, len(ru) - 1, "(", ")")
                if op_i >= 2 and ru[op_i - 1] == ("PUNCT", "."):
                    pb = extract_primary_before_dot(ru, op_i - 1)
                    if len(pb) == op_i - 1:
                        return type_tokens_may_be_interface(
                            ru[op_i + 1 : -1],
                            cur_pkg,
                            fctx,
                            iface_or_err_types,
                            type_body_map,
                            local_types,
                        )
            return False

        def is_unshadowed_builtin(name: str, cur_env: dict[str, str]) -> bool:
            return (
                name not in cur_env
                and name not in pkg_all_declared.get(cur_pkg, ())
                and name not in local_types
            )

        def link_aliases(vid_a: str, vid_b: str) -> None:
            if vid_a == vid_b:
                return
            group = (
                {vid_a, vid_b}
                | alias_peers.get(vid_a, set())
                | alias_peers.get(vid_b, set())
            )
            merged_cl: list[
                tuple[list[tuple[str, str]], list[tuple[str, str]], dict[str, str], str]
            ] = []
            merged_ft: set[tuple[str, str | None, str, str | None]] = set()
            merged_pt: set[str] = set()
            merged_po: set[int] = set()
            merged_vf: set[tuple[str, str, str]] = set()
            merged_s3o: set[str] = set()
            merged_crp: set[str] = set()
            merged_crhp: set[tuple[tuple[str, str], str]] = set()
            merged_ecp: set[str] = set()
            merged_echp: set[tuple[tuple[str, str], str]] = set()
            for v in group:
                for ce in var_closures.get(v, ()):
                    merged_cl.append(ce)
                merged_ft.update(var_func_targets.get(v, ()))
                merged_pt.update(pointee_of.get(v, ()))
                merged_po.update(param_origins.get(v, ()))
                merged_vf.update(vid_field_targets.get(v, ()))
                merged_s3o.update(s3_derived_owner_vids.get(v, ()))
                merged_crp.update(cfg_region_ptr_targets.get(v, ()))
                merged_crhp.update(cfg_region_holder_ptr_targets.get(v, ()))
                merged_ecp.update(errcode_ptr_targets.get(v, ()))
                merged_echp.update(errcode_holder_ptr_targets.get(v, ()))
                if (
                    v in s3_output_vids
                    or v in s3_list_item_vids
                    or v in s3_common_prefix_vids
                    or v in s3_body_vids
                ):
                    merged_s3o.add(v)
            for v in group:
                alias_peers[v] = set(group - {v})
                for ce in merged_cl:
                    add_closure_to_vid(v, ce)
                if merged_ft:
                    add_func_targets_to_vid(v, merged_ft)
                if merged_pt:
                    pointee_of[v] = set(merged_pt)
                if merged_po:
                    param_origins[v] = set(merged_po)
                if merged_vf:
                    vid_field_targets[v] = set(merged_vf)
                if merged_s3o:
                    s3_derived_owner_vids[v] = set(merged_s3o)
                if merged_crp:
                    cfg_region_ptr_targets[v] = set(merged_crp)
                if merged_crhp:
                    cfg_region_holder_ptr_targets[v] = set(merged_crhp)
                if merged_ecp:
                    errcode_ptr_targets[v] = set(merged_ecp)
                if merged_echp:
                    errcode_holder_ptr_targets[v] = set(merged_echp)

        def vid_has_tainted_cfg_region(vid: str) -> bool:
            return vid in tainted_cfg_region_vids or any(
                ap in tainted_cfg_region_vids
                for ap in alias_peers.get(vid, set()) | pointee_of.get(vid, set())
            )

        def vid_has_tainted_errcode(vid: str) -> bool:
            return vid in tainted_errcode_vids or any(
                ap in tainted_errcode_vids
                for ap in alias_peers.get(vid, set()) | pointee_of.get(vid, set())
            )

        def mark_cfg_region_taint_on_vid(vid: str) -> None:
            for tv in (
                {vid}
                | alias_peers.get(vid, set())
                | pointee_of.get(vid, set())
            ):
                tainted_cfg_region_vids.add(tv)
                if tv.startswith("pkg:"):
                    _, ppkg, pnm = tv.split(":", 2)
                    mutated_pkg_cfg_region_local.add((ppkg, pnm))
                if tv in param_vid_to_idx:
                    taints_param_cfg_region.add(param_vid_to_idx[tv])
                elif recv_vid_self and tv == recv_vid_self:
                    taints_param_cfg_region.add(-1)

        def mark_errcode_taint_on_vid(vid: str) -> None:
            for tv in (
                {vid}
                | alias_peers.get(vid, set())
                | pointee_of.get(vid, set())
            ):
                tainted_errcode_vids.add(tv)
                if tv.startswith("pkg:"):
                    _, ppkg, pnm = tv.split(":", 2)
                    mutated_pkg_errcode_local.add((ppkg, pnm))
                if tv in param_vid_to_idx:
                    taints_param_errcode.add(param_vid_to_idx[tv])
                elif recv_vid_self and tv == recv_vid_self:
                    taints_param_errcode.add(-1)

        def mark_s3_output_taint_on_vid(vid: str) -> None:
            seed = (
                {vid}
                | alias_peers.get(vid, set())
                | pointee_of.get(vid, set())
            )
            owners: set[str] = set()
            for sv in seed:
                owners.update(s3_derived_owner_vids.get(sv, set()))
            for ov in list(owners):
                owners.update(alias_peers.get(ov, set()))
                owners.update(pointee_of.get(ov, set()))
            for tv in seed | owners:
                tainted_s3_output_vids.add(tv)

        def attach_s3_derived_from_rhs(
            dst_vid: str,
            rhs_expr: list[tuple[str, str]],
            env_r: dict[str, str],
        ) -> None:
            if not rhs_expr:
                return
            owners_found: set[str] = set()
            r_single = extract_lhs_root_ident(rhs_expr)
            cand_nms = set(extract_call_chain_storage_roots(rhs_expr))
            if r_single:
                cand_nms.add(r_single)
            for rnm in cand_nms:
                rvid = env_r.get(rnm)
                if not rvid:
                    continue
                if (
                    rvid in s3_output_vids
                    or rvid in s3_list_item_vids
                    or rvid in s3_common_prefix_vids
                    or rvid in s3_body_vids
                ):
                    owners_found.add(rvid)
                owners_found.update(s3_derived_owner_vids.get(rvid, set()))
            if owners_found:
                s3_derived_owner_vids.setdefault(dst_vid, set()).update(owners_found)
                for ap_o in alias_peers.get(dst_vid, set()):
                    s3_derived_owner_vids.setdefault(ap_o, set()).update(owners_found)

        def build_shadow_maps(
            cur_env: dict[str, str],
        ) -> tuple[dict[str, set[tuple[str, str]]], set[str]]:
            sh: dict[str, set[tuple[str, str]]] = {}
            loc_cfg: set[str] = set()
            for nm, vid in cur_env.items():
                if not vid.startswith("pkg:"):
                    sh[nm] = set(vid_types.get(vid, ()))
                    if vid in aws_cfg_vids and not vid_has_tainted_cfg_region(vid):
                        loc_cfg.add(nm)
            return sh, loc_cfg

        def resolve_std_pkg(ident: str, cur_env: dict[str, str]) -> str | None:
            if ident in cur_env or ident in pkg_all_declared.get(cur_pkg, ()):
                return None
            if ident in fctx.aws_aliases or ident in fctx.repo_imports:
                return None
            return fctx.std_bindings.get(ident)

        def extract_expr_type_fields(
            target_toks: list[tuple[str, str]],
            sh_f: dict[str, set[tuple[str, str]]],
            require_addr_or_mut: bool = False,
        ) -> tuple[set[tuple[str, str, str]], set[str]]:
            cur_t = unwrap_outer_parens(strip_edge_semis(target_toks))
            saw_addr_or_idx = False
            while cur_t:
                if cur_t[0] == ("PUNCT", "&"):
                    saw_addr_or_idx = True
                    cur_t = unwrap_outer_parens(strip_edge_semis(cur_t[1:]))
                    continue
                if cur_t[0] == ("PUNCT", "*"):
                    cur_t = unwrap_outer_parens(strip_edge_semis(cur_t[1:]))
                    continue
                if cur_t[-1] == ("PUNCT", "]") and not is_slice_or_array_type_start(
                    cur_t, 0
                ):
                    ob_f = find_matching_open_delim(cur_t, len(cur_t) - 1, "[", "]")
                    if ob_f > 0:
                        saw_addr_or_idx = True
                        cur_t = unwrap_outer_parens(strip_edge_semis(cur_t[:ob_f]))
                        continue
                break
            out_tf: set[tuple[str, str, str]] = set()
            out_anon: set[str] = set()
            if (
                len(cur_t) >= 3
                and cur_t[-2] == ("PUNCT", ".")
                and cur_t[-1][0] == "IDENT"
            ):
                fld_nm = cur_t[-1][1]
                base_f = strip_generic_instantiation(cur_t[:-2])
                cands_f = expand_receiver_types(
                    infer_expr_named_types(
                        base_f,
                        cur_pkg,
                        fctx,
                        declared_types,
                        var_known_types,
                        func_return_types,
                        sh_f,
                        type_body_map,
                    )
                )
                if cands_f:
                    for tp_f, tn_f in cands_f:
                        if (
                            not require_addr_or_mut
                            or saw_addr_or_idx
                            or any(
                                fnm == fld_nm
                                and type_is_mutable_or_cb(
                                    ftoks, tp_f, ffctx, type_body_map
                                )
                                for fnm, ftoks, ffctx in struct_ordered_fields(
                                    (tp_f, tn_f)
                                )
                            )
                        ):
                            out_tf.add((tp_f, tn_f, fld_nm))
                else:
                    if not require_addr_or_mut or saw_addr_or_idx:
                        out_anon.add(fld_nm)
                    parent_tf, parent_anon = extract_expr_type_fields(
                        base_f, sh_f, require_addr_or_mut=False
                    )
                    out_tf.update(parent_tf)
                    out_anon.update(parent_anon)
            return out_tf, out_anon

        def record_expr_type_field_taint(
            target_toks: list[tuple[str, str]],
            env_f: dict[str, str],
            sh_f: dict[str, set[tuple[str, str]]],
            require_addr_or_mut: bool = False,
            e_sdk_f: bool = True,
            param_origs_f: set[int] | None = None,
        ) -> None:
            tf_hits, anon_hits = extract_expr_type_fields(
                target_toks, sh_f, require_addr_or_mut=require_addr_or_mut
            )
            if e_sdk_f:
                mutated_type_fields.update(tf_hits)
                anon_mutated_val_members.update(anon_hits)
            if param_origs_f:
                for oi_f in param_origs_f:
                    if oi_f >= 0:
                        for tp_f, tn_f, fnm_f in tf_hits:
                            param_mutated_type_fields.add((oi_f, tp_f, tn_f, fnm_f))

        def unwrap_type_conv_expr(
            etoks: list[tuple[str, str]], env_u: dict[str, str]
        ) -> list[tuple[str, str]]:
            cur_u = unwrap_outer_parens(strip_edge_semis(etoks))
            while cur_u and cur_u[-1] == ("PUNCT", ")"):
                op_u = find_matching_open_delim(cur_u, len(cur_u) - 1, "(", ")")
                if op_u <= 0:
                    break
                if op_u >= 2 and cur_u[op_u - 1] == ("PUNCT", "."):
                    pbase_u = extract_primary_before_dot(cur_u, op_u - 1)
                    if len(pbase_u) == op_u - 1 and strip_edge_semis(
                        cur_u[op_u + 1 : -1]
                    ) != [("IDENT", "type")]:
                        cur_u = unwrap_outer_parens(strip_edge_semis(pbase_u))
                        continue
                cal_u = strip_generic_instantiation(unwrap_outer_parens(cur_u[:op_u]))
                args_u = [
                    strip_edge_semis(x)
                    for x in split_top_level(cur_u[op_u + 1 : -1], ("PUNCT", ","))
                    if strip_edge_semis(x)
                ]
                if len(args_u) != 1:
                    break
                is_type_conv = False
                if cal_u and (
                    cal_u[0] == ("PUNCT", "*") or cal_u[0] == ("IDENT", "interface")
                ):
                    is_type_conv = True
                elif len(cal_u) == 1 and cal_u[0][0] == "IDENT":
                    tnm_u = cal_u[0][1]
                    if tnm_u not in env_u and (
                        tnm_u in local_types
                        or (cur_pkg, tnm_u) in declared_types
                        or (
                            tnm_u in ("error", "any")
                            and tnm_u not in pkg_all_declared.get(cur_pkg, ())
                        )
                    ):
                        is_type_conv = True
                elif (
                    len(cal_u) == 3
                    and cal_u[0][0] == "IDENT"
                    and cal_u[1] == ("PUNCT", ".")
                    and cal_u[2][0] == "IDENT"
                    and cal_u[0][1] not in env_u
                ):
                    for tpkg_u in fctx.repo_imports.get(cal_u[0][1], ()):
                        if (tpkg_u, cal_u[2][1]) in declared_types:
                            is_type_conv = True
                if not is_type_conv:
                    break
                cur_u = unwrap_outer_parens(strip_edge_semis(args_u[0]))
            return cur_u

        def propagate_through_field_alias_vid(
            vid_a: str,
            e_sdk_a: bool,
            param_origs_a: set[int] | None = None,
        ) -> None:
            cand_vs = {vid_a} | alias_peers.get(vid_a, set()) | pointee_of.get(vid_a, set())
            for cv_a in cand_vs:
                f_targets = vid_field_targets.get(cv_a)
                if f_targets:
                    if e_sdk_a:
                        mutated_type_fields.update(f_targets)
                    if param_origs_a:
                        for oi_a in param_origs_a:
                            if oi_a >= 0:
                                for tp_a, tn_a, fnm_a in f_targets:
                                    param_mutated_type_fields.add(
                                        (oi_a, tp_a, tn_a, fnm_a)
                                    )
                if e_sdk_a:
                    for cfg_v in cfg_region_ptr_targets.get(cv_a, ()):
                        mark_cfg_region_taint_on_vid(cfg_v)
                    for ht_c, fld_c in cfg_region_holder_ptr_targets.get(cv_a, ()):
                        mutated_field_cfg_region_local.setdefault(ht_c, set()).add(
                            fld_c
                        )
                    for ec_v in errcode_ptr_targets.get(cv_a, ()):
                        mark_errcode_taint_on_vid(ec_v)
                    for ht_e, fld_e in errcode_holder_ptr_targets.get(cv_a, ()):
                        mutated_field_errcode_local.setdefault(ht_e, set()).add(fld_e)
                elif param_origs_a:
                    for cfg_v in cfg_region_ptr_targets.get(cv_a, ()):
                        if cfg_v.startswith("pkg:"):
                            _, pp_c, pn_c = cfg_v.split(":", 2)
                            for oi_c in param_origs_a:
                                if oi_c >= 0:
                                    param_to_pkg_cfg_region_local.add((oi_c, pp_c, pn_c))
                        for tv_c in {cfg_v} | pointee_of.get(cfg_v, set()):
                            if tv_c in param_vid_to_idx:
                                for oi_c in param_origs_a:
                                    if oi_c >= 0:
                                        param_to_cfg_region_local.add(
                                            (param_vid_to_idx[tv_c], oi_c)
                                        )
                    for ht_c, fld_c in cfg_region_holder_ptr_targets.get(cv_a, ()):
                        for oi_c in param_origs_a:
                            if oi_c >= 0:
                                param_mutated_field_cfg_region.add(
                                    (oi_c, ht_c[0], ht_c[1], fld_c)
                                )
                    for ec_v in errcode_ptr_targets.get(cv_a, ()):
                        if ec_v.startswith("pkg:"):
                            _, pp_e, pn_e = ec_v.split(":", 2)
                            for oi_e in param_origs_a:
                                if oi_e >= 0:
                                    param_to_pkg_errcode_local.add((oi_e, pp_e, pn_e))
                        for tv_e in {ec_v} | pointee_of.get(ec_v, set()):
                            if tv_e in param_vid_to_idx:
                                for oi_e in param_origs_a:
                                    if oi_e >= 0:
                                        param_to_errcode_local.add(
                                            (param_vid_to_idx[tv_e], oi_e)
                                        )
                    for ht_e, fld_e in errcode_holder_ptr_targets.get(cv_a, ()):
                        for oi_e in param_origs_a:
                            if oi_e >= 0:
                                param_mutated_field_errcode.add(
                                    (oi_e, ht_e[0], ht_e[1], fld_e)
                                )

        def _extract_base_cfg_or_errcode_target(
            base_toks: list[tuple[str, str]],
            kind: str,
            env_r: dict[str, str],
            sh_r: dict[str, set[tuple[str, str]]],
        ) -> tuple[set[str], set[tuple[tuple[str, str], str]]]:
            vids_out: set[str] = set()
            holders_out: set[tuple[tuple[str, str], str]] = set()
            bt = unwrap_type_conv_expr(base_toks, env_r)
            while bt and bt[0] in (("PUNCT", "&"), ("PUNCT", "*")):
                bt = unwrap_type_conv_expr(bt[1:], env_r)
            if len(bt) == 1 and bt[0][0] == "IDENT":
                bv = env_r.get(bt[0][1])
                if bv:
                    if kind == "Region":
                        if (
                            bv in aws_cfg_vids
                            or (cur_pkg, bt[0][1]) in pkg_aws_config_vars
                            or any(
                                pv in aws_cfg_vids
                                for pv in alias_peers.get(bv, set())
                                | pointee_of.get(bv, set())
                            )
                        ):
                            vids_out.add(bv)
                    else:
                        vids_out.add(bv)
            elif len(bt) >= 3 and bt[-2] == ("PUNCT", ".") and bt[-1][0] == "IDENT":
                hfld = bt[-1][1]
                hts = expand_receiver_types(
                    infer_expr_named_types(
                        bt[:-2],
                        cur_pkg,
                        fctx,
                        declared_types,
                        var_known_types,
                        func_return_types,
                        sh_r,
                        type_body_map,
                    )
                )
                fld_map = aws_config_fields if kind == "Region" else smithy_err_fields
                for ht in hts:
                    if hfld in fld_map.get(ht, ()):
                        holders_out.add((ht, hfld))
            return vids_out, holders_out

        def collect_special_ptr_targets_in_expr(
            expr_toks: list[tuple[str, str]],
            env_r: dict[str, str],
            sh_r: dict[str, set[tuple[str, str]]],
            seen_cl_keys: set[str] | None = None,
        ) -> tuple[
            set[str],
            set[tuple[tuple[str, str], str]],
            set[str],
            set[tuple[tuple[str, str], str]],
            set[tuple[str, str, str]],
        ]:
            cr_vids: set[str] = set()
            cr_holders: set[tuple[tuple[str, str], str]] = set()
            ec_vids: set[str] = set()
            ec_holders: set[tuple[tuple[str, str], str]] = set()
            tf_out: set[tuple[str, str, str]] = set()
            if not expr_toks:
                return cr_vids, cr_holders, ec_vids, ec_holders, tf_out
            seen_cl = set(seen_cl_keys or ())
            rt = unwrap_type_conv_expr(expr_toks, env_r)
            if not rt:
                return cr_vids, cr_holders, ec_vids, ec_holders, tf_out
            tf_d, _ = extract_expr_type_fields(rt, sh_r, require_addr_or_mut=True)
            tf_out.update(tf_d)

            def _merge_sub(
                sub_t: list[tuple[str, str]], sub_env: dict[str, str]
            ) -> None:
                sub_sh, _ = build_shadow_maps(sub_env)
                a, b, c, d, e = collect_special_ptr_targets_in_expr(
                    sub_t, sub_env, sub_sh, seen_cl
                )
                cr_vids.update(a)
                cr_holders.update(b)
                ec_vids.update(c)
                ec_holders.update(d)
                tf_out.update(e)

            if rt[0] == ("PUNCT", "&"):
                in_rt = unwrap_type_conv_expr(rt[1:], env_r)
                if (
                    len(in_rt) >= 3
                    and in_rt[-2] == ("PUNCT", ".")
                    and in_rt[-1][0] == "IDENT"
                ):
                    fnm_a = in_rt[-1][1]
                    if fnm_a == "Region":
                        vs, hs = _extract_base_cfg_or_errcode_target(
                            in_rt[:-2], "Region", env_r, sh_r
                        )
                        cr_vids.update(vs)
                        cr_holders.update(hs)
                    elif fnm_a == "Code":
                        vs, hs = _extract_base_cfg_or_errcode_target(
                            in_rt[:-2], "Code", env_r, sh_r
                        )
                        ec_vids.update(vs)
                        ec_holders.update(hs)
                    return cr_vids, cr_holders, ec_vids, ec_holders, tf_out

            i_p = 0
            n_p = len(rt)
            while i_p < n_p:
                tk_p = rt[i_p]
                if tk_p == ("IDENT", "func") and i_p + 1 < n_p:
                    _, nxt_ft = consume_one_type(rt, i_p)
                    if nxt_ft < n_p and rt[nxt_ft] == ("PUNCT", "{"):
                        cb_p = find_matching_brace(rt, nxt_ft)
                        _merge_sub(rt[nxt_ft + 1 : cb_p], env_r)
                        i_p = cb_p + 1
                        continue
                if tk_p == ("PUNCT", "&") and i_p + 1 < n_p:
                    j_p = i_p + 1
                    while j_p < n_p and rt[j_p] not in (
                        ("PUNCT", ","),
                        ("PUNCT", ";"),
                        ("PUNCT", ":"),
                        ("PUNCT", "}"),
                        ("PUNCT", "]"),
                        ("PUNCT", ")"),
                    ):
                        if rt[j_p] == ("PUNCT", "("):
                            j_p = find_matching_delim(rt, j_p, "(", ")") + 1
                        elif rt[j_p] == ("PUNCT", "["):
                            j_p = find_matching_delim(rt, j_p, "[", "]") + 1
                        elif rt[j_p] == ("PUNCT", "{"):
                            j_p = find_matching_brace(rt, j_p) + 1
                        else:
                            j_p += 1
                    if j_p > i_p + 1 and not (i_p == 0 and j_p == n_p):
                        _merge_sub(rt[i_p:j_p], env_r)
                        i_p = j_p
                        continue
                if tk_p == ("PUNCT", "{"):
                    cb_l = find_matching_brace(rt, i_p)
                    for el_l in split_top_level(rt[i_p + 1 : cb_l], ("PUNCT", ",")):
                        el_c = strip_edge_semis(el_l)
                        if not el_c:
                            continue
                        kv_l = split_top_level(el_c, ("PUNCT", ":"))
                        val_l = strip_edge_semis(kv_l[1]) if len(kv_l) == 2 else el_c
                        _merge_sub(val_l, env_r)
                    i_p = cb_l + 1
                    continue
                if tk_p == ("PUNCT", "("):
                    cp_l = find_matching_delim(rt, i_p, "(", ")")
                    cal_p = strip_generic_instantiation(unwrap_outer_parens(rt[:i_p]))
                    cargs_p = [
                        strip_edge_semis(a)
                        for a in split_top_level(rt[i_p + 1 : cp_l], ("PUNCT", ","))
                        if strip_edge_semis(a)
                    ]
                    for ca_p in cargs_p:
                        _merge_sub(ca_p, env_r)
                    if cal_p:
                        for fk_p in resolve_callee_fkeys(cal_p, env_r, sh_r):
                            for pi_cr in func_returns_param_cfg_region_ptr.get(fk_p, ()):
                                arg_src = (
                                    cal_p[:-2]
                                    if (
                                        pi_cr == -1
                                        and len(cal_p) >= 3
                                        and cal_p[-2] == ("PUNCT", ".")
                                    )
                                    else (
                                        cargs_p[pi_cr]
                                        if 0 <= pi_cr < len(cargs_p)
                                        else None
                                    )
                                )
                                if arg_src is not None:
                                    vs, hs = _extract_base_cfg_or_errcode_target(
                                        arg_src, "Region", env_r, sh_r
                                    )
                                    cr_vids.update(vs)
                                    cr_holders.update(hs)
                            for pi_ec in func_returns_param_errcode_ptr.get(fk_p, ()):
                                arg_src = (
                                    cal_p[:-2]
                                    if (
                                        pi_ec == -1
                                        and len(cal_p) >= 3
                                        and cal_p[-2] == ("PUNCT", ".")
                                    )
                                    else (
                                        cargs_p[pi_ec]
                                        if 0 <= pi_ec < len(cargs_p)
                                        else None
                                    )
                                )
                                if arg_src is not None:
                                    vs, hs = _extract_base_cfg_or_errcode_target(
                                        arg_src, "Code", env_r, sh_r
                                    )
                                    ec_vids.update(vs)
                                    ec_holders.update(hs)
                    i_p = cp_l + 1
                    continue
                if tk_p[0] == "IDENT" and not (
                    i_p > 0 and rt[i_p - 1] == ("PUNCT", ".")
                ):
                    if not (i_p + 1 < n_p and rt[i_p + 1] == ("PUNCT", ":")):
                        is_plain_val_proj = (
                            i_p + 2 < n_p
                            and rt[i_p + 1] == ("PUNCT", ".")
                            and rt[i_p + 2] in (("IDENT", "Region"), ("IDENT", "Code"))
                            and not (i_p > 0 and rt[i_p - 1] == ("PUNCT", "&"))
                        )
                        if not is_plain_val_proj:
                            r_vid = env_r.get(tk_p[1])
                            if r_vid:
                                for cv_p in (
                                    {r_vid}
                                    | alias_peers.get(r_vid, set())
                                    | pointee_of.get(r_vid, set())
                                ):
                                    cr_vids.update(cfg_region_ptr_targets.get(cv_p, ()))
                                    cr_holders.update(
                                        cfg_region_holder_ptr_targets.get(cv_p, ())
                                    )
                                    ec_vids.update(errcode_ptr_targets.get(cv_p, ()))
                                    ec_holders.update(
                                        errcode_holder_ptr_targets.get(cv_p, ())
                                    )
                                    tf_out.update(vid_field_targets.get(cv_p, ()))
                                    for _, cbody_p, cenv_p, ckey_p in var_closures.get(
                                        cv_p, ()
                                    ):
                                        if ckey_p not in seen_cl:
                                            seen_cl.add(ckey_p)
                                            _merge_sub(cbody_p, cenv_p)
                i_p += 1
            return cr_vids, cr_holders, ec_vids, ec_holders, tf_out

        def apply_special_ptr_write_from_expr(
            ptr_expr: list[tuple[str, str]],
            env_w: dict[str, str],
            sh_w: dict[str, set[tuple[str, str]]],
            is_sdk_w: bool,
            origs_w: set[int],
        ) -> None:
            cr_vs, cr_hs, ec_vs, ec_hs, tf_ws = collect_special_ptr_targets_in_expr(
                ptr_expr, env_w, sh_w
            )
            if is_sdk_w:
                for cv in cr_vs:
                    mark_cfg_region_taint_on_vid(cv)
                for ht_c, fld_c in cr_hs:
                    mutated_field_cfg_region_local.setdefault(ht_c, set()).add(fld_c)
                for ev in ec_vs:
                    mark_errcode_taint_on_vid(ev)
                for ht_e, fld_e in ec_hs:
                    mutated_field_errcode_local.setdefault(ht_e, set()).add(fld_e)
                mutated_type_fields.update(tf_ws)
            if origs_w:
                for cv in cr_vs:
                    if cv.startswith("pkg:"):
                        _, pp_c, pn_c = cv.split(":", 2)
                        for oi in origs_w:
                            if oi >= 0:
                                param_to_pkg_cfg_region_local.add((oi, pp_c, pn_c))
                    for tv_c in {cv} | alias_peers.get(cv, set()) | pointee_of.get(cv, set()):
                        if tv_c in param_vid_to_idx:
                            for oi in origs_w:
                                if oi >= 0:
                                    param_to_cfg_region_local.add((param_vid_to_idx[tv_c], oi))
                for ht_c, fld_c in cr_hs:
                    for oi in origs_w:
                        if oi >= 0:
                            param_mutated_field_cfg_region.add((oi, ht_c[0], ht_c[1], fld_c))
                for ev in ec_vs:
                    if ev.startswith("pkg:"):
                        _, pp_e, pn_e = ev.split(":", 2)
                        for oi in origs_w:
                            if oi >= 0:
                                param_to_pkg_errcode_local.add((oi, pp_e, pn_e))
                    for tv_e in {ev} | alias_peers.get(ev, set()) | pointee_of.get(ev, set()):
                        if tv_e in param_vid_to_idx:
                            for oi in origs_w:
                                if oi >= 0:
                                    param_to_errcode_local.add((param_vid_to_idx[tv_e], oi))
                for ht_e, fld_e in ec_hs:
                    for oi in origs_w:
                        if oi >= 0:
                            param_mutated_field_errcode.add((oi, ht_e[0], ht_e[1], fld_e))
                for tp_w, tn_w, fnm_w in tf_ws:
                    for oi in origs_w:
                        if oi >= 0:
                            param_mutated_type_fields.add((oi, tp_w, tn_w, fnm_w))

        def attach_field_alias_from_rhs(
            dst_vid: str,
            rhs_expr: list[tuple[str, str]],
            env_r: dict[str, str],
            sh_r: dict[str, set[tuple[str, str]]],
        ) -> None:
            cr_vs, cr_hs, ec_vs, ec_hs, tf_ws = collect_special_ptr_targets_in_expr(
                rhs_expr, env_r, sh_r
            )
            for tvid in {dst_vid} | alias_peers.get(dst_vid, set()):
                if tf_ws:
                    vid_field_targets.setdefault(tvid, set()).update(tf_ws)
                if cr_vs:
                    cfg_region_ptr_targets.setdefault(tvid, set()).update(cr_vs)
                if cr_hs:
                    cfg_region_holder_ptr_targets.setdefault(tvid, set()).update(cr_hs)
                if ec_vs:
                    errcode_ptr_targets.setdefault(tvid, set()).update(ec_vs)
                if ec_hs:
                    errcode_holder_ptr_targets.setdefault(tvid, set()).update(ec_hs)

        def is_known_method_value_expr(
            expr_toks: list[tuple[str, str]],
            env_lookup: dict[str, str],
            sh_lookup: dict[str, set[tuple[str, str]]],
        ) -> bool:
            et = unwrap_outer_parens(strip_edge_semis(expr_toks))
            if len(et) < 3 or et[-2] != ("PUNCT", ".") or et[-1][0] != "IDENT":
                return False
            mn = et[-1][1]
            rp = strip_generic_instantiation(et[:-2])
            if is_non_method_pkg_prefix(rp, env_lookup) or expr_may_be_interface(
                rp, env_lookup
            ):
                return False
            cands = infer_expr_named_types(
                rp,
                cur_pkg,
                fctx,
                declared_types,
                var_known_types,
                func_return_types,
                sh_lookup,
                type_body_map,
            )
            if not cands or bool(cands & iface_or_err_types):
                return False
            exp_cands = expand_receiver_types(cands)
            return any((rn_p, rn_t, mn) in func_has_body for rn_p, rn_t in exp_cands)

        def expr_non_method_storage_roots(
            expr_toks: list[tuple[str, str]],
            env_lookup: dict[str, str],
            sh_lookup: dict[str, set[tuple[str, str]]],
        ) -> list[str]:
            et = unwrap_outer_parens(strip_edge_semis(expr_toks))
            if not et:
                return []
            if is_known_method_value_expr(et, env_lookup, sh_lookup):
                return []
            if et[-1] == ("PUNCT", "}") and et[0] != ("IDENT", "func"):
                ob_c = find_matching_open_delim(et, len(et) - 1, "{", "}")
                if ob_c >= 0:
                    out_c: list[str] = list(extract_addr_targets(et))
                    for elem_c in split_top_level(et[ob_c + 1 : -1], ("PUNCT", ",")):
                        ec = strip_edge_semis(elem_c)
                        if not ec:
                            continue
                        kv_c = split_top_level(ec, ("PUNCT", ":"))
                        val_c = strip_edge_semis(kv_c[1]) if len(kv_c) == 2 else ec
                        out_c.extend(
                            expr_non_method_storage_roots(val_c, env_lookup, sh_lookup)
                        )
                    return out_c
            return extract_call_chain_storage_roots(et)

        def record_taint_on_vid(
            vid: str,
            e_sdk: bool,
            e_prm: bool,
            sdk_set: set[str],
            prm_set: set[str],
            propagate_aliases: bool = False,
            suppress_mutable_param_escape: bool = False,
        ) -> None:
            nonlocal mutates_ptr_sdk
            targets = [vid]
            if propagate_aliases:
                targets.extend(alias_peers.get(vid, ()))
            for tvid in targets:
                if e_sdk:
                    sdk_set.add(tvid)
                    if tvid.startswith("pkg:"):
                        _, ppkg, pnm = tvid.split(":", 2)
                        mutated_pkg_sdk.add((ppkg, pnm))
                    if (
                        not suppress_mutable_param_escape
                        and tvid in mutable_param_vids
                        and tvid not in init_sdk
                    ):
                        mutates_ptr_sdk = True
                if e_prm:
                    prm_set.add(tvid)
                    if tvid.startswith("pkg:"):
                        _, ppkg, pnm = tvid.split(":", 2)
                        param_pkg_vars.add((ppkg, pnm))

        def parse_closure_sig_slots(
            sig_toks: list[tuple[str, str]],
        ) -> tuple[
            set[str],
            list[tuple[str | None, list[tuple[str, str]]]],
            list[tuple[str | None, list[tuple[str, str]]]],
        ]:
            j = 1
            ctp = set(bound_tp)
            if j < len(sig_toks) and sig_toks[j] == ("PUNCT", "["):
                cb = find_matching_delim(sig_toks, j, "[", "]")
                _, tp_sl = extract_paren_param_slots(
                    sig_toks[j + 1 : cb], always_named=True
                )
                ctp.update(nm for nm, _ in tp_sl if nm)
                j = cb + 1
            c_pslots: list[tuple[str | None, list[tuple[str, str]]]] = []
            c_rslots: list[tuple[str | None, list[tuple[str, str]]]] = []
            if j < len(sig_toks) and sig_toks[j] == ("PUNCT", "("):
                cp = find_matching_delim(sig_toks, j, "(", ")")
                _, c_pslots = extract_paren_param_slots(sig_toks[j + 1 : cp])
                _, c_rslots = extract_result_slots(sig_toks[cp + 1 :])
            return ctp, c_pslots, c_rslots

        def exec_closure_in_caller(
            sig_toks: list[tuple[str, str]],
            cbody_toks: list[tuple[str, str]],
            closure_env: dict[str, str],
            call_args: list[list[tuple[str, str]]],
            caller_env: dict[str, str],
            cscope_key: str,
            sdk_set: set[str],
            prm_set: set[str],
            extra_arg_taints: list[tuple[bool, bool]] | None = None,
        ) -> None:
            _, c_pslots, c_rslots = parse_closure_sig_slots(sig_toks)
            exec_env = dict(closure_env)
            caller_sh, _ = build_shadow_maps(caller_env)
            for cr_nm, _ in c_rslots:
                if cr_nm and cr_nm != "_":
                    exec_env[cr_nm] = f"loc:{cscope_key}.res:{cr_nm}"
            arg_evals = [eval_expr(a, caller_env, sdk_set, prm_set) for a in call_args]
            if extra_arg_taints:
                for idx_a in range(min(len(arg_evals), len(extra_arg_taints))):
                    arg_evals[idx_a] = (
                        arg_evals[idx_a][0] or extra_arg_taints[idx_a][0],
                        arg_evals[idx_a][1] or extra_arg_taints[idx_a][1],
                    )
                if not arg_evals:
                    arg_evals = list(extra_arg_taints)
            is_multi_unpack = (
                len(call_args) == 1
                and len(c_pslots) > 1
                and unwrap_outer_parens(call_args[0])[-1:] == [("PUNCT", ")")]
            )
            for idx_p, (pname, ptype) in enumerate(c_pslots):
                if not pname or pname == "_":
                    continue
                pvid = f"loc:{cscope_key}.arg:{pname}"
                exec_env[pname] = pvid
                prefs = resolve_named_type_refs(ptype, cur_pkg, fctx)
                if prefs:
                    vid_types[pvid] = prefs
                if type_tokens_may_be_interface(
                    ptype, cur_pkg, fctx, iface_or_err_types, type_body_map, local_types
                ):
                    iface_vids.add(pvid)
                is_var_p = strip_edge_semis(ptype)[:1] == [("PUNCT", "...")]
                if is_multi_unpack:
                    bound_cargs = [call_args[0]]
                    a_s, a_p = arg_evals[0] if arg_evals else (False, False)
                elif is_var_p:
                    bound_cargs = call_args[idx_p:]
                    a_s = any(x[0] for x in arg_evals[idx_p:])
                    a_p = any(x[1] for x in arg_evals[idx_p:])
                elif idx_p < len(call_args):
                    bound_cargs = [call_args[idx_p]]
                    a_s, a_p = arg_evals[idx_p] if idx_p < len(arg_evals) else (False, False)
                else:
                    bound_cargs = []
                    a_s, a_p = (
                        extra_arg_taints[idx_p]
                        if (extra_arg_taints and idx_p < len(extra_arg_taints))
                        else (False, False)
                    )
                for ca_i, ca in enumerate(bound_cargs):
                    for anm in extract_addr_targets(ca):
                        avid = caller_env.get(anm)
                        if avid:
                            pointee_of.setdefault(pvid, set()).add(avid)
                    if not is_known_method_value_expr(ca, caller_env, caller_sh):
                        for anm in extract_shared_storage_roots(ca):
                            avid = caller_env.get(anm)
                            if avid:
                                link_aliases(pvid, avid)
                    attach_field_alias_from_rhs(pvid, ca, caller_env, caller_sh)
                    attach_expr_closures_to_vid(
                        pvid,
                        ca,
                        caller_env,
                        caller_env,
                        caller_sh,
                        f"{cscope_key}.carg@{idx_p}_{ca_i}",
                        propagate_aliases=True,
                    )
                record_taint_on_vid(pvid, a_s, a_p, sdk_set, prm_set)
            saved_outer_defers = dict(active_defers)
            active_defers.clear()
            try:
                walk_stmts(
                    cbody_toks,
                    exec_env,
                    0,
                    f"{cscope_key}.exec",
                    sdk_set,
                    prm_set,
                    in_immediate_closure=True,
                )
                guard_d = 0
                while active_defers and guard_d < 16:
                    guard_d += 1
                    frame_defers = list(active_defers.items())
                    active_defers.clear()
                    for dkey_f, (
                        dst_f,
                        denv_f,
                        rt_f,
                        rcls_f,
                        rfts_f,
                    ) in reversed(frame_defers):
                        run_single_defer(
                            dst_f,
                            denv_f,
                            dkey_f,
                            rt_f,
                            rcls_f,
                            rfts_f,
                            sdk_set,
                            prm_set,
                        )
            finally:
                active_defers.clear()
                active_defers.update(saved_outer_defers)

        def eval_closure_expr(
            sig_toks: list[tuple[str, str]],
            cbody_toks: list[tuple[str, str]],
            closure_env: dict[str, str],
            cscope_key: str,
            sdk_set: set[str],
            prm_set: set[str],
        ) -> tuple[bool, bool]:
            nonlocal panics_sdk, mutates_ptr_sdk
            eval_guard = (cscope_key, frozenset(sdk_set), frozenset(prm_set))
            if eval_guard in active_eval_ckeys:
                return False, False
            active_eval_ckeys.add(eval_guard)
            try:
                ctp, c_pslots, c_rslots = parse_closure_sig_slots(sig_toks)
                cur_mut_map = {
                    pv: pi
                    for pv, pi in param_vid_to_idx.items()
                    if pv in mutable_param_vids
                }
                cap_info_out: dict[str, object] = {}
                (
                    c_leak,
                    c_pass,
                    c_any_sdk,
                    c_any_prm,
                    c_ptr_mut,
                    c_cb_sdk,
                    c_pan,
                    c_pkg_s,
                    c_pkg_p,
                    c_inv_p,
                    c_ret_ft,
                    c_wpkg_ft,
                    c_p2pkg_cb,
                    c_p2prm_cb,
                    c_mut_outer,
                ) = analyze_func_body(
                    cur_pkg,
                    None,
                    None,
                    ctp,
                    c_pslots,
                    c_rslots,
                    cbody_toks,
                    fctx,
                    all_val_members,
                    all_fn_members,
                    scope_prefix=cscope_key,
                    outer_env_init=closure_env,
                    outer_var_types=vid_types,
                    outer_aws_cfg_vids=aws_cfg_vids,
                    outer_smithy_err_vids=smithy_err_vids,
                    outer_sdk_init=set(sdk_set),
                    outer_prm_init=set(prm_set),
                    outer_local_types=local_types,
                    outer_local_leaky_types=local_leaky_types,
                    outer_mut_param_map=cur_mut_map,
                    outer_func_targets=var_func_targets,
                    outer_closures=var_closures,
                    outer_alias_peers=alias_peers,
                    outer_pointee_of=pointee_of,
                    outer_active_closure_vids=active_closure_vids,
                    outer_active_eval_ckeys=active_eval_ckeys,
                    outer_active_fkey_states=active_fkey_states,
                    outer_active_fkey_depth=active_fkey_depth,
                    outer_vid_field_targets=vid_field_targets,
                    outer_tainted_cfg_region_vids=tainted_cfg_region_vids,
                    outer_tainted_errcode_vids=tainted_errcode_vids,
                    outer_s3_output_vids=s3_output_vids,
                    outer_s3_list_item_vids=s3_list_item_vids,
                    outer_s3_common_prefix_vids=s3_common_prefix_vids,
                    outer_s3_body_vids=s3_body_vids,
                    outer_tainted_s3_output_vids=tainted_s3_output_vids,
                    closure_cap_out=cap_info_out,
                )
                c_cfk = cap_info_out.get("called_fkeys")
                if isinstance(c_cfk, set) and c_cfk:
                    called_fkeys.update(c_cfk)
                c_mtf = cap_info_out.get("mutated_type_fields")
                if isinstance(c_mtf, set) and c_mtf:
                    mutated_type_fields.update(c_mtf)
                c_amtf = cap_info_out.get("anon_mutated_val_members")
                if isinstance(c_amtf, set) and c_amtf:
                    anon_mutated_val_members.update(c_amtf)
                c_pkg_cr = cap_info_out.get("mutated_pkg_cfg_region")
                if isinstance(c_pkg_cr, set) and c_pkg_cr:
                    mutated_pkg_cfg_region_local.update(c_pkg_cr)
                c_fld_cr = cap_info_out.get("mutated_field_cfg_region")
                if isinstance(c_fld_cr, dict) and c_fld_cr:
                    for hk_c, hv_c in c_fld_cr.items():
                        mutated_field_cfg_region_local.setdefault(hk_c, set()).update(
                            hv_c
                        )
                c_pkg_ec = cap_info_out.get("mutated_pkg_errcode")
                if isinstance(c_pkg_ec, set) and c_pkg_ec:
                    mutated_pkg_errcode_local.update(c_pkg_ec)
                cl_fkey = (cur_pkg, "#cl", cscope_key)
                func_has_body.add(cl_fkey)
                c_p2tf = cap_info_out.get("param_mutated_type_fields")
                if isinstance(c_p2tf, set) and c_p2tf:
                    func_param_to_type_fields.setdefault(cl_fkey, set()).update(c_p2tf)
                c_p2mp = cap_info_out.get("param_to_mut_param")
                if isinstance(c_p2mp, set) and c_p2mp:
                    func_param_to_mut_param.setdefault(cl_fkey, set()).update(c_p2mp)
                if (
                    c_pslots
                    and strip_edge_semis(c_pslots[-1][1])[:1] == [("PUNCT", "...")]
                ):
                    variadic_param_idx[cl_fkey] = len(c_pslots) - 1
                if c_pkg_p:
                    param_to_pkg_var_funcs.setdefault(cl_fkey, set()).update(c_pkg_p)
                if c_inv_p:
                    func_invokes_params.setdefault(cl_fkey, set()).update(c_inv_p)
                if c_ret_ft:
                    func_returned_targets.setdefault(cl_fkey, set()).update(c_ret_ft)
                if c_p2pkg_cb:
                    func_param_to_pkg_callable.setdefault(cl_fkey, set()).update(
                        c_p2pkg_cb
                    )
                if c_p2prm_cb:
                    func_param_to_param_callable.setdefault(cl_fkey, set()).update(
                        c_p2prm_cb
                    )
                c_inv_cap = cap_info_out.get("invoked_cap_params")
                if isinstance(c_inv_cap, set) and c_inv_cap:
                    closure_invokes_cap_params.setdefault(cl_fkey, set()).update(
                        c_inv_cap
                    )
                c_cap_pkg = cap_info_out.get("cap_param_to_pkg_cb")
                if isinstance(c_cap_pkg, set) and c_cap_pkg:
                    closure_cap_param_to_pkg_callable.setdefault(
                        cl_fkey, set()
                    ).update(c_cap_pkg)
                c_wcap_pkg = cap_info_out.get("pkg_cap_closures")
                if isinstance(c_wcap_pkg, set) and c_wcap_pkg:
                    func_writes_cap_closure_to_pkg.setdefault(cl_fkey, set()).update(
                        c_wcap_pkg
                    )
                c_wcap_prm = cap_info_out.get("param_cap_closures")
                if isinstance(c_wcap_prm, set) and c_wcap_prm:
                    func_writes_cap_closure_to_param.setdefault(cl_fkey, set()).update(
                        c_wcap_prm
                    )
                c_mut_vids = cap_info_out.get("mutated_outer_vids")
                if isinstance(c_mut_vids, set) and c_mut_vids:
                    closure_mut_outer_vids[cscope_key] = set(c_mut_vids)
                if c_mut_outer:
                    closure_mut_outer_params[cscope_key] = set(c_mut_outer)
                if c_ptr_mut:
                    ptr_mutating_sdk_funcs.add(cl_fkey)
                if c_cb_sdk:
                    cb_invoking_sdk_funcs.add(cl_fkey)
                if c_pan:
                    panicking_sdk_funcs.add(cl_fkey)
                    panics_sdk = True
                if bool(c_rslots) and c_any_sdk:
                    tainted_ret_funcs.add(cl_fkey)
                if bool(c_rslots) and c_any_prm:
                    passthrough_ret_funcs.add(cl_fkey)
                if (bool(c_rslots) and c_leak) or c_ptr_mut or c_cb_sdk or c_pan:
                    leaky_err_funcs.add(cl_fkey)
                mutated_pkg_sdk.update(c_pkg_s)
                param_pkg_vars.update(c_pkg_p)
                for wk, wv in c_wpkg_ft.items():
                    written_pkg_func_targets.setdefault(wk, set()).update(wv)
                tmp_sdk = set(sdk_set)
                tmp_prm = set(prm_set)
                walk_stmts(
                    cbody_toks,
                    dict(closure_env),
                    0,
                    f"{cscope_key}.capcheck",
                    tmp_sdk,
                    tmp_prm,
                    in_immediate_closure=True,
                )
                if any(
                    mp in tmp_sdk and mp not in init_sdk for mp in mutable_param_vids
                ):
                    mutates_ptr_sdk = True
                    c_ptr_mut = True
                return (
                    c_leak or c_any_sdk or c_ptr_mut or c_cb_sdk or c_pan
                ), (c_pass or c_any_prm)
            finally:
                active_eval_ckeys.discard(eval_guard)

        def record_param_cb_invocation(
            cb_idx: int,
            call_args: list[list[tuple[str, str]]],
            cur_env: dict[str, str],
            sdk_set: set[str],
            prm_set: set[str],
            extra_arg_taints: list[tuple[bool, bool]] | None = None,
        ) -> None:
            nonlocal calls_param_cb_sdk, calls_param_cb_prm
            specs: list[tuple[bool, bool, tuple[int, ...]]] = []
            any_s = False
            any_p = False
            for idx_a, ia in enumerate(call_args):
                ia_s, ia_p = eval_expr(ia, cur_env, sdk_set, prm_set)
                if extra_arg_taints and idx_a < len(extra_arg_taints):
                    ia_s = ia_s or extra_arg_taints[idx_a][0]
                    ia_p = ia_p or extra_arg_taints[idx_a][1]
                if ia_s:
                    any_s = True
                if ia_p:
                    any_p = True
                origs = tuple(sorted(expr_param_origins(ia, cur_env)))
                specs.append((ia_s, ia_p or bool(origs), origs))
            if extra_arg_taints and not call_args:
                for es, ep in extra_arg_taints:
                    if es:
                        any_s = True
                    if ep:
                        any_p = True
                    specs.append((es, ep, ()))
            invoked_param_calls.add((cb_idx, tuple(specs)))
            for pv, pi in param_vid_to_idx.items():
                if pi == cb_idx and pv in cb_param_vids:
                    if any_s:
                        calls_param_cb_sdk = True
                    if any_p:
                        calls_param_cb_prm = True

        def record_cap_param_cb_invocation(
            cap_idx: int,
            call_args: list[list[tuple[str, str]]],
            cur_env: dict[str, str],
            sdk_set: set[str],
            prm_set: set[str],
            extra_arg_taints: list[tuple[bool, bool]] | None = None,
        ) -> None:
            specs: list[tuple[bool, bool, tuple[int, ...]]] = []
            for idx_a, ia in enumerate(call_args):
                ia_s, ia_p = eval_expr(ia, cur_env, sdk_set, prm_set)
                if extra_arg_taints and idx_a < len(extra_arg_taints):
                    ia_s = ia_s or extra_arg_taints[idx_a][0]
                    ia_p = ia_p or extra_arg_taints[idx_a][1]
                origs = tuple(sorted(expr_param_origins(ia, cur_env)))
                specs.append((ia_s, ia_p or bool(origs), origs))
            if extra_arg_taints and not call_args:
                for es, ep in extra_arg_taints:
                    specs.append((es, ep, ()))
            invoked_cap_param_calls.add((cap_idx, tuple(specs)))

        def is_non_method_pkg_prefix(
            r_toks: list[tuple[str, str]], cur_env: dict[str, str]
        ) -> bool:
            r_u = unwrap_outer_parens(strip_edge_semis(r_toks))
            if not r_u:
                return False
            if len(r_u) == 1 and r_u[0][0] == "IDENT":
                ident = r_u[0][1]
                return (
                    ident not in cur_env
                    and ident not in pkg_all_declared.get(cur_pkg, ())
                    and ident not in local_types
                )
            if r_u[-1] == ("PUNCT", ")"):
                op_r = find_matching_open_delim(r_u, len(r_u) - 1, "(", ")")
                if op_r > 0:
                    cal_r = strip_generic_instantiation(unwrap_outer_parens(r_u[:op_r]))
                    if (
                        len(cal_r) == 3
                        and cal_r[1] == ("PUNCT", ".")
                        and cal_r[0][0] == "IDENT"
                    ):
                        p_nm = cal_r[0][1]
                        return (
                            p_nm not in cur_env
                            and p_nm not in pkg_all_declared.get(cur_pkg, ())
                            and p_nm not in local_types
                            and p_nm not in fctx.repo_imports
                        )
            return False

        def is_s3_sdk_data_expr(
            r_toks: list[tuple[str, str]], env_lookup: dict[str, str]
        ) -> bool:
            r_rt = extract_lhs_root_ident(r_toks)
            if not r_rt:
                return False
            r_vid = env_lookup.get(r_rt)
            return bool(
                r_vid
                and (
                    r_vid in s3_output_vids
                    or r_vid in s3_list_item_vids
                    or r_vid in s3_common_prefix_vids
                    or r_vid in s3_body_vids
                )
            )

        def expr_has_tainted_cfg_region(
            arg_toks: list[tuple[str, str]],
            env_lookup: dict[str, str],
            sh_lookup: dict[str, set[tuple[str, str]]],
            sdk_set: set[str],
            prm_set: set[str],
        ) -> tuple[bool, set[int]]:
            at = unwrap_type_conv_expr(arg_toks, env_lookup)
            while at and at[0] in (("PUNCT", "&"), ("PUNCT", "*"), ("PUNCT", "<-")):
                at = unwrap_type_conv_expr(at[1:], env_lookup)
            if at and at[-1] == ("PUNCT", "]") and not is_slice_or_array_type_start(at, 0):
                ob_cr_i = find_matching_open_delim(at, len(at) - 1, "[", "]")
                if ob_cr_i > 0:
                    return expr_has_tainted_cfg_region(
                        at[:ob_cr_i], env_lookup, sh_lookup, sdk_set, prm_set
                    )
            if not at:
                return False, set()
            if len(at) == 1 and at[0][0] == "IDENT":
                nm_a = at[0][1]
                avid = env_lookup.get(nm_a)
                if avid:
                    if vid_has_tainted_cfg_region(avid):
                        return True, set()
                    p_origs: set[int] = set()
                    for cv_a in {avid} | alias_peers.get(avid, set()) | pointee_of.get(
                        avid, set()
                    ):
                        if cv_a in aws_cfg_vids and cv_a in param_vid_to_idx:
                            p_origs.add(param_vid_to_idx[cv_a])
                    return False, p_origs
                if (cur_pkg, nm_a) in tainted_pkg_cfg_region or (
                    cur_pkg,
                    nm_a,
                ) in mutated_pkg_cfg_region_local:
                    return True, set()
            is_lit, reg_val, _ = extract_aws_config_comp_lit_region(
                at,
                cur_pkg,
                fctx,
                pkg_all_declared,
                aws_config_aliases,
                set(sh_lookup.keys()),
            )
            if is_lit and reg_val is not None:
                rs_l, rp_l = eval_expr(reg_val, env_lookup, sdk_set, prm_set)
                return rs_l, (expr_param_origins(reg_val, env_lookup) if rp_l else set())
            if at[-1] == ("PUNCT", ")"):
                op_cr = find_matching_open_delim(at, len(at) - 1, "(", ")")
                if op_cr > 0:
                    cal_cr = strip_generic_instantiation(unwrap_outer_parens(at[:op_cr]))
                    args_cr = [
                        strip_edge_semis(x)
                        for x in split_top_level(at[op_cr + 1 : -1], ("PUNCT", ","))
                        if strip_edge_semis(x)
                    ]
                    out_cr_o: set[int] = set()
                    for fk_cr in resolve_callee_fkeys(cal_cr, env_lookup, sh_lookup):
                        if fk_cr in func_returns_tainted_cfg_region:
                            return True, set()
                        for pi_cr in func_param_to_ret_cfg_region.get(fk_cr, ()):
                            if 0 <= pi_cr < len(args_cr):
                                as_cr, ap_cr = eval_expr(
                                    args_cr[pi_cr], env_lookup, sdk_set, prm_set
                                )
                                if as_cr:
                                    return True, set()
                                if ap_cr:
                                    out_cr_o.update(
                                        expr_param_origins(args_cr[pi_cr], env_lookup)
                                    )
                                sub_b, sub_o = expr_has_tainted_cfg_region(
                                    args_cr[pi_cr],
                                    env_lookup,
                                    sh_lookup,
                                    sdk_set,
                                    prm_set,
                                )
                                if sub_b:
                                    return True, set()
                                out_cr_o.update(sub_o)
                    if out_cr_o:
                        return False, out_cr_o
            if len(at) >= 3 and at[-2] == ("PUNCT", ".") and at[-1][0] == "IDENT":
                fld_a = at[-1][1]
                hts = expand_receiver_types(
                    infer_expr_named_types(
                        at[:-2],
                        cur_pkg,
                        fctx,
                        declared_types,
                        var_known_types,
                        func_return_types,
                        sh_lookup,
                        type_body_map,
                    )
                )
                for ht in hts:
                    if fld_a in tainted_field_cfg_region.get(
                        ht, ()
                    ) or fld_a in mutated_field_cfg_region_local.get(ht, ()):
                        return True, set()
            return False, set()

        def extract_errcode_lit_taint(
            expr_toks: list[tuple[str, str]],
            env_lookup: dict[str, str],
            sh_lookup: dict[str, set[tuple[str, str]]],
            sdk_set: set[str],
            prm_set: set[str],
        ) -> tuple[bool, set[int]]:
            et = unwrap_outer_parens(strip_edge_semis(expr_toks))
            if et and et[0] == ("PUNCT", "&"):
                et = unwrap_outer_parens(strip_edge_semis(et[1:]))
            if not et or et[-1] != ("PUNCT", "}"):
                return False, set()
            ob = find_matching_open_delim(et, len(et) - 1, "{", "}")
            if ob <= 0:
                return False, set()
            ctype = strip_edge_semis(et[:ob])
            is_gen_err = is_smithy_generic_api_error_lit(
                ctype, cur_pkg, fctx, pkg_all_declared, set(sh_lookup.keys())
            )
            pos_i = 0
            for elem in split_top_level(et[ob + 1 : -1], ("PUNCT", ",")):
                ec = strip_edge_semis(elem)
                if not ec:
                    continue
                kv = split_top_level(ec, ("PUNCT", ":"))
                if len(kv) == 2:
                    if strip_edge_semis(kv[0]) == [("IDENT", "Code")]:
                        val_c = strip_edge_semis(kv[1])
                        cs, cp = eval_expr(val_c, env_lookup, sdk_set, prm_set)
                        return cs, (
                            expr_param_origins(val_c, env_lookup) if cp else set()
                        )
                else:
                    if is_gen_err and pos_i == 0:
                        cs, cp = eval_expr(ec, env_lookup, sdk_set, prm_set)
                        return cs, (expr_param_origins(ec, env_lookup) if cp else set())
                    pos_i += 1
            return False, set()

        def expr_has_tainted_errcode(
            arg_toks: list[tuple[str, str]],
            env_lookup: dict[str, str],
            sh_lookup: dict[str, set[tuple[str, str]]],
            sdk_set: set[str],
            prm_set: set[str],
            seen_ec_cl: set[str] | None = None,
        ) -> tuple[bool, set[int]]:
            cur_seen_ec = set(seen_ec_cl or ())
            at = unwrap_type_conv_expr(arg_toks, env_lookup)
            while at and at[0] in (("PUNCT", "&"), ("PUNCT", "*"), ("PUNCT", "<-")):
                at = unwrap_type_conv_expr(at[1:], env_lookup)
            if not at:
                return False, set()
            if len(at) == 1 and at[0][0] == "IDENT":
                nm_a = at[0][1]
                avid = env_lookup.get(nm_a)
                if avid:
                    if vid_has_tainted_errcode(avid):
                        return True, set()
                    p_origs: set[int] = set()
                    for cv_a in {avid} | alias_peers.get(avid, set()) | pointee_of.get(
                        avid, set()
                    ):
                        if cv_a in smithy_code_carrier_vids and cv_a in param_vid_to_idx:
                            p_origs.add(param_vid_to_idx[cv_a])
                    return False, p_origs
                if (cur_pkg, nm_a) in tainted_pkg_errcode or (
                    cur_pkg,
                    nm_a,
                ) in mutated_pkg_errcode_local:
                    return True, set()
            if at[-1] == ("PUNCT", "]") and not is_slice_or_array_type_start(at, 0):
                ob_idx = find_matching_open_delim(at, len(at) - 1, "[", "]")
                if ob_idx > 0:
                    return expr_has_tainted_errcode(
                        at[:ob_idx], env_lookup, sh_lookup, sdk_set, prm_set
                    )
            if at[-1] == ("PUNCT", ")"):
                op_ec = find_matching_open_delim(at, len(at) - 1, "(", ")")
                if op_ec > 0:
                    cal_ec = strip_generic_instantiation(unwrap_outer_parens(at[:op_ec]))
                    args_ec = [
                        strip_edge_semis(x)
                        for x in split_top_level(at[op_ec + 1 : -1], ("PUNCT", ","))
                        if strip_edge_semis(x)
                    ]
                    out_ec_o: set[int] = set()
                    if (
                        len(cal_ec) == 3
                        and cal_ec[0][0] == "IDENT"
                        and cal_ec[1] == ("PUNCT", ".")
                        and cal_ec[2][0] == "IDENT"
                    ):
                        std_ec = resolve_std_pkg(cal_ec[0][1], env_lookup)
                        m_ec = cal_ec[2][1]
                        if std_ec == "errors" and m_ec in ("Join", "Unwrap"):
                            for a_ec in args_ec:
                                sb, so = expr_has_tainted_errcode(
                                    a_ec, env_lookup, sh_lookup, sdk_set, prm_set
                                )
                                if sb:
                                    return True, set()
                                out_ec_o.update(so)
                            if out_ec_o:
                                return False, out_ec_o
                        elif std_ec == "fmt" and m_ec == "Errorf" and len(args_ec) >= 2:
                            fmt_wraps = not (
                                len(args_ec[0]) == 1
                                and args_ec[0][0][0] == "STRING"
                                and not FMT_WRAP_VERB_RE.search(args_ec[0][0][1])
                            )
                            if fmt_wraps:
                                for a_ec in args_ec[1:]:
                                    sb, so = expr_has_tainted_errcode(
                                        a_ec, env_lookup, sh_lookup, sdk_set, prm_set
                                    )
                                    if sb:
                                        return True, set()
                                    out_ec_o.update(so)
                                if out_ec_o:
                                    return False, out_ec_o
                    if (
                        cal_ec
                        and cal_ec[0] == ("IDENT", "func")
                        and cal_ec[-1] == ("PUNCT", "}")
                    ):
                        _, cb_ec = consume_one_type(cal_ec, 0)
                        if cb_ec < len(cal_ec) and cal_ec[cb_ec] == ("PUNCT", "{"):
                            for st_c in split_top_level(
                                cal_ec[cb_ec + 1 : -1], ("PUNCT", ";")
                            ):
                                st_cs = strip_edge_semis(st_c)
                                if st_cs and st_cs[0] == ("IDENT", "return"):
                                    sb, so = expr_has_tainted_errcode(
                                        st_cs[1:],
                                        env_lookup,
                                        sh_lookup,
                                        sdk_set,
                                        prm_set,
                                    )
                                    if sb:
                                        return True, set()
                                    out_ec_o.update(so)
                    if len(cal_ec) == 1 and cal_ec[0][0] == "IDENT":
                        cv_ec = env_lookup.get(cal_ec[0][1])
                        if cv_ec:
                            for _, cbody_ec, cenv_ec, ckey_ec in var_closures.get(
                                cv_ec, ()
                            ):
                                if ckey_ec in cur_seen_ec:
                                    continue
                                next_seen_ec = cur_seen_ec | {ckey_ec}
                                csh_ec, _ = build_shadow_maps(cenv_ec)
                                for st_c in split_top_level(cbody_ec, ("PUNCT", ";")):
                                    st_cs = strip_edge_semis(st_c)
                                    if st_cs and st_cs[0] == ("IDENT", "return"):
                                        sb, so = expr_has_tainted_errcode(
                                            st_cs[1:],
                                            cenv_ec,
                                            csh_ec,
                                            sdk_set,
                                            prm_set,
                                            next_seen_ec,
                                        )
                                        if sb:
                                            return True, set()
                                        out_ec_o.update(so)
                    for fk_ec in resolve_callee_fkeys(cal_ec, env_lookup, sh_lookup):
                        if fk_ec in func_returns_tainted_errcode:
                            return True, set()
                        for pi_ec in func_param_to_ret_errcode.get(fk_ec, ()):
                            if 0 <= pi_ec < len(args_ec):
                                as_ec, ap_ec = eval_expr(
                                    args_ec[pi_ec], env_lookup, sdk_set, prm_set
                                )
                                if as_ec:
                                    return True, set()
                                if ap_ec:
                                    out_ec_o.update(
                                        expr_param_origins(args_ec[pi_ec], env_lookup)
                                    )
                                sub_eb, sub_eo = expr_has_tainted_errcode(
                                    args_ec[pi_ec],
                                    env_lookup,
                                    sh_lookup,
                                    sdk_set,
                                    prm_set,
                                )
                                if sub_eb:
                                    return True, set()
                                out_ec_o.update(sub_eo)
                    if out_ec_o:
                        return False, out_ec_o
            if len(at) >= 3 and at[-2] == ("PUNCT", ".") and at[-1][0] == "IDENT":
                fld_e = at[-1][1]
                hts_e = expand_receiver_types(
                    infer_expr_named_types(
                        at[:-2],
                        cur_pkg,
                        fctx,
                        declared_types,
                        var_known_types,
                        func_return_types,
                        sh_lookup,
                        type_body_map,
                    )
                )
                if hts_e:
                    for ht_e in hts_e:
                        if fld_e in tainted_field_errcode.get(
                            ht_e, ()
                        ) or fld_e in mutated_field_errcode_local.get(ht_e, ()):
                            return True, set()
                else:
                    return expr_has_tainted_errcode(
                        at[:-2], env_lookup, sh_lookup, sdk_set, prm_set
                    )
            lit_b, lit_o = extract_errcode_lit_taint(
                at, env_lookup, sh_lookup, sdk_set, prm_set
            )
            if lit_b or lit_o:
                return lit_b, lit_o
            if at[-1] == ("PUNCT", "}") and at[0] != ("IDENT", "func"):
                ob_cl = find_matching_open_delim(at, len(at) - 1, "{", "}")
                if ob_cl >= 0:
                    ct_cl = strip_edge_semis(at[:ob_cl])
                    if not is_smithy_generic_api_error_lit(
                        ct_cl, cur_pkg, fctx, pkg_all_declared, set(sh_lookup.keys())
                    ) and not (
                        ct_cl
                        and expand_receiver_types(
                            resolve_named_type_refs(ct_cl, cur_pkg, fctx) & declared_types
                        )
                    ):
                        agg_o: set[int] = set()
                        for elem_cl in split_top_level(at[ob_cl + 1 : -1], ("PUNCT", ",")):
                            ec_c = strip_edge_semis(elem_cl)
                            if not ec_c:
                                continue
                            kv_c = split_top_level(ec_c, ("PUNCT", ":"))
                            val_c = strip_edge_semis(kv_c[1]) if len(kv_c) == 2 else ec_c
                            sb, so = expr_has_tainted_errcode(
                                val_c, env_lookup, sh_lookup, sdk_set, prm_set
                            )
                            if sb:
                                return True, set()
                            agg_o.update(so)
                        if agg_o:
                            return False, agg_o
            return False, set()

        def _vid_is_clean_s3_kind(vid: str | None, kind_set: set[str]) -> bool:
            if not vid or vid not in kind_set:
                return False
            if vid in tainted_s3_output_vids:
                return False
            return not any(
                ap in tainted_s3_output_vids
                for ap in alias_peers.get(vid, set()) | pointee_of.get(vid, set())
            )

        def _base_vid_if_simple(
            base_toks: list[tuple[str, str]], env_lookup: dict[str, str]
        ) -> str | None:
            bt = unwrap_outer_parens(strip_edge_semis(base_toks))
            while bt and bt[0] == ("PUNCT", "*"):
                bt = unwrap_outer_parens(strip_edge_semis(bt[1:]))
            if len(bt) == 1 and bt[0][0] == "IDENT":
                return env_lookup.get(bt[0][1])
            return None

        def is_clean_s3_body_expr(
            b_toks: list[tuple[str, str]], env_lookup: dict[str, str]
        ) -> bool:
            bt = unwrap_outer_parens(strip_edge_semis(b_toks))
            if len(bt) == 1 and bt[0][0] == "IDENT":
                return _vid_is_clean_s3_kind(env_lookup.get(bt[0][1]), s3_body_vids)
            if (
                len(bt) >= 3
                and bt[-2] == ("PUNCT", ".")
                and bt[-1] == ("IDENT", "Body")
            ):
                return _vid_is_clean_s3_kind(
                    _base_vid_if_simple(bt[:-2], env_lookup), s3_output_vids
                )
            return False

        def is_clean_s3_body_read_call(
            call_toks: list[tuple[str, str]],
            env_lookup: dict[str, str],
            sdk_set: set[str],
            prm_set: set[str],
        ) -> bool:
            ct = unwrap_outer_parens(strip_edge_semis(call_toks))
            if not ct or ct[-1] != ("PUNCT", ")"):
                return False
            op = find_matching_open_delim(ct, len(ct) - 1, "(", ")")
            if op <= 0:
                return False
            cal = strip_generic_instantiation(unwrap_outer_parens(ct[:op]))
            if len(cal) < 3 or cal[-2] != ("PUNCT", ".") or cal[-1][0] != "IDENT":
                return False
            args_c = [
                strip_edge_semis(x)
                for x in split_top_level(ct[op + 1 : -1], ("PUNCT", ","))
                if strip_edge_semis(x)
            ]
            mnm = cal[-1][1]
            r_pre = strip_generic_instantiation(cal[:-2])
            if len(r_pre) == 1 and r_pre[0][0] == "IDENT":
                std_io = resolve_std_pkg(r_pre[0][1], env_lookup)
                if std_io == "io":
                    if mnm == "ReadAll" and len(args_c) == 1:
                        return is_clean_s3_body_expr(args_c[0], env_lookup)
                    if mnm in ("Copy", "CopyBuffer", "CopyN") and len(args_c) >= 2:
                        if is_clean_s3_body_expr(args_c[1], env_lookup):
                            ds, _ = eval_expr(args_c[0], env_lookup, sdk_set, prm_set)
                            return not ds
            if mnm == "Read" and len(args_c) == 1 and is_clean_s3_body_expr(
                r_pre, env_lookup
            ):
                bs, _ = eval_expr(args_c[0], env_lookup, sdk_set, prm_set)
                return not bs
            return False

        def eval_s3_safe_projection(
            et_proj: list[tuple[str, str]],
            env_lookup: dict[str, str],
            sdk_set: set[str],
            prm_set: set[str],
        ) -> tuple[bool, bool] | None:
            ep = unwrap_outer_parens(strip_edge_semis(et_proj))
            if not ep:
                return None
            if (
                ep[-1] == ("PUNCT", "]")
                and not is_slice_or_array_type_start(ep, 0)
            ):
                ob_m = find_matching_open_delim(ep, len(ep) - 1, "[", "]")
                if ob_m > 0:
                    map_base = unwrap_outer_parens(strip_edge_semis(ep[:ob_m]))
                    if (
                        len(map_base) >= 3
                        and map_base[-2] == ("PUNCT", ".")
                        and map_base[-1] == ("IDENT", "Metadata")
                    ):
                        bvid = _base_vid_if_simple(map_base[:-2], env_lookup)
                        if _vid_is_clean_s3_kind(bvid, s3_output_vids):
                            return eval_expr(
                                ep[ob_m + 1 : -1], env_lookup, sdk_set, prm_set
                            )
                return None
            if len(ep) >= 3 and ep[-2] == ("PUNCT", ".") and ep[-1][0] == "IDENT":
                fld = ep[-1][1]
                base = unwrap_outer_parens(strip_edge_semis(ep[:-2]))
                bvid = _base_vid_if_simple(base, env_lookup)
                if bvid:
                    if fld in S3_SAFE_OUTPUT_SCALAR_FIELDS and _vid_is_clean_s3_kind(
                        bvid, s3_output_vids
                    ):
                        return False, False
                    if fld in S3_SAFE_OBJECT_ITEM_FIELDS and _vid_is_clean_s3_kind(
                        bvid, s3_list_item_vids
                    ):
                        return False, False
                    if fld in S3_SAFE_COMMON_PREFIX_FIELDS and _vid_is_clean_s3_kind(
                        bvid, s3_common_prefix_vids
                    ):
                        return False, False
                if (
                    fld in ("ETag", "LastModified")
                    and len(base) >= 3
                    and base[-2] == ("PUNCT", ".")
                    and base[-1] == ("IDENT", "CopyObjectResult")
                ):
                    ovid = _base_vid_if_simple(base[:-2], env_lookup)
                    if _vid_is_clean_s3_kind(ovid, s3_output_vids):
                        return False, False
                if base and base[-1] == ("PUNCT", "]") and not is_slice_or_array_type_start(
                    base, 0
                ):
                    ob_i = find_matching_open_delim(base, len(base) - 1, "[", "]")
                    if ob_i > 0:
                        arr_b = unwrap_outer_parens(strip_edge_semis(base[:ob_i]))
                        idx_toks = base[ob_i + 1 : -1]
                        if (
                            len(arr_b) >= 3
                            and arr_b[-2] == ("PUNCT", ".")
                            and arr_b[-1][0] == "IDENT"
                        ):
                            arr_fld = arr_b[-1][1]
                            ovid = _base_vid_if_simple(arr_b[:-2], env_lookup)
                            if _vid_is_clean_s3_kind(ovid, s3_output_vids):
                                if (
                                    arr_fld == "Contents"
                                    and fld in S3_SAFE_OBJECT_ITEM_FIELDS
                                ) or (
                                    arr_fld == "CommonPrefixes"
                                    and fld in S3_SAFE_COMMON_PREFIX_FIELDS
                                ):
                                    return eval_expr(
                                        idx_toks, env_lookup, sdk_set, prm_set
                                    )
            return None

        def resolve_callee_fkeys(
            cal_toks: list[tuple[str, str]],
            cur_env: dict[str, str],
            sh_m: dict[str, set[tuple[str, str]]],
        ) -> set[tuple[str, str | None, str]]:
            ct = strip_generic_instantiation(unwrap_outer_parens(cal_toks))
            res: set[tuple[str, str | None, str]] = set()
            if not ct:
                return res
            if len(ct) == 1 and ct[0][0] == "IDENT":
                nm_c = ct[0][1]
                if nm_c in cur_env:
                    c_vid_r = cur_env[nm_c]
                    for v_cand in {c_vid_r} | pointee_of.get(c_vid_r, set()):
                        for tpkg, trecv, tfn, _ in var_func_targets.get(v_cand, ()):
                            if tpkg not in (
                                "#ext",
                                "#param",
                                "#cap_param",
                                "#ret_param",
                                "#ret_cap_param",
                            ):
                                res.add((tpkg, trecv, tfn))
                else:
                    if (cur_pkg, None, nm_c) in func_has_body:
                        res.add((cur_pkg, None, nm_c))
                    for tpkg, trecv, tfn, _ in pkg_var_func_targets.get(
                        (cur_pkg, nm_c), ()
                    ):
                        if tpkg != "#ext":
                            res.add((tpkg, trecv, tfn))
            elif len(ct) >= 3 and ct[-2] == ("PUNCT", ".") and ct[-1][0] == "IDENT":
                mn_c = ct[-1][1]
                rp_c = strip_generic_instantiation(ct[:-2])
                if (
                    len(rp_c) == 1
                    and rp_c[0][0] == "IDENT"
                    and rp_c[0][1] not in cur_env
                    and rp_c[0][1] not in pkg_all_declared.get(cur_pkg, ())
                ):
                    for tpkg in fctx.repo_imports.get(rp_c[0][1], ()):
                        if (tpkg, None, mn_c) in func_has_body:
                            res.add((tpkg, None, mn_c))
                        for fp, fr, ff, _ in pkg_var_func_targets.get((tpkg, mn_c), ()):
                            if fp != "#ext":
                                res.add((fp, fr, ff))
                r_root_m = extract_lhs_root_ident(rp_c)
                if r_root_m and r_root_m in cur_env:
                    for v_cand in {cur_env[r_root_m]} | pointee_of.get(
                        cur_env[r_root_m], set()
                    ):
                        for tpkg, trecv, tfn, _ in var_func_targets.get(v_cand, ()):
                            if tpkg not in (
                                "#ext",
                                "#param",
                                "#cap_param",
                                "#ret_param",
                                "#ret_cap_param",
                            ):
                                res.add((tpkg, trecv, tfn))
                r_unw = unwrap_outer_parens(rp_c)
                cands = infer_expr_named_types(
                    rp_c,
                    cur_pkg,
                    fctx,
                    declared_types,
                    var_known_types,
                    func_return_types,
                    sh_m,
                    type_body_map,
                )
                if not (len(r_unw) == 1 and r_unw[0][0] == "IDENT" and r_unw[0][1] in cur_env):
                    cands |= resolve_named_type_refs(rp_c, cur_pkg, fctx) & declared_types
                cands = expand_receiver_types(cands)
                if (
                    not is_non_method_pkg_prefix(rp_c, cur_env)
                    and not is_s3_sdk_data_expr(rp_c, cur_env)
                    and (
                        not cands
                        or expr_may_be_interface(rp_c, cur_env)
                        or bool(cands & iface_or_err_types)
                    )
                ):
                    cands |= expand_receiver_types(methods_by_name.get(mn_c, set()))
                for rn_p, rn_t in cands:
                    if (rn_p, rn_t, mn_c) in func_has_body:
                        res.add((rn_p, rn_t, mn_c))
            else:
                r_root_o = extract_lhs_root_ident(ct)
                if r_root_o:
                    if r_root_o in cur_env:
                        for v_cand in {cur_env[r_root_o]} | pointee_of.get(
                            cur_env[r_root_o], set()
                        ):
                            for tpkg, trecv, tfn, _ in var_func_targets.get(v_cand, ()):
                                if tpkg not in (
                                    "#ext",
                                    "#param",
                                    "#cap_param",
                                    "#ret_param",
                                    "#ret_cap_param",
                                ):
                                    res.add((tpkg, trecv, tfn))
                    else:
                        for tpkg, trecv, tfn, _ in pkg_var_func_targets.get(
                            (cur_pkg, r_root_o), ()
                        ):
                            if tpkg != "#ext":
                                res.add((tpkg, trecv, tfn))
            return res

        def apply_fkey_side_effects(
            fkey_c: tuple[str, str | None, str],
            call_args: list[list[tuple[str, str]]],
            cur_env: dict[str, str],
            sdk_set: set[str],
            prm_set: set[str],
            any_arg_sdk: bool,
            any_arg_prm: bool,
            any_arg_is_cb_param: bool,
            bound_rvid: str | None = None,
            caller_arg_taints: list[tuple[bool, bool]] | None = None,
            recv_expr: list[tuple[str, str]] | None = None,
        ) -> bool:
            nonlocal panics_sdk, calls_param_cb_sdk
            if fkey_c[0] == "#ext":
                return False
            fk_pair = (fkey_c, bound_rvid)
            fk_state = (fkey_c, bound_rvid, frozenset(sdk_set), frozenset(prm_set))
            if fk_state in active_fkey_states or active_fkey_depth.get(fk_pair, 0) >= 2:
                return False
            active_fkey_states.add(fk_state)
            active_fkey_depth[fk_pair] = active_fkey_depth.get(fk_pair, 0) + 1
            try:
                return _apply_fkey_side_effects_inner(
                    fkey_c,
                    call_args,
                    cur_env,
                    sdk_set,
                    prm_set,
                    any_arg_sdk,
                    any_arg_prm,
                    any_arg_is_cb_param,
                    bound_rvid=bound_rvid,
                    caller_arg_taints=caller_arg_taints,
                    recv_expr=recv_expr,
                )
            finally:
                active_fkey_states.discard(fk_state)
                rem_d = active_fkey_depth.get(fk_pair, 1) - 1
                if rem_d <= 0:
                    active_fkey_depth.pop(fk_pair, None)
                else:
                    active_fkey_depth[fk_pair] = rem_d

        def _apply_fkey_side_effects_inner(
            fkey_c: tuple[str, str | None, str],
            call_args: list[list[tuple[str, str]]],
            cur_env: dict[str, str],
            sdk_set: set[str],
            prm_set: set[str],
            any_arg_sdk: bool,
            any_arg_prm: bool,
            any_arg_is_cb_param: bool,
            bound_rvid: str | None = None,
            caller_arg_taints: list[tuple[bool, bool]] | None = None,
            recv_expr: list[tuple[str, str]] | None = None,
        ) -> bool:
            nonlocal panics_sdk, calls_param_cb_sdk
            called_fkeys.add(fkey_c)
            mut_sdk = False
            v_idx = variadic_param_idx.get(fkey_c)
            is_multi_call_unpack = (
                len(call_args) == 1
                and unwrap_outer_parens(call_args[0])[-1:] == [("PUNCT", ")")]
            )
            if bound_rvid:
                if bound_rvid in sdk_set:
                    any_arg_sdk = True
                if bound_rvid in prm_set:
                    any_arg_prm = True
            if fkey_c in ptr_mutating_sdk_funcs or fkey_c in callee_mut_sdk_funcs:
                mut_sdk = True
                if recv_expr is not None:
                    r_m_rt = extract_lhs_root_ident(recv_expr)
                    if r_m_rt and r_m_rt in cur_env:
                        mark_s3_output_taint_on_vid(cur_env[r_m_rt])
                if bound_rvid:
                    mark_s3_output_taint_on_vid(bound_rvid)
                for ca_m in call_args:
                    for m_nm_s3 in set(
                        extract_call_chain_storage_roots(ca_m)
                        + extract_addr_targets(ca_m)
                    ):
                        if m_nm_s3 in cur_env:
                            mark_s3_output_taint_on_vid(cur_env[m_nm_s3])
            if fkey_c in cb_invoking_sdk_funcs and any_arg_is_cb_param:
                calls_param_cb_sdk = True
            if fkey_c in panicking_sdk_funcs:
                panics_sdk = True
            if (any_arg_sdk or any_arg_prm) and fkey_c in param_to_pkg_var_funcs:
                for ppkg, pvar in param_to_pkg_var_funcs[fkey_c]:
                    if any_arg_sdk:
                        mutated_pkg_sdk.add((ppkg, pvar))
                        if ppkg == cur_pkg:
                            sdk_set.add(f"pkg:{cur_pkg}:{pvar}")
                    if any_arg_prm:
                        param_pkg_vars.add((ppkg, pvar))
            if bound_rvid and (any_arg_sdk or any_arg_prm or mut_sdk):
                record_taint_on_vid(
                    bound_rvid,
                    any_arg_sdk or mut_sdk,
                    any_arg_prm,
                    sdk_set,
                    prm_set,
                    propagate_aliases=True,
                )
                for pt_b in pointee_of.get(bound_rvid, set()):
                    record_taint_on_vid(
                        pt_b,
                        any_arg_sdk or mut_sdk,
                        any_arg_prm,
                        sdk_set,
                        prm_set,
                        propagate_aliases=True,
                    )
            if fkey_c in func_param_to_pkg_callable or fkey_c in func_param_to_param_callable:
                sh_cb, _ = build_shadow_maps(cur_env)
                for src_i, ppkg_c, pnm_c in func_param_to_pkg_callable.get(fkey_c, ()):
                    if src_i == -1:
                        src_exprs = [recv_expr] if recv_expr is not None else []
                    elif v_idx is not None and src_i == v_idx and src_i >= 0:
                        src_exprs = call_args[src_i:]
                    elif 0 <= src_i < len(call_args):
                        src_exprs = [call_args[src_i]]
                    elif is_multi_call_unpack and src_i >= 0:
                        src_exprs = [call_args[0]]
                    else:
                        src_exprs = []
                    pkg_tvid = f"pkg:{ppkg_c}:{pnm_c}"
                    for s_i, sa in enumerate(src_exprs):
                        attach_expr_closures_to_vid(
                            pkg_tvid,
                            sa,
                            cur_env,
                            cur_env,
                            sh_cb,
                            f"{scope_prefix}.pkgcb@{src_i}_{s_i}",
                            propagate_aliases=True,
                        )
                for dst_i, src_i in func_param_to_param_callable.get(fkey_c, ()):
                    if dst_i == src_i:
                        continue
                    dst_vids: set[str] = set()
                    if dst_i == -1:
                        if bound_rvid:
                            dst_vids.add(bound_rvid)
                        if recv_expr is not None:
                            r_rt = extract_lhs_root_ident(recv_expr)
                            if r_rt and r_rt in cur_env:
                                dst_vids.add(cur_env[r_rt])
                            for anm in extract_addr_targets(recv_expr):
                                if anm in cur_env:
                                    dst_vids.add(cur_env[anm])
                    elif 0 <= dst_i < len(call_args):
                        da = call_args[dst_i]
                        for dnm in extract_shared_storage_roots(da) + extract_addr_targets(da):
                            if dnm in cur_env:
                                dst_vids.add(cur_env[dnm])
                    for dv in list(dst_vids):
                        dst_vids.update(pointee_of.get(dv, set()))
                    if src_i == -1:
                        src_exprs_p = [recv_expr] if recv_expr is not None else []
                    elif v_idx is not None and src_i == v_idx and src_i >= 0:
                        src_exprs_p = call_args[src_i:]
                    elif 0 <= src_i < len(call_args):
                        src_exprs_p = [call_args[src_i]]
                    elif is_multi_call_unpack and src_i >= 0:
                        src_exprs_p = [call_args[0]]
                    else:
                        src_exprs_p = []
                    for dv in dst_vids:
                        for s_i, sa in enumerate(src_exprs_p):
                            attach_expr_closures_to_vid(
                                dv,
                                sa,
                                cur_env,
                                cur_env,
                                sh_cb,
                                f"{scope_prefix}.prmcb@{dst_i}_{src_i}_{s_i}",
                                propagate_aliases=True,
                            )
            need_slot_evals = (
                fkey_c in func_invokes_params
                or fkey_c in func_param_to_type_fields
                or fkey_c in func_param_to_mut_param
                or fkey_c in func_taints_param_cfg_region
                or fkey_c in func_param_to_cfg_region
                or fkey_c in func_param_to_field_cfg_region
                or fkey_c in func_param_to_pkg_cfg_region
                or fkey_c in func_taints_param_errcode
                or fkey_c in func_param_to_errcode
                or fkey_c in func_param_to_field_errcode
                or fkey_c in func_param_to_pkg_errcode
            )
            eff_arg_ts = (
                (
                    list(caller_arg_taints)
                    if caller_arg_taints is not None
                    else [eval_expr(a, cur_env, sdk_set, prm_set) for a in call_args]
                )
                if need_slot_evals
                else []
            )

            def eval_orig_slot(oi: int) -> tuple[bool, bool]:
                if oi == -1:
                    if recv_expr is not None:
                        return eval_expr(recv_expr, cur_env, sdk_set, prm_set)
                    if bound_rvid:
                        return (bound_rvid in sdk_set, bound_rvid in prm_set)
                    return False, False
                if v_idx is not None and oi == v_idx and oi >= 0:
                    return (
                        any(x[0] for x in eff_arg_ts[oi:]),
                        any(x[1] for x in eff_arg_ts[oi:]),
                    )
                if 0 <= oi < len(eff_arg_ts):
                    return eff_arg_ts[oi]
                if is_multi_call_unpack and oi >= 0 and eff_arg_ts:
                    return eff_arg_ts[0]
                return False, False

            def orig_slot_param_origins(oi: int) -> set[int]:
                if oi == -1:
                    return (
                        expr_param_origins(recv_expr, cur_env)
                        if recv_expr is not None
                        else set()
                    )
                if v_idx is not None and oi == v_idx and oi >= 0:
                    out_vo: set[int] = set()
                    for v_ca in call_args[oi:]:
                        out_vo.update(expr_param_origins(v_ca, cur_env))
                    return out_vo
                if 0 <= oi < len(call_args):
                    return expr_param_origins(call_args[oi], cur_env)
                if is_multi_call_unpack and oi >= 0 and call_args:
                    return expr_param_origins(call_args[0], cur_env)
                return set()

            if fkey_c in func_param_to_type_fields:
                for src_pi, tp_f, tn_f, fnm_f in func_param_to_type_fields[fkey_c]:
                    ot_s, ot_p = eval_orig_slot(src_pi)
                    if ot_s:
                        mutated_type_fields.add((tp_f, tn_f, fnm_f))
                    if ot_p:
                        for coi in orig_slot_param_origins(src_pi):
                            if coi >= 0:
                                param_mutated_type_fields.add(
                                    (coi, tp_f, tn_f, fnm_f)
                                )
            def _apply_ptr_field_special_dst(
                da_p: list[tuple[str, str]],
                is_sdk_p: bool,
                p_origs: set[int],
                sh_p: dict[str, set[tuple[str, str]]],
            ) -> None:
                apply_special_ptr_write_from_expr(
                    da_p, cur_env, sh_p, is_sdk_p, p_origs
                )
            if fkey_c in func_param_to_mut_param:
                sh_mp, _ = build_shadow_maps(cur_env)
                for dst_pi, src_pi in func_param_to_mut_param[fkey_c]:
                    ot_s, ot_p = eval_orig_slot(src_pi)
                    src_origs = orig_slot_param_origins(src_pi) if ot_p else set()
                    dst_arg = (
                        recv_expr
                        if dst_pi == -1
                        else (
                            call_args[dst_pi]
                            if 0 <= dst_pi < len(call_args)
                            else None
                        )
                    )
                    if dst_arg is not None and (ot_s or src_origs):
                        _apply_ptr_field_special_dst(dst_arg, ot_s, src_origs, sh_mp)
                        record_expr_type_field_taint(
                            dst_arg,
                            cur_env,
                            sh_mp,
                            require_addr_or_mut=True,
                            e_sdk_f=ot_s,
                            param_origs_f=src_origs,
                        )
                        for dnm in set(
                            extract_call_chain_storage_roots(dst_arg)
                            + extract_addr_targets(dst_arg)
                        ):
                            dvid = cur_env.get(dnm)
                            if dvid:
                                propagate_through_field_alias_vid(
                                    dvid, ot_s, src_origs
                                )
                                if ot_s or src_origs:
                                    mark_s3_output_taint_on_vid(dvid)
                                if src_origs:
                                    param_origins.setdefault(dvid, set()).update(
                                        src_origs
                                    )
                                    for ap_d in alias_peers.get(
                                        dvid, set()
                                    ) | pointee_of.get(dvid, set()):
                                        param_origins.setdefault(ap_d, set()).update(
                                            src_origs
                                        )
                                if ot_s:
                                    for tv_d in {dvid} | pointee_of.get(dvid, set()):
                                        record_taint_on_vid(
                                            tv_d,
                                            True,
                                            False,
                                            sdk_set,
                                            prm_set,
                                            propagate_aliases=True,
                                        )
            if (
                fkey_c in func_taints_param_cfg_region
                or fkey_c in func_param_to_cfg_region
            ):
                sh_cr, _ = build_shadow_maps(cur_env)

                def _apply_cfg_region_dst(
                    da_c: list[tuple[str, str]], is_sdk_cr: bool, cr_origs: set[int]
                ) -> None:
                    ut = unwrap_outer_parens(strip_edge_semis(da_c))
                    while ut and ut[0] in (("PUNCT", "&"), ("PUNCT", "*")):
                        ut = unwrap_outer_parens(strip_edge_semis(ut[1:]))
                    if len(ut) == 1 and ut[0][0] == "IDENT":
                        cvid = cur_env.get(ut[0][1])
                        if cvid:
                            if is_sdk_cr:
                                mark_cfg_region_taint_on_vid(cvid)
                            if cr_origs:
                                for tv_c in {cvid} | pointee_of.get(cvid, set()):
                                    if tv_c in param_vid_to_idx:
                                        for oi_c in cr_origs:
                                            if oi_c >= 0:
                                                param_to_cfg_region_local.add(
                                                    (param_vid_to_idx[tv_c], oi_c)
                                                )
                    elif (
                        is_sdk_cr
                        and len(ut) >= 3
                        and ut[-2] == ("PUNCT", ".")
                        and ut[-1][0] == "IDENT"
                    ):
                        hfld = ut[-1][1]
                        for ht in expand_receiver_types(
                            infer_expr_named_types(
                                ut[:-2],
                                cur_pkg,
                                fctx,
                                declared_types,
                                var_known_types,
                                func_return_types,
                                sh_cr,
                                type_body_map,
                            )
                        ):
                            if hfld in aws_config_fields.get(ht, ()):
                                mutated_field_cfg_region_local.setdefault(
                                    ht, set()
                                ).add(hfld)

                for dst_ci in func_taints_param_cfg_region.get(fkey_c, ()):
                    da_c = (
                        recv_expr
                        if dst_ci == -1
                        else (
                            call_args[dst_ci]
                            if 0 <= dst_ci < len(call_args)
                            else None
                        )
                    )
                    if da_c is not None:
                        _apply_cfg_region_dst(da_c, True, set())
                for dst_ci, src_ci in func_param_to_cfg_region.get(fkey_c, ()):
                    ot_s, ot_p = eval_orig_slot(src_ci)
                    da_c = (
                        recv_expr
                        if dst_ci == -1
                        else (
                            call_args[dst_ci]
                            if 0 <= dst_ci < len(call_args)
                            else None
                        )
                    )
                    if da_c is not None and (ot_s or ot_p):
                        _apply_cfg_region_dst(
                            da_c,
                            ot_s,
                            orig_slot_param_origins(src_ci) if ot_p else set(),
                        )
            if fkey_c in func_param_to_field_cfg_region:
                for src_ci, tp_fc, tn_fc, fnm_fc in func_param_to_field_cfg_region[fkey_c]:
                    ot_s, ot_p = eval_orig_slot(src_ci)
                    if ot_s:
                        mutated_field_cfg_region_local.setdefault(
                            (tp_fc, tn_fc), set()
                        ).add(fnm_fc)
                    if ot_p:
                        for coi_fc in orig_slot_param_origins(src_ci):
                            if coi_fc >= 0:
                                param_mutated_field_cfg_region.add(
                                    (coi_fc, tp_fc, tn_fc, fnm_fc)
                                )
            if fkey_c in func_param_to_pkg_cfg_region:
                for src_ci, pp_kc, pn_kc in func_param_to_pkg_cfg_region[fkey_c]:
                    ot_s, ot_p = eval_orig_slot(src_ci)
                    if ot_s:
                        mutated_pkg_cfg_region_local.add((pp_kc, pn_kc))
                        if pp_kc == cur_pkg:
                            tainted_cfg_region_vids.add(f"pkg:{cur_pkg}:{pn_kc}")
                    if ot_p:
                        for coi_kc in orig_slot_param_origins(src_ci):
                            if coi_kc >= 0:
                                param_to_pkg_cfg_region_local.add(
                                    (coi_kc, pp_kc, pn_kc)
                                )
            if (
                fkey_c in func_taints_param_errcode
                or fkey_c in func_param_to_errcode
            ):
                sh_ec, _ = build_shadow_maps(cur_env)

                def _apply_errcode_dst(
                    da_e: list[tuple[str, str]], is_sdk_ec: bool, ec_origs: set[int]
                ) -> None:
                    ut_e = unwrap_type_conv_expr(da_e, cur_env)
                    while ut_e and ut_e[0] in (("PUNCT", "&"), ("PUNCT", "*")):
                        ut_e = unwrap_type_conv_expr(ut_e[1:], cur_env)
                    if len(ut_e) == 1 and ut_e[0][0] == "IDENT":
                        evid = cur_env.get(ut_e[0][1])
                        if evid:
                            if is_sdk_ec:
                                mark_errcode_taint_on_vid(evid)
                            if ec_origs:
                                for tv_e in {evid} | pointee_of.get(evid, set()):
                                    if tv_e in param_vid_to_idx:
                                        for oi_e in ec_origs:
                                            if oi_e >= 0:
                                                param_to_errcode_local.add(
                                                    (param_vid_to_idx[tv_e], oi_e)
                                                )
                    elif (
                        is_sdk_ec
                        and len(ut_e) >= 3
                        and ut_e[-2] == ("PUNCT", ".")
                        and ut_e[-1][0] == "IDENT"
                    ):
                        hfld_e = ut_e[-1][1]
                        for ht_e in expand_receiver_types(
                            infer_expr_named_types(
                                ut_e[:-2],
                                cur_pkg,
                                fctx,
                                declared_types,
                                var_known_types,
                                func_return_types,
                                sh_ec,
                                type_body_map,
                            )
                        ):
                            if hfld_e in smithy_err_fields.get(ht_e, ()):
                                mutated_field_errcode_local.setdefault(
                                    ht_e, set()
                                ).add(hfld_e)

                for dst_ei in func_taints_param_errcode.get(fkey_c, ()):
                    da_e = (
                        recv_expr
                        if dst_ei == -1
                        else (
                            call_args[dst_ei]
                            if 0 <= dst_ei < len(call_args)
                            else None
                        )
                    )
                    if da_e is not None:
                        _apply_errcode_dst(da_e, True, set())
                for dst_ei, src_ei in func_param_to_errcode.get(fkey_c, ()):
                    ot_s, ot_p = eval_orig_slot(src_ei)
                    da_e = (
                        recv_expr
                        if dst_ei == -1
                        else (
                            call_args[dst_ei]
                            if 0 <= dst_ei < len(call_args)
                            else None
                        )
                    )
                    if da_e is not None and (ot_s or ot_p):
                        _apply_errcode_dst(
                            da_e,
                            ot_s,
                            orig_slot_param_origins(src_ei) if ot_p else set(),
                        )
            if fkey_c in func_param_to_field_errcode:
                for src_ei, tp_fe, tn_fe, fnm_fe in func_param_to_field_errcode[fkey_c]:
                    ot_s, ot_p = eval_orig_slot(src_ei)
                    if ot_s:
                        mutated_field_errcode_local.setdefault(
                            (tp_fe, tn_fe), set()
                        ).add(fnm_fe)
                    if ot_p:
                        for coi_fe in orig_slot_param_origins(src_ei):
                            if coi_fe >= 0:
                                param_mutated_field_errcode.add(
                                    (coi_fe, tp_fe, tn_fe, fnm_fe)
                                )
            if fkey_c in func_param_to_pkg_errcode:
                for src_ei, pp_ke, pn_ke in func_param_to_pkg_errcode[fkey_c]:
                    ot_s, ot_p = eval_orig_slot(src_ei)
                    if ot_s:
                        mutated_pkg_errcode_local.add((pp_ke, pn_ke))
                        if pp_ke == cur_pkg:
                            tainted_errcode_vids.add(f"pkg:{cur_pkg}:{pn_ke}")
                    if ot_p:
                        for coi_ke in orig_slot_param_origins(src_ei):
                            if coi_ke >= 0:
                                param_to_pkg_errcode_local.add(
                                    (coi_ke, pp_ke, pn_ke)
                                )
            if fkey_c in func_invokes_params:
                for cb_idx, arg_specs in func_invokes_params[fkey_c]:
                    if cb_idx == -1:
                        sub_cals = []
                        if recv_expr is not None:
                            r_rt_cb = extract_lhs_root_ident(recv_expr)
                            if r_rt_cb and r_rt_cb in cur_env:
                                sub_cals.append(unwrap_outer_parens(recv_expr))
                        if not sub_cals and call_args and bound_rvid is None:
                            sub_cals.append(unwrap_outer_parens(call_args[0]))
                    elif v_idx is not None and cb_idx == v_idx and cb_idx >= 0:
                        sub_cals = [unwrap_outer_parens(ca) for ca in call_args[cb_idx:]]
                    elif 0 <= cb_idx < len(call_args):
                        sub_cals = [unwrap_outer_parens(call_args[cb_idx])]
                    elif is_multi_call_unpack and cb_idx >= 0:
                        sub_cals = [unwrap_outer_parens(call_args[0])]
                    else:
                        sub_cals = []
                    if not sub_cals and not (cb_idx == -1 and bound_rvid):
                        continue
                    sub_args: list[list[tuple[str, str]]] = []
                    extra_t: list[tuple[bool, bool]] = []
                    for slot_s, slot_uses_prm, slot_origs in arg_specs:
                        if len(slot_origs) == 1 and slot_origs[0] == -1 and recv_expr is not None:
                            ot = eval_orig_slot(-1)
                            sub_args.append(recv_expr)
                            extra_t.append((slot_s or ot[0], ot[1]))
                        elif (
                            len(slot_origs) == 1
                            and 0 <= slot_origs[0] < len(call_args)
                            and (v_idx is None or slot_origs[0] != v_idx)
                        ):
                            oi = slot_origs[0]
                            ot = eval_orig_slot(oi)
                            sub_args.append(call_args[oi])
                            extra_t.append((slot_s or ot[0], ot[1]))
                        elif (
                            len(slot_origs) == 1
                            and is_multi_call_unpack
                            and slot_origs[0] >= 0
                        ):
                            ot = eval_orig_slot(slot_origs[0])
                            sub_args.append(call_args[0])
                            extra_t.append((slot_s or ot[0], ot[1]))
                        else:
                            if slot_uses_prm:
                                if slot_origs:
                                    ts_o = any(eval_orig_slot(i)[0] for i in slot_origs)
                                    tp_o = any(eval_orig_slot(i)[1] for i in slot_origs)
                                else:
                                    ts_o = any_arg_sdk
                                    tp_o = any_arg_prm
                            else:
                                ts_o = False
                                tp_o = False
                            if (
                                v_idx is not None
                                and v_idx >= 0
                                and len(slot_origs) == 1
                                and slot_origs[0] == v_idx
                                and call_args[v_idx:]
                            ):
                                v_joined: list[tuple[str, str]] = [
                                    ("PUNCT", "["),
                                    ("PUNCT", "]"),
                                    ("IDENT", "any"),
                                    ("PUNCT", "{"),
                                ]
                                for vi_a, v_ca in enumerate(call_args[v_idx:]):
                                    if vi_a > 0:
                                        v_joined.append(("PUNCT", ","))
                                    v_joined.extend(v_ca)
                                v_joined.append(("PUNCT", "}"))
                                sub_args.append(v_joined)
                            else:
                                sub_args.append([("NUM", "0")])
                            extra_t.append((slot_s or ts_o, tp_o))
                    if cb_idx == -1 and bound_rvid:
                        _, _, br_mut = execute_vid_callables(
                            bound_rvid,
                            sub_args,
                            cur_env,
                            sdk_set,
                            prm_set,
                            extra_arg_taints=extra_t,
                        )
                        if br_mut:
                            mut_sdk = True
                    for sc_idx, sub_cal in enumerate(sub_cals):
                        apply_call_side_effects(
                            sub_cal,
                            sub_args,
                            cur_env,
                            sdk_set,
                            prm_set,
                            extra_arg_taints=extra_t,
                        )
                        if sub_cal and sub_cal[0] == ("IDENT", "func") and sub_cal[-1] == (
                            "PUNCT",
                            "}",
                        ):
                            ft_sub, cb_sub = consume_one_type(sub_cal, 0)
                            if cb_sub < len(sub_cal) and sub_cal[cb_sub] == ("PUNCT", "{"):
                                exec_closure_in_caller(
                                    ft_sub,
                                    sub_cal[cb_sub + 1 : -1],
                                    dict(cur_env),
                                    sub_args,
                                    cur_env,
                                    f"{scope_prefix}.cbinv@{cb_idx}_{sc_idx}",
                                    sdk_set,
                                    prm_set,
                                    extra_arg_taints=extra_t,
                                )
            if fkey_c in bound_cl_pkg_callable_writes:
                for b_ppkg, b_pnm, b_ft in bound_cl_pkg_callable_writes[fkey_c]:
                    add_func_targets_to_vid(f"pkg:{b_ppkg}:{b_pnm}", {b_ft})
            if (
                fkey_c in func_writes_cap_closure_to_pkg
                or fkey_c in func_writes_cap_closure_to_param
            ):
                sh_cap_se, _ = build_shadow_maps(cur_env)
                for w_ppkg, w_pnm, w_ft in list(
                    func_writes_cap_closure_to_pkg.get(fkey_c, ())
                ):
                    b_fts = specialize_returned_fts_for_call(
                        fkey_c,
                        call_args,
                        cur_env,
                        sh_cap_se,
                        f"{scope_prefix}.wpkgcap",
                        cur_env,
                        explicit_fts={w_ft},
                    )
                    if b_fts:
                        add_func_targets_to_vid(f"pkg:{w_ppkg}:{w_pnm}", b_fts)
                if fkey_c in func_writes_cap_closure_to_param:
                    for dst_i_w, w_ft_p in list(
                        func_writes_cap_closure_to_param.get(fkey_c, ())
                    ):
                        dst_vids_cap: set[str] = set()
                        if dst_i_w == -1:
                            if bound_rvid:
                                dst_vids_cap.add(bound_rvid)
                            if recv_expr is not None:
                                r_rt = extract_lhs_root_ident(recv_expr)
                                if r_rt and r_rt in cur_env:
                                    dst_vids_cap.add(cur_env[r_rt])
                                for anm in extract_addr_targets(recv_expr):
                                    if anm in cur_env:
                                        dst_vids_cap.add(cur_env[anm])
                        elif 0 <= dst_i_w < len(call_args):
                            da = call_args[dst_i_w]
                            for dnm in extract_shared_storage_roots(
                                da
                            ) + extract_addr_targets(da):
                                if dnm in cur_env:
                                    dst_vids_cap.add(cur_env[dnm])
                        for dv in list(dst_vids_cap):
                            dst_vids_cap.update(pointee_of.get(dv, set()))
                        if dst_vids_cap:
                            b_fts_p = specialize_returned_fts_for_call(
                                fkey_c,
                                call_args,
                                cur_env,
                                sh_cap_se,
                                f"{scope_prefix}.wprmcap@{dst_i_w}",
                                cur_env,
                                explicit_fts={w_ft_p},
                            )
                            if b_fts_p:
                                for dv in dst_vids_cap:
                                    add_func_targets_to_vid(dv, b_fts_p)
            if fkey_c in bound_cl_invokes_caller_param:
                eff_arg_b = (
                    list(caller_arg_taints)
                    if caller_arg_taints is not None
                    else [eval_expr(a, cur_env, sdk_set, prm_set) for a in call_args]
                )
                for b_pidx, b_specs in bound_cl_invokes_caller_param[fkey_c]:
                    b_ex_t: list[tuple[bool, bool]] = []
                    for bs_s, bs_prm, bs_origs in b_specs:
                        ts_b = any(
                            eff_arg_b[i][0] for i in bs_origs if 0 <= i < len(eff_arg_b)
                        ) or (any_arg_sdk if (bs_prm and not bs_origs) else False)
                        tp_b = any(
                            eff_arg_b[i][1] for i in bs_origs if 0 <= i < len(eff_arg_b)
                        ) or (any_arg_prm if (bs_prm and not bs_origs) else False)
                        b_ex_t.append((bs_s or ts_b, tp_b))
                    record_param_cb_invocation(
                        b_pidx, [], cur_env, sdk_set, prm_set, extra_arg_taints=b_ex_t
                    )
            if fkey_c in bound_cl_invokes_caller_cap_param:
                eff_arg_bc = (
                    list(caller_arg_taints)
                    if caller_arg_taints is not None
                    else [eval_expr(a, cur_env, sdk_set, prm_set) for a in call_args]
                )
                for b_cidx, b_cspecs in bound_cl_invokes_caller_cap_param[fkey_c]:
                    bc_ex_t: list[tuple[bool, bool]] = []
                    for bs_s, bs_prm, bs_origs in b_cspecs:
                        ts_b = any(
                            eff_arg_bc[i][0]
                            for i in bs_origs
                            if 0 <= i < len(eff_arg_bc)
                        ) or (any_arg_sdk if (bs_prm and not bs_origs) else False)
                        tp_b = any(
                            eff_arg_bc[i][1]
                            for i in bs_origs
                            if 0 <= i < len(eff_arg_bc)
                        ) or (any_arg_prm if (bs_prm and not bs_origs) else False)
                        bc_ex_t.append((bs_s or ts_b, tp_b))
                    record_cap_param_cb_invocation(
                        b_cidx, [], cur_env, sdk_set, prm_set, extra_arg_taints=bc_ex_t
                    )
            return mut_sdk

        def execute_vid_callables(
            rvid: str,
            call_args: list[list[tuple[str, str]]],
            cur_env: dict[str, str],
            sdk_set: set[str],
            prm_set: set[str],
            extra_arg_taints: list[tuple[bool, bool]] | None = None,
        ) -> tuple[bool, bool, bool]:
            # Returns (ret_sdk, ret_prm, mut_sdk)
            ret_s = False
            ret_p = False
            mut_s = False
            arg_ts = [eval_expr(a, cur_env, sdk_set, prm_set) for a in call_args]
            if extra_arg_taints:
                for k_i in range(min(len(arg_ts), len(extra_arg_taints))):
                    arg_ts[k_i] = (
                        arg_ts[k_i][0] or extra_arg_taints[k_i][0],
                        arg_ts[k_i][1] or extra_arg_taints[k_i][1],
                    )
            elif extra_arg_taints and not arg_ts:
                arg_ts = list(extra_arg_taints)
            any_s = any(x[0] for x in arg_ts)
            any_p = any(x[1] for x in arg_ts)
            any_cb = any(
                len(unwrap_outer_parens(a)) == 1
                and unwrap_outer_parens(a)[0][0] == "IDENT"
                and cur_env.get(unwrap_outer_parens(a)[0][1], "") in cb_param_vids
                for a in call_args
            )

            cand_exec_vids = [rvid] + [
                pv for pv in pointee_of.get(rvid, set()) if pv != rvid
            ]
            for exec_vid in cand_exec_vids:
                if exec_vid in var_closures and exec_vid not in active_closure_vids:
                    active_closure_vids.add(exec_vid)
                    try:
                        for csig, cbody, cenv_s, ckey_s in list(
                            var_closures[exec_vid]
                        ):
                            exec_closure_in_caller(
                                csig,
                                cbody,
                                cenv_s,
                                call_args,
                                cur_env,
                                ckey_s,
                                sdk_set,
                                prm_set,
                                extra_arg_taints=extra_arg_taints,
                            )
                            cl_s, cl_p = eval_closure_expr(
                                csig, cbody, cenv_s, ckey_s, sdk_set, prm_set
                            )
                            ret_s = ret_s or cl_s or (cl_p and any_s)
                            ret_p = ret_p or (cl_p and any_p)
                    finally:
                        active_closure_vids.discard(exec_vid)

            seen_fts_exec: set[tuple[str, str | None, str, str | None]] = set()
            for exec_vid in cand_exec_vids:
                seen_fts_exec.update(var_func_targets.get(exec_vid, ()))
            for tpkg, trecv, tfn, bound_rv in list(seen_fts_exec):
                if tpkg == "#param":
                    record_param_cb_invocation(
                        int(tfn),
                        call_args,
                        cur_env,
                        sdk_set,
                        prm_set,
                        extra_arg_taints=extra_arg_taints,
                    )
                    if int(tfn) >= 0:
                        ret_s = ret_s or any_s
                        ret_p = ret_p or True
                    continue
                if tpkg == "#cap_param":
                    record_cap_param_cb_invocation(
                        int(tfn),
                        call_args,
                        cur_env,
                        sdk_set,
                        prm_set,
                        extra_arg_taints=extra_arg_taints,
                    )
                    ret_s = ret_s or any_s
                    ret_p = ret_p or True
                    continue
                if tpkg in ("#ext", "#ret_param", "#ret_cap_param"):
                    continue
                fkey_t = (tpkg, trecv, tfn)
                if apply_fkey_side_effects(
                    fkey_t,
                    call_args,
                    cur_env,
                    sdk_set,
                    prm_set,
                    any_s,
                    any_p,
                    any_cb,
                    bound_rvid=bound_rv,
                    caller_arg_taints=arg_ts,
                ):
                    mut_s = True
                if fkey_t in tainted_ret_funcs or fkey_t in leaky_err_funcs:
                    ret_s = True
                if fkey_t in passthrough_ret_funcs or fkey_t in passthrough_err_funcs:
                    b_s = bool(
                        bound_rv
                        and (
                            bound_rv in sdk_set
                            or any(pv in sdk_set for pv in pointee_of.get(bound_rv, ()))
                        )
                    )
                    b_p = bool(
                        bound_rv
                        and (
                            bound_rv in prm_set
                            or any(pv in prm_set for pv in pointee_of.get(bound_rv, ()))
                        )
                    )
                    ret_s = ret_s or b_s or any_s
                    ret_p = ret_p or b_p or any_p
            return ret_s, ret_p, mut_s

        def apply_call_side_effects(
            raw_callee: list[tuple[str, str]],
            call_args: list[list[tuple[str, str]]],
            cur_env: dict[str, str],
            sdk_set: set[str],
            prm_set: set[str],
            extra_arg_taints: list[tuple[bool, bool]] | None = None,
        ) -> None:
            nonlocal panics_sdk, panics_prm, calls_param_cb_sdk
            callee = strip_generic_instantiation(unwrap_outer_parens(raw_callee))
            arg_taints = [eval_expr(a, cur_env, sdk_set, prm_set) for a in call_args]
            if extra_arg_taints:
                for idx_a in range(min(len(arg_taints), len(extra_arg_taints))):
                    arg_taints[idx_a] = (
                        arg_taints[idx_a][0] or extra_arg_taints[idx_a][0],
                        arg_taints[idx_a][1] or extra_arg_taints[idx_a][1],
                    )
                if not arg_taints:
                    arg_taints = list(extra_arg_taints)
            any_arg_sdk = any(s for s, _ in arg_taints)
            any_arg_prm = any(p for _, p in arg_taints)
            any_arg_is_cb_param = any(
                len(unwrap_outer_parens(a)) == 1
                and unwrap_outer_parens(a)[0][0] == "IDENT"
                and cur_env.get(unwrap_outer_parens(a)[0][1], "") in cb_param_vids
                for a in call_args
            )

            if (
                len(callee) == 1
                and callee[0] == ("IDENT", "panic")
                and is_unshadowed_builtin("panic", cur_env)
            ):
                if any_arg_sdk:
                    panics_sdk = True
                if any_arg_prm:
                    panics_prm = True
                return

            callee_mut_sdk = False
            if len(callee) == 1 and callee[0][0] == "IDENT" and callee[0][1] in cur_env:
                cvid = cur_env[callee[0][1]]
                if cvid in cb_param_vids and any_arg_sdk:
                    calls_param_cb_sdk = True
                if cvid in sdk_set or any_arg_sdk or any_arg_prm:
                    record_taint_on_vid(
                        cvid,
                        cvid in sdk_set or any_arg_sdk,
                        any_arg_prm,
                        sdk_set,
                        prm_set,
                        propagate_aliases=True,
                    )
                if cvid in sdk_set:
                    callee_mut_sdk = True
                    if any_arg_is_cb_param:
                        calls_param_cb_sdk = True

            # Execute closures & indirect function/method targets attached to callee's roots (`g()`, `s[0]()`, `(*(&p))()`, `(<-ch)()`).
            cal_roots_exec: set[str] = set()
            cal_root = extract_lhs_root_ident(callee)
            if cal_root:
                cal_roots_exec.add(cal_root)
            if not (
                len(callee) >= 3
                and callee[-2] == ("PUNCT", ".")
                and callee[-1][0] == "IDENT"
            ):
                cal_roots_exec.update(extract_call_chain_storage_roots(callee))
            found_vid_repo_callable = False
            has_ext_or_open_target = False
            for cr_nm in cal_roots_exec:
                cal_rvid = cur_env.get(cr_nm)
                if cal_rvid:
                    for cv_chk in {cal_rvid} | pointee_of.get(cal_rvid, set()):
                        if var_closures.get(cv_chk):
                            found_vid_repo_callable = True
                        for fp_chk, _, ffn_chk, _ in var_func_targets.get(cv_chk, ()):
                            if (
                                fp_chk == "#ext"
                                or fp_chk == "#cap_param"
                                or (fp_chk == "#param" and int(ffn_chk) >= 0)
                            ):
                                has_ext_or_open_target = True
                            elif fp_chk not in (
                                "#param",
                                "#cap_param",
                                "#ret_param",
                                "#ret_cap_param",
                            ):
                                found_vid_repo_callable = True
                    _, _, vmut = execute_vid_callables(
                        cal_rvid,
                        call_args,
                        cur_env,
                        sdk_set,
                        prm_set,
                        extra_arg_taints=extra_arg_taints,
                    )
                    if vmut:
                        callee_mut_sdk = True

            is_std_fmt_or_errors = False
            recv_for_mut: list[tuple[str, str]] = []
            sh_map_se, _ = build_shadow_maps(cur_env)
            for ca_idx_fk, ca_fk in enumerate(call_args):
                for arg_ft in extract_func_targets_in_expr(
                    ca_fk,
                    cur_env,
                    sh_map_se,
                    f"{scope_prefix}.argfk@{ca_idx_fk}",
                    cur_env,
                ):
                    if arg_ft[0] not in (
                        "#ext",
                        "#param",
                        "#cap_param",
                        "#ret_param",
                        "#ret_cap_param",
                    ):
                        called_fkeys.add((arg_ft[0], arg_ft[1], arg_ft[2]))

            if (
                len(callee) == 1
                and callee[0] == ("IDENT", "copy")
                and is_unshadowed_builtin("copy", cur_env)
                and len(call_args) == 2
            ):
                for c_dnm in extract_call_chain_storage_roots(call_args[0]):
                    c_dvid = cur_env.get(c_dnm)
                    if c_dvid:
                        attach_expr_closures_to_vid(
                            c_dvid,
                            call_args[1],
                            cur_env,
                            cur_env,
                            sh_map_se,
                            f"{scope_prefix}.copycb",
                            propagate_aliases=True,
                        )

            # Nested call as callee (including indexed call results like `wrapSlice(set)[0](raw)`).
            cal_core = callee
            while cal_core and cal_core[-1] == ("PUNCT", "]"):
                ob_cc = find_matching_open_delim(cal_core, len(cal_core) - 1, "[", "]")
                if ob_cc <= 0:
                    break
                cal_core = unwrap_outer_parens(cal_core[:ob_cc])
            if cal_core and cal_core[-1] == ("PUNCT", ")"):
                cal_s, _ = eval_expr(callee, cur_env, sdk_set, prm_set)
                if cal_s:
                    callee_mut_sdk = True
                    if any_arg_is_cb_param:
                        calls_param_cb_sdk = True
                op_ic = find_matching_open_delim(cal_core, len(cal_core) - 1, "(", ")")
                if op_ic > 0:
                    inner_cal = unwrap_outer_parens(cal_core[:op_ic])
                    inner_args = [
                        strip_edge_semis(ia)
                        for ia in split_top_level(cal_core[op_ic + 1 : -1], ("PUNCT", ","))
                        if strip_edge_semis(ia)
                    ]
                    if (
                        len(inner_cal) == 1
                        and inner_cal[0] == ("IDENT", "append")
                        and is_unshadowed_builtin("append", cur_env)
                    ):
                        for ap_idx, ap_arg in enumerate(inner_args):
                            ap_clean = (
                                strip_edge_semis(ap_arg[:-1])
                                if ap_arg and ap_arg[-1] == ("PUNCT", "...")
                                else ap_arg
                            )
                            apply_call_side_effects(
                                ap_clean,
                                call_args,
                                cur_env,
                                sdk_set,
                                prm_set,
                                extra_arg_taints=arg_taints,
                            )
                            for ap_ft in extract_func_targets_in_expr(
                                ap_clean,
                                cur_env,
                                sh_map_se,
                                f"{scope_prefix}.apcal@{ap_idx}",
                                cur_env,
                            ):
                                if ap_ft[0] not in (
                                    "#param",
                                    "#cap_param",
                                    "#ret_param",
                                    "#ret_cap_param",
                                ):
                                    if apply_fkey_side_effects(
                                        (ap_ft[0], ap_ft[1], ap_ft[2]),
                                        call_args,
                                        cur_env,
                                        sdk_set,
                                        prm_set,
                                        any_arg_sdk,
                                        any_arg_prm,
                                        any_arg_is_cb_param,
                                        bound_rvid=ap_ft[3],
                                        caller_arg_taints=arg_taints,
                                    ):
                                        callee_mut_sdk = True
                    for ifk in resolve_callee_fkeys(inner_cal, cur_env, sh_map_se):
                        for raw_rp, _, raw_rfn, _ in func_returned_targets.get(ifk, ()):
                            if raw_rp in ("#ret_param", "#ret_cap_param"):
                                r_pidx = int(raw_rfn)
                                if 0 <= r_pidx < len(inner_args):
                                    fwd_cal = unwrap_outer_parens(inner_args[r_pidx])
                                    apply_call_side_effects(
                                        fwd_cal,
                                        call_args,
                                        cur_env,
                                        sdk_set,
                                        prm_set,
                                        extra_arg_taints=arg_taints,
                                    )
                                    if (
                                        fwd_cal
                                        and fwd_cal[0] == ("IDENT", "func")
                                        and fwd_cal[-1] == ("PUNCT", "}")
                                    ):
                                        ft_fc, cb_fc = consume_one_type(fwd_cal, 0)
                                        if cb_fc < len(fwd_cal) and fwd_cal[cb_fc] == (
                                            "PUNCT",
                                            "{",
                                        ):
                                            exec_closure_in_caller(
                                                ft_fc,
                                                fwd_cal[cb_fc + 1 : -1],
                                                dict(cur_env),
                                                call_args,
                                                cur_env,
                                                f"{scope_prefix}.retcb@{r_pidx}",
                                                sdk_set,
                                                prm_set,
                                                extra_arg_taints=arg_taints,
                                            )
                        for rt_pkg, rt_recv, rt_fn, rt_brv in specialize_returned_fts_for_call(
                            ifk,
                            inner_args,
                            cur_env,
                            sh_map_se,
                            f"{scope_prefix}.ncal",
                            cur_env,
                        ):
                            if rt_pkg not in (
                                "#param",
                                "#cap_param",
                                "#ret_param",
                                "#ret_cap_param",
                            ):
                                if apply_fkey_side_effects(
                                    (rt_pkg, rt_recv, rt_fn),
                                    call_args,
                                    cur_env,
                                    sdk_set,
                                    prm_set,
                                    any_arg_sdk,
                                    any_arg_prm,
                                    any_arg_is_cb_param,
                                    bound_rvid=rt_brv,
                                    caller_arg_taints=arg_taints,
                                ):
                                    callee_mut_sdk = True

            is_pure_aws_scalar_helper = False
            is_ext_s3_client_op = False
            if len(callee) == 1 and callee[0][0] == "IDENT" and callee[0][1] not in cur_env:
                fn_nm = callee[0][1]
                fkey_c = (cur_pkg, None, fn_nm)
                if apply_fkey_side_effects(
                    fkey_c,
                    call_args,
                    cur_env,
                    sdk_set,
                    prm_set,
                    any_arg_sdk,
                    any_arg_prm,
                    any_arg_is_cb_param,
                    caller_arg_taints=arg_taints,
                ):
                    callee_mut_sdk = True
                for fp_p, fr_p, ff_p, fb_p in pkg_var_func_targets.get(
                    (cur_pkg, fn_nm), ()
                ):
                    if apply_fkey_side_effects(
                        (fp_p, fr_p, ff_p),
                        call_args,
                        cur_env,
                        sdk_set,
                        prm_set,
                        any_arg_sdk,
                        any_arg_prm,
                        any_arg_is_cb_param,
                        bound_rvid=fb_p,
                        caller_arg_taints=arg_taints,
                    ):
                        callee_mut_sdk = True
            elif (
                len(callee) >= 3
                and callee[-2] == ("PUNCT", ".")
                and callee[-1][0] == "IDENT"
            ):
                m_nm = callee[-1][1]
                r_part = strip_generic_instantiation(callee[:-2])
                if len(r_part) == 1 and r_part[0][0] == "IDENT":
                    ral = r_part[0][1]
                    std_c = resolve_std_pkg(ral, cur_env)
                    if std_c == "errors" and m_nm == "As" and len(call_args) >= 2:
                        has_ext_or_open_target = True
                        ec_bad, ec_origs = expr_has_tainted_errcode(
                            call_args[0], cur_env, sh_map_se, sdk_set, prm_set
                        )
                        if ec_bad or ec_origs:
                            for anm_e in extract_addr_targets(
                                call_args[1]
                            ) + extract_shared_storage_roots(call_args[1]):
                                avid_e = cur_env.get(anm_e)
                                if avid_e:
                                    if ec_bad:
                                        mark_errcode_taint_on_vid(avid_e)
                                    if ec_origs:
                                        param_origins.setdefault(
                                            avid_e, set()
                                        ).update(ec_origs)
                    elif (
                        std_c == "errors" and m_nm in ("New", "Join", "Unwrap", "Is")
                    ) or (
                        std_c == "fmt"
                        and m_nm in ("Errorf", "Sprintf", "Sprint", "Sprintln")
                    ):
                        is_std_fmt_or_errors = True
                    elif (
                        std_c == "io"
                        and m_nm in ("ReadAll", "Copy", "CopyBuffer", "CopyN")
                    ):
                        if m_nm == "ReadAll" and len(call_args) == 1 and is_clean_s3_body_expr(
                            call_args[0], cur_env
                        ):
                            is_pure_aws_scalar_helper = True
                        elif (
                            m_nm in ("Copy", "CopyBuffer", "CopyN")
                            and len(call_args) >= 2
                            and is_clean_s3_body_expr(call_args[1], cur_env)
                            and not arg_taints[0][0]
                        ):
                            is_pure_aws_scalar_helper = True
                    elif (
                        m_nm in AWS_SCALAR_PTR_HELPERS
                        and len(call_args) == 1
                        and is_aws_pkg_qualifier(
                            ral, cur_pkg, fctx, pkg_all_declared, set(sh_map_se.keys())
                        )
                    ):
                        is_pure_aws_scalar_helper = True
                    elif (
                        std_c is None
                        and ral not in cur_env
                        and ral not in pkg_all_declared.get(cur_pkg, ())
                    ):
                        for tpkg in fctx.repo_imports.get(ral, ()):
                            fkey_c = (tpkg, None, m_nm)
                            if apply_fkey_side_effects(
                                fkey_c,
                                call_args,
                                cur_env,
                                sdk_set,
                                prm_set,
                                any_arg_sdk,
                                any_arg_prm,
                                any_arg_is_cb_param,
                                caller_arg_taints=arg_taints,
                            ):
                                callee_mut_sdk = True
                            for fp_p, fr_p, ff_p, fb_p in pkg_var_func_targets.get(
                                (tpkg, m_nm), ()
                            ):
                                if apply_fkey_side_effects(
                                    (fp_p, fr_p, ff_p),
                                    call_args,
                                    cur_env,
                                    sdk_set,
                                    prm_set,
                                    any_arg_sdk,
                                    any_arg_prm,
                                    any_arg_is_cb_param,
                                    bound_rvid=fb_p,
                                    caller_arg_taints=arg_taints,
                                ):
                                    callee_mut_sdk = True
                if (
                    not is_std_fmt_or_errors
                    and not is_pure_aws_scalar_helper
                    and (
                        m_nm in S3_CLIENT_OPS
                        or m_nm in ("NewFromConfig", "New")
                    )
                    and not resolve_callee_fkeys(callee, cur_env, sh_map_se)
                ):
                    is_ext_s3_client_op = True
                if (
                    not is_std_fmt_or_errors
                    and not is_pure_aws_scalar_helper
                    and not is_ext_s3_client_op
                    and is_clean_s3_body_expr(r_part, cur_env)
                    and (
                        (m_nm == "Close" and len(call_args) == 0)
                        or (
                            m_nm == "Read"
                            and len(call_args) == 1
                            and not arg_taints[0][0]
                        )
                    )
                ):
                    is_pure_aws_scalar_helper = True
                if (
                    not is_std_fmt_or_errors
                    and not is_pure_aws_scalar_helper
                    and not is_ext_s3_client_op
                ):
                    sm_vid_se = (
                        cur_env.get(r_part[0][1], "")
                        if (len(r_part) == 1 and r_part[0][0] == "IDENT")
                        else ""
                    )
                    is_smithy_errcode = (
                        m_nm == "ErrorCode"
                        and not call_args
                        and bool(sm_vid_se)
                        and sm_vid_se in smithy_err_vids
                        and not vid_has_tainted_errcode(sm_vid_se)
                    )
                    if not is_smithy_errcode:
                        recv_for_mut = r_part
                        r_taint_s, r_taint_p = eval_expr(
                            r_part, cur_env, sdk_set, prm_set
                        )
                        any_arg_sdk = any_arg_sdk or r_taint_s
                        any_arg_prm = any_arg_prm or r_taint_p
                        r_unw_se = unwrap_outer_parens(r_part)
                        cand_recvs = infer_expr_named_types(
                            r_part,
                            cur_pkg,
                            fctx,
                            declared_types,
                            var_known_types,
                            func_return_types,
                            sh_map_se,
                            type_body_map,
                        )
                        if not (
                            len(r_unw_se) == 1
                            and r_unw_se[0][0] == "IDENT"
                            and r_unw_se[0][1] in cur_env
                        ):
                            cand_recvs |= (
                                resolve_named_type_refs(r_part, cur_pkg, fctx)
                                & declared_types
                            )
                        cand_recvs = expand_receiver_types(cand_recvs)
                        if (
                            not is_non_method_pkg_prefix(r_part, cur_env)
                            and not is_s3_sdk_data_expr(r_part, cur_env)
                            and (
                                not cand_recvs
                                or expr_may_be_interface(r_part, cur_env)
                                or bool(cand_recvs & iface_or_err_types)
                            )
                        ):
                            cand_recvs |= expand_receiver_types(
                                methods_by_name.get(m_nm, set())
                            )
                        for rn in cand_recvs:
                            if m_nm in type_leaky_val_members.get(rn, ()):
                                callee_mut_sdk = True
                                if any_arg_is_cb_param:
                                    calls_param_cb_sdk = True
                            mkey_c = (rn[0], rn[1], m_nm)
                            if apply_fkey_side_effects(
                                mkey_c,
                                call_args,
                                cur_env,
                                sdk_set,
                                prm_set,
                                any_arg_sdk,
                                any_arg_prm,
                                any_arg_is_cb_param,
                                caller_arg_taints=arg_taints,
                                recv_expr=r_part,
                            ):
                                callee_mut_sdk = True
                        if not cand_recvs and not is_non_method_pkg_prefix(
                            r_part, cur_env
                        ):
                            if m_nm in all_val_members:
                                callee_mut_sdk = True
                                if any_arg_is_cb_param:
                                    calls_param_cb_sdk = True

            if (
                len(callee) >= 3
                and callee[-2] == ("PUNCT", ".")
                and callee[-1][0] == "IDENT"
            ):
                m_cb_nm = callee[-1][1]
                if (
                    m_cb_nm in ("Set", "SetMapIndex", "Send", "TrySend")
                    and recv_for_mut
                    and call_args
                ):
                    for r_dnm in extract_call_chain_storage_roots(recv_for_mut):
                        r_dvid = cur_env.get(r_dnm)
                        if r_dvid:
                            for t_dvid in {r_dvid} | pointee_of.get(r_dvid, set()):
                                attach_expr_closures_to_vid(
                                    t_dvid,
                                    call_args[-1],
                                    cur_env,
                                    cur_env,
                                    sh_map_se,
                                    f"{scope_prefix}.rfsetcb",
                                    propagate_aliases=True,
                                )
                elif m_cb_nm == "Copy" and len(call_args) == 2:
                    for r_dnm in extract_call_chain_storage_roots(call_args[0]):
                        r_dvid = cur_env.get(r_dnm)
                        if r_dvid:
                            for t_dvid in {r_dvid} | pointee_of.get(r_dvid, set()):
                                attach_expr_closures_to_vid(
                                    t_dvid,
                                    call_args[1],
                                    cur_env,
                                    cur_env,
                                    sh_map_se,
                                    f"{scope_prefix}.rfcpcb",
                                    propagate_aliases=True,
                                )
                elif m_cb_nm in ("Call", "CallSlice") and recv_for_mut:
                    rf_taints = [(any_arg_sdk, any_arg_prm)]
                    for ft_rc, bd_rc, pos_rc in extract_closures_in_expr(recv_for_mut):
                        exec_closure_in_caller(
                            ft_rc,
                            bd_rc,
                            dict(cur_env),
                            call_args,
                            cur_env,
                            f"{scope_prefix}.rfcl@{pos_rc}",
                            sdk_set,
                            prm_set,
                            extra_arg_taints=rf_taints,
                        )
                    for r_fn_nm in extract_call_chain_storage_roots(recv_for_mut):
                        r_fn_vid = cur_env.get(r_fn_nm)
                        if r_fn_vid:
                            _, _, r_vmut = execute_vid_callables(
                                r_fn_vid,
                                call_args,
                                cur_env,
                                sdk_set,
                                prm_set,
                                extra_arg_taints=rf_taints,
                            )
                            if r_vmut:
                                callee_mut_sdk = True
                    for rf_ft in extract_func_targets_in_expr(
                        recv_for_mut,
                        cur_env,
                        sh_map_se,
                        f"{scope_prefix}.rfcallft",
                        cur_env,
                    ):
                        if rf_ft[0] == "#param":
                            record_param_cb_invocation(
                                int(rf_ft[2]),
                                call_args,
                                cur_env,
                                sdk_set,
                                prm_set,
                                extra_arg_taints=rf_taints,
                            )
                        elif rf_ft[0] == "#cap_param":
                            record_cap_param_cb_invocation(
                                int(rf_ft[2]),
                                call_args,
                                cur_env,
                                sdk_set,
                                prm_set,
                                extra_arg_taints=rf_taints,
                            )
                        elif rf_ft[0] not in ("#ret_param", "#ret_cap_param"):
                            if apply_fkey_side_effects(
                                (rf_ft[0], rf_ft[1], rf_ft[2]),
                                call_args,
                                cur_env,
                                sdk_set,
                                prm_set,
                                any_arg_sdk,
                                any_arg_prm,
                                any_arg_is_cb_param,
                                bound_rvid=rf_ft[3],
                                caller_arg_taints=rf_taints,
                            ):
                                callee_mut_sdk = True

            # Structural callee function-target execution (`(makeF)()(raw)`, `([]func() func(error){makeF})[0]()(raw)`, `bind(f)(e)`)
            # plus external higher-order callback invocation (`sync.Once.Do`, `sort.Slice`, `slices.SortFunc`, `strings.Map`, `bytes.Map`, `time.AfterFunc`).
            is_builtin_cal = (
                len(callee) == 1
                and callee[0][0] == "IDENT"
                and callee[0][1]
                in (
                    "append",
                    "cap",
                    "clear",
                    "close",
                    "complex",
                    "copy",
                    "delete",
                    "imag",
                    "len",
                    "make",
                    "max",
                    "min",
                    "new",
                    "panic",
                    "print",
                    "println",
                    "real",
                    "recover",
                )
                and is_unshadowed_builtin(callee[0][1], cur_env)
            )
            is_closure_lit_cal = callee[:1] == [("IDENT", "func")]
            is_pure_query_builtin = (
                is_builtin_cal and callee[0][1] in ("len", "cap")
            )
            cal_direct_fts: set[tuple[str, str | None, str, str | None]] = set()
            if (
                not is_builtin_cal
                and not is_closure_lit_cal
                and not is_std_fmt_or_errors
                and not is_pure_aws_scalar_helper
                and not is_ext_s3_client_op
            ):
                cal_direct_fts = extract_func_targets_in_expr(
                    callee,
                    cur_env,
                    sh_map_se,
                    f"{scope_prefix}.calft",
                    cur_env,
                )
                for c_ft in cal_direct_fts:
                    if c_ft[0] == "#param":
                        record_param_cb_invocation(
                            int(c_ft[2]),
                            call_args,
                            cur_env,
                            sdk_set,
                            prm_set,
                            extra_arg_taints=extra_arg_taints,
                        )
                    elif c_ft[0] == "#cap_param":
                        record_cap_param_cb_invocation(
                            int(c_ft[2]),
                            call_args,
                            cur_env,
                            sdk_set,
                            prm_set,
                            extra_arg_taints=extra_arg_taints,
                        )
                    elif c_ft[0] not in ("#ret_param", "#ret_cap_param"):
                        if apply_fkey_side_effects(
                            (c_ft[0], c_ft[1], c_ft[2]),
                            call_args,
                            cur_env,
                            sdk_set,
                            prm_set,
                            any_arg_sdk,
                            any_arg_prm,
                            any_arg_is_cb_param,
                            bound_rvid=c_ft[3],
                            caller_arg_taints=arg_taints,
                        ):
                            callee_mut_sdk = True

            has_known_repo_target = found_vid_repo_callable or any(
                ft[0]
                not in ("#ext", "#param", "#cap_param", "#ret_param", "#ret_cap_param")
                for ft in cal_direct_fts
            )
            if any(
                ft[0] == "#ext"
                or ft[0] == "#cap_param"
                or (ft[0] == "#param" and int(ft[2]) >= 0)
                for ft in cal_direct_fts
            ):
                has_ext_or_open_target = True
            if (
                len(callee) == 1
                and callee[0][0] == "IDENT"
                and callee[0][1] not in cur_env
            ):
                if (cur_pkg, None, callee[0][1]) in func_has_body:
                    has_known_repo_target = True
                for fp_p, _, _, _ in pkg_var_func_targets.get(
                    (cur_pkg, callee[0][1]), ()
                ):
                    if fp_p == "#ext":
                        has_ext_or_open_target = True
                    else:
                        has_known_repo_target = True
            if (
                not is_builtin_cal
                and not is_closure_lit_cal
                and not is_std_fmt_or_errors
                and not is_pure_aws_scalar_helper
                and (not has_known_repo_target or has_ext_or_open_target)
                and call_args
            ):
                ext_cb_taints = [
                    (any_arg_sdk, any_arg_prm),
                    (any_arg_sdk, any_arg_prm),
                ]
                for ca_idx_e, ca_ext in enumerate(call_args):
                    for ft_ec, bd_ec, pos_ec in extract_closures_in_expr(ca_ext):
                        exec_closure_in_caller(
                            ft_ec,
                            bd_ec,
                            dict(cur_env),
                            [],
                            cur_env,
                            f"{scope_prefix}.extcb@{ca_idx_e}_{pos_ec}",
                            sdk_set,
                            prm_set,
                            extra_arg_taints=ext_cb_taints,
                        )
                    for ca_rnm in extract_call_chain_storage_roots(ca_ext):
                        ca_vid_e = cur_env.get(ca_rnm)
                        if ca_vid_e:
                            _, _, ext_vmut = execute_vid_callables(
                                ca_vid_e,
                                [],
                                cur_env,
                                sdk_set,
                                prm_set,
                                extra_arg_taints=ext_cb_taints,
                            )
                            if ext_vmut:
                                callee_mut_sdk = True
                    for ext_ft in extract_func_targets_in_expr(
                        ca_ext,
                        cur_env,
                        sh_map_se,
                        f"{scope_prefix}.extft@{ca_idx_e}",
                        cur_env,
                    ):
                        if ext_ft[0] == "#param":
                            record_param_cb_invocation(
                                int(ext_ft[2]),
                                [],
                                cur_env,
                                sdk_set,
                                prm_set,
                                extra_arg_taints=ext_cb_taints,
                            )
                        elif ext_ft[0] == "#cap_param":
                            record_cap_param_cb_invocation(
                                int(ext_ft[2]),
                                [],
                                cur_env,
                                sdk_set,
                                prm_set,
                                extra_arg_taints=ext_cb_taints,
                            )
                        elif ext_ft[0] not in ("#ret_param", "#ret_cap_param"):
                            if apply_fkey_side_effects(
                                (ext_ft[0], ext_ft[1], ext_ft[2]),
                                [],
                                cur_env,
                                sdk_set,
                                prm_set,
                                any_arg_sdk,
                                any_arg_prm,
                                any_arg_is_cb_param,
                                bound_rvid=ext_ft[3],
                                caller_arg_taints=ext_cb_taints,
                            ):
                                callee_mut_sdk = True

            if (
                not is_std_fmt_or_errors
                and not is_pure_aws_scalar_helper
                and not is_ext_s3_client_op
                and not is_pure_query_builtin
                and (any_arg_sdk or any_arg_prm or callee_mut_sdk)
            ):
                all_p_origs_se: set[int] = set()
                if any_arg_prm and (
                    not has_known_repo_target or has_ext_or_open_target
                ):
                    for ca_o in call_args:
                        all_p_origs_se.update(expr_param_origins(ca_o, cur_env))
                if recv_for_mut:
                    r_roots_all = extract_call_chain_storage_roots(recv_for_mut)
                    r_root_single = extract_lhs_root_ident(recv_for_mut)
                    if r_root_single:
                        r_roots_all.append(r_root_single)
                    for r_root in set(r_roots_all):
                        r_vid = cur_env.get(r_root)
                        if r_vid:
                            if any_arg_sdk or callee_mut_sdk or all_p_origs_se:
                                propagate_through_field_alias_vid(
                                    r_vid,
                                    any_arg_sdk or callee_mut_sdk,
                                    all_p_origs_se,
                                )
                            for t_rvid in {r_vid} | pointee_of.get(r_vid, set()):
                                record_taint_on_vid(
                                    t_rvid,
                                    any_arg_sdk or callee_mut_sdk,
                                    any_arg_prm,
                                    sdk_set,
                                    prm_set,
                                    propagate_aliases=True,
                                )
                for a in call_args:
                    if any_arg_sdk or callee_mut_sdk or all_p_origs_se:
                        if (
                            not has_known_repo_target
                            or has_ext_or_open_target
                            or callee_mut_sdk
                        ):
                            apply_special_ptr_write_from_expr(
                                a,
                                cur_env,
                                sh_map_se,
                                any_arg_sdk or callee_mut_sdk,
                                all_p_origs_se,
                            )
                        record_expr_type_field_taint(
                            a,
                            cur_env,
                            sh_map_se,
                            require_addr_or_mut=True,
                            e_sdk_f=(any_arg_sdk or callee_mut_sdk),
                            param_origs_f=all_p_origs_se,
                        )
                    for root_nm in set(extract_call_chain_storage_roots(a)):
                        vid = cur_env.get(root_nm)
                        if vid:
                            if (
                                not has_known_repo_target
                                or has_ext_or_open_target
                                or callee_mut_sdk
                            ) and (any_arg_sdk or callee_mut_sdk or all_p_origs_se):
                                mark_s3_output_taint_on_vid(vid)
                            if any_arg_sdk or callee_mut_sdk or all_p_origs_se:
                                propagate_through_field_alias_vid(
                                    vid,
                                    any_arg_sdk or callee_mut_sdk,
                                    all_p_origs_se,
                                )
                            for t_avid in {vid} | pointee_of.get(vid, set()):
                                record_taint_on_vid(
                                    t_avid,
                                    any_arg_sdk or callee_mut_sdk,
                                    any_arg_prm,
                                    sdk_set,
                                    prm_set,
                                    propagate_aliases=True,
                                )

        def is_clean_s3_client_init_expr(
            val_toks: list[tuple[str, str]],
            env_c: dict[str, str],
            sh_c: dict[str, set[tuple[str, str]]],
            sdk_set: set[str],
            prm_set: set[str],
        ) -> bool:
            vt = unwrap_outer_parens(strip_edge_semis(val_toks))
            if not vt:
                return False
            if vt == [("IDENT", "nil")] and is_unshadowed_builtin("nil", env_c):
                return True
            if len(vt) == 1 and vt[0][0] == "IDENT":
                cv = env_c.get(vt[0][1])
                return bool(cv and cv in clean_s3_client_vids)
            if vt[-1] == ("PUNCT", ")"):
                op_c = find_matching_open_delim(vt, len(vt) - 1, "(", ")")
                if op_c > 0:
                    cal_c = strip_generic_instantiation(unwrap_outer_parens(vt[:op_c]))
                    if (
                        len(cal_c) == 3
                        and cal_c[0][0] == "IDENT"
                        and cal_c[1] == ("PUNCT", ".")
                        and cal_c[2] in (("IDENT", "NewFromConfig"), ("IDENT", "New"))
                        and is_aws_pkg_qualifier(
                            cal_c[0][1],
                            cur_pkg,
                            fctx,
                            pkg_all_declared,
                            set(sh_c.keys()),
                        )
                        and not resolve_callee_fkeys(cal_c, env_c, sh_c)
                    ):
                        args_c = [
                            strip_edge_semis(a)
                            for a in split_top_level(vt[op_c + 1 : -1], ("PUNCT", ","))
                            if strip_edge_semis(a)
                        ]
                        for idx_ac, ac in enumerate(args_c):
                            cr_b_c, cr_o_c = expr_has_tainted_cfg_region(
                                ac, env_c, sh_c, sdk_set, prm_set
                            )
                            reads_param_cfg_region.update(
                                i for i in cr_o_c if i >= 0
                            )
                            if cr_b_c:
                                return False
                            if idx_ac > 0:
                                ac_s, _ = eval_expr(ac, env_c, sdk_set, prm_set)
                                if ac_s:
                                    return False
                        return True
            return False

        def eval_expr(
            etoks: list[tuple[str, str]],
            cur_env: dict[str, str],
            sdk_set: set[str],
            prm_set: set[str],
        ) -> tuple[bool, bool]:
            et = unwrap_outer_parens(etoks)
            if not et:
                return False, False
            if len(et) == 1:
                if et[0][0] in ("STRING", "NUM", "RUNE"):
                    return False, False
                if et[0] in (
                    ("IDENT", "nil"),
                    ("IDENT", "true"),
                    ("IDENT", "false"),
                ) and is_unshadowed_builtin(et[0][1], cur_env):
                    return False, False

            for eq_op in (("CMP", "=="), ("CMP", "!=")):
                eq_parts = split_top_level(et, eq_op)
                if len(eq_parts) == 2:
                    l_eq = unwrap_outer_parens(strip_edge_semis(eq_parts[0]))
                    r_eq = unwrap_outer_parens(strip_edge_semis(eq_parts[1]))
                    if l_eq == [("IDENT", "nil")] and is_unshadowed_builtin(
                        "nil", cur_env
                    ):
                        _, _ = eval_expr(r_eq, cur_env, sdk_set, prm_set)
                        return False, False
                    if r_eq == [("IDENT", "nil")] and is_unshadowed_builtin(
                        "nil", cur_env
                    ):
                        _, _ = eval_expr(l_eq, cur_env, sdk_set, prm_set)
                        return False, False

            sh_map, loc_cfg_names = build_shadow_maps(cur_env)

            if et[0] == ("IDENT", "func") and et[-1] == ("PUNCT", "}"):
                ft_slice, open_cb = consume_one_type(et, 0)
                if (
                    open_cb < len(et)
                    and et[open_cb] == ("PUNCT", "{")
                    and find_matching_brace(et, open_cb) == len(et) - 1
                ):
                    if type_tokens_expose_sdk(
                        ft_slice,
                        fctx,
                        cur_pkg,
                        leaky_types,
                        pkg_all_declared,
                        bound_tp,
                        local_leaky_types,
                    ):
                        return True, False
                    return eval_closure_expr(
                        ft_slice,
                        et[open_cb + 1 : -1],
                        dict(cur_env),
                        f"{scope_prefix}.lit@{len(et)}",
                        sdk_set,
                        prm_set,
                    )

            # Check single primary suffix ending in `)` (`x.(T)` or `callee(args)`).
            if et[-1] == ("PUNCT", ")"):
                open_p = find_matching_open_delim(et, len(et) - 1, "(", ")")
                if open_p >= 2 and et[open_p - 1] == ("PUNCT", "."):
                    prim_base = extract_primary_before_dot(et, open_p - 1)
                    if len(prim_base) == open_p - 1:
                        asserted_t = strip_edge_semis(et[open_p + 1 : -1])
                        if asserted_t == [("IDENT", "type")]:
                            return eval_expr(prim_base, cur_env, sdk_set, prm_set)
                        if type_tokens_expose_sdk(
                            asserted_t,
                            fctx,
                            cur_pkg,
                            leaky_types,
                            pkg_all_declared,
                            bound_tp,
                            local_leaky_types,
                        ):
                            return True, False
                        return eval_expr(prim_base, cur_env, sdk_set, prm_set)

                raw_callee = strip_edge_semis(et[:open_p])
                unwrapped_cal = unwrap_outer_parens(raw_callee)
                is_closure_cal = False
                if (
                    unwrapped_cal
                    and unwrapped_cal[0] == ("IDENT", "func")
                    and unwrapped_cal[-1] == ("PUNCT", "}")
                ):
                    _, cb_test = consume_one_type(unwrapped_cal, 0)
                    if (
                        cb_test < len(unwrapped_cal)
                        and unwrapped_cal[cb_test] == ("PUNCT", "{")
                        and find_matching_brace(unwrapped_cal, cb_test)
                        == len(unwrapped_cal) - 1
                    ):
                        is_closure_cal = True

                prim_cal = extract_primary_before_dot(et, open_p)
                if is_closure_cal or (open_p > 0 and len(prim_cal) == open_p):
                    call_args = [
                        strip_edge_semis(a)
                        for a in split_top_level(et[open_p + 1 : -1], ("PUNCT", ","))
                        if strip_edge_semis(a)
                    ]
                    apply_call_side_effects(
                        unwrapped_cal, call_args, cur_env, sdk_set, prm_set
                    )

                    if is_closure_cal:
                        ft_s, cb_open = consume_one_type(unwrapped_cal, 0)
                        cbody_s = unwrapped_cal[cb_open + 1 : -1]
                        ckey = f"{scope_prefix}.iife@{open_p}"
                        exec_closure_in_caller(
                            ft_s,
                            cbody_s,
                            dict(cur_env),
                            call_args,
                            cur_env,
                            ckey,
                            sdk_set,
                            prm_set,
                        )
                        c_leak, c_pass = eval_closure_expr(
                            ft_s, cbody_s, dict(cur_env), ckey, sdk_set, prm_set
                        )
                        arg_sdk = any(
                            eval_expr(a, cur_env, sdk_set, prm_set)[0] for a in call_args
                        )
                        arg_prm = any(
                            eval_expr(a, cur_env, sdk_set, prm_set)[1] for a in call_args
                        )
                        return (c_leak or (c_pass and arg_sdk)), (c_pass and arg_prm)

                    c_callee = strip_generic_instantiation(unwrapped_cal)
                    cal_root_e = extract_lhs_root_ident(c_callee)
                    cal_rvid_e = cur_env.get(cal_root_e) if cal_root_e else None
                    vid_call_s = False
                    vid_call_p = False
                    if cal_rvid_e:
                        vid_call_s, vid_call_p, _ = execute_vid_callables(
                            cal_rvid_e, call_args, cur_env, sdk_set, prm_set
                        )

                    if len(c_callee) == 1 and c_callee[0][0] == "IDENT":
                        fn_name = c_callee[0][1]
                        if fn_name in ("len", "cap") and is_unshadowed_builtin(
                            fn_name, cur_env
                        ):
                            return False, False
                        if fn_name in ("new", "make") and is_unshadowed_builtin(
                            fn_name, cur_env
                        ) and call_args:
                            if type_tokens_expose_sdk(
                                call_args[0],
                                fctx,
                                cur_pkg,
                                leaky_types,
                                pkg_all_declared,
                                bound_tp,
                                local_leaky_types,
                            ):
                                return True, False
                        if fn_name == "recover" and is_unshadowed_builtin(
                            "recover", cur_env
                        ):
                            return panics_sdk, panics_prm
                        if fn_name in cur_env:
                            lvid = cur_env[fn_name]
                            a_s = any(
                                eval_expr(a, cur_env, sdk_set, prm_set)[0]
                                for a in call_args
                            )
                            a_p = any(
                                eval_expr(a, cur_env, sdk_set, prm_set)[1]
                                for a in call_args
                            )
                            pt_s = any(
                                pv in sdk_set for pv in pointee_of.get(lvid, ())
                            )
                            pt_p = any(
                                pv in prm_set for pv in pointee_of.get(lvid, ())
                            )
                            return (
                                vid_call_s or lvid in sdk_set or pt_s or a_s
                            ), (vid_call_p or lvid in prm_set or pt_p or a_p)

                        key = (cur_pkg, None, fn_name)
                        if (
                            key in leaky_err_funcs
                            or key in tainted_ret_funcs
                            or fn_name in leaky_vals.get(cur_pkg, ())
                            or fn_name in tainted_pkg_vals.get(cur_pkg, ())
                        ):
                            return True, False
                        if key in func_has_body:
                            if key in cfg_region_ret_funcs:
                                cr_s = False
                                for cr_pi in cfg_region_ret_funcs[key]:
                                    if 0 <= cr_pi < len(call_args):
                                        cs_i, co_i = expr_has_tainted_cfg_region(
                                            call_args[cr_pi],
                                            cur_env,
                                            sh_map,
                                            sdk_set,
                                            prm_set,
                                        )
                                        cr_s = cr_s or cs_i
                                        reads_param_cfg_region.update(co_i)
                                if cr_s:
                                    return True, False
                            if key in errcode_ret_funcs:
                                ec_s = False
                                for ec_pi in errcode_ret_funcs[key]:
                                    if 0 <= ec_pi < len(call_args):
                                        es_i, eo_i = expr_has_tainted_errcode(
                                            call_args[ec_pi],
                                            cur_env,
                                            sh_map,
                                            sdk_set,
                                            prm_set,
                                        )
                                        ec_s = ec_s or es_i
                                        reads_param_errcode.update(eo_i)
                                if ec_s:
                                    return True, False
                            if key in passthrough_err_funcs or key in passthrough_ret_funcs:
                                a_s = any(
                                    eval_expr(a, cur_env, sdk_set, prm_set)[0]
                                    for a in call_args
                                )
                                a_p = any(
                                    eval_expr(a, cur_env, sdk_set, prm_set)[1]
                                    for a in call_args
                                )
                                return a_s, a_p
                            return False, False

                    if (
                        len(c_callee) >= 3
                        and c_callee[-2] == ("PUNCT", ".")
                        and c_callee[-1][0] == "IDENT"
                    ):
                        mname = c_callee[-1][1]
                        recv_part = strip_generic_instantiation(c_callee[:-2])
                        if len(recv_part) == 1 and recv_part[0][0] == "IDENT":
                            ralias = recv_part[0][1]
                            std_mod = resolve_std_pkg(ralias, cur_env)
                            if std_mod == "errors":
                                if mname in ("Is", "As"):
                                    return False, False
                                if mname in ("New", "Join", "Unwrap"):
                                    a_s = any(
                                        eval_expr(a, cur_env, sdk_set, prm_set)[0]
                                        for a in call_args
                                    )
                                    a_p = any(
                                        eval_expr(a, cur_env, sdk_set, prm_set)[1]
                                        for a in call_args
                                    )
                                    return a_s, a_p
                            if std_mod == "fmt":
                                a_s = any(
                                    eval_expr(a, cur_env, sdk_set, prm_set)[0]
                                    for a in call_args
                                )
                                a_p = any(
                                    eval_expr(a, cur_env, sdk_set, prm_set)[1]
                                    for a in call_args
                                )
                                if mname in ("Sprintf", "Sprint", "Sprintln"):
                                    return a_s, a_p
                                if mname == "Errorf":
                                    if (
                                        call_args
                                        and len(call_args[0]) == 1
                                        and call_args[0][0][0] == "STRING"
                                        and not FMT_WRAP_VERB_RE.search(
                                            call_args[0][0][1]
                                        )
                                        and not a_s
                                        and not a_p
                                    ):
                                        return False, False
                                    return a_s, a_p
                            if (
                                mname in AWS_SCALAR_PTR_HELPERS
                                and len(call_args) == 1
                                and is_aws_pkg_qualifier(
                                    ralias,
                                    cur_pkg,
                                    fctx,
                                    pkg_all_declared,
                                    set(sh_map.keys()),
                                )
                            ):
                                return eval_expr(
                                    call_args[0], cur_env, sdk_set, prm_set
                                )
                            if ralias not in cur_env and ralias not in pkg_all_declared.get(
                                cur_pkg, ()
                            ):
                                targets = fctx.repo_imports.get(ralias, set())
                                if targets:
                                    if any(
                                        (tp, None, mname) in leaky_err_funcs
                                        or (tp, None, mname) in tainted_ret_funcs
                                        or mname in leaky_vals.get(tp, ())
                                        or mname in tainted_pkg_vals.get(tp, ())
                                        for tp in targets
                                    ):
                                        return True, False
                                    if all(
                                        (tp, None, mname) in func_has_body
                                        for tp in targets
                                    ):
                                        for tp in targets:
                                            for cr_pi in cfg_region_ret_funcs.get(
                                                (tp, None, mname), ()
                                            ):
                                                if 0 <= cr_pi < len(call_args):
                                                    cs_i, co_i = (
                                                        expr_has_tainted_cfg_region(
                                                            call_args[cr_pi],
                                                            cur_env,
                                                            sh_map,
                                                            sdk_set,
                                                            prm_set,
                                                        )
                                                    )
                                                    reads_param_cfg_region.update(co_i)
                                                    if cs_i:
                                                        return True, False
                                            for ec_pi in errcode_ret_funcs.get(
                                                (tp, None, mname), ()
                                            ):
                                                if 0 <= ec_pi < len(call_args):
                                                    es_i, eo_i = (
                                                        expr_has_tainted_errcode(
                                                            call_args[ec_pi],
                                                            cur_env,
                                                            sh_map,
                                                            sdk_set,
                                                            prm_set,
                                                        )
                                                    )
                                                    reads_param_errcode.update(eo_i)
                                                    if es_i:
                                                        return True, False
                                        if any(
                                            (tp, None, mname) in passthrough_err_funcs
                                            or (tp, None, mname) in passthrough_ret_funcs
                                            for tp in targets
                                        ):
                                            a_s = any(
                                                eval_expr(a, cur_env, sdk_set, prm_set)[0]
                                                for a in call_args
                                            )
                                            a_p = any(
                                                eval_expr(a, cur_env, sdk_set, prm_set)[1]
                                                for a in call_args
                                            )
                                            return a_s, a_p
                                        return False, False

                        if (
                            mname == "ErrorCode"
                            and not call_args
                            and len(recv_part) == 1
                            and recv_part[0][0] == "IDENT"
                            and cur_env.get(recv_part[0][1], "") in smithy_err_vids
                        ):
                            sm_vid = cur_env[recv_part[0][1]]
                            if vid_has_tainted_errcode(sm_vid):
                                return True, False
                            if sm_vid in param_vid_to_idx:
                                reads_param_errcode.add(param_vid_to_idx[sm_vid])
                            return False, False

                        recv_named_set = infer_expr_named_types(
                            recv_part,
                            cur_pkg,
                            fctx,
                            declared_types,
                            var_known_types,
                            func_return_types,
                            sh_map,
                            type_body_map,
                        )
                        if not recv_named_set:
                            r_unw = unwrap_outer_parens(recv_part)
                            if not (len(r_unw) == 1 and r_unw[0][0] == "IDENT" and r_unw[0][1] in cur_env):
                                recv_named_set = (
                                    resolve_named_type_refs(recv_part, cur_pkg, fctx)
                                    & declared_types
                                )
                        orig_recv_named_set = expand_receiver_types(recv_named_set)
                        is_open_dispatch = (
                            not is_non_method_pkg_prefix(recv_part, cur_env)
                            and not is_s3_sdk_data_expr(recv_part, cur_env)
                            and (
                                not orig_recv_named_set
                                or expr_may_be_interface(recv_part, cur_env)
                                or bool(orig_recv_named_set & iface_or_err_types)
                            )
                        )
                        recv_named_set = set(orig_recv_named_set)
                        if is_open_dispatch:
                            recv_named_set |= expand_receiver_types(
                                methods_by_name.get(mname, set())
                            )
                        if recv_named_set:
                            if any(
                                (rn[0], rn[1], mname) in leaky_err_funcs
                                or (rn[0], rn[1], mname) in tainted_ret_funcs
                                or mname in type_leaky_val_members.get(rn, ())
                                for rn in recv_named_set
                            ):
                                return True, False
                            matched_bodies = [
                                rn
                                for rn in recv_named_set
                                if (rn[0], rn[1], mname) in func_has_body
                            ]
                            if matched_bodies and not is_open_dispatch:
                                for rn in matched_bodies:
                                    mk_r = (rn[0], rn[1], mname)
                                    for cr_pi in cfg_region_ret_funcs.get(mk_r, ()):
                                        if 0 <= cr_pi < len(call_args):
                                            cs_i, co_i = expr_has_tainted_cfg_region(
                                                call_args[cr_pi],
                                                cur_env,
                                                sh_map,
                                                sdk_set,
                                                prm_set,
                                            )
                                            reads_param_cfg_region.update(co_i)
                                            if cs_i:
                                                return True, False
                                    for ec_pi in errcode_ret_funcs.get(mk_r, ()):
                                        if 0 <= ec_pi < len(call_args):
                                            es_i, eo_i = expr_has_tainted_errcode(
                                                call_args[ec_pi],
                                                cur_env,
                                                sh_map,
                                                sdk_set,
                                                prm_set,
                                            )
                                            reads_param_errcode.update(eo_i)
                                            if es_i:
                                                return True, False
                                if any(
                                    (rn[0], rn[1], mname) in passthrough_err_funcs
                                    or (rn[0], rn[1], mname) in passthrough_ret_funcs
                                    for rn in matched_bodies
                                ):
                                    r_s, r_p = eval_expr(
                                        recv_part, cur_env, sdk_set, prm_set
                                    )
                                    a_s = r_s or any(
                                        eval_expr(a, cur_env, sdk_set, prm_set)[0]
                                        for a in call_args
                                    )
                                    a_p = r_p or any(
                                        eval_expr(a, cur_env, sdk_set, prm_set)[1]
                                        for a in call_args
                                    )
                                    return vid_call_s or a_s, vid_call_p or a_p
                                return vid_call_s, vid_call_p

                    for ec_pkg, ec_recv, ec_fn, ec_brv in extract_func_targets_in_expr(
                        c_callee,
                        cur_env,
                        sh_map,
                        f"{scope_prefix}.ecft@{open_p}",
                        cur_env,
                    ):
                        if ec_pkg not in (
                            "#ext",
                            "#param",
                            "#cap_param",
                            "#ret_param",
                            "#ret_cap_param",
                        ):
                            ec_fk = (ec_pkg, ec_recv, ec_fn)
                            if ec_fk in leaky_err_funcs or ec_fk in tainted_ret_funcs:
                                vid_call_s = True
                            if (
                                ec_fk in passthrough_err_funcs
                                or ec_fk in passthrough_ret_funcs
                            ):
                                vid_call_p = True
                            if ec_brv and (
                                ec_brv in sdk_set
                                or any(pv in sdk_set for pv in pointee_of.get(ec_brv, ()))
                            ):
                                vid_call_s = True
                            if ec_brv and (
                                ec_brv in prm_set
                                or any(pv in prm_set for pv in pointee_of.get(ec_brv, ()))
                            ):
                                vid_call_p = True
                    if vid_call_s or vid_call_p:
                        r_vc_s, r_vc_p = (
                            eval_expr(c_callee[:-2], cur_env, sdk_set, prm_set)
                            if (
                                len(c_callee) >= 3
                                and c_callee[-2] == ("PUNCT", ".")
                                and not is_non_method_pkg_prefix(c_callee[:-2], cur_env)
                            )
                            else (False, False)
                        )
                        a_s = r_vc_s or any(
                            eval_expr(a, cur_env, sdk_set, prm_set)[0]
                            for a in call_args
                        )
                        a_p = r_vc_p or any(
                            eval_expr(a, cur_env, sdk_set, prm_set)[1]
                            for a in call_args
                        )
                        return vid_call_s or a_s, vid_call_p or a_p
                    if call_args and not (
                        len(c_callee) == 1
                        and c_callee[0] in (("IDENT", "len"), ("IDENT", "cap"))
                        and is_unshadowed_builtin(c_callee[0][1], cur_env)
                    ):
                        ext_arg_evals = [
                            eval_expr(a, cur_env, sdk_set, prm_set) for a in call_args
                        ]
                        if any(x[0] for x in ext_arg_evals) or any(
                            x[1] for x in ext_arg_evals
                        ):
                            r_ext_s, r_ext_p = (
                                eval_expr(c_callee[:-2], cur_env, sdk_set, prm_set)
                                if (
                                    len(c_callee) >= 3
                                    and c_callee[-2] == ("PUNCT", ".")
                                )
                                else (False, False)
                            )
                            return (
                                r_ext_s or any(x[0] for x in ext_arg_evals),
                                r_ext_p or any(x[1] for x in ext_arg_evals),
                            )

            comp = et[1:] if et and et[0] == ("PUNCT", "&") else et
            if comp and comp[-1] == ("PUNCT", "}"):
                open_b = find_matching_open_delim(comp, len(comp) - 1, "{", "}")
                is_comp_lit = open_b == 0 or (
                    open_b > 0
                    and comp[0] != ("IDENT", "func")
                    and (
                        comp[open_b - 1] != ("PUNCT", ")")
                        or consume_one_type(comp, 0)[1] == open_b
                    )
                )
                if is_comp_lit:
                    ctype = comp[:open_b]
                    ctype_exposes_sdk = bool(
                        ctype
                        and type_tokens_expose_sdk(
                            ctype,
                            fctx,
                            cur_pkg,
                            leaky_types,
                            pkg_all_declared,
                            bound_tp,
                            local_leaky_types,
                        )
                    )
                    is_st_lit = is_struct_composite_type(
                        ctype, cur_pkg, fctx, type_body_map, local_types
                    )
                    st_lit_targets = (
                        expand_receiver_types(
                            resolve_named_type_refs(ctype, cur_pkg, fctx)
                            & declared_types
                        )
                        if is_st_lit and ctype
                        else set()
                    )

                    def _attach_lit_field_storage(
                        tp_l: str,
                        tn_l: str,
                        fld_l: str,
                        val_l: list[tuple[str, str]],
                    ) -> None:
                        v_unw = unwrap_type_conv_expr(val_l, cur_env)
                        sh_lit, _ = build_shadow_maps(cur_env)
                        if fld_l in aws_config_fields.get((tp_l, tn_l), ()):
                            cr_bl, cr_ol = expr_has_tainted_cfg_region(
                                val_l, cur_env, sh_lit, sdk_set, prm_set
                            )
                            if cr_bl:
                                mutated_field_cfg_region_local.setdefault(
                                    (tp_l, tn_l), set()
                                ).add(fld_l)
                            for oi_cl in cr_ol:
                                if oi_cl >= 0:
                                    param_mutated_field_cfg_region.add(
                                        (oi_cl, tp_l, tn_l, fld_l)
                                    )
                        if fld_l in smithy_err_fields.get((tp_l, tn_l), ()):
                            ec_bl, ec_ol = expr_has_tainted_errcode(
                                val_l, cur_env, sh_lit, sdk_set, prm_set
                            )
                            if ec_bl:
                                mutated_field_errcode_local.setdefault(
                                    (tp_l, tn_l), set()
                                ).add(fld_l)
                            for oi_el in ec_ol:
                                if oi_el >= 0:
                                    param_mutated_field_errcode.add(
                                        (oi_el, tp_l, tn_l, fld_l)
                                    )
                        if (
                            len(v_unw) == 2
                            and v_unw[0] == ("PUNCT", "&")
                            and v_unw[1][0] == "IDENT"
                        ):
                            avid_l = cur_env.get(v_unw[1][1])
                            if avid_l:
                                addr_taken_field_targets.setdefault(
                                    avid_l, set()
                                ).add((tp_l, tn_l, fld_l))
                        is_mut_fld = any(
                            fnm == fld_l
                            and type_is_mutable_or_cb(
                                ftoks, tp_l, ffctx, type_body_map
                            )
                            for fnm, ftoks, ffctx in struct_ordered_fields(
                                (tp_l, tn_l)
                            )
                        )
                        if is_mut_fld:
                            for r_nm_l in extract_shared_storage_roots(val_l):
                                rvid_l = cur_env.get(r_nm_l)
                                if rvid_l:
                                    vid_field_targets.setdefault(
                                        rvid_l, set()
                                    ).add((tp_l, tn_l, fld_l))
                                    for ap_l in alias_peers.get(rvid_l, set()):
                                        vid_field_targets.setdefault(
                                            ap_l, set()
                                        ).add((tp_l, tn_l, fld_l))

                    def _field_init_taint_for_struct(
                        fnm_s: str,
                        val_s: list[tuple[str, str]],
                        raw_es: bool,
                        raw_ep: bool,
                    ) -> tuple[bool, bool]:
                        base_st_targets = {
                            st_t
                            for st_t in st_lit_targets
                            if not st_t[1].startswith("*")
                        }
                        if not base_st_targets or not fnm_s or fnm_s[:1].isupper():
                            return raw_es, raw_ep
                        sh_fs, _ = build_shadow_maps(cur_env)
                        all_cfg_fld = all(
                            fnm_s in aws_config_fields.get(st_t, ())
                            for st_t in base_st_targets
                        )
                        if all_cfg_fld:
                            cr_b_s, cr_o_s = expr_has_tainted_cfg_region(
                                val_s, cur_env, sh_fs, sdk_set, prm_set
                            )
                            reads_param_cfg_region.update(
                                i for i in cr_o_s if i >= 0
                            )
                            return cr_b_s, False
                        all_cli_fld = all(
                            any(
                                of_nm == fnm_s
                                and is_s3_named_sdk_type_toks(
                                    of_toks,
                                    frozenset({"Client"}),
                                    st_t[0],
                                    of_fctx,
                                    pkg_all_declared,
                                )
                                for of_nm, of_toks, of_fctx in struct_ordered_fields(
                                    st_t
                                )
                            )
                            for st_t in base_st_targets
                        )
                        if all_cli_fld and is_clean_s3_client_init_expr(
                            val_s, cur_env, sh_fs, sdk_set, prm_set
                        ):
                            return False, False
                        return raw_es, raw_ep

                    f_sdk = False
                    f_prm = False
                    pos_idx_st = 0
                    for elem in split_top_level(comp[open_b + 1 : -1], ("PUNCT", ",")):
                        elem = strip_edge_semis(elem)
                        if not elem:
                            continue
                        kv = split_top_level(elem, ("PUNCT", ":"))
                        if len(kv) == 2:
                            key_p = strip_edge_semis(kv[0])
                            val_p = strip_edge_semis(kv[1])
                            if (
                                not is_st_lit
                                or len(key_p) != 1
                                or key_p[0][0] != "IDENT"
                            ):
                                ks, kp = eval_expr(key_p, cur_env, sdk_set, prm_set)
                                f_sdk = f_sdk or ks
                                f_prm = f_prm or kp
                            es, ep = eval_expr(val_p, cur_env, sdk_set, prm_set)
                            if (
                                st_lit_targets
                                and len(key_p) == 1
                                and key_p[0][0] == "IDENT"
                            ):
                                fnm_lit = key_p[0][1]
                                es, ep = _field_init_taint_for_struct(
                                    fnm_lit, val_p, es, ep
                                )
                                val_origs = (
                                    expr_param_origins(val_p, cur_env)
                                    if ep
                                    else set()
                                )
                                for tp_st, tn_st in st_lit_targets:
                                    _attach_lit_field_storage(
                                        tp_st, tn_st, fnm_lit, val_p
                                    )
                                    if es:
                                        mutated_type_fields.add(
                                            (tp_st, tn_st, fnm_lit)
                                        )
                                    for oi_l in val_origs:
                                        if oi_l >= 0:
                                            param_mutated_type_fields.add(
                                                (oi_l, tp_st, tn_st, fnm_lit)
                                            )
                            f_sdk = f_sdk or es
                            f_prm = f_prm or ep
                        else:
                            es, ep = eval_expr(elem, cur_env, sdk_set, prm_set)
                            if st_lit_targets:
                                first_fnm_pos = ""
                                for tp_st, tn_st in st_lit_targets:
                                    ord_flds = struct_ordered_fields((tp_st, tn_st))
                                    if pos_idx_st < len(ord_flds):
                                        first_fnm_pos = ord_flds[pos_idx_st][0]
                                        break
                                if first_fnm_pos:
                                    es, ep = _field_init_taint_for_struct(
                                        first_fnm_pos, elem, es, ep
                                    )
                                elem_origs = (
                                    expr_param_origins(elem, cur_env)
                                    if ep
                                    else set()
                                )
                                for tp_st, tn_st in st_lit_targets:
                                    ord_flds = struct_ordered_fields((tp_st, tn_st))
                                    if pos_idx_st < len(ord_flds):
                                        fnm_pos = ord_flds[pos_idx_st][0]
                                        _attach_lit_field_storage(
                                            tp_st, tn_st, fnm_pos, elem
                                        )
                                        if es:
                                            mutated_type_fields.add(
                                                (tp_st, tn_st, fnm_pos)
                                            )
                                        for oi_l in elem_origs:
                                            if oi_l >= 0:
                                                param_mutated_type_fields.add(
                                                    (oi_l, tp_st, tn_st, fnm_pos)
                                                )
                            pos_idx_st += 1
                            f_sdk = f_sdk or es
                            f_prm = f_prm or ep
                    if ctype_exposes_sdk:
                        return True, f_prm
                    return f_sdk, f_prm

            if et[0] in (("PUNCT", "&"), ("PUNCT", "<-")):
                return eval_expr(et[1:], cur_env, sdk_set, prm_set)
            if et[0] == ("PUNCT", "*"):
                sub_t = strip_edge_semis(et[1:])
                s_sub, p_sub = eval_expr(sub_t, cur_env, sdk_set, prm_set)
                if len(sub_t) == 1 and sub_t[0][0] == "IDENT":
                    pvid = cur_env.get(sub_t[0][1])
                    if pvid:
                        for tvid in alias_peers.get(pvid, set()) | pointee_of.get(
                            pvid, set()
                        ):
                            s_sub = s_sub or (tvid in sdk_set)
                            p_sub = p_sub or (tvid in prm_set)
                return s_sub, p_sub

            s3_safe_proj = eval_s3_safe_projection(et, cur_env, sdk_set, prm_set)
            if s3_safe_proj is not None:
                return s3_safe_proj

            if len(et) >= 3 and et[-2] == ("PUNCT", ".") and et[-1] == (
                "IDENT",
                "Region",
            ):
                is_cfg_lit, lit_reg_val, lit_other_vals = (
                    extract_aws_config_comp_lit_region(
                        et[:-2],
                        cur_pkg,
                        fctx,
                        pkg_all_declared,
                        aws_config_aliases,
                        set(sh_map.keys()),
                    )
                )
                if is_cfg_lit:
                    for ov_toks in lit_other_vals:
                        _, _ = eval_expr(ov_toks, cur_env, sdk_set, prm_set)
                    if lit_reg_val is None:
                        return False, False
                    return eval_expr(lit_reg_val, cur_env, sdk_set, prm_set)
                r_cfg_u = unwrap_outer_parens(strip_edge_semis(et[:-2]))
                while r_cfg_u and r_cfg_u[0] == ("PUNCT", "*"):
                    r_cfg_u = unwrap_outer_parens(strip_edge_semis(r_cfg_u[1:]))
                if len(r_cfg_u) == 1 and r_cfg_u[0][0] == "IDENT":
                    cfg_v = cur_env.get(r_cfg_u[0][1])
                    if cfg_v and cfg_v in aws_cfg_vids:
                        if vid_has_tainted_cfg_region(cfg_v):
                            return True, False
                        if cfg_v in param_vid_to_idx:
                            reads_param_cfg_region.add(param_vid_to_idx[cfg_v])
                        return False, False
                merged_fld_cr: dict[tuple[str, str], set[str]] = {
                    k: set(v) for k, v in tainted_field_cfg_region.items()
                }
                for hk_m, hv_m in mutated_field_cfg_region_local.items():
                    merged_fld_cr.setdefault(hk_m, set()).update(hv_m)
                if is_neutral_aws_config_region_proj(
                    et[:-2],
                    "Region",
                    False,
                    False,
                    cur_pkg,
                    fctx,
                    pkg_all_declared,
                    aws_config_aliases,
                    declared_types,
                    var_known_types,
                    func_return_types,
                    aws_config_fields,
                    pkg_aws_config_vars,
                    sh_map,
                    loc_cfg_names,
                    type_body_map,
                    tainted_pkg_cfg_region | mutated_pkg_cfg_region_local,
                    merged_fld_cr,
                ):
                    return False, False

            merged_fld_cr_exp: dict[tuple[str, str], set[str]] = {
                k: set(v) for k, v in tainted_field_cfg_region.items()
            }
            for hk_m, hv_m in mutated_field_cfg_region_local.items():
                merged_fld_cr_exp.setdefault(hk_m, set()).update(hv_m)
            combined_leaky_vals = {
                k: (leaky_vals.get(k, set()) | tainted_pkg_vals.get(k, set()))
                for k in s3_pkg_files
            }
            sdk_hit = expr_tokens_expose_sdk(
                et,
                fctx,
                cur_pkg,
                leaky_types,
                combined_leaky_vals,
                leaky_func_vals,
                pkg_all_declared,
                aws_config_aliases,
                declared_types,
                var_known_types,
                func_return_types,
                type_leaky_val_members,
                type_leaky_fn_members,
                all_val_members | anon_mutated_val_members,
                all_fn_members,
                aws_config_fields,
                pkg_aws_config_vars,
                shadowed_locals=sh_map,
                local_aws_config_names=loc_cfg_names,
                type_body_map=type_body_map,
                tainted_pkg_cfg_region=(
                    tainted_pkg_cfg_region | mutated_pkg_cfg_region_local
                ),
                tainted_field_cfg_region=merged_fld_cr_exp,
            )
            prm_hit = False
            idx_e = 0
            while idx_e < len(et):
                if is_slice_or_array_type_start(et, idx_e):
                    end_be = find_matching_delim(et, idx_e, "[", "]")
                    if end_be > idx_e + 1:
                        bs_e, bp_e = eval_expr(
                            et[idx_e + 1 : end_be], cur_env, sdk_set, prm_set
                        )
                        sdk_hit = sdk_hit or bs_e
                        prm_hit = prm_hit or bp_e
                    _, next_cte = consume_one_type(et, idx_e)
                    idx_e = next_cte
                    continue
                if et[idx_e] in (
                    ("IDENT", "map"),
                    ("IDENT", "struct"),
                    ("IDENT", "interface"),
                    ("IDENT", "chan"),
                ):
                    _, next_cte = consume_one_type(et, idx_e)
                    idx_e = next_cte
                    continue
                if et[idx_e] == ("IDENT", "func") and idx_e + 1 < len(et):
                    ft_s, next_ft = consume_one_type(et, idx_e)
                    if is_func_type_prefix(et, idx_e):
                        idx_e = next_ft
                        continue
                    if next_ft < len(et) and et[next_ft] == ("PUNCT", "{"):
                        cb_e = find_matching_brace(et, next_ft)
                        c_l, c_p = eval_closure_expr(
                            ft_s,
                            et[next_ft + 1 : cb_e],
                            dict(cur_env),
                            f"{scope_prefix}.subfn@{idx_e}",
                            sdk_set,
                            prm_set,
                        )
                        sdk_hit = sdk_hit or c_l
                        prm_hit = prm_hit or c_p
                        idx_e = cb_e + 1
                        continue
                    idx_e = next_ft
                    continue
                if et[idx_e] == ("PUNCT", "(") and idx_e > 0:
                    sub_cal = extract_primary_before_dot(et, idx_e)
                    if sub_cal:
                        cp_sub = find_matching_delim(et, idx_e, "(", ")")
                        if not (idx_e - len(sub_cal) == 0 and cp_sub == len(et) - 1):
                            sc_s, sc_p = eval_expr(
                                et[idx_e - len(sub_cal) : cp_sub + 1],
                                cur_env,
                                sdk_set,
                                prm_set,
                            )
                            sdk_hit = sdk_hit or sc_s
                            prm_hit = prm_hit or sc_p
                            idx_e = cp_sub + 1
                            continue
                if et[idx_e][0] == "IDENT" and not (
                    idx_e > 0 and et[idx_e - 1] == ("PUNCT", ".")
                ):
                    if idx_e + 1 < len(et) and et[idx_e + 1] == ("PUNCT", ":"):
                        idx_e += 1
                        continue
                    nm = et[idx_e][1]
                    vid = cur_env.get(nm)
                    if vid is not None:
                        if (
                            idx_e + 2 < len(et)
                            and et[idx_e + 1] == ("PUNCT", ".")
                            and et[idx_e + 2] == ("IDENT", "Region")
                            and not (
                                idx_e + 3 < len(et)
                                and et[idx_e + 3] in (("PUNCT", "("), ("PUNCT", "."))
                            )
                            and vid in aws_cfg_vids
                            and not vid_has_tainted_cfg_region(vid)
                        ):
                            if vid in param_vid_to_idx:
                                reads_param_cfg_region.add(param_vid_to_idx[vid])
                            idx_e += 3
                            continue
                        if vid in var_closures and vid not in active_closure_vids:
                            active_closure_vids.add(vid)
                            try:
                                for csig, cbody, cenv_s, ckey_s in list(
                                    var_closures[vid]
                                ):
                                    cl_s, cl_p = eval_closure_expr(
                                        csig, cbody, cenv_s, ckey_s, sdk_set, prm_set
                                    )
                                    sdk_hit = sdk_hit or cl_s
                                    prm_hit = prm_hit or cl_p
                            finally:
                                active_closure_vids.discard(vid)
                        for tpkg_f, trecv_f, tfn_f, brv_f in var_func_targets.get(
                            vid, ()
                        ):
                            if tpkg_f == "#ext":
                                continue
                            fk_f = (tpkg_f, trecv_f, tfn_f)
                            if fk_f in leaky_err_funcs or fk_f in tainted_ret_funcs:
                                sdk_hit = True
                            if brv_f and (
                                brv_f in sdk_set
                                or any(pv in sdk_set for pv in pointee_of.get(brv_f, ()))
                            ):
                                sdk_hit = True
                            if brv_f and (
                                brv_f in prm_set
                                or any(pv in prm_set for pv in pointee_of.get(brv_f, ()))
                            ):
                                prm_hit = True
                        for pv in pointee_of.get(vid, ()):
                            if pv in sdk_set:
                                sdk_hit = True
                            if pv in prm_set:
                                prm_hit = True
                        if vid in sdk_set:
                            sdk_hit = True
                        if vid in prm_set:
                            prm_hit = True
                idx_e += 1
            return sdk_hit, prm_hit

        def is_neutral_proj_expr(
            expr_toks: list[tuple[str, str]],
            pre_env_lookup: dict[str, str],
        ) -> bool:
            et = unwrap_outer_parens(expr_toks)
            sh_m, loc_c = build_shadow_maps(pre_env_lookup)
            while et and et[0] == ("PUNCT", "*"):
                et = unwrap_outer_parens(strip_edge_semis(et[1:]))
            if eval_s3_safe_projection(et, pre_env_lookup, set(), set()) == (
                False,
                False,
            ):
                return True
            if et and et[-1] == ("PUNCT", ")"):
                op_np = find_matching_open_delim(et, len(et) - 1, "(", ")")
                if op_np > 0:
                    cal_np = strip_generic_instantiation(
                        unwrap_outer_parens(et[:op_np])
                    )
                    cargs_np = [
                        strip_edge_semis(a)
                        for a in split_top_level(et[op_np + 1 : -1], ("PUNCT", ","))
                        if strip_edge_semis(a)
                    ]
                    if (
                        len(cal_np) == 3
                        and cal_np[0][0] == "IDENT"
                        and cal_np[1] == ("PUNCT", ".")
                        and cal_np[2][0] == "IDENT"
                        and cal_np[2][1] in AWS_SCALAR_PTR_HELPERS
                        and len(cargs_np) == 1
                        and is_aws_pkg_qualifier(
                            cal_np[0][1],
                            cur_pkg,
                            fctx,
                            pkg_all_declared,
                            set(sh_m.keys()),
                        )
                    ):
                        return is_neutral_proj_expr(cargs_np[0], pre_env_lookup)
            merged_fld_np: dict[tuple[str, str], set[str]] = {
                k: set(v) for k, v in tainted_field_cfg_region.items()
            }
            for hk_m, hv_m in mutated_field_cfg_region_local.items():
                merged_fld_np.setdefault(hk_m, set()).update(hv_m)
            if len(et) >= 3 and et[-2] == ("PUNCT", ".") and et[-1] == (
                "IDENT",
                "Region",
            ):
                if is_neutral_aws_config_region_proj(
                    et[:-2],
                    "Region",
                    False,
                    False,
                    cur_pkg,
                    fctx,
                    pkg_all_declared,
                    aws_config_aliases,
                    declared_types,
                    var_known_types,
                    func_return_types,
                    aws_config_fields,
                    pkg_aws_config_vars,
                    sh_m,
                    loc_c,
                    type_body_map,
                    tainted_pkg_cfg_region | mutated_pkg_cfg_region_local,
                    merged_fld_np,
                ):
                    return True
            if (
                len(et) == 5
                and et[0][0] == "IDENT"
                and et[1] == ("PUNCT", ".")
                and et[2] == ("IDENT", "ErrorCode")
                and et[3] == ("PUNCT", "(")
                and et[4] == ("PUNCT", ")")
            ):
                sm_v_np = pre_env_lookup.get(et[0][1], "")
                if sm_v_np in smithy_err_vids and not vid_has_tainted_errcode(sm_v_np):
                    return True
            return False

        def extract_call_passthrough_roots(
            expr_toks: list[tuple[str, str]],
            pre_env_lookup: dict[str, str],
            pre_sh_map: dict[str, set[tuple[str, str]]],
        ) -> list[str]:
            et = unwrap_outer_parens(expr_toks)
            if not et or et[-1] != ("PUNCT", ")"):
                return []
            op = find_matching_open_delim(et, len(et) - 1, "(", ")")
            if op <= 0:
                return []
            prim_c = extract_primary_before_dot(et, op)
            if len(prim_c) != op:
                return []
            cal = strip_generic_instantiation(unwrap_outer_parens(et[:op]))
            cargs = [
                strip_edge_semis(a)
                for a in split_top_level(et[op + 1 : -1], ("PUNCT", ","))
                if strip_edge_semis(a)
            ]
            is_pt = False
            roots: list[str] = []
            if len(cal) == 1 and cal[0][0] == "IDENT" and cal[0][1] not in pre_env_lookup:
                fk = (cur_pkg, None, cal[0][1])
                is_pt = fk in passthrough_err_funcs or fk in passthrough_ret_funcs
            elif len(cal) >= 3 and cal[-2] == ("PUNCT", ".") and cal[-1][0] == "IDENT":
                mn = cal[-1][1]
                rp = strip_generic_instantiation(cal[:-2])
                if (
                    len(rp) == 1
                    and rp[0][0] == "IDENT"
                    and rp[0][1] not in pre_env_lookup
                    and rp[0][1] not in pkg_all_declared.get(cur_pkg, ())
                ):
                    for tpkg in fctx.repo_imports.get(rp[0][1], ()):
                        if (tpkg, None, mn) in passthrough_err_funcs or (
                            tpkg,
                            None,
                            mn,
                        ) in passthrough_ret_funcs:
                            is_pt = True
                else:
                    for rn in infer_expr_named_types(
                        rp,
                        cur_pkg,
                        fctx,
                        declared_types,
                        var_known_types,
                        func_return_types,
                        pre_sh_map,
                        type_body_map,
                    ):
                        if (rn[0], rn[1], mn) in passthrough_err_funcs or (
                            rn[0],
                            rn[1],
                            mn,
                        ) in passthrough_ret_funcs:
                            is_pt = True
                    if is_pt:
                        r_rt = extract_lhs_root_ident(rp)
                        if r_rt:
                            roots.append(r_rt)
            if is_pt:
                for ca in cargs:
                    roots.extend(extract_shared_storage_roots(ca))
            return roots

        def specialize_returned_fts_for_call(
            cfk: tuple[str, str | None, str],
            call_args_list: list[list[tuple[str, str]]],
            pre_env_lookup: dict[str, str],
            pre_sh_map: dict[str, set[tuple[str, str]]],
            spec_prefix: str,
            eff_cenv: dict[str, str],
            explicit_fts: set[tuple[str, str | None, str, str | None]] | None = None,
            recv_expr_call: list[tuple[str, str]] | None = None,
        ) -> set[tuple[str, str | None, str, str | None]]:
            called_fkeys.add(cfk)
            v_idx_c = variadic_param_idx.get(cfk)
            is_multi_c = (
                len(call_args_list) == 1
                and unwrap_outer_parens(call_args_list[0])[-1:] == [("PUNCT", ")")]
            )
            arg_ft_cache: dict[
                int, set[tuple[str, str | None, str, str | None]]
            ] = {}

            def get_arg_fts(
                pidx: int,
            ) -> set[tuple[str, str | None, str, str | None]]:
                if pidx in arg_ft_cache:
                    return arg_ft_cache[pidx]
                if pidx == -1:
                    a_exprs = [recv_expr_call] if recv_expr_call else []
                elif v_idx_c is not None and pidx == v_idx_c:
                    a_exprs = call_args_list[pidx:]
                elif 0 <= pidx < len(call_args_list):
                    a_exprs = [call_args_list[pidx]]
                elif is_multi_c and pidx >= 0:
                    a_exprs = [call_args_list[0]]
                else:
                    a_exprs = []
                res_a: set[tuple[str, str | None, str, str | None]] = set()
                for ai_k, ae_k in enumerate(a_exprs):
                    ae_clean = (
                        strip_edge_semis(ae_k[:-1])
                        if ae_k and ae_k[-1] == ("PUNCT", "...")
                        else ae_k
                    )
                    res_a.update(
                        extract_func_targets_in_expr(
                            ae_clean,
                            pre_env_lookup,
                            pre_sh_map,
                            f"{spec_prefix}.ca@{pidx}_{ai_k}",
                            eff_cenv,
                        )
                    )
                arg_ft_cache[pidx] = res_a
                return res_a

            def bind_one_ft(
                rt_ft: tuple[str, str | None, str, str | None], depth: int = 0
            ) -> set[tuple[str, str | None, str, str | None]]:
                rt_pkg, rt_recv, rt_fn, rt_brv = rt_ft
                if rt_pkg in ("#ret_param", "#ret_cap_param"):
                    return set(get_arg_fts(int(rt_fn)))
                if rt_pkg in ("#param", "#cap_param"):
                    return set()
                eff_brvs: list[str | None] = [rt_brv]
                if rt_brv and rt_brv.startswith("#mut_param:"):
                    m_pi = int(rt_brv.split(":", 1)[1])
                    eff_brvs = []
                    if 0 <= m_pi < len(call_args_list):
                        for mnm in extract_call_chain_storage_roots(
                            call_args_list[m_pi]
                        ):
                            if mnm in pre_env_lookup:
                                eff_brvs.append(pre_env_lookup[mnm])
                    if not eff_brvs:
                        eff_brvs = [None]
                if rt_recv not in ("#cl", "#cl_bound") or depth >= 5:
                    return {(rt_pkg, rt_recv, rt_fn, b) for b in eff_brvs}

                ck_fk = (rt_pkg, rt_recv, rt_fn)
                child_raw = set(func_returned_targets.get(ck_fk, ()))
                spec_children: set[tuple[str, str | None, str, str | None]] = set()
                children_changed = False
                for ch_ft in child_raw:
                    ch_bound = bind_one_ft(ch_ft, depth + 1)
                    spec_children.update(ch_bound)
                    if ch_bound != {ch_ft}:
                        children_changed = True

                cap_inv = set(closure_invokes_cap_params.get(ck_fk, ()))
                cap_pkg_w = set(closure_cap_param_to_pkg_callable.get(ck_fk, ()))
                cap_w_pkg = set(func_writes_cap_closure_to_pkg.get(ck_fk, ()))
                cap_w_prm = set(func_writes_cap_closure_to_param.get(ck_fk, ()))
                spec_w_pkg: set[
                    tuple[str, str, tuple[str, str | None, str, str | None]]
                ] = set()
                spec_w_prm: set[
                    tuple[int, tuple[str, str | None, str, str | None]]
                ] = set()
                for w_ppkg_c, w_pnm_c, w_ft_c in cap_w_pkg:
                    wb = bind_one_ft(w_ft_c, depth + 1)
                    for b_item in wb:
                        spec_w_pkg.add((w_ppkg_c, w_pnm_c, b_item))
                    if wb != {w_ft_c}:
                        children_changed = True
                for w_dst_c, w_ft_c in cap_w_prm:
                    wb_p = bind_one_ft(w_ft_c, depth + 1)
                    for b_item in wb_p:
                        spec_w_prm.add((w_dst_c, b_item))
                    if wb_p != {w_ft_c}:
                        children_changed = True
                if not cap_inv and not cap_pkg_w and not children_changed:
                    return {(rt_pkg, rt_recv, rt_fn, b) for b in eff_brvs}

                needed_caps = sorted(
                    {ci for ci, _ in cap_inv} | {ci for ci, _, _ in cap_pkg_w}
                )
                sig_part = ";".join(
                    f"{ci}={','.join(sorted(str(x) for x in get_arg_fts(ci)))}"
                    for ci in needed_caps
                )
                marker = f"|b:{sig_part}" if sig_part else f"|bc:{cfk[2]}"
                if marker in rt_fn or rt_fn.count("|b") >= 4:
                    return {(rt_pkg, rt_recv, rt_fn, b) for b in eff_brvs}
                b_fn_name = f"{rt_fn}{marker}"
                bfk = (rt_pkg, "#cl_bound", b_fn_name)
                func_has_body.add(bfk)
                if ck_fk in variadic_param_idx:
                    variadic_param_idx[bfk] = variadic_param_idx[ck_fk]
                if ck_fk in param_to_pkg_var_funcs:
                    param_to_pkg_var_funcs.setdefault(bfk, set()).update(
                        param_to_pkg_var_funcs[ck_fk]
                    )
                if ck_fk in func_invokes_params:
                    func_invokes_params.setdefault(bfk, set()).update(
                        func_invokes_params[ck_fk]
                    )
                if ck_fk in func_param_to_pkg_callable:
                    func_param_to_pkg_callable.setdefault(bfk, set()).update(
                        func_param_to_pkg_callable[ck_fk]
                    )
                if ck_fk in func_param_to_param_callable:
                    func_param_to_param_callable.setdefault(bfk, set()).update(
                        func_param_to_param_callable[ck_fk]
                    )
                if ck_fk in func_param_to_type_fields:
                    func_param_to_type_fields.setdefault(bfk, set()).update(
                        func_param_to_type_fields[ck_fk]
                    )
                if ck_fk in func_param_to_mut_param:
                    func_param_to_mut_param.setdefault(bfk, set()).update(
                        func_param_to_mut_param[ck_fk]
                    )
                if ck_fk in ptr_mutating_sdk_funcs:
                    ptr_mutating_sdk_funcs.add(bfk)
                if ck_fk in cb_invoking_sdk_funcs:
                    cb_invoking_sdk_funcs.add(bfk)
                if ck_fk in panicking_sdk_funcs:
                    panicking_sdk_funcs.add(bfk)
                if ck_fk in tainted_ret_funcs:
                    tainted_ret_funcs.add(bfk)
                if ck_fk in passthrough_ret_funcs:
                    passthrough_ret_funcs.add(bfk)
                if ck_fk in leaky_err_funcs:
                    leaky_err_funcs.add(bfk)
                if spec_children:
                    func_returned_targets.setdefault(bfk, set()).update(spec_children)
                for w_ppkg_s, w_pnm_s, b_wft in spec_w_pkg:
                    if closure_ft_has_unbound_caps(b_wft):
                        func_writes_cap_closure_to_pkg.setdefault(bfk, set()).add(
                            (w_ppkg_s, w_pnm_s, b_wft)
                        )
                    else:
                        bound_cl_pkg_callable_writes.setdefault(bfk, set()).add(
                            (w_ppkg_s, w_pnm_s, b_wft)
                        )
                if spec_w_prm:
                    func_writes_cap_closure_to_param.setdefault(bfk, set()).update(
                        spec_w_prm
                    )

                extra_brvs: set[str] = set()
                for cap_i, arg_specs in cap_inv:
                    for t_pkg, t_recv, t_fn, t_brv in get_arg_fts(cap_i):
                        if t_pkg == "#param":
                            bound_cl_invokes_caller_param.setdefault(bfk, set()).add(
                                (int(t_fn), arg_specs)
                            )
                            closure_invokes_cap_params.setdefault(bfk, set()).add(
                                (int(t_fn), arg_specs)
                            )
                        elif t_pkg == "#cap_param":
                            closure_invokes_cap_params.setdefault(bfk, set()).add(
                                (int(t_fn), arg_specs)
                            )
                            bound_cl_invokes_caller_cap_param.setdefault(
                                bfk, set()
                            ).add((int(t_fn), arg_specs))
                        elif t_pkg not in ("#ret_param", "#ret_cap_param"):
                            tfk = (t_pkg, t_recv, t_fn)
                            any_sl_s = any(s_s for s_s, _, _ in arg_specs)
                            any_sl_p = (
                                any(s_p for _, s_p, _ in arg_specs) or not arg_specs
                            )
                            for ppkg_t, pvar_t in param_to_pkg_var_funcs.get(tfk, ()):
                                if any_sl_s:
                                    mutated_pkg_sdk.add((ppkg_t, pvar_t))
                                    leaky_err_funcs.add(bfk)
                                if any_sl_p:
                                    param_to_pkg_var_funcs.setdefault(bfk, set()).add(
                                        (ppkg_t, pvar_t)
                                    )
                            if tfk in ptr_mutating_sdk_funcs:
                                ptr_mutating_sdk_funcs.add(bfk)
                                leaky_err_funcs.add(bfk)
                            if tfk in panicking_sdk_funcs:
                                panicking_sdk_funcs.add(bfk)
                                leaky_err_funcs.add(bfk)
                            if tfk in leaky_err_funcs or tfk in tainted_ret_funcs:
                                tainted_ret_funcs.add(bfk)
                            if tfk in bound_cl_pkg_callable_writes:
                                bound_cl_pkg_callable_writes.setdefault(
                                    bfk, set()
                                ).update(bound_cl_pkg_callable_writes[tfk])
                            if tfk in func_writes_cap_closure_to_pkg:
                                func_writes_cap_closure_to_pkg.setdefault(
                                    bfk, set()
                                ).update(func_writes_cap_closure_to_pkg[tfk])
                            if tfk in func_writes_cap_closure_to_param:
                                func_writes_cap_closure_to_param.setdefault(
                                    bfk, set()
                                ).update(func_writes_cap_closure_to_param[tfk])
                            for inner_ci, inner_specs in closure_invokes_cap_params.get(
                                tfk, ()
                            ):
                                comp_sp: list[tuple[bool, bool, tuple[int, ...]]] = []
                                for in_s, in_prm, in_origs in inner_specs:
                                    c_s = in_s
                                    c_p = in_prm
                                    c_origs: set[int] = set()
                                    if in_origs:
                                        for io_idx in in_origs:
                                            if 0 <= io_idx < len(arg_specs):
                                                os_s, os_p, os_origs = arg_specs[io_idx]
                                                c_s = c_s or os_s
                                                c_p = c_p or os_p
                                                c_origs.update(os_origs)
                                    elif in_prm:
                                        for os_s, os_p, os_origs in arg_specs:
                                            c_s = c_s or os_s
                                            c_p = c_p or os_p
                                            c_origs.update(os_origs)
                                    comp_sp.append(
                                        (c_s, c_p or bool(c_origs), tuple(sorted(c_origs)))
                                    )
                                comp_tup = tuple(comp_sp)
                                closure_invokes_cap_params.setdefault(bfk, set()).add(
                                    (inner_ci, comp_tup)
                                )
                                if outer_env_init is not None:
                                    bound_cl_invokes_caller_cap_param.setdefault(
                                        bfk, set()
                                    ).add((inner_ci, comp_tup))
                                else:
                                    bound_cl_invokes_caller_param.setdefault(
                                        bfk, set()
                                    ).add((inner_ci, comp_tup))
                            for (
                                inner_ci_w,
                                w_ppkg_t,
                                w_pnm_t,
                            ) in closure_cap_param_to_pkg_callable.get(tfk, ()):
                                closure_cap_param_to_pkg_callable.setdefault(
                                    bfk, set()
                                ).add((inner_ci_w, w_ppkg_t, w_pnm_t))
                            if t_brv is not None:
                                extra_brvs.add(t_brv)
                for cap_i, w_ppkg, w_pnm in cap_pkg_w:
                    for cft in get_arg_fts(cap_i):
                        bound_cl_pkg_callable_writes.setdefault(bfk, set()).add(
                            (w_ppkg, w_pnm, cft)
                        )
                non_none_brvs = {b for b in eff_brvs if b is not None} | extra_brvs
                out_brvs: set[str | None] = (
                    set(non_none_brvs) if non_none_brvs else {None}
                )
                return {(bfk[0], bfk[1], bfk[2], b) for b in out_brvs}

            out_all: set[tuple[str, str | None, str, str | None]] = set()
            raw_iter = (
                list(explicit_fts)
                if explicit_fts is not None
                else list(func_returned_targets.get(cfk, ()))
            )
            for raw_rt in raw_iter:
                out_all.update(bind_one_ft(raw_rt, 0))
            return out_all

        def extract_func_targets_in_expr(
            expr_toks: list[tuple[str, str]],
            pre_env_lookup: dict[str, str],
            pre_sh_map: dict[str, set[tuple[str, str]]],
            c_prefix: str = "",
            closure_env: dict[str, str] | None = None,
        ) -> set[tuple[str, str | None, str, str | None]]:
            eff_prefix = c_prefix or f"{scope_prefix}.ft"
            eff_cenv = closure_env if closure_env is not None else pre_env_lookup
            found_ft: set[tuple[str, str | None, str, str | None]] = set()
            et_s = strip_edge_semis(expr_toks)
            if not et_s:
                return found_ft
            if (
                et_s[0] == ("PUNCT", "(")
                and find_matching_delim(et_s, 0, "(", ")") == len(et_s) - 1
            ):
                return extract_func_targets_in_expr(
                    et_s[1:-1], pre_env_lookup, pre_sh_map, eff_prefix, eff_cenv
                )
            if et_s[0] in (("PUNCT", "*"), ("PUNCT", "<-")) or (
                et_s[0] == ("PUNCT", "&") and et_s[-1] != ("PUNCT", "}")
            ):
                return extract_func_targets_in_expr(
                    et_s[1:],
                    pre_env_lookup,
                    pre_sh_map,
                    f"{eff_prefix}.un",
                    eff_cenv,
                )
            if et_s[-1] == ("PUNCT", "]") and not is_slice_or_array_type_start(
                et_s, 0
            ):
                ob_u = find_matching_open_delim(et_s, len(et_s) - 1, "[", "]")
                if ob_u > 0 and len(extract_primary_before_dot(et_s, ob_u)) == ob_u:
                    return extract_func_targets_in_expr(
                        et_s[:ob_u],
                        pre_env_lookup,
                        pre_sh_map,
                        f"{eff_prefix}.idx",
                        eff_cenv,
                    )
            if et_s[-1] == ("PUNCT", ")"):
                op_u = find_matching_open_delim(et_s, len(et_s) - 1, "(", ")")
                if (
                    op_u >= 2
                    and et_s[op_u - 1] == ("PUNCT", ".")
                    and len(extract_primary_before_dot(et_s, op_u - 1)) == op_u - 1
                ):
                    return extract_func_targets_in_expr(
                        et_s[: op_u - 1],
                        pre_env_lookup,
                        pre_sh_map,
                        f"{eff_prefix}.ta",
                        eff_cenv,
                    )
                cal_u_raw = strip_edge_semis(et_s[:op_u])
                cal_u = unwrap_outer_parens(cal_u_raw)
                is_iife_u = False
                if (
                    cal_u
                    and cal_u[0] == ("IDENT", "func")
                    and cal_u[-1] == ("PUNCT", "}")
                ):
                    _, cb_u = consume_one_type(cal_u, 0)
                    if (
                        cb_u < len(cal_u)
                        and cal_u[cb_u] == ("PUNCT", "{")
                        and find_matching_brace(cal_u, cb_u) == len(cal_u) - 1
                    ):
                        is_iife_u = True
                if is_iife_u or (
                    op_u > 0 and len(extract_primary_before_dot(et_s, op_u)) == op_u
                ):
                    cargs_u = [
                        strip_edge_semis(a)
                        for a in split_top_level(et_s[op_u + 1 : -1], ("PUNCT", ","))
                        if strip_edge_semis(a)
                    ]
                    if (
                        len(cal_u) == 1
                        and cal_u[0] == ("IDENT", "append")
                        and is_unshadowed_builtin("append", pre_env_lookup)
                    ):
                        for ap_k, ap_a in enumerate(cargs_u):
                            ap_c = (
                                strip_edge_semis(ap_a[:-1])
                                if ap_a and ap_a[-1] == ("PUNCT", "...")
                                else ap_a
                            )
                            found_ft.update(
                                extract_func_targets_in_expr(
                                    ap_c,
                                    pre_env_lookup,
                                    pre_sh_map,
                                    f"{eff_prefix}.app@{ap_k}",
                                    eff_cenv,
                                )
                            )
                        return found_ft
                    cal_u_ng = strip_generic_instantiation(cal_u)
                    if (
                        len(cal_u_ng) >= 3
                        and cal_u_ng[-2] == ("PUNCT", ".")
                        and cal_u_ng[-1][0] == "IDENT"
                    ):
                        m_u = cal_u_ng[-1][1]
                        rp_u = cal_u_ng[:-2]
                        if (
                            m_u in ("ValueOf", "Append", "AppendSlice", "Indirect")
                            and cargs_u
                        ):
                            for va_i, va_m in enumerate(cargs_u):
                                found_ft.update(
                                    extract_func_targets_in_expr(
                                        va_m,
                                        pre_env_lookup,
                                        pre_sh_map,
                                        f"{eff_prefix}.rv@{va_i}",
                                        eff_cenv,
                                    )
                                )
                        if (
                            m_u
                            in (
                                "Elem",
                                "Field",
                                "FieldByName",
                                "FieldByIndex",
                                "Index",
                                "MapIndex",
                                "Interface",
                            )
                            and rp_u
                        ):
                            found_ft.update(
                                extract_func_targets_in_expr(
                                    rp_u,
                                    pre_env_lookup,
                                    pre_sh_map,
                                    f"{eff_prefix}.rvp",
                                    eff_cenv,
                                )
                            )
                    cal_fkeys_u: set[tuple[str, str | None, str]] = set(
                        resolve_callee_fkeys(cal_u, pre_env_lookup, pre_sh_map)
                    )
                    cal_has_ext_u = False
                    for p_pkg, p_recv, p_fn, _ in extract_func_targets_in_expr(
                        cal_u,
                        pre_env_lookup,
                        pre_sh_map,
                        f"{eff_prefix}.cal",
                        eff_cenv,
                    ):
                        if (
                            p_pkg == "#ext"
                            or p_pkg == "#cap_param"
                            or (p_pkg == "#param" and int(p_fn) >= 0)
                        ):
                            cal_has_ext_u = True
                        elif p_pkg not in (
                            "#param",
                            "#cap_param",
                            "#ret_param",
                            "#ret_cap_param",
                        ):
                            cal_fkeys_u.add((p_pkg, p_recv, p_fn))
                    for cfk_u in cal_fkeys_u:
                        found_ft.update(
                            specialize_returned_fts_for_call(
                                cfk_u,
                                cargs_u,
                                pre_env_lookup,
                                pre_sh_map,
                                f"{eff_prefix}.call",
                                eff_cenv,
                            )
                        )
                    if cal_has_ext_u or not cal_fkeys_u:
                        found_ft.add(("#ext", None, "#call", None))
                    return found_ft
            n_e = len(expr_toks)
            idx_t = 0
            while idx_t < n_e:
                if is_slice_or_array_type_start(expr_toks, idx_t):
                    end_bt = find_matching_delim(expr_toks, idx_t, "[", "]")
                    if end_bt > idx_t + 1:
                        found_ft.update(
                            extract_func_targets_in_expr(
                                expr_toks[idx_t + 1 : end_bt],
                                pre_env_lookup,
                                pre_sh_map,
                                f"{eff_prefix}.arr@{idx_t}",
                                eff_cenv,
                            )
                        )
                    _, nxt_ct = consume_one_type(expr_toks, idx_t)
                    idx_t = nxt_ct
                    continue
                if expr_toks[idx_t] in (
                    ("IDENT", "map"),
                    ("IDENT", "struct"),
                    ("IDENT", "interface"),
                    ("IDENT", "chan"),
                ):
                    _, nxt_ct = consume_one_type(expr_toks, idx_t)
                    idx_t = nxt_ct
                    continue
                if expr_toks[idx_t] == ("IDENT", "func") and idx_t + 1 < n_e:
                    ft_lit_f, nxt_f = consume_one_type(expr_toks, idx_t)
                    if is_func_type_prefix(expr_toks, idx_t):
                        idx_t = nxt_f
                        continue
                    if nxt_f < n_e and expr_toks[nxt_f] == ("PUNCT", "{"):
                        cb_end_f = find_matching_brace(expr_toks, nxt_f)
                        if not (
                            cb_end_f + 1 < n_e
                            and expr_toks[cb_end_f + 1] == ("PUNCT", "(")
                        ):
                            ck_f = f"{eff_prefix}@{idx_t}"
                            eval_closure_expr(
                                ft_lit_f,
                                expr_toks[nxt_f + 1 : cb_end_f],
                                dict(eff_cenv),
                                ck_f,
                                set(),
                                set(),
                            )
                            added_cl_ft = False
                            if ck_f in closure_mut_outer_params:
                                for mpi in closure_mut_outer_params[ck_f]:
                                    found_ft.add(
                                        (cur_pkg, "#cl", ck_f, f"#mut_param:{mpi}")
                                    )
                                    added_cl_ft = True
                            if ck_f in closure_mut_outer_vids:
                                for mvid in closure_mut_outer_vids[ck_f]:
                                    found_ft.add((cur_pkg, "#cl", ck_f, mvid))
                                    added_cl_ft = True
                            if not added_cl_ft:
                                found_ft.add((cur_pkg, "#cl", ck_f, None))
                        idx_t = cb_end_f + 1
                        continue
                    idx_t = nxt_f
                    continue
                if (
                    expr_toks[idx_t] == ("PUNCT", ".")
                    and idx_t + 1 < n_e
                    and expr_toks[idx_t + 1][0] == "IDENT"
                ):
                    m_nm = expr_toks[idx_t + 1][1]
                    after_m = idx_t + 2
                    while after_m < n_e and expr_toks[after_m] == ("PUNCT", "["):
                        after_m = find_matching_delim(expr_toks, after_m, "[", "]") + 1
                    is_called = after_m < n_e and expr_toks[after_m] == ("PUNCT", "(")
                    r_part = extract_primary_before_dot(expr_toks, idx_t)
                    if not is_called:
                        added_concrete_only = False
                        if (
                            len(r_part) == 1
                            and r_part[0][0] == "IDENT"
                            and r_part[0][1] not in pre_env_lookup
                            and r_part[0][1] not in pkg_all_declared.get(cur_pkg, ())
                            and r_part[0][1] not in local_types
                        ):
                            ral_ft = r_part[0][1]
                            if (
                                ral_ft in fctx.repo_imports
                                and ral_ft not in fctx.std_bindings
                                and ral_ft not in fctx.aws_aliases
                            ):
                                all_resolved_repo = bool(fctx.repo_imports[ral_ft])
                                for tpkg in fctx.repo_imports.get(ral_ft, ()):
                                    has_tp = False
                                    if (tpkg, None, m_nm) in func_has_body:
                                        found_ft.add((tpkg, None, m_nm, None))
                                        has_tp = True
                                    p_fts = pkg_var_func_targets.get((tpkg, m_nm))
                                    if p_fts:
                                        found_ft.update(p_fts)
                                        has_tp = True
                                    if not has_tp:
                                        all_resolved_repo = False
                                if all_resolved_repo:
                                    added_concrete_only = True
                            else:
                                found_ft.add(("#ext", None, m_nm, None))
                                added_concrete_only = True
                        r_unw_ft = unwrap_outer_parens(r_part)
                        if not (
                            len(r_unw_ft) == 1
                            and r_unw_ft[0][0] == "IDENT"
                            and r_unw_ft[0][1] in pre_env_lookup
                        ):
                            raw_trefs = (
                                resolve_named_type_refs(r_part, cur_pkg, fctx)
                                & declared_types
                            )
                            if raw_trefs:
                                for tpkg, ttype in expand_receiver_types(raw_trefs):
                                    if (tpkg, ttype, m_nm) in func_has_body:
                                        found_ft.add((tpkg, ttype, m_nm, None))
                                if not (raw_trefs & iface_or_err_types):
                                    added_concrete_only = True
                        r_root = extract_lhs_root_ident(r_part)
                        r_vid = pre_env_lookup.get(r_root) if r_root else None
                        raw_inf = infer_expr_named_types(
                            r_part,
                            cur_pkg,
                            fctx,
                            declared_types,
                            var_known_types,
                            func_return_types,
                            pre_sh_map,
                            type_body_map,
                        )
                        inf_cands = expand_receiver_types(raw_inf)
                        is_open_ft = (
                            not is_non_method_pkg_prefix(r_part, pre_env_lookup)
                            and not is_s3_sdk_data_expr(r_part, pre_env_lookup)
                            and (
                                not inf_cands
                                or expr_may_be_interface(r_part, pre_env_lookup)
                                or bool(inf_cands & iface_or_err_types)
                            )
                        )
                        if not is_open_ft and inf_cands:
                            hit_m = False
                            for rn in inf_cands:
                                if (rn[0], rn[1], m_nm) in func_has_body:
                                    found_ft.add((rn[0], rn[1], m_nm, r_vid))
                                    hit_m = True
                            if hit_m:
                                added_concrete_only = True
                            elif r_vid:
                                field_fts: set[
                                    tuple[str, str | None, str, str | None]
                                ] = set()
                                has_field_cl = False
                                for v_cand in {r_vid} | pointee_of.get(r_vid, set()):
                                    field_fts.update(var_func_targets.get(v_cand, ()))
                                    if var_closures.get(v_cand):
                                        has_field_cl = True
                                found_ft.update(field_fts)
                                if field_fts or has_field_cl:
                                    added_concrete_only = True
                        else:
                            if is_open_ft:
                                inf_cands |= expand_receiver_types(
                                    methods_by_name.get(m_nm, set())
                                )
                            for rn in inf_cands:
                                if (rn[0], rn[1], m_nm) in func_has_body:
                                    found_ft.add((rn[0], rn[1], m_nm, r_vid))
                        if not added_concrete_only:
                            found_ft.add(("#ext", None, m_nm, None))
                    else:
                        cp_m = find_matching_delim(expr_toks, after_m, "(", ")")
                        c_args_m = [
                            strip_edge_semis(a)
                            for a in split_top_level(
                                expr_toks[after_m + 1 : cp_m], ("PUNCT", ",")
                            )
                            if strip_edge_semis(a)
                        ]
                        if (
                            m_nm in ("ValueOf", "Append", "AppendSlice", "Indirect")
                            and c_args_m
                        ):
                            for va_i, va_m in enumerate(c_args_m):
                                found_ft.update(
                                    extract_func_targets_in_expr(
                                        va_m,
                                        pre_env_lookup,
                                        pre_sh_map,
                                        f"{eff_prefix}.rv@{idx_t}_{va_i}",
                                        eff_cenv,
                                    )
                                )
                        if (
                            m_nm
                            in (
                                "Elem",
                                "Field",
                                "FieldByName",
                                "FieldByIndex",
                                "Index",
                                "MapIndex",
                                "Interface",
                            )
                            and r_part
                        ):
                            found_ft.update(
                                extract_func_targets_in_expr(
                                    r_part,
                                    pre_env_lookup,
                                    pre_sh_map,
                                    f"{eff_prefix}.rvp@{idx_t}",
                                    eff_cenv,
                                )
                            )
                        cal_m = expr_toks[idx_t - len(r_part) : after_m]
                        for cfk in resolve_callee_fkeys(
                            cal_m, pre_env_lookup, pre_sh_map
                        ):
                            found_ft.update(
                                specialize_returned_fts_for_call(
                                    cfk,
                                    c_args_m,
                                    pre_env_lookup,
                                    pre_sh_map,
                                    f"{eff_prefix}.rma@{idx_t}",
                                    eff_cenv,
                                )
                            )
                        nxt_after_m = cp_m + 1
                        while (
                            nxt_after_m < n_e
                            and expr_toks[nxt_after_m] == ("PUNCT", "[")
                        ):
                            nxt_after_m = (
                                find_matching_delim(expr_toks, nxt_after_m, "[", "]")
                                + 1
                            )
                        idx_t = nxt_after_m
                        continue
                    idx_t = after_m
                    continue
                if expr_toks[idx_t][0] == "IDENT" and not (
                    idx_t > 0 and expr_toks[idx_t - 1] == ("PUNCT", ".")
                ):
                    if idx_t + 1 < n_e and expr_toks[idx_t + 1] == ("PUNCT", ":"):
                        idx_t += 1
                        continue
                    nm_f = expr_toks[idx_t][1]
                    after_i = idx_t + 1
                    while after_i < n_e and expr_toks[after_i] == ("PUNCT", "["):
                        after_i = find_matching_delim(expr_toks, after_i, "[", "]") + 1
                    is_called = after_i < n_e and expr_toks[after_i] == ("PUNCT", "(")
                    if is_called:
                        cp_i = find_matching_delim(expr_toks, after_i, "(", ")")
                        c_args_i = [
                            strip_edge_semis(a)
                            for a in split_top_level(
                                expr_toks[after_i + 1 : cp_i], ("PUNCT", ",")
                            )
                            if strip_edge_semis(a)
                        ]
                        if nm_f == "append" and is_unshadowed_builtin(
                            "append", pre_env_lookup
                        ):
                            for ap_k, ap_a in enumerate(c_args_i):
                                ap_c = (
                                    strip_edge_semis(ap_a[:-1])
                                    if ap_a and ap_a[-1] == ("PUNCT", "...")
                                    else ap_a
                                )
                                found_ft.update(
                                    extract_func_targets_in_expr(
                                        ap_c,
                                        pre_env_lookup,
                                        pre_sh_map,
                                        f"{eff_prefix}.app@{idx_t}_{ap_k}",
                                        eff_cenv,
                                    )
                                )
                        cal_i_expr = expr_toks[idx_t:after_i]
                        cur_fts_call: set[
                            tuple[str, str | None, str, str | None]
                        ] = set()
                        for cfk in resolve_callee_fkeys(
                            cal_i_expr, pre_env_lookup, pre_sh_map
                        ):
                            cur_fts_call.update(
                                specialize_returned_fts_for_call(
                                    cfk,
                                    c_args_i,
                                    pre_env_lookup,
                                    pre_sh_map,
                                    f"{eff_prefix}.ria@{idx_t}",
                                    eff_cenv,
                                )
                            )
                        nxt_after_i = cp_i + 1
                        while nxt_after_i < n_e and expr_toks[nxt_after_i] in (
                            ("PUNCT", "["),
                            ("PUNCT", "("),
                        ):
                            if expr_toks[nxt_after_i] == ("PUNCT", "["):
                                nxt_after_i = (
                                    find_matching_delim(
                                        expr_toks, nxt_after_i, "[", "]"
                                    )
                                    + 1
                                )
                            else:
                                cp_nx = find_matching_delim(
                                    expr_toks, nxt_after_i, "(", ")"
                                )
                                nx_args = [
                                    strip_edge_semis(a)
                                    for a in split_top_level(
                                        expr_toks[nxt_after_i + 1 : cp_nx],
                                        ("PUNCT", ","),
                                    )
                                    if strip_edge_semis(a)
                                ]
                                next_fts: set[
                                    tuple[str, str | None, str, str | None]
                                ] = set()
                                for p_pkg, p_recv, p_fn, _ in cur_fts_call:
                                    if (
                                        p_pkg == "#ext"
                                        or p_pkg == "#cap_param"
                                        or (p_pkg == "#param" and int(p_fn) >= 0)
                                    ):
                                        next_fts.add(("#ext", None, "#call", None))
                                    elif p_pkg not in (
                                        "#param",
                                        "#cap_param",
                                        "#ret_param",
                                        "#ret_cap_param",
                                    ):
                                        next_fts.update(
                                            specialize_returned_fts_for_call(
                                                (p_pkg, p_recv, p_fn),
                                                nx_args,
                                                pre_env_lookup,
                                                pre_sh_map,
                                                f"{eff_prefix}.rch@{nxt_after_i}",
                                                eff_cenv,
                                            )
                                        )
                                cur_fts_call = next_fts
                                nxt_after_i = cp_nx + 1
                        found_ft.update(cur_fts_call)
                        idx_t = nxt_after_i
                        continue
                    if nm_f in pre_env_lookup:
                        ref_v = pre_env_lookup[nm_f]
                        for v_cand in {ref_v} | pointee_of.get(ref_v, set()):
                            found_ft.update(var_func_targets.get(v_cand, ()))
                    else:
                        if (cur_pkg, None, nm_f) in func_has_body:
                            found_ft.add((cur_pkg, None, nm_f, None))
                        found_ft.update(
                            pkg_var_func_targets.get((cur_pkg, nm_f), ())
                        )
                idx_t += 1
            return found_ft

        def attach_expr_closures_to_vid(
            target_vid: str,
            expr_toks: list[tuple[str, str]],
            closure_env: dict[str, str],
            pre_env_lookup: dict[str, str],
            pre_sh_map: dict[str, set[tuple[str, str]]],
            c_prefix: str,
            propagate_aliases: bool,
        ) -> None:
            found: list[
                tuple[list[tuple[str, str]], list[tuple[str, str]], dict[str, str], str]
            ] = []
            for ft_s, cbody_s, cpos in extract_closures_in_expr(expr_toks):
                found.append((ft_s, cbody_s, dict(closure_env), f"{c_prefix}@{cpos}"))
            for idx_t, tk_t in enumerate(expr_toks):
                if tk_t[0] == "IDENT" and not (
                    idx_t > 0 and expr_toks[idx_t - 1] == ("PUNCT", ".")
                ):
                    if idx_t + 1 < len(expr_toks) and expr_toks[idx_t + 1] == (
                        "PUNCT",
                        ":",
                    ):
                        continue
                    if (
                        idx_t + 2 < len(expr_toks)
                        and expr_toks[idx_t + 1] == ("PUNCT", ".")
                        and expr_toks[idx_t + 2][0] == "IDENT"
                        and not (
                            idx_t + 3 < len(expr_toks)
                            and expr_toks[idx_t + 3] in (("PUNCT", "("), ("PUNCT", "["))
                        )
                        and is_known_method_value_expr(
                            expr_toks[idx_t : idx_t + 3], pre_env_lookup, pre_sh_map
                        )
                    ):
                        continue
                    ref_vid = pre_env_lookup.get(tk_t[1])
                    if ref_vid:
                        for cand_rv in {ref_vid} | pointee_of.get(ref_vid, set()):
                            for entry in var_closures.get(cand_rv, ()):
                                found.append(entry)
            found_ft = extract_func_targets_in_expr(
                expr_toks,
                pre_env_lookup,
                pre_sh_map,
                c_prefix=c_prefix,
                closure_env=closure_env,
            )
            targets = [target_vid]
            if propagate_aliases:
                targets.extend(alias_peers.get(target_vid, ()))
            for tvid in targets:
                for entry in found:
                    add_closure_to_vid(tvid, entry)
                if found_ft:
                    add_func_targets_to_vid(tvid, found_ft)

        def eval_named_result_vid(
            rvid: str, eval_sdk: set[str], eval_prm: set[str]
        ) -> tuple[bool, bool]:
            es = rvid in eval_sdk
            ep = rvid in eval_prm
            for pv in alias_peers.get(rvid, set()) | pointee_of.get(rvid, set()):
                if pv in eval_sdk:
                    es = True
                if pv in eval_prm:
                    ep = True
            if rvid in var_closures and rvid not in active_closure_vids:
                active_closure_vids.add(rvid)
                try:
                    for csig, cbody, cenv_s, ckey_s in list(var_closures[rvid]):
                        cl_s, cl_p = eval_closure_expr(
                            csig, cbody, cenv_s, ckey_s, eval_sdk, eval_prm
                        )
                        es = es or cl_s
                        ep = ep or cl_p
                finally:
                    active_closure_vids.discard(rvid)
            for tpkg_r, trecv_r, tfn_r, brv_r in var_func_targets.get(rvid, ()):
                if tpkg_r in ("#ext", "#param", "#ret_param"):
                    continue
                fk_r = (tpkg_r, trecv_r, tfn_r)
                if fk_r in leaky_err_funcs or fk_r in tainted_ret_funcs:
                    es = True
                if brv_r and (
                    brv_r in eval_sdk
                    or any(pv in eval_sdk for pv in pointee_of.get(brv_r, ()))
                ):
                    es = True
                if brv_r and (
                    brv_r in eval_prm
                    or any(pv in eval_prm for pv in pointee_of.get(brv_r, ()))
                ):
                    ep = True
            return es, ep

        def run_single_defer(
            dst: list[tuple[str, str]],
            denv: dict[str, str],
            dkey: str,
            reg_arg_taints: list[tuple[bool, bool]],
            reg_closures: list[
                tuple[list[tuple[str, str]], list[tuple[str, str]], dict[str, str], str]
            ],
            reg_ftargets: set[tuple[str, str | None, str, str | None]],
            d_sdk: set[str],
            d_prm: set[str],
        ) -> None:
            d_env_copy = dict(denv)
            if dst and dst[-1] == ("PUNCT", ")"):
                op_d = find_matching_open_delim(dst, len(dst) - 1, "(", ")")
                cal_d = unwrap_outer_parens(dst[:op_d])
                d_args = [
                    strip_edge_semis(a)
                    for a in split_top_level(dst[op_d + 1 : -1], ("PUNCT", ","))
                    if strip_edge_semis(a)
                ]
                apply_call_side_effects(
                    cal_d,
                    d_args,
                    d_env_copy,
                    d_sdk,
                    d_prm,
                    extra_arg_taints=reg_arg_taints,
                )
                for csig, cbody, cenv_s, ckey_s in reg_closures:
                    exec_closure_in_caller(
                        csig,
                        cbody,
                        cenv_s,
                        d_args,
                        d_env_copy,
                        ckey_s,
                        d_sdk,
                        d_prm,
                        extra_arg_taints=reg_arg_taints,
                    )
                eff_d_ts = [eval_expr(a, d_env_copy, d_sdk, d_prm) for a in d_args]
                for k_d in range(min(len(eff_d_ts), len(reg_arg_taints))):
                    eff_d_ts[k_d] = (
                        eff_d_ts[k_d][0] or reg_arg_taints[k_d][0],
                        eff_d_ts[k_d][1] or reg_arg_taints[k_d][1],
                    )
                if not eff_d_ts and reg_arg_taints:
                    eff_d_ts = list(reg_arg_taints)
                any_s = any(t[0] for t in eff_d_ts)
                any_p = any(t[1] for t in eff_d_ts)
                for tpkg, trecv, tfn, brv in reg_ftargets:
                    if tpkg == "#param":
                        record_param_cb_invocation(
                            int(tfn),
                            d_args,
                            d_env_copy,
                            d_sdk,
                            d_prm,
                            extra_arg_taints=reg_arg_taints,
                        )
                        continue
                    if tpkg == "#cap_param":
                        record_cap_param_cb_invocation(
                            int(tfn),
                            d_args,
                            d_env_copy,
                            d_sdk,
                            d_prm,
                            extra_arg_taints=reg_arg_taints,
                        )
                        continue
                    if tpkg in ("#ext", "#ret_param", "#ret_cap_param"):
                        if tpkg == "#ext" and d_args:
                            ext_dt = [(any_s, any_p), (any_s, any_p)]
                            for da_i, da_e in enumerate(d_args):
                                for ft_dc, bd_dc, pos_dc in extract_closures_in_expr(
                                    da_e
                                ):
                                    exec_closure_in_caller(
                                        ft_dc,
                                        bd_dc,
                                        dict(d_env_copy),
                                        [],
                                        d_env_copy,
                                        f"{dkey}.extcb@{da_i}_{pos_dc}",
                                        d_sdk,
                                        d_prm,
                                        extra_arg_taints=ext_dt,
                                    )
                                for da_rnm in extract_call_chain_storage_roots(da_e):
                                    da_vid = d_env_copy.get(da_rnm)
                                    if da_vid:
                                        execute_vid_callables(
                                            da_vid,
                                            [],
                                            d_env_copy,
                                            d_sdk,
                                            d_prm,
                                            extra_arg_taints=ext_dt,
                                        )
                        continue
                    apply_fkey_side_effects(
                        (tpkg, trecv, tfn),
                        d_args,
                        d_env_copy,
                        d_sdk,
                        d_prm,
                        any_s,
                        any_p,
                        False,
                        bound_rvid=brv,
                        caller_arg_taints=eff_d_ts,
                    )
                if cal_d and cal_d[0] == ("IDENT", "func") and cal_d[-1] == (
                    "PUNCT",
                    "}",
                ):
                    ft_d, cb_o = consume_one_type(cal_d, 0)
                    if cb_o < len(cal_d) and cal_d[cb_o] == ("PUNCT", "{"):
                        exec_closure_in_caller(
                            ft_d,
                            cal_d[cb_o + 1 : -1],
                            d_env_copy,
                            d_args,
                            d_env_copy,
                            dkey,
                            d_sdk,
                            d_prm,
                            extra_arg_taints=reg_arg_taints,
                        )

        def run_active_defers_at_exit(
            sdk_set: set[str], prm_set: set[str]
        ) -> tuple[set[str], set[str]]:
            nonlocal leaks_sdk, passes_param, leaks_any_ret, passes_any_ret
            d_sdk = set(sdk_set)
            d_prm = set(prm_set)
            if active_defers:
                saved_exit_defers = dict(active_defers)
                try:
                    guard_ed = 0
                    while active_defers and guard_ed < 16:
                        guard_ed += 1
                        cur_batch = list(active_defers.items())
                        active_defers.clear()
                        for dkey, (
                            dst,
                            denv,
                            reg_arg_taints,
                            reg_cls,
                            reg_fts,
                        ) in reversed(cur_batch):
                            run_single_defer(
                                dst,
                                denv,
                                dkey,
                                reg_arg_taints,
                                reg_cls,
                                reg_fts,
                                d_sdk,
                                d_prm,
                            )
                finally:
                    active_defers.clear()
                    active_defers.update(saved_exit_defers)
            for rvid, rtype in named_res_vids:
                es_r, ep_r = eval_named_result_vid(rvid, d_sdk, d_prm)
                if es_r:
                    leaks_any_ret = True
                if ep_r:
                    passes_any_ret = True
                for tpkg_n, trecv_n, tfn_n, brv_n in var_func_targets.get(rvid, ()):
                    if tpkg_n == "#param":
                        returned_func_targets.add(("#ret_param", None, tfn_n, None))
                    elif tpkg_n == "#cap_param":
                        returned_func_targets.add(
                            ("#ret_cap_param", None, tfn_n, None)
                        )
                    elif tpkg_n not in ("#ret_param", "#ret_cap_param"):
                        returned_func_targets.add((tpkg_n, trecv_n, tfn_n, brv_n))
                if type_can_carry_text_or_sdk(
                    rtype,
                    cur_pkg,
                    fctx,
                    iface_or_err_types,
                    type_body_map,
                    include_private_fields=True,
                    bound_type_params=bound_tp,
                    types_with_exported_getter=types_with_exported_getter,
                    local_types=local_types,
                ):
                    if es_r:
                        leaks_sdk = True
                    if ep_r:
                        passes_param = True
            return d_sdk, d_prm

        def apply_type_spec_local(spec_toks: list[tuple[str, str]]) -> None:
            sp = strip_edge_semis(spec_toks)
            if not sp or sp[0][0] != "IDENT":
                return
            tnm = sp[0][1]
            _, ltp, body = split_type_spec_rest(sp[1:])
            local_types.setdefault(tnm, []).append((ltp, body))
            if type_tokens_expose_sdk(
                body,
                fctx,
                cur_pkg,
                leaky_types,
                pkg_all_declared,
                bound_tp | ltp,
                local_leaky_types,
            ):
                local_leaky_types.add(tnm)

        def apply_var_spec_local(
            spec_toks: list[tuple[str, str]],
            is_const: bool,
            prev_const: tuple[list[tuple[str, str]], list[tuple[str, str]]],
            cur_env: dict[str, str],
            scope_key: str,
            sdk_set: set[str],
            prm_set: set[str],
        ) -> tuple[list[tuple[str, str]], list[tuple[str, str]]]:
            sp = strip_edge_semis(spec_toks)
            vnames: list[str] = []
            pos = 0
            while pos < len(sp) and sp[pos][0] == "IDENT":
                vnames.append(sp[pos][1])
                pos += 1
                if pos < len(sp) and sp[pos] == ("PUNCT", ","):
                    pos += 1
                else:
                    break
            rhs = sp[pos:]
            vt, vi = split_var_rhs(rhs)
            if is_const:
                if rhs:
                    prev_const = (vt, vi)
                else:
                    vt, vi = prev_const
            pre_env = dict(cur_env)
            pre_sh, _ = build_shadow_maps(pre_env)
            t_leak = bool(vt) and type_tokens_expose_sdk(
                vt,
                fctx,
                cur_pkg,
                leaky_types,
                pkg_all_declared,
                bound_tp,
                local_leaky_types,
            )
            vrefs: set[tuple[str, str]] = set()
            if vt:
                vrefs |= resolve_named_type_refs(vt, cur_pkg, fctx)
            if vi:
                vrefs |= infer_expr_named_types(
                    vi,
                    cur_pkg,
                    fctx,
                    declared_types,
                    var_known_types,
                    func_return_types,
                    pre_sh,
                    type_body_map,
                )
            is_iface_vt = bool(vt) and type_tokens_may_be_interface(
                vt, cur_pkg, fctx, iface_or_err_types, type_body_map, local_types
            )
            is_cfg = bool(vt) and is_aws_config_type_toks(
                vt, cur_pkg, fctx, pkg_all_declared, aws_config_aliases
            )
            is_sm_err = bool(vt) and is_smithy_api_error_type_toks(
                vt, cur_pkg, fctx, pkg_all_declared
            )
            is_sm_carrier = is_sm_err or (
                bool(vt)
                and is_smithy_err_carrier_type_toks(
                    vt, cur_pkg, fctx, pkg_all_declared
                )
            )
            is_s3_out_vt = bool(vt) and is_s3_named_sdk_type_toks(
                vt,
                S3_OUTPUT_TYPE_NAMES,
                cur_pkg,
                fctx,
                pkg_all_declared,
                set(pre_sh.keys()),
            )
            is_s3_item_vt = bool(vt) and is_s3_named_sdk_type_toks(
                vt,
                frozenset({"Object"}),
                cur_pkg,
                fctx,
                pkg_all_declared,
                set(pre_sh.keys()),
            )
            is_s3_cp_vt = bool(vt) and is_s3_named_sdk_type_toks(
                vt,
                frozenset({"CommonPrefix"}),
                cur_pkg,
                fctx,
                pkg_all_declared,
                set(pre_sh.keys()),
            )
            vi_items = (
                [
                    strip_edge_semis(x)
                    for x in split_top_level(vi, ("PUNCT", ","))
                    if strip_edge_semis(x)
                ]
                if vi
                else []
            )
            is_ext_s3_call_vi = False
            is_s3_body_read_vi = False
            if len(vnames) == 2 and len(vi_items) == 1:
                if is_clean_s3_body_read_call(vi_items[0], pre_env, sdk_set, prm_set):
                    is_s3_body_read_vi = True
                vi0_u = unwrap_outer_parens(vi_items[0])
                if vi0_u and vi0_u[-1] == ("PUNCT", ")"):
                    op_v0 = find_matching_open_delim(vi0_u, len(vi0_u) - 1, "(", ")")
                    if op_v0 > 0:
                        cal_v0 = strip_generic_instantiation(
                            unwrap_outer_parens(vi0_u[:op_v0])
                        )
                        if (
                            len(cal_v0) >= 3
                            and cal_v0[-2] == ("PUNCT", ".")
                            and cal_v0[-1][0] == "IDENT"
                            and cal_v0[-1][1] in S3_CLIENT_OPS
                            and not resolve_callee_fkeys(cal_v0, pre_env, pre_sh)
                        ):
                            is_ext_s3_call_vi = True
            evaluated: list[tuple[list[tuple[str, str]], bool, bool, bool]] = []
            for idx_v, _ in enumerate(vnames):
                v_expr = (
                    vi_items[idx_v]
                    if len(vi_items) == len(vnames)
                    else (vi_items[0] if vi_items else [])
                )
                e_sdk, e_prm = (
                    eval_expr(v_expr, pre_env, sdk_set, prm_set)
                    if v_expr
                    else (False, False)
                )
                if is_s3_body_read_vi and idx_v == 0:
                    e_sdk = False
                expr_is_cfg = is_cfg or (
                    not vt
                    and bool(v_expr)
                    and is_aws_config_comp_lit(
                        v_expr,
                        cur_pkg,
                        fctx,
                        pkg_all_declared,
                        aws_config_aliases,
                        set(pre_sh.keys()),
                    )
                )
                evaluated.append((v_expr, e_sdk, e_prm, expr_is_cfg))

            for idx_v, vn in enumerate(vnames):
                if vn == "_":
                    continue
                v_expr, e_sdk, e_prm, expr_is_cfg = evaluated[idx_v]
                vid = f"loc:{scope_key}:{vn}"
                cur_env[vn] = vid
                if is_iface_vt:
                    iface_vids.add(vid)
                if vrefs:
                    vid_types.setdefault(vid, set()).update(vrefs)
                if expr_is_cfg:
                    aws_cfg_vids.add(vid)
                if is_sm_err:
                    smithy_err_vids.add(vid)
                if is_sm_carrier:
                    smithy_code_carrier_vids.add(vid)
                if is_s3_out_vt or (is_ext_s3_call_vi and idx_v == 0):
                    s3_output_vids.add(vid)
                if is_s3_item_vt:
                    s3_list_item_vids.add(vid)
                if is_s3_cp_vt:
                    s3_common_prefix_vids.add(vid)
                if v_expr and is_clean_s3_body_expr(v_expr, pre_env):
                    s3_body_vids.add(vid)
                if v_expr and is_clean_s3_client_init_expr(
                    v_expr, pre_env, pre_sh, sdk_set, prm_set
                ):
                    clean_s3_client_vids.add(vid)
                attach_s3_derived_from_rhs(vid, v_expr, pre_env)
                if v_expr:
                    ve_u = unwrap_outer_parens(v_expr)
                    if (
                        ve_u
                        and ve_u[-1] == ("PUNCT", "]")
                        and not is_slice_or_array_type_start(ve_u, 0)
                    ):
                        ob_ve = find_matching_open_delim(ve_u, len(ve_u) - 1, "[", "]")
                        if ob_ve > 0:
                            ab_ve = unwrap_outer_parens(strip_edge_semis(ve_u[:ob_ve]))
                            if (
                                len(ab_ve) >= 3
                                and ab_ve[-2] == ("PUNCT", ".")
                                and ab_ve[-1][0] == "IDENT"
                                and _vid_is_clean_s3_kind(
                                    _base_vid_if_simple(ab_ve[:-2], pre_env),
                                    s3_output_vids,
                                )
                            ):
                                idx_ve_s, idx_ve_p = eval_expr(
                                    ve_u[ob_ve + 1 : -1], pre_env, sdk_set, prm_set
                                )
                                if not idx_ve_s and not idx_ve_p:
                                    if ab_ve[-1][1] == "Contents":
                                        s3_list_item_vids.add(vid)
                                    elif ab_ve[-1][1] == "CommonPrefixes":
                                        s3_common_prefix_vids.add(vid)
                cr_bad_v, cr_origs_v = (
                    expr_has_tainted_cfg_region(
                        v_expr, pre_env, pre_sh, sdk_set, prm_set
                    )
                    if v_expr
                    else (False, set())
                )
                if cr_bad_v:
                    mark_cfg_region_taint_on_vid(vid)
                ec_bad_v, ec_origs_v = (
                    expr_has_tainted_errcode(
                        v_expr, pre_env, pre_sh, sdk_set, prm_set
                    )
                    if v_expr
                    else (False, set())
                )
                if ec_bad_v:
                    mark_errcode_taint_on_vid(vid)
                if v_expr and (
                    is_s3_out_vt or is_s3_item_vt or is_s3_cp_vt
                ) and not (is_ext_s3_call_vi and idx_v == 0):
                    ve_comp = unwrap_outer_parens(v_expr)
                    if ve_comp and ve_comp[0] == ("PUNCT", "&"):
                        ve_comp = unwrap_outer_parens(ve_comp[1:])
                    if ve_comp and ve_comp[-1] == ("PUNCT", "}"):
                        ob_sc = find_matching_open_delim(
                            ve_comp, len(ve_comp) - 1, "{", "}"
                        )
                        if ob_sc > 0 and ve_comp[ob_sc + 1 : -1]:
                            mark_s3_output_taint_on_vid(vid)
                orig_v = expr_param_origins(v_expr, pre_env) | cr_origs_v | ec_origs_v
                if orig_v:
                    param_origins.setdefault(vid, set()).update(orig_v)
                attach_field_alias_from_rhs(vid, v_expr, pre_env, pre_sh)
                for anm in extract_addr_targets(v_expr):
                    avid = pre_env.get(anm)
                    if avid:
                        pointee_of.setdefault(vid, set()).add(avid)
                if not is_ext_s3_call_vi and not is_neutral_proj_expr(v_expr, pre_env):
                    shared_nms = expr_non_method_storage_roots(
                        v_expr, pre_env, pre_sh
                    ) + extract_call_passthrough_roots(v_expr, pre_env, pre_sh)
                    addr_nms_v = set(extract_addr_targets(v_expr))
                    for anm in shared_nms:
                        avid = pre_env.get(anm)
                        if avid and (
                            anm in addr_nms_v or avid not in immutable_val_vids
                        ):
                            link_aliases(vid, avid)
                            if (
                                avid in s3_output_vids
                                and len(unwrap_outer_parens(v_expr)) == 1
                            ):
                                s3_output_vids.add(vid)
                            if (
                                avid in aws_cfg_vids
                                and len(unwrap_outer_parens(v_expr)) == 1
                            ):
                                aws_cfg_vids.add(vid)
                            if vid_has_tainted_cfg_region(avid) and len(
                                unwrap_outer_parens(v_expr)
                            ) in (1, 2):
                                mark_cfg_region_taint_on_vid(vid)
                            if vid_has_tainted_errcode(avid):
                                mark_errcode_taint_on_vid(vid)
                attach_expr_closures_to_vid(
                    vid,
                    v_expr,
                    pre_env,
                    pre_env,
                    pre_sh,
                    f"{scope_key}.cl@{vn}",
                    propagate_aliases=True,
                )
                record_taint_on_vid(vid, t_leak or e_sdk, e_prm, sdk_set, prm_set)
            return prev_const

        def eval_lhs_addr_operands(
            lexpr: list[tuple[str, str]],
            env_l: dict[str, str],
            e_sdk_set: set[str],
            e_prm_set: set[str],
        ) -> None:
            ul = unwrap_outer_parens(strip_edge_semis(lexpr))
            if not ul or (len(ul) == 1 and ul[0][0] == "IDENT"):
                return
            if ul[0] == ("PUNCT", "*"):
                _, _ = eval_expr(ul[1:], env_l, e_sdk_set, e_prm_set)
                return
            if ul[-1] == ("PUNCT", "]"):
                ob_i = find_matching_open_delim(ul, len(ul) - 1, "[", "]")
                if ob_i > 0:
                    eval_lhs_addr_operands(ul[:ob_i], env_l, e_sdk_set, e_prm_set)
                    if ("PUNCT", "(") in ul[:ob_i]:
                        _, _ = eval_expr(ul[:ob_i], env_l, e_sdk_set, e_prm_set)
                    _, _ = eval_expr(ul[ob_i + 1 : -1], env_l, e_sdk_set, e_prm_set)
                return
            if len(ul) >= 3 and ul[-2] == ("PUNCT", ".") and ul[-1][0] == "IDENT":
                base_p = unwrap_outer_parens(strip_edge_semis(ul[:-2]))
                if len(base_p) == 1 and base_p[0][0] == "IDENT":
                    return
                _, _ = eval_expr(base_p, env_l, e_sdk_set, e_prm_set)
                return
            if ("PUNCT", "(") in ul:
                _, _ = eval_expr(ul, env_l, e_sdk_set, e_prm_set)

        def apply_simple_stmt(
            st: list[tuple[str, str]],
            cur_env: dict[str, str],
            scope_key: str,
            stmt_pos: int,
            sdk_set: set[str],
            prm_set: set[str],
        ) -> set[str]:
            nonlocal leaks_sdk, mutates_ptr_sdk
            st = strip_edge_semis(st)
            if not st:
                return set()
            if st[0] == ("IDENT", "defer"):
                dst = strip_edge_semis(st[1:])
                dkey = f"{scope_key}.def@{stmt_pos}"
                reg_taints: list[tuple[bool, bool]] = []
                reg_cls: list[
                    tuple[
                        list[tuple[str, str]],
                        list[tuple[str, str]],
                        dict[str, str],
                        str,
                    ]
                ] = []
                reg_fts: set[tuple[str, str | None, str, str | None]] = set()
                if dst and dst[-1] == ("PUNCT", ")"):
                    op_d = find_matching_open_delim(dst, len(dst) - 1, "(", ")")
                    cal_d = unwrap_outer_parens(dst[:op_d])
                    d_args = [
                        strip_edge_semis(a)
                        for a in split_top_level(dst[op_d + 1 : -1], ("PUNCT", ","))
                        if strip_edge_semis(a)
                    ]
                    reg_taints = [
                        eval_expr(a, cur_env, sdk_set, prm_set) for a in d_args
                    ]
                    cal_root_d = extract_lhs_root_ident(cal_d)
                    cal_rvid_d = cur_env.get(cal_root_d) if cal_root_d else None
                    if cal_rvid_d:
                        for dv_cand in {cal_rvid_d} | pointee_of.get(
                            cal_rvid_d, set()
                        ):
                            for dce in var_closures.get(dv_cand, ()):
                                if dce not in reg_cls:
                                    reg_cls.append(dce)
                            reg_fts.update(var_func_targets.get(dv_cand, ()))
                    apply_call_side_effects(
                        cal_d,
                        d_args,
                        cur_env,
                        sdk_set,
                        prm_set,
                        extra_arg_taints=reg_taints,
                    )
                prev_def = active_defers.get(dkey)
                if prev_def:
                    old_rt = prev_def[2]
                    merged_rt = [
                        (
                            (reg_taints[k][0] if k < len(reg_taints) else False)
                            or (old_rt[k][0] if k < len(old_rt) else False),
                            (reg_taints[k][1] if k < len(reg_taints) else False)
                            or (old_rt[k][1] if k < len(old_rt) else False),
                        )
                        for k in range(max(len(reg_taints), len(old_rt)))
                    ]
                    merged_cls = list(prev_def[3])
                    for ce in reg_cls:
                        if ce not in merged_cls:
                            merged_cls.append(ce)
                    merged_fts = set(prev_def[4]) | reg_fts
                    active_defers[dkey] = (
                        dst,
                        dict(cur_env),
                        merged_rt,
                        merged_cls,
                        merged_fts,
                    )
                else:
                    active_defers[dkey] = (
                        dst,
                        dict(cur_env),
                        reg_taints,
                        reg_cls,
                        reg_fts,
                    )
                return set()
            if st[0] == ("IDENT", "go"):
                _, _ = eval_expr(st[1:], cur_env, sdk_set, prm_set)
                return set()
            if st[0] in (("IDENT", "var"), ("IDENT", "const")):
                apply_var_spec_local(
                    st[1:],
                    st[0][1] == "const",
                    ([], []),
                    cur_env,
                    scope_key,
                    sdk_set,
                    prm_set,
                )
                return set()

            op_tok: tuple[str, str] | None = None
            lhs_toks: list[tuple[str, str]] = []
            rhs_toks: list[tuple[str, str]] = []
            send_idx = -1
            brace = paren = bracket = 0
            for idx_s, tok_s in enumerate(st):
                if brace == 0 and paren == 0 and bracket == 0:
                    if tok_s in (("PUNCT", ":="), ("PUNCT", "=")) or tok_s[0] == "ASSIGN_OP":
                        op_tok = tok_s
                        lhs_toks = st[:idx_s]
                        rhs_toks = st[idx_s + 1 :]
                        break
                    if tok_s == ("PUNCT", "<-") and idx_s > 0 and send_idx == -1:
                        send_idx = idx_s
                if tok_s == ("PUNCT", "{"):
                    brace += 1
                elif tok_s == ("PUNCT", "}"):
                    brace = max(0, brace - 1)
                elif tok_s == ("PUNCT", "("):
                    paren += 1
                elif tok_s == ("PUNCT", ")"):
                    paren = max(0, paren - 1)
                elif tok_s == ("PUNCT", "["):
                    bracket += 1
                elif tok_s == ("PUNCT", "]"):
                    bracket = max(0, bracket - 1)

            if op_tok is None:
                if send_idx > 0:
                    ch_lhs = st[:send_idx]
                    ch_rhs = st[send_idx + 1 :]
                    pre_env_ch = dict(cur_env)
                    pre_sh_ch, _ = build_shadow_maps(pre_env_ch)
                    _, _ = eval_expr(ch_lhs, cur_env, sdk_set, prm_set)
                    e_sdk, e_prm = eval_expr(ch_rhs, cur_env, sdk_set, prm_set)
                    ch_root = extract_lhs_root_ident(ch_lhs)
                    ch_vid = cur_env.get(ch_root) if ch_root else None
                    orig_ch = expr_param_origins(ch_rhs, pre_env_ch)
                    if ch_vid:
                        attach_field_alias_from_rhs(ch_vid, ch_rhs, pre_env_ch, pre_sh_ch)
                        cr_ch_b, _ = expr_has_tainted_cfg_region(
                            ch_rhs, pre_env_ch, pre_sh_ch, sdk_set, prm_set
                        )
                        if cr_ch_b:
                            mark_cfg_region_taint_on_vid(ch_vid)
                        ec_ch_b, _ = expr_has_tainted_errcode(
                            ch_rhs, pre_env_ch, pre_sh_ch, sdk_set, prm_set
                        )
                        if ec_ch_b:
                            mark_errcode_taint_on_vid(ch_vid)
                        attach_expr_closures_to_vid(
                            ch_vid,
                            ch_rhs,
                            cur_env,
                            pre_env_ch,
                            pre_sh_ch,
                            f"{scope_key}.chsl@{stmt_pos}",
                            propagate_aliases=True,
                        )
                        if orig_ch:
                            param_origins.setdefault(ch_vid, set()).update(orig_ch)
                            for ap_c in alias_peers.get(ch_vid, set()):
                                param_origins.setdefault(ap_c, set()).update(orig_ch)
                    if e_sdk or e_prm:
                        record_expr_type_field_taint(
                            ch_lhs,
                            pre_env_ch,
                            pre_sh_ch,
                            e_sdk_f=e_sdk,
                            param_origs_f=orig_ch,
                        )
                        if ch_vid:
                            propagate_through_field_alias_vid(
                                ch_vid, e_sdk, orig_ch
                            )
                            record_taint_on_vid(
                                ch_vid,
                                e_sdk,
                                e_prm,
                                sdk_set,
                                prm_set,
                                propagate_aliases=True,
                            )
                        elif e_sdk:
                            leaks_sdk = True
                    return set()
                st_eval = strip_edge_semis(st[1:]) if st and st[0] == ("IDENT", "range") else st
                _, _ = eval_expr(st_eval, cur_env, sdk_set, prm_set)
                return set()

            rhs_clean = strip_edge_semis(rhs_toks)
            is_range_assign = False
            if rhs_clean and rhs_clean[0] == ("IDENT", "range"):
                is_range_assign = True
                rhs_clean = strip_edge_semis(rhs_clean[1:])

            lhs_items = [
                strip_edge_semis(x) for x in split_top_level(lhs_toks, ("PUNCT", ","))
            ]
            rhs_items = [
                strip_edge_semis(x)
                for x in split_top_level(rhs_clean, ("PUNCT", ","))
                if strip_edge_semis(x)
            ]

            # Evaluate all LHS address/index/dereference/selector operands left-to-right
            # against `pre_env`, followed by RHS items, before applying LHS writes!
            pre_env = dict(cur_env)
            pre_sh, _ = build_shadow_maps(pre_env)
            eval_sdk = set(sdk_set)
            eval_prm = set(prm_set)
            lhs_idx_taints: list[tuple[bool, bool]] = []
            for litem in lhs_items:
                ls = False
                lp = False
                eval_lhs_addr_operands(litem, pre_env, eval_sdk, eval_prm)
                if op_tok[0] == "ASSIGN_OP":
                    ls, lp = eval_expr(litem, pre_env, eval_sdk, eval_prm)
                for b_ex in extract_bracket_exprs(litem):
                    bs, bp = eval_expr(b_ex, pre_env, eval_sdk, eval_prm)
                    ls = ls or bs
                    lp = lp or bp
                lhs_idx_taints.append((ls, lp))

            rhs_evals: list[tuple[bool, bool]] = [
                eval_expr(rit, pre_env, eval_sdk, eval_prm) for rit in rhs_items
            ]
            sdk_set.update(eval_sdk)
            prm_set.update(eval_prm)

            is_ext_s3_call_assign = False
            is_s3_body_read_assign = False
            range_s3_kind: str | None = None
            if is_range_assign and len(rhs_items) == 1:
                rr_u = unwrap_outer_parens(rhs_items[0])
                if (
                    len(rr_u) >= 3
                    and rr_u[-2] == ("PUNCT", ".")
                    and rr_u[-1][0] == "IDENT"
                    and _vid_is_clean_s3_kind(
                        _base_vid_if_simple(rr_u[:-2], pre_env), s3_output_vids
                    )
                ):
                    if rr_u[-1][1] == "Contents":
                        range_s3_kind = "Contents"
                    elif rr_u[-1][1] == "CommonPrefixes":
                        range_s3_kind = "CommonPrefixes"
            elif (
                not is_range_assign
                and len(lhs_items) == 2
                and len(rhs_items) == 1
            ):
                if is_clean_s3_body_read_call(
                    rhs_items[0], pre_env, eval_sdk, eval_prm
                ):
                    is_s3_body_read_assign = True
                ra0_u = unwrap_outer_parens(rhs_items[0])
                if ra0_u and ra0_u[-1] == ("PUNCT", ")"):
                    op_ra = find_matching_open_delim(ra0_u, len(ra0_u) - 1, "(", ")")
                    if op_ra > 0:
                        cal_ra = strip_generic_instantiation(
                            unwrap_outer_parens(ra0_u[:op_ra])
                        )
                        if (
                            len(cal_ra) >= 3
                            and cal_ra[-2] == ("PUNCT", ".")
                            and cal_ra[-1][0] == "IDENT"
                            and cal_ra[-1][1] in S3_CLIENT_OPS
                            and not resolve_callee_fkeys(cal_ra, pre_env, pre_sh)
                        ):
                            is_ext_s3_call_assign = True

            pre_evals: list[tuple[list[tuple[str, str]], bool, bool]] = []
            for idx_l, _ in enumerate(lhs_items):
                if len(rhs_items) == len(lhs_items):
                    ritem = rhs_items[idx_l]
                    rs, rp = rhs_evals[idx_l]
                elif rhs_items:
                    ritem = rhs_items[0]
                    rs, rp = rhs_evals[0]
                else:
                    ritem = []
                    rs, rp = False, False
                if range_s3_kind is not None and idx_l == 0:
                    rs, rp = False, False
                elif is_s3_body_read_assign and idx_l == 0:
                    rs = False
                ls, lp = lhs_idx_taints[idx_l]
                pre_evals.append((ritem, rs or ls, rp or lp))

            short_vids: set[str] = set()
            for idx_l, litem in enumerate(lhs_items):
                if not litem:
                    continue
                ritem, e_sdk, e_prm = pre_evals[idx_l]

                if len(litem) == 1 and litem[0][0] == "IDENT":
                    vname = litem[0][1]
                    if vname == "_":
                        continue
                    is_new_short = False
                    if op_tok == ("PUNCT", ":="):
                        existing = cur_env.get(vname, "")
                        if existing.startswith(f"loc:{scope_key}:") or (
                            scope_key == scope_prefix
                            and existing.startswith(("param:", "res:"))
                        ):
                            vid = existing
                        else:
                            vid = f"loc:{scope_key}:{vname}"
                            cur_env[vname] = vid
                            short_vids.add(vid)
                            is_new_short = True
                    else:
                        vid = cur_env.get(vname)
                        if vid is None:
                            vid = f"loc:{scope_key}:{vname}"
                            cur_env[vname] = vid

                    if is_ext_s3_call_assign and idx_l == 0:
                        s3_output_vids.add(vid)
                    elif vid in s3_output_vids and (e_sdk or e_prm):
                        mark_s3_output_taint_on_vid(vid)
                    if range_s3_kind == "Contents" and idx_l == 1:
                        s3_list_item_vids.add(vid)
                    elif range_s3_kind == "CommonPrefixes" and idx_l == 1:
                        s3_common_prefix_vids.add(vid)
                    if not is_range_assign and ritem and is_clean_s3_body_expr(
                        ritem, pre_env
                    ):
                        s3_body_vids.add(vid)
                    elif vid in s3_body_vids:
                        mark_s3_output_taint_on_vid(vid)
                    if not is_range_assign and ritem and is_clean_s3_client_init_expr(
                        ritem, pre_env, pre_sh, sdk_set, prm_set
                    ):
                        clean_s3_client_vids.add(vid)
                    else:
                        clean_s3_client_vids.discard(vid)
                    if not is_range_assign and ritem:
                        attach_s3_derived_from_rhs(vid, ritem, pre_env)
                    if not is_range_assign and ritem:
                        ri_u = unwrap_outer_parens(ritem)
                        if (
                            ri_u
                            and ri_u[-1] == ("PUNCT", "]")
                            and not is_slice_or_array_type_start(ri_u, 0)
                        ):
                            ob_ri = find_matching_open_delim(
                                ri_u, len(ri_u) - 1, "[", "]"
                            )
                            if ob_ri > 0:
                                ab_ri = unwrap_outer_parens(
                                    strip_edge_semis(ri_u[:ob_ri])
                                )
                                if (
                                    len(ab_ri) >= 3
                                    and ab_ri[-2] == ("PUNCT", ".")
                                    and ab_ri[-1][0] == "IDENT"
                                    and _vid_is_clean_s3_kind(
                                        _base_vid_if_simple(ab_ri[:-2], pre_env),
                                        s3_output_vids,
                                    )
                                ):
                                    ix_s, ix_p = eval_expr(
                                        ri_u[ob_ri + 1 : -1],
                                        pre_env,
                                        sdk_set,
                                        prm_set,
                                    )
                                    if not ix_s and not ix_p:
                                        if ab_ri[-1][1] == "Contents":
                                            s3_list_item_vids.add(vid)
                                        elif ab_ri[-1][1] == "CommonPrefixes":
                                            s3_common_prefix_vids.add(vid)

                    cr_bad_r, cr_origs_r = (
                        expr_has_tainted_cfg_region(
                            ritem, pre_env, pre_sh, sdk_set, prm_set
                        )
                        if ritem
                        else (False, set())
                    )
                    if cr_bad_r:
                        mark_cfg_region_taint_on_vid(vid)
                    ec_bad_r, ec_origs_r = (
                        expr_has_tainted_errcode(
                            ritem, pre_env, pre_sh, sdk_set, prm_set
                        )
                        if ritem
                        else (False, set())
                    )
                    if ec_bad_r:
                        mark_errcode_taint_on_vid(vid)

                    orig_r = (
                        expr_param_origins(ritem, pre_env)
                        | cr_origs_r
                        | ec_origs_r
                    )
                    if orig_r:
                        param_origins.setdefault(vid, set()).update(orig_r)
                        for ap_v in alias_peers.get(vid, set()):
                            param_origins.setdefault(ap_v, set()).update(orig_r)

                    if addr_taken_field_targets.get(vid) and (e_sdk or orig_r):
                        if e_sdk:
                            mutated_type_fields.update(
                                addr_taken_field_targets[vid]
                            )
                        for oi_at in orig_r:
                            if oi_at >= 0:
                                for tp_at, tn_at, fn_at in addr_taken_field_targets[
                                    vid
                                ]:
                                    param_mutated_type_fields.add(
                                        (oi_at, tp_at, tn_at, fn_at)
                                    )

                    attach_field_alias_from_rhs(vid, ritem, pre_env, pre_sh)

                    for anm in extract_addr_targets(ritem):
                        avid = pre_env.get(anm)
                        if avid:
                            pointee_of.setdefault(vid, set()).add(avid)

                    if not is_ext_s3_call_assign and not is_neutral_proj_expr(ritem, pre_env):
                        shared_nms = expr_non_method_storage_roots(
                            ritem, pre_env, pre_sh
                        ) + extract_call_passthrough_roots(ritem, pre_env, pre_sh)
                        addr_nms_r = set(extract_addr_targets(ritem))
                        for anm in shared_nms:
                            avid = pre_env.get(anm)
                            if avid and (
                                anm in addr_nms_r or avid not in immutable_val_vids
                            ):
                                link_aliases(vid, avid)
                                if (
                                    avid in s3_output_vids
                                    and len(unwrap_outer_parens(ritem)) == 1
                                ):
                                    s3_output_vids.add(vid)
                                if (
                                    avid in aws_cfg_vids
                                    and len(unwrap_outer_parens(ritem)) == 1
                                ):
                                    aws_cfg_vids.add(vid)
                                if vid_has_tainted_cfg_region(avid) and len(
                                    unwrap_outer_parens(ritem)
                                ) in (1, 2):
                                    mark_cfg_region_taint_on_vid(vid)
                                if vid_has_tainted_errcode(avid):
                                    mark_errcode_taint_on_vid(vid)

                    if is_aws_config_comp_lit(
                        ritem,
                        cur_pkg,
                        fctx,
                        pkg_all_declared,
                        aws_config_aliases,
                        set(pre_sh.keys()),
                    ):
                        aws_cfg_vids.add(vid)

                    unw_r = unwrap_outer_parens(ritem)
                    if idx_l == 0 and unw_r and unw_r[-1] == ("PUNCT", ")"):
                        op_ta = find_matching_open_delim(unw_r, len(unw_r) - 1, "(", ")")
                        if op_ta >= 2 and unw_r[op_ta - 1] == ("PUNCT", "."):
                            ta_base = extract_primary_before_dot(unw_r, op_ta - 1)
                            if len(ta_base) == op_ta - 1 and is_smithy_api_error_type_toks(
                                unw_r[op_ta + 1 : -1], cur_pkg, fctx, pkg_all_declared
                            ):
                                smithy_err_vids.add(vid)
                                ta_b_cs, _ = expr_has_tainted_errcode(
                                    ta_base, pre_env, pre_sh, sdk_set, prm_set
                                )
                                if ta_b_cs:
                                    mark_errcode_taint_on_vid(vid)

                    attach_expr_closures_to_vid(
                        vid,
                        ritem,
                        pre_env if is_new_short else cur_env,
                        pre_env,
                        pre_sh,
                        f"{scope_key}.cl@{stmt_pos}_{vname}",
                        propagate_aliases=True,
                    )

                    if len(rhs_items) == len(lhs_items):
                        inferred = infer_expr_named_types(
                            ritem,
                            cur_pkg,
                            fctx,
                            declared_types,
                            var_known_types,
                            func_return_types,
                            pre_sh,
                            type_body_map,
                        )
                        if inferred:
                            vid_types.setdefault(vid, set()).update(inferred)

                    record_taint_on_vid(
                        vid,
                        e_sdk,
                        e_prm,
                        sdk_set,
                        prm_set,
                        propagate_aliases=False,
                    )
                    continue

                orig_m = expr_param_origins(ritem, pre_env)
                lhs_root_pre = (
                    extract_lhs_root_ident(litem[1:])
                    if litem[0] == ("PUNCT", "*")
                    else extract_lhs_root_ident(litem)
                )
                lhs_vid_pre = pre_env.get(lhs_root_pre) if lhs_root_pre else None
                if lhs_vid_pre:
                    attach_field_alias_from_rhs(lhs_vid_pre, ritem, pre_env, pre_sh)
                    cr_m_b, _ = expr_has_tainted_cfg_region(
                        ritem, pre_env, pre_sh, sdk_set, prm_set
                    )
                    if cr_m_b:
                        mark_cfg_region_taint_on_vid(lhs_vid_pre)
                    ec_m_b, _ = expr_has_tainted_errcode(
                        ritem, pre_env, pre_sh, sdk_set, prm_set
                    )
                    if ec_m_b:
                        mark_errcode_taint_on_vid(lhs_vid_pre)
                    if orig_m:
                        param_origins.setdefault(lhs_vid_pre, set()).update(orig_m)
                        for ap_v in alias_peers.get(lhs_vid_pre, set()):
                            param_origins.setdefault(ap_v, set()).update(orig_m)
                    for anm in extract_addr_targets(ritem):
                        avid = pre_env.get(anm)
                        if avid:
                            pointee_of.setdefault(lhs_vid_pre, set()).add(avid)
                    attach_expr_closures_to_vid(
                        lhs_vid_pre,
                        ritem,
                        cur_env,
                        pre_env,
                        pre_sh,
                        f"{scope_key}.mcl@{stmt_pos}_{idx_l}",
                        propagate_aliases=True,
                    )
                    if litem[0] == ("PUNCT", "*"):
                        for pt_cb in list(pointee_of.get(lhs_vid_pre, set())):
                            if orig_m:
                                param_origins.setdefault(pt_cb, set()).update(orig_m)
                            attach_expr_closures_to_vid(
                                pt_cb,
                                ritem,
                                cur_env,
                                pre_env,
                                pre_sh,
                                f"{scope_key}.ptcl@{stmt_pos}_{idx_l}",
                                propagate_aliases=True,
                            )
                elif litem[0] == ("PUNCT", "*"):
                    for anm_cb in extract_addr_targets(litem):
                        avid_cb = pre_env.get(anm_cb)
                        if avid_cb:
                            attach_expr_closures_to_vid(
                                avid_cb,
                                ritem,
                                cur_env,
                                pre_env,
                                pre_sh,
                                f"{scope_key}.adcl@{stmt_pos}_{idx_l}",
                                propagate_aliases=True,
                            )

                # Attach mutable field storage aliases on `s.buf = b` / `s.ptr = &x`,
                # and propagate tainted `aws.Config` / `smithy.APIError` writes!
                ul_clean = unwrap_outer_parens(strip_edge_semis(litem))
                if (
                    len(ul_clean) >= 3
                    and ul_clean[-2] == ("PUNCT", ".")
                    and ul_clean[-1][0] == "IDENT"
                ):
                    lfld_nm = ul_clean[-1][1]
                    lbase_toks = unwrap_outer_parens(strip_edge_semis(ul_clean[:-2]))
                    lbase_ts = expand_receiver_types(
                        infer_expr_named_types(
                            lbase_toks,
                            cur_pkg,
                            fctx,
                            declared_types,
                            var_known_types,
                            func_return_types,
                            pre_sh,
                            type_body_map,
                        )
                    )
                    for ltp, ltn in lbase_ts:
                        rit_u = unwrap_outer_parens(ritem)
                        if (
                            len(rit_u) == 2
                            and rit_u[0] == ("PUNCT", "&")
                            and rit_u[1][0] == "IDENT"
                        ):
                            av_f = pre_env.get(rit_u[1][1])
                            if av_f:
                                addr_taken_field_targets.setdefault(
                                    av_f, set()
                                ).add((ltp, ltn, lfld_nm))
                        if any(
                            fnm == lfld_nm
                            and type_is_mutable_or_cb(
                                ftoks, ltp, ffctx, type_body_map
                            )
                            for fnm, ftoks, ffctx in struct_ordered_fields(
                                (ltp, ltn)
                            )
                        ):
                            for r_nm_f in extract_shared_storage_roots(ritem):
                                rv_f = pre_env.get(r_nm_f)
                                if rv_f:
                                    vid_field_targets.setdefault(
                                        rv_f, set()
                                    ).add((ltp, ltn, lfld_nm))
                        if lfld_nm in aws_config_fields.get((ltp, ltn), ()):
                            cr_b_f, cr_o_f = expr_has_tainted_cfg_region(
                                ritem, pre_env, pre_sh, sdk_set, prm_set
                            )
                            if cr_b_f:
                                mutated_field_cfg_region_local.setdefault(
                                    (ltp, ltn), set()
                                ).add(lfld_nm)
                            for oi_cf in cr_o_f:
                                if oi_cf >= 0:
                                    param_mutated_field_cfg_region.add(
                                        (oi_cf, ltp, ltn, lfld_nm)
                                    )
                        if lfld_nm in smithy_err_fields.get((ltp, ltn), ()):
                            ec_b_f, ec_o_f = expr_has_tainted_errcode(
                                ritem, pre_env, pre_sh, sdk_set, prm_set
                            )
                            if ec_b_f:
                                mutated_field_errcode_local.setdefault(
                                    (ltp, ltn), set()
                                ).add(lfld_nm)
                            for oi_ef in ec_o_f:
                                if oi_ef >= 0:
                                    param_mutated_field_errcode.add(
                                        (oi_ef, ltp, ltn, lfld_nm)
                                    )
                    if lfld_nm == "Region":
                        lb_u = lbase_toks
                        while lb_u and lb_u[0] == ("PUNCT", "*"):
                            lb_u = unwrap_outer_parens(strip_edge_semis(lb_u[1:]))
                        if len(lb_u) == 1 and lb_u[0][0] == "IDENT":
                            bvid_cr = pre_env.get(lb_u[0][1])
                            if bvid_cr:
                                if e_sdk:
                                    mark_cfg_region_taint_on_vid(bvid_cr)
                                if orig_m:
                                    if bvid_cr.startswith("pkg:"):
                                        _, pp_cr, pn_cr = bvid_cr.split(":", 2)
                                        for oi_cr in orig_m:
                                            if oi_cr >= 0:
                                                param_to_pkg_cfg_region_local.add(
                                                    (oi_cr, pp_cr, pn_cr)
                                                )
                                    for tv_cr in (
                                        {bvid_cr}
                                        | alias_peers.get(bvid_cr, set())
                                        | pointee_of.get(bvid_cr, set())
                                    ):
                                        if tv_cr in param_vid_to_idx:
                                            for oi_cr in orig_m:
                                                if oi_cr >= 0:
                                                    param_to_cfg_region_local.add(
                                                        (
                                                            param_vid_to_idx[tv_cr],
                                                            oi_cr,
                                                        )
                                                    )
                        elif (
                            len(lb_u) >= 3
                            and lb_u[-2] == ("PUNCT", ".")
                            and lb_u[-1][0] == "IDENT"
                            and (e_sdk or orig_m)
                        ):
                            hfld_cr = lb_u[-1][1]
                            for ht_cr in expand_receiver_types(
                                infer_expr_named_types(
                                    lb_u[:-2],
                                    cur_pkg,
                                    fctx,
                                    declared_types,
                                    var_known_types,
                                    func_return_types,
                                    pre_sh,
                                    type_body_map,
                                )
                            ):
                                if hfld_cr in aws_config_fields.get(ht_cr, ()):
                                    if e_sdk:
                                        mutated_field_cfg_region_local.setdefault(
                                            ht_cr, set()
                                        ).add(hfld_cr)
                                    for oi_cr in orig_m:
                                        if oi_cr >= 0:
                                            param_mutated_field_cfg_region.add(
                                                (oi_cr, ht_cr[0], ht_cr[1], hfld_cr)
                                            )
                    elif lfld_nm == "Code" and (e_sdk or orig_m):
                        lb_ec = lbase_toks
                        while lb_ec and lb_ec[0] == ("PUNCT", "*"):
                            lb_ec = unwrap_outer_parens(strip_edge_semis(lb_ec[1:]))
                        if len(lb_ec) == 1 and lb_ec[0][0] == "IDENT":
                            bvid_ec = pre_env.get(lb_ec[0][1])
                            if bvid_ec:
                                if e_sdk:
                                    mark_errcode_taint_on_vid(bvid_ec)
                                if orig_m:
                                    if bvid_ec.startswith("pkg:"):
                                        _, pp_ec, pn_ec = bvid_ec.split(":", 2)
                                        for oi_ec in orig_m:
                                            if oi_ec >= 0:
                                                param_to_pkg_errcode_local.add(
                                                    (oi_ec, pp_ec, pn_ec)
                                                )
                                    for tv_ec in (
                                        {bvid_ec}
                                        | alias_peers.get(bvid_ec, set())
                                        | pointee_of.get(bvid_ec, set())
                                    ):
                                        if tv_ec in param_vid_to_idx:
                                            for oi_ec in orig_m:
                                                if oi_ec >= 0:
                                                    param_to_errcode_local.add(
                                                        (
                                                            param_vid_to_idx[tv_ec],
                                                            oi_ec,
                                                        )
                                                    )
                        elif (
                            len(lb_ec) >= 3
                            and lb_ec[-2] == ("PUNCT", ".")
                            and lb_ec[-1][0] == "IDENT"
                        ):
                            hfld_ec = lb_ec[-1][1]
                            for ht_ec in expand_receiver_types(
                                infer_expr_named_types(
                                    lb_ec[:-2],
                                    cur_pkg,
                                    fctx,
                                    declared_types,
                                    var_known_types,
                                    func_return_types,
                                    pre_sh,
                                    type_body_map,
                                )
                            ):
                                if hfld_ec in smithy_err_fields.get(ht_ec, ()):
                                    if e_sdk:
                                        mutated_field_errcode_local.setdefault(
                                            ht_ec, set()
                                        ).add(hfld_ec)
                                    for oi_ec in orig_m:
                                        if oi_ec >= 0:
                                            param_mutated_field_errcode.add(
                                                (oi_ec, ht_ec[0], ht_ec[1], hfld_ec)
                                            )
                        else:
                            b_root_ec = extract_lhs_root_ident(lbase_toks)
                            if b_root_ec and b_root_ec in pre_env and e_sdk:
                                mark_errcode_taint_on_vid(pre_env[b_root_ec])
                elif ul_clean and ul_clean[0] == ("PUNCT", "*"):
                    if lhs_vid_pre:
                        cr_b_p, _ = expr_has_tainted_cfg_region(
                            ritem, pre_env, pre_sh, sdk_set, prm_set
                        )
                        if cr_b_p:
                            mark_cfg_region_taint_on_vid(lhs_vid_pre)
                        ec_b_p, _ = expr_has_tainted_errcode(
                            ritem, pre_env, pre_sh, sdk_set, prm_set
                        )
                        if ec_b_p:
                            mark_errcode_taint_on_vid(lhs_vid_pre)
                    if e_sdk or orig_m:
                        apply_special_ptr_write_from_expr(
                            ul_clean[1:], pre_env, pre_sh, e_sdk, orig_m
                        )

                if not (e_sdk or e_prm):
                    continue
                is_benign_priv_sdk_field_write = False
                if (
                    len(ul_clean) == 3
                    and ul_clean[0][0] == "IDENT"
                    and ul_clean[1] == ("PUNCT", ".")
                    and ul_clean[2][0] == "IDENT"
                    and ul_clean[2][1][:1].islower()
                ):
                    bf_nm = ul_clean[2][1]
                    bf_ts = {
                        bt_k
                        for bt_k in expand_receiver_types(
                            infer_expr_named_types(
                                [ul_clean[0]],
                                cur_pkg,
                                fctx,
                                declared_types,
                                var_known_types,
                                func_return_types,
                                pre_sh,
                                type_body_map,
                            )
                        )
                        if not bt_k[1].startswith("*")
                    }
                    if bf_ts and all(
                        bf_nm in aws_config_fields.get(bt_k, ()) for bt_k in bf_ts
                    ):
                        cr_bf_b, cr_bf_o = expr_has_tainted_cfg_region(
                            ritem, pre_env, pre_sh, sdk_set, prm_set
                        )
                        for oi_bf in cr_bf_o:
                            if oi_bf >= 0:
                                for bt_k in bf_ts:
                                    param_mutated_field_cfg_region.add(
                                        (oi_bf, bt_k[0], bt_k[1], bf_nm)
                                    )
                        if not cr_bf_b:
                            is_benign_priv_sdk_field_write = True
                    elif (
                        bf_ts
                        and all(
                            any(
                                of_n == bf_nm
                                and is_s3_named_sdk_type_toks(
                                    of_t,
                                    frozenset({"Client"}),
                                    bt_k[0],
                                    of_fc,
                                    pkg_all_declared,
                                )
                                for of_n, of_t, of_fc in struct_ordered_fields(bt_k)
                            )
                            for bt_k in bf_ts
                        )
                        and is_clean_s3_client_init_expr(
                            ritem, pre_env, pre_sh, sdk_set, prm_set
                        )
                    ):
                        is_benign_priv_sdk_field_write = True
                if is_benign_priv_sdk_field_write:
                    continue
                record_expr_type_field_taint(
                    litem,
                    pre_env,
                    pre_sh,
                    e_sdk_f=e_sdk,
                    param_origs_f=orig_m,
                )
                if lhs_vid_pre and e_sdk:
                    mark_s3_output_taint_on_vid(lhs_vid_pre)
                if lhs_vid_pre and len(ul_clean) > 1:
                    propagate_through_field_alias_vid(lhs_vid_pre, e_sdk, orig_m)
                is_direct_unexported_field_write = False
                if (
                    recv_vid_self
                    and recv_type
                    and len(litem) == 3
                    and litem[0][0] == "IDENT"
                    and cur_env.get(litem[0][1]) == recv_vid_self
                    and litem[1] == ("PUNCT", ".")
                    and litem[2][0] == "IDENT"
                    and litem[2][1][:1].isupper()
                    and e_sdk
                ):
                    mutates_ptr_sdk = True

                if litem[0] == ("PUNCT", "*"):
                    addr_in_lhs = extract_addr_targets(litem)
                    hit_target = False
                    for anm in addr_in_lhs:
                        avid = pre_env.get(anm)
                        if avid:
                            record_taint_on_vid(
                                avid,
                                e_sdk,
                                e_prm,
                                sdk_set,
                                prm_set,
                                propagate_aliases=True,
                            )
                            hit_target = True
                    root_nm = extract_lhs_root_ident(litem[1:])
                    pvid = pre_env.get(root_nm) if root_nm else None
                    if pvid:
                        record_taint_on_vid(
                            pvid,
                            e_sdk,
                            e_prm,
                            sdk_set,
                            prm_set,
                            propagate_aliases=True,
                        )
                        for pt_v in pointee_of.get(pvid, ()):
                            record_taint_on_vid(
                                pt_v,
                                e_sdk,
                                e_prm,
                                sdk_set,
                                prm_set,
                                propagate_aliases=True,
                            )
                        hit_target = True
                    if not hit_target and e_sdk:
                        leaks_sdk = True
                else:
                    if (
                        len(litem) == 3
                        and litem[0][0] == "IDENT"
                        and litem[1] == ("PUNCT", ".")
                        and litem[2][0] == "IDENT"
                        and litem[0][1] not in pre_env
                        and litem[0][1] not in pkg_all_declared.get(cur_pkg, ())
                    ):
                        tpkgs = fctx.repo_imports.get(litem[0][1], set())
                        if tpkgs:
                            for tpkg in tpkgs:
                                if e_sdk:
                                    mutated_pkg_sdk.add((tpkg, litem[2][1]))
                                if e_prm:
                                    param_pkg_vars.add((tpkg, litem[2][1]))
                            continue
                    root_nm = extract_lhs_root_ident(litem)
                    rvid = pre_env.get(root_nm) if root_nm else None
                    if rvid:
                        record_taint_on_vid(
                            rvid,
                            e_sdk,
                            e_prm,
                            sdk_set,
                            prm_set,
                            propagate_aliases=True,
                            suppress_mutable_param_escape=bool(
                                recv_vid_self
                                and rvid == recv_vid_self
                                and is_direct_unexported_field_write
                            ),
                        )
                    elif e_sdk:
                        leaks_sdk = True
            return short_vids

        def eval_return_exprs(
            ret_exprs: list[list[tuple[str, str]]],
            cur_env: dict[str, str],
            eval_sdk: set[str],
            eval_prm: set[str],
        ) -> None:
            nonlocal leaks_sdk, passes_param, leaks_any_ret, passes_any_ret, returns_tainted_cfg_region, returns_tainted_errcode
            cur_sh, _ = build_shadow_maps(cur_env)
            for rex_sp in ret_exprs:
                cr_rb, cr_ro = expr_has_tainted_cfg_region(
                    rex_sp, cur_env, cur_sh, eval_sdk, eval_prm
                )
                if cr_rb:
                    returns_tainted_cfg_region = True
                param_to_ret_cfg_region.update(i for i in cr_ro if i >= 0)
                ec_rb, ec_ro = expr_has_tainted_errcode(
                    rex_sp, cur_env, cur_sh, eval_sdk, eval_prm
                )
                if ec_rb:
                    returns_tainted_errcode = True
                param_to_ret_errcode.update(i for i in ec_ro if i >= 0)
                cr_rvs, _, ec_rvs, _, _ = collect_special_ptr_targets_in_expr(
                    rex_sp, cur_env, cur_sh
                )
                for cv_r in cr_rvs:
                    for tv_r in {cv_r} | alias_peers.get(cv_r, set()) | pointee_of.get(
                        cv_r, set()
                    ):
                        if tv_r in param_vid_to_idx:
                            returns_param_cfg_region_ptr.add(param_vid_to_idx[tv_r])
                        elif recv_vid_self and tv_r == recv_vid_self:
                            returns_param_cfg_region_ptr.add(-1)
                for ev_r in ec_rvs:
                    for tv_r in {ev_r} | alias_peers.get(ev_r, set()) | pointee_of.get(
                        ev_r, set()
                    ):
                        if tv_r in param_vid_to_idx:
                            returns_param_errcode_ptr.add(param_vid_to_idx[tv_r])
                        elif recv_vid_self and tv_r == recv_vid_self:
                            returns_param_errcode_ptr.add(-1)
            if not ret_exprs:
                for rvid_sp, _ in named_res_vids:
                    if vid_has_tainted_cfg_region(rvid_sp):
                        returns_tainted_cfg_region = True
                    if vid_has_tainted_errcode(rvid_sp):
                        returns_tainted_errcode = True
            for idx_rx, rex_ft in enumerate(ret_exprs):
                for r_nm_ret in extract_call_chain_storage_roots(rex_ft):
                    r_vid_ret = cur_env.get(r_nm_ret)
                    if r_vid_ret:
                        for vc_cand in {r_vid_ret} | pointee_of.get(r_vid_ret, set()):
                            if vc_cand in var_closures and vc_cand not in active_closure_vids:
                                active_closure_vids.add(vc_cand)
                                try:
                                    for csig_r, cbody_r, cenv_r, ckey_r in list(
                                        var_closures[vc_cand]
                                    ):
                                        eval_closure_expr(
                                            csig_r,
                                            cbody_r,
                                            cenv_r,
                                            ckey_r,
                                            eval_sdk,
                                            eval_prm,
                                        )
                                finally:
                                    active_closure_vids.discard(vc_cand)
                for tpkg_x, trecv_x, tfn_x, brv_x in extract_func_targets_in_expr(
                    rex_ft,
                    cur_env,
                    cur_sh,
                    c_prefix=f"{scope_prefix}.retft@{idx_rx}",
                    closure_env=cur_env,
                ):
                    if tpkg_x == "#param":
                        returned_func_targets.add(("#ret_param", None, tfn_x, None))
                    elif tpkg_x == "#cap_param":
                        returned_func_targets.add(
                            ("#ret_cap_param", None, tfn_x, None)
                        )
                    elif tpkg_x not in ("#ret_param", "#ret_cap_param"):
                        returned_func_targets.add(
                            (
                                tpkg_x,
                                trecv_x,
                                tfn_x,
                                brv_x
                                if (
                                    brv_x
                                    and (
                                        brv_x.startswith("pkg:")
                                        or brv_x.startswith("#mut_param:")
                                    )
                                )
                                else None,
                            )
                        )
            if not ret_exprs:
                for rvid, rtype in named_res_vids:
                    es_r, ep_r = eval_named_result_vid(rvid, eval_sdk, eval_prm)
                    if es_r:
                        leaks_any_ret = True
                    if ep_r:
                        passes_any_ret = True
                    if type_can_carry_text_or_sdk(
                        rtype,
                        cur_pkg,
                        fctx,
                        iface_or_err_types,
                        type_body_map,
                        include_private_fields=True,
                        bound_type_params=bound_tp,
                        types_with_exported_getter=types_with_exported_getter,
                        local_types=local_types,
                    ):
                        if es_r:
                            leaks_sdk = True
                        if ep_r:
                            passes_param = True
            elif len(ret_exprs) == 1 and len(result_slots) > 1:
                es, ep = eval_expr(ret_exprs[0], cur_env, eval_sdk, eval_prm)
                leaks_any_ret = leaks_any_ret or es
                passes_any_ret = passes_any_ret or ep
                if any(
                    type_can_carry_text_or_sdk(
                        rt,
                        cur_pkg,
                        fctx,
                        iface_or_err_types,
                        type_body_map,
                        include_private_fields=True,
                        bound_type_params=bound_tp,
                        types_with_exported_getter=types_with_exported_getter,
                        local_types=local_types,
                    )
                    for _, rt in result_slots
                ):
                    leaks_sdk = leaks_sdk or es
                    passes_param = passes_param or ep
            else:
                pre_ret_sdk = set(eval_sdk)
                pre_ret_prm = set(eval_prm)
                r_pairs = [
                    eval_expr(rex, cur_env, eval_sdk, eval_prm) for rex in ret_exprs
                ]
                if eval_sdk != pre_ret_sdk or eval_prm != pre_ret_prm:
                    post_snap_sdk = set(eval_sdk)
                    post_snap_prm = set(eval_prm)
                    r_pairs2 = [
                        eval_expr(rex, cur_env, set(post_snap_sdk), set(post_snap_prm))
                        for rex in ret_exprs
                    ]
                    r_pairs = [
                        (a[0] or b[0], a[1] or b[1]) for a, b in zip(r_pairs, r_pairs2)
                    ]
                for s_idx, (es, ep) in enumerate(r_pairs):
                    if s_idx < len(result_slots):
                        leaks_any_ret = leaks_any_ret or es
                        passes_any_ret = passes_any_ret or ep
                        if type_can_carry_text_or_sdk(
                            result_slots[s_idx][1],
                            cur_pkg,
                            fctx,
                            iface_or_err_types,
                            type_body_map,
                            include_private_fields=True,
                            bound_type_params=bound_tp,
                            types_with_exported_getter=types_with_exported_getter,
                            local_types=local_types,
                        ):
                            leaks_sdk = leaks_sdk or es
                            passes_param = passes_param or ep

        def state_convergence_sig(
            s_sdk: set[str], s_prm: set[str]
        ) -> tuple[object, ...]:
            return (
                frozenset(s_sdk),
                frozenset(s_prm),
                frozenset(mutated_pkg_sdk),
                leaks_sdk,
                passes_param,
                leaks_any_ret,
                passes_any_ret,
                mutates_ptr_sdk,
                calls_param_cb_sdk,
                panics_sdk,
                tuple(sorted((k, len(v)) for k, v in var_closures.items())),
                tuple(sorted((k, len(v)) for k, v in var_func_targets.items())),
                tuple(sorted((k, len(v)) for k, v in pointee_of.items())),
                tuple(sorted((k, len(v)) for k, v in alias_peers.items())),
                tuple(sorted((k, len(v)) for k, v in param_origins.items())),
                tuple(sorted((k, len(v)) for k, v in vid_field_targets.items())),
                frozenset(tainted_cfg_region_vids),
                frozenset(tainted_errcode_vids),
                frozenset(tainted_s3_output_vids),
                frozenset(mutated_type_fields),
                frozenset(param_mutated_type_fields),
            )

        def walk_stmts(
            toks_slice: list[tuple[str, str]],
            cur_env: dict[str, str],
            base_pos: int,
            scope_key: str,
            sdk_set: set[str],
            prm_set: set[str],
            in_immediate_closure: bool = False,
        ) -> str:
            idx_w = 0
            nw = len(toks_slice)
            while idx_w < nw:
                if toks_slice[idx_w] == ("PUNCT", ";"):
                    idx_w += 1
                    continue
                if (
                    idx_w + 1 < nw
                    and toks_slice[idx_w][0] == "IDENT"
                    and toks_slice[idx_w][1] not in ("default",)
                    and toks_slice[idx_w + 1] == ("PUNCT", ":")
                ):
                    idx_w += 2
                    continue
                cur = toks_slice[idx_w]
                abs_pos = base_pos + idx_w

                if cur == ("IDENT", "type") and idx_w + 1 < nw:
                    if toks_slice[idx_w + 1] == ("PUNCT", "("):
                        cp = find_matching_delim(toks_slice, idx_w + 1, "(", ")")
                        inner_t = toks_slice[idx_w + 2 : cp]
                        ti = 0
                        while ti < len(inner_t):
                            if inner_t[ti] == ("PUNCT", ";"):
                                ti += 1
                                continue
                            ts_toks, ti = consume_until_top_semi(inner_t, ti, False)
                            if ts_toks:
                                apply_type_spec_local(ts_toks)
                        idx_w = cp + 1
                        continue
                    ts_toks, idx_w = consume_until_top_semi(toks_slice, idx_w + 1)
                    apply_type_spec_local(ts_toks)
                    continue

                if cur in (("IDENT", "var"), ("IDENT", "const")) and idx_w + 1 < nw:
                    is_c = cur[1] == "const"
                    if toks_slice[idx_w + 1] == ("PUNCT", "("):
                        cp = find_matching_delim(toks_slice, idx_w + 1, "(", ")")
                        inner_v = toks_slice[idx_w + 2 : cp]
                        vi = 0
                        prev_c: tuple[list[tuple[str, str]], list[tuple[str, str]]] = (
                            [],
                            [],
                        )
                        while vi < len(inner_v):
                            if inner_v[vi] == ("PUNCT", ";"):
                                vi += 1
                                continue
                            sp_toks, vi = consume_until_top_semi(inner_v, vi, False)
                            if sp_toks:
                                prev_c = apply_var_spec_local(
                                    sp_toks,
                                    is_c,
                                    prev_c,
                                    cur_env,
                                    scope_key,
                                    sdk_set,
                                    prm_set,
                                )
                        idx_w = cp + 1
                        continue
                    sp_toks, idx_w = consume_until_top_semi(toks_slice, idx_w + 1)
                    apply_var_spec_local(
                        sp_toks,
                        is_c,
                        ([], []),
                        cur_env,
                        scope_key,
                        sdk_set,
                        prm_set,
                    )
                    continue

                if cur == ("IDENT", "if"):
                    ob = find_stmt_body_brace(toks_slice, idx_w + 1)
                    if ob != -1:
                        cb = find_matching_brace(toks_slice, ob)
                        hdr = toks_slice[idx_w + 1 : ob]
                        if_key = f"{scope_key}.if@{abs_pos}"
                        h_env = dict(cur_env)
                        h_sdk = set(sdk_set)
                        h_prm = set(prm_set)
                        hdr_parts = split_top_level(hdr, ("PUNCT", ";"))
                        if len(hdr_parts) >= 2:
                            apply_simple_stmt(
                                hdr_parts[0],
                                h_env,
                                if_key,
                                abs_pos,
                                h_sdk,
                                h_prm,
                            )
                        _, _ = eval_expr(hdr_parts[-1], h_env, h_sdk, h_prm)
                        sdk_set.update(h_sdk)
                        prm_set.update(h_prm)

                        t_sdk = set(h_sdk)
                        t_prm = set(h_prm)
                        t_st = walk_stmts(
                            toks_slice[ob + 1 : cb],
                            dict(h_env),
                            base_pos + ob + 1,
                            f"{if_key}.t",
                            t_sdk,
                            t_prm,
                            in_immediate_closure,
                        )
                        next_w = cb + 1
                        e_st = "normal"
                        e_sdk = set(h_sdk)
                        e_prm = set(h_prm)
                        if next_w < nw and toks_slice[next_w] == ("IDENT", "else"):
                            next_w += 1
                            if next_w < nw and toks_slice[next_w] == ("PUNCT", "{"):
                                ecb = find_matching_brace(toks_slice, next_w)
                                e_st = walk_stmts(
                                    toks_slice[next_w + 1 : ecb],
                                    dict(h_env),
                                    base_pos + next_w + 1,
                                    f"{if_key}.e",
                                    e_sdk,
                                    e_prm,
                                    in_immediate_closure,
                                )
                                next_w = ecb + 1
                            elif next_w < nw and toks_slice[next_w] == ("IDENT", "if"):
                                sub_end = next_w
                                while sub_end < nw:
                                    sob = find_stmt_body_brace(toks_slice, sub_end + 1)
                                    if sob == -1:
                                        break
                                    scb = find_matching_brace(toks_slice, sob)
                                    sub_end = scb + 1
                                    if (
                                        sub_end < nw
                                        and toks_slice[sub_end] == ("IDENT", "else")
                                    ):
                                        sub_end += 1
                                        if (
                                            sub_end < nw
                                            and toks_slice[sub_end] == ("PUNCT", "{")
                                        ):
                                            sub_end = (
                                                find_matching_brace(toks_slice, sub_end)
                                                + 1
                                            )
                                            break
                                        continue
                                    break
                                e_st = walk_stmts(
                                    toks_slice[next_w:sub_end],
                                    dict(h_env),
                                    base_pos + next_w,
                                    f"{if_key}.ei",
                                    e_sdk,
                                    e_prm,
                                    in_immediate_closure,
                                )
                                next_w = sub_end
                        if t_st != "return":
                            sdk_set.update(t_sdk)
                            prm_set.update(t_prm)
                        if e_st != "return":
                            sdk_set.update(e_sdk)
                            prm_set.update(e_prm)
                        idx_w = next_w
                        if t_st == "return" and e_st == "return" and not has_goto:
                            return "return"
                        continue

                if cur == ("IDENT", "for"):
                    ob = find_stmt_body_brace(toks_slice, idx_w + 1)
                    if ob != -1:
                        cb = find_matching_brace(toks_slice, ob)
                        hdr = toks_slice[idx_w + 1 : ob]
                        for_key = f"{scope_key}.for@{abs_pos}"
                        body_for_key = f"{for_key}.b"
                        l_env = dict(cur_env)
                        l_sdk = set(sdk_set)
                        l_prm = set(prm_set)
                        hdr_parts = split_top_level(hdr, ("PUNCT", ";"))
                        range_rhs: list[tuple[str, str]] = []
                        range_yield_toks: list[tuple[str, str]] = []
                        if len(hdr_parts) == 1 and hdr_parts[0]:
                            hp0 = strip_edge_semis(hdr_parts[0])
                            r_kw_idx = -1
                            r_br = r_pr = r_bk = 0
                            for r_i, r_tk in enumerate(hp0):
                                if r_br == 0 and r_pr == 0 and r_bk == 0 and r_tk == ("IDENT", "range"):
                                    r_kw_idx = r_i
                                    break
                                if r_tk == ("PUNCT", "{"):
                                    r_br += 1
                                elif r_tk == ("PUNCT", "}"):
                                    r_br = max(0, r_br - 1)
                                elif r_tk == ("PUNCT", "("):
                                    r_pr += 1
                                elif r_tk == ("PUNCT", ")"):
                                    r_pr = max(0, r_pr - 1)
                                elif r_tk == ("PUNCT", "["):
                                    r_bk += 1
                                elif r_tk == ("PUNCT", "]"):
                                    r_bk = max(0, r_bk - 1)
                            if r_kw_idx >= 0:
                                range_rhs = strip_edge_semis(hp0[r_kw_idx + 1 :])
                                r_lhs_part = strip_edge_semis(hp0[:r_kw_idx])
                                if r_lhs_part and r_lhs_part[-1] in (
                                    ("PUNCT", ":="),
                                    ("PUNCT", "="),
                                ):
                                    r_lhs_part = strip_edge_semis(r_lhs_part[:-1])
                                r_lhs_items = (
                                    [
                                        strip_edge_semis(x)
                                        for x in split_top_level(r_lhs_part, ("PUNCT", ","))
                                        if strip_edge_semis(x)
                                    ]
                                    if r_lhs_part
                                    else []
                                )
                                if not r_lhs_items:
                                    range_yield_toks = [
                                        ("IDENT", "func"),
                                        ("PUNCT", "("),
                                        ("IDENT", "_ry0"),
                                        ("PUNCT", "..."),
                                        ("IDENT", "any"),
                                        ("PUNCT", ")"),
                                        ("IDENT", "bool"),
                                        ("PUNCT", "{"),
                                        ("IDENT", "return"),
                                        ("IDENT", "true"),
                                        ("PUNCT", "}"),
                                    ]
                                else:
                                    y_params: list[tuple[str, str]] = []
                                    y_stmts: list[tuple[str, str]] = []
                                    for yl_i, yl_it in enumerate(r_lhs_items[:2]):
                                        if yl_i > 0:
                                            y_params.append(("PUNCT", ","))
                                        ynm = f"_ry{yl_i}"
                                        y_params.extend([("IDENT", ynm), ("IDENT", "any")])
                                        if yl_it != [("IDENT", "_")]:
                                            y_stmts.extend(
                                                [*yl_it, ("PUNCT", "="), ("IDENT", ynm), ("PUNCT", ";")]
                                            )
                                    range_yield_toks = [
                                        ("IDENT", "func"),
                                        ("PUNCT", "("),
                                        *y_params,
                                        ("PUNCT", ")"),
                                        ("IDENT", "bool"),
                                        ("PUNCT", "{"),
                                        *y_stmts,
                                        ("IDENT", "return"),
                                        ("IDENT", "true"),
                                        ("PUNCT", "}"),
                                    ]
                        if hdr_parts:
                            apply_simple_stmt(
                                hdr_parts[0],
                                l_env,
                                for_key,
                                abs_pos,
                                l_sdk,
                                l_prm,
                            )
                        while True:
                            snap = state_convergence_sig(l_sdk, l_prm)
                            if len(hdr_parts) == 1 and hdr_parts[0]:
                                apply_simple_stmt(
                                    hdr_parts[0],
                                    l_env,
                                    for_key,
                                    abs_pos,
                                    l_sdk,
                                    l_prm,
                                )
                                if range_rhs and range_yield_toks:
                                    apply_call_side_effects(
                                        range_rhs,
                                        [range_yield_toks],
                                        l_env,
                                        l_sdk,
                                        l_prm,
                                    )
                                    unw_rr = unwrap_outer_parens(range_rhs)
                                    if (
                                        unw_rr
                                        and unw_rr[0] == ("IDENT", "func")
                                        and unw_rr[-1] == ("PUNCT", "}")
                                    ):
                                        ft_rr, cb_rr = consume_one_type(unw_rr, 0)
                                        if (
                                            cb_rr < len(unw_rr)
                                            and unw_rr[cb_rr] == ("PUNCT", "{")
                                            and find_matching_brace(unw_rr, cb_rr)
                                            == len(unw_rr) - 1
                                        ):
                                            exec_closure_in_caller(
                                                ft_rr,
                                                unw_rr[cb_rr + 1 : -1],
                                                dict(l_env),
                                                [range_yield_toks],
                                                l_env,
                                                f"{for_key}.riter",
                                                l_sdk,
                                                l_prm,
                                            )
                            elif len(hdr_parts) >= 2 and hdr_parts[1]:
                                _, _ = eval_expr(hdr_parts[1], l_env, l_sdk, l_prm)
                            walk_stmts(
                                toks_slice[ob + 1 : cb],
                                dict(l_env),
                                base_pos + ob + 1,
                                body_for_key,
                                l_sdk,
                                l_prm,
                                in_immediate_closure,
                            )
                            if len(hdr_parts) >= 3:
                                apply_simple_stmt(
                                    hdr_parts[2],
                                    l_env,
                                    for_key,
                                    abs_pos,
                                    l_sdk,
                                    l_prm,
                                )
                            if state_convergence_sig(l_sdk, l_prm) == snap:
                                break
                        sdk_set.update(l_sdk)
                        prm_set.update(l_prm)
                        idx_w = cb + 1
                        continue

                if cur in (("IDENT", "switch"), ("IDENT", "select")):
                    ob = find_stmt_body_brace(toks_slice, idx_w + 1)
                    if ob != -1:
                        cb = find_matching_brace(toks_slice, ob)
                        hdr = toks_slice[idx_w + 1 : ob]
                        sw_key = f"{scope_key}.sw@{abs_pos}"
                        s_env = dict(cur_env)
                        s_sdk = set(sdk_set)
                        s_prm = set(prm_set)
                        hdr_short: set[str] = set()
                        if cur == ("IDENT", "switch"):
                            hdr_parts = split_top_level(hdr, ("PUNCT", ";"))
                            if len(hdr_parts) >= 2:
                                hdr_short |= apply_simple_stmt(
                                    hdr_parts[0],
                                    s_env,
                                    sw_key,
                                    abs_pos,
                                    s_sdk,
                                    s_prm,
                                )
                                tag_part = strip_edge_semis(hdr_parts[1])
                            else:
                                tag_part = strip_edge_semis(
                                    hdr_parts[0] if hdr_parts else []
                                )
                            if tag_part:
                                if ("PUNCT", ":=") in tag_part or (
                                    "PUNCT",
                                    "=",
                                ) in tag_part:
                                    hdr_short |= apply_simple_stmt(
                                        tag_part,
                                        s_env,
                                        sw_key,
                                        abs_pos,
                                        s_sdk,
                                        s_prm,
                                    )
                                else:
                                    _, _ = eval_expr(tag_part, s_env, s_sdk, s_prm)
                            sdk_set.update(s_sdk)
                            prm_set.update(s_prm)

                        inner_sw = toks_slice[ob + 1 : cb]
                        clauses: list[
                            tuple[int, list[tuple[str, str]], list[tuple[str, str]]]
                        ] = []
                        cur_hdr: list[tuple[str, str]] = []
                        cur_cl: list[tuple[str, str]] = []
                        cur_cpos = 0
                        have_clause = False
                        k = 0
                        br = pr = bk = 0
                        while k < len(inner_sw):
                            tk = inner_sw[k]
                            if (
                                br == 0
                                and pr == 0
                                and bk == 0
                                and tk in (("IDENT", "case"), ("IDENT", "default"))
                            ):
                                if have_clause:
                                    clauses.append((cur_cpos, cur_hdr, cur_cl))
                                cur_hdr = []
                                cur_cl = []
                                cur_cpos = k
                                have_clause = True
                                k += 1
                                hdr_start = k
                                while k < len(inner_sw):
                                    ctk = inner_sw[k]
                                    if ctk == ("PUNCT", "{"):
                                        br += 1
                                    elif ctk == ("PUNCT", "}"):
                                        br = max(0, br - 1)
                                    elif ctk == ("PUNCT", "("):
                                        pr += 1
                                    elif ctk == ("PUNCT", ")"):
                                        pr = max(0, pr - 1)
                                    elif ctk == ("PUNCT", "["):
                                        bk += 1
                                    elif ctk == ("PUNCT", "]"):
                                        bk = max(0, bk - 1)
                                    elif (
                                        br == 0
                                        and pr == 0
                                        and bk == 0
                                        and ctk == ("PUNCT", ":")
                                    ):
                                        cur_hdr = strip_edge_semis(
                                            inner_sw[hdr_start:k]
                                        )
                                        k += 1
                                        break
                                    k += 1
                                continue
                            if tk == ("PUNCT", "{"):
                                br += 1
                            elif tk == ("PUNCT", "}"):
                                br = max(0, br - 1)
                            elif tk == ("PUNCT", "("):
                                pr += 1
                            elif tk == ("PUNCT", ")"):
                                pr = max(0, pr - 1)
                            elif tk == ("PUNCT", "["):
                                bk += 1
                            elif tk == ("PUNCT", "]"):
                                bk = max(0, bk - 1)
                            cur_cl.append(tk)
                            k += 1
                        if have_clause:
                            clauses.append((cur_cpos, cur_hdr, cur_cl))
                        is_type_sw = cur == ("IDENT", "switch") and (
                            "IDENT",
                            "type",
                        ) in hdr
                        if cur == ("IDENT", "select"):
                            for cpos_p, cl_hdr_p, _ in clauses:
                                if cl_hdr_p:
                                    apply_simple_stmt(
                                        cl_hdr_p,
                                        dict(s_env),
                                        f"{sw_key}.pre@{cpos_p}",
                                        base_pos + ob + 1 + cpos_p,
                                        s_sdk,
                                        s_prm,
                                    )
                            sdk_set.update(s_sdk)
                            prm_set.update(s_prm)
                        unmatched_sdk = set(s_sdk)
                        unmatched_prm = set(s_prm)
                        case_post_states: dict[int, tuple[set[str], set[str]]] = {}
                        if cur == ("IDENT", "switch") and not is_type_sw:
                            for idx_cl, (_, cl_hdr_pre, _) in enumerate(clauses):
                                if cl_hdr_pre:
                                    pre_c_env = dict(s_env)
                                    for cexpr in split_top_level(
                                        cl_hdr_pre, ("PUNCT", ",")
                                    ):
                                        _, _ = eval_expr(
                                            cexpr,
                                            pre_c_env,
                                            unmatched_sdk,
                                            unmatched_prm,
                                        )
                                    case_post_states[idx_cl] = (
                                        set(unmatched_sdk),
                                        set(unmatched_prm),
                                    )
                            sdk_set.update(unmatched_sdk)
                            prm_set.update(unmatched_prm)
                        final_unmatched_sdk = set(unmatched_sdk)
                        final_unmatched_prm = set(unmatched_prm)
                        ft_sdk: set[str] | None = None
                        ft_prm: set[str] | None = None
                        for idx_cl, (cpos, cl_hdr, cl_body) in enumerate(clauses):
                            cl_key = f"{sw_key}.c@{cpos}"
                            c_env = dict(s_env)
                            if (
                                cur == ("IDENT", "switch")
                                and not is_type_sw
                                and cl_hdr
                            ):
                                base_cl_sdk, base_cl_prm = case_post_states[idx_cl]
                            else:
                                base_cl_sdk = final_unmatched_sdk
                                base_cl_prm = final_unmatched_prm
                            c_sdk = set(base_cl_sdk) | (ft_sdk or set())
                            c_prm = set(base_cl_prm) | (ft_prm or set())
                            ft_sdk = None
                            ft_prm = None
                            if cur == ("IDENT", "select") and cl_hdr:
                                apply_simple_stmt(
                                    cl_hdr,
                                    c_env,
                                    cl_key,
                                    base_pos + ob + 1 + cpos,
                                    c_sdk,
                                    c_prm,
                                )
                            elif is_type_sw and cl_hdr:
                                ctypes = [
                                    strip_edge_semis(cx)
                                    for cx in split_top_level(cl_hdr, ("PUNCT", ","))
                                    if strip_edge_semis(cx)
                                ]
                                if any(
                                    type_tokens_expose_sdk(
                                        ct_item,
                                        fctx,
                                        cur_pkg,
                                        leaky_types,
                                        pkg_all_declared,
                                        bound_tp,
                                        local_leaky_types,
                                    )
                                    for ct_item in ctypes
                                ):
                                    c_sdk.update(hdr_short)
                                if len(ctypes) == 1 and is_smithy_api_error_type_toks(
                                    ctypes[0], cur_pkg, fctx, pkg_all_declared
                                ):
                                    smithy_err_vids.update(hdr_short)
                            c_st = walk_stmts(
                                cl_body,
                                c_env,
                                base_pos + ob + 1 + cpos,
                                cl_key,
                                c_sdk,
                                c_prm,
                                in_immediate_closure,
                            )
                            if c_st == "fallthrough":
                                ft_sdk = set(c_sdk)
                                ft_prm = set(c_prm)
                            elif c_st != "return":
                                sdk_set.update(c_sdk)
                                prm_set.update(c_prm)
                        if ft_sdk is not None:
                            sdk_set.update(ft_sdk)
                        if ft_prm is not None:
                            prm_set.update(ft_prm)
                        idx_w = cb + 1
                        continue

                if cur == ("PUNCT", "{"):
                    cb = find_matching_brace(toks_slice, idx_w)
                    blk_key = f"{scope_key}.b@{abs_pos}"
                    b_sdk = set(sdk_set)
                    b_prm = set(prm_set)
                    b_st = walk_stmts(
                        toks_slice[idx_w + 1 : cb],
                        dict(cur_env),
                        abs_pos + 1,
                        blk_key,
                        b_sdk,
                        b_prm,
                        in_immediate_closure,
                    )
                    if b_st != "return":
                        sdk_set.update(b_sdk)
                        prm_set.update(b_prm)
                    idx_w = cb + 1
                    if b_st != "normal" and not has_goto:
                        return b_st
                    continue

                if cur in (
                    ("IDENT", "break"),
                    ("IDENT", "continue"),
                    ("IDENT", "fallthrough"),
                ):
                    _, idx_w = consume_until_top_semi(toks_slice, idx_w + 1)
                    if not has_goto:
                        return cur[1]
                    continue

                if cur == ("IDENT", "return"):
                    ret_toks, idx_w = consume_until_top_semi(toks_slice, idx_w + 1)
                    if in_immediate_closure:
                        for rx in split_top_level(ret_toks, ("PUNCT", ",")):
                            _, _ = eval_expr(rx, cur_env, sdk_set, prm_set)
                        if not has_goto:
                            return "return"
                        continue
                    ret_exprs = [
                        strip_edge_semis(x)
                        for x in split_top_level(ret_toks, ("PUNCT", ","))
                        if strip_edge_semis(x)
                    ]
                    pre_d_sig = state_convergence_sig(sdk_set, prm_set)
                    eval_return_exprs(ret_exprs, cur_env, sdk_set, prm_set)
                    post_d_sdk, post_d_prm = run_active_defers_at_exit(sdk_set, prm_set)
                    if state_convergence_sig(post_d_sdk, post_d_prm) != pre_d_sig:
                        eval_return_exprs(
                            ret_exprs, cur_env, set(post_d_sdk), set(post_d_prm)
                        )
                    if not has_goto:
                        return "return"
                    continue

                stmt_toks, idx_w = consume_until_top_semi(toks_slice, idx_w)
                apply_simple_stmt(
                    stmt_toks, cur_env, scope_key, abs_pos, sdk_set, prm_set
                )
            return "normal"

        run_sdk = set(init_sdk)
        run_prm = set(init_prm)
        run_env = dict(base_env)
        if has_goto:
            while True:
                active_defers.clear()
                snap_g = state_convergence_sig(run_sdk, run_prm)
                walk_stmts(body_toks, run_env, 0, scope_prefix, run_sdk, run_prm)
                run_active_defers_at_exit(run_sdk, run_prm)
                if state_convergence_sig(run_sdk, run_prm) == snap_g:
                    break
        else:
            walk_stmts(body_toks, run_env, 0, scope_prefix, run_sdk, run_prm)
            run_active_defers_at_exit(run_sdk, run_prm)

        mutated_outer_params: set[int] = set()
        if outer_mut_param_map:
            for ovid_m, oidx_m in outer_mut_param_map.items():
                cand_o = (
                    {ovid_m}
                    | alias_peers.get(ovid_m, set())
                    | pointee_of.get(ovid_m, set())
                )
                if any(param_origins.get(co) for co in cand_o):
                    mutated_outer_params.add(oidx_m)

        if closure_cap_out is not None:
            param_to_mut_param_local: set[tuple[int, int]] = set()
            for pv_mp, dst_mp in param_vid_to_idx.items():
                if pv_mp in mutable_param_vids:
                    for co_mp in (
                        {pv_mp}
                        | alias_peers.get(pv_mp, set())
                        | pointee_of.get(pv_mp, set())
                    ):
                        for src_mp in param_origins.get(co_mp, ()):
                            if src_mp >= 0 and src_mp != dst_mp:
                                param_to_mut_param_local.add((dst_mp, src_mp))
            if recv_vid_self and recv_vid_self in mutable_param_vids:
                for co_mr in (
                    {recv_vid_self}
                    | alias_peers.get(recv_vid_self, set())
                    | pointee_of.get(recv_vid_self, set())
                ):
                    for src_mr in param_origins.get(co_mr, ()):
                        if src_mr >= 0:
                            param_to_mut_param_local.add((-1, src_mr))
            closure_cap_out["invoked_cap_params"] = set(invoked_cap_param_calls)
            closure_cap_out["cap_param_to_pkg_cb"] = set(cap_param_to_pkg_cb)
            closure_cap_out["pkg_cap_closures"] = set(pkg_cap_closures)
            closure_cap_out["param_cap_closures"] = set(param_cap_closures)
            closure_cap_out["called_fkeys"] = set(called_fkeys)
            closure_cap_out["mutated_type_fields"] = set(mutated_type_fields)
            closure_cap_out["anon_mutated_val_members"] = set(anon_mutated_val_members)
            closure_cap_out["param_mutated_type_fields"] = set(
                param_mutated_type_fields
            )
            closure_cap_out["param_to_mut_param"] = param_to_mut_param_local
            closure_cap_out["mutated_pkg_cfg_region"] = set(
                mutated_pkg_cfg_region_local
            )
            closure_cap_out["mutated_field_cfg_region"] = {
                k: set(v) for k, v in mutated_field_cfg_region_local.items()
            }
            closure_cap_out["param_mutated_field_cfg_region"] = set(
                param_mutated_field_cfg_region
            )
            closure_cap_out["param_to_pkg_cfg_region"] = set(
                param_to_pkg_cfg_region_local
            )
            closure_cap_out["reads_param_cfg_region"] = set(reads_param_cfg_region)
            closure_cap_out["taints_param_cfg_region"] = set(taints_param_cfg_region)
            closure_cap_out["param_to_cfg_region"] = set(param_to_cfg_region_local)
            closure_cap_out["returns_tainted_cfg_region"] = returns_tainted_cfg_region
            closure_cap_out["param_to_ret_cfg_region"] = set(param_to_ret_cfg_region)
            closure_cap_out["mutated_pkg_errcode"] = set(mutated_pkg_errcode_local)
            closure_cap_out["mutated_field_errcode"] = {
                k: set(v) for k, v in mutated_field_errcode_local.items()
            }
            closure_cap_out["param_mutated_field_errcode"] = set(
                param_mutated_field_errcode
            )
            closure_cap_out["param_to_pkg_errcode"] = set(param_to_pkg_errcode_local)
            closure_cap_out["reads_param_errcode"] = set(reads_param_errcode)
            closure_cap_out["taints_param_errcode"] = set(taints_param_errcode)
            closure_cap_out["param_to_errcode"] = set(param_to_errcode_local)
            closure_cap_out["returns_tainted_errcode"] = returns_tainted_errcode
            closure_cap_out["param_to_ret_errcode"] = set(param_to_ret_errcode)
            closure_cap_out["returns_param_cfg_region_ptr"] = set(
                returns_param_cfg_region_ptr
            )
            closure_cap_out["returns_param_errcode_ptr"] = set(
                returns_param_errcode_ptr
            )
            any_callee_mut = (
                bool(
                    recv_vid_self
                    and recv_vid_self in run_sdk
                    and recv_vid_self not in init_sdk
                )
                or any(
                    pv_m in run_sdk and pv_m not in init_sdk for pv_m in param_vid_to_idx
                )
                or any(pv_m in s3_output_vids and pv_m in tainted_s3_output_vids for pv_m in param_vid_to_idx)
            )
            closure_cap_out["callee_mut_sdk"] = any_callee_mut
            mut_ovids: set[str] = set()
            if outer_env_init:
                for ov in set(outer_env_init.values()):
                    if ov.startswith(("loc:", "res:")):
                        cand_ov = (
                            {ov}
                            | alias_peers.get(ov, set())
                            | pointee_of.get(ov, set())
                        )
                        if any(param_origins.get(co) for co in cand_ov):
                            mut_ovids.add(ov)
                        if any(co in run_sdk and co not in init_sdk for co in cand_ov):
                            mut_ovids.add(ov)
                            mutates_ptr_sdk = True
            closure_cap_out["mutated_outer_vids"] = mut_ovids

        return (
            leaks_sdk,
            passes_param,
            leaks_any_ret,
            passes_any_ret or calls_param_cb_prm,
            mutates_ptr_sdk,
            calls_param_cb_sdk,
            panics_sdk,
            mutated_pkg_sdk,
            param_pkg_vars,
            invoked_param_calls,
            returned_func_targets,
            written_pkg_func_targets,
            param_to_pkg_cb,
            param_to_param_cb,
            mutated_outer_params,
        )

    pkg_var_decl_names: dict[str, set[str]] = {}
    for vp_d, _, _, vns_d, _, _, _ in var_specs:
        pkg_var_decl_names.setdefault(vp_d, set()).update(vns_d)
    reachable_funcs: set[tuple[str, str | None, str]] = set()
    reachable_types: set[tuple[str, str]] = set()
    reachable_pkg_vars: set[tuple[str, str]] = set()
    changed = True
    while changed:
        changed = False
        all_leaky_val_members = set(anon_leaky_val_members)
        for s in type_leaky_val_members.values():
            all_leaky_val_members.update(s)
        all_leaky_fn_members = set(anon_leaky_fn_members)
        for s in type_leaky_fn_members.values():
            all_leaky_fn_members.update(s)

        for cur_pkg, _, is_pub_ts, tname, rest, fctx in type_specs:
            tp_types, bound_tp, body = split_type_spec_rest(rest)
            if (is_pub_ts and tname[:1].isupper()) or (
                cur_pkg,
                tname,
            ) in reachable_types:
                rt_toks = tp_types + [("PUNCT", ";")] + body
                for rt_ref in expand_receiver_types(
                    collect_declared_types_in_tokens(
                        rt_toks, cur_pkg, fctx, declared_types
                    )
                ):
                    if rt_ref not in reachable_types:
                        reachable_types.add(rt_ref)
                        changed = True
            if (
                tp_types
                and tname not in leaky_types[cur_pkg]
                and type_tokens_expose_sdk(
                    tp_types,
                    fctx,
                    cur_pkg,
                    leaky_types,
                    pkg_all_declared,
                    bound_tp,
                )
            ):
                leaky_types[cur_pkg].add(tname)
                changed = True

            if (
                body
                and body[0] == ("IDENT", "struct")
                and len(body) >= 2
                and body[1] == ("PUNCT", "{")
            ):
                end_sb = find_matching_brace(body, 1)
                tkey = (cur_pkg, tname)
                vset = type_leaky_val_members.setdefault(tkey, set())
                fset = type_leaky_fn_members.setdefault(tkey, set())
                for is_emb, fnames, ftype in parse_struct_fields(body[2:end_sb]):
                    if is_emb:
                        for eref in resolve_named_type_refs(ftype, cur_pkg, fctx):
                            for em in type_leaky_val_members.get(eref, ()):
                                if em not in vset:
                                    vset.add(em)
                                    changed = True
                            for em in type_leaky_fn_members.get(eref, ()):
                                if em not in fset:
                                    fset.add(em)
                                    changed = True
                        if type_tokens_expose_sdk(
                            ftype,
                            fctx,
                            cur_pkg,
                            leaky_types,
                            pkg_all_declared,
                            bound_tp,
                        ):
                            for fnm in fnames:
                                if fnm not in vset:
                                    vset.add(fnm)
                                    changed = True
                            if tname not in leaky_types[cur_pkg]:
                                leaky_types[cur_pkg].add(tname)
                                changed = True
                    else:
                        ft_clean = strip_edge_semis(ftype)
                        if ft_clean and ft_clean[0] == ("IDENT", "func"):
                            pleak, rleak = func_type_parts_expose_sdk(
                                ft_clean,
                                fctx,
                                cur_pkg,
                                leaky_types,
                                pkg_all_declared,
                            )
                            if rleak:
                                for fnm in fnames:
                                    if fnm not in vset:
                                        vset.add(fnm)
                                        changed = True
                            if pleak:
                                for fnm in fnames:
                                    if fnm not in fset:
                                        fset.add(fnm)
                                        changed = True
                            if (
                                (pleak or rleak)
                                and any(fnm[:1].isupper() for fnm in fnames)
                                and tname not in leaky_types[cur_pkg]
                            ):
                                leaky_types[cur_pkg].add(tname)
                                changed = True
                        elif type_tokens_expose_sdk(
                            ft_clean,
                            fctx,
                            cur_pkg,
                            leaky_types,
                            pkg_all_declared,
                            bound_tp,
                        ):
                            for fnm in fnames:
                                if fnm not in vset:
                                    vset.add(fnm)
                                    changed = True
                            if (
                                any(fnm[:1].isupper() for fnm in fnames)
                                and tname not in leaky_types[cur_pkg]
                            ):
                                leaky_types[cur_pkg].add(tname)
                                changed = True
            else:
                for ref in resolve_named_type_refs(body, cur_pkg, fctx):
                    vset = type_leaky_val_members.setdefault((cur_pkg, tname), set())
                    fset = type_leaky_fn_members.setdefault((cur_pkg, tname), set())
                    for em in type_leaky_val_members.get(ref, ()):
                        if em not in vset:
                            vset.add(em)
                            changed = True
                    for em in type_leaky_fn_members.get(ref, ()):
                        if em not in fset:
                            fset.add(em)
                            changed = True
                if (
                    tname not in leaky_types[cur_pkg]
                    and type_tokens_expose_sdk(
                        body,
                        fctx,
                        cur_pkg,
                        leaky_types,
                        pkg_all_declared,
                        bound_tp,
                    )
                ):
                    leaky_types[cur_pkg].add(tname)
                    changed = True

        for _decl_idx, (
            cur_pkg,
            _,
            is_pub_fn_pkg,
            recv_var,
            recv_type,
            fname,
            tparam_toks,
            param_toks,
            result_toks,
            body_toks,
            has_body,
            fctx,
        ) in enumerate(func_decls):
            tp_types, tp_slots = extract_paren_param_slots(
                tparam_toks, always_named=True
            )
            bound_tp = {nm for nm, _ in tp_slots if nm}
            ptypes, pslots = extract_paren_param_slots(param_toks)
            rtypes, rslots = extract_result_slots(result_toks)
            fkey = (cur_pkg, recv_type, fname)
            if fname == "init" or (
                fname[:1].isupper()
                and (
                    (is_pub_fn_pkg and (recv_type is None or recv_type[:1].isupper()))
                    or (recv_type is not None and (cur_pkg, recv_type) in reachable_types)
                )
            ):
                if fkey not in reachable_funcs:
                    reachable_funcs.add(fkey)
                    changed = True
            if fkey in reachable_funcs:
                for rt_ref in expand_receiver_types(
                    collect_declared_types_in_tokens(
                        tparam_toks
                        + [("PUNCT", ";")]
                        + param_toks
                        + [("PUNCT", ";")]
                        + result_toks
                        + [("PUNCT", ";")]
                        + body_toks,
                        cur_pkg,
                        fctx,
                        declared_types,
                    )
                ):
                    if rt_ref not in reachable_types:
                        reachable_types.add(rt_ref)
                        changed = True
                own_pv_names = pkg_var_decl_names.get(cur_pkg, ())
                for ti_b, (tk_b, tv_b) in enumerate(body_toks):
                    if tk_b == "IDENT":
                        if (
                            (ti_b == 0 or body_toks[ti_b - 1] != ("PUNCT", "."))
                            and tv_b in own_pv_names
                            and (cur_pkg, tv_b) not in reachable_pkg_vars
                        ):
                            reachable_pkg_vars.add((cur_pkg, tv_b))
                            changed = True
                        elif (
                            ti_b + 2 < len(body_toks)
                            and body_toks[ti_b + 1] == ("PUNCT", ".")
                            and body_toks[ti_b + 2][0] == "IDENT"
                        ):
                            vnm_x = body_toks[ti_b + 2][1]
                            for tpkg_x in fctx.repo_imports.get(tv_b, ()):
                                if (
                                    vnm_x in pkg_var_decl_names.get(tpkg_x, ())
                                    and (tpkg_x, vnm_x) not in reachable_pkg_vars
                                ):
                                    reachable_pkg_vars.add((tpkg_x, vnm_x))
                                    changed = True

            av, af = inspect_anonymous_structs(
                ptypes + [("PUNCT", ";")] + rtypes, cur_pkg, fctx
            )
            if not av.issubset(anon_leaky_val_members):
                anon_leaky_val_members.update(av)
                changed = True
            if not af.issubset(anon_leaky_fn_members):
                anon_leaky_fn_members.update(af)
                changed = True

            res_leaks = type_tokens_expose_sdk(
                rtypes, fctx, cur_pkg, leaky_types, pkg_all_declared, bound_tp
            )
            param_leaks = type_tokens_expose_sdk(
                tp_types + [("PUNCT", ";")] + ptypes,
                fctx,
                cur_pkg,
                leaky_types,
                pkg_all_declared,
                bound_tp,
            )

            fkey = (cur_pkg, recv_type, fname)
            if pslots and strip_edge_semis(pslots[-1][1])[:1] == [("PUNCT", "...")]:
                variadic_param_idx[fkey] = len(pslots) - 1
            body_sdk_leak = False
            if has_body:
                fn_cap_out: dict[str, object] = {}
                (
                    b_leak,
                    b_pass,
                    b_any_ret_sdk,
                    b_any_ret_prm,
                    b_ptr_mut,
                    b_cb_sdk,
                    b_pan,
                    b_pkg_sdk,
                    b_pkg_prm,
                    b_inv_params,
                    b_ret_ft,
                    b_wpkg_ft,
                    b_p2pkg_cb,
                    b_p2prm_cb,
                    _,
                ) = analyze_func_body(
                    cur_pkg,
                    recv_var,
                    recv_type,
                    bound_tp,
                    pslots,
                    rslots,
                    body_toks,
                    fctx,
                    all_leaky_val_members,
                    all_leaky_fn_members,
                    recv_is_ptr=(
                        recv_type is not None
                        and (cur_pkg, recv_type, fname) in func_ptr_recvs
                    ),
                    scope_prefix=f"fn:{cur_pkg}:{recv_type or '-'}:{fname}@{_decl_idx}",
                    closure_cap_out=fn_cap_out,
                )
                b_wcap_pkg = fn_cap_out.get("pkg_cap_closures")
                if isinstance(b_wcap_pkg, set) and b_wcap_pkg:
                    wcp_s = func_writes_cap_closure_to_pkg.setdefault(fkey, set())
                    if not b_wcap_pkg.issubset(wcp_s):
                        wcp_s.update(b_wcap_pkg)
                        changed = True
                b_wcap_prm = fn_cap_out.get("param_cap_closures")
                if isinstance(b_wcap_prm, set) and b_wcap_prm:
                    wcpr_s = func_writes_cap_closure_to_param.setdefault(fkey, set())
                    if not b_wcap_prm.issubset(wcpr_s):
                        wcpr_s.update(b_wcap_prm)
                        changed = True
                if b_p2pkg_cb:
                    p2k_s = func_param_to_pkg_callable.setdefault(fkey, set())
                    if not b_p2pkg_cb.issubset(p2k_s):
                        p2k_s.update(b_p2pkg_cb)
                        changed = True
                if b_p2prm_cb:
                    p2p_s = func_param_to_param_callable.setdefault(fkey, set())
                    if not b_p2prm_cb.issubset(p2p_s):
                        p2p_s.update(b_p2prm_cb)
                        changed = True
                if b_ret_ft:
                    rft_set = func_returned_targets.setdefault(fkey, set())
                    if not b_ret_ft.issubset(rft_set):
                        rft_set.update(b_ret_ft)
                        changed = True
                for wk, wv in b_wpkg_ft.items():
                    w_set = pkg_var_func_targets.setdefault(wk, set())
                    if not wv.issubset(w_set):
                        w_set.update(wv)
                        changed = True
                for ppkg, pvar in b_pkg_sdk:
                    if ppkg in tainted_pkg_vals and pvar not in tainted_pkg_vals[ppkg]:
                        tainted_pkg_vals[ppkg].add(pvar)
                        changed = True
                    if ppkg in leaky_vals and pvar not in leaky_vals[ppkg]:
                        leaky_vals[ppkg].add(pvar)
                        changed = True
                if b_pkg_prm:
                    pset = param_to_pkg_var_funcs.setdefault(fkey, set())
                    for ppkg, pvar in b_pkg_prm:
                        if (ppkg, pvar) not in pset:
                            pset.add((ppkg, pvar))
                            changed = True
                if b_inv_params:
                    iset = func_invokes_params.setdefault(fkey, set())
                    if not b_inv_params.issubset(iset):
                        iset.update(b_inv_params)
                        changed = True
                if b_ptr_mut and fkey not in ptr_mutating_sdk_funcs:
                    ptr_mutating_sdk_funcs.add(fkey)
                    changed = True
                b_p2tf = fn_cap_out.get("param_mutated_type_fields")
                if isinstance(b_p2tf, set) and b_p2tf:
                    p2tf_s = func_param_to_type_fields.setdefault(fkey, set())
                    if not b_p2tf.issubset(p2tf_s):
                        p2tf_s.update(b_p2tf)
                        changed = True
                b_p2mp = fn_cap_out.get("param_to_mut_param")
                if isinstance(b_p2mp, set) and b_p2mp:
                    p2mp_s = func_param_to_mut_param.setdefault(fkey, set())
                    if not b_p2mp.issubset(p2mp_s):
                        p2mp_s.update(b_p2mp)
                        changed = True
                b_rcr = fn_cap_out.get("reads_param_cfg_region")
                if isinstance(b_rcr, set) and b_rcr and bool(rslots):
                    rcr_s = cfg_region_ret_funcs.setdefault(fkey, set())
                    if not b_rcr.issubset(rcr_s):
                        rcr_s.update(b_rcr)
                        changed = True
                b_tcr = fn_cap_out.get("taints_param_cfg_region")
                if isinstance(b_tcr, set) and b_tcr:
                    tcr_s = func_taints_param_cfg_region.setdefault(fkey, set())
                    if not b_tcr.issubset(tcr_s):
                        tcr_s.update(b_tcr)
                        changed = True
                b_p2cr = fn_cap_out.get("param_to_cfg_region")
                if isinstance(b_p2cr, set) and b_p2cr:
                    p2cr_s = func_param_to_cfg_region.setdefault(fkey, set())
                    if not b_p2cr.issubset(p2cr_s):
                        p2cr_s.update(b_p2cr)
                        changed = True
                if fn_cap_out.get("returns_tainted_cfg_region") and (
                    fkey not in func_returns_tainted_cfg_region
                ):
                    func_returns_tainted_cfg_region.add(fkey)
                    changed = True
                b_p2rcr = fn_cap_out.get("param_to_ret_cfg_region")
                if isinstance(b_p2rcr, set) and b_p2rcr:
                    p2rcr_s = func_param_to_ret_cfg_region.setdefault(fkey, set())
                    if not b_p2rcr.issubset(p2rcr_s):
                        p2rcr_s.update(b_p2rcr)
                        changed = True
                b_p2fcr = fn_cap_out.get("param_mutated_field_cfg_region")
                if isinstance(b_p2fcr, set) and b_p2fcr:
                    p2fcr_s = func_param_to_field_cfg_region.setdefault(fkey, set())
                    if not b_p2fcr.issubset(p2fcr_s):
                        p2fcr_s.update(b_p2fcr)
                        changed = True
                b_p2kcr = fn_cap_out.get("param_to_pkg_cfg_region")
                if isinstance(b_p2kcr, set) and b_p2kcr:
                    p2kcr_s = func_param_to_pkg_cfg_region.setdefault(fkey, set())
                    if not b_p2kcr.issubset(p2kcr_s):
                        p2kcr_s.update(b_p2kcr)
                        changed = True
                b_rec = fn_cap_out.get("reads_param_errcode")
                if isinstance(b_rec, set) and b_rec and bool(rslots):
                    rec_s = errcode_ret_funcs.setdefault(fkey, set())
                    if not b_rec.issubset(rec_s):
                        rec_s.update(b_rec)
                        changed = True
                b_tec = fn_cap_out.get("taints_param_errcode")
                if isinstance(b_tec, set) and b_tec:
                    tec_s = func_taints_param_errcode.setdefault(fkey, set())
                    if not b_tec.issubset(tec_s):
                        tec_s.update(b_tec)
                        changed = True
                b_p2ec = fn_cap_out.get("param_to_errcode")
                if isinstance(b_p2ec, set) and b_p2ec:
                    p2ec_s = func_param_to_errcode.setdefault(fkey, set())
                    if not b_p2ec.issubset(p2ec_s):
                        p2ec_s.update(b_p2ec)
                        changed = True
                if fn_cap_out.get("returns_tainted_errcode") and (
                    fkey not in func_returns_tainted_errcode
                ):
                    func_returns_tainted_errcode.add(fkey)
                    changed = True
                b_p2rec = fn_cap_out.get("param_to_ret_errcode")
                if isinstance(b_p2rec, set) and b_p2rec:
                    p2rec_s = func_param_to_ret_errcode.setdefault(fkey, set())
                    if not b_p2rec.issubset(p2rec_s):
                        p2rec_s.update(b_p2rec)
                        changed = True
                b_p2fec = fn_cap_out.get("param_mutated_field_errcode")
                if isinstance(b_p2fec, set) and b_p2fec:
                    p2fec_s = func_param_to_field_errcode.setdefault(fkey, set())
                    if not b_p2fec.issubset(p2fec_s):
                        p2fec_s.update(b_p2fec)
                        changed = True
                b_p2kec = fn_cap_out.get("param_to_pkg_errcode")
                if isinstance(b_p2kec, set) and b_p2kec:
                    p2kec_s = func_param_to_pkg_errcode.setdefault(fkey, set())
                    if not b_p2kec.issubset(p2kec_s):
                        p2kec_s.update(b_p2kec)
                        changed = True
                b_rp_cr = fn_cap_out.get("returns_param_cfg_region_ptr")
                if isinstance(b_rp_cr, set) and b_rp_cr:
                    rp_cr_s = func_returns_param_cfg_region_ptr.setdefault(fkey, set())
                    if not b_rp_cr.issubset(rp_cr_s):
                        rp_cr_s.update(b_rp_cr)
                        changed = True
                b_rp_ec = fn_cap_out.get("returns_param_errcode_ptr")
                if isinstance(b_rp_ec, set) and b_rp_ec:
                    rp_ec_s = func_returns_param_errcode_ptr.setdefault(fkey, set())
                    if not b_rp_ec.issubset(rp_ec_s):
                        rp_ec_s.update(b_rp_ec)
                        changed = True
                b_pkg_cr = fn_cap_out.get("mutated_pkg_cfg_region")
                if isinstance(b_pkg_cr, set) and b_pkg_cr:
                    if not b_pkg_cr.issubset(tainted_pkg_cfg_region):
                        tainted_pkg_cfg_region.update(b_pkg_cr)
                        changed = True
                b_pkg_ec = fn_cap_out.get("mutated_pkg_errcode")
                if isinstance(b_pkg_ec, set) and b_pkg_ec:
                    if not b_pkg_ec.issubset(tainted_pkg_errcode):
                        tainted_pkg_errcode.update(b_pkg_ec)
                        changed = True
                if fkey in reachable_funcs:
                    for rp_r, rr_r, rf_r, _ in b_ret_ft:
                        if rp_r not in (
                            "#ext",
                            "#param",
                            "#cap_param",
                            "#ret_param",
                            "#ret_cap_param",
                        ):
                            if (rp_r, rr_r, rf_r) not in reachable_funcs:
                                reachable_funcs.add((rp_r, rr_r, rf_r))
                                changed = True
                    b_cfk = fn_cap_out.get("called_fkeys")
                    if isinstance(b_cfk, set) and b_cfk:
                        if not b_cfk.issubset(reachable_funcs):
                            reachable_funcs.update(b_cfk)
                            changed = True
                    b_mtf = fn_cap_out.get("mutated_type_fields")
                    if isinstance(b_mtf, set) and b_mtf:
                        for tp_mf, tn_mf, fnm_mf in b_mtf:
                            mf_set = type_leaky_val_members.setdefault(
                                (tp_mf, tn_mf), set()
                            )
                            if fnm_mf not in mf_set:
                                mf_set.add(fnm_mf)
                                changed = True
                    b_amtf = fn_cap_out.get("anon_mutated_val_members")
                    if isinstance(b_amtf, set) and b_amtf:
                        if not b_amtf.issubset(anon_leaky_val_members):
                            anon_leaky_val_members.update(b_amtf)
                            changed = True
                    b_fcr = fn_cap_out.get("mutated_field_cfg_region")
                    if isinstance(b_fcr, dict) and b_fcr:
                        for hk_f, hv_f in b_fcr.items():
                            cur_fcr = tainted_field_cfg_region.setdefault(hk_f, set())
                            if not hv_f.issubset(cur_fcr):
                                cur_fcr.update(hv_f)
                                changed = True
                    b_fec = fn_cap_out.get("mutated_field_errcode")
                    if isinstance(b_fec, dict) and b_fec:
                        for hk_e, hv_e in b_fec.items():
                            cur_fec = tainted_field_errcode.setdefault(hk_e, set())
                            if not hv_e.issubset(cur_fec):
                                cur_fec.update(hv_e)
                                changed = True
                if fn_cap_out.get("callee_mut_sdk") and fkey not in callee_mut_sdk_funcs:
                    callee_mut_sdk_funcs.add(fkey)
                    changed = True
                if (
                    recv_type is not None
                    and fname
                    in (
                        "Error",
                        "String",
                        "GoString",
                        "MarshalText",
                        "MarshalJSON",
                        "AppendText",
                        "MarshalBinary",
                        "Format",
                    )
                    and (b_any_ret_sdk or b_leak or b_ptr_mut)
                    and recv_type not in leaky_types[cur_pkg]
                ):
                    leaky_types[cur_pkg].add(recv_type)
                    changed = True
                if b_cb_sdk and fkey not in cb_invoking_sdk_funcs:
                    cb_invoking_sdk_funcs.add(fkey)
                    changed = True
                if b_pan and fkey not in panicking_sdk_funcs:
                    panicking_sdk_funcs.add(fkey)
                    changed = True
                if bool(rslots) and b_any_ret_sdk and fkey not in tainted_ret_funcs:
                    tainted_ret_funcs.add(fkey)
                    changed = True
                if bool(rslots) and b_any_ret_prm and fkey not in passthrough_ret_funcs:
                    passthrough_ret_funcs.add(fkey)
                    changed = True
                has_dyn_carrier_res = bool(rslots) and any(
                    type_can_carry_dynamic_sdk(
                        rt,
                        cur_pkg,
                        fctx,
                        iface_or_err_types,
                        type_body_map,
                        bound_type_params=bound_tp,
                        types_with_exported_getter=types_with_exported_getter,
                    )
                    for _, rt in rslots
                )
                has_carrier_res = bool(rslots) and any(
                    type_can_carry_text_or_sdk(
                        rt,
                        cur_pkg,
                        fctx,
                        iface_or_err_types,
                        type_body_map,
                        include_private_fields=True,
                        bound_type_params=bound_tp,
                        types_with_exported_getter=types_with_exported_getter,
                    )
                    for _, rt in rslots
                )
                if has_carrier_res and b_pass and fkey not in passthrough_err_funcs:
                    passthrough_err_funcs.add(fkey)
                    changed = True
                if (
                    recv_type is not None
                    and fname[:1].isupper()
                    and has_dyn_carrier_res
                    and b_pass
                    and not pslots
                    and (cur_pkg, recv_type) not in types_with_exported_getter
                ):
                    types_with_exported_getter.add((cur_pkg, recv_type))
                    changed = True
                if (has_carrier_res and b_leak) or b_ptr_mut or b_cb_sdk or b_pan:
                    body_sdk_leak = True
                    if fkey not in leaky_err_funcs:
                        leaky_err_funcs.add(fkey)
                        changed = True

            if recv_type is None and fname != "init":
                if (res_leaks or body_sdk_leak) and fname not in leaky_vals[cur_pkg]:
                    leaky_vals[cur_pkg].add(fname)
                    changed = True
                if param_leaks and fname not in leaky_func_vals[cur_pkg]:
                    leaky_func_vals[cur_pkg].add(fname)
                    changed = True
            elif recv_type is not None:
                tkey = (cur_pkg, recv_type)
                if res_leaks or body_sdk_leak:
                    vset = type_leaky_val_members.setdefault(tkey, set())
                    if fname not in vset:
                        vset.add(fname)
                        changed = True
                if param_leaks:
                    fset = type_leaky_fn_members.setdefault(tkey, set())
                    if fname not in fset:
                        fset.add(fname)
                        changed = True
                if fname[:1].isupper() and (res_leaks or param_leaks or body_sdk_leak):
                    if recv_type not in leaky_types[cur_pkg]:
                        leaky_types[cur_pkg].add(recv_type)
                        changed = True

        all_leaky_val_members = set(anon_leaky_val_members)
        for s in type_leaky_val_members.values():
            all_leaky_val_members.update(s)
        all_leaky_fn_members = set(anon_leaky_fn_members)
        for s in type_leaky_fn_members.values():
            all_leaky_fn_members.update(s)

        for _vspec_idx, (cur_pkg, _, is_pub_vs, names, vtype, vinit, fctx) in enumerate(
            var_specs
        ):
            if (is_pub_vs and any(nm[:1].isupper() for nm in names)) or bool(vinit):
                for nm_rv in names:
                    if (cur_pkg, nm_rv) not in reachable_pkg_vars:
                        reachable_pkg_vars.add((cur_pkg, nm_rv))
                        changed = True
            if any((cur_pkg, nm_rv) in reachable_pkg_vars for nm_rv in names):
                for rt_ref in expand_receiver_types(
                    collect_declared_types_in_tokens(
                        vtype + [("PUNCT", ";")] + vinit,
                        cur_pkg,
                        fctx,
                        declared_types,
                    )
                ):
                    if rt_ref not in reachable_types:
                        reachable_types.add(rt_ref)
                        changed = True
                own_pv_v = pkg_var_decl_names.get(cur_pkg, ())
                for ti_v, (tk_v, tv_v) in enumerate(vinit):
                    if (
                        tk_v == "IDENT"
                        and (ti_v == 0 or vinit[ti_v - 1] != ("PUNCT", "."))
                        and tv_v in own_pv_v
                        and (cur_pkg, tv_v) not in reachable_pkg_vars
                    ):
                        reachable_pkg_vars.add((cur_pkg, tv_v))
                        changed = True
            av, af = inspect_anonymous_structs(
                vtype + [("PUNCT", ";")] + vinit, cur_pkg, fctx
            )
            if not av.issubset(anon_leaky_val_members):
                anon_leaky_val_members.update(av)
                changed = True
            if not af.issubset(anon_leaky_fn_members):
                anon_leaky_fn_members.update(af)
                changed = True

            init_leak = False
            init_any_sdk = False
            if vinit:
                vinit_items = [
                    strip_edge_semis(x)
                    for x in split_top_level(vinit, ("PUNCT", ","))
                    if strip_edge_semis(x)
                ]
                for idx_vn, vn_cand in enumerate(names):
                    vi_cand = (
                        unwrap_outer_parens(vinit_items[idx_vn])
                        if len(vinit_items) == len(names)
                        else (unwrap_outer_parens(vinit_items[0]) if vinit_items else [])
                    )
                    if (
                        vi_cand
                        and vi_cand[0] == ("IDENT", "func")
                        and vi_cand[-1] == ("PUNCT", "}")
                    ):
                        ft_pv, cb_pv = consume_one_type(vi_cand, 0)
                        if (
                            cb_pv < len(vi_cand)
                            and vi_cand[cb_pv] == ("PUNCT", "{")
                            and find_matching_brace(vi_cand, cb_pv)
                            == len(vi_cand) - 1
                        ):
                            pfn_key = (cur_pkg, "#pkgfn", vn_cand)
                            func_has_body.add(pfn_key)
                            pt_s = pkg_var_func_targets.setdefault(
                                (cur_pkg, vn_cand), set()
                            )
                            if (cur_pkg, "#pkgfn", vn_cand, None) not in pt_s:
                                pt_s.add((cur_pkg, "#pkgfn", vn_cand, None))
                                changed = True
                            j_pv = 1
                            pv_tp: set[str] = set()
                            if j_pv < len(ft_pv) and ft_pv[j_pv] == ("PUNCT", "["):
                                cb_t = find_matching_delim(ft_pv, j_pv, "[", "]")
                                _, tsl_pv = extract_paren_param_slots(
                                    ft_pv[j_pv + 1 : cb_t], always_named=True
                                )
                                pv_tp.update(nm for nm, _ in tsl_pv if nm)
                                j_pv = cb_t + 1
                            pv_pslots: list[tuple[str | None, list[tuple[str, str]]]] = []
                            pv_rslots: list[tuple[str | None, list[tuple[str, str]]]] = []
                            if j_pv < len(ft_pv) and ft_pv[j_pv] == ("PUNCT", "("):
                                cp_pv = find_matching_delim(ft_pv, j_pv, "(", ")")
                                _, pv_pslots = extract_paren_param_slots(
                                    ft_pv[j_pv + 1 : cp_pv]
                                )
                                _, pv_rslots = extract_result_slots(ft_pv[cp_pv + 1 :])
                            if (
                                pv_pslots
                                and strip_edge_semis(pv_pslots[-1][1])[:1]
                                == [("PUNCT", "...")]
                            ):
                                variadic_param_idx[pfn_key] = len(pv_pslots) - 1
                            pv_cap_out: dict[str, object] = {}
                            (
                                pv_leak,
                                pv_pass,
                                pv_any_s,
                                pv_any_p,
                                pv_ptr,
                                pv_cb,
                                pv_pan,
                                pv_pkg_s,
                                pv_pkg_p,
                                pv_inv,
                                pv_rft,
                                pv_wpkg,
                                pv_p2pkg_cb,
                                pv_p2prm_cb,
                                _,
                            ) = analyze_func_body(
                                cur_pkg,
                                None,
                                None,
                                pv_tp,
                                pv_pslots,
                                pv_rslots,
                                vi_cand[cb_pv + 1 : -1],
                                fctx,
                                all_leaky_val_members,
                                all_leaky_fn_members,
                                scope_prefix=f"pkgfn:{cur_pkg}:{vn_cand}@{_vspec_idx}",
                                closure_cap_out=pv_cap_out,
                            )
                            pv_cfk = pv_cap_out.get("called_fkeys")
                            if isinstance(pv_cfk, set) and pv_cfk:
                                if not pv_cfk.issubset(reachable_funcs):
                                    reachable_funcs.update(pv_cfk)
                                    changed = True
                            pv_mtf = pv_cap_out.get("mutated_type_fields")
                            if isinstance(pv_mtf, set) and pv_mtf:
                                for tp_mf, tn_mf, fnm_mf in pv_mtf:
                                    mf_set = type_leaky_val_members.setdefault(
                                        (tp_mf, tn_mf), set()
                                    )
                                    if fnm_mf not in mf_set:
                                        mf_set.add(fnm_mf)
                                        changed = True
                            pv_p2tf = pv_cap_out.get("param_mutated_type_fields")
                            if isinstance(pv_p2tf, set) and pv_p2tf:
                                p2tf_pv = func_param_to_type_fields.setdefault(
                                    pfn_key, set()
                                )
                                if not pv_p2tf.issubset(p2tf_pv):
                                    p2tf_pv.update(pv_p2tf)
                                    changed = True
                            pv_p2mp = pv_cap_out.get("param_to_mut_param")
                            if isinstance(pv_p2mp, set) and pv_p2mp:
                                p2mp_pv = func_param_to_mut_param.setdefault(
                                    pfn_key, set()
                                )
                                if not pv_p2mp.issubset(p2mp_pv):
                                    p2mp_pv.update(pv_p2mp)
                                    changed = True
                            pv_rcr = pv_cap_out.get("reads_param_cfg_region")
                            if isinstance(pv_rcr, set) and pv_rcr and bool(pv_rslots):
                                rcr_pv = cfg_region_ret_funcs.setdefault(
                                    pfn_key, set()
                                )
                                if not pv_rcr.issubset(rcr_pv):
                                    rcr_pv.update(pv_rcr)
                                    changed = True
                            pv_tcr = pv_cap_out.get("taints_param_cfg_region")
                            if isinstance(pv_tcr, set) and pv_tcr:
                                tcr_pv = func_taints_param_cfg_region.setdefault(
                                    pfn_key, set()
                                )
                                if not pv_tcr.issubset(tcr_pv):
                                    tcr_pv.update(pv_tcr)
                                    changed = True
                            pv_p2cr = pv_cap_out.get("param_to_cfg_region")
                            if isinstance(pv_p2cr, set) and pv_p2cr:
                                p2cr_pv = func_param_to_cfg_region.setdefault(
                                    pfn_key, set()
                                )
                                if not pv_p2cr.issubset(p2cr_pv):
                                    p2cr_pv.update(pv_p2cr)
                                    changed = True
                            pv_rec = pv_cap_out.get("reads_param_errcode")
                            if isinstance(pv_rec, set) and pv_rec and bool(pv_rslots):
                                rec_pv = errcode_ret_funcs.setdefault(pfn_key, set())
                                if not pv_rec.issubset(rec_pv):
                                    rec_pv.update(pv_rec)
                                    changed = True
                            pv_pkg_cr = pv_cap_out.get("mutated_pkg_cfg_region")
                            if isinstance(pv_pkg_cr, set) and pv_pkg_cr:
                                if not pv_pkg_cr.issubset(tainted_pkg_cfg_region):
                                    tainted_pkg_cfg_region.update(pv_pkg_cr)
                                    changed = True
                            pv_pkg_ec = pv_cap_out.get("mutated_pkg_errcode")
                            if isinstance(pv_pkg_ec, set) and pv_pkg_ec:
                                if not pv_pkg_ec.issubset(tainted_pkg_errcode):
                                    tainted_pkg_errcode.update(pv_pkg_ec)
                                    changed = True
                            pv_fcr = pv_cap_out.get("mutated_field_cfg_region")
                            if isinstance(pv_fcr, dict) and pv_fcr:
                                for hk_f, hv_f in pv_fcr.items():
                                    cur_fcr = tainted_field_cfg_region.setdefault(
                                        hk_f, set()
                                    )
                                    if not hv_f.issubset(cur_fcr):
                                        cur_fcr.update(hv_f)
                                        changed = True
                            pv_wcap_pkg = pv_cap_out.get("pkg_cap_closures")
                            if isinstance(pv_wcap_pkg, set) and pv_wcap_pkg:
                                wcp_pv = func_writes_cap_closure_to_pkg.setdefault(
                                    pfn_key, set()
                                )
                                if not pv_wcap_pkg.issubset(wcp_pv):
                                    wcp_pv.update(pv_wcap_pkg)
                                    changed = True
                            pv_wcap_prm = pv_cap_out.get("param_cap_closures")
                            if isinstance(pv_wcap_prm, set) and pv_wcap_prm:
                                wcpr_pv = func_writes_cap_closure_to_param.setdefault(
                                    pfn_key, set()
                                )
                                if not pv_wcap_prm.issubset(wcpr_pv):
                                    wcpr_pv.update(pv_wcap_prm)
                                    changed = True
                            if pv_p2pkg_cb:
                                p2k_pv = func_param_to_pkg_callable.setdefault(
                                    pfn_key, set()
                                )
                                if not pv_p2pkg_cb.issubset(p2k_pv):
                                    p2k_pv.update(pv_p2pkg_cb)
                                    changed = True
                            if pv_p2prm_cb:
                                p2p_pv = func_param_to_param_callable.setdefault(
                                    pfn_key, set()
                                )
                                if not pv_p2prm_cb.issubset(p2p_pv):
                                    p2p_pv.update(pv_p2prm_cb)
                                    changed = True
                            for ppkg, pvar in pv_pkg_s:
                                if ppkg in tainted_pkg_vals and pvar not in tainted_pkg_vals[ppkg]:
                                    tainted_pkg_vals[ppkg].add(pvar)
                                    changed = True
                                if ppkg in leaky_vals and pvar not in leaky_vals[ppkg]:
                                    leaky_vals[ppkg].add(pvar)
                                    changed = True
                            if pv_pkg_p:
                                ps_pv = param_to_pkg_var_funcs.setdefault(pfn_key, set())
                                if not pv_pkg_p.issubset(ps_pv):
                                    ps_pv.update(pv_pkg_p)
                                    changed = True
                            if pv_inv:
                                is_pv = func_invokes_params.setdefault(pfn_key, set())
                                if not pv_inv.issubset(is_pv):
                                    is_pv.update(pv_inv)
                                    changed = True
                            if pv_rft:
                                rf_pv = func_returned_targets.setdefault(pfn_key, set())
                                if not pv_rft.issubset(rf_pv):
                                    rf_pv.update(pv_rft)
                                    changed = True
                            for wk, wv in pv_wpkg.items():
                                ws_pv = pkg_var_func_targets.setdefault(wk, set())
                                if not wv.issubset(ws_pv):
                                    ws_pv.update(wv)
                                    changed = True
                            if pv_ptr and pfn_key not in ptr_mutating_sdk_funcs:
                                ptr_mutating_sdk_funcs.add(pfn_key)
                                changed = True
                            if pv_cb and pfn_key not in cb_invoking_sdk_funcs:
                                cb_invoking_sdk_funcs.add(pfn_key)
                                changed = True
                            if pv_pan and pfn_key not in panicking_sdk_funcs:
                                panicking_sdk_funcs.add(pfn_key)
                                changed = True
                            if bool(pv_rslots) and pv_any_s and pfn_key not in tainted_ret_funcs:
                                tainted_ret_funcs.add(pfn_key)
                                changed = True
                            if bool(pv_rslots) and pv_any_p and pfn_key not in passthrough_ret_funcs:
                                passthrough_ret_funcs.add(pfn_key)
                                changed = True
                            if (bool(pv_rslots) and pv_leak) or pv_ptr or pv_cb or pv_pan:
                                if pfn_key not in leaky_err_funcs:
                                    leaky_err_funcs.add(pfn_key)
                                    changed = True

                ret_slot_t = vtype if vtype else [("IDENT", "any")]
                rslots_v = [(None, ret_slot_t)]
                body_v = [("IDENT", "return"), *vinit, ("PUNCT", ";")]
                vi_cap_out: dict[str, object] = {}
                (
                    i_leak,
                    _,
                    i_any_sdk,
                    _,
                    i_ptr,
                    i_cb,
                    i_pan,
                    i_pkg_sdk,
                    _,
                    _,
                    i_ret_ft,
                    i_wpkg_ft,
                    _,
                    _,
                    _,
                ) = analyze_func_body(
                    cur_pkg,
                    None,
                    None,
                    set(),
                    [],
                    rslots_v,
                    body_v,
                    fctx,
                    all_leaky_val_members,
                    all_leaky_fn_members,
                    scope_prefix=f"vinit:{cur_pkg}:{'_'.join(names)}@{_vspec_idx}",
                    closure_cap_out=vi_cap_out,
                )
                vi_cfk = vi_cap_out.get("called_fkeys")
                if isinstance(vi_cfk, set) and vi_cfk:
                    if not vi_cfk.issubset(reachable_funcs):
                        reachable_funcs.update(vi_cfk)
                        changed = True
                for rp_vi, rr_vi, rf_vi, _ in i_ret_ft:
                    if rp_vi not in (
                        "#ext",
                        "#param",
                        "#cap_param",
                        "#ret_param",
                        "#ret_cap_param",
                    ):
                        if (rp_vi, rr_vi, rf_vi) not in reachable_funcs:
                            reachable_funcs.add((rp_vi, rr_vi, rf_vi))
                            changed = True
                vi_mtf = vi_cap_out.get("mutated_type_fields")
                if isinstance(vi_mtf, set) and vi_mtf:
                    for tp_mf, tn_mf, fnm_mf in vi_mtf:
                        mf_set = type_leaky_val_members.setdefault(
                            (tp_mf, tn_mf), set()
                        )
                        if fnm_mf not in mf_set:
                            mf_set.add(fnm_mf)
                            changed = True
                vi_amtf = vi_cap_out.get("anon_mutated_val_members")
                if isinstance(vi_amtf, set) and vi_amtf:
                    if not vi_amtf.issubset(anon_leaky_val_members):
                        anon_leaky_val_members.update(vi_amtf)
                        changed = True
                vi_pkg_cr = vi_cap_out.get("mutated_pkg_cfg_region")
                if isinstance(vi_pkg_cr, set) and vi_pkg_cr:
                    if not vi_pkg_cr.issubset(tainted_pkg_cfg_region):
                        tainted_pkg_cfg_region.update(vi_pkg_cr)
                        changed = True
                vi_pkg_ec = vi_cap_out.get("mutated_pkg_errcode")
                if isinstance(vi_pkg_ec, set) and vi_pkg_ec:
                    if not vi_pkg_ec.issubset(tainted_pkg_errcode):
                        tainted_pkg_errcode.update(vi_pkg_ec)
                        changed = True
                vi_fcr = vi_cap_out.get("mutated_field_cfg_region")
                if isinstance(vi_fcr, dict) and vi_fcr:
                    for hk_f, hv_f in vi_fcr.items():
                        cur_fcr = tainted_field_cfg_region.setdefault(hk_f, set())
                        if not hv_f.issubset(cur_fcr):
                            cur_fcr.update(hv_f)
                            changed = True
                vi_fec = vi_cap_out.get("mutated_field_errcode")
                if isinstance(vi_fec, dict) and vi_fec:
                    for hk_e, hv_e in vi_fec.items():
                        cur_fec = tainted_field_errcode.setdefault(hk_e, set())
                        if not hv_e.issubset(cur_fec):
                            cur_fec.update(hv_e)
                            changed = True
                if vi_cap_out.get("returns_tainted_cfg_region"):
                    for vn in names:
                        if (cur_pkg, vn) not in tainted_pkg_cfg_region:
                            tainted_pkg_cfg_region.add((cur_pkg, vn))
                            changed = True
                if vi_cap_out.get("returns_tainted_errcode"):
                    for vn in names:
                        if (cur_pkg, vn) not in tainted_pkg_errcode:
                            tainted_pkg_errcode.add((cur_pkg, vn))
                            changed = True
                if any((cur_pkg, vn) in pkg_aws_config_vars for vn in names):
                    body_cr_chk = [
                        ("IDENT", "var"),
                        ("IDENT", "_crv"),
                        *(vtype if vtype else []),
                        ("PUNCT", "="),
                        *vinit,
                        ("PUNCT", ";"),
                        ("IDENT", "return"),
                        ("IDENT", "_crv"),
                        ("PUNCT", "."),
                        ("IDENT", "Region"),
                        ("PUNCT", ";"),
                    ]
                    cr_init_leak, *_ = analyze_func_body(
                        cur_pkg,
                        None,
                        None,
                        set(),
                        [],
                        [(None, [("IDENT", "string")])],
                        body_cr_chk,
                        fctx,
                        all_leaky_val_members,
                        all_leaky_fn_members,
                        scope_prefix=f"vinitcr:{cur_pkg}:{'_'.join(names)}@{_vspec_idx}",
                    )
                    if cr_init_leak:
                        for vn in names:
                            if (cur_pkg, vn) in pkg_aws_config_vars and (
                                cur_pkg,
                                vn,
                            ) not in tainted_pkg_cfg_region:
                                tainted_pkg_cfg_region.add((cur_pkg, vn))
                                changed = True
                if vtype and is_smithy_err_carrier_type_toks(
                    vtype, cur_pkg, fctx, pkg_all_declared
                ):
                    body_ec_chk = [
                        ("IDENT", "var"),
                        ("IDENT", "_ecv"),
                        *vtype,
                        ("PUNCT", "="),
                        *vinit,
                        ("PUNCT", ";"),
                        ("IDENT", "return"),
                        ("IDENT", "_ecv"),
                        ("PUNCT", "."),
                        ("IDENT", "ErrorCode"),
                        ("PUNCT", "("),
                        ("PUNCT", ")"),
                        ("PUNCT", ";"),
                    ]
                    ec_init_leak, *_ = analyze_func_body(
                        cur_pkg,
                        None,
                        None,
                        set(),
                        [],
                        [(None, [("IDENT", "string")])],
                        body_ec_chk,
                        fctx,
                        all_leaky_val_members,
                        all_leaky_fn_members,
                        scope_prefix=f"vinitec:{cur_pkg}:{'_'.join(names)}@{_vspec_idx}",
                    )
                    if ec_init_leak:
                        for vn in names:
                            if (cur_pkg, vn) not in tainted_pkg_errcode:
                                tainted_pkg_errcode.add((cur_pkg, vn))
                                changed = True
                if i_ret_ft:
                    clean_ift = {
                        ft
                        for ft in i_ret_ft
                        if ft[0] not in ("#param", "#ret_param")
                    }
                    if clean_ift:
                        for vname in names:
                            pft_s = pkg_var_func_targets.setdefault(
                                (cur_pkg, vname), set()
                            )
                            if not clean_ift.issubset(pft_s):
                                pft_s.update(clean_ift)
                                changed = True
                for wk, wv in i_wpkg_ft.items():
                    ws_i = pkg_var_func_targets.setdefault(wk, set())
                    if not wv.issubset(ws_i):
                        ws_i.update(wv)
                        changed = True
                for ppkg, pvar in i_pkg_sdk:
                    if ppkg in tainted_pkg_vals and pvar not in tainted_pkg_vals[ppkg]:
                        tainted_pkg_vals[ppkg].add(pvar)
                        changed = True
                    if ppkg in leaky_vals and pvar not in leaky_vals[ppkg]:
                        leaky_vals[ppkg].add(pvar)
                        changed = True
                init_leak = i_leak or i_ptr or i_cb or i_pan
                init_any_sdk = i_any_sdk or init_leak

            if init_any_sdk:
                for vname in names:
                    if vname not in tainted_pkg_vals[cur_pkg]:
                        tainted_pkg_vals[cur_pkg].add(vname)
                        changed = True

            v_leaks = False
            if vtype:
                if type_tokens_expose_sdk(
                    vtype, fctx, cur_pkg, leaky_types, pkg_all_declared
                ):
                    v_leaks = True
                elif vinit and type_can_carry_text_or_sdk(
                    vtype,
                    cur_pkg,
                    fctx,
                    iface_or_err_types,
                    type_body_map,
                    include_private_fields=True,
                    types_with_exported_getter=types_with_exported_getter,
                ):
                    v_leaks = init_leak
            elif vinit:
                v_leaks = init_leak or expr_tokens_expose_sdk(
                    vinit,
                    fctx,
                    cur_pkg,
                    leaky_types,
                    leaky_vals,
                    leaky_func_vals,
                    pkg_all_declared,
                    aws_config_aliases,
                    declared_types,
                    var_known_types,
                    func_return_types,
                    type_leaky_val_members,
                    type_leaky_fn_members,
                    all_leaky_val_members,
                    all_leaky_fn_members,
                    aws_config_fields,
                    pkg_aws_config_vars,
                    type_body_map=type_body_map,
                    tainted_pkg_cfg_region=tainted_pkg_cfg_region,
                    tainted_field_cfg_region=tainted_field_cfg_region,
                )
            if v_leaks:
                for vname in names:
                    if vname not in leaky_vals[cur_pkg]:
                        leaky_vals[cur_pkg].add(vname)
                        changed = True

    for cur_pkg, rel_str, is_public_pkg, tname, _, _ in type_specs:
        if is_public_pkg and tname[:1].isupper() and tname in leaky_types[cur_pkg]:
            errors.append(
                f"{rel_str}: exported s3 type {tname} exposes AWS/Smithy SDK type"
            )
    for (
        cur_pkg,
        rel_str,
        is_public_pkg,
        _,
        recv_type,
        fname,
        tparam_toks,
        param_toks,
        result_toks,
        _,
        _,
        fctx,
    ) in func_decls:
        if not is_public_pkg or not fname[:1].isupper():
            continue
        if (
            recv_type is not None
            and not recv_type[:1].isupper()
            and (cur_pkg, recv_type) not in reachable_types
        ):
            continue
        tp_types, tp_slots = extract_paren_param_slots(tparam_toks, always_named=True)
        bound_tp = {nm for nm, _ in tp_slots if nm}
        ptypes, _ = extract_paren_param_slots(param_toks)
        rtypes, _ = extract_result_slots(result_toks)
        if type_tokens_expose_sdk(
            tp_types + [("PUNCT", ";")] + ptypes + [("PUNCT", ";")] + rtypes,
            fctx,
            cur_pkg,
            leaky_types,
            pkg_all_declared,
            bound_tp,
        ):
            errors.append(
                f"{rel_str}: exported s3 func/method {fname} exposes AWS/Smithy SDK type"
            )
        elif (cur_pkg, recv_type, fname) in leaky_err_funcs or (
            recv_type is not None and recv_type in leaky_types[cur_pkg]
        ):
            errors.append(
                f"{rel_str}: exported s3 func/method {fname} exposes AWS/Smithy SDK error value"
            )
    for cur_pkg, rel_str, is_public_pkg, names, _, _, _ in var_specs:
        if not is_public_pkg:
            continue
        exported = [n for n in names if n[:1].isupper() and n in leaky_vals[cur_pkg]]
        if exported:
            errors.append(
                f"{rel_str}: exported s3 var/const {exported[0]} exposes AWS/Smithy SDK type"
            )


def scan_go_sources(std_pkgs: set[str], errors: list[str]) -> None:
    pkg_imports: dict[str, set[str]] = {}
    all_pkg_decl_names: dict[str, set[str]] = {}
    s3_pkg_files: dict[
        str,
        list[
            tuple[
                str,
                str,
                list[tuple[str, str]],
                set[str],
                set[str],
                bool,
                list[tuple[str | None, str]],
                list[tuple[str | None, str]],
            ]
        ],
    ] = {}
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
                src = fpath.read_bytes().decode("utf-8")
                tokens = tokenize_go(src)
                (
                    pkg_name,
                    imports,
                    explicit_aws_aliases,
                    guessed_aws_aliases,
                    has_unaliased_aws,
                    s3_repo_specs,
                    non_aws_specs,
                    has_dot_import,
                ) = parse_go_import_bindings(tokens)
            except (OSError, UnicodeDecodeError, ValueError) as exc:
                errors.append(f"{rel_str}: failed to parse Go imports: {exc}")
                continue

            rel_dir = rel.parent.as_posix()
            own_pkg = (OWN_MODULE if rel_dir == "." else f"{OWN_MODULE}/{rel_dir}").casefold()
            if rel_dir != "." and rel_dir != rel_dir.lower():
                errors.append(f"{rel_str}: uppercase Go package directory path is forbidden")
            pkg_imports.setdefault(own_pkg, set()).update(imp.casefold() for imp in imports)
            if not fname.endswith("_test.go") and pkg_name:
                all_pkg_decl_names.setdefault(own_pkg, set()).add(pkg_name)
            in_s3 = is_s3_pkg(own_pkg)
            if has_dot_import:
                errors.append(f"{rel_str}: dot-import of AWS/Smithy or s3 package is forbidden")
            if in_s3 and not fname.endswith("_test.go"):
                s3_pkg_files.setdefault(own_pkg, []).append(
                    (
                        rel_str,
                        pkg_name,
                        tokens,
                        explicit_aws_aliases,
                        guessed_aws_aliases,
                        has_unaliased_aws,
                        s3_repo_specs,
                        non_aws_specs,
                    )
                )
            for imp in imports:
                if imp == "C":
                    errors.append(f'{rel_str}: forbidden cgo import "C"')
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

    if s3_pkg_files:
        check_s3_exported_api(s3_pkg_files, all_pkg_decl_names, std_pkgs, errors)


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
