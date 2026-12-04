// SPDX-License-Identifier: MIT OR Apache-2.0

//! Language-neutral S3 provider conformance vector grading (`conformance/s3/v1/scenarios.json`).

use std::{
    collections::BTreeMap,
    fs,
    io::Cursor,
    path::PathBuf,
    sync::{
        atomic::{AtomicUsize, Ordering},
        Arc,
    },
    time::{Duration, Instant},
};

use serde::{Deserialize, Serialize};
use storageprims_core::{
    AdmittedPutProvider, Cancellation, CommitKnowledge, ConflictKind, CredentialSource, Evidence,
    ExtensionErrorKind, GuardedReadProvider, OperationControl, ProviderConfig, ProviderKind,
    PutOptions, PutPrecondition, ReadEnforcement, ReadRequest, ReadResponseProvider,
    SourceSelector, StorageError, StorageUri, TargetConfig, WriteMode,
};
use storageprims_s3::S3Provider;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
};

#[derive(Deserialize)]
struct S3ConformanceDoc {
    config_cases: Vec<ConfigCase>,
    admission_cases: Vec<AdmissionCase>,
    http_put_cases: Vec<HttpPutCase>,
    http_read_cases: Vec<HttpReadCase>,
}

#[derive(Deserialize)]
struct ConfigCase {
    id: String,
    #[serde(default)]
    uri: String,
    config: ProviderConfig,
    ok: bool,
    #[serde(default)]
    expect_bucket: String,
    #[serde(default)]
    expect_root_prefix: String,
    #[serde(default)]
    expect_err_kind: String,
    #[serde(default)]
    expect_err_arg: String,
}

#[derive(Deserialize)]
struct AdmissionCase {
    id: String,
    key: String,
    options: PutOptions,
    ok: bool,
    #[serde(default)]
    expect_ext_kind: String,
}

#[derive(Deserialize)]
struct HttpPutCase {
    id: String,
    key: String,
    content_length: u64,
    body_utf8: String,
    precondition: PutPrecondition,
    http_status: u16,
    #[serde(default)]
    etag: String,
    #[serde(default)]
    xml_code: String,
    ok: bool,
    expect_attempts: usize,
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
struct HttpReadCase {
    id: String,
    key: String,
    #[serde(default)]
    guarded_validator: String,
    http_status: u16,
    #[serde(default)]
    etag: String,
    #[serde(default)]
    version_id: String,
    #[serde(default)]
    content_type: String,
    #[serde(default)]
    meta_owner: String,
    #[serde(default)]
    missing_meta: String,
    #[serde(default)]
    delete_marker: String,
    #[serde(default)]
    xml_code: String,
    #[serde(default)]
    body_utf8: String,
    ok: bool,
    #[serde(default)]
    expect_enforcement: String,
    #[serde(default)]
    expect_user_meta_available: bool,
    #[serde(default)]
    expect_cause_kind: String,
    #[serde(default)]
    expect_conflict_kind: String,
}

#[derive(Serialize)]
struct S3CfgOut {
    id: String,
    kind: &'static str,
    ok: bool,
    bucket: Option<String>,
    root_prefix: Option<String>,
    err_kind: Option<&'static str>,
    err_arg: Option<String>,
}

#[derive(Serialize)]
struct S3AdmitOut {
    id: String,
    kind: &'static str,
    ok: bool,
    ext_kind: Option<&'static str>,
}

#[derive(Serialize)]
struct S3PutOut {
    id: String,
    kind: &'static str,
    ok: bool,
    attempts: usize,
    commit: Option<&'static str>,
    ext_kind: Option<&'static str>,
    cause_kind: Option<&'static str>,
    conflict_kind: Option<&'static str>,
}

#[derive(Serialize)]
struct S3ReadOut {
    id: String,
    kind: &'static str,
    ok: bool,
    enforcement: Option<&'static str>,
    user_meta_available: Option<bool>,
    cause_kind: Option<&'static str>,
    conflict_kind: Option<&'static str>,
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

fn commit_str(c: CommitKnowledge) -> &'static str {
    match c {
        CommitKnowledge::NotStarted => "not_started",
        CommitKnowledge::NotCommitted => "not_committed",
        CommitKnowledge::Committed => "committed",
        CommitKnowledge::Unknown => "unknown",
        _ => "unknown",
    }
}

fn enforcement_str(e: ReadEnforcement) -> &'static str {
    match e {
        ReadEnforcement::Unguarded => "unguarded",
        ReadEnforcement::NativeVersion => "native_version",
        ReadEnforcement::ValidatorMatch => "validator_match",
        _ => "unguarded",
    }
}

async fn make_vec_provider(endpoint: String, root_prefix: Option<String>) -> S3Provider {
    let mut creds = BTreeMap::new();
    creds.insert(
        "AWS_ACCESS_KEY_ID".to_string(),
        "AKIAIOSFODNN7EXAMPLE".to_string(),
    );
    creds.insert(
        "AWS_SECRET_ACCESS_KEY".to_string(),
        "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY".to_string(),
    );
    S3Provider::from_config(ProviderConfig {
        provider: ProviderKind::S3,
        target: TargetConfig {
            container: Some("vec-bucket".to_string()),
            root_prefix,
            region: Some("us-east-1".to_string()),
            endpoint: Some(endpoint),
            force_path_style: Some(true),
            ..TargetConfig::default()
        },
        credentials: CredentialSource::InlineStatic { values: creds },
    })
    .await
    .expect("vec provider")
}

#[tokio::test]
async fn s3_conformance_vectors() {
    let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    let vec_path = manifest_dir
        .join("..")
        .join("..")
        .join("conformance")
        .join("s3")
        .join("v1")
        .join("scenarios.json");
    let raw = fs::read_to_string(&vec_path).expect("read s3 scenarios.json");
    let doc: S3ConformanceDoc = serde_json::from_str(&raw).expect("parse s3 scenarios.json");

    let mut lines: Vec<String> = Vec::new();

    for tc in &doc.config_cases {
        let res = if !tc.uri.is_empty() {
            let uri = StorageUri::parse(&tc.uri).expect("parse uri");
            S3Provider::from_uri(&uri, tc.config.clone()).await
        } else {
            S3Provider::from_config(tc.config.clone()).await
        };
        let rec = match res {
            Ok(p) => S3CfgOut {
                id: tc.id.clone(),
                kind: "config",
                ok: true,
                bucket: Some(p.bucket().to_string()),
                root_prefix: p.root_prefix().map(ToString::to_string),
                err_kind: None,
                err_arg: None,
            },
            Err(e) => {
                let arg = match &e {
                    StorageError::InvalidArgument { argument, .. } => Some(argument.clone()),
                    _ => None,
                };
                S3CfgOut {
                    id: tc.id.clone(),
                    kind: "config",
                    ok: false,
                    bucket: None,
                    root_prefix: None,
                    err_kind: Some(err_kind_str(&e)),
                    err_arg: arg,
                }
            }
        };
        assert_eq!(rec.ok, tc.ok, "case {}", tc.id);
        if tc.ok {
            assert_eq!(
                rec.bucket.as_deref(),
                Some(tc.expect_bucket.as_str()),
                "case {}",
                tc.id
            );
            assert_eq!(
                rec.root_prefix.as_deref().unwrap_or(""),
                tc.expect_root_prefix.as_str(),
                "case {}",
                tc.id
            );
        } else {
            assert_eq!(
                rec.err_kind,
                Some(tc.expect_err_kind.as_str()),
                "case {}",
                tc.id
            );
            assert_eq!(
                rec.err_arg.as_deref(),
                Some(tc.expect_err_arg.as_str()),
                "case {}",
                tc.id
            );
        }
        lines.push(serde_json::to_string(&rec).unwrap());
    }

    let base_prov = make_vec_provider("http://127.0.0.1:9".to_string(), None).await;
    for tc in &doc.admission_cases {
        let res = base_prov.admit_put(&tc.key, tc.options.clone(), WriteMode::SinglePart);
        let rec = match res {
            Ok(_) => S3AdmitOut {
                id: tc.id.clone(),
                kind: "admission",
                ok: true,
                ext_kind: None,
            },
            Err(e) => S3AdmitOut {
                id: tc.id.clone(),
                kind: "admission",
                ok: false,
                ext_kind: Some(ext_kind_str(e.kind())),
            },
        };
        assert_eq!(rec.ok, tc.ok, "case {}", tc.id);
        if !tc.ok {
            assert_eq!(
                rec.ext_kind,
                Some(tc.expect_ext_kind.as_str()),
                "case {}",
                tc.id
            );
        }
        lines.push(serde_json::to_string(&rec).unwrap());
    }

    for tc in &doc.http_put_cases {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let attempts = Arc::new(AtomicUsize::new(0));
        let attempts_srv = attempts.clone();
        let status = tc.http_status;
        let etag = tc.etag.clone();
        let xml_code = tc.xml_code.clone();

        let srv = tokio::spawn(async move {
            if let Ok(Ok((mut sock, _))) =
                tokio::time::timeout(Duration::from_millis(200), listener.accept()).await
            {
                attempts_srv.fetch_add(1, Ordering::SeqCst);
                let mut buf = [0_u8; 4096];
                let _ = sock.read(&mut buf).await;
                let body = if !xml_code.is_empty() {
                    format!(
                        "<?xml version=\"1.0\" encoding=\"UTF-8\"?><Error><Code>{xml_code}</Code></Error>"
                    )
                } else {
                    String::new()
                };
                let mut resp = format!("HTTP/1.1 {status} Status\r\n");
                if !etag.is_empty() {
                    resp.push_str(&format!("ETag: {etag}\r\n"));
                }
                if !xml_code.is_empty() {
                    resp.push_str("Content-Type: application/xml\r\n");
                }
                resp.push_str(&format!(
                    "Content-Length: {}\r\nConnection: close\r\n\r\n{}",
                    body.len(),
                    body
                ));
                let _ = sock.write_all(resp.as_bytes()).await;
            }
        });

        let prov = make_vec_provider(format!("http://{addr}"), Some("vec-root".to_string())).await;
        let prep = prov
            .admit_put(
                &tc.key,
                PutOptions {
                    content_length: Some(tc.content_length),
                    precondition: tc.precondition.clone(),
                    ..PutOptions::default()
                },
                WriteMode::SinglePart,
            )
            .expect("admit_put");
        let ctrl =
            OperationControl::new(Instant::now() + Duration::from_secs(5), Cancellation::new());
        let res = prep
            .execute(
                Box::new(Cursor::new(tc.body_utf8.clone().into_bytes())),
                ctrl,
            )
            .await;
        let _ = srv.await;

        let rec = match res {
            Ok(_) => S3PutOut {
                id: tc.id.clone(),
                kind: "http_put",
                ok: true,
                attempts: attempts.load(Ordering::SeqCst),
                commit: None,
                ext_kind: None,
                cause_kind: None,
                conflict_kind: None,
            },
            Err(pf) => {
                let cm = commit_str(pf.commit());
                let ek = ext_kind_str(pf.error().kind());
                let mut ck_opt = None;
                let mut cf_opt = None;
                if let Some(se) = pf.error().cause() {
                    ck_opt = Some(err_kind_str(se));
                    if let StorageError::Conflict { kind, .. } = se {
                        cf_opt = Some(conflict_kind_str(kind));
                    }
                }
                S3PutOut {
                    id: tc.id.clone(),
                    kind: "http_put",
                    ok: false,
                    attempts: attempts.load(Ordering::SeqCst),
                    commit: Some(cm),
                    ext_kind: Some(ek),
                    cause_kind: ck_opt,
                    conflict_kind: cf_opt,
                }
            }
        };
        assert_eq!(rec.ok, tc.ok, "case {}", tc.id);
        assert_eq!(rec.attempts, tc.expect_attempts, "case {}", tc.id);
        if !tc.ok {
            assert_eq!(
                rec.commit,
                Some(tc.expect_commit.as_str()),
                "case {}",
                tc.id
            );
            assert_eq!(
                rec.ext_kind,
                Some(tc.expect_ext_kind.as_str()),
                "case {}",
                tc.id
            );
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

    for tc in &doc.http_read_cases {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let status = tc.http_status;
        let etag = tc.etag.clone();
        let vid = tc.version_id.clone();
        let ct = tc.content_type.clone();
        let owner = tc.meta_owner.clone();
        let mm = tc.missing_meta.clone();
        let dm = tc.delete_marker.clone();
        let xml_code = tc.xml_code.clone();
        let body_utf8 = tc.body_utf8.clone();

        let srv = tokio::spawn(async move {
            if let Ok(Ok((mut sock, _))) =
                tokio::time::timeout(Duration::from_millis(200), listener.accept()).await
            {
                let mut buf = [0_u8; 4096];
                let _ = sock.read(&mut buf).await;
                let payload = if !xml_code.is_empty() {
                    format!(
                        "<?xml version=\"1.0\" encoding=\"UTF-8\"?><Error><Code>{xml_code}</Code></Error>"
                    )
                } else {
                    body_utf8
                };
                let mut resp = format!("HTTP/1.1 {status} Status\r\n");
                if !etag.is_empty() {
                    resp.push_str(&format!("ETag: {etag}\r\n"));
                }
                if !vid.is_empty() {
                    resp.push_str(&format!("x-amz-version-id: {vid}\r\n"));
                }
                if !xml_code.is_empty() {
                    resp.push_str("Content-Type: application/xml\r\n");
                } else if !ct.is_empty() {
                    resp.push_str(&format!("Content-Type: {ct}\r\n"));
                }
                if !owner.is_empty() {
                    resp.push_str(&format!("x-amz-meta-owner: {owner}\r\n"));
                }
                if !mm.is_empty() {
                    resp.push_str(&format!("x-amz-missing-meta: {mm}\r\n"));
                }
                if !dm.is_empty() {
                    resp.push_str(&format!("x-amz-delete-marker: {dm}\r\n"));
                }
                resp.push_str(&format!(
                    "Content-Length: {}\r\nConnection: close\r\n\r\n{}",
                    payload.len(),
                    payload
                ));
                let _ = sock.write_all(resp.as_bytes()).await;
            }
        });

        let prov = make_vec_provider(format!("http://{addr}"), Some("vec-root".to_string())).await;
        let req = if !tc.guarded_validator.is_empty() {
            let sel = prov
                .bind_guarded_read(
                    &tc.key,
                    SourceSelector::ValidatorMatch {
                        token: tc.guarded_validator.clone(),
                    },
                )
                .unwrap();
            ReadRequest::Guarded(sel)
        } else {
            ReadRequest::Current(tc.key.clone())
        };
        let ctrl =
            OperationControl::new(Instant::now() + Duration::from_secs(5), Cancellation::new());
        let res = prov.read_response(req, ctrl).await;

        let rec = match res {
            Ok(rr) => {
                let (mut rdr, _rcpt, enf, meta) = rr.into_parts();
                let mut tmp = Vec::new();
                let _ = rdr.read_to_end(&mut tmp).await;
                S3ReadOut {
                    id: tc.id.clone(),
                    kind: "http_read",
                    ok: true,
                    enforcement: Some(enforcement_str(enf)),
                    user_meta_available: Some(matches!(
                        meta.user_metadata(),
                        Evidence::Available(_)
                    )),
                    cause_kind: None,
                    conflict_kind: None,
                }
            }
            Err(ext_err) => {
                let mut ck_opt = None;
                let mut cf_opt = None;
                if let Some(se) = ext_err.cause() {
                    ck_opt = Some(err_kind_str(se));
                    if let StorageError::Conflict { kind, .. } = se {
                        cf_opt = Some(conflict_kind_str(kind));
                    }
                }
                S3ReadOut {
                    id: tc.id.clone(),
                    kind: "http_read",
                    ok: false,
                    enforcement: None,
                    user_meta_available: None,
                    cause_kind: ck_opt,
                    conflict_kind: cf_opt,
                }
            }
        };
        let _ = srv.await;
        assert_eq!(rec.ok, tc.ok, "case {}", tc.id);
        if tc.ok {
            assert_eq!(
                rec.enforcement,
                Some(tc.expect_enforcement.as_str()),
                "case {}",
                tc.id
            );
            assert_eq!(
                rec.user_meta_available,
                Some(tc.expect_user_meta_available),
                "case {}",
                tc.id
            );
        } else {
            assert_eq!(
                rec.cause_kind,
                Some(tc.expect_cause_kind.as_str()),
                "case {}",
                tc.id
            );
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

    if let Ok(out_path) = std::env::var("STORAGEPRIMS_CONFORMANCE_OUT") {
        if !out_path.is_empty() {
            let mut body = lines.join("\n");
            body.push('\n');
            fs::write(out_path, body).expect("write conformance jsonl");
        }
    }
}
