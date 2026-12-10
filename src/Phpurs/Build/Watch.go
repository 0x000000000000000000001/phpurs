package Phpurs_Build_Watch

import (
	"context"
	"os"
	"os/signal"
	"syscall"
	"time"
)

func WaitForSourceChangeImpl(ctx context.Context, paths []string, pollMs int64) (bool, error) {
	if pollMs < 50 {
		pollMs = 50
	}
	type stamp struct {
		exists bool
		mtime  int64
		size   int64
	}
	stampOf := func(p string) stamp {
		if info, err := os.Stat(p); err == nil {
			return stamp{exists: true, mtime: info.ModTime().UnixNano(), size: info.Size()}
		}
		return stamp{}
	}
	base := make([]stamp, len(paths))
	for i, p := range paths {
		base[i] = stampOf(p)
	}
	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	defer signal.Stop(sigCh)
	ticker := time.NewTicker(time.Duration(pollMs) * time.Millisecond)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return false, ctx.Err()
		case <-sigCh:
			return false, nil
		case <-ticker.C:
			for i, p := range paths {
				if stampOf(p) != base[i] {
					return true, nil
				}
			}
		}
	}
}
