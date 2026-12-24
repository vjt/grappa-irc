// Durations and sizes. Short units, as on a clock: they stand in narrow places.
export default {
  "duration.ms": "{n}ms",
  "duration.s": "{n}s",
  "duration.m": "{n}m",
  "duration.h": "{n}h",
  "duration.d": "{n}d",
  "duration.mS": "{m}m {s}s",
  "duration.hM": "{h}h {m}m",
  "duration.dH": "{d}d {h}h",
  // As "{h}h {m}m", without the space: for a narrow column.
  "duration.hMTight": "{h}h{m}m",
  // As "{d}d {h}h", without the space: for a narrow column.
  "duration.dHTight": "{d}d{h}h",

  // what something is, or what went wrong, and then its value or its cause
  "format.colon": "{what}: {detail}",

  "formatBytes.kb": "KB",
  "formatBytes.mb": "MB",
  "formatBytes.gb": "GB",
  "formatBytes.tb": "TB",
  "formatBytes.bytes": { one: "{n} byte", other: "{n} bytes" },
} as const;
