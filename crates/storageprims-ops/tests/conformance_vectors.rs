// SPDX-License-Identifier: MIT OR Apache-2.0

//! Language-neutral ops conformance vector grading (`conformance/ops/v1/scenarios.json`).

use std::{
    collections::BTreeMap,
    fs,
    io::Cursor,
    path::PathBuf,
    sync::{
        atomic::{AtomicUsize, Ordering},
        Arc,
    },
    time::Duration,
};

use serde::{Deserialize, Serialize};
use storageprims_core::{
    BoxFuture, BoxedByteStream, ByteWindow, Cancellation, Capability, CommitKnowledge,
    ConflictKind, CopyRequest, CopyResult, ExtensionErrorKind, GetRangeRequest,
    GuardedRangeRequest, GuardedReadProvider, GuardedReadResponse, GuardedReadSelection,
    InspectionKind, ListOptions, ListResult, ObjectMetadata, ProviderKind, PutOptions,
    PutPrecondition, PutResult, ReadRequest, SourceObservation, SourceReceipt, StorageError,
    StorageOperation, StorageProvider,
};
use storageprims_local::LocalProvider;
use storageprims_ops::{
    count_lines, head_lines_with_options, mid_lines_with_options, preview_bytes, relay_copy,
    tail_lines_with_options, InspectionBudget, LineEnding, LineOptions, MetadataPolicy,
    ReadStrategy, RelayRequest, TransferBudget, TransferFailureKind,
};

#[derive(Deserialize)]
struct OpsConformanceDoc {
    budget_cases: Vec<BudgetCase>,
    local_relay_cases: Vec<LocalRelayCase>,
    line_cases: Vec<LineCase>,
}

#[derive(Deserialize)]
struct BudgetCase {
    id: String,
    max_payload_bytes: u64,
    buffer_bytes: usize,
    timeout_ms: u64,
    ok: bool,
}

#[derive(Deserialize)]
struct LocalRelayCase {
    id: String,
    seed_key: String,
    seed_utf8: String,
    #[serde(default)]
    preseed_dst_key: String,
    #[serde(default)]
    preseed_dst_utf8: String,
    source_key: String,
    destination_key: String,
    precondition: PutPrecondition,
    metadata_policy: String,
    max_payload_bytes: u64,
    buffer_bytes: usize,
    ok: bool,
    #[serde(default)]
    expect_consumed: u64,
    #[serde(default)]
    expect_delivered: u64,
    #[serde(default)]
    expect_failure_kind: String,
    #[serde(default)]
    expect_commit: String,
    #[serde(default)]
    expect_ext_kind: String,
    #[serde(default)]
    expect_cause_kind: String,
    #[serde(default)]
    expect_conflict_kind: String,
}

#[derive(Deserialize)]
struct LineCase {
    id: String,
    #[serde(default)]
    provider: String,
    op: String,
    key: String,
    payload_hex: String,
    n: usize,
    probe_size: usize,
    force_stream: bool,
    ok: bool,
    #[serde(default)]
    expect_lines: Vec<String>,
    #[serde(default)]
    expect_ending: String,
    #[serde(default)]
    expect_strategy: String,
    #[serde(default)]
    expect_count: u64,
    #[serde(default)]
    expect_err_kind: String,
    #[serde(default)]
    expect_inspection_kind: String,
}

#[derive(Serialize)]
struct OpsBudgetOut {
    id: String,
    kind: &'static str,
    ok: bool,
    err_kind: Option<&'static str>,
    err_arg: Option<String>,
}

#[derive(Serialize)]
struct OpsRelayOut {
    id: String,
    kind: &'static str,
    ok: bool,
    consumed: Option<u64>,
    delivered: Option<u64>,
    failure_kind: Option<&'static str>,
    commit: Option<&'static str>,
    ext_kind: Option<&'static str>,
    cause_kind: Option<&'static str>,
    conflict_kind: Option<&'static str>,
}

#[derive(Serialize)]
struct OpsLineOut {
    id: String,
    kind: &'static str,
    op: String,
    ok: bool,
    lines: Option<Vec<String>>,
    ending: Option<LineEnding>,
    strategy: Option<ReadStrategy>,
    count: Option<u64>,
    err_kind: Option<&'static str>,
    inspection_kind: Option<&'static str>,
}

struct VecGuardedProvider {
    key: String,
    bytes: Arc<Vec<u8>>,
}

impl StorageProvider for VecGuardedProvider {
    fn provider_kind(&self) -> ProviderKind {
        ProviderKind::S3
    }

    fn capabilities(&self) -> Vec<Capability> {
        vec![Capability::GuardedRead]
    }

    fn guarded_reads(&self) -> Option<&dyn GuardedReadProvider> {
        Some(self)
    }

    fn list(&self, _options: ListOptions) -> BoxFuture<'_, ListResult> {
        panic!("unexpected list")
    }

    fn head(&self, _key: &str) -> BoxFuture<'_, ObjectMetadata> {
        panic!("unexpected unguarded head")
    }

    fn get(&self, _key: &str) -> BoxFuture<'_, BoxedByteStream> {
        panic!("unexpected unguarded get")
    }

    fn get_range(&self, _request: GetRangeRequest) -> BoxFuture<'_, BoxedByteStream> {
        panic!("unexpected unguarded get_range")
    }

    fn put(
        &self,
        _key: &str,
        _body: BoxedByteStream,
        _options: PutOptions,
    ) -> BoxFuture<'_, PutResult> {
        panic!("unexpected put")
    }

    fn delete(&self, _key: &str) -> BoxFuture<'_, ()> {
        panic!("unexpected delete")
    }

    fn copy(&self, _request: CopyRequest) -> BoxFuture<'_, CopyResult> {
        panic!("unexpected copy")
    }
}

impl GuardedReadProvider for VecGuardedProvider {
    fn guarded_read_target_identity(&self) -> String {
        "mem|bucket".to_string()
    }

    fn observe_source(&self, key: &str) -> BoxFuture<'_, SourceObservation> {
        let key = key.to_string();
        let expected = self.key.clone();
        let bytes = self.bytes.clone();
        Box::pin(async move {
            if key != expected {
                return Err(StorageError::NotFound {
                    provider: ProviderKind::S3,
                    operation: StorageOperation::ObserveSource,
                    path: key,
                });
            }
            Ok(SourceObservation {
                receipt: SourceReceipt {
                    path: key,
                    native_version: None,
                    validator: Some("\"vec-etag\"".to_string()),
                    total_size: Some(bytes.len() as u64),
                    requested_window: None,
                    returned_window: None,
                },
                content_type: None,
                last_modified: None,
                metadata: BTreeMap::new(),
            })
        })
    }

    fn guarded_head(&self, selection: GuardedReadSelection) -> BoxFuture<'_, SourceReceipt> {
        let bytes = self.bytes.clone();
        Box::pin(async move {
            selection.validate_for("mem|bucket", selection.key(), StorageOperation::GuardedHead)?;
            Ok(SourceReceipt {
                path: selection.key().to_string(),
                native_version: None,
                validator: Some("\"vec-etag\"".to_string()),
                total_size: Some(bytes.len() as u64),
                requested_window: None,
                returned_window: None,
            })
        })
    }

    fn guarded_get(&self, _selection: GuardedReadSelection) -> BoxFuture<'_, GuardedReadResponse> {
        panic!("unexpected guarded_get")
    }

    fn guarded_get_range(
        &self,
        request: GuardedRangeRequest,
    ) -> BoxFuture<'_, GuardedReadResponse> {
        let bytes = self.bytes.clone();
        Box::pin(async move {
            request.selection.validate_for(
                "mem|bucket",
                request.selection.key(),
                StorageOperation::GuardedGetRange,
            )?;
            let total = bytes.len() as u64;
            if request.offset >= total {
                return Err(StorageError::InvalidArgument {
                    operation: Some(StorageOperation::GuardedGetRange),
                    argument: "offset".to_string(),
                    reason: "out of range".to_string(),
                });
            }
            let req_end = request.offset + request.length - 1;
            let ret_end = req_end.min(total - 1);
            let slice = bytes[request.offset as usize..=ret_end as usize].to_vec();
            Ok(GuardedReadResponse {
                receipt: SourceReceipt {
                    path: request.selection.key().to_string(),
                    native_version: None,
                    validator: Some("\"vec-etag\"".to_string()),
                    total_size: Some(total),
                    requested_window: Some(ByteWindow {
                        start: request.offset,
                        end: req_end,
                    }),
                    returned_window: Some(ByteWindow {
                        start: request.offset,
                        end: ret_end,
                    }),
                },
                reader: Box::new(Cursor::new(slice)),
            })
        })
    }
}

struct TempDirGuard(PathBuf);

impl TempDirGuard {
    fn new(label: &str) -> Self {
        static COUNTER: AtomicUsize = AtomicUsize::new(0);
        let idx = COUNTER.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "storageprims-ops-vec-{}-{}-{}",
            std::process::id(),
            label,
            idx
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("create temp dir");
        Self(dir)
    }
}

impl Drop for TempDirGuard {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn decode_hex(s: &str) -> Vec<u8> {
    assert_eq!(s.len() % 2, 0, "hex length must be even");
    (0..s.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&s[i..i + 2], 16).expect("valid hex"))
        .collect()
}

fn parse_metadata_policy(s: &str) -> MetadataPolicy {
    match s {
        "none" => MetadataPolicy::None,
        "content_type_only" => MetadataPolicy::ContentTypeOnly,
        "content_type_and_user_metadata" => MetadataPolicy::ContentTypeAndUserMetadata,
        other => panic!("unknown metadata_policy {other}"),
    }
}

fn failure_kind_str(k: TransferFailureKind) -> &'static str {
    match k {
        TransferFailureKind::InvalidRequest => "invalid_request",
        TransferFailureKind::SourceExtensionUnavailable => "source_extension_unavailable",
        TransferFailureKind::DestinationExtensionUnavailable => "destination_extension_unavailable",
        TransferFailureKind::Admission => "admission",
        TransferFailureKind::SourceOpen => "source_open",
        TransferFailureKind::SourceBody => "source_body",
        TransferFailureKind::LengthMismatch => "length_mismatch",
        TransferFailureKind::Destination => "destination",
        TransferFailureKind::Cancelled => "cancelled",
        TransferFailureKind::Deadline => "deadline",
        _ => "other",
    }
}

fn commit_str(c: CommitKnowledge) -> &'static str {
    match c {
        CommitKnowledge::NotStarted => "not_started",
        CommitKnowledge::NotCommitted => "not_committed",
        CommitKnowledge::Committed => "committed",
        CommitKnowledge::Unknown => "unknown",
        _ => "unknown",
    }
}

fn ext_kind_str(k: ExtensionErrorKind) -> &'static str {
    match k {
        ExtensionErrorKind::UnsupportedReadSelection => "unsupported_read_selection",
        ExtensionErrorKind::UnsupportedWriteMode => "unsupported_write_mode",
        ExtensionErrorKind::UnsupportedPredicate => "unsupported_predicate",
        ExtensionErrorKind::UnsupportedMetadata => "unsupported_metadata",
        ExtensionErrorKind::LengthRequired => "length_required",
        ExtensionErrorKind::LengthLimit => "length_limit",
        ExtensionErrorKind::InvalidRequest => "invalid_request",
        ExtensionErrorKind::Cancelled => "cancelled",
        ExtensionErrorKind::Deadline => "deadline",
        ExtensionErrorKind::Provider => "provider",
        _ => "provider",
    }
}

fn err_kind_str(err: &StorageError) -> &'static str {
    match err {
        StorageError::InvalidUri { .. } => "invalid_uri",
        StorageError::InvalidArgument { .. } => "invalid_argument",
        StorageError::NotFound { .. } => "not_found",
        StorageError::ContainerNotFound { .. } => "container_not_found",
        StorageError::AccessDenied { .. } => "access_denied",
        StorageError::InvalidCredentials { .. } => "invalid_credentials",
        StorageError::Throttled { .. } => "throttled",
        StorageError::ProviderUnavailable { .. } => "provider_unavailable",
        StorageError::UnsupportedCapability { .. } => "unsupported_capability",
        StorageError::Conflict { .. } => "conflict",
        StorageError::Inspection { .. } => "inspection",
        StorageError::Io { .. } => "io",
        StorageError::Other { .. } => "other",
        _ => "other",
    }
}

fn conflict_kind_str(ck: &ConflictKind) -> &'static str {
    match ck {
        ConflictKind::AlreadyExists => "already_exists",
        ConflictKind::TokenMismatch => "token_mismatch",
        ConflictKind::Other => "other",
    }
}

fn inspection_kind_str(ik: &InspectionKind) -> &'static str {
    match ik {
        InspectionKind::LimitExceeded => "limit_exceeded",
        InspectionKind::EncodingRejected => "encoding_rejected",
    }
}

#[tokio::test]
async fn ops_conformance_vectors() {
    let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    let vec_path = manifest_dir
        .join("..")
        .join("..")
        .join("conformance")
        .join("ops")
        .join("v1")
        .join("scenarios.json");
    let raw = fs::read_to_string(&vec_path).expect("read ops scenarios.json");
    let doc: OpsConformanceDoc = serde_json::from_str(&raw).expect("parse ops scenarios.json");

    let mut lines: Vec<String> = Vec::new();

    for tc in &doc.budget_cases {
        let res = TransferBudget::new(
            tc.max_payload_bytes,
            tc.buffer_bytes,
            Duration::from_millis(tc.timeout_ms),
        );
        let rec = match res {
            Ok(_) => OpsBudgetOut {
                id: tc.id.clone(),
                kind: "budget",
                ok: true,
                err_kind: None,
                err_arg: None,
            },
            Err(e) => {
                let arg = match &e {
                    StorageError::InvalidArgument { argument, .. } => Some(argument.clone()),
                    _ => None,
                };
                OpsBudgetOut {
                    id: tc.id.clone(),
                    kind: "budget",
                    ok: false,
                    err_kind: Some(err_kind_str(&e)),
                    err_arg: arg,
                }
            }
        };
        assert_eq!(rec.ok, tc.ok, "case {}", tc.id);
        lines.push(serde_json::to_string(&rec).unwrap());
    }

    for tc in &doc.local_relay_cases {
        let src_dir = TempDirGuard::new("src");
        let dst_dir = TempDirGuard::new("dst");
        let src = LocalProvider::new(&src_dir.0).expect("src local");
        let dst = LocalProvider::new(&dst_dir.0).expect("dst local");

        let seed_bytes = tc.seed_utf8.clone().into_bytes();
        src.put(
            &tc.seed_key,
            Box::new(Cursor::new(seed_bytes.clone())),
            PutOptions {
                content_length: Some(seed_bytes.len() as u64),
                ..PutOptions::default()
            },
        )
        .await
        .expect("seed put");

        if !tc.preseed_dst_key.is_empty() {
            let pre_bytes = tc.preseed_dst_utf8.clone().into_bytes();
            dst.put(
                &tc.preseed_dst_key,
                Box::new(Cursor::new(pre_bytes.clone())),
                PutOptions {
                    content_length: Some(pre_bytes.len() as u64),
                    ..PutOptions::default()
                },
            )
            .await
            .expect("preseed dst put");
        }

        let budget = TransferBudget::new(
            tc.max_payload_bytes,
            tc.buffer_bytes,
            Duration::from_secs(5),
        )
        .expect("budget");
        let req = RelayRequest::new(
            ReadRequest::Current(tc.source_key.clone()),
            tc.destination_key.clone(),
            tc.precondition.clone(),
            parse_metadata_policy(&tc.metadata_policy),
            budget,
        );
        let res = relay_copy(&src, &dst, req, Cancellation::new()).await;
        let rec = match res {
            Ok(rcpt) => OpsRelayOut {
                id: tc.id.clone(),
                kind: "local_relay",
                ok: true,
                consumed: Some(rcpt.source_bytes_consumed()),
                delivered: Some(rcpt.destination_bytes_handed_off()),
                failure_kind: None,
                commit: None,
                ext_kind: None,
                cause_kind: None,
                conflict_kind: None,
            },
            Err(tf) => {
                let mut ek_opt = None;
                let mut ck_opt = None;
                let mut cf_opt = None;
                if let Some(ext) = tf.cause() {
                    ek_opt = Some(ext_kind_str(ext.kind()));
                    if let Some(se) = ext.cause() {
                        ck_opt = Some(err_kind_str(se));
                        if let StorageError::Conflict { kind, .. } = se {
                            cf_opt = Some(conflict_kind_str(kind));
                        }
                    }
                }
                OpsRelayOut {
                    id: tc.id.clone(),
                    kind: "local_relay",
                    ok: false,
                    consumed: None,
                    delivered: None,
                    failure_kind: Some(failure_kind_str(tf.kind())),
                    commit: Some(commit_str(tf.commit())),
                    ext_kind: ek_opt,
                    cause_kind: ck_opt,
                    conflict_kind: cf_opt,
                }
            }
        };
        assert_eq!(rec.ok, tc.ok, "case {}", tc.id);
        if tc.ok {
            assert_eq!(rec.consumed, Some(tc.expect_consumed), "case {}", tc.id);
            assert_eq!(rec.delivered, Some(tc.expect_delivered), "case {}", tc.id);
        } else {
            assert_eq!(
                rec.failure_kind,
                Some(tc.expect_failure_kind.as_str()),
                "case {}",
                tc.id
            );
            assert_eq!(
                rec.commit,
                Some(tc.expect_commit.as_str()),
                "case {}",
                tc.id
            );
            if !tc.expect_ext_kind.is_empty() {
                assert_eq!(
                    rec.ext_kind,
                    Some(tc.expect_ext_kind.as_str()),
                    "case {}",
                    tc.id
                );
            }
            if !tc.expect_cause_kind.is_empty() {
                assert_eq!(
                    rec.cause_kind,
                    Some(tc.expect_cause_kind.as_str()),
                    "case {}",
                    tc.id
                );
            }
            if !tc.expect_conflict_kind.is_empty() {
                assert_eq!(
                    rec.conflict_kind,
                    Some(tc.expect_conflict_kind.as_str()),
                    "case {}",
                    tc.id
                );
            }
        }
        lines.push(serde_json::to_string(&rec).unwrap());
    }

    for tc in &doc.line_cases {
        let payload = decode_hex(&tc.payload_hex);
        let _dir_guard;
        let local_prov;
        let guarded_prov;
        let prov: &dyn StorageProvider = if tc.provider == "local" {
            let dir = TempDirGuard::new("line");
            let lp = LocalProvider::new(&dir.0).expect("line local");
            lp.put(
                &tc.key,
                Box::new(Cursor::new(payload.clone())),
                PutOptions {
                    content_length: Some(payload.len() as u64),
                    ..PutOptions::default()
                },
            )
            .await
            .expect("line put");
            _dir_guard = Some(dir);
            local_prov = Some(lp);
            local_prov.as_ref().unwrap()
        } else {
            _dir_guard = None;
            guarded_prov = Some(VecGuardedProvider {
                key: tc.key.clone(),
                bytes: Arc::new(payload),
            });
            guarded_prov.as_ref().unwrap()
        };

        let opts = LineOptions {
            probe_size: tc.probe_size,
            force_stream: tc.force_stream,
            ..LineOptions::default()
        };

        let rec = match tc.op.as_str() {
            "head" => match head_lines_with_options(prov, &tc.key, tc.n, opts).await {
                Ok(r) => OpsLineOut {
                    id: tc.id.clone(),
                    kind: "lines",
                    op: tc.op.clone(),
                    ok: true,
                    lines: Some(r.lines),
                    ending: Some(r.line_ending),
                    strategy: Some(r.strategy),
                    count: None,
                    err_kind: None,
                    inspection_kind: None,
                },
                Err(e) => {
                    let ik = match &e {
                        StorageError::Inspection { kind, .. } => Some(inspection_kind_str(kind)),
                        _ => None,
                    };
                    OpsLineOut {
                        id: tc.id.clone(),
                        kind: "lines",
                        op: tc.op.clone(),
                        ok: false,
                        lines: None,
                        ending: None,
                        strategy: None,
                        count: None,
                        err_kind: Some(err_kind_str(&e)),
                        inspection_kind: ik,
                    }
                }
            },
            "tail" => match tail_lines_with_options(prov, &tc.key, tc.n, opts).await {
                Ok(r) => OpsLineOut {
                    id: tc.id.clone(),
                    kind: "lines",
                    op: tc.op.clone(),
                    ok: true,
                    lines: Some(r.lines),
                    ending: Some(r.line_ending),
                    strategy: Some(r.strategy),
                    count: None,
                    err_kind: None,
                    inspection_kind: None,
                },
                Err(e) => {
                    let ik = match &e {
                        StorageError::Inspection { kind, .. } => Some(inspection_kind_str(kind)),
                        _ => None,
                    };
                    OpsLineOut {
                        id: tc.id.clone(),
                        kind: "lines",
                        op: tc.op.clone(),
                        ok: false,
                        lines: None,
                        ending: None,
                        strategy: None,
                        count: None,
                        err_kind: Some(err_kind_str(&e)),
                        inspection_kind: ik,
                    }
                }
            },
            "mid" => match mid_lines_with_options(prov, &tc.key, tc.n, opts).await {
                Ok(r) => OpsLineOut {
                    id: tc.id.clone(),
                    kind: "lines",
                    op: tc.op.clone(),
                    ok: true,
                    lines: Some(r.lines),
                    ending: Some(r.line_ending),
                    strategy: Some(r.strategy),
                    count: None,
                    err_kind: None,
                    inspection_kind: None,
                },
                Err(e) => {
                    let ik = match &e {
                        StorageError::Inspection { kind, .. } => Some(inspection_kind_str(kind)),
                        _ => None,
                    };
                    OpsLineOut {
                        id: tc.id.clone(),
                        kind: "lines",
                        op: tc.op.clone(),
                        ok: false,
                        lines: None,
                        ending: None,
                        strategy: None,
                        count: None,
                        err_kind: Some(err_kind_str(&e)),
                        inspection_kind: ik,
                    }
                }
            },
            "preview" => {
                match preview_bytes(prov, &tc.key, tc.n as u64, InspectionBudget::default()).await {
                    Ok(p) => OpsLineOut {
                        id: tc.id.clone(),
                        kind: "lines",
                        op: tc.op.clone(),
                        ok: true,
                        lines: Some(vec![String::from_utf8(p.bytes).expect("utf8 preview")]),
                        ending: None,
                        strategy: None,
                        count: None,
                        err_kind: None,
                        inspection_kind: None,
                    },
                    Err(e) => {
                        let ik = match &e {
                            StorageError::Inspection { kind, .. } => {
                                Some(inspection_kind_str(kind))
                            }
                            _ => None,
                        };
                        OpsLineOut {
                            id: tc.id.clone(),
                            kind: "lines",
                            op: tc.op.clone(),
                            ok: false,
                            lines: None,
                            ending: None,
                            strategy: None,
                            count: None,
                            err_kind: Some(err_kind_str(&e)),
                            inspection_kind: ik,
                        }
                    }
                }
            }
            "count" => match count_lines(prov, &tc.key).await {
                Ok(cnt) => OpsLineOut {
                    id: tc.id.clone(),
                    kind: "lines",
                    op: tc.op.clone(),
                    ok: true,
                    lines: None,
                    ending: None,
                    strategy: None,
                    count: Some(cnt),
                    err_kind: None,
                    inspection_kind: None,
                },
                Err(e) => {
                    let ik = match &e {
                        StorageError::Inspection { kind, .. } => Some(inspection_kind_str(kind)),
                        _ => None,
                    };
                    OpsLineOut {
                        id: tc.id.clone(),
                        kind: "lines",
                        op: tc.op.clone(),
                        ok: false,
                        lines: None,
                        ending: None,
                        strategy: None,
                        count: None,
                        err_kind: Some(err_kind_str(&e)),
                        inspection_kind: ik,
                    }
                }
            },
            other => panic!("unknown line op {other}"),
        };

        assert_eq!(rec.ok, tc.ok, "case {}", tc.id);
        if tc.ok {
            if tc.op == "count" {
                assert_eq!(rec.count, Some(tc.expect_count), "case {}", tc.id);
            } else if tc.op == "preview" {
                assert_eq!(rec.lines.as_ref(), Some(&tc.expect_lines), "case {}", tc.id);
            } else {
                assert_eq!(rec.lines.as_ref(), Some(&tc.expect_lines), "case {}", tc.id);
                let ending_json = serde_json::to_value(rec.ending).unwrap();
                let strategy_json = serde_json::to_value(rec.strategy).unwrap();
                assert_eq!(
                    ending_json.as_str(),
                    Some(tc.expect_ending.as_str()),
                    "case {}",
                    tc.id
                );
                assert_eq!(
                    strategy_json.as_str(),
                    Some(tc.expect_strategy.as_str()),
                    "case {}",
                    tc.id
                );
            }
        } else {
            assert_eq!(
                rec.err_kind,
                Some(tc.expect_err_kind.as_str()),
                "case {}",
                tc.id
            );
            if !tc.expect_inspection_kind.is_empty() {
                assert_eq!(
                    rec.inspection_kind,
                    Some(tc.expect_inspection_kind.as_str()),
                    "case {}",
                    tc.id
                );
            }
        }
        lines.push(serde_json::to_string(&rec).unwrap());
    }

    if let Ok(out_path) = std::env::var("STORAGEPRIMS_CONFORMANCE_OUT") {
        if !out_path.is_empty() {
            let mut body = lines.join("\n");
            body.push('\n');
            fs::write(out_path, body).expect("write conformance jsonl");
        }
    }
}
