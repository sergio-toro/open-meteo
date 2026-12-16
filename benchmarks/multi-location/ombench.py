#!/usr/bin/env python3
"""Compare Open-Meteo bench containers on latency, CPU and byte identity. Run ON the VPS (stdlib only).

  ombench.py --urls bench-urls.tsv [--iters 5] [--concurrency 1] [--json out.json] <container> [<container> ...]

The first container is the baseline. For every URL and container: one warmup, then --iters timed rounds in
rotating container order. Reports median latency (ms) and container CPU per request (ms, from cgroup cpu.stat, so
all threads count). With --concurrency N each timed sample is N identical requests in flight at once; latency is then
the wall time of the batch and CPU is still per request.

Identity: the response bodies of all containers are compared. In FlatBuffers responses the only volatile field,
WeatherApiResponse.generationTimeMilliseconds, is zeroed first, so "same" means byte-identical. In JSON responses
generationtime_ms is dropped. A mismatch is re-read 3 times (a sync may land between two reads).

URL file: one request per line, optionally "<label>\t<path>"; '#' lines are skipped.
"""
import argparse, concurrent.futures, hashlib, json, re, statistics, struct, subprocess, sys, time, urllib.parse as up, urllib.request


def sh(*a):
    return subprocess.run(a, check=True, capture_output=True, text=True).stdout.strip()


class Target:
    def __init__(self, name):
        if not name.startswith("om-"):
            sys.exit(f"refusing {name}: only om-* bench containers")
        self.name = name
        self.id = sh("sudo", "docker", "inspect", "-f", "{{.Id}}", name)
        self.base = "http://" + sh("sudo", "docker", "port", name, "8080").splitlines()[0]
        self.cg = f"/sys/fs/cgroup/system.slice/docker-{self.id}.scope"

    def stat(self, file, key):
        for line in open(f"{self.cg}/{file}"):
            k, v = line.split()
            if k == key:
                return int(v)

    def cpu_ms(self):
        return self.stat("cpu.stat", "usage_usec") / 1000

    def anon_mb(self):
        return self.stat("memory.stat", "anon") / 1048576

    def get(self, path):
        with urllib.request.urlopen(self.base + path, timeout=600) as r:
            return r.read()


def mask_flatbuffers(body):
    """Zero generationTimeMilliseconds (vtable slot 3) in every size-prefixed WeatherApiResponse."""
    b = bytearray(body)
    p = 0
    while p < len(b):
        size = struct.unpack_from("<I", b, p)[0]
        table = p + 4 + struct.unpack_from("<I", b, p + 4)[0]
        vtable = table - struct.unpack_from("<i", b, table)[0]
        if struct.unpack_from("<H", b, vtable)[0] > 10:
            off = struct.unpack_from("<H", b, vtable + 10)[0]
            if off:
                b[table + off:table + off + 4] = b"\0\0\0\0"
        p += 4 + size
    return bytes(b)


def digest(path, body):
    if "format=flatbuffers" in path:
        body = mask_flatbuffers(body)
    else:
        body = re.sub(rb'"generationtime_ms":[-0-9.eE+]+', b"", body)
    return hashlib.sha256(body).hexdigest()


def label(path):
    q = up.parse_qs(up.urlsplit(path).query)
    n = lambda k: len([x for x in q.get(k, [""])[0].split(",") if x])
    return f"{q.get('models', ['?'])[0]} n={n('latitude')} v={n('hourly')} {'fb' if 'flatbuffers' in path else 'json'}"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--urls", required=True)
    ap.add_argument("--iters", type=int, default=5)
    ap.add_argument("--concurrency", type=int, default=1)
    ap.add_argument("--json")
    ap.add_argument("containers", nargs="+")
    a = ap.parse_args()
    targets = [Target(c) for c in a.containers]
    urls = []
    for line in open(a.urls):
        line = line.rstrip("\n")
        if line and not line.startswith("#"):
            lab, _, path = line.rpartition("\t")
            urls.append((lab or label(path), path))
    pool = concurrent.futures.ThreadPoolExecutor(a.concurrency)
    rows, totals = [], [[0.0, 0.0] for _ in targets]
    print("request".ljust(58) + "".join(f"{t.name[-18:]:>20s}{'':9s}" for t in targets) + "identical")
    for lab, path in urls:
        bodies = [t.get(path) for t in targets]
        lat, cpu = [[] for _ in targets], [[] for _ in targets]
        for k in range(a.iters):
            for j in range(len(targets)):
                i = (j + k) % len(targets)
                c0, t0 = targets[i].cpu_ms(), time.perf_counter()
                list(pool.map(lambda _: targets[i].get(path), range(a.concurrency)))
                lat[i].append((time.perf_counter() - t0) * 1000)
                cpu[i].append((targets[i].cpu_ms() - c0) / a.concurrency)
        for _ in range(3):
            same = len({digest(path, b) for b in bodies}) == 1
            if same:
                break
            time.sleep(3)
            bodies = [t.get(path) for t in targets]
        ml, mc = [statistics.median(x) for x in lat], [statistics.median(x) for x in cpu]
        for i in range(len(targets)):
            totals[i][0] += ml[i]
            totals[i][1] += mc[i]
        rows.append({"request": lab, "latency_ms": ml, "cpu_ms": mc, "bytes": len(bodies[0]), "identical": same})
        cells = "".join(f"{ml[i]:8.0f}ms {mc[i]:8.0f}cpu {100 * (mc[i] / mc[0] - 1):+6.1f}%" if mc[0] else "" for i in range(len(targets)))
        print(f"{lab[:57]:58s}{cells}  {'same' if same else 'DIFF'}", flush=True)
    print("TOTAL".ljust(58) + "".join(f"{l:8.0f}ms {c:8.0f}cpu {100 * (c / totals[0][1] - 1):+6.1f}%" for l, c in totals)
          + f"  diffs={sum(not r['identical'] for r in rows)}/{len(rows)}")
    anon = {t.name: round(t.anon_mb()) for t in targets}
    print("anon memory MB:", anon)
    if a.json:
        json.dump({"containers": a.containers, "concurrency": a.concurrency, "rows": rows, "anon_mb": anon}, open(a.json, "w"), indent=1)


main()
