package Phpurs_BuildProfile

import (
	"encoding/json"
	"gopurs/output/gopurs_runtime"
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
	"entrypoint", "composer", "cleanup", "diagnostics",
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
	profile.active[sp] = struct{}{}
	return sp
}

func Finish(span *Span, status string) {
	if span == nil {
		return
	}
	if _, ok := span.profile.active[span]; !ok {
		return
	}
	delete(span.profile.active, span)
	elapsed := float64(time.Since(span.started).Nanoseconds()) / 1e6
	add := func(phases map[string]*phpursPhaseMetric) {
		m, ok := phases[span.label]
		if !ok {
			m = &phpursPhaseMetric{}
			phases[span.label] = m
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
	add(span.profile.phases)
	if span.name != "" {
		add(phpursModuleRowFor(span.profile, span.name).Phases)
	}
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
	phpursModuleRowFor(profile, name).Source = "optimized"
	profile.optimization = Begin(profile, "optimize", name)
}

func EndOptimization(profile *Profile) {
	if profile == nil {
		return
	}
	Finish(profile.optimization, "completed")
	profile.optimization = nil
}

func RestoredModule(profile *Profile, name string) {
	if profile != nil {
		phpursModuleRowFor(profile, name).Source = "cache"
	}
}

func ReportJson(profile *Profile, status string) string {
	if profile == nil {
		return "{}"
	}
	activeCopy := make([]*Span, 0, len(profile.active))
	for sp := range profile.active {
		activeCopy = append(activeCopy, sp)
	}
	for _, sp := range activeCopy {
		Finish(sp, status)
	}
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
	b, _ := json.Marshal(out)
	return string(b)
}
