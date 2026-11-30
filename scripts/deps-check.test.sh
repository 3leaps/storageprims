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

# 6. `s3/` public API isolation controls (using stubbed `go` so AWS SDK imports
# inside `s3/` can be tested offline without fetching external modules):
# unexported AWS fields/helpers pass; exported AWS/Smithy signatures, fields,
# embedded types, variables, and intra-package type aliases fail closed.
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

func newInternal(cfg aws.Config) *Store {
	return &Store{cfg: cfg}
}

func New(bucket string) (*Store, error) {
	_ = bucket
	return newInternal(aws.Config{}), nil
}
GO
PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=clean "$tmp/ws/scripts/deps-check.sh" >/dev/null

cat >"$tmp/ws/s3/leak_fn.go" <<'GO'
package s3

import "github.com/aws/aws-sdk-go-v2/aws"

func NewFromAWS(cfg aws.Config) *Store { return &Store{cfg: cfg} }
GO
expect_fail 'exported s3 func leaking aws.Config' 's3/leak_fn.go: exported s3 func/method NewFromAWS exposes AWS/Smithy SDK type' env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=clean "$tmp/ws/scripts/deps-check.sh"
rm -f "$tmp/ws/s3/leak_fn.go"

cat >"$tmp/ws/s3/leak_struct.go" <<'GO'
package s3

import awss3 "github.com/aws/aws-sdk-go-v2/service/s3"

type Exposed struct {
	Client *awss3.Client
}
GO
expect_fail 'exported s3 struct field leaking awss3.Client' 's3/leak_struct.go: exported s3 type Exposed exposes AWS/Smithy SDK type' env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=clean "$tmp/ws/scripts/deps-check.sh"
rm -f "$tmp/ws/s3/leak_struct.go"

cat >"$tmp/ws/s3/leak_alias.go" <<'GO'
package s3

import "github.com/aws/smithy-go"

type hiddenErr = smithy.OperationError

func (s *Store) LastSDKError() *hiddenErr { return nil }
GO
expect_fail 'exported s3 method leaking smithy via unexported type alias' 's3/leak_alias.go: exported s3 func/method LastSDKError exposes AWS/Smithy SDK type' env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=clean "$tmp/ws/scripts/deps-check.sh"
rm -f "$tmp/ws/s3/leak_alias.go"

# Anonymous struct/interface/slice result types, rune-terminated consts,
# inferred var/const/func-value aliases, inherited grouped consts, and
# cross-package `s3/internal/...` SDK type aliases must all fail closed.
cat >"$tmp/ws/s3/leak_anon.go" <<'GO'
package s3

import "github.com/aws/aws-sdk-go-v2/aws"

const sep = '/'
func LeakAnonStruct() []struct{ Config aws.Config } { return nil }
GO
expect_fail 'anonymous struct slice return after rune const' 's3/leak_anon.go: exported s3 func/method LeakAnonStruct exposes AWS/Smithy SDK type' env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=clean "$tmp/ws/scripts/deps-check.sh"
rm -f "$tmp/ws/s3/leak_anon.go"

cat >"$tmp/ws/s3/leak_iface.go" <<'GO'
package s3

import "github.com/aws/aws-sdk-go-v2/aws"

func LeakAnonIface() interface{ Config() aws.Config } { return nil }
GO
expect_fail 'anonymous interface return type' 's3/leak_iface.go: exported s3 func/method LeakAnonIface exposes AWS/Smithy SDK type' env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=clean "$tmp/ws/scripts/deps-check.sh"
rm -f "$tmp/ws/s3/leak_iface.go"

cat >"$tmp/ws/s3/leak_var_chain.go" <<'GO'
package s3

import "github.com/aws/aws-sdk-go-v2/aws"

var hiddenCfg = aws.Config{}
var ExposedCfg = hiddenCfg
GO
expect_fail 'inferred var chain leaking aws.Config' 's3/leak_var_chain.go: exported s3 var/const ExposedCfg exposes AWS/Smithy SDK type' env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=clean "$tmp/ws/scripts/deps-check.sh"
rm -f "$tmp/ws/s3/leak_var_chain.go"

cat >"$tmp/ws/s3/leak_fn_val.go" <<'GO'
package s3

var ExposedFnAlias = newInternal
GO
expect_fail 'exported var aliasing private func taking aws.Config' 's3/leak_fn_val.go: exported s3 var/const ExposedFnAlias exposes AWS/Smithy SDK type' env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=clean "$tmp/ws/scripts/deps-check.sh"
rm -f "$tmp/ws/s3/leak_fn_val.go"

cat >"$tmp/ws/s3/leak_const_group.go" <<'GO'
package s3

import "github.com/aws/aws-sdk-go-v2/service/s3/types"

const (
	hiddenPayer = types.RequestPayerBucketOwner
	ExposedPayer
)
GO
expect_fail 'inherited grouped const leaking SDK enum' 's3/leak_const_group.go: exported s3 var/const ExposedPayer exposes AWS/Smithy SDK type' env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=clean "$tmp/ws/scripts/deps-check.sh"
rm -f "$tmp/ws/s3/leak_const_group.go"

mkdir -p "$tmp/ws/s3/internal/impl"
cat >"$tmp/ws/s3/internal/impl/impl.go" <<'GO'
package impl

import "github.com/aws/aws-sdk-go-v2/aws"

type Config = aws.Config
GO
cat >"$tmp/ws/s3/use_internal_privately.go" <<'GO'
package s3

import "github.com/3leaps/storageprims/s3/internal/impl"

type privateHolder struct {
	cfg impl.Config
}
GO
PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=clean "$tmp/ws/scripts/deps-check.sh" >/dev/null

cat >"$tmp/ws/s3/reexport_internal.go" <<'GO'
package s3

import "github.com/3leaps/storageprims/s3/internal/impl"

func LeakInternalConfig() impl.Config { var c impl.Config; return c }
GO
expect_fail 're-exporting s3/internal SDK alias in public s3' 's3/reexport_internal.go: exported s3 func/method LeakInternalConfig exposes AWS/Smithy SDK type' env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=clean "$tmp/ws/scripts/deps-check.sh"
rm -f "$tmp/ws/s3/reexport_internal.go"

# Positive controls: parameter/result variable names shadowing a private SDK var,
# non-SDK struct fields sharing a field name (`cfg`), and sanitized SDK-to-neutral
# error translation (including Smithy deserialize middleware closures) must pass.
cat >"$tmp/ws/s3/clean_controls.go" <<'GO'
package s3

import (
	"errors"
	"fmt"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/smithy-go"
	"github.com/aws/smithy-go/middleware"
)

var config aws.Config

func ShadowParam(config string) string { return config }
func ShadowResult() (config string)    { return "" }

type safeHolder struct {
	cfg string
}

var sh safeHolder
var SafeCfg = sh.cfg

func translateErr(err error) error {
	var apiErr smithy.APIError
	if errors.As(err, &apiErr) {
		return fmt.Errorf("s3 operation failed: %s", apiErr.ErrorCode())
	}
	return errors.New("s3 transport failed")
}

func (s *Store) GetClean(key string) error {
	if key == "" {
		err := errors.New("empty key")
		return err
	}
	_ = middleware.DeserializeMiddlewareFunc(
		"receipt",
		func(in middleware.DeserializeInput, next middleware.DeserializeHandler) (
			out middleware.DeserializeOutput, md middleware.Metadata, err error,
		) {
			out, md, err = next.HandleDeserialize(nil, in)
			if err != nil {
				return out, md, err
			}
			return out, md, nil
		},
	)
	_, err := s.client.GetObject(nil, nil)
	if err != nil {
		return translateErr(err)
	}
	return nil
}
GO
PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=clean "$tmp/ws/scripts/deps-check.sh" >/dev/null
rm -f "$tmp/ws/s3/clean_controls.go"

# Selector, method-value, method-expression, function-field, and SDK-receiver field leaks must fail closed.
cat >"$tmp/ws/s3/holder_base.go" <<'GO'
package s3

import "github.com/aws/aws-sdk-go-v2/aws"

type holder struct {
	cfg aws.Config
	fn  func(aws.Config)
}

func (holder) configure(c aws.Config) { _ = c }
func makeHolder() holder              { return holder{} }

var holderInst = holder{}
var hiddenSDKCfg aws.Config
GO

cat >"$tmp/ws/s3/leak_sel_field.go" <<'GO'
package s3

var ExposedField = holderInst.cfg
GO
expect_fail 'inferred var via private struct SDK field selector' 's3/leak_sel_field.go: exported s3 var/const ExposedField exposes AWS/Smithy SDK type' env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=clean "$tmp/ws/scripts/deps-check.sh"
rm -f "$tmp/ws/s3/leak_sel_field.go"

cat >"$tmp/ws/s3/leak_call_field.go" <<'GO'
package s3

var ExposedCallField = makeHolder().cfg
GO
expect_fail 'inferred var via helper-return SDK field selector' 's3/leak_call_field.go: exported s3 var/const ExposedCallField exposes AWS/Smithy SDK type' env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=clean "$tmp/ws/scripts/deps-check.sh"
rm -f "$tmp/ws/s3/leak_call_field.go"

cat >"$tmp/ws/s3/leak_sdk_recv.go" <<'GO'
package s3

var ExposedSDKField = hiddenSDKCfg.Credentials
GO
expect_fail 'inferred var via SDK struct field selector' 's3/leak_sdk_recv.go: exported s3 var/const ExposedSDKField exposes AWS/Smithy SDK type' env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=clean "$tmp/ws/scripts/deps-check.sh"
rm -f "$tmp/ws/s3/leak_sdk_recv.go"

cat >"$tmp/ws/s3/leak_mval.go" <<'GO'
package s3

var ExposedMethodVal = holderInst.configure
GO
expect_fail 'inferred var via private method value taking aws.Config' 's3/leak_mval.go: exported s3 var/const ExposedMethodVal exposes AWS/Smithy SDK type' env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=clean "$tmp/ws/scripts/deps-check.sh"
rm -f "$tmp/ws/s3/leak_mval.go"

cat >"$tmp/ws/s3/leak_mexpr.go" <<'GO'
package s3

var ExposedMethodExpr = holder.configure
GO
expect_fail 'inferred var via method expression taking aws.Config' 's3/leak_mexpr.go: exported s3 var/const ExposedMethodExpr exposes AWS/Smithy SDK type' env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=clean "$tmp/ws/scripts/deps-check.sh"
rm -f "$tmp/ws/s3/leak_mexpr.go"

cat >"$tmp/ws/s3/leak_comp_mval.go" <<'GO'
package s3

var ExposedCompMethod = holder{}.configure
GO
expect_fail 'inferred var via composite-literal method value' 's3/leak_comp_mval.go: exported s3 var/const ExposedCompMethod exposes AWS/Smithy SDK type' env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=clean "$tmp/ws/scripts/deps-check.sh"
rm -f "$tmp/ws/s3/leak_comp_mval.go"

cat >"$tmp/ws/s3/leak_fn_field.go" <<'GO'
package s3

var ExposedFnField = holderInst.fn
GO
expect_fail 'inferred var via private func-valued field' 's3/leak_fn_field.go: exported s3 var/const ExposedFnField exposes AWS/Smithy SDK type' env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=clean "$tmp/ws/scripts/deps-check.sh"
rm -f "$tmp/ws/s3/leak_fn_field.go" "$tmp/ws/s3/holder_base.go"

# Non-test internal source declaring `*_test` package name or split platform package names must retain provenance.
mkdir -p "$tmp/ws/s3/internal/sdkbridge"
cat >"$tmp/ws/s3/internal/sdkbridge/bridge.go" <<'GO'
package sdkbridge_test

import "github.com/aws/aws-sdk-go-v2/aws"

type Config = aws.Config
GO
cat >"$tmp/ws/s3/reexport_test_named_pkg.go" <<'GO'
package s3

import "github.com/3leaps/storageprims/s3/internal/sdkbridge"

type LeakTestNamed = sdkbridge_test.Config
GO
expect_fail 're-exporting internal package with _test package clause' 's3/reexport_test_named_pkg.go: exported s3 type LeakTestNamed exposes AWS/Smithy SDK type' env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=clean "$tmp/ws/scripts/deps-check.sh"
rm -rf "$tmp/ws/s3/reexport_test_named_pkg.go" "$tmp/ws/s3/internal/sdkbridge"

mkdir -p "$tmp/ws/s3/internal/plat"
cat >"$tmp/ws/s3/internal/plat/a_unix.go" <<'GO'
//go:build !windows

package implunix

import "github.com/aws/aws-sdk-go-v2/aws"

type Config = aws.Config
GO
cat >"$tmp/ws/s3/internal/plat/b_windows.go" <<'GO'
//go:build windows

package implwin

import "github.com/aws/aws-sdk-go-v2/aws"

type Config = aws.Config
GO
cat >"$tmp/ws/s3/reexport_win_pkg.go" <<'GO'
//go:build windows

package s3

import "github.com/3leaps/storageprims/s3/internal/plat"

type LeakWinConfig = implwin.Config
GO
expect_fail 're-exporting alternate platform package name from s3/internal' 's3/reexport_win_pkg.go: exported s3 type LeakWinConfig exposes AWS/Smithy SDK type' env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=clean "$tmp/ws/scripts/deps-check.sh"
rm -rf "$tmp/ws/s3/reexport_win_pkg.go" "$tmp/ws/s3/internal/plat"

# Exported functions returning raw or `%w`/joined/helper-wrapped AWS/Smithy error values must fail closed.
cat >"$tmp/ws/s3/leak_err_raw.go" <<'GO'
package s3

func (s *Store) LeakRawErr() error {
	_, err := s.client.GetObject(nil, nil)
	if err != nil {
		return err
	}
	return nil
}
GO
expect_fail 'exported s3 method returning raw SDK error' 's3/leak_err_raw.go: exported s3 func/method LeakRawErr exposes AWS/Smithy SDK error value' env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=clean "$tmp/ws/scripts/deps-check.sh"
rm -f "$tmp/ws/s3/leak_err_raw.go"

cat >"$tmp/ws/s3/leak_err_wrap.go" <<'GO'
package s3

import "fmt"

func (s *Store) LeakWrappedErr() error {
	_, err := s.client.GetObject(nil, nil)
	if err != nil {
		return fmt.Errorf("s3 get failed: %w", err)
	}
	return nil
}
GO
expect_fail 'exported s3 method wrapping SDK error with %w' 's3/leak_err_wrap.go: exported s3 func/method LeakWrappedErr exposes AWS/Smithy SDK error value' env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=clean "$tmp/ws/scripts/deps-check.sh"
rm -f "$tmp/ws/s3/leak_err_wrap.go"

cat >"$tmp/ws/s3/leak_err_join.go" <<'GO'
package s3

import "errors"

func (s *Store) LeakJoinedErr() error {
	_, err := s.client.GetObject(nil, nil)
	return errors.Join(err)
}
GO
expect_fail 'exported s3 method joining SDK error' 's3/leak_err_join.go: exported s3 func/method LeakJoinedErr exposes AWS/Smithy SDK error value' env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=clean "$tmp/ws/scripts/deps-check.sh"
rm -f "$tmp/ws/s3/leak_err_join.go"

cat >"$tmp/ws/s3/leak_err_lit.go" <<'GO'
package s3

import "github.com/aws/smithy-go"

func LeakSmithyLiteral() error {
	return &smithy.GenericAPIError{Code: "AccessDenied"}
}
GO
expect_fail 'exported s3 func returning Smithy error literal' 's3/leak_err_lit.go: exported s3 func/method LeakSmithyLiteral exposes AWS/Smithy SDK error value' env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=clean "$tmp/ws/scripts/deps-check.sh"
rm -f "$tmp/ws/s3/leak_err_lit.go"

cat >"$tmp/ws/s3/leak_err_helper.go" <<'GO'
package s3

import "fmt"

func wrapHelper(err error) error {
	return fmt.Errorf("wrapped: %w", err)
}

func (s *Store) LeakHelperWrappedErr() error {
	_, err := s.client.GetObject(nil, nil)
	return wrapHelper(err)
}
GO
expect_fail 'exported s3 method returning SDK error via helper %w wrapper' 's3/leak_err_helper.go: exported s3 func/method LeakHelperWrappedErr exposes AWS/Smithy SDK error value' env PATH="$tmp/gobin:$PATH" STORAGEPRIMS_MOCK_GO_MODE=clean "$tmp/ws/scripts/deps-check.sh"
rm -f "$tmp/ws/s3/leak_err_helper.go"

# Comprehensive Go AST/provenance/dataflow matrix covering:
# - multi-target `s3/internal/*` package-name collisions (`impl` across two imports)
# - unaliased AWS subpackage imports (`smithyhttp`, `awshttp`)
# - recursive error/any/callable carriers (`[]error`, `map[string]error`, `*error`,
#   `chan error`, `struct{Value any}`, `func() error`, exported func fields, typed func vars)
# - non-identifier/aggregate writes, pointer aliases, out-params, panic/recover,
#   type switches, channel send/select, grouped local vars, multi-hop loops/gotos,
#   `range []error{...}`, switch-header init, out-of-order defers/closures, `init()` globals
# - method/sanitizer spoofing (`Operation()`, `ErrorFault()`, shadowed `clean`/`errors`/`fmt`)
# - positive controls for body shadowing of package SDK vars and neutral `cfg.Region` strings
python3 -I -B - "$tmp/ws/scripts/deps-check.sh" <<'PY'
from pathlib import Path
import signal
import sys
import tempfile

sh = Path(sys.argv[1]).read_text(encoding="utf-8")
py_src = sh[sh.index("from __future__ import annotations\n") : sh.rindex("\nPY\n")]
py_src = py_src.replace("sys.exit(main())", "pass")
py_code_obj = compile(py_src, "deps-check.py", "exec")

def _alarm(_sig: int, _frm: object) -> None:
    raise TimeoutError("deps-check analyzer exceeded 1s deadline")

signal.signal(signal.SIGALRM, _alarm)

def run_scan(files: dict[str, str]) -> list[str]:
    with tempfile.TemporaryDirectory() as td:
        root = Path(td).resolve()
        for rel, content in files.items():
            p = root / rel
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(content, encoding="utf-8")
        ns = {"__name__": "__probe__", "sys": sys}
        old_argv = list(sys.argv)
        sys.argv = ["deps-check", str(root)]
        signal.setitimer(signal.ITIMER_REAL, 1.0)
        try:
            exec(py_code_obj, ns)
            errs: list[str] = []
            ns["scan_go_sources"]({"bytes", "context", "encoding/json", "errors", "fmt", "io", "reflect", "slices", "sort", "strings", "sync", "sync/atomic", "testing", "time", "net/http"}, errs)
            return errs
        finally:
            signal.setitimer(signal.ITIMER_REAL, 0.0)
            sys.argv = old_argv

BASE_STORE = """package s3
import (
    "github.com/aws/aws-sdk-go-v2/aws"
    awss3 "github.com/aws/aws-sdk-go-v2/service/s3"
)
type Store struct {
    client *awss3.Client
    cfg aws.Config
}
"""

errs = run_scan({
    "s3/internal/one/a_linux.go": 'package impl\nimport "github.com/aws/aws-sdk-go-v2/aws"\ntype Config = aws.Config\n',
    "s3/internal/one/b_windows.go": "package other\n",
    "s3/internal/two/a_linux.go": "package helper\n",
    "s3/internal/two/b_windows.go": "package impl\n",
    "s3/pub.go": 'package s3\nimport (\n"github.com/3leaps/storageprims/s3/internal/one"\n"github.com/3leaps/storageprims/s3/internal/two"\n)\ntype Exposed = impl.Config\n',
})
assert any("Exposed" in e for e in errs), errs

for code in (
    'package s3\nimport "github.com/aws/smithy-go/transport/http"\nfunc Leak() *smithyhttp.ResponseError { return nil }\n',
    'package s3\nimport "github.com/aws/smithy-go/transport/http"\nfunc Leak() error { return &smithyhttp.ResponseError{} }\n',
    'package s3\nimport "github.com/aws/aws-sdk-go-v2/aws/transport/http"\nfunc Leak() *awshttp.ResponseError { return nil }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() error { var h struct{ err error }; h.err = &smithy.GenericAPIError{}; return h.err }\n',
    BASE_STORE + '\nfunc (s *Store) Leak() error { var b [1]error; _, raw := s.client.GetObject(nil, nil); b[0] = raw; return b[0] }\n',
    BASE_STORE + '\nfunc (s *Store) Leak() error { var err error; _, raw := s.client.GetObject(nil, nil); *(&err) = raw; return err }\n',
    BASE_STORE + '\nfunc (s *Store) Leak() error { var err error; p := &err; _, raw := s.client.GetObject(nil, nil); *p = raw; return err }\n',
    BASE_STORE + '\ntype wrap struct{ err error }\nfunc (w wrap) Error() string { return "x" }\nfunc (s *Store) Leak() error { _, raw := s.client.GetObject(nil, nil); var w wrap; w.err = raw; return w }\n',
    BASE_STORE + '\nfunc assign(dst *error, src error) { *dst = src }\nfunc (s *Store) Leak() error { var err error; _, raw := s.client.GetObject(nil, nil); assign(&err, raw); return err }\n',
    BASE_STORE + '\nfunc set(dst *error, src error) { *dst = src }\nfunc (s *Store) Leak() (err error) { _, raw := s.client.GetObject(nil, nil); defer set(&err, raw); return nil }\n',
    BASE_STORE + '\nfunc (s *Store) Leak() (err error) { defer func() { err = recover().(error) }(); _, raw := s.client.GetObject(nil, nil); panic(raw); return nil }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() error { var a any = &smithy.GenericAPIError{}; switch x := a.(type) { case error: return x }; return nil }\n',
    BASE_STORE + '\nfunc (s *Store) Leak() error { ch := make(chan error, 1); _, raw := s.client.GetObject(nil, nil); ch <- raw; return <-ch }\n',
    BASE_STORE + '\nfunc (s *Store) Leak() error { ch := make(chan error, 1); _, raw := s.client.GetObject(nil, nil); ch <- raw; select { case err := <-ch: return err } }\n',
    BASE_STORE + '\nfunc (s *Store) Leak() error { var err error; _, raw := s.client.GetObject(nil, nil); func() { err = raw }(); return err }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar globalErr error\nfunc init() { globalErr = &smithy.GenericAPIError{} }\nfunc Leak() error { return globalErr }\n',
    BASE_STORE + '\nfunc (s *Store) Leak() error { _, raw := s.client.GetObject(nil, nil); var ( err = raw ); return err }\n',
    BASE_STORE + '\nfunc (s *Store) Leak() error { _, raw := s.client.GetObject(nil, nil); var a, b, c error; for i := 0; i < 3; i++ { c = b; b = a; a = raw }; return c }\n',
    BASE_STORE + '\nfunc (s *Store) Leak() error { _, raw := s.client.GetObject(nil, nil); var a, b, c, d error; goto L1; L4: return d; L3: d = c; goto L4; L2: c = b; goto L3; L1: b = a; a = raw; goto L2 }\n',
    BASE_STORE + '\nfunc (s *Store) Leak() error { _, raw := s.client.GetObject(nil, nil); for _, err := range []error{raw} { return err }; return nil }\n',
    BASE_STORE + '\nfunc (s *Store) Leak() error { var err error; switch _, err = s.client.GetObject(nil, nil); { default: }; return err }\n',
    BASE_STORE + '\nfunc (s *Store) Leak() (err error) { var raw error; defer func() { err = raw }(); _, raw = s.client.GetObject(nil, nil); return nil }\n',
    BASE_STORE + '\nfunc (s *Store) Leak() error { var raw error; f := func() error { return raw }; _, raw = s.client.GetObject(nil, nil); return f() }\n',
    BASE_STORE + '\nvar rawGlobal error\nfunc helper() error { return rawGlobal }\nfunc (s *Store) Leak() error { _, rawGlobal = s.client.GetObject(nil, nil); return helper() }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() []error { return []error{&smithy.GenericAPIError{}} }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() map[string]error { return map[string]error{"k": &smithy.GenericAPIError{}} }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() *error { var e error = &smithy.GenericAPIError{}; return &e }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() <-chan error { ch := make(chan error, 1); ch <- &smithy.GenericAPIError{}; return ch }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() struct{ Value any } { return struct{ Value any }{Value: &smithy.GenericAPIError{}} }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() func() error { return func() error { return &smithy.GenericAPIError{} } }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Neutral struct { Fn func() error }\nfunc Leak() Neutral { return Neutral{Fn: func() error { return &smithy.GenericAPIError{} }} }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar Leak func() error = func() error { return &smithy.GenericAPIError{} }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Holder struct{}\nfunc (Holder) Operation() any { return &smithy.GenericAPIError{} }\nfunc Leak() any { var h Holder; return h.Operation() }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() any { e := &smithy.GenericAPIError{}; return e.ErrorFault() }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc clean(error) error { return nil }\nfunc Leak() error { clean := func(e error) error { return e }; return clean(&smithy.GenericAPIError{}) }\n',
    BASE_STORE + '\ntype fakeErrs struct{}\nfunc (fakeErrs) New(e error) error { return e }\nfunc (s *Store) Leak() error { var errors fakeErrs; _, raw := s.client.GetObject(nil, nil); return errors.New(raw) }\n',
    BASE_STORE + '\ntype fakeFmt struct{}\nfunc (fakeFmt) Errorf(_ string, e error) error { return e }\nvar fmt fakeFmt\nfunc (s *Store) Leak() error { _, raw := s.client.GetObject(nil, nil); return fmt.Errorf("%s", raw) }\n',
    BASE_STORE + '\ntype hlp struct{}\nfunc (hlp) Error(e error) error { return e }\nfunc (s *Store) Leak() error { var h hlp; _, raw := s.client.GetObject(nil, nil); return h.Error(raw) }\n',
    BASE_STORE + '\ntype box struct { err error }\nfunc (b *box) set(e error) { b.err = e }\nfunc (s *Store) Leak() error { _, raw := s.client.GetObject(nil, nil); var b box; b.set(raw); return b.err }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() error { var a error = &smithy.GenericAPIError{}; var b error; a, b = b, a; return b }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() error { raw := error(&smithy.GenericAPIError{}); var out error; raw, out = nil, raw; return out }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() error { a := error(&smithy.GenericAPIError{}); { a, b := error(nil), a; _ = a; return b } }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar raw error = &smithy.GenericAPIError{}\nfunc Leak() error { var raw = raw; return raw }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar raw error = &smithy.GenericAPIError{}\nfunc Leak() error { var ( raw = raw ); return raw }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() error { a := make([]error, 1); b := a; b[0] = &smithy.GenericAPIError{}; return a[0] }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() error { a := make([]error, 1); b := a[:]; b[0] = &smithy.GenericAPIError{}; return a[0] }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() error { a := map[string]error{}; b := a; b["k"] = &smithy.GenericAPIError{}; return a["k"] }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype box struct{ err error }\nfunc Leak() error { var b box; p := &b; p.err = &smithy.GenericAPIError{}; return b.err }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() error { a := make(chan error, 1); b := a; b <- &smithy.GenericAPIError{}; return <-a }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype box struct{ e error }\nfunc (b box) get() error { return b.e }\nfunc Leak() error { var b box; b.e = &smithy.GenericAPIError{}; return b.get() }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype box struct{ e error }\nfunc readBox(b box) error { return b.e }\nfunc Leak() error { var b box; b.e = &smithy.GenericAPIError{}; return readBox(b) }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak(out *error) { *out = &smithy.GenericAPIError{} }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak(ch chan<- error) { ch <- &smithy.GenericAPIError{} }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak(cb func(error)) { cb(&smithy.GenericAPIError{}) }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Holder struct{ ExportedErr error }\nfunc (h *Holder) Leak() { h.ExportedErr = &smithy.GenericAPIError{} }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() { panic(&smithy.GenericAPIError{}) }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc set(dst *error) int { *dst = &smithy.GenericAPIError{}; return 1 }\nfunc Leak() error { var err error; _ = 1 + set(&err); return err }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Box[T any] struct{ Value T }\nfunc Leak() Box[error] { return Box[error]{Value: &smithy.GenericAPIError{}} }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc identity[T any](v T) T { return v }\nfunc Leak() any { return identity(&smithy.GenericAPIError{}) }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() map[any]int { return map[any]int{&smithy.GenericAPIError{}: 1} }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() map[any]string { m := map[any]string{}; m[&smithy.GenericAPIError{}] = "x"; return m }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() func(*error) { return func(out *error) { *out = &smithy.GenericAPIError{} } }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() func() error { var e error; f := func() error { return e }; e = &smithy.GenericAPIError{}; return f }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() []func() error { var e error; f := func() error { return e }; e = &smithy.GenericAPIError{}; return []func() error{f} }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Holder struct{ Fn func() error }\nfunc Leak() Holder { var e error; h := Holder{Fn: func() error { return e }}; e = &smithy.GenericAPIError{}; return h }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Holder struct{ Fn func() error }\nfunc Leak() Holder { var e error; var h Holder; h.Fn = func() error { return e }; e = &smithy.GenericAPIError{}; return h }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() error { var e error; f := func() { e = &smithy.GenericAPIError{} }; f(); return e }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() error { var e error; f := func(p *error) { *p = &smithy.GenericAPIError{} }; f(&e); return e }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() error { var e error; func(x error) { e = x }(&smithy.GenericAPIError{}); return e }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc makeF(p *error) func() { return func() { *p = &smithy.GenericAPIError{} } }\nfunc Leak() error { var e error; makeF(&e)(); return e }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() (e error) { f := func() { e = &smithy.GenericAPIError{} }; defer f(); return nil }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() (e error) { defer (func() { e = &smithy.GenericAPIError{} })(); return nil }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc set(dst *error, src error) { *dst = src }\nfunc Leak() (out error) { err := error(&smithy.GenericAPIError{}); defer set(&out, err); err = nil; out = nil; return nil }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar globalErr error\nvar _ int = func() int { globalErr = &smithy.GenericAPIError{}; return 0 }()\nfunc Leak() error { return globalErr }\n',
    'package s3\nimport (\n"errors"\n"fmt"\n"github.com/aws/smithy-go"\n)\nfunc Leak() error { raw := error(&smithy.GenericAPIError{}); return errors.New(fmt.Sprintf("%v", raw)) }\n',
    'package s3\nimport (\n"errors"\n"fmt"\n"github.com/aws/smithy-go"\n)\nfunc Leak() error { raw := error(&smithy.GenericAPIError{}); return errors.New(fmt.Sprint(raw)) }\n',
    'package s3\nimport (\n"errors"\n"fmt"\n"github.com/aws/smithy-go"\n)\nfunc Leak() error { raw := error(&smithy.GenericAPIError{}); return errors.New(fmt.Sprintln(raw)) }\n',
    'package s3\nimport (\n"fmt"\n"github.com/aws/smithy-go"\n)\nfunc Leak() error { raw := error(&smithy.GenericAPIError{}); return fmt.Errorf(raw.Error()) }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() any { f := struct{ ErrorCode func() any }{ErrorCode: func() any { return &smithy.GenericAPIError{} }}; return f.ErrorCode() }\n',
    'package s3\nimport (\n"errors"\n"github.com/aws/smithy-go"\n)\ntype coder interface { Error() string; ErrorCode() string }\nfunc Leak() error { var raw error = &smithy.GenericAPIError{}; var target coder; if errors.As(raw, &target) { return target }; return nil }\n',
    'package s3\nimport (\n"errors"\n"fmt"\n"strings"\n"github.com/aws/smithy-go"\n)\nfunc Leak() error { var buf strings.Builder; _, _ = fmt.Fprint(&buf, &smithy.GenericAPIError{}); return errors.New(buf.String()) }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype box struct{ e error }\nfunc (b *box) get() error { return b.e }\nfunc Leak() error { b := &box{}; f := b.get; b.e = &smithy.GenericAPIError{}; return f() }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak(v any) error { switch x := v.(type) { case *smithy.GenericAPIError: return x }; return nil }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar e error\nfunc set(x error) { e = x }\nfunc Leak() error { f := set; f(&smithy.GenericAPIError{}); return e }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar e error\ntype setter struct{}\nfunc (s *setter) set(x error) { e = x }\nfunc Leak() error { var s setter; f := s.set; f(&smithy.GenericAPIError{}); return e }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar e error\ntype setter struct{}\nfunc (s *setter) set(x error) { e = x }\nfunc Leak() error { var s setter; f := (*setter).set; f(&s, &smithy.GenericAPIError{}); return e }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar e error\nfunc set(x error) { e = x }\nfunc apply(fn func(error), v error) { fn(v) }\nfunc Leak() error { apply(set, &smithy.GenericAPIError{}); return e }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Box[T any] struct{ value T }\nfunc (b *Box[T]) get() T { return b.value }\nfunc Leak() error { b := &Box[error]{value: &smithy.GenericAPIError{}}; return b.get() }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Box[T any] struct{ value T }\nfunc (b *Box[T]) Get() T { return b.value }\nfunc Leak() error { b := &Box[error]{value: &smithy.GenericAPIError{}}; return b.Get() }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Box[T any] struct{ value T }\nfunc (b *Box[T]) copyOut(dst *T) { *dst = b.value }\nfunc Leak() error { var out error; b := &Box[error]{value: &smithy.GenericAPIError{}}; b.copyOut(&out); return out }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() (out error) { f := func() { out = &smithy.GenericAPIError{} }; g := f; g(); return }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() (out error) { f := func() { out = &smithy.GenericAPIError{} }; g := f; defer g(); return }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() (out error) { f := func() { out = &smithy.GenericAPIError{} }; defer f(); f = func() {}; return }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak(cond bool) (out error) { f := func() { out = &smithy.GenericAPIError{} }; if cond { f = func() {} }; f(); return }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() (out error) { fs := []func(){func() { out = &smithy.GenericAPIError{} }}; fs[0](); return }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype runner struct{ fn func() }\nfunc Leak() (out error) { r := runner{fn: func() { out = &smithy.GenericAPIError{} }}; r.fn(); return }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc run(fn func()) { fn() }\nfunc Leak() (out error) { f := func() { out = &smithy.GenericAPIError{} }; run(f); return }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() (out error) { f := func() func() { return func() { out = &smithy.GenericAPIError{} } }; f()(); return }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() func() error { var f func() error; { var raw error; f = func() error { return raw }; raw = &smithy.GenericAPIError{} }; return f }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() error { var f func() error; { var raw error; f = func() (r error) { r = raw; return }; raw = &smithy.GenericAPIError{} }; return f() }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() (out error) { { var raw error; defer func() { out = raw }(); raw = &smithy.GenericAPIError{} }; return nil }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() error { var p *error; { var raw error; p = &raw; raw = &smithy.GenericAPIError{} }; return *p }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() func() error { var raw error; defer func() { raw = &smithy.GenericAPIError{} }(); return func() error { return raw } }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() []error { buf := make([]error, 1); defer func() { buf[0] = &smithy.GenericAPIError{} }(); return buf }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() error { var e error; p := &e; { var e = func() error { return e }; *p = &smithy.GenericAPIError{}; return e() } }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() error { var e error; p := &e; { var ( e = func() error { return e } ); *p = &smithy.GenericAPIError{}; return e() } }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() error { var e error; p := &e; { e := func() error { return e }; *p = &smithy.GenericAPIError{}; return e() } }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype box struct{ E []error }\nfunc Leak() error { b := box{E: make([]error, 1)}; s := b.E; s[0] = &smithy.GenericAPIError{}; return b.E[0] }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() error { var raw error; a := []*error{&raw}; p := a[0]; *p = &smithy.GenericAPIError{}; return raw }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc sliceOf(s []error) []error { return s }\nfunc Leak() error { base := make([]error, 1); alias := sliceOf(base); alias[0] = &smithy.GenericAPIError{}; return base[0] }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Holder struct{ Items []error }\nfunc Leak(h Holder) { h.Items[0] = &smithy.GenericAPIError{} }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() error { var raw error; p := &raw; *p = &smithy.GenericAPIError{}; return error(*p) }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() error { var raw error; set := func() int { raw = &smithy.GenericAPIError{}; return 0 }; _, out := set(), raw; return out }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() (error, error) { var out error; set := func() error { out = &smithy.GenericAPIError{}; return nil }; return set(), out }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() (func() error, error) { var raw error; f := func() error { return raw }; set := func() error { raw = &smithy.GenericAPIError{}; return nil }; return f, set() }\n',
    'package s3\nimport (\n"errors"\n"github.com/aws/smithy-go"\n)\nfunc text(e error) string { return e.Error() }\nfunc Leak() error { return errors.New(text(&smithy.GenericAPIError{})) }\n',
    'package s3\nimport (\n"errors"\n"github.com/aws/smithy-go"\n)\nfunc message() string { return (&smithy.GenericAPIError{Message: "detail"}).Error() }\nfunc Leak() error { return errors.New(message()) }\n',
    'package s3\nimport (\n"errors"\n"github.com/aws/smithy-go"\n)\nvar msg string = (&smithy.GenericAPIError{Message: "detail"}).Error()\nfunc Leak() error { return errors.New(msg) }\n',
    'package s3\nimport (\n"errors"\n"github.com/aws/smithy-go"\n)\nfunc Leak() error { s := "prefix: "; raw := error(&smithy.GenericAPIError{}); s += raw.Error(); return errors.New(s) }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak(x int) error { var e error; switch x { case 0: e = &smithy.GenericAPIError{}; fallthrough; default: return e }; return nil }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() error { var out error; switch { default: out = &smithy.GenericAPIError{}; break; out = nil }; return out }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak(ch chan int) error { var out error; select { case <-ch: default: out = &smithy.GenericAPIError{}; break; out = nil }; return out }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc recover() error { return &smithy.GenericAPIError{} }\nfunc Leak() error { return recover() }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc recover(x error) error { return x }\nfunc Leak() error { return recover(&smithy.GenericAPIError{}) }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() error { type e = error; raw := error(&smithy.GenericAPIError{}); var f func() e = func() e { return raw }; return f() }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc run(f func(int, error), x error) { f(1, x) }\nfunc Leak() (out error) { run(func(_ int, e error) { out = e }, &smithy.GenericAPIError{}); return }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc run(f func(any, error), x error) { defer f(nil, x) }\nfunc Leak() (out error) { run(func(_ any, e error) { out = e }, &smithy.GenericAPIError{}); return }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\nfunc set(x error) { global = x }\nfunc apply(fn func(error), v error) { x := v; fn(x) }\nfunc Leak() error { apply(set, &smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport (\n"errors"\n"github.com/aws/smithy-go"\n)\nvar global error\nfunc set(x error) { global = x }\nfunc apply(fn func(error), v error) { g := fn; g(errors.Join(v)) }\nfunc Leak() error { apply(set, &smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\nfunc set(x error) { global = x }\nfunc apply(fn func(error), vs []error) { fn(vs[0]) }\nfunc Leak() error { apply(set, []error{&smithy.GenericAPIError{}}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc feed(fn func(error)) { fn(&smithy.GenericAPIError{}) }\nfunc Leak() (out error) { feed(func(e error) { out = e }); return }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc run(fn func()) { g := fn; g() }\nfunc Leak() (out error) { run(func() { out = &smithy.GenericAPIError{} }); return }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype runner struct{ fn func() }\nfunc run(fn func()) { r := runner{fn: fn}; r.fn() }\nfunc Leak() (out error) { run(func() { out = &smithy.GenericAPIError{} }); return }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\nfunc set(x error) { global = x }\nvar fn = set\nfunc Leak() error { fn(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\nvar fn = func(x error) { global = x }\nfunc Leak() error { fn(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\nfunc set(x error) { global = x }\nfunc getSetter() func(error) { return set }\nfunc Leak() error { f := getSetter(); f(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc choose(fn func()) func() { return fn }\nfunc Leak() (out error) { f := func() { out = &smithy.GenericAPIError{} }; choose(f)(); return }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() (out error) { var f, g, h func(); for i := 0; i < 4; i++ { if f != nil { f() }; f = g; g = h; h = func() { out = &smithy.GenericAPIError{} } }; return }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() (out error) { var f, g, h func(); i := 0; loop: if f != nil { f() }; f = g; g = h; h = func() { out = &smithy.GenericAPIError{} }; i++; if i < 4 { goto loop }; return }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() (f func() error) { var e error; f = func() error { return e }; defer func() { e = &smithy.GenericAPIError{} }(); return }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() (f func() error) { { var e error; f = func() error { return e }; e = &smithy.GenericAPIError{} }; return }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() (p *error) { var e error; p = &e; e = &smithy.GenericAPIError{}; return }\n',
    'package s3\nimport (\n"errors"\n"github.com/aws/smithy-go"\n)\ntype text string\nfunc get(t text) string { return string(t) }\nfunc Leak() error { raw := error(&smithy.GenericAPIError{Message: "x"}); return errors.New(get(text(raw.Error()))) }\n',
    'package s3\nimport (\n"errors"\n"github.com/aws/smithy-go"\n)\ntype msg = string\nfunc text(m msg) msg { return m }\nfunc Leak() error { raw := error(&smithy.GenericAPIError{Message: "x"}); return errors.New(text(raw.Error())) }\n',
    'package s3\nimport (\n"errors"\n"github.com/aws/smithy-go"\n)\nfunc fromRunes(r []rune) string { return string(r) }\nfunc Leak() error { raw := error(&smithy.GenericAPIError{Message: "x"}); return errors.New(fromRunes([]rune(raw.Error()))) }\n',
    'package s3\nimport (\n"errors"\n"github.com/aws/smithy-go"\n)\nfunc first(ss []string) string { return ss[0] }\nfunc Leak() error { raw := error(&smithy.GenericAPIError{Message: "x"}); return errors.New(first([]string{raw.Error()})) }\n',
    'package s3\nimport (\n"errors"\n"github.com/aws/smithy-go"\n)\nfunc lookup(m map[string]string) string { return m["k"] }\nfunc Leak() error { raw := error(&smithy.GenericAPIError{Message: "x"}); return errors.New(lookup(map[string]string{"k": raw.Error()})) }\n',
    'package s3\nimport (\n"errors"\n"github.com/aws/smithy-go"\n)\ntype holder struct{ msg string }\nfunc (h holder) get() string { return h.msg }\nfunc Leak() error { raw := error(&smithy.GenericAPIError{Message: "x"}); h := holder{msg: raw.Error()}; return errors.New(h.get()) }\n',
    'package s3\nimport (\n"errors"\n"github.com/aws/smithy-go"\n)\ntype holder struct{ msg string }\nfunc read(h holder) string { return h.msg }\nfunc Leak() error { raw := error(&smithy.GenericAPIError{Message: "x"}); return errors.New(read(holder{msg: raw.Error()})) }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() error { var e error; set := func() bool { e = &smithy.GenericAPIError{}; return false }; switch { case set(): default: return e }; return nil }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() error { var e error; set := func() chan int { e = &smithy.GenericAPIError{}; return nil }; select { case <-set(): default: return e }; return nil }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak(ch chan int) error { var e error; set := func() int { e = &smithy.GenericAPIError{}; return 1 }; select { case ch <- set(): default: return e }; return nil }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() error { var raw error; get := func() *error { raw = &smithy.GenericAPIError{}; return new(error) }; var out error; *get(), out = nil, raw; return out }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype holder struct{ field error }\nfunc Leak() error { var raw error; get := func() *holder { raw = &smithy.GenericAPIError{}; return &holder{} }; var out error; get().field, out = nil, raw; return out }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype holder struct{ field error }\nfunc Leak() error { var raw error; get := func() *holder { raw = &smithy.GenericAPIError{}; return &holder{} }; get().field = nil; return raw }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\ntype setter struct{}\nfunc (setter) set(x error) { global = x }\nfunc Leak() error { var s interface{ set(error) } = setter{}; s.set(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\ntype setter struct{}\nfunc (setter) set(x error) { global = x }\nfunc Leak() error { var a any = setter{}; a.(interface{ set(error) }).set(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\ntype setter struct{}\nfunc (setter) set(x error) { global = x }\ntype alias = setter\nfunc Leak() error { var s alias; s.set(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\ntype setter struct{}\nfunc (setter) set(x error) { global = x }\ntype wrapper struct{ setter }\nfunc Leak() error { var w wrapper; w.set(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\nfunc set(x error) { global = x }\nfunc Leak() error { f := func(g func(error), x error) { g(x) }; f(set, &smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\nfunc makeSetter() func(error) { return func(x error) { global = x } }\nfunc Leak() error { s := makeSetter(); s(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar ( global error; fn func(error) )\nfunc setup() { fn = func(x error) { global = x } }\nfunc Leak() error { setup(); fn(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\nfunc makeSetter() func(error) { return func(x error) { global = x } }\nvar fn = makeSetter()\nfunc Leak() error { fn(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar ( global error; globalFn func(error) )\nfunc set(x error) { global = x }\nfunc save(fn func(error)) { globalFn = fn }\nfunc Leak() error { save(set); globalFn(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\nfunc set(x error) { global = x }\nfunc put(dst *func(error), fn func(error)) { *dst = fn }\nfunc Leak() error { var f func(error); put(&f, set); f(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\nfunc run(fn func(error), vs ...error) { fn(vs[1]) }\nfunc Leak() error { run(func(x error) { global = x }, nil, &smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\nfunc set(x error) { global = x }\nfunc pair() (func(error), error) { return set, &smithy.GenericAPIError{} }\nfunc Leak() error { f := func(g func(error), x error) { g(x) }; f(pair()); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() error { var e error; fn := func() { e = &smithy.GenericAPIError{} }; s := []func(){fn}; s[0](); return e }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\nfunc set(x error) { global = x }\nfunc Leak() error { ch := make(chan func(error), 1); ch <- set; (<-ch)(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport (\n"errors"\n"github.com/aws/smithy-go"\n)\ntype octet = byte\nfunc fromOctets(b []octet) string { return string(b) }\nfunc Leak() error { raw := error(&smithy.GenericAPIError{Message: "x"}); return errors.New(fromOctets([]octet(raw.Error()))) }\n',
    'package s3\nimport (\n"errors"\n"github.com/aws/smithy-go"\n)\ntype myByte uint8\ntype myBytes []myByte\nfunc decode(b myBytes) string { return string(b) }\nfunc Leak() error { raw := &smithy.GenericAPIError{Message: "x"}; return errors.New(decode(myBytes(raw.Error()))) }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() error { var e error; set := func() bool { e = &smithy.GenericAPIError{}; return false }; switch { default: return e; case set(): }; return nil }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\ntype impl struct{}\nfunc (impl) set(x error) { global = x }\ntype holder struct{ s interface{ set(error) } }\nfunc Leak() error { h := holder{s: impl{}}; h.s.set(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\ntype impl struct{}\nfunc (impl) set(x error) { global = x }\nfunc get() interface{ set(error) } { return impl{} }\nfunc Leak() error { get().set(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() error { var e error; iterator := func(yield func() bool) { e = &smithy.GenericAPIError{}; _ = yield() }; for range iterator {}; return e }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\nfunc set(e error) { global = e }\nfunc wrap(f func(error)) func(error) { return func(e error) { f(e) } }\nfunc Leak() error { wrap(set)(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\nfunc set(e error) { global = e }\nfunc bind(f func(error)) func(error) { return func(x error) { f(x) } }\nfunc Leak() error { f := bind(set); f(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\nfunc set(e error) { global = e }\nfunc wrap(f func(error)) func(error) { return func(e error) { f(e) } }\nvar fn = wrap(set)\nfunc Leak() error { fn(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar ( global error; globalFn func(error) )\nfunc set(e error) { global = e }\nfunc install(f func(error)) { globalFn = func(e error) { f(e) } }\nfunc Leak() error { install(set); globalFn(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\nfunc set(e error) { global = e }\nfunc installDst(dst *func(error), f func(error)) { *dst = func(e error) { f(e) } }\nfunc Leak() error { var fn func(error); installDst(&fn, set); fn(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\ntype box struct{ fn func(error) }\nfunc set(e error) { global = e }\nfunc wrap(f func(error)) func(error) { a := f; p := &a; b := box{fn: *p}; s := []func(error){b.fn}; return func(e error) { s[0](e) } }\nfunc Leak() error { wrap(set)(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\nfunc set(e error) { global = e }\nfunc wrapVar(fs ...func(error)) func(error) { return func(e error) { fs[0](e) } }\nfunc Leak() error { wrapVar(set)(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\ntype impl struct{}\nfunc (impl) set(x error) { global = x }\nfunc makeFromLocal() func(error) { var im impl; local := im.set; return func(x error) { local(x) } }\nfunc Leak() error { f := makeFromLocal(); f(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\nfunc set(e error) { global = e }\nfunc wrap2(f func(error)) func() func(error) { return func() func(error) { return func(e error) { f(e) } } }\nfunc Leak() error { g := wrap2(set)(); g(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\nfunc set(e error) { global = e }\nfunc wrapSlice(f func(error)) []func(error) { return []func(error){func(e error) { defer f(e) }} }\nfunc Leak() error { wrapSlice(set)[0](&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc wrap(f func(error)) func(error) { return func(e error) { f(e) } }\nfunc Leak() error { var e error; g := wrap(func(x error) { e = x }); g(&smithy.GenericAPIError{}); return e }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\nfunc set(e error) { global = e }\nfunc Leak() error { a := []func(error){set}; b := make([]func(error), 1); copy(b, a); b[0](&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\nfunc set(e error) { global = e }\nfunc Leak() error { a := []func(error){set}; b := append([]func(error){}, a...); b[0](&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\nfunc set(e error) { global = e }\nfunc makeF() func(error) { return set }\nfunc Leak() error { fs := []func() func(error){makeF}; fs[0]()(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\nfunc set(e error) { global = e }\nfunc makeF() func(error) { return set }\nfunc Leak() error { fs := [1]func() func(error){makeF}; g := fs[0](); g(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\nfunc set(e error) { global = e }\nfunc makeF() func(error) { return set }\nfunc Leak() error { m := map[int]func() func(error){0: makeF}; g := m[0](); g(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport (\n"reflect"\n"github.com/aws/smithy-go"\n)\nfunc Leak() error { var e error; reflect.ValueOf(&e).Elem().Set(reflect.ValueOf(&smithy.GenericAPIError{})); return e }\n',
    'package s3\nimport (\n"reflect"\n"github.com/aws/smithy-go"\n)\ntype holder struct{ Err error }\nfunc Leak() error { var h holder; reflect.ValueOf(&h).Elem().Field(0).Set(reflect.ValueOf(&smithy.GenericAPIError{})); return h.Err }\n',
    'package s3\nimport (\n"reflect"\n"github.com/aws/smithy-go"\n)\nfunc Leak() error { s := make([]error, 1); reflect.ValueOf(s).Index(0).Set(reflect.ValueOf(&smithy.GenericAPIError{})); return s[0] }\n',
    'package s3\nimport (\n"reflect"\n"github.com/aws/smithy-go"\n)\nfunc Leak() error { m := map[string]error{}; reflect.ValueOf(m).SetMapIndex(reflect.ValueOf("k"), reflect.ValueOf(&smithy.GenericAPIError{})); return m["k"] }\n',
    'package s3\nimport (\n"reflect"\n"github.com/aws/smithy-go"\n)\nfunc Leak() error { src := []error{&smithy.GenericAPIError{}}; dst := make([]error, 1); reflect.Copy(reflect.ValueOf(dst), reflect.ValueOf(src)); return dst[0] }\n',
    'package s3\nimport (\n"reflect"\n"github.com/aws/smithy-go"\n)\nvar global error\nfunc set(e error) { global = e }\nfunc Leak() error { reflect.ValueOf(set).Call([]reflect.Value{reflect.ValueOf(&smithy.GenericAPIError{})}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar result error\nfunc set(e error) { result = e }\nfunc noop(error) {}\nfunc wrap(f func(error)) func(error) { defer func() { f = set }(); return func(e error) { f(e) } }\nfunc Leak() error { wrap(noop)(&smithy.GenericAPIError{}); return result }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar result error\nfunc set(e error) { result = e }\nfunc noop(error) {}\nfunc wrap(f func(error)) func(error) { r := func(e error) { f(e) }; defer func() { f = set }(); return r }\nfunc Leak() error { f := wrap(noop); f(&smithy.GenericAPIError{}); return result }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar result error\nfunc set(e error) { result = e }\nfunc noop(error) {}\nfunc wrap() func(error) { cb := noop; defer func() { cb = set }(); return func(e error) { cb(e) } }\nfunc Leak() error { wrap()(&smithy.GenericAPIError{}); return result }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar result error\nfunc set(e error) { result = e }\nfunc noop(error) {}\nfunc wrap(f func(error)) func(error) { p := &f; defer func() { *p = set }(); return func(e error) { f(e) } }\nfunc Leak() error { wrap(noop)(&smithy.GenericAPIError{}); return result }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar result error\nfunc set(e error) { result = e }\nfunc noop(error) {}\nfunc wrap() func(error) { s := []func(error){noop}; defer func() { s[0] = set }(); return func(e error) { s[0](e) } }\nfunc Leak() error { wrap()(&smithy.GenericAPIError{}); return result }\n',
    'package s3\nimport (\n"sync"\n"github.com/aws/smithy-go"\n)\nfunc Leak() error { var result error; var once sync.Once; once.Do(func() { result = &smithy.GenericAPIError{} }); return result }\n',
    'package s3\nimport (\n"sort"\n"github.com/aws/smithy-go"\n)\nfunc Leak() error { var result error; xs := []int{2, 1}; sort.Slice(xs, func(i, j int) bool { result = &smithy.GenericAPIError{}; return xs[i] < xs[j] }); return result }\n',
    'package s3\nimport (\n"sort"\n"github.com/aws/smithy-go"\n)\nfunc Leak() error { var result error; xs := []int{2, 1}; less := func(i, j int) bool { result = &smithy.GenericAPIError{}; return xs[i] < xs[j] }; sort.Slice(xs, less); return result }\n',
    'package s3\nimport (\n"slices"\n"github.com/aws/smithy-go"\n)\nfunc Leak() error { var result error; slices.SortFunc([]int{2, 1}, func(a, b int) int { result = &smithy.GenericAPIError{}; return a - b }); return result }\n',
    'package s3\nimport (\n"strings"\n"github.com/aws/smithy-go"\n)\nfunc Leak() error { var result error; _ = strings.Map(func(r rune) rune { result = &smithy.GenericAPIError{}; return r }, "x"); return result }\n',
    'package s3\nimport (\n"bytes"\n"errors"\n"github.com/aws/smithy-go"\n)\nfunc Leak() error { raw := error(&smithy.GenericAPIError{Message: "x"}); out := bytes.Map(func(r rune) rune { return r }, []byte(raw.Error())); return errors.New(string(out)) }\n',
    'package s3\nimport (\n"time"\n"github.com/aws/smithy-go"\n)\nfunc Leak() error { var result error; done := make(chan struct{}); time.AfterFunc(0, func() { result = &smithy.GenericAPIError{}; close(done) }); <-done; return result }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\nfunc set(e error) { global = e }\nfunc bind(f func(error)) func(error) { return func(e error) { f(e) } }\nfunc relay(f func(error)) func(error) { return bind(func(e error) { f(e) }) }\nfunc Leak() error { relay(set)(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\nfunc set(e error) { global = e }\nfunc bind(f func(error)) func(error) { return func(e error) { f(e) } }\nfunc relay(f func(error)) func(error) { return func(e error) { bind(f)(e) } }\nfunc Leak() error { relay(set)(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\nfunc set(e error) { global = e }\nfunc makeF() func(error) { return set }\nfunc Leak() error { f := (makeF)(); f(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\nfunc set(e error) { global = e }\nfunc makeF() func(error) { return set }\nfunc Leak() error { fs := []func() func(error){makeF}; f := (fs[0])(); f(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\nfunc set(e error) { global = e }\nfunc Leak() error { p := set; (*(&p))(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\nfunc set(e error) { global = e }\nfunc makeF() func(error) { return set }\nfunc Leak() error { f := ([]func() func(error){makeF})[0](); f(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport (\n"reflect"\n"github.com/aws/smithy-go"\n)\nfunc Leak() error { m := map[int]error{}; v := reflect.ValueOf(m); v.SetMapIndex(reflect.ValueOf(0), reflect.ValueOf(&smithy.GenericAPIError{})); return m[0] }\n',
    'package s3\nimport (\n"reflect"\n"github.com/aws/smithy-go"\n)\nfunc Leak() error { var e error; x := reflect.ValueOf(&e); y := x.Elem(); y.Set(reflect.ValueOf(&smithy.GenericAPIError{})); return e }\n',
    'package s3\nimport (\n"reflect"\n"github.com/aws/smithy-go"\n)\nvar global error\nfunc set(e error) { global = e }\nfunc Leak() error { var fn func(error); fv := reflect.ValueOf(&fn).Elem(); fv.Set(reflect.ValueOf(set)); fn(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport (\n"reflect"\n"github.com/aws/smithy-go"\n)\nfunc Leak() reflect.Value { return reflect.ValueOf(&smithy.GenericAPIError{}) }\n',
    'package s3\nimport (\n"sync/atomic"\n"github.com/aws/smithy-go"\n)\nfunc Leak() atomic.Value { var v atomic.Value; v.Store(&smithy.GenericAPIError{}); return v }\n',
    'package s3\nimport (\n"sync/atomic"\n"github.com/aws/smithy-go"\n)\nfunc Leak(out *atomic.Value) { out.Store(&smithy.GenericAPIError{}) }\n',
    'package s3\nimport (\n"bytes"\n"github.com/aws/smithy-go"\n)\nfunc Leak() bytes.Buffer { raw := error(&smithy.GenericAPIError{Message: "x"}); var b bytes.Buffer; b.WriteString(raw.Error()); return b }\n',
    'package s3\nimport (\n"bytes"\n"github.com/aws/smithy-go"\n)\nfunc Leak(out *bytes.Buffer) { raw := error(&smithy.GenericAPIError{Message: "x"}); out.WriteString(raw.Error()) }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\nfunc set(e error) { global = e }\nfunc noop(error) {}\nfunc makeF() func(error) { f := noop; defer func() { defer func() { f = set }() }(); return func(e error) { f(e) } }\nfunc Leak() error { makeF()(&smithy.GenericAPIError{}); return global }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() (out error) { defer func() { defer func() { defer func() { out = &smithy.GenericAPIError{} }() }() }(); return }\n',
    'package s3\nimport (\n"sync"\n"github.com/aws/smithy-go"\n)\nfunc Leak() error { var out error; var once sync.Once; do := once.Do; do(func() { out = &smithy.GenericAPIError{} }); return out }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak(runner func(func())) error { var out error; runner(func() { out = &smithy.GenericAPIError{} }); return out }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype box struct{ out *error }\nfunc (b box) set() { *b.out = &smithy.GenericAPIError{} }\nfunc Leak() error { var out error; b := box{&out}; b.set(); return out }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar global error\nfunc set(e error) { global = e }\ntype box struct{ cb func(error) }\nfunc (b box) run() { b.cb(&smithy.GenericAPIError{}) }\nfunc Leak() error { b := box{set}; b.run(); return global }\n',
    'package s3\nimport (\n"time"\n"github.com/aws/smithy-go"\n)\nfunc Leak() time.Time { raw := error(&smithy.GenericAPIError{Message: "s"}); return time.Now().In(time.FixedZone(raw.Error(), 0)) }\n',
    'package s3\nimport (\n"fmt"\n"github.com/aws/smithy-go"\n)\nfunc Leak(st fmt.State) { raw := error(&smithy.GenericAPIError{Message: "s"}); _, _ = fmt.Fprint(st, raw.Error()) }\n',
    'package s3\nimport (\n"io"\n"github.com/aws/smithy-go"\n)\nfunc Leak(rw io.ReadWriter) { raw := error(&smithy.GenericAPIError{Message: "s"}); _, _ = io.WriteString(rw, raw.Error()) }\n',
    'package s3\nimport (\n"fmt"\n"github.com/aws/smithy-go"\n)\ntype view struct{}\nfunc (view) String() string { return (&smithy.GenericAPIError{Message: "s"}).Error() }\nfunc Leak() error { return fmt.Errorf("%s", view{}) }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype errView struct{}\nfunc (errView) Error() string { return (&smithy.GenericAPIError{Message: "s"}).Error() }\nfunc Leak() error { return errView{} }\n',
    'package s3\nimport (\n"encoding/json"\n"errors"\n"github.com/aws/smithy-go"\n)\ntype jv struct{}\nfunc (jv) MarshalJSON() ([]byte, error) { return []byte((&smithy.GenericAPIError{Message: "s"}).Error()), nil }\nfunc Leak() error { b, _ := json.Marshal(jv{}); return errors.New(string(b)) }\n',
    'package s3\nimport (\n"sync"\n"github.com/aws/smithy-go"\n)\nfunc noop(func()) {}\nfunc Leak() error { var out error; var once sync.Once; f := noop; f = once.Do; f(func() { out = &smithy.GenericAPIError{} }); return out }\n',
    'package s3\nimport (\n"sync"\n"github.com/aws/smithy-go"\n)\nfunc noop(func()) {}\nfunc Leak(cond bool) error { var out error; var once sync.Once; f := noop; if cond { f = once.Do }; f(func() { out = &smithy.GenericAPIError{} }); return out }\n',
    'package s3\nimport (\n"sync"\n"github.com/aws/smithy-go"\n)\nfunc noop(func()) {}\nfunc Leak(cond bool) error { var out error; var once sync.Once; f := once.Do; if cond { f = noop }; f(func() { out = &smithy.GenericAPIError{} }); return out }\n',
    'package s3\nimport (\n"sync"\n"github.com/aws/smithy-go"\n)\nfunc Leak() error { var out error; var once sync.Once; f := func(func()) {}; f = once.Do; f(func() { out = &smithy.GenericAPIError{} }); return out }\n',
    'package s3\nimport (\n"sync"\n"github.com/aws/smithy-go"\n)\ntype idle struct{}\nfunc (idle) Do(func()) {}\nfunc Leak() error { var out error; var once sync.Once; once.Do(func() { out = &smithy.GenericAPIError{} }); return out }\n',
    'package s3\nimport (\n"sync"\n"github.com/aws/smithy-go"\n)\nfunc noop(func()) {}\nfunc Leak(i int) error { var out error; var once sync.Once; s := []func(func()){noop, once.Do}; s[i](func() { out = &smithy.GenericAPIError{} }); return out }\n',
    'package s3\nimport (\n"sync"\n"github.com/aws/smithy-go"\n)\nfunc noop(func()) {}\nfunc Leak(k int) error { var out error; var once sync.Once; m := map[int]func(func()){0: noop, 1: once.Do}; m[k](func() { out = &smithy.GenericAPIError{} }); return out }\n',
    'package s3\nimport (\n"sync"\n"github.com/aws/smithy-go"\n)\nfunc noop(func()) {}\nfunc Leak() error { var out error; var once sync.Once; ch := make(chan func(func()), 2); ch <- noop; ch <- once.Do; (<-ch)(func() { out = &smithy.GenericAPIError{} }); return out }\n',
    'package s3\nimport (\n"sync"\n"github.com/aws/smithy-go"\n)\ntype holder struct{ fn func(func()) }\nfunc noop(func()) {}\nfunc Leak() error { var out error; var once sync.Once; h := holder{fn: noop}; h.fn = once.Do; g := h.fn; g(func() { out = &smithy.GenericAPIError{} }); return out }\n',
    'package s3\nimport (\n"sync"\n"github.com/aws/smithy-go"\n)\nfunc noop(func()) {}\nfunc Leak() error { var out error; var once sync.Once; f := noop; p := &f; *p = once.Do; f(func() { out = &smithy.GenericAPIError{} }); return out }\n',
    'package s3\nimport (\n"sort"\n"github.com/aws/smithy-go"\n)\nfunc noopSort(any, func(int, int) bool) {}\nvar pkgSort = noopSort\nfunc init() { pkgSort = sort.Slice }\nfunc Leak() error { var out error; xs := []int{2, 1}; pkgSort(xs, func(i, j int) bool { out = &smithy.GenericAPIError{}; return xs[i] < xs[j] }); return out }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc noop(func()) {}\nfunc Leak(runner func(func()), cond bool) error { var out error; f := noop; if cond { f = runner }; f(func() { out = &smithy.GenericAPIError{} }); return out }\n',
    'package s3\nimport (\n"sync"\n"github.com/aws/smithy-go"\n)\nfunc noop(func()) {}\nfunc Leak() (out error) { var once sync.Once; f := noop; f = once.Do; defer f(func() { out = &smithy.GenericAPIError{} }); return nil }\n',
    'package s3\nimport (\n"sync"\n"github.com/aws/smithy-go"\n)\nfunc noop(func()) {}\nfunc pick(b bool) func(func()) { if b { return noop }; var once sync.Once; return once.Do }\nfunc Leak(b bool) error { var out error; pick(b)(func() { out = &smithy.GenericAPIError{} }); return out }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak(out *string) { *out = (&smithy.GenericAPIError{Message: "s"}).Error() }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak(out []string) { out[0] = (&smithy.GenericAPIError{Message: "s"}).Error() }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak(out map[string]string) { out["k"] = (&smithy.GenericAPIError{Message: "s"}).Error() }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak(out chan string) { out <- (&smithy.GenericAPIError{Message: "s"}).Error() }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak(dst []byte) { copy(dst, (&smithy.GenericAPIError{Message: "s"}).Error()) }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak(dst *[]byte) { *dst = []byte((&smithy.GenericAPIError{Message: "s"}).Error()) }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak(cb func(string)) { cb((&smithy.GenericAPIError{Message: "s"}).Error()) }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak(out *struct{ S string }) { out.S = (&smithy.GenericAPIError{Message: "s"}).Error() }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype outBox struct{ s string }\nfunc Leak(out *outBox) { out.s = (&smithy.GenericAPIError{Message: "s"}).Error() }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() string { return (&smithy.GenericAPIError{Message: "s"}).Error() }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() []byte { return []byte((&smithy.GenericAPIError{Message: "s"}).Error()) }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() []rune { return []rune((&smithy.GenericAPIError{Message: "s"}).Error()) }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar Leak string = (&smithy.GenericAPIError{Message: "s"}).Error()\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype box struct{ cb func() }\nfunc (b *box) run() { b.cb() }\nfunc Leak() error { var out error; b := box{cb: func() { out = &smithy.GenericAPIError{} }}; f := b.run; g := f; g(); return out }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak(out chan byte) { for _, b := range []byte((&smithy.GenericAPIError{Message: "s"}).Error()) { out <- b } }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak(out chan rune) { for _, r := range (&smithy.GenericAPIError{Message: "s"}).Error() { out <- r } }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak(cb func(byte)) { cb((&smithy.GenericAPIError{Message: "s"}).Error()[0]) }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak(cb func(rune)) { for _, r := range (&smithy.GenericAPIError{Message: "s"}).Error() { cb(r) } }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak(i int) byte { return (&smithy.GenericAPIError{Message: "s"}).Error()[i] }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak(out *byte, i int) { *out = (&smithy.GenericAPIError{Message: "s"}).Error()[i] }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nvar Leak byte = (&smithy.GenericAPIError{Message: "s"}).Error()[0]\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak(m map[int]byte) { m[0] = (&smithy.GenericAPIError{Message: "s"}).Error()[0] }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak(m map[int]rune) { m[0] = []rune((&smithy.GenericAPIError{Message: "s"}).Error())[0] }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() <-chan byte { ch := make(chan byte, 1); ch <- (&smithy.GenericAPIError{Message: "s"}).Error()[0]; return ch }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() func(int) byte { s := (&smithy.GenericAPIError{Message: "s"}).Error(); return func(i int) byte { return s[i] } }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Out struct{ R rune }\nfunc Leak() Out { return Out{R: []rune((&smithy.GenericAPIError{Message: "s"}).Error())[0]} }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() []int { var out []int; for _, r := range (&smithy.GenericAPIError{Message: "s"}).Error() { out = append(out, int(r)) }; return out }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() []uint16 { var out []uint16; for _, r := range (&smithy.GenericAPIError{Message: "s"}).Error() { out = append(out, uint16(r)) }; return out }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype myOctet = uint8\nfunc Leak() myOctet { return myOctet((&smithy.GenericAPIError{Message: "s"}).Error()[0]) }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Store struct{ err error }\nfunc (s *Store) Leak() { s.err = &smithy.GenericAPIError{Message: "s"} }\nfunc (s *Store) Error() string { return s.err.Error() }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Store struct{ msg string }\nfunc (s *Store) Leak() { s.msg = (&smithy.GenericAPIError{Message: "s"}).Error() }\nfunc (s *Store) String() string { return s.msg }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Store struct{ msg string }\nfunc Leak() *Store { return &Store{msg: (&smithy.GenericAPIError{Message: "s"}).Error()} }\nfunc (s *Store) Message() string { return s.msg }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Store struct{ msg string }\nfunc Leak() Store { return Store{msg: (&smithy.GenericAPIError{Message: "s"}).Error()} }\nfunc (s Store) Bytes() []byte { return []byte(s.msg) }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Store struct{ err error }\nfunc Leak() *Store { return &Store{err: &smithy.GenericAPIError{}} }\nfunc (s *Store) Get(k int) error { _ = k; return s.err }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Store struct{ err error }\nfunc Leak() *Store { return &Store{err: &smithy.GenericAPIError{}} }\nfunc (s *Store) Inspect(cb func(error)) { cb(s.err) }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Store struct{ msg string }\nfunc Leak() *Store { return &Store{msg: (&smithy.GenericAPIError{Message: "s"}).Error()} }\nfunc (s *Store) CopyOut(dst *string) { *dst = s.msg }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() func(func(error)) { return func(cb func(error)) { cb(&smithy.GenericAPIError{}) } }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() func(func(string)) { return func(cb func(string)) { cb((&smithy.GenericAPIError{Message: "s"}).Error()) } }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak(out *func(func(error))) { *out = func(cb func(error)) { cb(&smithy.GenericAPIError{}) } }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak(out []func(func(string))) { out[0] = func(cb func(string)) { cb((&smithy.GenericAPIError{Message: "s"}).Error()) } }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() []func(func(error)) { return []func(func(error)){func(cb func(error)) { cb(&smithy.GenericAPIError{}) }} }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype store struct{ err error }\nfunc (s *store) Load() { s.err = &smithy.GenericAPIError{} }\nfunc (s *store) Leak() string { return s.err.Error() }\nfunc NewStore() interface{ Load(); Leak() string } { return &store{} }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype store struct{ err error }\nfunc (s *store) Load() { s.err = &smithy.GenericAPIError{} }\nfunc (s *store) Leak() string { return s.err.Error() }\nfunc NewAny() any { return &store{} }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Loader interface{ Load(); Leak() string }\ntype store struct{ err error }\nfunc (s *store) Load() { s.err = &smithy.GenericAPIError{} }\nfunc (s *store) Leak() string { return s.err.Error() }\nvar DefaultLoader Loader = &store{}\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype store struct{ err error }\nfunc (s *store) Load() { s.err = &smithy.GenericAPIError{} }\nfunc (s *store) Leak() string { return s.err.Error() }\nvar defaultStore store\nfunc NewFromZero() any { return &defaultStore }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Store struct{ msg string }\nfunc (s *Store) Load() { p := &s.msg; *p = (&smithy.GenericAPIError{Message: "s"}).Error() }\nfunc (s *Store) Leak() string { return s.msg }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Store struct{ msg string }\nfunc writePtr(p *string) { *p = (&smithy.GenericAPIError{Message: "s"}).Error() }\nfunc (s *Store) Load() { p := &s.msg; writePtr(p) }\nfunc (s *Store) Leak() string { return s.msg }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype inner struct{ msg string }\ntype Store struct{ v inner }\nfunc (s *Store) Load() { s.v.msg = (&smithy.GenericAPIError{Message: "s"}).Error() }\nfunc (s *Store) Leak() string { return s.v.msg }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Store struct{ buf []string }\nfunc (s Store) Load() { a := s.buf; a[0] = (&smithy.GenericAPIError{Message: "s"}).Error() }\nfunc (s Store) Leak() string { return s.buf[0] }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Store struct{ msg string }\nfunc setMsg(s *Store, m string) { s.msg = m }\nfunc (s *Store) Load() { setMsg(s, (&smithy.GenericAPIError{Message: "s"}).Error()) }\nfunc (s *Store) Leak() string { return s.msg }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Store struct{ msg string }\nfunc (s *Store) set(m string) { s.msg = m }\nfunc (s *Store) Load() { s.set((&smithy.GenericAPIError{Message: "s"}).Error()) }\nfunc (s *Store) Leak() string { return s.msg }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Store struct{ msg string }\nfunc setPtr(dst *string, m string) { *dst = m }\nfunc (s *Store) Load() { setPtr(&s.msg, (&smithy.GenericAPIError{Message: "s"}).Error()) }\nfunc (s *Store) Leak() string { return s.msg }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Store struct{ msg string }\nfunc build(m string) *Store { return &Store{msg: m} }\nfunc New() *Store { return build((&smithy.GenericAPIError{Message: "s"}).Error()) }\nfunc (s *Store) Leak() string { return s.msg }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Store struct{ msg string }\nfunc buildPos(m string) Store { return Store{m} }\nfunc New() Store { return buildPos((&smithy.GenericAPIError{Message: "s"}).Error()) }\nfunc (s Store) Leak() []byte { return []byte(s.msg) }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Store struct{ emit func(func(string)) }\nfunc New() *Store { return &Store{emit: func(cb func(string)) { cb((&smithy.GenericAPIError{Message: "s"}).Error()) }} }\nfunc (s *Store) Leak(cb func(string)) { s.emit(cb) }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Store struct{ emit func(func(string)) }\nfunc buildEmit(m string) *Store { return &Store{emit: func(cb func(string)) { cb(m) }} }\nfunc New() *Store { return buildEmit((&smithy.GenericAPIError{Message: "s"}).Error()) }\nfunc (s *Store) Leak(cb func(string)) { s.emit(cb) }\n',
    'package s3\nimport (\n"github.com/aws/aws-sdk-go-v2/aws"\n"github.com/aws/smithy-go"\n)\nfunc Leak() string { cfg := aws.Config{}; cfg.Region = (&smithy.GenericAPIError{Message: "s"}).Error(); return cfg.Region }\n',
    'package s3\nimport (\n"github.com/aws/aws-sdk-go-v2/aws"\n"github.com/aws/smithy-go"\n)\nfunc Leak() string { return aws.Config{Region: (&smithy.GenericAPIError{Message: "s"}).Error()}.Region }\n',
    'package s3\nimport (\n"github.com/aws/aws-sdk-go-v2/aws"\n"github.com/aws/smithy-go"\n)\nfunc readReg(c aws.Config) string { return c.Region }\nfunc Leak() string { return readReg(aws.Config{Region: (&smithy.GenericAPIError{Message: "s"}).Error()}) }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() string { var api smithy.APIError = &smithy.GenericAPIError{Code: (&smithy.GenericAPIError{Message: "s"}).Error()}; return api.ErrorCode() }\n',
    'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() string { g := &smithy.GenericAPIError{}; g.Code = (&smithy.GenericAPIError{Message: "s"}).Error(); var api smithy.APIError = g; return api.ErrorCode() }\n',
    'package s3\nimport (\n"errors"\n"github.com/aws/smithy-go"\n)\nfunc Leak() string { var raw error = &smithy.GenericAPIError{Code: (&smithy.GenericAPIError{Message: "s"}).Error()}; var api smithy.APIError; if errors.As(raw, &api) { return api.ErrorCode() }; return "" }\n',
    'package s3\nimport (\n"github.com/aws/aws-sdk-go-v2/aws"\n"github.com/aws/smithy-go"\n)\ntype box struct{ cfg aws.Config }\nfunc Leak() string { h := box{cfg: aws.Config{Region: (&smithy.GenericAPIError{Message: "s"}).Error()}}; return h.cfg.Region }\n',
    'package s3\nimport (\n"github.com/aws/aws-sdk-go-v2/aws"\n"github.com/aws/smithy-go"\n)\ntype pbox struct{ cfg *aws.Config }\nfunc Leak() string { h := pbox{cfg: &aws.Config{Region: (&smithy.GenericAPIError{Message: "s"}).Error()}}; return h.cfg.Region }\n',
    'package s3\nimport (\n"github.com/aws/aws-sdk-go-v2/aws"\n"github.com/aws/smithy-go"\n)\ntype box struct{ cfg aws.Config }\nfunc buildBox(m string) box { return box{cfg: aws.Config{Region: m}} }\nfunc Leak() string { h := buildBox((&smithy.GenericAPIError{Message: "s"}).Error()); return h.cfg.Region }\n',
    'package s3\nimport (\n"github.com/aws/aws-sdk-go-v2/aws"\n"github.com/aws/smithy-go"\n)\ntype box struct{ cfg aws.Config }\nvar pkgBox = box{cfg: aws.Config{Region: (&smithy.GenericAPIError{Message: "s"}).Error()}}\nfunc Leak() string { return pkgBox.cfg.Region }\n',
    'package s3\nimport (\n"errors"\n"github.com/aws/smithy-go"\n)\nfunc setGenCode(g *smithy.GenericAPIError, m string) { g.Code = m }\nfunc Leak() string { g := &smithy.GenericAPIError{}; setGenCode(g, (&smithy.GenericAPIError{Message: "s"}).Error()); var api smithy.APIError; if errors.As(g, &api) { return api.ErrorCode() }; return "" }\n',
    'package s3\nimport (\n"errors"\n"github.com/aws/smithy-go"\n)\nfunc taintGenCode(g *smithy.GenericAPIError) { g.Code = (&smithy.GenericAPIError{Message: "s"}).Error() }\nfunc Leak() string { g := &smithy.GenericAPIError{}; taintGenCode(g); var api smithy.APIError; if errors.As(g, &api) { return api.ErrorCode() }; return "" }\n',
    'package s3\nimport (\n"errors"\n"github.com/aws/smithy-go"\n)\nfunc setCodePtr(p *string, m string) { *p = m }\nfunc Leak() string { g := &smithy.GenericAPIError{}; setCodePtr(&g.Code, (&smithy.GenericAPIError{Message: "s"}).Error()); var api smithy.APIError; if errors.As(g, &api) { return api.ErrorCode() }; return "" }\n',
    'package s3\nimport (\n"errors"\n"github.com/aws/smithy-go"\n)\nfunc buildGenErr(m string) *smithy.GenericAPIError { return &smithy.GenericAPIError{Code: m} }\nfunc Leak() string { g := buildGenErr((&smithy.GenericAPIError{Message: "s"}).Error()); var api smithy.APIError; if errors.As(g, &api) { return api.ErrorCode() }; return "" }\n',
    'package s3\nimport (\n"context"\n"github.com/aws/aws-sdk-go-v2/aws"\nawss3 "github.com/aws/aws-sdk-go-v2/service/s3"\n"github.com/aws/smithy-go"\n)\ntype Store struct{ c *awss3.Client }\nfunc (s *Store) Leak(ctx context.Context) string { o, _ := s.c.HeadObject(ctx, &awss3.HeadObjectInput{}); p := o; p.ETag = aws.String((&smithy.GenericAPIError{Message: "s"}).Error()); return aws.ToString(o.ETag) }\n',
    'package s3\nimport (\n"context"\n"github.com/aws/aws-sdk-go-v2/aws"\nawss3 "github.com/aws/aws-sdk-go-v2/service/s3"\n"github.com/aws/smithy-go"\n)\ntype Store struct{ c *awss3.Client }\nfunc (s *Store) Leak(ctx context.Context) string { o, _ := s.c.HeadObject(ctx, &awss3.HeadObjectInput{}); ep := &o.ETag; *ep = aws.String((&smithy.GenericAPIError{Message: "s"}).Error()); return aws.ToString(o.ETag) }\n',
    'package s3\nimport (\n"context"\n"github.com/aws/aws-sdk-go-v2/aws"\nawss3 "github.com/aws/aws-sdk-go-v2/service/s3"\n"github.com/aws/smithy-go"\n)\ntype Store struct{ c *awss3.Client }\nfunc setOutETag(o *awss3.HeadObjectOutput, m string) { o.ETag = aws.String(m) }\nfunc (s *Store) Leak(ctx context.Context) string { o, _ := s.c.HeadObject(ctx, &awss3.HeadObjectInput{}); setOutETag(o, (&smithy.GenericAPIError{Message: "s"}).Error()); return aws.ToString(o.ETag) }\n',
    'package s3\nimport (\n"context"\n"github.com/aws/aws-sdk-go-v2/aws"\nawss3 "github.com/aws/aws-sdk-go-v2/service/s3"\n"github.com/aws/smithy-go"\n)\ntype Store struct{ c *awss3.Client }\nfunc setOutETagRaw(o *awss3.HeadObjectOutput) { o.ETag = aws.String((&smithy.GenericAPIError{Message: "s"}).Error()) }\nfunc (s *Store) Leak(ctx context.Context) string { o, _ := s.c.HeadObject(ctx, &awss3.HeadObjectInput{}); setOutETagRaw(o); return aws.ToString(o.ETag) }\n',
    'package s3\nimport (\n"context"\nawss3 "github.com/aws/aws-sdk-go-v2/service/s3"\n"github.com/aws/smithy-go"\n)\ntype Store struct{ c *awss3.Client }\nfunc (s *Store) Leak(ctx context.Context) string { o, _ := s.c.HeadObject(ctx, &awss3.HeadObjectInput{}); m := o.Metadata; m["k"] = (&smithy.GenericAPIError{Message: "s"}).Error(); return o.Metadata["k"] }\n',
    'package s3\nimport (\n"context"\nawss3 "github.com/aws/aws-sdk-go-v2/service/s3"\n"github.com/aws/smithy-go"\n)\ntype Store struct{ c *awss3.Client }\nfunc setMeta(m map[string]string, v string) { m["k"] = v }\nfunc (s *Store) Leak(ctx context.Context) string { o, _ := s.c.HeadObject(ctx, &awss3.HeadObjectInput{}); setMeta(o.Metadata, (&smithy.GenericAPIError{Message: "s"}).Error()); return o.Metadata["k"] }\n',
    'package s3\nimport (\n"context"\n"io"\n"strings"\nawss3 "github.com/aws/aws-sdk-go-v2/service/s3"\n"github.com/aws/smithy-go"\n)\ntype Store struct{ c *awss3.Client }\nfunc (s *Store) Leak(ctx context.Context) []byte { o, _ := s.c.GetObject(ctx, &awss3.GetObjectInput{}); b := o.Body; b = io.NopCloser(strings.NewReader((&smithy.GenericAPIError{Message: "s"}).Error())); d, _ := io.ReadAll(b); return d }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Store struct{ msg string }\nfunc (s *Store) Load() { type P *string; p := P(&s.msg); *p = (&smithy.GenericAPIError{Message: "s"}).Error() }\nfunc (s *Store) Leak() string { return s.msg }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype item struct{ msg string }\ntype Store struct{ items []item }\nfunc (s *Store) Load() { a := s.items; a[0].msg = (&smithy.GenericAPIError{Message: "s"}).Error() }\nfunc (s *Store) Leak() string { return s.items[0].msg }\n',
    'package s3\nimport (\n"github.com/aws/aws-sdk-go-v2/aws"\n"github.com/aws/smithy-go"\n)\nfunc Leak() string { cfg := aws.Config{}; ptrs := []*string{&cfg.Region}; *ptrs[0] = (&smithy.GenericAPIError{Message: "s"}).Error(); return cfg.Region }\n',
    'package s3\nimport (\n"github.com/aws/aws-sdk-go-v2/aws"\n"github.com/aws/smithy-go"\n)\nfunc Leak() string { cfg := aws.Config{}; ptrs := [1]*string{&cfg.Region}; *ptrs[0] = (&smithy.GenericAPIError{Message: "s"}).Error(); return cfg.Region }\n',
    'package s3\nimport (\n"github.com/aws/aws-sdk-go-v2/aws"\n"github.com/aws/smithy-go"\n)\nfunc Leak() string { cfg := aws.Config{}; m := map[string]*string{"k": &cfg.Region}; *m["k"] = (&smithy.GenericAPIError{Message: "s"}).Error(); return cfg.Region }\n',
    'package s3\nimport (\n"github.com/aws/aws-sdk-go-v2/aws"\n"github.com/aws/smithy-go"\n)\ntype pbox struct{ p *string }\nfunc Leak() string { cfg := aws.Config{}; b := pbox{p: &cfg.Region}; *b.p = (&smithy.GenericAPIError{Message: "s"}).Error(); return cfg.Region }\n',
    'package s3\nimport (\n"github.com/aws/aws-sdk-go-v2/aws"\n"github.com/aws/smithy-go"\n)\nfunc Leak() string { cfg := aws.Config{}; ch := make(chan *string, 1); ch <- &cfg.Region; p := <-ch; *p = (&smithy.GenericAPIError{Message: "s"}).Error(); return cfg.Region }\n',
    'package s3\nimport (\n"github.com/aws/aws-sdk-go-v2/aws"\n"github.com/aws/smithy-go"\n)\nfunc idPtr(p *string) *string { return p }\nfunc Leak() string { cfg := aws.Config{}; p := idPtr(&cfg.Region); *p = (&smithy.GenericAPIError{Message: "s"}).Error(); return cfg.Region }\n',
    'package s3\nimport (\n"github.com/aws/aws-sdk-go-v2/aws"\n"github.com/aws/smithy-go"\n)\nfunc regPtr(c *aws.Config) *string { return &c.Region }\nfunc Leak() string { cfg := aws.Config{}; p := regPtr(&cfg); *p = (&smithy.GenericAPIError{Message: "s"}).Error(); return cfg.Region }\n',
    'package s3\nimport (\n"github.com/aws/aws-sdk-go-v2/aws"\n"github.com/aws/smithy-go"\n)\nfunc Leak() string { cfg := aws.Config{}; fn := func() *string { return &cfg.Region }; p := fn(); *p = (&smithy.GenericAPIError{Message: "s"}).Error(); return cfg.Region }\n',
    'package s3\nimport (\n"github.com/aws/aws-sdk-go-v2/aws"\n"github.com/aws/smithy-go"\n)\nfunc setSlice(ps []*string, v string) { *ps[0] = v }\nfunc Leak() string { cfg := aws.Config{}; setSlice([]*string{&cfg.Region}, (&smithy.GenericAPIError{Message: "s"}).Error()); return cfg.Region }\n',
    'package s3\nimport (\n"errors"\n"github.com/aws/smithy-go"\n)\nfunc Leak() string { g := &smithy.GenericAPIError{}; ptrs := []*string{&g.Code}; *ptrs[0] = (&smithy.GenericAPIError{Message: "s"}).Error(); var api smithy.APIError; if errors.As(g, &api) { return api.ErrorCode() }; return "" }\n',
    'package s3\nimport (\n"errors"\n"github.com/aws/smithy-go"\n)\nfunc idPtr(p *string) *string { return p }\nfunc Leak() string { g := &smithy.GenericAPIError{}; p := idPtr(&g.Code); *p = (&smithy.GenericAPIError{Message: "s"}).Error(); var api smithy.APIError; if errors.As(g, &api) { return api.ErrorCode() }; return "" }\n',
    'package s3\nimport (\n"errors"\n"github.com/aws/smithy-go"\n)\nfunc Leak() string { g := &smithy.GenericAPIError{}; fn := func() *string { return &g.Code }; *fn() = (&smithy.GenericAPIError{Message: "s"}).Error(); var api smithy.APIError; if errors.As(g, &api) { return api.ErrorCode() }; return "" }\n',
    'package s3\nimport (\n"errors"\n"github.com/aws/smithy-go"\n)\nfunc Leak() string { g := &smithy.GenericAPIError{Code: (&smithy.GenericAPIError{Message: "s"}).Error()}; w := errors.Join(g); var api smithy.APIError; if errors.As(w, &api) { return api.ErrorCode() }; return "" }\n',
    'package s3\nimport (\n"errors"\n"fmt"\n"github.com/aws/smithy-go"\n)\nfunc Leak() string { g := &smithy.GenericAPIError{Code: (&smithy.GenericAPIError{Message: "s"}).Error()}; w := fmt.Errorf("context: %w", g); u := errors.Unwrap(w); var api smithy.APIError; if errors.As(u, &api) { return api.ErrorCode() }; return "" }\n',
    'package s3\nimport (\n"errors"\n"github.com/aws/smithy-go"\n)\nfunc Leak() string { g := &smithy.GenericAPIError{Code: (&smithy.GenericAPIError{Message: "s"}).Error()}; e := any(error(g)).(error); var api smithy.APIError; if errors.As(e, &api) { return api.ErrorCode() }; return "" }\n',
    'package s3\nimport (\n"errors"\n"github.com/aws/smithy-go"\n)\nfunc Leak() string { g := &smithy.GenericAPIError{Code: (&smithy.GenericAPIError{Message: "s"}).Error()}; e := struct{ err error }{err: g}.err; var api smithy.APIError; if errors.As(e, &api) { return api.ErrorCode() }; return "" }\n',
    'package s3\nimport (\n"errors"\n"github.com/aws/smithy-go"\n)\ntype errHolder struct{ err error }\nfunc Leak() string { g := &smithy.GenericAPIError{Code: (&smithy.GenericAPIError{Message: "s"}).Error()}; h := errHolder{err: g}; var api smithy.APIError; if errors.As(h.err, &api) { return api.ErrorCode() }; return "" }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Store struct { msg string }\nfunc Leak() *Store { return &Store{msg: (&smithy.GenericAPIError{Message: "s"}).Error()} }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Store struct { msg string }\nfunc Leak() Store { return Store{msg: (&smithy.GenericAPIError{Message: "s"}).Error()} }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Store struct { msg string }\nfunc Leak() []*Store { return []*Store{{msg: (&smithy.GenericAPIError{Message: "s"}).Error()}} }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Store struct { msg string }\nfunc Leak() chan Store { ch := make(chan Store, 1); ch <- Store{msg: (&smithy.GenericAPIError{Message: "s"}).Error()}; return ch }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Store struct { msg string }\nfunc Leak() func() *Store { return func() *Store { return &Store{msg: (&smithy.GenericAPIError{Message: "s"}).Error()} } }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Store struct { msg string }\nfunc build(m string) *Store { return &Store{msg: m} }\nfunc Leak() *Store { return build((&smithy.GenericAPIError{Message: "s"}).Error()) }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Store struct { buf []byte }\nfunc Leak() *Store { return &Store{buf: []byte((&smithy.GenericAPIError{Message: "s"}).Error())} }\n',
    'package s3\nimport "github.com/aws/smithy-go"\ntype Store struct { msg string }\nfunc (s *Store) Leak() { s.msg = (&smithy.GenericAPIError{Message: "s"}).Error() }\n',
):
    errs = run_scan({"s3/probe.go": code})
    assert any("Leak" in e for e in errs), (code, errs)

for prim_nm in (
    "bool", "byte", "complex128", "complex64", "float32", "float64",
    "int", "int16", "int32", "int64", "int8", "rune", "string",
    "uint", "uint16", "uint32", "uint64", "uint8", "uintptr",
):
    for code in (
        f'package s3\nimport "github.com/aws/smithy-go"\ntype {prim_nm} interface{{}}\nfunc Leak() {prim_nm} {{ return &smithy.GenericAPIError{{}} }}\n',
        f'package s3\nimport "github.com/aws/smithy-go"\ntype {prim_nm} interface{{}}\ntype Out struct {{ V *{prim_nm} }}\nfunc Leak(dst *{prim_nm}) Out {{ *dst = &smithy.GenericAPIError{{}}; return Out{{V: dst}} }}\n',
    ):
        errs = run_scan({"s3/probe.go": code})
        assert any("Leak" in e for e in errs), (prim_nm, code, errs)

for const_nm in ("nil", "true", "false"):
    for code in (
        f'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() error {{ {const_nm} := error(&smithy.GenericAPIError{{}}); return {const_nm} }}\n',
        f'package s3\nimport "github.com/aws/smithy-go"\nvar {const_nm} error = &smithy.GenericAPIError{{}}\nfunc Leak() error {{ return {const_nm} }}\n',
        f'package s3\nimport "github.com/aws/smithy-go"\nfunc Leak() error {{ {const_nm} := error(&smithy.GenericAPIError{{}}); f := func() error {{ return {const_nm} }}; return f() }}\n',
        f'package s3\nimport "github.com/aws/smithy-go"\nfunc pass({const_nm} error) error {{ return {const_nm} }}\nfunc Leak() error {{ return pass(&smithy.GenericAPIError{{}}) }}\n',
    ):
        errs = run_scan({"s3/probe.go": code})
        assert any("Leak" in e for e in errs), (const_nm, code, errs)

errs = run_scan({
    "s3/internal/impl/impl.go": 'package impl\nimport "github.com/aws/smithy-go"\nfunc Error() error { return &smithy.GenericAPIError{} }\n',
    "s3/probe.go": 'package s3\nimport "github.com/3leaps/storageprims/s3/internal/impl"\nfunc Leak() error { return impl.Error() }\n',
})
assert any("Leak" in e for e in errs), errs

errs = run_scan({
    "s3/internal/st.go": 'package internal\nvar GlobalErr error\nfunc SetErr(e error) { GlobalErr = e }\n',
    "s3/probe.go": 'package s3\nimport (\n"github.com/3leaps/storageprims/s3/internal"\n"github.com/aws/smithy-go"\n)\nfunc Leak() error { internal.SetErr(&smithy.GenericAPIError{}); return internal.GlobalErr }\n',
})
assert any("Leak" in e for e in errs), errs

errs = run_scan({
    "s3/internal/impl/impl.go": 'package impl\nimport "github.com/aws/smithy-go"\ntype store struct{ msg string }\nfunc (s *store) Load() { s.msg = (&smithy.GenericAPIError{Message: "s"}).Error() }\nfunc (s *store) Error() string { return s.msg }\nfunc New() any { return &store{} }\n',
    "s3/probe.go": 'package s3\nimport "github.com/3leaps/storageprims/s3/internal/impl"\nfunc Leak() any { return impl.New() }\n',
})
assert any("Error" in e or "Leak" in e for e in errs), errs

errs = run_scan({
    "s3/pos.go": """package s3
import (
    "context"
    "errors"
    "fmt"
    "io"
    "net/http"
    "github.com/aws/aws-sdk-go-v2/aws"
    awss3 "github.com/aws/aws-sdk-go-v2/service/s3"
    "github.com/aws/smithy-go"
    "github.com/aws/smithy-go/transport/http"
)
type holder struct { cfg aws.Config }
type Box[T any] struct { Value T }
var _ *smithyhttp.Request
var h holder
var config aws.Config
func EchoParam(config string) any { return config }
func EchoLocal() any { config := "clean"; return config }
func EchoNamedResult() (config any) { config = "clean"; return }
func ReadRegion() any { return h.cfg.Region }
func ReadInferredRegion() any { cfg := aws.Config{Region: "sample"}; return cfg.Region }
func (b *Box[T]) Get() T { return b.Value }
func panic(_ any) {}
func CleanBoxInt() Box[int] { return Box[int]{Value: 7} }
func CleanBoxIntGet() int { b := &Box[int]{Value: 7}; return b.Get() }
func CleanShadowedPanic() { panic(&smithy.GenericAPIError{}) }
func SafeDerefString(p *string) string { return *p }
func SafeDerefErr(p *error) error { if p != nil { _ = *p }; return nil }
func SafeCapturedPtrDeref(p *string) string { f := func() string { return *p }; return f() }
func CleanStatusText() any { return http.StatusText(200) }
func CleanSmithyCode() error {
    var raw error = &smithy.GenericAPIError{}
    var apiErr smithy.APIError
    if errors.As(raw, &apiErr) {
        return fmt.Errorf("code: %s", apiErr.ErrorCode())
    }
    return errors.New("failed")
}
func SafeLoopNestedShortDecl(e error) error {
    for i := 0; i < 1; i++ {
        if i == 0 {
            x := e
            _ = x
        }
    }
    return nil
}
func SafeGotoNestedBlock(e error) error {
    i := 0
loop:
    {
        x := e
        _ = x
    }
    if i == 0 {
        i = 1
        goto loop
    }
    return nil
}
var safeFn func(error)
func noopErr(_ error) {}
func installSafe(f func(error)) { safeFn = func(e error) { f(e) } }
func CleanCapturedAndSliceCallable() error {
    installSafe(noopErr)
    safeFn(&smithy.GenericAPIError{})
    src := []func(error){noopErr}
    dst := make([]func(error), 1)
    copy(dst, src)
    dst[0](&smithy.GenericAPIError{})
    return nil
}
var PublicRegion = h.cfg.Region
var PublicBanner string = "ok"
type cleanBox struct{ cb func() }
func (b *cleanBox) run() { b.cb() }
type cleanValBox struct{ cb func() }
func (b cleanValBox) run() { b.cb() }
func CleanSavedMethodValue(out *string) string {
    b := cleanBox{cb: func() {}}
    f := b.run
    g := f
    g()
    defer f()
    s := []func(){b.run}
    s[0]()
    vb := cleanValBox{cb: func() {}}
    vf := vb.run
    vf()
    var raw error = &smithy.GenericAPIError{}
    var apiErr smithy.APIError
    if errors.As(raw, &apiErr) {
        *out = apiErr.ErrorCode()
    }
    return h.cfg.Region
}
func CleanScalarsAndHigherOrder() (int, byte, func(func(error))) {
    n := len((&smithy.GenericAPIError{Message: "s"}).Error())
    return n, 'a', func(cb func(error)) { cb(nil) }
}
type RecF func(RecG)
type RecG func(RecF)
type RecCb func(func(RecCb))
func CleanRecursiveCallbacks(c RecCb) RecF { _ = c; return nil }
func CleanAwsPtrScalars() (int64, string) {
    return aws.ToInt64(aws.Int64(5)), aws.ToString(aws.String("x"))
}
type OwnedObjectMeta struct {
    Size int64
    ETag string
}
type CleanS3Ops struct{ sdk *awss3.Client }
func (s *CleanS3Ops) HeadAndList(ctx context.Context, bucket, key string) (OwnedObjectMeta, string, []byte, error) {
    hout, herr := s.sdk.HeadObject(ctx, &awss3.HeadObjectInput{Bucket: aws.String(bucket), Key: aws.String(key)})
    if herr != nil {
        return OwnedObjectMeta{}, "", nil, errors.New("head failed")
    }
    lout, lerr := s.sdk.ListObjectsV2(ctx, &awss3.ListObjectsV2Input{Bucket: aws.String(bucket)})
    if lerr != nil {
        return OwnedObjectMeta{}, "", nil, errors.New("list failed")
    }
    first := ""
    if len(lout.Contents) > 0 {
        first = aws.ToString(lout.Contents[0].Key)
    }
    gout, gerr := s.sdk.GetObject(ctx, &awss3.GetObjectInput{Bucket: aws.String(bucket), Key: aws.String(key)})
    if gerr != nil {
        return OwnedObjectMeta{}, "", nil, errors.New("get failed")
    }
    defer gout.Body.Close()
    data, rerr := io.ReadAll(gout.Body)
    if rerr != nil {
        return OwnedObjectMeta{}, "", nil, errors.New("read failed")
    }
    return OwnedObjectMeta{Size: aws.ToInt64(hout.ContentLength), ETag: aws.ToString(hout.ETag)}, first, data, nil
}
func buildCleanHolder() holder { return holder{cfg: aws.Config{Region: "us-east-1"}} }
func CleanNestedHolderRegion() string { bh := buildCleanHolder(); return bh.cfg.Region }
func buildCleanGenErr() *smithy.GenericAPIError { return &smithy.GenericAPIError{Code: "NoSuchKey"} }
func CleanBuiltGenErrCode() string {
    g := buildCleanGenErr()
    var api smithy.APIError
    if errors.As(g, &api) {
        return api.ErrorCode()
    }
    return ""
}
func toOwnedMeta(o *awss3.HeadObjectOutput) OwnedObjectMeta {
    return OwnedObjectMeta{Size: aws.ToInt64(o.ContentLength), ETag: aws.ToString(o.ETag)}
}
func (s *CleanS3Ops) HeadViaHelper(ctx context.Context, bucket, key string) (OwnedObjectMeta, error) {
    hout, herr := s.sdk.HeadObject(ctx, &awss3.HeadObjectInput{Bucket: aws.String(bucket), Key: aws.String(key)})
    if herr != nil {
        return OwnedObjectMeta{}, errors.New("head failed")
    }
    return toOwnedMeta(hout), nil
}
type PrivateCleanStore struct { msg string }
func NewPrivateCleanStore() *PrivateCleanStore { return &PrivateCleanStore{msg: "ok"} }
func (s *PrivateCleanStore) Load() { s.msg = "ready" }
func CleanRegionPtrSlice() string {
    cfg := aws.Config{}
    ptrs := []*string{&cfg.Region}
    *ptrs[0] = "us-west-2"
    return cfg.Region
}
func CleanWrappedGenErrCode() string {
    g := &smithy.GenericAPIError{Code: "NoSuchKey"}
    w := fmt.Errorf("wrap: %w", errors.Join(g))
    var api smithy.APIError
    if errors.As(w, &api) {
        return api.ErrorCode()
    }
    return ""
}
"""
})
assert not errs, errs
PY

rm -rf "$tmp/ws/s3/use_internal_privately.go" "$tmp/ws/s3/internal" "$tmp/ws/s3/store.go"

# Ordinary s3.test/ source importing AWS must fail closed at source scan too.
cat >"$tmp/ws/s3.test/aws.go" <<'GO'
package s3dot

import _ "github.com/aws/aws-sdk-go-v2/aws"
GO
expect_fail 's3.test source AWS import' 's3.test/aws.go: non-s3 Go source file imports AWS SDK' "${run_go_env[@]}" "$tmp/ws/scripts/deps-check.sh"
rm -f "$tmp/ws/s3.test/aws.go"

echo "[ok] deps-check controls: sibling prims, optional transitive, Go modules, cgo, s3.test, tagged sources, and large-output gates verified"
