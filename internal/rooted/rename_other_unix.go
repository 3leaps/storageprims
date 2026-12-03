// SPDX-License-Identifier: MIT OR Apache-2.0

//go:build unix && !darwin && !linux && !android

package rooted

import "github.com/3leaps/storageprims/storage"

const unixSupportsCreateOnly = false

func (s *StagedPut) publishCreateOnly(_ string, op storage.StorageOperation) (storage.CommitKnowledge, *storage.StorageError) {
	return storage.CommitNotCommitted, storage.NewProviderUnavailableError(
		storage.ProviderLocal,
		op,
		"atomic create-only rename is unavailable on this unix target",
	)
}
