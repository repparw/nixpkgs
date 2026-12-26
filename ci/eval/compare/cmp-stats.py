import argparse
import json
import math

from dataclasses import asdict, dataclass
from pathlib import Path
from statistics import fmean
from typing import Final


def flatten_data(json_data: dict) -> dict:
    """
    Extracts and flattens metrics from JSON data.
    This is needed because the JSON data can be nested.
    For example, the JSON data entry might look like this:

    "gc":{"cycles":13,"heapSize":5404549120,"totalBytes":9545876464}

    Flattened:

    "gc.cycles": 13
    "gc.heapSize": 5404549120
    ...

    See https://github.com/NixOS/nix/blob/187520ce88c47e2859064704f9320a2d6c97e56e/src/libexpr/eval.cc#L2846
    for the ultimate source of this data.

    Args:
        json_data (dict): JSON data containing metrics.
    Returns:
        dict: Flattened metrics with keys as metric names.
    """
    flat_metrics = {}
    for key, value in json_data.items():
        # This key is duplicated as `time.cpu`; we keep that copy.
        if key == "cpuTime":
            continue

        if isinstance(value, (int, float)):
            flat_metrics[key] = value
        elif isinstance(value, dict):
            for subkey, subvalue in value.items():
                assert isinstance(subvalue, (int, float)), subvalue
                flat_metrics[f"{key}.{subkey}"] = subvalue
        else:
            assert isinstance(value, (float, int, dict)), (
                f"Value `{value}` has unexpected type"
            )

    return flat_metrics


def load_all_metrics(path: Path) -> dict:
    """
    Loads all stats JSON files in the specified file or directory and extracts metrics.
    These stats JSON files are created by Nix when the `NIX_SHOW_STATS` environment variable is set.

    If the provided path is a directory, it must have the structure $path/$system/$stats,
    where $path is the provided path, $system is some system from `lib.systems.doubles.*`,
    and $stats is a stats JSON file.

    If the provided path is a file, it is a stats JSON file.

    Args:
        path (Path): Directory containing JSON files or a stats JSON file.

    Returns:
        dict: Dictionary with filenames as keys and extracted metrics as values.
    """
    metrics = {}
    if path.is_dir():
        for system_dir in path.iterdir():
            assert system_dir.is_dir()

            for chunk_output in system_dir.iterdir():
                with chunk_output.open() as f:
                    data = json.load(f)

                metrics[f"{system_dir.name}/${chunk_output.name}"] = flatten_data(data)
    else:
        with path.open() as f:
            metrics[path.name] = flatten_data(json.load(f))

    return metrics


def metric_table_name(name: str, explain: bool) -> str:
    """
    Returns the name of the metric, plus a footnote to explain it if needed.
    """
    return f"{name}[^{name}]" if explain else name


METRIC_EXPLANATION_FOOTNOTE: Final[str] = """

[^time.cpu]: Number of seconds of CPU time accounted by the OS to the Nix evaluator process. On UNIX systems, this comes from [`getrusage(RUSAGE_SELF)`](https://man7.org/linux/man-pages/man2/getrusage.2.html).
[^time.gc]: Number of seconds of CPU time accounted by the Boehm garbage collector to performing GC.
[^time.gcFraction]: What fraction of the total CPU time is accounted towards performing GC.
[^gc.cycles]: Number of times garbage collection has been performed.
[^gc.heapSize]: Size in bytes of the garbage collector heap.
[^gc.totalBytes]: Size in bytes of all allocations in the garbage collector.
[^envs.bytes]: Size in bytes of all `Env` objects allocated by the Nix evaluator. These are almost exclusively created by [`nix-env`](https://nix.dev/manual/nix/stable/command-ref/nix-env.html).
[^list.bytes]: Size in bytes of all [lists](https://nix.dev/manual/nix/stable/language/syntax.html#list-literal) allocated by the Nix evaluator.
[^sets.bytes]: Size in bytes of all [attrsets](https://nix.dev/manual/nix/stable/language/syntax.html#list-literal) allocated by the Nix evaluator.
[^symbols.bytes]: Size in bytes of all items in the Nix evaluator symbol table.
[^values.bytes]: Size in bytes of all values allocated by the Nix evaluator.
[^envs.number]: The count of all `Env` objects allocated.
[^nrAvoided]: The number of thunks avoided being created.
[^nrExprs]: The number of expression objects ever created.
[^nrFunctionCalls]: The number of function calls ever made.
[^nrLookups]: The number of lookups into an attrset ever made.
[^nrOpUpdateValuesCopied]: The number of attrset values copied in the process of merging attrsets.
[^nrOpUpdates]: The number of attrsets merge operations (`//`) performed.
[^nrPrimOpCalls]: The number of function calls to primops (Nix builtins) ever made.
[^nrThunks]: The number of [thunks](https://nix.dev/manual/nix/latest/language/evaluation.html#laziness) ever made. A thunk is a delayed computation, represented by an expression reference and a closure.
[^sets.number]: The number of attrsets ever made.
[^symbols.number]: The number of symbols ever added to the symbol table.
[^values.number]: The number of values ever made.
[^envs.elements]: The number of values contained within an `Env` object.
[^list.concats]: The number of list concatenation operations (`++`) performed.
[^list.elements]: The number of values contained within a list.
[^sets.elements]: The number of values contained within an attrset.
[^sizes.Attr]: Size in bytes of the `Attr` type.
[^sizes.Bindings]: Size in bytes of the `Bindings` type.
[^sizes.Env]: Size in bytes of the `Env` type.
[^sizes.Value]: Size in bytes of the `Value` type.
"""


@dataclass(frozen=True)
class Equivalent:
    metric: str
    value: float


@dataclass(frozen=True)
class Comparison:
    metric: str
    mean_before: float
    mean_after: float
    mean_diff: float
    mean_pct_change: float


@dataclass(frozen=True)
class ComparisonWithPValue(Comparison):
    p_value: float
    t_stat: float


def student_t_p_value(t: float, df: int) -> float:
    """Two-sided Student's t probability for positive integer degrees of freedom."""
    # The probability is the regularized incomplete beta I_x(df/2, 1/2),
    # x = df / (df + t²). Start at a = 1/2 or 1, then use
    # I_x(a+1,b) = I_x(a,b) - x^a (1-x)^b / (a B(a,b)).
    # This finite recurrence takes one step per two paired chunks.
    if math.isinf(t):
        return 0.0
    t = abs(t)
    root = math.sqrt(df)
    radius = math.hypot(root, t)
    sine, cosine = t / radius, root / radius
    if df % 2:
        p = 2 / math.pi * math.atan2(root, t)
        term = 2 / math.pi * sine * cosine
    else:
        p = 1 - sine
        term = sine * cosine**2 / 2

    for d in range(1 if df % 2 else 2, df, 2):
        p -= term
        term *= cosine**2 * (d + 1) / (d + 2)
    return max(p, 0.0)  # Roundoff in the far tail.


def paired_test(diffs: list[float], mean_diff: float) -> tuple[float, float]:
    """Return the two-sided p-value and signed t statistic for paired changes."""
    if not math.isfinite(mean_diff):
        return math.nan, math.nan
    df = len(diffs) - 1
    # Float multiplication gives infinity on overflow, as in the original
    # NumPy variance calculation. Exponentiation raises OverflowError.
    deviations = (d - mean_diff for d in diffs)
    error = math.sqrt(mean([x * x for x in deviations]) / df)
    if error == 0:
        if mean_diff == 0:
            return math.nan, math.nan
        return 0.0, math.copysign(math.inf, mean_diff)
    t = mean_diff / error
    return student_t_p_value(t, df), t


def percentage(diff: float, before: float) -> float:
    if before == 0:
        if diff == 0 or math.isnan(diff):
            return math.nan
        return math.copysign(math.inf, diff * math.copysign(1, before))
    return 100 * diff / before


def float_sum(values: list[float]) -> float:
    """Preserve NumPy's pairwise sum order at four-decimal rounding boundaries."""
    # Longer arrays split recursively at a multiple of eight. Within each
    # block, accumulate eight partial sums before adding any trailing samples.
    n = len(values)
    if n > 128:
        mid = (n // 2) // 8 * 8
        return float_sum(values[:mid]) + float_sum(values[mid:])

    stop = n - n % 8
    total = 0.0
    if stop:
        partials = list(map(float, values[:8]))
        for i in range(8, stop):
            partials[i % 8] += values[i]
        a, b, c, d, e, f, g, h = partials
        total = ((a + b) + (c + d)) + ((e + f) + (g + h))
    for value in values[stop:]:
        total += value
    return total


def mean(values: list[float]) -> float:
    if all(isinstance(value, int) for value in values):
        return fmean(values)
    return float_sum(values) / len(values)


def markdown_table(headers: list[str], rows: list[list]) -> str:
    """Render the GitHub table with the previous decimal alignment and padding."""
    columns = []
    separators = []
    for header, values in zip(headers, zip(*rows, strict=True), strict=True):
        numeric = header != "metric" and any(v is not None for v in values)
        align = str.rjust if numeric else str.ljust
        fmt = ".4f" if any(isinstance(v, float) for v in values) else ""
        cells = ["-" if v is None else format(v, fmt) for v in values]
        # Align dashes and infinities with the integer part of decimal values.
        if numeric and any("." in cell for cell in cells):
            cells = [cell if "." in cell else cell + "     " for cell in cells]
        width = max(len(header) + 2, max(map(len, cells)))
        columns.append([align(cell, width) for cell in [header, *cells]])
        separators.append("-" * (width + 2))

    lines = ["| " + " | ".join(row) + " |" for row in zip(*columns)]
    lines.insert(1, "|" + "|".join(separators) + "|")
    return "\n".join(lines)


@dataclass(frozen=True)
class PairwiseTestResults:
    updated: list[Comparison]
    equivalent: list[Equivalent]

    def to_markdown(self, explain: bool) -> str:
        sections = []
        for title, records in [
            ("Unchanged values", self.equivalent),
            ("Updated values", self.updated),
        ]:
            if not records:
                continue
            # Single-sample metrics lack p_value and t_stat.
            data = [asdict(record) for record in records]
            headers = list(max(data, key=len))
            rows = []
            for record in data:
                row = [metric_table_name(record["metric"], explain)]
                for key in headers[1:]:
                    value = record.get(key, math.nan)
                    if key != "value" and (math.isnan(value) or abs(value) <= 1e-8):
                        value = None
                    row.append(value)
                rows.append(row)
            sections.append(f"## {title}\n\n" + markdown_table(headers, rows))
        result = "\n\n".join(sections)
        if explain:
            result += METRIC_EXPLANATION_FOOTNOTE
        return result


def metric_sort_key(name: str) -> tuple[int, str]:
    if name in ("time.cpu", "time.gc", "time.gcFraction"):
        return (1, name)
    elif name.startswith("gc"):
        return (2, name)
    elif name.endswith(("bytes", "Bytes")):
        return (3, name)
    elif name.startswith("nr") or name.endswith("number"):
        return (4, name)
    else:
        return (5, name)


def perform_pairwise_tests(
    before_metrics: dict, after_metrics: dict
) -> PairwiseTestResults:
    common_files = sorted(set(before_metrics) & set(after_metrics))
    all_keys = sorted(
        {
            metric_keys
            for file_metrics in before_metrics.values()
            for metric_keys in file_metrics.keys()
        },
        key=metric_sort_key,
    )

    updated = []
    equivalent = []

    for key in all_keys:
        before_vals = []
        after_vals = []

        for fname in common_files:
            if key in before_metrics[fname] and key in after_metrics[fname]:
                before_vals.append(before_metrics[fname][key])
                after_vals.append(after_metrics[fname][key])

        if len(before_vals) == 0:
            continue

        diff = [a - b for a, b in zip(after_vals, before_vals)]
        # np.allclose(diff, 0) uses only the absolute tolerance.
        if all(abs(d) <= 1e-8 for d in diff):
            equivalent.append(Equivalent(metric=key, value=before_vals[0]))
            continue

        result = Comparison(
            metric=key,
            mean_before=mean(before_vals),
            mean_after=mean(after_vals),
            mean_diff=mean(diff),
            mean_pct_change=mean([percentage(d, b) for d, b in zip(diff, before_vals)]),
        )
        if len(diff) > 1:
            p_value, t_stat = paired_test(diff, result.mean_diff)
            result = ComparisonWithPValue(**asdict(result), p_value=p_value, t_stat=t_stat)
        updated.append(result)

    return PairwiseTestResults(updated, equivalent)


def main():
    parser = argparse.ArgumentParser(
        description="Performance comparison of Nix evaluation statistics"
    )
    parser.add_argument(
        "--explain", action="store_true", help="Explain the evaluation statistics"
    )
    parser.add_argument(
        "before", help="File or directory containing baseline (data before)"
    )
    parser.add_argument(
        "after", help="File or directory containing comparison (data after)"
    )

    options = parser.parse_args()

    before_stats = Path(options.before)
    after_stats = Path(options.after)

    before_metrics = load_all_metrics(before_stats)
    after_metrics = load_all_metrics(after_stats)
    pairwise_test_results = perform_pairwise_tests(before_metrics, after_metrics)
    print(pairwise_test_results.to_markdown(explain=options.explain))


if __name__ == "__main__":
    main()
