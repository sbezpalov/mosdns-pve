//go:build !unix

package store

import "os"

func preserveOwnership(_ *os.File, _ os.FileInfo) error { return nil }
