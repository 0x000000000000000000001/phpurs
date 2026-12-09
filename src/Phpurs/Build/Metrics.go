package Phpurs_Build_Metrics

import "time"

var phpursMetricsStart = time.Now()

func Now() float64 {
	return float64(time.Since(phpursMetricsStart).Nanoseconds()) / 1e6
}
