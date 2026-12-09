package Phpurs_Build_FileEmission

import (
	"errors"
	"os"
	"strings"
	"syscall"
)

func IsMissingFile(err error) bool {
	if err == nil {
		return false
	}
	return errors.Is(err, os.ErrNotExist) || errors.Is(err, syscall.ENOENT) || strings.Contains(err.Error(), "no such file or directory")
}
