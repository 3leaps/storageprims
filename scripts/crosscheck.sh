#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Profile B cross-language agreement gate (`make crosscheck`):
# 1. Runs the reference K+1-slot lexical DFS listing oracle (`scripts/listing_oracle.py`).
# 2. Grades both Rust (`storageprims-core`) and Go (`storage/`) against
#    `conformance/core/v1/uri-and-selectors.json` and requires byte-identical JSONL output.
# 3. Grades both Rust (`storageprims-local`) and Go (`local/`) against
#    `conformance/local/v1/scenarios.json` and requires byte-identical JSONL output.
# 4. Grades both Rust (`storageprims-s3`) and Go (`s3/`) against
#    `conformance/s3/v1/scenarios.json` and requires byte-identical JSONL output.
# 5. Grades both Rust (`storageprims-ops`) and Go (`ops/`) against
#    `conformance/ops/v1/scenarios.json` and requires byte-identical JSONL output.
# 6. Materializes seeded directory hierarchies (including reserved temporary
#    aliases, empty directories, UTF-8 accents, and mixed-case prefixes) and
#    verifies byte-for-byte agreement between Rust `local_diff_driver` and Go `localdiff`.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd -P)"
if [ -n "${PYTHON:-}" ]; then
	python="${PYTHON}"
elif command -v python3 >/dev/null 2>&1 && python3 -c 'import sys' >/dev/null 2>&1; then
	python="python3"
else
	python="python"
fi
seeds="${STORAGEPRIMS_CROSSCHECK_SEEDS:-20261201 20261202 20261203}"
work="$(mktemp -d "${TMPDIR:-/tmp}/storageprims-crosscheck.XXXXXX")"
trap 'rm -rf "${work}"' EXIT

cd "${root}"

"${python}" -I -B scripts/listing_oracle.py

run_step() {
	local label="$1"
	shift
	if ! "$@" >"${work}/${label}.log" 2>&1; then
		echo "crosscheck: ${label} failed:" >&2
		tail -n 50 "${work}/${label}.log" >&2
		return 1
	fi
}

status=0
run_step rust-core env STORAGEPRIMS_CONFORMANCE_OUT="${work}/rust.core.jsonl" \
	cargo test --locked -p storageprims-core --test conformance_vectors core_conformance_vectors || status=1
run_step go-core env GOENV=off GOWORK=off GOFLAGS="" CGO_ENABLED=0 \
	STORAGEPRIMS_CONFORMANCE_OUT="${work}/go.core.jsonl" \
	go test -mod=readonly -count=1 -run '^TestCoreConformanceVectors$' ./storage || status=1

if [ ! -s "${work}/rust.core.jsonl" ] || [ ! -s "${work}/go.core.jsonl" ]; then
	echo "crosscheck: core conformance produced empty output" >&2
	exit 1
fi
if ! cmp -s "${work}/rust.core.jsonl" "${work}/go.core.jsonl"; then
	echo "crosscheck: core conformance results differ (rust vs go):" >&2
	diff -u "${work}/rust.core.jsonl" "${work}/go.core.jsonl" | head -n 40 >&2
	exit 1
fi

run_step rust-local env STORAGEPRIMS_CONFORMANCE_OUT="${work}/rust.local.jsonl" \
	cargo test --locked -p storageprims-local --test conformance_vectors local_conformance_vectors || status=1
run_step go-local env GOENV=off GOWORK=off GOFLAGS="" CGO_ENABLED=0 \
	STORAGEPRIMS_CONFORMANCE_OUT="${work}/go.local.jsonl" \
	go test -mod=readonly -count=1 -run '^TestLocalConformanceVectors$' ./local || status=1

if [ ! -s "${work}/rust.local.jsonl" ] || [ ! -s "${work}/go.local.jsonl" ]; then
	echo "crosscheck: local conformance produced empty output" >&2
	exit 1
fi
if ! cmp -s "${work}/rust.local.jsonl" "${work}/go.local.jsonl"; then
	echo "crosscheck: local conformance results differ (rust vs go):" >&2
	diff -u "${work}/rust.local.jsonl" "${work}/go.local.jsonl" | head -n 40 >&2
	exit 1
fi

run_step rust-s3 env STORAGEPRIMS_CONFORMANCE_OUT="${work}/rust.s3.jsonl" \
	cargo test --locked -p storageprims-s3 --test conformance_vectors s3_conformance_vectors || status=1
run_step go-s3 env GOENV=off GOWORK=off GOFLAGS="" CGO_ENABLED=0 \
	STORAGEPRIMS_CONFORMANCE_OUT="${work}/go.s3.jsonl" \
	go test -mod=readonly -count=1 -run '^TestS3ConformanceVectors$' ./s3 || status=1

if [ ! -s "${work}/rust.s3.jsonl" ] || [ ! -s "${work}/go.s3.jsonl" ]; then
	echo "crosscheck: s3 conformance produced empty output" >&2
	exit 1
fi
if ! cmp -s "${work}/rust.s3.jsonl" "${work}/go.s3.jsonl"; then
	echo "crosscheck: s3 conformance results differ (rust vs go):" >&2
	diff -u "${work}/rust.s3.jsonl" "${work}/go.s3.jsonl" | head -n 40 >&2
	exit 1
fi

run_step rust-ops env STORAGEPRIMS_CONFORMANCE_OUT="${work}/rust.ops.jsonl" \
	cargo test --locked -p storageprims-ops --test conformance_vectors ops_conformance_vectors || status=1
run_step go-ops env GOENV=off GOWORK=off GOFLAGS="" CGO_ENABLED=0 \
	STORAGEPRIMS_CONFORMANCE_OUT="${work}/go.ops.jsonl" \
	go test -mod=readonly -count=1 -run '^TestOpsConformanceVectors$' ./ops || status=1

if [ ! -s "${work}/rust.ops.jsonl" ] || [ ! -s "${work}/go.ops.jsonl" ]; then
	echo "crosscheck: ops conformance produced empty output" >&2
	exit 1
fi
if ! cmp -s "${work}/rust.ops.jsonl" "${work}/go.ops.jsonl"; then
	echo "crosscheck: ops conformance results differ (rust vs go):" >&2
	diff -u "${work}/rust.ops.jsonl" "${work}/go.ops.jsonl" | head -n 40 >&2
	exit 1
fi

if [ "${status}" -ne 0 ]; then
	exit 1
fi

rust_driver="$(
	cargo build --quiet --locked -p storageprims-local --example local_diff_driver --message-format=json |
		"${python}" -I -B -c '
import json, sys
for line in sys.stdin:
    msg = json.loads(line)
    if msg.get("reason") == "compiler-artifact" and msg.get("target", {}).get("name") == "local_diff_driver" and msg.get("executable"):
        print(msg["executable"])
'
)"
go_driver="${work}/localdiff-go"
case "$(uname -s)" in
MINGW* | MSYS* | CYGWIN*) go_driver="${go_driver}.exe" ;;
esac
GOENV=off GOWORK=off GOFLAGS="" CGO_ENABLED=0 go build -mod=readonly -o "${go_driver}" ./internal/tools/localdiff

for seed in ${seeds}; do
	fx_dir="${work}/tree-${seed}"
	"${python}" -I -B - "${fx_dir}" "${seed}" <<'PY'
from pathlib import Path
import os
import random
import sys

root = Path(sys.argv[1])
seed = int(sys.argv[2])
rng = random.Random(seed)
root.mkdir(parents=True, exist_ok=True)

names = ["a", "a-b", "a.txt", "a0", "b", "z", "é", "Reports"]

def populate(cur: Path, depth: int) -> None:
    pool = list(names)
    rng.shuffle(pool)
    for name in pool[: rng.randrange(1, len(pool) + 1)]:
        p = cur / name
        if depth > 0 and rng.random() < 0.45:
            p.mkdir(exist_ok=True)
            if rng.random() < 0.8:
                populate(p, depth - 1)
        else:
            payload = bytes((seed + i) & 0xFF for i in range(rng.randrange(0, 64)))
            p.write_bytes(payload)
            os.utime(p, (1_700_000_000 + seed % 10_000, 1_700_000_000 + seed % 10_000))

populate(root, 3)
(root / ".storageprims-tmp-stale").write_bytes(b"hidden")
(root / ".STORAGEPRIMS-TMP-UPPER").write_bytes(b"hidden")
(root / "empty-dir").mkdir(exist_ok=True)
PY

	"${rust_driver}" "${fx_dir}" >"${work}/rust.diff.${seed}"
	"${go_driver}" "${fx_dir}" >"${work}/go.diff.${seed}"
	if ! cmp -s "${work}/rust.diff.${seed}" "${work}/go.diff.${seed}"; then
		echo "crosscheck: seeded directory driver mismatch for seed ${seed}:" >&2
		diff -u "${work}/rust.diff.${seed}" "${work}/go.diff.${seed}" | head -n 40 >&2
		exit 1
	fi
done

core_count="$(wc -l <"${work}/rust.core.jsonl" | tr -d ' ')"
local_count="$(wc -l <"${work}/rust.local.jsonl" | tr -d ' ')"
s3_count="$(wc -l <"${work}/rust.s3.jsonl" | tr -d ' ')"
ops_count="$(wc -l <"${work}/rust.ops.jsonl" | tr -d ' ')"
echo "[ok] crosscheck: Rust and Go agree (${core_count} core, ${local_count} local, ${s3_count} s3, ${ops_count} ops steps, seeds: ${seeds})"
