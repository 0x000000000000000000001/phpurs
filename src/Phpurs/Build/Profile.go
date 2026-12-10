package Phpurs_Build_Profile

import (
	"bytes"
	"encoding/json"
	"gopurs/output/gopurs_runtime"
	"sync"
	"time"
)

type phpursPhaseMetric struct {
	Calls     int     `json:"calls"`
	Completed int     `json:"completed"`
	Failed    int     `json:"failed"`
	Cancelled int     `json:"cancelled"`
	Ms        float64 `json:"ms"`
	MaxMs     float64 `json:"maxMs"`
}

type phpursModuleRow struct {
	Name   string                        `json:"name"`
	Source any                           `json:"source"`
	Phases map[string]*phpursPhaseMetric `json:"phases"`
}

type Span struct {
	profile *Profile
	label   string
	name    string
	started time.Time
}

type Profile struct {
	mu           sync.Mutex
	started      time.Time
	active       map[*Span]struct{}
	optimization *Span
	phases       map[string]*phpursPhaseMetric
	modules      map[string]*phpursModuleRow
	moduleOrder  []string
}

var phpursProfileLabels = []string{
	"corefn.read", "corefn.decode", "corefn.sort", "ffi", "cache.plan", "cache.load",
	"optimize", "translate", "print", "php.mkdir", "php.write", "cache.store",
	"composer", "cleanup", "diagnostics",
}

var Disabled *Profile = nil

func Enabled(profile *Profile) bool {
	return profile != nil
}

func Create() *Profile {
	phases := make(map[string]*phpursPhaseMetric, len(phpursProfileLabels))
	for _, l := range phpursProfileLabels {
		phases[l] = &phpursPhaseMetric{}
	}
	return &Profile{
		started: time.Now(),
		active:  map[*Span]struct{}{},
		phases:  phases,
		modules: map[string]*phpursModuleRow{},
	}
}

func phpursModuleRowFor(p *Profile, name string) *phpursModuleRow {
	if row, ok := p.modules[name]; ok {
		return row
	}
	row := &phpursModuleRow{
		Name:   name,
		Source: nil,
		Phases: map[string]*phpursPhaseMetric{},
	}
	p.modules[name] = row
	p.moduleOrder = append(p.moduleOrder, name)
	return row
}

func Begin(profile *Profile, label string, name string) *Span {
	if profile == nil {
		return nil
	}
	sp := &Span{profile: profile, label: label, name: name, started: time.Now()}
	profile.mu.Lock()
	profile.active[sp] = struct{}{}
	profile.mu.Unlock()
	return sp
}

func phpursAddMetric(phases map[string]*phpursPhaseMetric, label string, status string, elapsed float64) {
	m, ok := phases[label]
	if !ok {
		m = &phpursPhaseMetric{}
		phases[label] = m
	}
	m.Calls++
	switch status {
	case "completed":
		m.Completed++
	case "failed":
		m.Failed++
	case "cancelled":
		m.Cancelled++
	}
	m.Ms += elapsed
	if elapsed > m.MaxMs {
		m.MaxMs = elapsed
	}
}

func Finish(span *Span, status string) {
	if span == nil {
		return
	}
	elapsed := float64(time.Since(span.started).Nanoseconds()) / 1e6
	p := span.profile
	p.mu.Lock()
	if _, ok := p.active[span]; !ok {
		p.mu.Unlock()
		return
	}
	delete(p.active, span)
	phpursAddMetric(p.phases, span.label, status, elapsed)
	if span.name != "" {
		phpursAddMetric(phpursModuleRowFor(p, span.name).Phases, span.label, status, elapsed)
	}
	p.mu.Unlock()
}

func RecordOptimization(profile *Profile, name string, elapsedMs float64) {
	if profile == nil {
		return
	}
	profile.mu.Lock()
	row := phpursModuleRowFor(profile, name)
	row.Source = "optimized"
	phpursAddMetric(profile.phases, "optimize", "completed", elapsedMs)
	phpursAddMetric(row.Phases, "optimize", "completed", elapsedMs)
	profile.mu.Unlock()
}

func MeasurePure(profile *Profile, label string, name string, action gopurs_runtime.Value) func() gopurs_runtime.Value {
	return func() gopurs_runtime.Value {
		if profile == nil {
			return gopurs_runtime.Apply(action, gopurs_runtime.Value{})
		}
		sp := Begin(profile, label, name)
		completed := false
		defer func() {
			if !completed {
				Finish(sp, "failed")
			}
		}()
		res := gopurs_runtime.Apply(action, gopurs_runtime.Value{})
		completed = true
		Finish(sp, "completed")
		return res
	}
}

func BeginOptimization(profile *Profile, name string) {
	if profile == nil {
		return
	}
	profile.mu.Lock()
	phpursModuleRowFor(profile, name).Source = "optimized"
	profile.mu.Unlock()
	sp := Begin(profile, "optimize", name)
	profile.mu.Lock()
	profile.optimization = sp
	profile.mu.Unlock()
}

func EndOptimization(profile *Profile) {
	if profile == nil {
		return
	}
	profile.mu.Lock()
	sp := profile.optimization
	profile.optimization = nil
	profile.mu.Unlock()
	Finish(sp, "completed")
}

func RestoredModule(profile *Profile, name string) {
	if profile != nil {
		profile.mu.Lock()
		phpursModuleRowFor(profile, name).Source = "cache"
		profile.mu.Unlock()
	}
}

func ReportJson(profile *Profile, status string) string {
	if profile == nil {
		return "{}"
	}
	profile.mu.Lock()
	activeCopy := make([]*Span, 0, len(profile.active))
	for sp := range profile.active {
		activeCopy = append(activeCopy, sp)
	}
	profile.mu.Unlock()
	for _, sp := range activeCopy {
		Finish(sp, status)
	}
	profile.mu.Lock()
	mods := make([]*phpursModuleRow, 0, len(profile.moduleOrder))
	for _, name := range profile.moduleOrder {
		mods = append(mods, profile.modules[name])
	}
	out := map[string]any{
		"version": 1,
		"status":  status,
		"totalMs": float64(time.Since(profile.started).Nanoseconds()) / 1e6,
		"phases":  profile.phases,
		"modules": mods,
	}
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	err := enc.Encode(out)
	profile.mu.Unlock()
	if err != nil {
		panic(err)
	}
	return string(bytes.TrimSuffix(buf.Bytes(), []byte("\n")))
}
