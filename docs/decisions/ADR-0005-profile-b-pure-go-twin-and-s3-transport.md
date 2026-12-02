# ADR-0005: Profile B Pure-Go Twin and S3 Transport Architecture

> **Status**: Proposed
> **Date**: 2026-11-30
> **Authors**: devlead, entarch, cxotech, secrev
> **Supersedes in part**: [ADR-0002](ADR-0002-crate-structure-and-library-first-adapter-boundaries.md) (retires the Go `cgo` binding path and replaces FFI-routed TypeScript/Python adapter layers with direct `napi-rs` and `PyO3`/`maturin` bindings over the Rust workspace crates; [ADR-0003](ADR-0003-ffi-design-for-metadata-and-streaming-data-plane.md) remains authoritative for the retained Unix/POSIX C ABI extension)

## Context

`storageprims` is a `prims` library under the
[crucible repository-classes standard](https://github.com/3leaps/crucible/blob/main/docs/standards/repository-classes.md),
carrying a four-language commitment to Rust, Go, TypeScript, and Python
consumers.

[ADR-0002](ADR-0002-crate-structure-and-library-first-adapter-boundaries.md)
originally assumed a Profile A delivery path in which Go, TypeScript, and future
bindings would consume `ffi/storageprims-ffi`. Downstream Go libraries and tools
in the ecosystem (including `recordprims` and static Go CLIs/daemons) require
`CGO_ENABLED=0` builds across Linux, macOS, and Windows. A `cgo` storage binding
would either force `cgo` onto every Go caller or push callers to maintain
duplicate conditional-write and local-confinement logic outside `storageprims`.

Adopting Profile B requires two upfront architectural decisions before Go code
lands:

1. How the pure-Go twin, the shipped Rust workspace, planned TypeScript/Python
   bindings, and the existing Unix/POSIX C ABI coexist under one version and tag.
2. Whether the pure-Go `s3/` package should implement HTTP + AWS SigV4 + auth
   resolution directly on the Go standard library (**Option A**) or wrap a
   pinned `github.com/aws/aws-sdk-go-v2/service/s3` client (**Option B**).

## Decision

### 1. Profile B Repository and Binding Architecture

1. **Two native trees, one contract and version.** `storageprims` adopts
   **Profile B** (`.fulmen/repo.yaml`). A root `go.mod`
   (`module github.com/3leaps/storageprims`, `CGO_ENABLED=0` enforced in CI)
   provides native Go packages (`storage/`, `local/`, `s3/`, `ops/`) parallel
   to the Rust workspace (`crates/storageprims-{core,local,s3,ops}`). Both
   native trees share `VERSION`, one signed `vX.Y.Z` tag, the decision records
   in `docs/decisions/`, and a shared conformance and differential parity suite
   (`conformance/` and `make crosscheck`).
2. **Bootstrap-to-locked lifecycle and conformance staging.** Because the Rust
   workspace is already published (`v0.2.1`), `.fulmen/repo.yaml` starts at
   `profile_status: bootstrapping` with **Rust** named as the operating tree.
   Today Rust is graded by its in-crate conformance suites
   (`crates/storageprims-local/tests/conformance.rs` and
   `crates/storageprims-core/tests/wire_compatibility.rs`), recorded as the
   temporary `bootstrap-in-crate-conformance` extension in `.fulmen/repo.yaml`.
   Shared language-neutral `conformance/` vectors (authored as data, never
   snapshotted from either implementation) land alongside the initial Go
   `storage/` and `local/` slice, retiring `bootstrap-in-crate-conformance` and
   immediately grading the operating Rust tree in CI before Go is marked
   operating. The repository flips to `profile_status: locked` (with a
   release-notes entry) only when both Rust and pure-Go `storage/`, `local/`,
   `s3/`, and `ops/` pass `conformance/`, `make crosscheck`, the five-target OS
   confinement matrix (`darwin/arm64`, `linux/amd64`, `linux/arm64`,
   `windows/amd64`, `windows/arm64`), scripted HTTP fault-injection tests, and
   LocalStack relay integration tests.
3. **Go `cgo` path retired; TypeScript and Python bound directly to Rust crates;
   Unix C ABI retained as a declared extension.**
   - **Go (`github.com/3leaps/storageprims/{storage,local,s3,ops}`):** Native
     pure-Go twin (`CGO_ENABLED=0`). The unimplemented `bindings/go` `cgo`
     plan in `ADR-0002` is retired.
   - **TypeScript (`@3leaps/storageprims` on npm):** Planned from an isolated
     `bindings/typescript` workspace using `napi-rs` directly over the Rust
     workspace crates (superseding `ADR-0002`'s FFI-only binding boundary for
     TypeScript while keeping `bindings/typescript` a thin translation adapter
     with zero independent storage semantics). A `wasm32-unknown-unknown` module
     cannot satisfy OS descriptor confinement (`os.Root` / `O_NOFOLLOW` / Win32
     handle-relative checks) or native TLS network transport.
   - **Python (`storageprims` on PyPI):** Planned from an isolated
     `bindings/python` workspace using `PyO3/maturin` (`abi3`) directly over the
     Rust workspace crates.
   - **Unix/POSIX C ABI (`ffi/storageprims-ffi`):** Retained as a declared
     `rust-only` extension (`unix-c-abi-surface` in `.fulmen/repo.yaml`), with
     [ADR-0003](ADR-0003-ffi-design-for-metadata-and-streaming-data-plane.md)
     remaining authoritative for native non-Go C ABI consumers and release-archive
     continuity.
4. **Leaf enforcement, environment boundary, and internal confinement.**
   - `.fulmen/repo.yaml` declares `leaf: true`, enforced in CI today on the
     Cargo workspace by `scripts/deps-check.sh` and extended to the Go module
     graph when root `go.mod` lands.
   - Repository-owned library configuration and new harness variables use
     `STORAGEPRIMS_`; native AWS credential/config variables (`AWS_*` under
     `DDR-0006`), standard host toolchain/CI variables (`CARGO_*`, `GO*`,
     `CGO_ENABLED`, `GH_TOKEN`, `GITHUB_*`, etc.), and existing release-operator /
     subprocess-local stub variables (`RELEASE_*`, `MOCK_*`, `FIXTURE_*` in
     `scripts/release-*`) are explicitly declared via the
     `standard-provider-and-toolchain-env` extension in `.fulmen/repo.yaml`.
   - In Go `local/`, handle-relative no-links traversal (`os.Root` plus
     `O_NOFOLLOW` / `RENAME_NOREPLACE` on Unix and reparse-point /
     `NtSetInformationFile` `ReplaceIfExists=false` checks on Windows) MUST live
     in an unexported internal package (`internal/rooted`, mirroring Rust's
     private `rooted.rs`), exposing no traversal types in the public Go API.

### 2. Pure-Go `s3/` Transport Choice: Pinned `aws-sdk-go-v2` (Option B)

#### Options Evaluated

| Dimension                                                                     | Option A: Zero-SDK `net/http` + Custom SigV4 & Auth Chain                                                                                                                                                                                                                      | Option B: Pinned `aws-sdk-go-v2` (`config`, `credentials`, `service/s3`)                                                                                                         |
| ----------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `CGO_ENABLED=0` & License                                                     | Pure Go (`stdlib` + `golang.org/x/sys` for `local/`). Permissive.                                                                                                                                                                                                              | Pure Go (`CGO_ENABLED=0`), 18 `github.com/aws/*` modules, **zero** non-AWS transitive dependencies, all `Apache-2.0`.                                                            |
| Binary footprint for `local/`-only callers                                    | Zero S3 dependencies in `go.mod` or binary.                                                                                                                                                                                                                                    | Listed in root `go.mod`, but Go package-level linking compiles **zero** `github.com/aws/*` packages into binaries importing only `storage` and `local`.                          |
| `CredentialSource` parity with Rust (`DDR-0006`)                              | High drift/defect risk: must implement and maintain INI profile parsing, IAM Identity Center (`sso`/`ssooidc`), `sts:AssumeRole`, `AssumeRoleWithWebIdentity`, `credential_process`, ECS container endpoints (with SSRF host guards), and IMDSv2 token rotation (~3,000+ LoC). | 1:1 parity with Rust `aws-config`: native, upstream-maintained support for env, shared profiles, SSO, STS WebIdentity/AssumeRole, ECS container credentials, and IMDSv2 refresh. |
| SigV4 & S3 wire edge cases                                                    | Custom canonical URI/query encoding, payload hashing, streaming trailers, XML error/listing parsers, and clock-skew handling owned in-repo.                                                                                                                                    | Battle-tested AWS Smithy/S3 serializers and XML parsers, symmetric with `aws-sdk-s3` in `crates/storageprims-s3`.                                                                |
| `DDR-0008`..`0013` safety invariants (`max_attempts=1`, receipts, body abort) | Direct control over `net/http.Request` and `Transport`.                                                                                                                                                                                                                        | Exact control via `s3.Options` (`Retryer: aws.NopRetryer{}`, `DisableMultiRegionAccessPoints: true`), Smithy deserialize middleware, and a custom `io.Reader` body guard.        |
| Future multipart (`DDR-0004`)                                                 | Must hand-implement multipart XML lifecycle and conditional commit headers.                                                                                                                                                                                                    | First-party `CreateMultipartUpload` / `UploadPart` / `CompleteMultipartUpload` with conditional headers.                                                                         |

#### Selected Option and Mandatory Guardrails

`storageprims` selects **Option B** (pinned `github.com/aws/aws-sdk-go-v2`,
`config`, `credentials`, `feature/ec2/imds`, and `service/s3`) subject to the
following mandatory guardrails enforced in code and CI:

1. **Public API isolation (no leaked SDK types).** No `github.com/aws/*` or
   `smithy-go` identifier may appear in any exported signature, struct field,
   or error value of `storage`, `local`, `s3`, or `ops`. `scripts/deps-check.sh`
   enforces `CGO_ENABLED=0`, forbids `github.com/aws/*` and `s3/` imports
   outside `s3/`, forbids `reflect` and `unsafe` imports inside `s3/`, and
   allow-lists only `golang.org/x/sys` (for OS confinement syscalls in
   `internal/rooted` / `local/`) and `github.com/aws/*` (in `s3/`); when root
   `go.mod` lands, `go/packages` + `go/types` exported-scope checks reject any
   exported `storage`, `local`, `s3`, or `ops` symbol exposing `github.com/aws/*`
   or `smithy-go` types, paired with behavioral tests verifying `StorageError`
   values never wrap or format SDK error types.
2. **Regional SigV4 only; MRAP disabled.** `s3/` constructs `s3.Client` with
   `DisableMultiRegionAccessPoints = true` and regional HMAC SigV4 only,
   matching `crates/storageprims-s3` (`DDR-0006`). Multi-region access point
   ARNs fail closed before network I/O.
3. **`max_attempts = 1` on guarded reads and conditional/admitted writes.**
   Guarded `GetObject` (`DDR-0008`, `DDR-0013`) and conditional or admitted
   `PutObject` (`DDR-0013`) execute with `Retryer: aws.NopRetryer{}` (single
   attempt, no SDK retry). A transport failure or lost response after request
   dispatch MUST surface `CommitKnowledge::Unknown`, never an automatic retry
   that misclassifies an already-committed write as HTTP 412 `TokenMismatch`.
4. **Single-GET coherent receipts and `x-amz-missing-meta` honesty.**
   `ReadResponseProvider` captures the HTTP status, `ETag`, `VersionId`, and raw
   `x-amz-missing-meta` header from the single `GetObject` response via Smithy
   deserialize middleware; nonzero `x-amz-missing-meta` degrades user metadata
   to `Evidence::Unavailable` (`DDR-0013`).
5. **Single-part (`<= 5 GiB`) zero-length preflight and body-abort withholding.**
   - **Zero-length preflight (`Content-Length == 0`):** Because an empty PUT has
     no payload byte to withhold, `s3/` MUST check `OperationControl`
     cancellation/deadline and probe the source `io.Reader` for immediate EOF
     before dispatching the HTTP request (matching `crates/storageprims-s3`);
     any extra byte, source read error, or tripped control fails with
     `CommitKnowledge::NotStarted` and zero network requests.
   - **Non-empty body withholding (`1 <= Content-Length <= 5 GiB`):** Admitted
     writes wrap the caller's `io.Reader` so declared byte length, source read
     errors, and `OperationControl` cancellation/deadlines are verified before
     releasing the final byte of `Content-Length`, preventing S3 from committing
     truncated bodies on mid-stream abort. Both zero-length and non-empty abort
     paths MUST be covered by scripted HTTP fault-injection tests.
6. **Credential boundary and redaction (`SDR-0001`).** `CredentialsFile` is
   rejected at provider construction without path disclosure; custom metadata
   and headers enforce US-ASCII and case-insensitive uniqueness prior to SDK
   dispatch; `String()`, `GoString()`, and `error` formatting strip endpoint
   userinfo, secrets, session tokens, and profile/env selectors.

## Consequences

### Positive

- Unlocks `CGO_ENABLED=0` Go consumers (`recordprims` bucket and local strata,
  static Go CLIs/services) under one versioned repository and conformance suite.
- Preserves full `CredentialSource::DefaultChain` and `Profile` behavioral
  parity between Rust and Go without maintaining a custom OAuth/STS/IMDS/SigV4
  stack.
- Keeps `local/`-only Go binaries free of compiled AWS SDK code while bounding
  `go.mod` to `Apache-2.0` AWS/Smithy modules and `golang.org/x/sys`.

### Negative

- Root `go.mod` includes the 18-module `aws-sdk-go-v2` subgraph in module
  metadata for all Go consumers of `github.com/3leaps/storageprims`, requiring
  periodic lockstep maintenance alongside `Cargo.lock`.
- Maintaining parallel Rust and Go implementations requires strict differential
  conformance (`make crosscheck`) once `profile_status` flips to `locked`.

## References

- `.fulmen/repo.yaml`
- `docs/decisions/ADR-0001-canonical-core-contract-and-provider-neutral-surface.md`
- `docs/decisions/ADR-0002-crate-structure-and-library-first-adapter-boundaries.md`
- `docs/decisions/ADR-0003-ffi-design-for-metadata-and-streaming-data-plane.md`
- `docs/decisions/DDR-0006-provider-configuration-surface-and-credential-representation.md`
- `docs/decisions/DDR-0011-bounded-relay.md`
- `docs/decisions/DDR-0012-local-provider.md`
- `docs/decisions/DDR-0013-core-extension-contracts.md`
- `docs/decisions/SDR-0001-credential-boundary-and-redaction-policy.md`
- `https://github.com/3leaps/crucible/blob/main/docs/standards/repository-classes.md`
