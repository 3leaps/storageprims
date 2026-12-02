// SPDX-License-Identifier: MIT OR Apache-2.0

//! Differential crosscheck driver for `storageprims-local`.
//! Reads an existing directory passed as argv[1] and writes canonical JSONL
//! records for flat listing, slash-delimited listing, head, get, and
//! read_response to stdout.

use std::{
    env,
    time::{Duration, Instant},
};

use serde::Serialize;
use storageprims_core::{
    require_delimiter_listing, Cancellation, DelimiterListRequest, ListOptions, OperationControl,
    ReadRequest, ReadResponseProvider, StorageProvider,
};
use storageprims_local::LocalProvider;
use tokio::io::AsyncReadExt;

#[derive(Serialize)]
struct FlatPageRecord {
    objects: Vec<ObjEntry>,
    is_truncated: bool,
}

#[derive(Serialize)]
struct DelimPageRecord {
    objects: Vec<ObjEntry>,
    common_prefixes: Vec<String>,
    is_truncated: bool,
}

#[derive(Serialize, Clone)]
struct ObjEntry {
    path: String,
    size: u64,
    last_modified: Option<String>,
}

#[derive(Serialize)]
#[serde(tag = "op", rename_all = "snake_case")]
enum DiffRecord {
    Flat {
        prefix: String,
        max_keys: u32,
        pages: Vec<FlatPageRecord>,
    },
    Delim {
        prefix: String,
        max_keys: u32,
        pages: Vec<DelimPageRecord>,
    },
    Inspect {
        key: String,
        head_size: u64,
        head_mtime: Option<String>,
        receipt_size: Option<u64>,
        body_hex: String,
    },
}

fn hex_encode(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        use std::fmt::Write as _;
        let _ = write!(&mut out, "{b:02x}");
    }
    out
}

#[tokio::main(flavor = "current_thread")]
async fn main() {
    let root_arg = env::args().nth(1).expect("usage: local_diff_driver <dir>");
    let prov = LocalProvider::new(&root_arg).expect("open LocalProvider");

    let prefixes = ["", "a", "a/", "a/b", "Reports/", "reports/", "missing"];
    let mut sample_keys: Vec<String> = Vec::new();

    for prefix in prefixes {
        for max_keys in [1_u32, 2, 3, 1000] {
            let mut pages = Vec::new();
            let mut tok = None;
            let opt_pfx = if prefix.is_empty() {
                None
            } else {
                Some(prefix.to_string())
            };
            loop {
                let res = prov
                    .list(ListOptions {
                        prefix: opt_pfx.clone(),
                        continuation_token: tok,
                        max_keys: Some(max_keys),
                    })
                    .await
                    .expect("flat list");
                if prefix.is_empty() && max_keys == 1000 && sample_keys.is_empty() {
                    sample_keys = res.objects.iter().take(5).map(|o| o.path.clone()).collect();
                }
                let objs = res
                    .objects
                    .into_iter()
                    .map(|o| ObjEntry {
                        path: o.path,
                        size: o.size,
                        last_modified: o.last_modified,
                    })
                    .collect();
                pages.push(FlatPageRecord {
                    objects: objs,
                    is_truncated: res.is_truncated,
                });
                if !res.is_truncated {
                    break;
                }
                tok = res.continuation_token;
            }
            println!(
                "{}",
                serde_json::to_string(&DiffRecord::Flat {
                    prefix: prefix.to_string(),
                    max_keys,
                    pages,
                })
                .unwrap()
            );
        }
    }

    let delim = require_delimiter_listing(&prov).unwrap();
    for prefix in ["", "a/", "Reports/", "reports/"] {
        for max_keys in [1_u32, 2, 1000] {
            let mut pages = Vec::new();
            let mut tok = None;
            let opt_pfx = if prefix.is_empty() {
                None
            } else {
                Some(prefix.to_string())
            };
            loop {
                let res = delim
                    .list_delimited(DelimiterListRequest {
                        prefix: opt_pfx.clone(),
                        delimiter: "/".to_string(),
                        continuation_token: tok,
                        max_keys: Some(max_keys),
                    })
                    .await
                    .expect("delim list");
                let objs = res
                    .objects
                    .into_iter()
                    .map(|o| ObjEntry {
                        path: o.path,
                        size: o.size,
                        last_modified: o.last_modified,
                    })
                    .collect();
                pages.push(DelimPageRecord {
                    objects: objs,
                    common_prefixes: res.common_prefixes,
                    is_truncated: res.is_truncated,
                });
                if !res.is_truncated {
                    break;
                }
                tok = res.continuation_token;
            }
            println!(
                "{}",
                serde_json::to_string(&DiffRecord::Delim {
                    prefix: prefix.to_string(),
                    max_keys,
                    pages,
                })
                .unwrap()
            );
        }
    }

    for key in sample_keys {
        let meta = prov.head(&key).await.expect("head");
        let mut get_stream = prov.get(&key).await.expect("get");
        let mut get_bytes = Vec::new();
        get_stream.read_to_end(&mut get_bytes).await.unwrap();

        let ctrl =
            OperationControl::new(Instant::now() + Duration::from_secs(5), Cancellation::new());
        let resp = prov
            .read_response(ReadRequest::Current(key.clone()), ctrl)
            .await
            .expect("read_response");
        let (mut r_stream, receipt, _, _) = resp.into_parts();
        let mut r_bytes = Vec::new();
        r_stream.read_to_end(&mut r_bytes).await.unwrap();
        assert_eq!(get_bytes, r_bytes);

        println!(
            "{}",
            serde_json::to_string(&DiffRecord::Inspect {
                key,
                head_size: meta.size,
                head_mtime: meta.last_modified,
                receipt_size: receipt.total_size,
                body_hex: hex_encode(&get_bytes),
            })
            .unwrap()
        );
    }
}
