// SPDX-License-Identifier: MIT OR Apache-2.0

// Command localdiff runs the Go local provider over an existing directory
// passed as argv[1] and prints canonical JSONL records matching Rust's
// local_diff_driver example byte for byte.
package main

import (
	"bytes"
	"context"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"time"

	"github.com/3leaps/storageprims/local"
	"github.com/3leaps/storageprims/storage"
)

type objEntry struct {
	Path         string  `json:"path"`
	Size         uint64  `json:"size"`
	LastModified *string `json:"last_modified"`
}

type flatPageRecord struct {
	Objects     []objEntry `json:"objects"`
	IsTruncated bool       `json:"is_truncated"`
}

type delimPageRecord struct {
	Objects        []objEntry `json:"objects"`
	CommonPrefixes []string   `json:"common_prefixes"`
	IsTruncated    bool       `json:"is_truncated"`
}

type flatRecord struct {
	Op      string           `json:"op"`
	Prefix  string           `json:"prefix"`
	MaxKeys uint32           `json:"max_keys"`
	Pages   []flatPageRecord `json:"pages"`
}

type delimRecord struct {
	Op      string            `json:"op"`
	Prefix  string            `json:"prefix"`
	MaxKeys uint32            `json:"max_keys"`
	Pages   []delimPageRecord `json:"pages"`
}

type inspectRecord struct {
	Op          string  `json:"op"`
	Key         string  `json:"key"`
	HeadSize    uint64  `json:"head_size"`
	HeadMtime   *string `json:"head_mtime"`
	ReceiptSize *uint64 `json:"receipt_size"`
	BodyHex     string  `json:"body_hex"`
}

func emit(v any) {
	b, err := json.Marshal(v)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	fmt.Println(string(b))
}

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: localdiff <dir>")
		os.Exit(2)
	}
	ctx := context.Background()
	prov, err := local.New(os.Args[1])
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	defer func() { _ = prov.Close() }()

	prefixes := []string{"", "a", "a/", "a/b", "Reports/", "reports/", "missing"}
	var sampleKeys []string

	for _, prefix := range prefixes {
		for _, maxKeys := range []uint32{1, 2, 3, 1000} {
			pages := make([]flatPageRecord, 0)
			var tok *string
			var optPfx *string
			if prefix != "" {
				p := prefix
				optPfx = &p
			}
			for {
				k := maxKeys
				res, err := prov.List(ctx, storage.ListOptions{
					Prefix:            optPfx,
					ContinuationToken: tok,
					MaxKeys:           &k,
				})
				if err != nil {
					fmt.Fprintln(os.Stderr, err)
					os.Exit(1)
				}
				if prefix == "" && maxKeys == 1000 && len(sampleKeys) == 0 {
					for i := 0; i < len(res.Objects) && i < 5; i++ {
						sampleKeys = append(sampleKeys, res.Objects[i].Path)
					}
				}
				objs := make([]objEntry, 0, len(res.Objects))
				for _, o := range res.Objects {
					objs = append(objs, objEntry{
						Path:         o.Path,
						Size:         o.Size,
						LastModified: o.LastModified,
					})
				}
				pages = append(pages, flatPageRecord{
					Objects:     objs,
					IsTruncated: res.IsTruncated,
				})
				if !res.IsTruncated {
					break
				}
				tok = res.ContinuationToken
			}
			emit(flatRecord{
				Op:      "flat",
				Prefix:  prefix,
				MaxKeys: maxKeys,
				Pages:   pages,
			})
		}
	}

	for _, prefix := range []string{"", "a/", "Reports/", "reports/"} {
		for _, maxKeys := range []uint32{1, 2, 1000} {
			pages := make([]delimPageRecord, 0)
			var tok *string
			var optPfx *string
			if prefix != "" {
				p := prefix
				optPfx = &p
			}
			for {
				k := maxKeys
				res, err := prov.ListDelimited(ctx, storage.DelimiterListRequest{
					Prefix:            optPfx,
					Delimiter:         "/",
					ContinuationToken: tok,
					MaxKeys:           &k,
				})
				if err != nil {
					fmt.Fprintln(os.Stderr, err)
					os.Exit(1)
				}
				objs := make([]objEntry, 0, len(res.Objects))
				for _, o := range res.Objects {
					objs = append(objs, objEntry{
						Path:         o.Path,
						Size:         o.Size,
						LastModified: o.LastModified,
					})
				}
				pfxs := res.CommonPrefixes
				if pfxs == nil {
					pfxs = []string{}
				}
				pages = append(pages, delimPageRecord{
					Objects:        objs,
					CommonPrefixes: pfxs,
					IsTruncated:    res.IsTruncated,
				})
				if !res.IsTruncated {
					break
				}
				tok = res.ContinuationToken
			}
			emit(delimRecord{
				Op:      "delim",
				Prefix:  prefix,
				MaxKeys: maxKeys,
				Pages:   pages,
			})
		}
	}

	for _, key := range sampleKeys {
		meta, err := prov.Head(ctx, key)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		rc, err := prov.Get(ctx, key)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		getBytes, err := io.ReadAll(rc)
		_ = rc.Close()
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}

		ctrl := storage.NewOperationControl(time.Now().Add(5*time.Second), storage.NewCancellation())
		resp, extErr := prov.ReadResponse(storage.ReadCurrent(key), ctrl)
		if extErr != nil {
			fmt.Fprintln(os.Stderr, extErr)
			os.Exit(1)
		}
		rrc, receipt, _, _ := resp.IntoParts()
		rBytes, err := io.ReadAll(rrc)
		_ = rrc.Close()
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		if !bytes.Equal(getBytes, rBytes) {
			fmt.Fprintln(os.Stderr, "get vs read_response byte mismatch")
			os.Exit(1)
		}

		emit(inspectRecord{
			Op:          "inspect",
			Key:         key,
			HeadSize:    meta.Size,
			HeadMtime:   meta.LastModified,
			ReceiptSize: receipt.TotalSize,
			BodyHex:     hex.EncodeToString(getBytes),
		})
	}
}
