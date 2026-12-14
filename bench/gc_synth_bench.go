// Синтетический GC-бенчмарк рендер-цикла — ПОРТ gc_synth_bench.cr на Go
// для честного сравнения gogc против рантайма Go (m3, T08-расширение).
//
// Та же методология: RAM_MBPS темпит память мутатора (аллокации кадра,
// обходы, мутации), сборщик работает на реальном железе; STW-паузы —
// И watchdog-goroutine (внешний взгляд, порог 100 мкс), И собственные
// метрики рантайма (MemStats.PauseNs — авторитет для Go STW). GC CPU —
// runtime/metrics (fraction CPU в GC). Кадр: build (ALLOC_MB дерева) →
// walk (touch payload) → mutate (young-подвес в live-лес) → сброс корней.
//
// GOFLAGS: GOGC (рост кучи, дефолт 100), GOMEMLIMIT. Параметры env —
// те же имена, что у кристаллического бенча (RAM_MBPS, ALLOC_MB...).
//
//	go run bench/gc_synth_bench.go
package main

import (
	"encoding/json"
	"fmt"
	"os"
	"runtime"
	"runtime/metrics"
	"sort"
	"sync/atomic"
	"time"
)

func envF(name string, def float64) float64 {
	if v := os.Getenv(name); v != "" {
		var f float64
		fmt.Sscanf(v, "%f", &f)
		return f
	}
	return def
}

func envI(name string, def int) int {
	if v := os.Getenv(name); v != "" {
		var i int
		fmt.Sscanf(v, "%d", &i)
		return i
	}
	return def
}

var (
	mode      = envS("MODE", "frame")
	ramMBps   = envF("RAM_MBPS", 512)
	allocMB   = envF("ALLOC_MB", 1)
	liveMB    = envF("LIVE_MB", 8)
	mutKB     = envF("MUT_KB", 64)
	survive   = envF("SURVIVE", 0.05)
	framesN   = envI("FRAMES", 300)
	warmupN   = envI("WARMUP", 30)
	budgetMs  = envF("BUDGET_MS", 16.6)
	durationS = envF("DURATION_S", 10)
	jsonOut   = os.Getenv("JSON_OUT")
)

func envS(name, def string) string {
	if v := os.Getenv(name); v != "" {
		return v
	}
	return def
}

// --- workload -------------------------------------------------------------

const fanout = 4
const payload = 64

type Node struct {
	p        [payload]uint8
	children []*Node
}

var nodeBytes = 96 // sizeOf(Node) + слайс-хедер; калибруется при старте

// governor: token-бакет по времени, спин+слип (как в кристаллическом бенче)
type governor struct {
	start time.Time
	done  float64
	bps   float64
}

func newGovernor(bps float64) *governor {
	return &governor{start: time.Now(), bps: bps}
}

func (g *governor) advance(bytes int) {
	g.done += float64(bytes)
	target := g.start.Add(time.Duration(g.done / g.bps * float64(time.Second)))
	for {
		left := time.Until(target)
		if left <= 0 {
			return
		}
		if left > 2*time.Millisecond {
			time.Sleep(left - time.Millisecond)
		} else {
			for time.Now().Before(target) {
			}
		}
	}
}

func buildTree(nodes int, gov *governor) *Node {
	root := &Node{}
	queue := []*Node{root}
	chunk := 0
	for made := 1; made < nodes; {
		parent := queue[0]
		queue = queue[1:]
		room := fanout
		if nodes-made < room {
			room = nodes - made
		}
		for k := 0; k < room; k++ {
			c := &Node{}
			parent.children = append(parent.children, c)
			queue = append(queue, c)
			made++
			chunk++
			if gov != nil && chunk >= 64 {
				gov.advance(chunk * nodeBytes)
				chunk = 0
			}
		}
	}
	if gov != nil && chunk > 0 {
		gov.advance(chunk * nodeBytes)
	}
	return root
}

func walkTree(root *Node, gov *governor) uint64 {
	var sum uint64
	stack := []*Node{root}
	chunk := 0
	for len(stack) > 0 {
		n := stack[len(stack)-1]
		stack = stack[:len(stack)-1]
		for _, b := range n.p {
			sum += uint64(b)
		}
		stack = append(stack, n.children...)
		chunk++
		if gov != nil && chunk >= 64 {
			gov.advance(chunk * nodeBytes)
			chunk = 0
		}
	}
	if gov != nil && chunk > 0 {
		gov.advance(chunk * nodeBytes)
	}
	return sum
}

type app struct {
	roots   []*Node
	leaves  []*Node
	mutRing []*Node // young-подвесы, живут ~кадр (как Deque в crystal-бенче)
	mutPar  []*Node // родители подвесов (для detach)
	surv    *Node
	mutCap  int
	csum    uint64
}

func (a *app) init(liveMB, mutKB float64) {
	perRoot := int(liveMB*1024*1024/float64(nodeBytes)) / 16
	for i := 0; i < 16; i++ {
		root := buildTree(perRoot, nil)
		a.collectLeaves(root)
		a.roots = append(a.roots, root)
	}
	a.mutCap = int(mutKB * 1024 / float64(21*nodeBytes))
}

func (a *app) collectLeaves(n *Node) {
	if len(n.children) == 0 {
		a.leaves = append(a.leaves, n)
		return
	}
	for _, c := range n.children {
		a.collectLeaves(c)
	}
}

func (a *app) mutate(gov *governor) {
	if a.mutCap == 0 {
		return
	}
	// эвикция кольца: detach старейшего young-подвеса из родителя
	for len(a.mutRing) >= a.mutCap {
		old := a.mutRing[0]
		par := a.mutPar[0]
		a.mutRing = a.mutRing[1:]
		a.mutPar = a.mutPar[1:]
		for i, c := range par.children {
			if c == old {
				par.children = append(par.children[:i], par.children[i+1:]...)
				break
			}
		}
		break
	}
	for i := 0; i < a.mutCap; i++ {
		parent := a.leaves[i%len(a.leaves)]
		young := buildTree(21, nil)
		parent.children = append(parent.children, young)
		a.mutRing = append(a.mutRing, young)
		a.mutPar = append(a.mutPar, parent)
		if gov != nil {
			gov.advance(21 * nodeBytes)
		}
	}
}

func (a *app) frame(allocMB float64, gov *governor) {
	nodes := int(allocMB * 1024 * 1024 / float64(nodeBytes))
	root := buildTree(nodes, gov)
	a.csum += walkTree(root, gov)
	a.mutate(gov)
	if randFloat() < survive {
		a.surv = root
	} else {
		a.surv = nil
	}
	// Go: root недостижим после возврата — mortality той же формы
}

func randFloat() float64 {
	return float64(ctr.Add(1)%100) / 100.0
}

var ctr atomic.Int64

// --- watchdog --------------------------------------------------------------

type watchdog struct {
	gaps  []float64
	run   atomic.Bool
}

func (w *watchdog) start() {
	w.run.Store(true)
	go func() {
		prev := time.Now()
		for w.run.Load() {
			now := time.Now()
			gap := now.Sub(prev).Seconds() * 1e3
			if gap >= 0.1 { // мс
				w.gaps = append(w.gaps, gap)
			}
			prev = now
		}
	}()
}

func pct(sorted []float64, q float64) float64 {
	if len(sorted) == 0 {
		return 0
	}
	i := int(float64(len(sorted)-1) * q)
	return sorted[i]
}

// --- go metrics ------------------------------------------------------------

func gcCPUSample() float64 {
	m := []metrics.Sample{
		{Name: "/gc/cpu/total:seconds"},
		{Name: "/cpu/total:seconds"},
	}
	metrics.Read(m)
	var gcCPU, totCPU float64
	for _, s := range m {
		if s.Value.Kind() != metrics.KindFloat64 {
			continue
		}
		switch s.Name {
		case "/gc/cpu/total:seconds":
			gcCPU = s.Value.Float64()
		case "/cpu/total:seconds":
			totCPU = s.Value.Float64()
		}
	}
	if totCPU == 0 {
		return 0
	}
	return gcCPU / totCPU
}

func main() {
	nodeBytes = int(payload + 8*fanout + 16)

	a := &app{}
	a.init(liveMB, mutKB)

	// линейка: memcpy
	{
		buf1 := make([]byte, 128*1024*1024)
		buf2 := make([]byte, 128*1024*1024)
		best := time.Duration(1 << 62)
		for i := 0; i < 3; i++ {
			t0 := time.Now()
			copy(buf2, buf1)
			if d := time.Since(t0); d < best {
				best = d
			}
		}
		_ = best
	}

	w := &watchdog{}
	w.start()

	// warmup: heap high-water ДО окна замера
	for i := 0; i < warmupN; i++ {
		a.frame(allocMB, newGovernor(ramMBps*1e6*4))
	}
	runtime.GC()

	gcCPU0 := gcCPUSample()
	var ms0 runtime.MemStats
	runtime.ReadMemStats(&ms0)

	frameTimes := make([]float64, framesN)
	tStart := time.Now()

	iter := 0
	if mode == "load" {
		deadline := tStart.Add(time.Duration(durationS * float64(time.Second)))
		for time.Now().Before(deadline) {
			a.frame(allocMB, newGovernor(ramMBps*1e6))
			iter++
		}
	} else {
		for i := 0; i < framesN; i++ {
			tf := time.Now()
			a.frame(allocMB, newGovernor(ramMBps*1e6))
			frameTimes[i] = time.Since(tf).Seconds() * 1e3
		}
	}
	wallMs := time.Since(tStart).Seconds() * 1e3

	w.run.Store(false)
	time.Sleep(20 * time.Millisecond)

	var ms runtime.MemStats
	runtime.ReadMemStats(&ms)

	// Go-собственные паузы: PauseNs — кольцо последних 256 пауз
	var pauses []float64
	n := int(ms.NumGC - ms0.NumGC)
	if n > 256 {
		n = 256
	}
	for i := 0; i < n; i++ {
		idx := (int(ms.NumGC) - 1 - i) % 256
		if idx < 0 {
			idx += 256
		}
		pauses = append(pauses, float64(ms.PauseNs[idx])/1e6)
	}
	sort.Float64s(pauses)

	sort.Float64s(frameTimes)
	sort.Float64s(w.gaps)

	gcCPU := gcCPUSample() - gcCPU0
	appBytesPerFrame := (allocMB+mutKB/1024)*1024*1024 + allocMB*1024*1024
	floorMs := appBytesPerFrame / (ramMBps * 1e6) * 1e3

	out := map[string]any{
		"gc":     "go",
		"mode":   mode,
		"params": map[string]any{
			"ram_mbps": ramMBps, "alloc_mb": allocMB, "live_mb": liveMB,
			"mut_kb": mutKB, "survive": survive, "frames": framesN,
			"warmup": warmupN, "budget_ms": budgetMs,
			"gogc": os.Getenv("GOGC"), "gomemlimit": os.Getenv("GOMEMLIMIT"),
		},
		"rulers": map[string]any{
			"floor_ms": floorMs,
		},
		"frames_ms": map[string]any{
			"p50":            pct(frameTimes, 0.50),
			"p95":            pct(frameTimes, 0.95),
			"p99":            pct(frameTimes, 0.99),
			"max":            frameTimes[len(frameTimes)-1],
			"over_budget_pct": float64(countOver(frameTimes, budgetMs)) * 100 / float64(len(frameTimes)),
			"tax_p50_ms":     pct(frameTimes, 0.50) - floorMs,
		},
		"pause_ms": map[string]any{ // собственные метрики Go STW
			"count": len(pauses),
			"p50":   pct(pauses, 0.50),
			"p95":   pct(pauses, 0.95),
			"p99":   pct(pauses, 0.99),
			"max":   maxF(pauses),
		},
		"watchdog_ms": map[string]any{ // внешний взгляд (наши правила)
			"count": len(w.gaps),
			"p99":   pct(w.gaps, 0.99),
			"max":   maxF(w.gaps),
		},
		"go": map[string]any{
			"gc_cpu_share": gcCPU,
			"cycles":       ms.NumGC - ms0.NumGC,
		},
		"heap_mb":  float64(ms.HeapAlloc) / 1024 / 1024,
		"hwm_mb":   float64(ms.HeapSys) / 1024 / 1024,
		"wall_ms":  wallMs,
		"csum":     a.csum,
	}
	b, _ := json.Marshal(out)
	if jsonOut != "" {
		os.WriteFile(jsonOut, b, 0644)
	} else {
		fmt.Println(string(b))
	}
	fmt.Fprintf(os.Stderr, "done: wall %.0f ms · heap %.0f MB · go pauses %d (p99 %.3f max %.3f ms) · cycles %d\n",
		wallMs, out["heap_mb"].(float64), len(pauses), pct(pauses, 0.99), maxF(pauses), ms.NumGC-ms0.NumGC)
}

func countOver(xs []float64, budget float64) int {
	c := 0
	for _, x := range xs {
		if x > budget {
			c++
		}
	}
	return c
}

func maxF(xs []float64) float64 {
	if len(xs) == 0 {
		return 0
	}
	return xs[len(xs)-1]
}
