# SystemMetrics

Process list and per-process metrics are adapted from
[MetricMeasurement](https://github.com/DanMianBenMian/MetricMeasurement)
(CocoaTop-style non-jailbroken iOS process monitor).

Files:

- `TraceCapture.h/.m` — captures a short performance trace via the private
  MetricMeasurement framework.
- `ATRCProcessParser.swift` — parses the ATRC kcdata stackshot into processes.
- `ProcessMetricSampler.h/.m` — samples CPU/memory/disk/network metrics for one PID.
- `SystemTelemetry.swift` — Mach host statistics for overall CPU and RAM.
- `FastProcessList.h/.m` — optional fast libproc path; falls back to trace when
  the sandbox returns too few entries.

Used only for local debugging on the device owner's own hardware.
