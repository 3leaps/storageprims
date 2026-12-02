#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Exported-API scan (crucible repository-classes P7 & ADR-0005 Guardrail 1):
# - Go: internal/tools/apiscan type-checks every non-internal package across all
#   5 estate targets (CGO_ENABLED=0) and rejects any reachable third-party
#   (github.com/aws/*, smithy-go, golang.org/x/sys/*, sibling *prims) or
#   internal/* type in exported declarations.
# - Rust: verifies no `pub use` / `pub extern crate` or public item signature in
#   `crates/` exposes a sibling *prims or rsfulmen crate path.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "${root}"

work="$(mktemp -d "${TMPDIR:-/tmp}/storageprims-apiscan.XXXXXX")"
trap 'rm -rf "${work}"' EXIT

apiscan_bin="${work}/apiscan"
case "$(uname -s)" in
MINGW* | MSYS* | CYGWIN*) apiscan_bin="${apiscan_bin}.exe" ;;
esac

GOENV=off GOWORK=off GOFLAGS="" CGO_ENABLED=0 go build -mod=readonly -o "${apiscan_bin}" ./internal/tools/apiscan

fail=0
for cell in "linux amd64" "linux arm64" "darwin arm64" "windows amd64" "windows arm64"; do
	# shellcheck disable=SC2086
	set -- ${cell}
	if ! GOENV=off GOWORK=off GOFLAGS="" CGO_ENABLED=0 GOOS="$1" GOARCH="$2" "${apiscan_bin}"; then
		echo "api-scan: Go exported-API scan failed under GOOS=$1 GOARCH=$2" >&2
		fail=1
	fi
done

SIBLING_RS='\b(?:[a-z0-9_]*prims|rsfulmen)(?:_[a-z0-9_]+)?::'
if ! python3 -I -B - "${root}" "${SIBLING_RS}" <<'PY'
import pathlib
import re
import sys

root = pathlib.Path(sys.argv[1])
sib_re = re.compile(sys.argv[2])
own_re = re.compile(r"\bstorageprims(?:_[a-z0-9_]+)?::")
pub_use_re = re.compile(r"^\s*pub(?:\([a-z]+\))?\s+(?:use|extern\s+crate)\s+")
pub_sig_re = re.compile(r"^\s*pub(?:\([a-z]+\))?\s+(?:fn|struct|enum|trait|type|const|static)\b")

bad = False
for rs in sorted((root / "crates").rglob("*.rs")):
    if "target" in rs.parts:
        continue
    for lineno, line in enumerate(rs.read_text(encoding="utf-8").splitlines(), 1):
        if pub_use_re.search(line) or pub_sig_re.search(line):
            cleaned = own_re.sub("", line)
            if sib_re.search(cleaned):
                print(
                    f"api-scan: Rust public API names a sibling crate in {rs.relative_to(root)}:{lineno}: {line.strip()}",
                    file=sys.stderr,
                )
                bad = True
sys.exit(1 if bad else 0)
PY
then
	fail=1
fi

if [ "${fail}" -ne 0 ]; then
	exit 1
fi
echo "[ok] api-scan: Go and Rust exported APIs verified clean"
