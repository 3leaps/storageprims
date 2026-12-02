// SPDX-License-Identifier: MIT OR Apache-2.0

//! Language-neutral core conformance vector grading (`conformance/core/v1/`).

use std::{fs, path::PathBuf};

use serde::{de::DeserializeOwned, Deserialize, Serialize};
use storageprims_core::{
    sanitize_endpoint, ProviderConfig, PutOptions, PutPrecondition, SourceSelector, StorageError,
    StorageUri,
};

#[derive(Deserialize)]
struct CoreConformanceDoc {
    parse_uri: Vec<ParseUriCase>,
    sanitize_endpoint: Vec<SanitizeEndpointCase>,
    validate_selector: Vec<ValidateSelectorCase>,
}

#[derive(Deserialize)]
struct WireAndConfigDoc {
    provider_config: Vec<JsonWireCase>,
    put_options: Vec<JsonWireCase>,
    put_precondition: Vec<JsonWireCase>,
}

#[derive(Deserialize)]
struct JsonWireCase {
    id: String,
    raw_json: String,
    ok: bool,
    canonical_json: Option<String>,
}

#[derive(Deserialize)]
struct ParseUriCase {
    id: String,
    input: String,
    ok: Option<ParseUriExpectedOk>,
    err: Option<ParseUriExpectedErr>,
}

#[derive(Deserialize, Debug)]
struct ParseUriExpectedOk {
    provider: String,
    authority: Option<String>,
    container: Option<String>,
    path: String,
}

#[derive(Deserialize, Debug)]
struct ParseUriExpectedErr {
    kind: String,
    code: String,
}

#[derive(Deserialize)]
struct SanitizeEndpointCase {
    id: String,
    input: String,
    expected: String,
}

#[derive(Deserialize)]
struct ValidateSelectorCase {
    id: String,
    kind: String,
    token: String,
    ok: bool,
    #[serde(default)]
    argument: String,
}

#[derive(Serialize)]
struct CoreResultLine {
    id: String,
    status: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    provider: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    authority: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    container: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    path: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    sanitized: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    err_kind: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    err_code: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    err_arg: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    canonical_json: Option<String>,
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

fn error_code_str(err: &StorageError) -> String {
    serde_json::to_value(err.code())
        .unwrap()
        .as_str()
        .unwrap()
        .to_string()
}

fn conformance_dir() -> PathBuf {
    std::env::var_os("STORAGEPRIMS_CONFORMANCE_DIR").map_or_else(
        || PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../conformance"),
        PathBuf::from,
    )
}

#[test]
fn core_conformance_vectors() {
    let dir = conformance_dir();
    let repo_marker = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../.fulmen/repo.yaml");
    if !dir.exists()
        && !repo_marker.exists()
        && std::env::var_os("STORAGEPRIMS_CONFORMANCE_OUT").is_none()
    {
        return;
    }

    let vec_path = dir.join("core/v1/uri-and-selectors.json");
    let raw = fs::read_to_string(&vec_path)
        .unwrap_or_else(|e| panic!("failed to read {}: {e}", vec_path.display()));
    let doc: CoreConformanceDoc = serde_json::from_str(&raw).unwrap();

    let mut lines = Vec::new();

    for tc in doc.parse_uri {
        match StorageUri::parse(&tc.input) {
            Ok(parsed) => {
                let prov = parsed.provider.to_string();
                lines.push(
                    serde_json::to_string(&CoreResultLine {
                        id: tc.id.clone(),
                        status: "ok",
                        provider: Some(prov.clone()),
                        authority: parsed.authority.clone(),
                        container: parsed.container.clone(),
                        path: Some(parsed.path.clone()),
                        sanitized: None,
                        err_kind: None,
                        err_code: None,
                        err_arg: None,
                        canonical_json: None,
                    })
                    .unwrap(),
                );
                let expected = tc
                    .ok
                    .unwrap_or_else(|| panic!("{}: expected error, got {parsed:?}", tc.id));
                assert_eq!(prov, expected.provider, "{}", tc.id);
                assert_eq!(parsed.authority, expected.authority, "{}", tc.id);
                assert_eq!(parsed.container, expected.container, "{}", tc.id);
                assert_eq!(parsed.path, expected.path, "{}", tc.id);
            }
            Err(err) => {
                let kind = error_kind_str(&err).to_string();
                let code = error_code_str(&err);
                lines.push(
                    serde_json::to_string(&CoreResultLine {
                        id: tc.id.clone(),
                        status: "err",
                        provider: None,
                        authority: None,
                        container: None,
                        path: None,
                        sanitized: None,
                        err_kind: Some(kind.clone()),
                        err_code: Some(code.clone()),
                        err_arg: None,
                        canonical_json: None,
                    })
                    .unwrap(),
                );
                let expected = tc
                    .err
                    .unwrap_or_else(|| panic!("{}: unexpected error {err}", tc.id));
                assert_eq!(kind, expected.kind, "{}", tc.id);
                assert_eq!(code, expected.code, "{}", tc.id);
            }
        }
    }

    for tc in doc.sanitize_endpoint {
        let got = sanitize_endpoint(&tc.input);
        lines.push(
            serde_json::to_string(&CoreResultLine {
                id: tc.id.clone(),
                status: "ok",
                provider: None,
                authority: None,
                container: None,
                path: None,
                sanitized: Some(got.clone()),
                err_kind: None,
                err_code: None,
                err_arg: None,
                canonical_json: None,
            })
            .unwrap(),
        );
        assert_eq!(got, tc.expected, "{}", tc.id);
    }

    for tc in doc.validate_selector {
        let selector = match tc.kind.as_str() {
            "native_version" => SourceSelector::NativeVersion {
                token: tc.token.clone(),
            },
            "validator_match" => SourceSelector::ValidatorMatch {
                token: tc.token.clone(),
            },
            other => panic!("{}: unknown selector kind {other}", tc.id),
        };
        match selector.validate() {
            Ok(()) => {
                lines.push(
                    serde_json::to_string(&CoreResultLine {
                        id: tc.id.clone(),
                        status: "ok",
                        provider: None,
                        authority: None,
                        container: None,
                        path: None,
                        sanitized: None,
                        err_kind: None,
                        err_code: None,
                        err_arg: None,
                        canonical_json: None,
                    })
                    .unwrap(),
                );
                assert!(tc.ok, "{}: expected failure", tc.id);
            }
            Err(err) => {
                let kind = error_kind_str(&err).to_string();
                let code = error_code_str(&err);
                let arg = match &err {
                    StorageError::InvalidArgument { argument, .. } => Some(argument.clone()),
                    _ => None,
                };
                lines.push(
                    serde_json::to_string(&CoreResultLine {
                        id: tc.id.clone(),
                        status: "err",
                        provider: None,
                        authority: None,
                        container: None,
                        path: None,
                        sanitized: None,
                        err_kind: Some(kind.clone()),
                        err_code: Some(code),
                        err_arg: arg.clone(),
                        canonical_json: None,
                    })
                    .unwrap(),
                );
                assert!(!tc.ok, "{}: unexpected error {err}", tc.id);
                assert_eq!(kind, "invalid_argument", "{}", tc.id);
                assert_eq!(arg.as_deref(), Some(tc.argument.as_str()), "{}", tc.id);
            }
        }
    }

    let wire_path = dir.join("core/v1/wire-and-config.json");
    let wire_raw = fs::read_to_string(&wire_path)
        .unwrap_or_else(|e| panic!("failed to read {}: {e}", wire_path.display()));
    let wire_doc: WireAndConfigDoc = serde_json::from_str(&wire_raw).unwrap();

    fn grade_wire<T: DeserializeOwned + Serialize + std::fmt::Debug>(
        cases: Vec<JsonWireCase>,
        lines: &mut Vec<String>,
    ) {
        for tc in cases {
            match serde_json::from_str::<T>(&tc.raw_json) {
                Ok(decoded) => {
                    assert!(
                        tc.ok,
                        "{}: expected JSON decode error, got {decoded:?}",
                        tc.id
                    );
                    let encoded = serde_json::to_string(&decoded).unwrap();
                    let norm_val: serde_json::Value = serde_json::from_str(&encoded).unwrap();
                    let canonical = serde_json::to_string(&norm_val).unwrap();
                    if let Some(expected_canon) = &tc.canonical_json {
                        assert_eq!(&canonical, expected_canon, "{}", tc.id);
                    }
                    lines.push(
                        serde_json::to_string(&CoreResultLine {
                            id: tc.id,
                            status: "ok",
                            provider: None,
                            authority: None,
                            container: None,
                            path: None,
                            sanitized: None,
                            err_kind: None,
                            err_code: None,
                            err_arg: None,
                            canonical_json: Some(canonical),
                        })
                        .unwrap(),
                    );
                }
                Err(err) => {
                    assert!(!tc.ok, "{}: unexpected JSON decode error {err}", tc.id);
                    lines.push(
                        serde_json::to_string(&CoreResultLine {
                            id: tc.id,
                            status: "err",
                            provider: None,
                            authority: None,
                            container: None,
                            path: None,
                            sanitized: None,
                            err_kind: None,
                            err_code: None,
                            err_arg: None,
                            canonical_json: None,
                        })
                        .unwrap(),
                    );
                }
            }
        }
    }

    grade_wire::<ProviderConfig>(wire_doc.provider_config, &mut lines);
    grade_wire::<PutOptions>(wire_doc.put_options, &mut lines);
    grade_wire::<PutPrecondition>(wire_doc.put_precondition, &mut lines);

    if let Some(out_path) = std::env::var_os("STORAGEPRIMS_CONFORMANCE_OUT") {
        let mut body = lines.join("\n");
        body.push('\n');
        fs::write(out_path, body).unwrap();
    }
}
