# storageprims Conformance Suite

This directory holds language-neutral conformance vectors authored as static data
under the Profile B twin contract (`docs/decisions/ADR-0005-profile-b-pure-go-twin-and-s3-transport.md`).

Every operating native implementation (`crates/storageprims-{core,local}` in Rust
and `storage/`, `local/` in pure Go) grades its normalized outputs, byte payloads,
receipts, capability declarations, and canonical error/extension refusal codes
independently against these vectors in CI (`cargo test` and `CGO_ENABLED=0 go test ./...`),
and `make crosscheck` (`scripts/crosscheck.sh`) verifies byte-for-byte agreement
between Rust, Go, and the reference listing oracle (`scripts/listing_oracle.py`).

## Layout

- `core/v1/uri-and-selectors.json` — URI parsing (`s3://`, `gs://`, `azb://`, `file://`),
  endpoint userinfo sanitization, and guarded-read source selector validation.
- `core/v1/wire-and-config.json` — Positive and negative JSON wire compatibility
  vectors for `ProviderConfig`, `CredentialSource`, `TargetConfig`, `PutOptions`,
  and `PutPrecondition` (enforcing required fields, non-null variant payloads,
  and omitted-field defaults identically across Rust and Go).
- `local/v1/scenarios.json` — Multi-step local provider scenarios covering
  capabilities, probe honesty, CRUD, byte ranges, native copy and self-copy,
  atomic `must_not_exist` conditional writes, `AdmittedPutProvider` / `PreparedPut`
  4-state `CommitKnowledge`, `ReadResponseProvider` receipts and metadata
  `Evidence`, key/namespace/reserved-temp validation, flat `K+1`-slot lexical
  UTF-8 listing, `"/"` delimiter listing (including empty-directory prefixes),
  and case-mismatched prefix handling.
