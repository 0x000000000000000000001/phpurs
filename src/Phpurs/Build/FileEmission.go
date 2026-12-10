package Phpurs_Build_FileEmission

import (
	"bytes"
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

func MkdirAndWriteIfChanged(dir string, filePath string, contents string) {
	if err := os.MkdirAll(dir, 0o755); err != nil {
		panic(err)
	}
	next := []byte(contents)
	prev, err := os.ReadFile(filePath)
	if err == nil {
		if bytes.Equal(prev, next) {
			return
		}
	} else if !IsMissingFile(err) {
		panic(err)
	}
	if err := os.WriteFile(filePath, next, 0o644); err != nil {
		panic(err)
	}
}
