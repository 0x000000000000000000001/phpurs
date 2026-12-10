// Handwritten FFI for Phpurs.Frontend.MuHost.Dag; keep in sync with Dag.purs.
package Phpurs_Frontend_MuHost_Dag

import (
	"crypto/sha256"
	"encoding/hex"
	"gopurs/output/gopurs_runtime"
	"runtime"
	"sync"
	"sync/atomic"
)

type MuDagPlan struct {
	DepFlat    []int64
	DepOffsets []int64
	Order      []int64
}

func Sha256Hex(s string) string {
	sum := sha256.Sum256([]byte(s))
	return hex.EncodeToString(sum[:])
}

func ParMap(f gopurs_runtime.Value, xsVal gopurs_runtime.Value) gopurs_runtime.Value {
	n := gopurs_runtime.ArrayLength(xsVal)
	if n == 0 {
		return gopurs_runtime.Array(nil)
	}
	if n == 1 {
		return gopurs_runtime.Array([]gopurs_runtime.Value{
			gopurs_runtime.Apply(f, gopurs_runtime.ArrayAccess(xsVal, 0)),
		})
	}
	workers := runtime.GOMAXPROCS(0)
	if workers > n {
		workers = n
	}
	out := make([]gopurs_runtime.Value, n)
	var next atomic.Int64
	var wg sync.WaitGroup
	wg.Add(workers)
	for w := 0; w < workers; w++ {
		go func() {
			defer wg.Done()
			for {
				i := int(next.Add(1) - 1)
				if i >= n {
					return
				}
				out[i] = gopurs_runtime.Apply(f, gopurs_runtime.ArrayAccess(xsVal, i))
			}
		}()
	}
	wg.Wait()
	return gopurs_runtime.Array(out)
}

func muDagAllocReverseCSR(revCount []int32) ([]int32, []int32, []int32) {
	n := len(revCount)
	revOffs := make([]int32, n+1)
	for i := 0; i < n; i++ {
		revOffs[i+1] = revOffs[i] + revCount[i]
	}
	revFlat := make([]int32, revOffs[n])
	cursor := make([]int32, n)
	copy(cursor, revOffs[:n])
	return revOffs, revFlat, cursor
}

func muDagBuildReverseFrom64(n int, depOffsets []int64, depFlat []int64) ([]int32, []int32, []int32) {
	indegree := make([]int32, n)
	revCount := make([]int32, n)
	for i := 0; i < n; i++ {
		start := int(depOffsets[i])
		end := int(depOffsets[i+1])
		indegree[i] = int32(end - start)
		for k := start; k < end; k++ {
			revCount[depFlat[k]]++
		}
	}
	revOffs, revFlat, cursor := muDagAllocReverseCSR(revCount)
	for i := 0; i < n; i++ {
		start := int(depOffsets[i])
		end := int(depOffsets[i+1])
		for k := start; k < end; k++ {
			d := depFlat[k]
			revFlat[cursor[d]] = int32(i)
			cursor[d]++
		}
	}
	return indegree, revOffs, revFlat
}

func muDagBuildReverseFrom32(n int, localOffs []int32, localDeps []int32, revCount []int32) ([]int32, []int32) {
	revOffs, revFlat, cursor := muDagAllocReverseCSR(revCount)
	for i := 0; i < n; i++ {
		for k := localOffs[i]; k < localOffs[i+1]; k++ {
			d := localDeps[k]
			revFlat[cursor[d]] = int32(i)
			cursor[d]++
		}
	}
	return revOffs, revFlat
}

// muDagHeapPush inserts node into a flat binary heap ordered so better(parent, child) holds.
func muDagHeapPush(heap []int, node int, better func(a, b int) bool) []int {
	heap = append(heap, node)
	i := len(heap) - 1
	for i > 0 {
		p := (i - 1) >> 1
		if !better(heap[i], heap[p]) {
			break
		}
		heap[p], heap[i] = heap[i], heap[p]
		i = p
	}
	return heap
}

// muDagHeapPop removes and returns the top node of a non-empty flat binary heap.
func muDagHeapPop(heap []int, better func(a, b int) bool) (int, []int) {
	top := heap[0]
	last := heap[len(heap)-1]
	heap = heap[:len(heap)-1]
	if len(heap) > 0 {
		heap[0] = last
		i := 0
		sz := len(heap)
		for {
			l := 2*i + 1
			if l >= sz {
				break
			}
			best := l
			r := l + 1
			if r < sz && better(heap[r], heap[l]) {
				best = r
			}
			if !better(heap[best], heap[i]) {
				break
			}
			heap[i], heap[best] = heap[best], heap[i]
			i = best
		}
	}
	return top, heap
}

func muDagComputeCPWeights(n int, revOffsets []int32, revFlat []int32, priorities []int64) []int64 {
	cpHeight := make([]int64, n)
	cpWeight := make([]int64, n)
	for i := n - 1; i >= 0; i-- {
		maxH := int64(0)
		for k := revOffsets[i]; k < revOffsets[i+1]; k++ {
			if h := cpHeight[revFlat[k]]; h > maxH {
				maxH = h
			}
		}
		cpHeight[i] = maxH + 1
		cpWeight[i] = cpHeight[i]*10000000 + priorities[i]
	}
	return cpWeight
}

func RunDag(
	_ int64,
	depOffsets []int64,
	depFlat []int64,
	priorities []int64,
	initEnv gopurs_runtime.Value,
	workerFn gopurs_runtime.Value,
	commitFn gopurs_runtime.Value,
	isErrFn gopurs_runtime.Value,
) gopurs_runtime.Value {
	n := len(priorities)
	if n == 0 {
		return gopurs_runtime.Array(nil)
	}
	indegree, revOffsets, revFlat := muDagBuildReverseFrom64(n, depOffsets, depFlat)
	cpWeight := muDagComputeCPWeights(n, revOffsets, revFlat, priorities)
	higherWeight := func(a, b int) bool { return cpWeight[a] > cpWeight[b] }

	ready := make([]int, 0, n)
	for i := 0; i < n; i++ {
		if indegree[i] == 0 {
			ready = muDagHeapPush(ready, i, higherWeight)
		}
	}
	results := make([]gopurs_runtime.Value, n)
	var mu sync.Mutex
	cond := sync.NewCond(&mu)
	sharedEnv := initEnv
	remaining := n
	hadErr := false
	var firstErr gopurs_runtime.Value

	workers := runtime.GOMAXPROCS(0)
	if workers > n {
		workers = n
	}
	var wg sync.WaitGroup
	wg.Add(workers)
	for w := 0; w < workers; w++ {
		go func() {
			defer wg.Done()
			for {
				mu.Lock()
				for len(ready) == 0 && remaining > 0 && !hadErr {
					cond.Wait()
				}
				if hadErr || remaining == 0 {
					mu.Unlock()
					return
				}
				var node int
				node, ready = muDagHeapPop(ready, higherWeight)
				snap := sharedEnv
				mu.Unlock()

				res := gopurs_runtime.Apply2(workerFn, snap, gopurs_runtime.Int(int64(node)))
				isErr := gopurs_runtime.Apply(isErrFn, res).IntVal != 0

				mu.Lock()
				if isErr {
					if !hadErr {
						hadErr = true
						firstErr = res
					}
					cond.Broadcast()
					mu.Unlock()
					return
				}
				results[node] = res
				sharedEnv = gopurs_runtime.Apply2(commitFn, res, sharedEnv)
				remaining--
				rStart := revOffsets[node]
				rEnd := revOffsets[node+1]
				pushed := 0
				for k := rStart; k < rEnd; k++ {
					dep := int(revFlat[k])
					indegree[dep]--
					if indegree[dep] == 0 {
						ready = muDagHeapPush(ready, dep, higherWeight)
						pushed++
					}
				}
				if remaining == 0 || pushed > 1 {
					cond.Broadcast()
				} else if pushed == 1 {
					cond.Signal()
				}
				mu.Unlock()
			}
		}()
	}
	wg.Wait()
	if hadErr {
		return gopurs_runtime.Array([]gopurs_runtime.Value{firstErr})
	}
	return gopurs_runtime.Array(results)
}

func muDagParseLocalDeps(names []string, depCsvs []string) ([]int32, []int32, []int32, []int32) {
	n := len(names)
	nameToIdx := make(map[string]int, n)
	for i, name := range names {
		nameToIdx[name] = i
	}
	indegree := make([]int32, n)
	revCount := make([]int32, n)
	seen := make([]int32, n)
	localDeps := make([]int32, 0, n*8)
	localOffs := make([]int32, n+1)
	for i := 0; i < n; i++ {
		stamp := int32(i + 1)
		seen[i] = stamp
		csv := depCsvs[i]
		start := 0
		for pos := 0; pos <= len(csv); pos++ {
			if pos == len(csv) || csv[pos] == ',' {
				if pos > start {
					depName := csv[start:pos]
					if dIdx, ok := nameToIdx[depName]; ok && seen[dIdx] != stamp {
						seen[dIdx] = stamp
						localDeps = append(localDeps, int32(dIdx))
						indegree[i]++
						revCount[dIdx]++
					}
				}
				start = pos + 1
			}
		}
		localOffs[i+1] = int32(len(localDeps))
	}
	return indegree, revCount, localOffs, localDeps
}

func BuildDagPlan(names []string, depCsvs []string) MuDagPlan {
	n := len(names)
	if n == 0 {
		return MuDagPlan{Order: []int64{}, DepOffsets: []int64{0}, DepFlat: []int64{}}
	}
	indegree, revCount, localOffs, localDeps := muDagParseLocalDeps(names, depCsvs)
	revOffs, revFlat := muDagBuildReverseFrom32(n, localOffs, localDeps, revCount)
	earlierName := func(a, b int) bool { return names[a] < names[b] }

	ready := make([]int, 0, n)
	for i := 0; i < n; i++ {
		if indegree[i] == 0 {
			ready = muDagHeapPush(ready, i, earlierName)
		}
	}
	order := make([]int64, 0, n)
	posInOrder := make([]int64, n)
	for len(ready) > 0 {
		var u int
		u, ready = muDagHeapPop(ready, earlierName)
		posInOrder[u] = int64(len(order))
		order = append(order, int64(u))
		for k := revOffs[u]; k < revOffs[u+1]; k++ {
			v := int(revFlat[k])
			indegree[v]--
			if indegree[v] == 0 {
				ready = muDagHeapPush(ready, v, earlierName)
			}
		}
	}
	if len(order) < n {
		return MuDagPlan{Order: []int64{-1}, DepOffsets: []int64{0}, DepFlat: []int64{}}
	}
	dagOffs := make([]int64, n+1)
	dagFlat := make([]int64, 0, len(localDeps))
	for newIdx := 0; newIdx < n; newIdx++ {
		origIdx := int(order[newIdx])
		for k := localOffs[origIdx]; k < localOffs[origIdx+1]; k++ {
			dagFlat = append(dagFlat, posInOrder[localDeps[k]])
		}
		dagOffs[newIdx+1] = int64(len(dagFlat))
	}
	return MuDagPlan{Order: order, DepOffsets: dagOffs, DepFlat: dagFlat}
}

func ComputeAncestors(depOffsets []int64, depFlat []int64, seeds []int64) []bool {
	n := len(depOffsets) - 1
	if n <= 0 {
		return []bool{}
	}
	visited := make([]bool, n)
	stack := make([]int, 0, len(seeds)*2+16)
	for _, s := range seeds {
		idx := int(s)
		if idx >= 0 && idx < n && !visited[idx] {
			visited[idx] = true
			stack = append(stack, idx)
		}
	}
	for len(stack) > 0 {
		u := stack[len(stack)-1]
		stack = stack[:len(stack)-1]
		start := int(depOffsets[u])
		end := int(depOffsets[u+1])
		for k := start; k < end; k++ {
			d := int(depFlat[k])
			if d >= 0 && d < n && !visited[d] {
				visited[d] = true
				stack = append(stack, d)
			}
		}
	}
	return visited
}
