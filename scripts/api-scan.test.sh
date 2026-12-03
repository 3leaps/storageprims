#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Synthetic positive and negative controls for scripts/api-scan.sh and
# internal/tools/apiscan.
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "${repo_root}"

GOENV=off GOWORK=off GOFLAGS="" CGO_ENABLED=0 go test -mod=readonly -count=1 ./internal/tools/apiscan
./scripts/api-scan.sh >/dev/null

tmp="$(mktemp -d "${TMPDIR:-/tmp}/storageprims-apiscan-test.XXXXXX")"
trap 'rm -rf "${tmp}"' EXIT

mkdir -p "${tmp}/scripts" "${tmp}/internal/tools/apiscan" "${tmp}/internal/rooted" "${tmp}/local" "${tmp}/crates/demo/src"
cp "${repo_root}/go.mod" "${repo_root}/go.sum" "${tmp}/"
cp "${repo_root}/scripts/api-scan.sh" "${tmp}/scripts/api-scan.sh"
chmod +x "${tmp}/scripts/api-scan.sh"
cp "${repo_root}/internal/tools/apiscan/main.go" "${tmp}/internal/tools/apiscan/main.go"

cat >"${tmp}/internal/rooted/r.go" <<'EOF'
package rooted
type Root struct{}
EOF

cat >"${tmp}/local/clean.go" <<'EOF'
package local
import "github.com/3leaps/storageprims/internal/rooted"
type Provider struct{ r *rooted.Root }
EOF

cat >"${tmp}/crates/demo/src/lib.rs" <<'EOF'
pub fn ok() -> usize { 1 }
EOF

"${tmp}/scripts/api-scan.sh" >/dev/null

# Negative control 1: Go public package exposing golang.org/x/sys or internal/rooted type must fail.
cat >"${tmp}/local/leak.go" <<'EOF'
package local
import "github.com/3leaps/storageprims/internal/rooted"
func LeakRoot() *rooted.Root { return nil }
EOF

if "${tmp}/scripts/api-scan.sh" >/dev/null 2>&1; then
	echo "api-scan.test: expected Go internal/third-party leak to fail" >&2
	exit 1
fi
rm -f "${tmp}/local/leak.go"

# Negative control 1b: Go s3 package exposing AWS SDK v2 type must fail.
mkdir -p "${tmp}/s3"
cat >"${tmp}/s3/leak.go" <<'EOF'
package s3
import "github.com/aws/aws-sdk-go-v2/aws"
func LeakAWSConfig() aws.Config { return aws.Config{} }
EOF

if "${tmp}/scripts/api-scan.sh" >/dev/null 2>&1; then
	echo "api-scan.test: expected Go AWS SDK v2 leak from s3/ to fail" >&2
	exit 1
fi
rm -rf "${tmp}/s3"

# Negative control 2: Rust public signature naming a sibling *prims crate must fail.
cat >"${tmp}/crates/demo/src/lib.rs" <<'EOF'
pub fn bad(v: canonprims_json::Value) -> usize { 0 }
EOF

if "${tmp}/scripts/api-scan.sh" >/dev/null 2>&1; then
	echo "api-scan.test: expected Rust sibling crate leak to fail" >&2
	exit 1
fi

echo "[ok] api-scan.test: positive and negative controls passed"
