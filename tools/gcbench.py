#!/usr/bin/env python3
"""Compare collector variants: interleaved timing rounds that stop once the answer is clear, recording runs over
a spread of heap settings, and pooled pauses from collector reports.

A variant is `name=binary`, optionally followed by `,ENV=VALUE` pairs: the same binary under two runtime settings
is two variants (`base=/tmp/bt21 ages0=/tmp/bt21,NOMU_GC_AGES=0`), so a policy knob needs no second build.

  tools/gcbench.py ab [--min 3] [--max 15] [--percents 96,100,104] VARIANT...
      Interleaved rounds, each running every variant once at every percent (NOMU_GC_PERCENT; the binary's own
      setting without --percents). A round's measure is its wall time summed over the percents. From --min
      rounds on, it stops when every variant has separated from the first (no round of one as fast as the
      slowest of the other) or ties with it (medians within 1%, or within half the first's interquartile
      range, after two rounds more). Prints best and median wall, median CPU (user + sys), and on darwin the
      mean and peak physical footprint, sampled every 20 ms.

  tools/gcbench.py sweep --percents 90,95,100,105,110 --out DIR VARIANT...
      One recording run per variant per percent; the binary is built with `-c release,gc_record`. Prints per
      variant the mean and worst of bytes promoted, majors and collector time, the longest pause, and the
      promotion at each percent. A policy's effect shows across the spread; one percent can show only where
      minors fall.

  tools/gcbench.py pauses [--top N] DIR...
      Pooled pauses from the reports in DIRs (`NOMU_GC_REPORT_DIR`): minor percentiles, majors, the longest
      minors with their counters, and, from the majors, how much of what minors promoted was still live, by the
      number of minors since its promotion (counters 40–46 promoted, 50–56 surviving).

Practice: screen on binary-trees depth 19 and confirm on depth 21; compare at a spread of percents, since
promotion at one setting can swing 3x with where minors fall.
"""

import glob
import json
import os
import statistics
import subprocess
import sys
import threading
import time

if sys.platform == "darwin":
    import ctypes
    _libproc = ctypes.CDLL("/usr/lib/libproc.dylib")

    def footprint(pid):
        """The process's physical footprint in bytes (rusage_info_v2's ri_phys_footprint), or 0."""
        buf = (ctypes.c_uint64 * 40)()
        return buf[9] if _libproc.proc_pid_rusage(pid, 2, ctypes.byref(buf)) == 0 else 0
else:
    def footprint(pid):
        return 0


def parse_variant(arg):
    """`name=binary[,ENV=VALUE...]` → (name, binary, env)."""
    if "=" not in arg:
        sys.exit(f"gcbench: a variant is name=binary[,ENV=VALUE...], got '{arg}'")
    name, rest = arg.split("=", 1)
    parts = rest.split(",")
    binary, env = parts[0], dict(os.environ)
    if not os.access(binary, os.X_OK):
        sys.exit(f"gcbench: {binary} is not an executable")
    for kv in parts[1:]:
        if "=" not in kv:
            sys.exit(f"gcbench: '{kv}' in variant '{name}' is not ENV=VALUE")
        k, v = kv.split("=", 1)
        env[k] = v
    return name, binary, env


def take_opts(args, spec):
    """Strip `--flag value` options named in `spec` (flag → default) off `args`; returns (values, rest)."""
    vals, rest, i = dict(spec), [], 0
    while i < len(args):
        a = args[i]
        if a.startswith("--"):
            key = a[2:].split("=", 1)[0]
            if key not in spec:
                sys.exit(f"gcbench: unknown option {a}")
            if "=" in a:
                vals[key] = a.split("=", 1)[1]
            else:
                i += 1
                if i >= len(args):
                    sys.exit(f"gcbench: {a} needs a value")
                vals[key] = args[i]
        else:
            rest.append(a)
        i += 1
    return vals, rest


def percents(s):
    return [int(p) for p in s.split(",")] if s else [None]


def run_once(binary, env):
    """Run `binary` once: (wall ms, CPU ms, mean footprint MiB, peak footprint MiB)."""
    t = time.perf_counter()
    p = subprocess.Popen([binary], env=env, stdout=subprocess.DEVNULL)
    samples, done = [], threading.Event()

    def sample():
        while not done.is_set():
            v = footprint(p.pid)
            if v:
                samples.append(v / 2**20)
            time.sleep(0.02)

    th = threading.Thread(target=sample)
    th.start()
    _, status, ru = os.wait4(p.pid, 0)
    done.set()
    th.join()
    wall = (time.perf_counter() - t) * 1000
    if status != 0:
        sys.exit(f"gcbench: {binary} exited with status {status}")
    mean = statistics.mean(samples) if samples else 0
    return wall, (ru.ru_utime + ru.ru_stime) * 1000, mean, max(samples, default=0)


def iqr(xs):
    if len(xs) < 4:
        return max(xs) - min(xs)
    q = statistics.quantiles(xs, n=4)
    return q[2] - q[0]


def verdict(base, other, rounds, min_rounds):
    """'separated', 'tie' or None (undecided) for two variants' per-round measures."""
    if max(other) < min(base) or min(other) > max(base):
        return "separated"
    mb, mo = statistics.median(base), statistics.median(other)
    if rounds >= min_rounds + 2 and abs(mo - mb) <= max(0.01 * mb, 0.5 * iqr(base)):
        return "tie"
    return None


def cmd_ab(args):
    opts, rest = take_opts(args, {"min": "3", "max": "15", "percents": ""})
    variants = [parse_variant(a) for a in rest]
    if len(variants) < 2:
        sys.exit("gcbench ab: give at least two variants")
    lo, hi, pcts = int(opts["min"]), int(opts["max"]), percents(opts["percents"])
    stats = {name: dict(round=[], wall={p: [] for p in pcts}, cpu=[], cpu_now=0, mean=[], peak=[])
             for name, _, _ in variants}
    rounds, verdicts = 0, {}
    while rounds < hi:
        order = variants[rounds % len(variants):] + variants[:rounds % len(variants)]   # rotate the start
        for p in pcts:
            for name, binary, env in order:
                e = dict(env)
                if p is not None:
                    e["NOMU_GC_PERCENT"] = str(p)
                wall, cpu, mean, peak = run_once(binary, e)
                s = stats[name]
                s["wall"][p].append(wall)
                s["cpu_now"] += cpu
                if peak:
                    s["mean"].append(mean)
                    s["peak"].append(peak)
        for name, _, _ in variants:
            s = stats[name]
            s["round"].append(sum(s["wall"][p][-1] for p in pcts))
            s["cpu"].append(s["cpu_now"])
            s["cpu_now"] = 0
        rounds += 1
        if rounds >= lo:
            base = stats[variants[0][0]]["round"]
            verdicts = {n: verdict(base, stats[n]["round"], rounds, lo) for n, _, _ in variants[1:]}
            if all(verdicts.values()):
                break
    print(f"{rounds} rounds, load {os.getloadavg()[0]:.1f}" + (f", percents {opts['percents']}" if pcts != [None] else ""))
    base = statistics.median(stats[variants[0][0]]["round"])
    for name, _, _ in variants:
        s = stats[name]
        r = s["round"]
        line = (f"  {name:14s} wall best {min(r):8.0f}  median {statistics.median(r):8.0f}"
                f"   cpu median {statistics.median(s['cpu']):8.0f}")
        if s["peak"]:
            line += f"   footprint mean {statistics.median(s['mean']):5.0f} peak {statistics.median(s['peak']):5.0f} MiB"
        if name != variants[0][0]:
            d = (statistics.median(r) - base) / base * 100
            line += f"   {d:+5.1f}% {verdicts.get(name) or 'undecided'}"
        print(line)
        if len(pcts) > 1:
            print("                 best by percent: " + "  ".join(f"{p}:{min(s['wall'][p]):.0f}" for p in pcts))


def load_report(d):
    files = glob.glob(os.path.join(d, "*Z.json"))
    if not files:
        sys.exit(f"gcbench: no collector report in {d}")
    return json.load(open(files[0]))


def counters(cycle):
    return {cid: v for cid, _, v in cycle["counters"]}


def cmd_sweep(args):
    opts, rest = take_opts(args, {"percents": "90,95,100,105,110", "out": ""})
    if not opts["out"]:
        sys.exit("gcbench sweep: --out DIR is required")
    variants = [parse_variant(a) for a in rest]
    res = {name: [] for name, _, _ in variants}
    for p in percents(opts["percents"]):
        for name, binary, env in variants:
            d = os.path.join(opts["out"], f"{name}-{p}")
            for f in glob.glob(os.path.join(d, "*")):
                os.remove(f)
            os.makedirs(d, exist_ok=True)
            e = dict(env, NOMU_GC_PERCENT=str(p), NOMU_GC_REPORT_DIR=d)
            subprocess.run([binary], env=e, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
            r = load_report(d)
            cs = r["cycles"]
            prom = sum(counters(c).get(5, 0) for c in cs if c["kind"] == 1) / 2**20
            majors = sum(1 for c in cs if c["kind"] == 2)
            gc = sum(c["dur"] for c in cs) / 1000
            longest = max((c["dur"] for c in cs), default=0) / 1000
            res[name].append((p, prom, majors, gc, longest))
    for name, rows in res.items():
        pr, mj, gc = [r[1] for r in rows], [r[2] for r in rows], [r[3] for r in rows]
        print(f"{name:12s} promoted mean {statistics.mean(pr):5.0f} max {max(pr):5.0f} MiB | majors mean "
              f"{statistics.mean(mj):4.1f} max {max(mj):3d} | collector mean {statistics.mean(gc):5.0f} max "
              f"{max(gc):5.0f} ms | longest pause {max(r[4] for r in rows):6.1f} ms")
        print("             promoted by percent: " + " ".join(f"{r[0]}:{r[1]:.0f}" for r in rows))


def cmd_pauses(args):
    opts, dirs = take_opts(args, {"top": "10"})
    rows, promoted, surviving = [], [0] * 7, [0] * 7
    for d in dirs:
        for f in glob.glob(os.path.join(d, "*Z.json")):
            prev = None
            for c in json.load(open(f))["cycles"]:
                k = counters(c)
                if c["kind"] == 2:
                    for i in range(7):
                        promoted[i] += k.get(40 + i, 0)
                        surviving[i] += k.get(50 + i, 0)
                rows.append(dict(kind=c["kind"], dur=c["dur"] / 1000, young=k.get(9, 0) / 2**20,
                                 prom=k.get(5, 0) / 2**20, objs=k.get(2, 0), workers=k.get(6, 0),
                                 carried=k.get(10, 0), rem=k.get(3, 0), after_major=prev == 2))
                prev = c["kind"]
    if not rows:
        sys.exit("gcbench pauses: no collector reports found")
    mi = sorted(r["dur"] for r in rows if r["kind"] == 1)
    ma = [r["dur"] for r in rows if r["kind"] == 2]
    if mi:
        pct = lambda q: mi[min(len(mi) - 1, int(q * len(mi)))]
        print(f"minors {len(mi)}, {sum(mi):.0f} ms: p50 {pct(.5):.2f}  p90 {pct(.9):.2f}  p99 {pct(.99):.2f}  "
              f"max {mi[-1]:.2f} ms")
    print(f"majors {len(ma)}, {sum(ma):.0f} ms" + (f", longest {max(ma):.2f} ms" if ma else ""))
    if mi:
        print("longest minors: ms, kept young MiB, promoted MiB, objects, workers, carried, remembered")
        for r in sorted((r for r in rows if r["kind"] == 1), key=lambda r: -r["dur"])[:int(opts["top"])]:
            print(f"  {r['dur']:7.2f}  {r['young']:6.2f}  {r['prom']:6.2f}  {r['objs']:9d}  {r['workers']:2d}  "
                  f"{r['carried']:7d}  {r['rem']:7d}{'  after a major' if r['after_major'] else ''}")
    if any(promoted):
        print("promoted, then live at the next major, by minors since promotion (MiB):")
        for i, label in enumerate(["0", "1", "2", "3", "4-7", "8-15", "16+"]):
            if promoted[i]:
                print(f"  {label:>5}: {promoted[i] / 2**20:8.1f} promoted, {surviving[i] / 2**20:8.1f} live "
                      f"({surviving[i] / promoted[i] * 100:3.0f}%)")


def main():
    if len(sys.argv) < 2 or sys.argv[1] in ("-h", "--help"):
        print(__doc__)
        return
    cmds = {"ab": cmd_ab, "sweep": cmd_sweep, "pauses": cmd_pauses}
    if sys.argv[1] not in cmds:
        sys.exit(f"gcbench: unknown command '{sys.argv[1]}' (ab, sweep, pauses)")
    cmds[sys.argv[1]](sys.argv[2:])


if __name__ == "__main__":
    main()
