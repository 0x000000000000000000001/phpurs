package Phpurs_Build_Parallel

import (
	"bytes"
	"errors"
	"gopurs/output/gopurs_runtime"
	"os"
	"runtime"
	"runtime/debug"
	"strconv"
	"sync"
	"sync/atomic"
	"syscall"
)

type poolResult struct {
	val      gopurs_runtime.Value
	panicVal any
}

type JobPool struct {
	sem     chan struct{}
	results chan poolResult
}

type AnyFuture struct {
	done     chan struct{}
	val      gopurs_runtime.Value
	panicVal any
}

type AnyFutureMap struct {
	mu    sync.Mutex
	items map[int64]*AnyFuture
}

func init() {
	// Compiler invocations are short-lived allocation bursts; raising GOGC
	// avoids thrashing GC while a soft memory limit bounds peak RSS on large repos.
	if os.Getenv("GOGC") == "" {
		debug.SetGCPercent(400)
	}
	if os.Getenv("GOMEMLIMIT") == "" {
		debug.SetMemoryLimit(2 << 30)
	}
}

func DefaultJobs() int64 {
	if raw := os.Getenv("PHPURS_JOBS"); raw != "" {
		if n, err := strconv.ParseInt(raw, 10, 64); err == nil && n >= 1 && n <= 32 {
			return n
		}
	}
	n := runtime.GOMAXPROCS(0)
	if n < 1 {
		return 1
	}
	if n > 10 {
		return 10
	}
	return int64(n)
}

func NewJobPool(jobs int64) *JobPool {
	if jobs < 1 {
		jobs = 1
	}
	return &JobPool{
		sem:     make(chan struct{}, jobs),
		results: make(chan poolResult, jobs*4+16),
	}
}

func ForkRaw(pool *JobPool, action gopurs_runtime.Value) {
	pool.sem <- struct{}{}
	go func() {
		defer func() {
			if r := recover(); r != nil {
				pool.results <- poolResult{panicVal: r}
			}
			<-pool.sem
		}()
		gopurs_runtime.Apply(action, gopurs_runtime.Value{})
	}()
}

func CompleteJobImpl(pool *JobPool, val gopurs_runtime.Value) {
	pool.results <- poolResult{val: val}
}

func FailJob(pool *JobPool, msg string) {
	pool.results <- poolResult{panicVal: msg}
}

func AwaitJobImpl(pool *JobPool) func() gopurs_runtime.Value {
	return func() gopurs_runtime.Value {
		res := <-pool.results
		if res.panicVal != nil {
			panic(res.panicVal)
		}
		return res.val
	}
}

func SpawnFutureImpl(pool *JobPool, thunk gopurs_runtime.Value) *AnyFuture {
	fut := &AnyFuture{done: make(chan struct{})}
	go func() {
		pool.sem <- struct{}{}
		defer func() {
			if r := recover(); r != nil {
				fut.panicVal = r
			}
			<-pool.sem
			close(fut.done)
		}()
		eff := gopurs_runtime.Apply(thunk, gopurs_runtime.Value{})
		fut.val = gopurs_runtime.Apply(eff, gopurs_runtime.Value{})
	}()
	return fut
}

func AwaitFutureImpl(fut *AnyFuture) func() gopurs_runtime.Value {
	return func() gopurs_runtime.Value {
		<-fut.done
		if fut.panicVal != nil {
			panic(fut.panicVal)
		}
		return fut.val
	}
}

func NewFutureMapImpl() *AnyFutureMap {
	return &AnyFutureMap{items: make(map[int64]*AnyFuture, 64)}
}

func PutFutureImpl(m *AnyFutureMap, key int64, fut *AnyFuture) {
	m.mu.Lock()
	m.items[key] = fut
	m.mu.Unlock()
}

func TakeOrSpawnFutureImpl(pool *JobPool, m *AnyFutureMap, key int64, thunk gopurs_runtime.Value) *AnyFuture {
	m.mu.Lock()
	fut, ok := m.items[key]
	if ok {
		delete(m.items, key)
	}
	m.mu.Unlock()
	if ok {
		return fut
	}
	return SpawnFutureImpl(pool, thunk)
}

func ParMapEffectImpl(jobs int64, fn gopurs_runtime.Value, xsVal gopurs_runtime.Value) func() gopurs_runtime.Value {
	return func() gopurs_runtime.Value {
		n := gopurs_runtime.ArrayLength(xsVal)
		if n == 0 {
			return gopurs_runtime.Array(nil)
		}
		if n == 1 || jobs <= 1 {
			out := make([]gopurs_runtime.Value, n)
			for i := 0; i < n; i++ {
				eff := gopurs_runtime.Apply(fn, gopurs_runtime.ArrayAccess(xsVal, i))
				out[i] = gopurs_runtime.Apply(eff, gopurs_runtime.Value{})
			}
			return gopurs_runtime.Array(out)
		}
		workers := int(jobs)
		if workers > n {
			workers = n
		}
		out := make([]gopurs_runtime.Value, n)
		var next atomic.Int64
		var panicMu sync.Mutex
		var firstPanic any
		var wg sync.WaitGroup
		wg.Add(workers)
		for w := 0; w < workers; w++ {
			go func() {
				defer wg.Done()
				defer func() {
					if r := recover(); r != nil {
						panicMu.Lock()
						if firstPanic == nil {
							firstPanic = r
						}
						panicMu.Unlock()
					}
				}()
				for {
					i := int(next.Add(1) - 1)
					if i >= n {
						return
					}
					eff := gopurs_runtime.Apply(fn, gopurs_runtime.ArrayAccess(xsVal, i))
					out[i] = gopurs_runtime.Apply(eff, gopurs_runtime.Value{})
				}
			}()
		}
		wg.Wait()
		if firstPanic != nil {
			panic(firstPanic)
		}
		return gopurs_runtime.Array(out)
	}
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
	} else if !errors.Is(err, os.ErrNotExist) && !errors.Is(err, syscall.ENOENT) {
		panic(err)
	}
	if err := os.WriteFile(filePath, next, 0o644); err != nil {
		panic(err)
	}
}
