package Phpurs_Build_Inputs

import (
	"errors"
	"os"
	"strconv"
	"strings"
	"syscall"
)

func IsMissingFile(err error) bool {
	if err == nil {
		return false
	}
	return errors.Is(err, os.ErrNotExist) || errors.Is(err, syscall.ENOENT) || strings.Contains(err.Error(), "no such file or directory")
}

func ModuleReadConcurrency() int64 {
	configured := os.Getenv("GOPURS_JOBS")
	if configured == "" {
		return 1
	}
	for i := 0; i < len(configured); i++ {
		if configured[i] < '0' || configured[i] > '9' {
			return 1
		}
	}
	jobs, err := strconv.ParseInt(configured, 10, 64)
	if err != nil || jobs < 1 || jobs > 64 {
		return 1
	}
	return jobs
}
