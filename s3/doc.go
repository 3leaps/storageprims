// SPDX-License-Identifier: MIT OR Apache-2.0

// Package s3 provides the pure-Go (CGO_ENABLED=0) S3 and S3-compatible storage
// provider over github.com/3leaps/storageprims/storage (ADR-0005, DDR-0006,
// DDR-0008, DDR-0010, DDR-0013, SDR-0001).
//
// No github.com/aws/* or smithy-go type is exposed on any exported symbol or
// error Unwrap chain.
package s3
