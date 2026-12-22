"""Validation and statistics for the macOS board measurement."""
import math


def quantile(values, fraction):
    if not values or not 0 <= fraction <= 1 or any(not math.isfinite(x) for x in values):
        raise ValueError("invalid quantile")
    ordered = sorted(values)
    rank = fraction * (len(ordered) - 1)
    lower, upper = math.floor(rank), math.ceil(rank)
    return ordered[lower] + (rank - lower) * (ordered[upper] - ordered[lower])


def latency(start, end, expected, actual):
    if type(start) is not int or type(end) is not int or start < 0 or end <= start:
        raise ValueError("missing or invalid monotonic bounds")
    if not expected or actual != expected:
        raise ValueError(f"wrong endpoint: expected {expected!r}, observed {actual!r}")
    return (end - start) / 1_000_000


def idle(points, cpu_timebase):
    numerator, denominator = cpu_timebase
    if any(type(value) is not int or value <= 0 for value in cpu_timebase):
        raise ValueError("invalid Mach timebase")
    if len(points) < 2:
        raise ValueError("missing idle samples")
    for i, point in enumerate(points):
        if len(point) != 3 or any(type(n) is not int or n < 0 for n in point) or point[2] == 0:
            raise ValueError("invalid process reading")
        if i and (point[0] <= points[i - 1][0] or point[1] < points[i - 1][1]):
            raise ValueError("process counters went backwards")
    elapsed = points[-1][0] - points[0][0]
    cpu_ns = (points[-1][1] - points[0][1]) * numerator / denominator
    return {
        "cpu_pct": 100 * cpu_ns / elapsed,
        "rss_median_bytes": quantile([p[2] for p in points], .5),
        "rss_peak_bytes": max(p[2] for p in points),
        "seconds": elapsed / 1e9,
    }


def compare(left, right):
    if left != right:
        raise ValueError(f"incomparable protocol metadata: {left!r} vs {right!r}")
