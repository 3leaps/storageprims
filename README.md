# storageprims

[![License: MIT OR Apache-2.0](https://img.shields.io/badge/License-MIT%20OR%20Apache--2.0-blue.svg)](LICENSE-MIT)
[![Rust: 1.94.1](https://img.shields.io/badge/Rust-1.94.1-orange.svg)](https://www.rust-lang.org)

**Provider-neutral Rust and pure-Go storage primitives with S3 and local
filesystem providers and a Unix/POSIX C ABI.**

## The Problem

Cloud storage access is reimplemented independently across multiple repositories and organizations. Each implementation re-solves the same problems: auth chain resolution, error taxonomy, retry behavior, streaming I/O, credential management, provider-specific quirks. When a bug is fixed in one place, it stays broken in others. Code written against one cloud SDK is also hard to point at local disk and hard to test without a real bucket.

## The Solution

storageprims provides a uniform Rust interface for object storage. The current
workspace implements the core contracts, an S3 provider, a rooted local
filesystem provider, provider-neutral operations (bounded cross-provider relay
and line-oriented helpers), and a Unix/POSIX C ABI for S3. The same code runs
against a bucket or a local directory, so you can test storage logic on a
temporary directory and choose the backend at startup; see the
[guides](docs/guides/README.md).
Additional providers and language bindings are planned.

Part of the **3leaps prims family**:

| Library          | Domain                                         |
| ---------------- | ---------------------------------------------- |
| **sysprims**     | Process control (timeout, signals, inspection) |
| **ipcprims**     | IPC channels (async peers, schema validation)  |
| **docprims**     | Document handling                              |
| **storageprims** | Cloud object storage                           |

## Implementation Status

| Surface                                                         | Status                                                   |
| --------------------------------------------------------------- | -------------------------------------------------------- |
| Core contracts (`storageprims-core`, Go `storage/`)             | Implemented (Rust and Go)                                |
| AWS S3 and S3-compatible provider (`storageprims-s3`, Go `s3/`) | Implemented (Rust and Go)                                |
| Local filesystem provider (`storageprims-local`, Go `local/`)   | Implemented (Rust and Go)                                |
| Bounded relay and line helpers (`storageprims-ops`, Go `ops/`)  | Implemented (Rust and Go)                                |
| List, head, get, range get, put, delete, and S3-native copy     | Implemented                                              |
| Provider-enforced conditional put                               | Implemented                                              |
| Root-prefix containment for listing and object operations       | Implemented                                              |
| C ABI control JSON and descriptor/pipe streaming                | Implemented on Unix/POSIX                                |
| Portable Rust crates and pure-Go packages on Windows            | Implemented and native-tested                            |
| Windows C ABI                                                   | Planned                                                  |
| Pure-Go twin (`github.com/3leaps/storageprims`, no `cgo`)       | Bootstrapping (`storage/`, `local/`, `s3/`, `ops/` live) |
| TypeScript (`@3leaps/storageprims`) and Python (`storageprims`) | Planned                                                  |
| GCS, Azure Blob, and CLI crates                                 | Planned                                                  |
| Multipart upload                                                | Planned                                                  |
| Delimiter/common-prefix listing (S3 and local)                  | Implemented (Rust and Go)                                |

### Language Commitment (Profile B)

`storageprims` follows **Profile B** of the
[3leaps repository-classes standard](https://github.com/3leaps/crucible/blob/main/docs/standards/repository-classes.md)
(`.fulmen/repo.yaml`, [ADR-0005](docs/decisions/ADR-0005-profile-b-pure-go-twin-and-s3-transport.md)).
While `profile_status` is `bootstrapping`, the **Rust** workspace is the
operating tree, graded alongside the in-tree Go packages against `conformance/`
and `make crosscheck`:

- **Rust (`shipped`):** `storageprims-core`, `storageprims-local`,
  `storageprims-s3`, and `storageprims-ops` on crates.io.
- **Go (`planned`):** in-tree pure-Go twin (`CGO_ENABLED=0`) under root
  `module github.com/3leaps/storageprims` (`storage/`, `local/`, `s3/`, and
  `ops/` implemented; locks alongside the next tagged release).
- **TypeScript (`planned`):** reserved as `@3leaps/storageprims` on npm, bound to
  the Rust tree via `napi-rs`.
- **Python (`planned`):** intended distribution `storageprims` on PyPI, bound to
  the Rust tree via `PyO3`/`maturin`.
- **Unix/POSIX C ABI (`ffi/storageprims-ffi`):** retained as a `rust-only`
  extension ([ADR-0003](docs/decisions/ADR-0003-ffi-design-for-metadata-and-streaming-data-plane.md))
  for native non-Go consumers.

## Quick Start (Rust)

No bucket needed to try it: `cargo run -p storageprims-local --example local_roundtrip`
stores, lists, and deletes objects in a temporary directory. See the
[local provider guide](docs/guides/local-provider.md).

With S3:

```rust
use storageprims_core::{
    CredentialSource, ListOptions, ProviderConfig, ProviderKind, StorageProvider, StorageUri,
    TargetConfig,
};
use storageprims_s3::S3Provider;

let uri = StorageUri::parse("s3://my-bucket/data/")?;
let config = ProviderConfig {
    provider: ProviderKind::S3,
    target: TargetConfig::default(),
    credentials: CredentialSource::DefaultChain,
};
let provider = S3Provider::from_uri(&uri, config).await?;

let result = provider.list(ListOptions::default()).await?;
println!("{} objects", result.objects.len());
```

The snippet runs inside an async `main` (the example uses `#[tokio::main]`). The
complete, compile-checked version is
[`crates/storageprims-s3/examples/list.rs`](crates/storageprims-s3/examples/list.rs).
It uses the AWS SDK default credential chain; no credentials are passed in
arguments or source code.

### S3 authentication

The default credential chain is the recommended mode. A profile is also
supported as a non-secret selector. Explicit in-memory credential and
environment-based modes are supported for process-isolated callers, but are
caller-risk channels and are not the default happy path. The S3 provider does
not support credential-file configuration and rejects that mode during
construction.

Credential values, selectors, and environment details are omitted from normal
diagnostics. See
[DDR-0006](docs/decisions/DDR-0006-provider-configuration-surface-and-credential-representation.md)
and
[SDR-0001](docs/decisions/SDR-0001-credential-boundary-and-redaction-policy.md)
for the proposed configuration and credential-safety model.

## Architecture

storageprims uses a layered workspace architecture:

```
crates/storageprims-core     Rust core traits, optional capabilities, errors, URIs
        │
        ├── storageprims-s3      AWS S3 and S3-compatible provider (Rust)
        ├── storageprims-local   Rooted local filesystem provider (Rust)
        └── storageprims-ops     Cross-provider relay and line operations (Rust)
storage/                     Pure-Go core contracts, errors, URIs, operation control
        │
        ├── s3/                  AWS S3 and S3-compatible provider (pure Go, CGO_ENABLED=0)
        ├── local/               Rooted local filesystem provider (pure Go, CGO_ENABLED=0)
        └── ops/                 Cross-provider relay and line operations (pure Go, CGO_ENABLED=0)
conformance/                 Shared language-neutral conformance vectors
ffi/storageprims-ffi          Unix/POSIX C ABI and runtime (S3)
```

[How the libraries fit together](docs/guides/how-the-libraries-fit.md) explains
the provider contract, optional capabilities, errors, and what a failed write
tells you about whether the object landed.

### FFI Design

- **Control plane**: JSON strings for metadata operations and coarse error
  codes with last-error messages
- **Data plane**: bounded OS pipes/file descriptors for get, range get, and put

Structured provider and operation context in FFI errors remains planned.

## Platform Support

| Platform          | Target                    | Portable Rust crates | C ABI         |
| ----------------- | ------------------------- | -------------------- | ------------- |
| Linux x64 glibc   | x86_64-unknown-linux-gnu  | Native-tested        | Native-tested |
| Linux arm64 glibc | aarch64-unknown-linux-gnu | Native-tested        | Native-tested |
| macOS arm64       | aarch64-apple-darwin      | Native-tested        | Native-tested |
| Windows x64       | x86_64-pc-windows-msvc    | Native-tested        | Planned       |
| Windows arm64     | aarch64-pc-windows-msvc   | Native-tested        | Planned       |

## Development

```bash
make bootstrap    # Install tools, including cbindgen for the C ABI
make check        # Run all quality checks (fmt, lint, test, deny)
make build        # Build all crates
make test         # Run tests
make test-integration-s3  # Run provider integration via cargo nextest
```

Provider follow-on work should use the reusable hardening checklist in [docs/provider-hardening-checklist.md](docs/provider-hardening-checklist.md).

## Releases

Releases are signed git tags with signed GitHub release assets. Since
v0.1.2 the Rust crates are also published on crates.io:

```toml
storageprims-core = "0.2"
storageprims-s3 = "0.2"
storageprims-local = "0.2"
storageprims-ops = "0.2"
```

To build from the signed tag instead:

```toml
storageprims-core = { git = "https://github.com/3leaps/storageprims", tag = "v0.2.1" }
storageprims-s3 = { git = "https://github.com/3leaps/storageprims", tag = "v0.2.1" }
storageprims-local = { git = "https://github.com/3leaps/storageprims", tag = "v0.2.1" }
storageprims-ops = { git = "https://github.com/3leaps/storageprims", tag = "v0.2.1" }
```

Each GitHub release includes SHA-256 and SHA-512 manifests, minisign
signatures, and the public verification key. After downloading one release's
assets into an otherwise empty directory:

```bash
minisign -Vm SHA256SUMS -p storageprims-minisign.pub
minisign -Vm SHA512SUMS -p storageprims-minisign.pub
shasum -a 256 -c SHA256SUMS
shasum -a 512 -c SHA512SUMS
```

Release history and operator-facing verification details are in
[RELEASE_NOTES.md](RELEASE_NOTES.md) and
[RELEASE_CHECKLIST.md](RELEASE_CHECKLIST.md).

## Quality Gates

- `cargo fmt --check` — zero-diff formatting
- `cargo clippy -- -Dwarnings` — zero warnings
- `cargo test` — all tests pass
- `cargo deny check` — license and advisory compliance

## Supply Chain

- **License**: MIT OR Apache-2.0 (dual, permissive)
- **License compliance**: `cargo deny` enforces no GPL/LGPL/AGPL dependencies
- **Security audit**: `cargo audit` for known vulnerabilities
- **MSRV**: 1.94.1. The MSRV follows the minimum required by the pinned AWS SDK
  and tooling line and may be higher than some sibling crates.

## License

Licensed under either of:

- Apache License, Version 2.0 ([LICENSE-APACHE](LICENSE-APACHE))
- MIT License ([LICENSE-MIT](LICENSE-MIT))

at your option. Project attribution and naming notices are in [NOTICE](NOTICE).

## Contributing

See [AGENTS.md](AGENTS.md) for development protocols and commit attribution requirements.
