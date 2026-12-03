# Decision Records - storageprims

Process (PDR), Architecture (ADR), Design (DDR), and Security (SDR) decision
records for storageprims.

## Index

| ID       | Type     | Title                                                                                                                                        | Status              | Date       |
| -------- | -------- | -------------------------------------------------------------------------------------------------------------------------------------------- | ------------------- | ---------- |
| PDR-0001 | Process  | [Publish Library Crates After the Release Tag](PDR-0001-crates-io-after-tag.md)                                                              | Accepted            | 2026-09-23 |
| PDR-0002 | Process  | [Release Publication Gate](PDR-0002-release-publication-gate.md)                                                                             | Accepted            | 2026-09-23 |
| PDR-0003 | Process  | [Public Source and Test-Data Review](PDR-0003-public-source-review.md)                                                                       | Accepted            | 2026-09-25 |
| ADR-0001 | Arch     | [Canonical Core Contract and Provider-Neutral Surface](ADR-0001-canonical-core-contract-and-provider-neutral-surface.md)                     | Approved            | 2026-03-16 |
| ADR-0002 | Arch     | [Crate Structure and Library-First Adapter Boundaries](ADR-0002-crate-structure-and-library-first-adapter-boundaries.md)                     | Approved            | 2026-03-16 |
| ADR-0003 | Arch     | [FFI Design for Metadata and Streaming Data Plane](ADR-0003-ffi-design-for-metadata-and-streaming-data-plane.md)                             | Approved            | 2026-03-16 |
| ADR-0004 | Arch     | [Error Taxonomy and Cross-Provider Mapping](ADR-0004-error-taxonomy-and-cross-provider-mapping.md)                                           | Proposed            | 2026-03-16 |
| ADR-0005 | Arch     | [Profile B Pure-Go Twin and S3 Transport Architecture](ADR-0005-profile-b-pure-go-twin-and-s3-transport.md)                                  | Accepted            | 2026-11-30 |
| DDR-0003 | Design   | [List Pagination Semantics and Continuation-Token Contract](DDR-0003-list-pagination-semantics-and-continuation-token-contract.md)           | Approved            | 2026-03-16 |
| DDR-0004 | Design   | [Optional Capability Model](DDR-0004-optional-capability-model.md)                                                                           | Accepted-as-amended | 2026-03-16 |
| DDR-0008 | Design   | [Source-Guarded Read Contract](DDR-0008-source-guarded-read-contract.md)                                                                     | Accepted            | 2026-09-21 |
| DDR-0009 | Design   | [Bounded Inspection Contract](DDR-0009-bounded-inspection-contract.md)                                                                       | Accepted            | 2026-09-21 |
| DDR-0010 | Design   | [Delimiter Listing Contract](DDR-0010-delimiter-listing-contract.md)                                                                         | Accepted-as-amended | 2026-09-21 |
| DDR-0011 | Design   | [Bounded One-Object Relay](DDR-0011-bounded-relay.md)                                                                                        | Accepted            | 2026-10-01 |
| DDR-0012 | Design   | [Rooted Local Provider and Bounded Lexical Listing](DDR-0012-local-provider.md)                                                              | Accepted            | 2026-11-07 |
| DDR-0013 | Design   | [Receipt-Bearing Reads and Admitted Writes](DDR-0013-core-extension-contracts.md)                                                            | Accepted            | 2026-10-01 |
| DDR-0005 | Design   | [Copy Semantics Across Same-Provider and Cross-Provider Targets](DDR-0005-copy-semantics-across-same-provider-and-cross-provider-targets.md) | Approved            | 2026-03-16 |
| DDR-0006 | Design   | [Provider Configuration Surface and Credential Representation](DDR-0006-provider-configuration-surface-and-credential-representation.md)     | Proposed            | 2026-03-16 |
| DDR-0007 | Design   | [Binary-First Remote Text Inspection and Helper Boundary](DDR-0007-binary-first-remote-text-inspection-and-helper-boundary.md)               | Approved            | 2026-03-16 |
| SDR-0001 | Security | [Credential Boundary and Redaction Policy](SDR-0001-credential-boundary-and-redaction-policy.md)                                             | Proposed            | 2026-03-16 |

## Record Types

- **PDR**: Publication, review, and other repository process decisions
- **ADR**: Structural choices affecting repository boundaries, public contracts, FFI, bindings, and provider strategy
- **DDR**: API design, normalization rules, pagination semantics, capability modeling, and implementation-shaping choices
- **SDR**: Credential boundaries, redaction, safe defaults, and stream/temporary-resource hardening

## Current Implementation Snapshot

| Area                | Current state                                                                                                   |
| ------------------- | --------------------------------------------------------------------------------------------------------------- |
| Providers           | S3 / S3-compatible and rooted local filesystem implemented in Rust and pure Go; GCS and Azure Blob planned      |
| Rust workspace      | Core contracts, line/relay operations, S3 provider, and local filesystem provider implemented                   |
| Pure-Go twin        | `storage/`, `local/`, `s3/`, and `ops/` (`CGO_ENABLED=0`) implemented and conformance-checked against Rust      |
| FFI                 | C ABI implemented on Unix/POSIX (S3) as a Rust-only extension; Windows FFI and local FFI not exposed            |
| Bindings and CLI    | TypeScript (`napi-rs`), Python (`PyO3/maturin`), and CLI planned                                                |
| Optional operations | Conditional put, guarded read (S3), receipt/admitted relay hooks, and delimiter listing implemented (Rust + Go) |
| Error detail        | Canonical classes and coarse FFI codes/messages implemented; structured FFI inspection context implemented      |

## Near-Term Activity Map

This section tracks current and planned decision records, subject to use-case review.

Note: entries in the activity map are planned records. Some IDs are reserved and not yet present
as files.

## Current Consumer Drivers

- `gonimbus`: very large-bucket indexing and prefix-scoped listing; pushes storageprims toward strong pagination, delimiter-listing, and partial-failure semantics
- `fulseed`: deterministic object-store workflows; pushes storageprims toward a boring, dependency-light CRUD contract with stable auth/config behavior
- `datarakt`: Go-first transfer, inspection, and batch access; makes the planned Go bindings and streaming design immediate priorities
- `lanyte`: native Rust plus future IPC-wrapped storage access; reinforces mechanism/policy separation and clean primitive boundaries

Working planning companion:

- `.plans/bootstrap/consumer-parity-matrix.md`

### ADR Activity

1. **ADR-0002: Crate Structure and Library-First Adapter Boundaries**
   - Confirm workspace members and dependency direction
   - Lock provider crate boundaries, FFI crate role, utility CLI role, and binding layout
   - Enforce DRY library-first adapter boundaries to prevent CLI/control-plane drift

2. **ADR-0003: FFI Design for Metadata and Streaming Data Plane**
   - Lock JSON control-plane contract strategy
   - Lock pipe/file-descriptor data-plane strategy
   - Define ownership, lifecycle, error state, and runtime-management rules
   - Incorporate the lesson from gonimbus streaming contracts while preserving a cleaner Go `io.Reader` / `io.Writer` binding surface

3. **ADR-0004: Error Taxonomy and Cross-Provider Mapping**
   - Align canonical errors with rsfulmen patterns where appropriate
   - Define FFI-facing error codes and binding mapping expectations
   - Decide what provider detail is preserved vs normalized away

4. **ADR-0005: Profile B Pure-Go Twin and S3 Transport Architecture**
   - Adopt Profile B (`CGO_ENABLED=0` pure-Go twin + Rust workspace) and retire the planned Go `cgo` binding path
   - Select pinned `aws-sdk-go-v2` (`service/s3`, `config`, `credentials`) with single-attempt (`max_attempts = 1`), MRAP-disabled, and API-isolation guardrails
   - Lock TypeScript (`napi-rs`), Python (`PyO3/maturin`), and Unix/POSIX C ABI extension boundaries

5. **ADR-0006: TypeScript and Python Binding Packaging and Version Synchronization**
   - Decide workspace layout and release artifact expectations for `bindings/typescript` and `bindings/python`
   - Lock shared conformance grading before registry publication

6. **ADR-0007: Artifact Groups and Binding Consumer Strategy**
   - Plan for static artifacts for Go and runtime packaging for TS/Python-class consumers
   - Decide Windows toolchain split if needed
   - Keep this behind ADR-0006 unless release design accelerates early

7. **ADR-0008: Schema Contracts and Versioning for Control-Plane JSON**
   - Decide whether control-plane payloads get formal JSON Schema in v0.1
   - If yes, lock schema IDs, versioning, and validation expectations

### DDR Activity

1. **DDR-0001: Storage Scope - primitives only, not orchestration**
2. **DDR-0002: URI Parsing Model and Target Normalization Rules**
3. **DDR-0003: List Pagination Semantics and Continuation Token Contract**
   - Define literal-prefix semantics and opaque continuation tokens
   - Keep durable checkpoint/resume policy above the library
   - Preserve list performance for large-bucket consumers

4. **DDR-0004: Optional Capability Model**
   - Keep the minimum provider surface small and universal
   - Represent delimiter listing, multipart, and future advanced behaviors as explicit capabilities
   - Provide a binding-friendly capability discovery story

5. **DDR-0005: Copy Semantics Across Same-Provider and Cross-Provider Targets**
   - define `copy` as byte-preserving object movement
   - prefer native same-provider copy when it preserves semantics
   - require cross-provider relay as the common path when native copy is unavailable

6. **DDR-0006: Provider Configuration Surface and Binding Representation**
   - Decide how profile/config names, credential-file paths, endpoint URLs, and env-driven resolution are expressed
   - Keep secret-bearing material out of the default happy path where possible
   - Make separate-process control-plane use cases explicit rather than relying on hidden ambient state

7. **DDR-0007: Binary-First Remote Text Inspection and Helper Boundary**
   - keep storageprims byte-oriented
   - allow a shared helper layer for encoding detection and LF/CRLF/CR framing
   - leave record semantics and format-specific parsing above the storage primitive layer

### SDR Activity

1. **SDR-0001: Credential Boundary and Redaction Policy**
   - classify safe vs risky credential input channels
   - define what may be passed directly, what should be file/env based, and what must be redacted in logs/errors

2. **SDR-0002: Safe Defaults for Auth Chains, Retries, and Local Provider Behavior**
3. **SDR-0003: Stream, Pipe, and Temporary Resource Lifecycle Hardening**
4. **SDR-0004: Customer Metadata and User-Supplied Headers Boundary**

## Sequencing Guidance

Before another provider or language binding is added, storageprims should have at least:

1. ADR-0001
2. ADR-0003
3. ADR-0004
4. DDR-0003
5. DDR-0004
6. ADR-0006

Those six decisions stop the most expensive forms of cross-language and
cross-repository drift. Rust-only provider crates that introduce no C ABI
constructors or language-binding distribution artifacts (such as
`storageprims-local` under [DDR-0012](DDR-0012-local-provider.md)) are explicitly
exempt from waiting on ADR-0006.
