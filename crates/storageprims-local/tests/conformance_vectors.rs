// SPDX-License-Identifier: MIT OR Apache-2.0

//! Language-neutral local provider conformance vector grading (`conformance/local/v1/scenarios.json`).

use std::{
    collections::BTreeMap,
    fs,
    io::Cursor,
    path::{Path, PathBuf},
    sync::atomic::{AtomicU64, Ordering},
    time::{Duration, Instant},
};

use serde::{Deserialize, Serialize};
use storageprims_core::{
    require_delimiter_listing, AdmittedPutProvider, BoxedByteStream, Cancellation, CommitKnowledge,
    ConflictKind, CopyRequest, CredentialSourceKind, DelimiterListRequest, Evidence,
    ExtensionErrorKind, GetRangeRequest, ListOptions, OperationControl, ProbeScope, ProviderKind,
    PutOptions, PutPrecondition, ReadEnforcement, ReadRequest, ReadResponseProvider, StorageError,
    StorageProvider, WriteMode,
};
use storageprims_local::LocalProvider;
use tokio::io::AsyncReadExt;

static NEXT_TEMP: AtomicU64 = AtomicU64::new(0);

struct TempDir(PathBuf);

impl TempDir {
    fn new() -> Self {
        let dir = std::env::temp_dir().join(format!(
            "storageprims-local-vec-{}-{}",
            std::process::id(),
            NEXT_TEMP.fetch_add(1, Ordering::Relaxed)
        ));
        fs::create_dir(&dir).unwrap();
        Self(dir)
    }
    fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

#[derive(Deserialize)]
struct LocalConformanceDoc {
    key_validation: Vec<KeyValidationCase>,
    scenarios: Vec<Scenario>,
}

#[derive(Deserialize)]
struct KeyValidationCase {
    id: String,
    #[serde(default)]
    key: String,
    #[serde(default)]
    repeat_str: String,
    #[serde(default)]
    repeat_count: usize,
    #[serde(default)]
    suffix: String,
    ok: bool,
}

#[derive(Deserialize)]
struct Scenario {
    id: String,
    #[serde(default)]
    plant_dirs: Vec<String>,
    #[serde(default)]
    plant_files: BTreeMap<String, String>,
    steps: Vec<ScenarioStep>,
}

#[derive(Deserialize)]
struct ScenarioStep {
    op: String,
    #[serde(default)]
    key: String,
    #[serde(default)]
    source: String,
    #[serde(default)]
    destination: String,
    #[serde(default)]
    body_utf8: String,
    content_length: Option<u64>,
    content_type: Option<String>,
    #[serde(default)]
    precondition: String,
    #[serde(default)]
    match_token: String,
    #[serde(default)]
    offset: u64,
    #[serde(default)]
    length: u64,
    prefix: Option<String>,
    #[serde(default)]
    delimiter: String,
    max_keys: Option<u32>,
    #[serde(default)]
    pre_cancelled: bool,
    expect_size: Option<u64>,
    expect_bytes: Option<u64>,
    expect_body_utf8: Option<String>,
    expect_err_kind: Option<String>,
    expect_err_arg: Option<String>,
    expect_conflict_kind: Option<String>,
    expect_ext_kind: Option<String>,
    expect_commit: Option<String>,
    expect_cause_kind: Option<String>,
    expect_enforcement: Option<String>,
    #[serde(default)]
    expect_keys: Vec<String>,
    #[serde(default)]
    expect_objects: Vec<String>,
    #[serde(default)]
    expect_prefixes: Vec<String>,
}

#[derive(Serialize)]
struct LocalResultLine {
    scenario: String,
    step: usize,
    op: String,
    status: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    size: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    body_utf8: Option<String>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    capabilities: Vec<String>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    items: Vec<String>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    prefixes: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    enforcement: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    commit: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    ext_kind: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    err_kind: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    err_arg: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    conflict_kind: Option<String>,
}

impl LocalResultLine {
    fn base(scenario: &str, step: usize, op: &str, status: &'static str) -> Self {
        Self {
            scenario: scenario.to_string(),
            step,
            op: op.to_string(),
            status,
            size: None,
            body_utf8: None,
            capabilities: Vec::new(),
            items: Vec::new(),
            prefixes: Vec::new(),
            enforcement: None,
            commit: None,
            ext_kind: None,
            err_kind: None,
            err_arg: None,
            conflict_kind: None,
        }
    }
}

fn error_kind_str(err: &StorageError) -> &'static str {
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

fn conflict_kind_str(kind: ConflictKind) -> &'static str {
    match kind {
        ConflictKind::AlreadyExists => "already_exists",
        ConflictKind::TokenMismatch => "token_mismatch",
        ConflictKind::Other => "other",
    }
}

fn ext_kind_str(kind: ExtensionErrorKind) -> &'static str {
    match kind {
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
        _ => "other",
    }
}

fn commit_str(commit: CommitKnowledge) -> &'static str {
    match commit {
        CommitKnowledge::NotStarted => "not_started",
        CommitKnowledge::NotCommitted => "not_committed",
        CommitKnowledge::Committed => "committed",
        CommitKnowledge::Unknown => "unknown",
        _ => "unknown",
    }
}

fn enforcement_str(enf: ReadEnforcement) -> &'static str {
    match enf {
        ReadEnforcement::Unguarded => "unguarded",
        ReadEnforcement::NativeVersion => "native_version",
        ReadEnforcement::ValidatorMatch => "validator_match",
        _ => "other",
    }
}

fn make_precondition(mode: &str, token: &str) -> PutPrecondition {
    match mode {
        "" | "none" => PutPrecondition::None,
        "must_not_exist" => PutPrecondition::MustNotExist,
        "match" => PutPrecondition::Match {
            token: token.to_string(),
        },
        other => panic!("unknown precondition {other}"),
    }
}

fn body_bytes(bytes: &[u8]) -> BoxedByteStream {
    Box::new(Cursor::new(bytes.to_vec()))
}

async fn read_utf8(mut stream: BoxedByteStream) -> String {
    let mut out = Vec::new();
    stream.read_to_end(&mut out).await.unwrap();
    String::from_utf8(out).unwrap()
}

fn conformance_dir() -> PathBuf {
    std::env::var_os("STORAGEPRIMS_CONFORMANCE_DIR").map_or_else(
        || PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../conformance"),
        PathBuf::from,
    )
}

#[tokio::test]
async fn local_conformance_vectors() {
    let dir = conformance_dir();
    let repo_marker = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../.fulmen/repo.yaml");
    if !dir.exists()
        && !repo_marker.exists()
        && std::env::var_os("STORAGEPRIMS_CONFORMANCE_OUT").is_none()
    {
        return;
    }

    let vec_path = dir.join("local/v1/scenarios.json");
    let raw = fs::read_to_string(&vec_path)
        .unwrap_or_else(|e| panic!("failed to read {}: {e}", vec_path.display()));
    let doc: LocalConformanceDoc = serde_json::from_str(&raw).unwrap();

    let mut lines = Vec::new();

    let kv_fx = TempDir::new();
    let kv_prov = LocalProvider::new(kv_fx.path()).unwrap();
    for (idx, tc) in doc.key_validation.iter().enumerate() {
        let key = if tc.repeat_count > 0 {
            format!("{}{}", tc.repeat_str.repeat(tc.repeat_count), tc.suffix)
        } else {
            tc.key.clone()
        };
        let label = format!("key_validation:{}", tc.id);
        match kv_prov
            .put(&key, body_bytes(b"x"), PutOptions::default())
            .await
        {
            Ok(_) => {
                lines.push(
                    serde_json::to_string(&LocalResultLine::base(
                        &label,
                        idx,
                        "validate_key",
                        "ok",
                    ))
                    .unwrap(),
                );
                assert!(tc.ok, "{}: expected rejection for {:?}", tc.id, key);
            }
            Err(err) => {
                let kind = error_kind_str(&err).to_string();
                let arg = match &err {
                    StorageError::InvalidArgument { argument, .. } => Some(argument.clone()),
                    _ => None,
                };
                let mut rec = LocalResultLine::base(&label, idx, "validate_key", "err");
                rec.err_kind = Some(kind.clone());
                rec.err_arg = arg.clone();
                lines.push(serde_json::to_string(&rec).unwrap());
                assert!(!tc.ok, "{}: unexpected error {err}", tc.id);
                assert_eq!(kind, "invalid_argument", "{}", tc.id);
                assert_eq!(arg.as_deref(), Some("key"), "{}", tc.id);
            }
        }
    }

    for sc in &doc.scenarios {
        let fx = TempDir::new();
        for d in &sc.plant_dirs {
            fs::create_dir_all(fx.path().join(d)).unwrap();
        }
        for (rel, content) in &sc.plant_files {
            let full = fx.path().join(rel);
            if let Some(parent) = full.parent() {
                fs::create_dir_all(parent).unwrap();
            }
            fs::write(full, content.as_bytes()).unwrap();
        }
        let prov = LocalProvider::new(fx.path()).unwrap();

        for (step_idx, st) in sc.steps.iter().enumerate() {
            let line = run_step(&prov, &sc.id, step_idx, st).await;
            lines.push(serde_json::to_string(&line).unwrap());
        }
    }

    if let Some(out_path) = std::env::var_os("STORAGEPRIMS_CONFORMANCE_OUT") {
        let mut body = lines.join("\n");
        body.push('\n');
        fs::write(out_path, body).unwrap();
    }
}

async fn run_step(
    prov: &LocalProvider,
    sc_id: &str,
    step_idx: usize,
    st: &ScenarioStep,
) -> LocalResultLine {
    match st.op.as_str() {
        "check_surface" => {
            let probe = prov.probe().await.unwrap();
            assert_eq!(probe.provider, ProviderKind::Local);
            assert_eq!(probe.endpoint, None);
            assert_eq!(probe.credential_source, CredentialSourceKind::None);
            assert_eq!(probe.scope, ProbeScope::ConfiguredContainer);
            let delim = require_delimiter_listing(prov).unwrap();
            assert!(delim.supports_delimiter("/"));
            assert!(!delim.supports_delimiter("-"));
            assert_eq!(prov.put_support().max_content_length(), u64::MAX);
            assert!(prov.read_support().current());
            assert!(!prov.read_support().native_version());
            assert!(!prov.read_support().validator_match());

            let mut rec = LocalResultLine::base(sc_id, step_idx, &st.op, "ok");
            rec.capabilities = prov
                .capabilities()
                .into_iter()
                .map(|c| {
                    serde_json::to_value(c)
                        .unwrap()
                        .as_str()
                        .unwrap()
                        .to_string()
                })
                .collect();
            rec
        }
        "put" => {
            let opts = PutOptions {
                content_length: st.content_length,
                content_type: st.content_type.clone(),
                metadata: BTreeMap::new(),
                precondition: make_precondition(&st.precondition, &st.match_token),
            };
            match prov
                .put(&st.key, body_bytes(st.body_utf8.as_bytes()), opts)
                .await
            {
                Ok(res) => {
                    assert!(st.expect_err_kind.is_none(), "{sc_id}[{step_idx}]");
                    if let Some(sz) = st.expect_size {
                        assert_eq!(res.size, Some(sz), "{sc_id}[{step_idx}]");
                    }
                    let mut rec = LocalResultLine::base(sc_id, step_idx, &st.op, "ok");
                    rec.size = res.size;
                    rec
                }
                Err(err) => record_storage_err(sc_id, step_idx, st, &err),
            }
        }
        "head" => match prov.head(&st.key).await {
            Ok(meta) => {
                assert!(st.expect_err_kind.is_none(), "{sc_id}[{step_idx}]");
                if let Some(sz) = st.expect_size {
                    assert_eq!(meta.size, sz, "{sc_id}[{step_idx}]");
                }
                let mut rec = LocalResultLine::base(sc_id, step_idx, &st.op, "ok");
                rec.size = Some(meta.size);
                rec
            }
            Err(err) => record_storage_err(sc_id, step_idx, st, &err),
        },
        "get" => match prov.get(&st.key).await {
            Ok(stream) => {
                let body = read_utf8(stream).await;
                if let Some(ref want) = st.expect_body_utf8 {
                    assert_eq!(&body, want, "{sc_id}[{step_idx}]");
                }
                let mut rec = LocalResultLine::base(sc_id, step_idx, &st.op, "ok");
                rec.body_utf8 = Some(body);
                rec
            }
            Err(err) => record_storage_err(sc_id, step_idx, st, &err),
        },
        "get_range" => match prov
            .get_range(GetRangeRequest {
                key: st.key.clone(),
                offset: st.offset,
                length: st.length,
            })
            .await
        {
            Ok(stream) => {
                assert!(st.expect_err_kind.is_none(), "{sc_id}[{step_idx}]");
                let body = read_utf8(stream).await;
                if let Some(ref want) = st.expect_body_utf8 {
                    assert_eq!(&body, want, "{sc_id}[{step_idx}]");
                }
                let mut rec = LocalResultLine::base(sc_id, step_idx, &st.op, "ok");
                rec.body_utf8 = Some(body);
                rec
            }
            Err(err) => record_storage_err(sc_id, step_idx, st, &err),
        },
        "copy" => {
            let res = prov
                .copy(CopyRequest {
                    source: st.source.clone(),
                    destination: st.destination.clone(),
                })
                .await
                .unwrap();
            if let Some(b) = st.expect_bytes {
                assert_eq!(res.bytes_copied, Some(b), "{sc_id}[{step_idx}]");
            }
            let mut rec = LocalResultLine::base(sc_id, step_idx, &st.op, "ok");
            rec.size = res.bytes_copied;
            rec
        }
        "delete" => {
            prov.delete(&st.key).await.unwrap();
            LocalResultLine::base(sc_id, step_idx, &st.op, "ok")
        }
        "admit_reject" => {
            let opts = PutOptions {
                content_length: st.content_length,
                content_type: st.content_type.clone(),
                metadata: BTreeMap::new(),
                precondition: make_precondition(&st.precondition, &st.match_token),
            };
            let ext_err = prov
                .admit_put(&st.key, opts, WriteMode::SinglePart)
                .err()
                .unwrap();
            let ek = ext_kind_str(ext_err.kind()).to_string();
            if let Some(ref want) = st.expect_ext_kind {
                assert_eq!(&ek, want, "{sc_id}[{step_idx}]");
            }
            let mut rec = LocalResultLine::base(sc_id, step_idx, &st.op, "err");
            rec.ext_kind = Some(ek);
            rec
        }
        "admit_execute" => {
            let opts = PutOptions {
                content_length: st.content_length,
                content_type: None,
                metadata: BTreeMap::new(),
                precondition: make_precondition(&st.precondition, &st.match_token),
            };
            let prep = prov
                .admit_put(&st.key, opts, WriteMode::SinglePart)
                .unwrap();
            let latch = Cancellation::new();
            if st.pre_cancelled {
                latch.cancel();
            }
            let ctrl = OperationControl::new(Instant::now() + Duration::from_secs(5), latch);
            match prep
                .execute(body_bytes(st.body_utf8.as_bytes()), ctrl)
                .await
            {
                Ok(res) => {
                    assert!(st.expect_commit.is_none(), "{sc_id}[{step_idx}]");
                    if let Some(sz) = st.expect_size {
                        assert_eq!(res.size, Some(sz), "{sc_id}[{step_idx}]");
                    }
                    let mut rec = LocalResultLine::base(sc_id, step_idx, &st.op, "ok");
                    rec.size = res.size;
                    rec.commit = Some("committed".to_string());
                    rec
                }
                Err(fail) => {
                    let commit = commit_str(fail.commit()).to_string();
                    let ek = ext_kind_str(fail.error().kind()).to_string();
                    let mut cause_kind = None;
                    let mut conflict_kind = None;
                    if let Some(cause) = fail.error().cause() {
                        cause_kind = Some(error_kind_str(cause).to_string());
                        if let StorageError::Conflict { kind, .. } = cause {
                            conflict_kind = Some(conflict_kind_str(*kind).to_string());
                        }
                    }
                    if let Some(ref want) = st.expect_commit {
                        assert_eq!(&commit, want, "{sc_id}[{step_idx}]");
                    }
                    if let Some(ref want) = st.expect_ext_kind {
                        assert_eq!(&ek, want, "{sc_id}[{step_idx}]");
                    }
                    if let Some(ref want) = st.expect_cause_kind {
                        assert_eq!(
                            cause_kind.as_deref(),
                            Some(want.as_str()),
                            "{sc_id}[{step_idx}]"
                        );
                    }
                    if let Some(ref want) = st.expect_conflict_kind {
                        assert_eq!(
                            conflict_kind.as_deref(),
                            Some(want.as_str()),
                            "{sc_id}[{step_idx}]"
                        );
                    }
                    let mut rec = LocalResultLine::base(sc_id, step_idx, &st.op, "err");
                    rec.commit = Some(commit);
                    rec.ext_kind = Some(ek);
                    rec.err_kind = cause_kind;
                    rec.conflict_kind = conflict_kind;
                    rec
                }
            }
        }
        "read_response" => {
            let ctrl =
                OperationControl::new(Instant::now() + Duration::from_secs(5), Cancellation::new());
            let resp = prov
                .read_response(ReadRequest::Current(st.key.clone()), ctrl)
                .await
                .unwrap();
            assert!(matches!(
                resp.metadata().content_type(),
                Evidence::Available(None)
            ));
            assert!(matches!(
                resp.metadata().user_metadata(),
                Evidence::Available(m) if m.is_empty()
            ));
            let (stream, receipt, enf, _) = resp.into_parts();
            let body = read_utf8(stream).await;
            let enf_str = enforcement_str(enf).to_string();
            if let Some(ref want) = st.expect_body_utf8 {
                assert_eq!(&body, want, "{sc_id}[{step_idx}]");
            }
            if let Some(ref want) = st.expect_enforcement {
                assert_eq!(&enf_str, want, "{sc_id}[{step_idx}]");
            }
            let mut rec = LocalResultLine::base(sc_id, step_idx, &st.op, "ok");
            rec.size = receipt.total_size;
            rec.body_utf8 = Some(body);
            rec.enforcement = Some(enf_str);
            rec
        }
        "list_all" => {
            let mut items = Vec::new();
            let mut tok = None;
            loop {
                let page = prov
                    .list(ListOptions {
                        prefix: st.prefix.clone(),
                        continuation_token: tok,
                        max_keys: st.max_keys,
                    })
                    .await
                    .unwrap();
                items.extend(page.objects.into_iter().map(|o| o.path));
                if !page.is_truncated {
                    break;
                }
                tok = page.continuation_token;
            }
            assert_eq!(items, st.expect_keys, "{sc_id}[{step_idx}]");
            let mut rec = LocalResultLine::base(sc_id, step_idx, &st.op, "ok");
            rec.items = items;
            rec
        }
        "list_delimited_all" => {
            let delim = require_delimiter_listing(prov).unwrap();
            let mut objs = Vec::new();
            let mut pfxs = Vec::new();
            let mut tok = None;
            loop {
                let page = delim
                    .list_delimited(DelimiterListRequest {
                        prefix: st.prefix.clone(),
                        delimiter: st.delimiter.clone(),
                        continuation_token: tok,
                        max_keys: st.max_keys,
                    })
                    .await
                    .unwrap();
                objs.extend(page.objects.into_iter().map(|o| o.path));
                pfxs.extend(page.common_prefixes);
                if !page.is_truncated {
                    break;
                }
                tok = page.continuation_token;
            }
            assert_eq!(objs, st.expect_objects, "{sc_id}[{step_idx}]");
            assert_eq!(pfxs, st.expect_prefixes, "{sc_id}[{step_idx}]");
            let mut rec = LocalResultLine::base(sc_id, step_idx, &st.op, "ok");
            rec.items = objs;
            rec.prefixes = pfxs;
            rec
        }
        "list_delimited_err" => {
            let delim = require_delimiter_listing(prov).unwrap();
            let err = delim
                .list_delimited(DelimiterListRequest {
                    prefix: st.prefix.clone(),
                    delimiter: st.delimiter.clone(),
                    continuation_token: None,
                    max_keys: st.max_keys,
                })
                .await
                .unwrap_err();
            record_storage_err(sc_id, step_idx, st, &err)
        }
        "list_err" => {
            let err = prov
                .list(ListOptions {
                    prefix: st.prefix.clone(),
                    continuation_token: None,
                    max_keys: st.max_keys,
                })
                .await
                .unwrap_err();
            record_storage_err(sc_id, step_idx, st, &err)
        }
        other => panic!("unknown step op {other}"),
    }
}

fn record_storage_err(
    sc_id: &str,
    step_idx: usize,
    st: &ScenarioStep,
    err: &StorageError,
) -> LocalResultLine {
    let kind = error_kind_str(err).to_string();
    let arg = match err {
        StorageError::InvalidArgument { argument, .. } => Some(argument.clone()),
        _ => None,
    };
    let conflict = match err {
        StorageError::Conflict { kind, .. } => Some(conflict_kind_str(*kind).to_string()),
        _ => None,
    };
    if let Some(ref want) = st.expect_err_kind {
        assert_eq!(&kind, want, "{sc_id}[{step_idx}]");
    }
    if let Some(ref want) = st.expect_err_arg {
        assert_eq!(arg.as_deref(), Some(want.as_str()), "{sc_id}[{step_idx}]");
    }
    if let Some(ref want) = st.expect_conflict_kind {
        assert_eq!(
            conflict.as_deref(),
            Some(want.as_str()),
            "{sc_id}[{step_idx}]"
        );
    }
    let mut rec = LocalResultLine::base(sc_id, step_idx, &st.op, "err");
    rec.err_kind = Some(kind);
    rec.err_arg = arg;
    rec.conflict_kind = conflict;
    rec
}
