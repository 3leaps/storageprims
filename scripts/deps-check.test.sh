#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Negative controls for scripts/deps-check.sh: exercises the unmodified script
# copied into throwaway repositories (no production env-override flags),
# including inactive optional transitive Cargo dependencies (with workspace
# exclusion + proof that --all-features is load-bearing), unused Go module
# requirements, s3.test/ AWS imports, root/non-s3 test AWS imports, >128 KiB
# dependency lists, build-tagged Go source AWS/cgo/unapproved imports, real
# `go` external root_test.go packages, and failed Go queries.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd -P)"
orig="$root/scripts/deps-check.sh"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/storageprims-deps-check.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

# Real repository must pass.
"$orig" >/dev/null

new_ws() {
	rm -rf "$tmp/ws"
	mkdir -p "$tmp/ws/scripts" "$tmp/ws/crates/storageprims-core/src"
	cp "$orig" "$tmp/ws/scripts/deps-check.sh"
	chmod +x "$tmp/ws/scripts/deps-check.sh"
	cat >"$tmp/ws/Cargo.toml" <<'TOML'
[workspace]
resolver = "2"
members = ["crates/storageprims-core"]
TOML
	cat >"$tmp/ws/crates/storageprims-core/Cargo.toml" <<'TOML'
[package]
name = "storageprims-core"
version = "0.1.0"
edition = "2021"
TOML
	: >"$tmp/ws/crates/storageprims-core/src/lib.rs"
}

lock_ws() {
	(cd "$tmp/ws" && cargo generate-lockfile --offline -q)
}

expect_fail() {
	local label="$1" pattern="$2"
	shift 2
	local out
	if out=$("$@" 2>&1); then
		echo "deps-check control failed: $label passed" >&2
		exit 1
	fi
	grep -q -- "$pattern" <<<"$out" || {
		printf 'deps-check control failed: %s refused with unexpected message:\n%s\n' "$label" "$out" >&2
		exit 1
	}
}

new_ws
lock_ws
"$tmp/ws/scripts/deps-check.sh" >/dev/null

# 1. Direct sibling prim dependency refused.
new_ws
mkdir -p "$tmp/ext-prim/canonprims-core/src"
printf '[package]\nname = "canonprims-core"\nversion = "0.1.0"\nedition = "2021"\n' >"$tmp/ext-prim/canonprims-core/Cargo.toml"
: >"$tmp/ext-prim/canonprims-core/src/lib.rs"
printf '\n[dependencies]\ncanonprims-core = { path = "../../../ext-prim/canonprims-core" }\n' >>"$tmp/ws/crates/storageprims-core/Cargo.toml"
lock_ws
expect_fail 'direct canonprims-core' 'canonprims-core' "$tmp/ws/scripts/deps-check.sh"

# 2. Aliased sibling prim via package = "..." refused.
new_ws
mkdir -p "$tmp/ext-yaml/yamlprims/src"
printf '[package]\nname = "yamlprims"\nversion = "0.1.0"\nedition = "2021"\n' >"$tmp/ext-yaml/yamlprims/Cargo.toml"
: >"$tmp/ext-yaml/yamlprims/src/lib.rs"
printf '\n[dev-dependencies]\nhelper = { path = "../../../ext-yaml/yamlprims", package = "yamlprims" }\n' >>"$tmp/ws/crates/storageprims-core/Cargo.toml"
lock_ws
expect_fail 'aliased yamlprims' 'yamlprims' "$tmp/ws/scripts/deps-check.sh"

# 2b. Prefix-spoofed external prim (`storageprims-evilprims`) refused across
# Cargo.toml, Cargo.lock, and cargo metadata.
new_ws
mkdir -p "$tmp/ext-evil/storageprims-evilprims/src"
printf '[package]\nname = "storageprims-evilprims"\nversion = "0.1.0"\nedition = "2021"\n' >"$tmp/ext-evil/storageprims-evilprims/Cargo.toml"
: >"$tmp/ext-evil/storageprims-evilprims/src/lib.rs"
printf '\n[dependencies]\nstorageprims-evilprims = { path = "../../../ext-evil/storageprims-evilprims" }\n' >>"$tmp/ws/crates/storageprims-core/Cargo.toml"
lock_ws
expect_fail 'prefix-spoofed storageprims-evilprims' 'storageprims-evilprims' "$tmp/ws/scripts/deps-check.sh"

# 2c. Exact owned-crate name (`storageprims-ops` / `storageprims-core`) outside
# its canonical workspace path or with an external registry source in Cargo.lock
# must fail closed.
new_ws
mkdir -p "$tmp/ext-spoof/storageprims-ops/src"
printf '[package]\nname = "storageprims-ops"\nversion = "0.1.0"\nedition = "2021"\n' >"$tmp/ext-spoof/storageprims-ops/Cargo.toml"
: >"$tmp/ext-spoof/storageprims-ops/src/lib.rs"
printf '\n[dependencies]\nstorageprims-ops = { path = "../../../ext-spoof/storageprims-ops" }\n' >>"$tmp/ws/crates/storageprims-core/Cargo.toml"
lock_ws
expect_fail 'external-path spoofed storageprims-ops' 'storageprims-ops' "$tmp/ws/scripts/deps-check.sh"

new_ws
lock_ws
cat >>"$tmp/ws/Cargo.lock" <<'LOCK'

[[package]]
name = "storageprims-core"
version = "0.1.0"
source = "registry+https://github.com/rust-lang/crates.io-index"
checksum = "0000000000000000000000000000000000000000000000000000000000000000"
LOCK
expect_fail 'registry-sourced storageprims-core in Cargo.lock' 'forbidden package(s) in Cargo.lock: storageprims-core' "$tmp/ws/scripts/deps-check.sh"

# 3. Inactive optional transitive dependency pulling rsfulmen (--all-features):
# Place helper crates outside the workspace AND prove that omitting
# `--all-features` misses rsfulmen while unmodified deps-check.sh catches it.
new_ws
mkdir -p "$tmp/ext-opt/benign-helper/src" "$tmp/ext-opt/rsfulmen/src"
printf '[package]\nname = "rsfulmen"\nversion = "0.1.0"\nedition = "2021"\n' >"$tmp/ext-opt/rsfulmen/Cargo.toml"
: >"$tmp/ext-opt/rsfulmen/src/lib.rs"
cat >"$tmp/ext-opt/benign-helper/Cargo.toml" <<'TOML'
[package]
name = "benign-helper"
version = "0.1.0"
edition = "2021"
[dependencies]
rsfulmen = { path = "../rsfulmen" }
TOML
: >"$tmp/ext-opt/benign-helper/src/lib.rs"
cat >>"$tmp/ws/crates/storageprims-core/Cargo.toml" <<'TOML'
[features]
default = []
opt = ["dep:benign-helper"]
[dependencies]
benign-helper = { path = "../../../ext-opt/benign-helper", optional = true }
TOML
lock_ws
# Prove rsfulmen is excluded from workspace membership (invisible to default
# `cargo metadata --locked`, resolved only when `--all-features` is passed):
python3 -I -B - "$tmp/ws" <<'PY'
import json
import subprocess
import sys

ws = sys.argv[1]
default_meta = json.loads(
    subprocess.check_output(
        ["cargo", "metadata", "--locked", "--format-version", "1"], cwd=ws, text=True
    )
)
all_feat_meta = json.loads(
    subprocess.check_output(
        ["cargo", "metadata", "--locked", "--all-features", "--format-version", "1"],
        cwd=ws,
        text=True,
    )
)
assert [p["name"] for p in default_meta["packages"]] == ["storageprims-core"], default_meta["packages"]
assert "rsfulmen" in {p["name"] for p in all_feat_meta["packages"]}, all_feat_meta["packages"]
PY
expect_fail 'inactive optional transitive rsfulmen' 'rsfulmen' "$tmp/ws/scripts/deps-check.sh"

# 3b. Resolved helper crate declaring an unselected `optional = true` rsfulmen
# edge (not activated even by workspace `--all-features`) must also fail closed.
new_ws
cat >"$tmp/ext-opt/benign-helper/Cargo.toml" <<'TOML'
[package]
name = "benign-helper"
version = "0.1.0"
edition = "2021"
[dependencies]
rsfulmen = { path = "../rsfulmen", optional = true }
TOML
cat >>"$tmp/ws/crates/storageprims-core/Cargo.toml" <<'TOML'
[dependencies]
benign-helper = { path = "../../../ext-opt/benign-helper" }
TOML
lock_ws
expect_fail 'unselected transitive optional rsfulmen edge' 'rsfulmen' "$tmp/ws/scripts/deps-check.sh"

# 3b-ii. Multi-helper dormant optional chain (`storageprims-core -> helper-a ->
# optional helper-b -> rsfulmen`, where `helper-b` is unselected and outside
# repository manifest globs) must also fail closed.
new_ws
mkdir -p "$tmp/ext-chain/helper-a/src" "$tmp/ext-chain/helper-b/src" "$tmp/ext-chain/rsfulmen/src"
printf '[package]\nname = "rsfulmen"\nversion = "0.1.0"\nedition = "2021"\n' >"$tmp/ext-chain/rsfulmen/Cargo.toml"
: >"$tmp/ext-chain/rsfulmen/src/lib.rs"
cat >"$tmp/ext-chain/helper-b/Cargo.toml" <<'TOML'
[package]
name = "helper-b"
version = "0.1.0"
edition = "2021"
[dependencies]
rsfulmen = { path = "../rsfulmen" }
TOML
: >"$tmp/ext-chain/helper-b/src/lib.rs"
cat >"$tmp/ext-chain/helper-a/Cargo.toml" <<'TOML'
[package]
name = "helper-a"
version = "0.1.0"
edition = "2021"
[dependencies]
helper-b = { path = "../helper-b", optional = true }
TOML
: >"$tmp/ext-chain/helper-a/src/lib.rs"
cat >>"$tmp/ws/crates/storageprims-core/Cargo.toml" <<'TOML'
[dependencies]
helper-a = { path = "../../../ext-chain/helper-a" }
TOML
lock_ws
expect_fail 'multi-helper dormant optional chain to rsfulmen' 'rsfulmen' "$tmp/ws/scripts/deps-check.sh"

# 3b-iii. Dormant forbidden package present in Cargo.lock must fail closed.
new_ws
lock_ws
cat >>"$tmp/ws/Cargo.lock" <<'LOCK'

[[package]]
name = "canonprims"
version = "0.1.0"
LOCK
expect_fail 'dormant canonprims in Cargo.lock' 'forbidden package(s) in Cargo.lock: canonprims' "$tmp/ws/scripts/deps-check.sh"

# 3b-iv. Isolated nested Cargo workspaces (`tools/audit`, `bindings/group/python`)
# outside root workspace members must have BOTH their Cargo.lock and resolved
# metadata checked, and symlinked directories must fail closed.
new_ws
lock_ws
mkdir -p "$tmp/ws/tools/audit/src" "$tmp/ext-audit/benign/src" "$tmp/ext-audit/rsfulmen/src"
printf '[package]\nname = "rsfulmen"\nversion = "0.1.0"\nedition = "2021"\n' >"$tmp/ext-audit/rsfulmen/Cargo.toml"
: >"$tmp/ext-audit/rsfulmen/src/lib.rs"
cat >"$tmp/ext-audit/benign/Cargo.toml" <<'TOML'
[package]
name = "benign"
version = "0.1.0"
edition = "2021"
[dependencies]
rsfulmen = { path = "../rsfulmen" }
TOML
: >"$tmp/ext-audit/benign/src/lib.rs"
cat >"$tmp/ws/tools/audit/Cargo.toml" <<'TOML'
[workspace]

[package]
name = "audit-tool"
version = "0.1.0"
edition = "2021"
[dependencies]
benign = { path = "../../../ext-audit/benign" }
TOML
: >"$tmp/ws/tools/audit/src/lib.rs"
(cd "$tmp/ws/tools/audit" && cargo generate-lockfile --offline -q)
expect_fail 'isolated nested tools/audit workspace pulling rsfulmen' 'tools/audit/Cargo.lock: forbidden package(s) in Cargo.lock: rsfulmen' "$tmp/ws/scripts/deps-check.sh"
rm -rf "$tmp/ws/tools"

mkdir -p "$tmp/ws/bindings/group/python/src"
cat >"$tmp/ws/bindings/group/python/Cargo.toml" <<'TOML'
[workspace]

[package]
name = "py-binding"
version = "0.1.0"
edition = "2021"
TOML
: >"$tmp/ws/bindings/group/python/src/lib.rs"
(cd "$tmp/ws/bindings/group/python" && cargo generate-lockfile --offline -q)
cat >>"$tmp/ws/bindings/group/python/Cargo.lock" <<'LOCK'

[[package]]
name = "rsfulmen"
version = "0.1.0"
LOCK
expect_fail 'deep nested bindings/group/python Cargo.lock' 'bindings/group/python/Cargo.lock: forbidden package(s) in Cargo.lock: rsfulmen' "$tmp/ws/scripts/deps-check.sh"
rm -rf "$tmp/ws/bindings"

mkdir -p "$tmp/ws/tools"
ln -s "$tmp/ext-audit" "$tmp/ws/tools/linked"
expect_fail 'symlinked directory in Cargo scan' 'tools/linked: symlinked directory is forbidden' "$tmp/ws/scripts/deps-check.sh"
rm -rf "$tmp/ws/tools"

# 3b-v. Isolated workspace hidden inside `target/audit` even when
# `target/CACHEDIR.TAG` is present must fail closed.
new_ws
lock_ws
mkdir -p "$tmp/ws/target/audit/src"
printf 'Signature: 8a477f597d28d172789f06886806bc55\n' >"$tmp/ws/target/CACHEDIR.TAG"
cat >"$tmp/ws/target/audit/Cargo.toml" <<'TOML'
[workspace]

[package]
name = "cached-audit"
version = "0.1.0"
edition = "2021"
TOML
: >"$tmp/ws/target/audit/src/lib.rs"
(cd "$tmp/ws/target/audit" && cargo generate-lockfile --offline -q)
cat >>"$tmp/ws/target/audit/Cargo.lock" <<'LOCK'

[[package]]
name = "rsfulmen"
version = "0.1.0"
LOCK
expect_fail 'target/audit workspace with CACHEDIR.TAG' 'target/audit/Cargo.lock: forbidden package(s) in Cargo.lock: rsfulmen' "$tmp/ws/scripts/deps-check.sh"
rm -rf "$tmp/ws/target"

# 3b-vi. Positive workspace membership controls: `./crates/storageprims-core`
# plus multi-hop implicit in-workspace path helpers sharing root Cargo.lock
# must NOT be misclassified as missing member-local Cargo.lock files.
new_ws
cat >"$tmp/ws/Cargo.toml" <<'TOML'
[workspace]
resolver = "2"
members = ["./crates/storageprims-core"]
TOML
mkdir -p "$tmp/ws/helpers/h1/src" "$tmp/ws/helpers/h2/src"
printf '[package]\nname = "h2"\nversion = "0.1.0"\nedition = "2021"\n' >"$tmp/ws/helpers/h2/Cargo.toml"
: >"$tmp/ws/helpers/h2/src/lib.rs"
cat >"$tmp/ws/helpers/h1/Cargo.toml" <<'TOML'
[package]
name = "h1"
version = "0.1.0"
edition = "2021"
[dependencies]
h2 = { path = "../h2" }
TOML
: >"$tmp/ws/helpers/h1/src/lib.rs"
cat >>"$tmp/ws/crates/storageprims-core/Cargo.toml" <<'TOML'
[dependencies]
h1 = { path = "../../helpers/h1" }
TOML
lock_ws
"$tmp/ws/scripts/deps-check.sh" >/dev/null

# 3c. Without root go.mod, nested Go modules, stray .go/.syso files, or nested
# vendor directories must fail closed instead of skipping check_go.
new_ws
lock_ws
mkdir -p "$tmp/ws/sub"
printf 'module example.com/sub\n' >"$tmp/ws/sub/GO.MOD"
expect_fail 'nested GO.MOD without root go.mod' 'sub/GO.MOD: Go artifact present without canonical root go.mod' "$tmp/ws/scripts/deps-check.sh"
rm -rf "$tmp/ws/sub"
mkdir -p "$tmp/ws/sub/VENDOR"
expect_fail 'nested VENDOR without root go.mod' 'sub/VENDOR: Go vendor directory is forbidden without root go.mod' "$tmp/ws/scripts/deps-check.sh"
rm -rf "$tmp/ws/sub"

# 4. Go boundary controls using a deterministic stub `go` binary so offline CI
# and containers test >128 KiB outputs, unused requirements, s3.test/ imports,
# non-s3 test imports, root package imports, cgo, and query failures.
mkdir -p "$tmp/gobin"
cat >"$tmp/gobin/go" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
[[ "${GOENV:-}" == "off" && "${GOWORK:-}" == "off" && -z "${GOFLAGS:-}" ]] || {
	echo "unhermetic Go environment leaked into go invocation: GOENV=${GOENV:-} GOWORK=${GOWORK:-} GOFLAGS=${GOFLAGS:-}" >&2
	exit 2
}
mode="${STORAGEPRIMS_MOCK_GO_MODE:-clean}"
filtered=()
for arg in "$@"; do
	[[ "$arg" == -tags=* ]] || filtered+=("$arg")
done
set -- "${filtered[@]}"
if [[ "$1 $2" == "mod edit" ]]; then
	[[ "${4:-}" == */go.mod ]] || {
		echo "go mod edit not explicitly bound to root go.mod: $*" >&2
		exit 2
	}
	case "$mode" in
	unused-prim)
		printf '{"Module":{"Path":"github.com/3leaps/storageprims"},"Require":[{"Path":"github.com/3leaps/canonprims","Version":"v0.1.4"}]}\n'
		;;
	replace-dir)
		printf '{"Module":{"Path":"github.com/3leaps/storageprims"},"Replace":[{"Old":{"Path":"golang.org/x/sys"},"New":{"Path":"../sys"}}]}\n'
		;;
	*)
		printf '{"Module":{"Path":"github.com/3leaps/storageprims"},"Require":[{"Path":"github.com/aws/aws-sdk-go-v2","Version":"v1.48.0"},{"Path":"golang.org/x/sys","Version":"v0.50.0"}]}\n'
		;;
	esac
	exit 0
fi
if [[ "$1 $2 $3" == "list -mod=readonly -m" ]]; then
	printf 'github.com/3leaps/storageprims\ngithub.com/aws/aws-sdk-go-v2\ngolang.org/x/sys\n'
	[[ "$mode" != "resolved-gofulmen" ]] || printf 'github.com/fulmenhq/gofulmen\n'
	exit 0
fi
if [[ "$1 $2 $3" == "list -mod=readonly std" ]]; then
	printf 'errors\nfmt\ntesting\nnet/http\n'
	exit 0
fi
if [[ "$1 $2 $3" == "list -mod=readonly -f" ]]; then
	printf 'github.com/3leaps/storageprims\ngithub.com/3leaps/storageprims/storage\ngithub.com/3leaps/storageprims/local\ngithub.com/3leaps/storageprims/s3\ngithub.com/3leaps/storageprims/s3.test\ngithub.com/3leaps/storageprims/cmd/helper\n'
	exit 0
fi
if [[ "$1 $2 $3 $4" == "list -mod=readonly -deps -test" ]]; then
	if [[ "$*" == *"CgoFiles"* ]]; then
		if [[ "$mode" == "cgo" ]]; then
			printf 'github.com/3leaps/storageprims/local: cgo.go\n'
		elif [[ "$mode" == "transitive-cgo" && "${CGO_ENABLED:-}" == "1" ]]; then
			# Simulate an external dependency whose CgoFiles only activate under CGO_ENABLED=1.
			[[ "$*" == *"not .Standard"* ]] || {
				echo "CGO_ENABLED=1 CgoFiles query must filter not .Standard: $*" >&2
				exit 2
			}
			printf 'golang.org/x/sys/unix: cgo_linux.go\n'
		fi
		exit 0
	fi
	last="${*: -1}"
	if [[ "$last" == "./..." ]]; then
		printf 'github.com/3leaps/storageprims\t\ngithub.com/3leaps/storageprims_test [github.com/3leaps/storageprims.test]\tgithub.com/3leaps/storageprims\ngithub.com/3leaps/storageprims.test\t\ngithub.com/3leaps/storageprims/storage\t\ngithub.com/3leaps/storageprims/local\t\ngithub.com/3leaps/storageprims/s3\t\ngithub.com/3leaps/storageprims/s3.test\t\ngithub.com/aws/aws-sdk-go-v2/aws\t\ngolang.org/x/sys/unix\t\n'
		exit 0
	fi
	# Non-s3 isolation query must include root, s3.test, and arbitrary non-s3 packages, and exclude s3.
	[[ " $* " == *" github.com/3leaps/storageprims "* && " $* " == *" github.com/3leaps/storageprims/s3.test "* && " $* " == *" github.com/3leaps/storageprims/cmd/helper "* && " $* " != *" github.com/3leaps/storageprims/s3 "* ]] || {
		echo "bad non-s3 package classification in query: $*" >&2
		exit 2
	}
	[[ "$mode" != "non-s3-query-fail" ]] || {
		echo "simulated go list failure" >&2
		exit 1
	}
	if [[ "$mode" == "local-test-aws" ]]; then
		printf 'github.com/aws/aws-sdk-go-v2/aws [github.com/3leaps/storageprims/local.test]\tgithub.com/3leaps/storageprims/local\n'
	fi
	if [[ "$mode" == "s3-dot-test-aws" ]]; then
		printf 'github.com/aws/aws-sdk-go-v2/aws\t\n'
	fi
	if [[ "$mode" == "large-aws" ]]; then
		printf 'github.com/aws/aws-sdk-go-v2/service/s3\t\n'
		python3 -I -B -c 'print("\n".join(["github.com/3leaps/storageprims/storage\t"] * 4000))'
	fi
	printf 'github.com/3leaps/storageprims/storage\t\ngolang.org/x/sys/unix\t\n'
	exit 0
fi
echo "unexpected go invocation: $*" >&2
exit 2
STUB
chmod +x "$tmp/gobin/go"

new_ws
lock_ws
printf 'module github.com/3leaps/storageprims\n\ngo 1.26.0\n' >"$tmp/ws/go.mod"

PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=clean "$tmp/ws/scripts/deps-check.sh" >/dev/null
expect_fail 'GOFLAGS -mod=vendor' 'GOFLAGS contains forbidden flag' env PATH="$tmp/gobin:$PATH" GOFLAGS="-mod=vendor" STORAGEPRIMS_MOCK_GO_MODE=clean "$tmp/ws/scripts/deps-check.sh"
expect_fail 'GOFLAGS -modfile redirect' 'GOFLAGS contains forbidden flag' env PATH="$tmp/gobin:$PATH" GOFLAGS="-modfile=$tmp/clean.mod" STORAGEPRIMS_MOCK_GO_MODE=unused-prim "$tmp/ws/scripts/deps-check.sh"
expect_fail 'GOFLAGS -overlay hide' 'GOFLAGS contains forbidden flag' env PATH="$tmp/gobin:$PATH" GOFLAGS="-overlay=$tmp/overlay.json" STORAGEPRIMS_MOCK_GO_MODE=clean "$tmp/ws/scripts/deps-check.sh"
expect_fail 'GOENV override' 'GOENV override is forbidden' env PATH="$tmp/gobin:$PATH" GOENV="$tmp/persisted.env" STORAGEPRIMS_MOCK_GO_MODE=clean "$tmp/ws/scripts/deps-check.sh"
expect_fail 'unused canonprims require' 'unapproved module requirement: github.com/3leaps/canonprims' env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=unused-prim "$tmp/ws/scripts/deps-check.sh"
expect_fail 'replace directive' 'no replace directives' env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=replace-dir "$tmp/ws/scripts/deps-check.sh"
expect_fail 'resolved gofulmen module' 'unapproved module: github.com/fulmenhq/gofulmen' env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=resolved-gofulmen "$tmp/ws/scripts/deps-check.sh"
expect_fail 'cgo files' 'uses cgo' env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=cgo "$tmp/ws/scripts/deps-check.sh"
expect_fail 'transitive external cgo files under CGO_ENABLED=1' 'uses cgo under GOOS=linux GOARCH=amd64 CGO_ENABLED=1: golang.org/x/sys/unix: cgo_linux.go' env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=transitive-cgo "$tmp/ws/scripts/deps-check.sh"
expect_fail 'local test importing AWS' 'non-s3 Go package or test imports AWS SDK' env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=local-test-aws "$tmp/ws/scripts/deps-check.sh"
expect_fail 's3.test ordinary package importing AWS' 'non-s3 Go package or test imports AWS SDK' env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=s3-dot-test-aws "$tmp/ws/scripts/deps-check.sh"
expect_fail 'large >128 KiB AWS output' 'non-s3 Go package or test imports AWS SDK' env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=large-aws "$tmp/ws/scripts/deps-check.sh"
expect_fail 'failed non-s3 query' 'non-s3 packages failed' env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=non-s3-query-fail "$tmp/ws/scripts/deps-check.sh"

# 5. Build-tag-independent Go source scanner controls + real `go` controls.
mkdir -p "$tmp/ws/local" "$tmp/ws/s3" "$tmp/ws/s3.test"
cat >"$tmp/ws/root.go" <<'GO'
package storageprims
GO
cat >"$tmp/ws/root_test.go" <<'GO'
package storageprims_test

import (
	"testing"

	_ "github.com/3leaps/storageprims"
)

func TestRoot(t *testing.T) {}
GO
cat >"$tmp/ws/local/local.go" <<'GO'
package local

import "fmt"

func Name() string { return fmt.Sprint("local") }
GO
cat >"$tmp/ws/s3.test/pkg.go" <<'GO'
package s3dot

import "fmt"

func Name() string { return fmt.Sprint("s3dot") }
GO
cat >"$tmp/ws/s3/s3.go" <<'GO'
package s3

import "net/http"

var _ = http.MethodGet
GO

# If a real `go` toolchain is installed, run offline (`GOPROXY=off GOSUMDB=off`)
# against the real fixture first (verifying external `storageprims_test` and
# `s3.test/`), then exercise build-tag-guarded source bypasses against real `go`
# (or the stub `go` if real `go` is absent in minimal containers).
run_go_env=()
if command -v go >/dev/null 2>&1; then
	run_go_env=(env GOPROXY=off GOSUMDB=off)
else
	run_go_env=(env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=clean)
fi

"${run_go_env[@]}" "$tmp/ws/scripts/deps-check.sh" >/dev/null
"${run_go_env[@]}" GOFLAGS="-tags=integration" "$tmp/ws/scripts/deps-check.sh" >/dev/null

# Integration-tagged AWS import in local/ (invisible to default `go list`) must fail closed.
cat >"$tmp/ws/local/aws_integration_test.go" <<'GO'
//go:build integration

package local

import _ "github.com/aws/aws-sdk-go-v2/aws"
GO
expect_fail 'tagged non-s3 AWS source import' 'local/aws_integration_test.go: non-s3 Go source file imports AWS SDK' "${run_go_env[@]}" "$tmp/ws/scripts/deps-check.sh"
rm -f "$tmp/ws/local/aws_integration_test.go"

# Integration-tagged `import "C"` (including newline before `(` and hex escape) must fail closed.
cat >"$tmp/ws/local/cgo_integration.go" <<'GO'
//go:build integration

package local

import
(
	"\x43"
)
GO
expect_fail 'tagged cgo source import' 'local/cgo_integration.go: forbidden cgo import "C"' "${run_go_env[@]}" "$tmp/ws/scripts/deps-check.sh"
rm -f "$tmp/ws/local/cgo_integration.go"

# Build-tagged unapproved third-party import inside s3/ must fail closed.
cat >"$tmp/ws/s3/extra_tag.go" <<'GO'
//go:build debug

package s3

import _ "github.com/fulmenhq/gofulmen"
GO
expect_fail 'tagged unapproved Go import' 's3/extra_tag.go: unapproved Go source import: github.com/fulmenhq/gofulmen' "${run_go_env[@]}" "$tmp/ws/scripts/deps-check.sh"
rm -f "$tmp/ws/s3/extra_tag.go"

# Custom unknown build tag on non-s3 AWS import (invisible to both default and `-tags=integration` go list) must also fail closed via source scan.
cat >"$tmp/ws/local/aws_custom_tag_test.go" <<'GO'
//go:build bespoke_tag

package local

import _ "github.com/aws/aws-sdk-go-v2/aws"
GO
expect_fail 'custom-tagged non-s3 AWS source import' 'local/aws_custom_tag_test.go: non-s3 Go source file imports AWS SDK' "${run_go_env[@]}" "$tmp/ws/scripts/deps-check.sh"
rm -f "$tmp/ws/local/aws_custom_tag_test.go"

# Custom-tagged indirect/transitive import of repository `s3/` package from `local/` (single-hop and multi-hop) must fail closed.
mkdir -p "$tmp/ws/internal/hop"
cat >"$tmp/ws/local/hop1.go" <<'GO'
//go:build bespoke_a

package local

import _ "github.com/3leaps/storageprims/internal/hop"
GO
cat >"$tmp/ws/internal/hop/hop2.go" <<'GO'
//go:build bespoke_b

package hop

import _ "github.com/3leaps/storageprims/s3"
GO
expect_fail 'custom-tagged transitive local->internal->s3 import' 'transitively reaches S3/AWS' "${run_go_env[@]}" "$tmp/ws/scripts/deps-check.sh"
rm -rf "$tmp/ws/local/hop1.go" "$tmp/ws/internal"

# Buildable subdirectories named `bin/` or `target/` must NOT be pruned from Go safety checks.
mkdir -p "$tmp/ws/local/bin" "$tmp/ws/local/target" "$tmp/ws/bin"
cat >"$tmp/ws/local/bin/hidden_aws.go" <<'GO'
//go:build bespoke_tag

package binpkg

import _ "github.com/aws/aws-sdk-go-v2/aws"
GO
expect_fail 'local/bin hidden AWS import' 'local/bin/hidden_aws.go: non-s3 Go source file imports AWS SDK' "${run_go_env[@]}" "$tmp/ws/scripts/deps-check.sh"
rm -rf "$tmp/ws/local/bin"

cat >"$tmp/ws/local/target/hidden_cgo.go" <<'GO'
//go:build bespoke_tag

package targetpkg

import "C"
GO
expect_fail 'local/target hidden cgo import' 'local/target/hidden_cgo.go: forbidden cgo import "C"' "${run_go_env[@]}" "$tmp/ws/scripts/deps-check.sh"
rm -rf "$tmp/ws/local/target"

printf 'module example.com/nested\n' >"$tmp/ws/bin/go.mod"
expect_fail 'bin/go.mod nested module' 'bin/go.mod: nested go.mod is forbidden' "${run_go_env[@]}" "$tmp/ws/scripts/deps-check.sh"
rm -rf "$tmp/ws/bin"

# Lone CR (`\r`) inside `// ...\r/*` must not be converted into `\n` to mask imports.
python3 -I -B - "$tmp/ws/local/lone_cr_cgo.go" <<'PY'
from pathlib import Path
import sys

Path(sys.argv[1]).write_bytes(
    b'//go:build bespoke_tag\n\npackage local\n\n// comment\r/*\nimport "C"\n// */\n'
)
PY
expect_fail 'lone-CR masked cgo import' 'local/lone_cr_cgo.go: forbidden cgo import "C"' "${run_go_env[@]}" "$tmp/ws/scripts/deps-check.sh"
rm -f "$tmp/ws/local/lone_cr_cgo.go"

python3 -I -B - "$tmp/ws/local/lone_cr_aws.go" <<'PY'
from pathlib import Path
import sys

Path(sys.argv[1]).write_bytes(
    b'//go:build bespoke_tag\n\npackage local\n\n// comment\r/*\nimport _ "github.com/aws/aws-sdk-go-v2/aws"\n// */\n'
)
PY
expect_fail 'lone-CR masked AWS import' 'local/lone_cr_aws.go: non-s3 Go source file imports AWS SDK' "${run_go_env[@]}" "$tmp/ws/scripts/deps-check.sh"
rm -f "$tmp/ws/local/lone_cr_aws.go"

# Case-aliased `/S3` import and nested `GO.MOD` on case-insensitive filesystems must fail closed.
cat >"$tmp/ws/local/upper_s3.go" <<'GO'
//go:build bespoke_tag

package local

import _ "github.com/3leaps/storageprims/S3"
GO
expect_fail 'uppercase S3 import alias' 'local/upper_s3.go: non-s3 Go source file imports s3 package' "${run_go_env[@]}" "$tmp/ws/scripts/deps-check.sh"
rm -f "$tmp/ws/local/upper_s3.go"

mkdir -p "$tmp/ws/nested"
printf 'module example.com/nested\n' >"$tmp/ws/nested/GO.MOD"
expect_fail 'nested uppercase GO.MOD' 'nested/GO.MOD: nested GO.MOD is forbidden' "${run_go_env[@]}" "$tmp/ws/scripts/deps-check.sh"
rm -rf "$tmp/ws/nested"

mkdir -p "$tmp/ws/local/VENDOR"
expect_fail 'nested uppercase VENDOR with root go.mod' 'local/VENDOR: Go vendor directory is forbidden' "${run_go_env[@]}" "$tmp/ws/scripts/deps-check.sh"
rm -rf "$tmp/ws/local/VENDOR"

# 6. `s3/` import boundary controls (AWS SDK allowed inside `s3/`, while
# `reflect`, `unsafe`, and dot-imports inside `s3/` fail closed; exported Go API
# type checks run via `go/packages` + `go/types` once root `go.mod` lands).
cat >"$tmp/ws/s3/store.go" <<'GO'
package s3

import (
	"github.com/aws/aws-sdk-go-v2/aws"
	awss3 "github.com/aws/aws-sdk-go-v2/service/s3"
)

type Store struct {
	client *awss3.Client
	cfg    aws.Config
}
GO
PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=clean "$tmp/ws/scripts/deps-check.sh" >/dev/null

cat >"$tmp/ws/s3/bad_reflect.go" <<'GO'
package s3

import _ "reflect"
GO
expect_fail 's3 reflect import' 's3/bad_reflect.go: forbidden reflect import in s3 package' env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=clean "$tmp/ws/scripts/deps-check.sh"
rm -f "$tmp/ws/s3/bad_reflect.go"

cat >"$tmp/ws/s3/bad_unsafe.go" <<'GO'
package s3

import _ "unsafe"
GO
expect_fail 's3 unsafe import' 's3/bad_unsafe.go: forbidden unsafe import in s3 package' env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=clean "$tmp/ws/scripts/deps-check.sh"
rm -f "$tmp/ws/s3/bad_unsafe.go" "$tmp/ws/s3/store.go"

# Ordinary s3.test/ source importing AWS must fail closed at source scan too.
cat >"$tmp/ws/s3.test/aws.go" <<'GO'
package s3dot

import _ "github.com/aws/aws-sdk-go-v2/aws"
GO
expect_fail 's3.test source AWS import' 's3.test/aws.go: non-s3 Go source file imports AWS SDK' "${run_go_env[@]}" "$tmp/ws/scripts/deps-check.sh"
rm -f "$tmp/ws/s3.test/aws.go"

echo "[ok] deps-check controls: sibling prims, optional transitive, Go modules, cgo, s3.test, tagged sources, and large-output gates verified"
