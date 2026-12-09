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
	snap := func() []stamp {
		out := make([]stamp, len(paths))
		for i, p := range paths {
			if info, err := os.Stat(p); err == nil {
				out[i] = stamp{exists: true, mtime: info.ModTime().UnixNano(), size: info.Size()}
			}
		}
		return out
	}
	base := snap()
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
			cur := snap()
			for i := range cur {
				if cur[i] != base[i] {
					return true, nil
				}
			}
		}
	}
}
