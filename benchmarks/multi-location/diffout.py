#!/usr/bin/env python3
"""diffout.py <hostA:port> <hostB:port> <url-file> [<url-file> ...]

Byte comparison of full responses between two API containers, for every URL in the files, in FlatBuffers and JSON.
URL files: one path per line, or `label<TAB>path` (bench-urls.tsv). Lines starting with # are skipped.
FlatBuffers: compared after zeroing generationTimeMilliseconds (same logic as bench/ombench.py).
JSON: compared after removing the "generationtime_ms":<number> field. Each request is retried up to 3 times on a diff
so a sync landing between the two reads is not counted.
"""
import os, re, struct, sys, urllib.error, urllib.request, urllib.parse as up



def fetch(host, path):
    try:
        with urllib.request.urlopen(f"http://{host}{path}", timeout=600) as r:
            return r.read()
    except urllib.error.HTTPError as e:  # errors are compared too
        return f"HTTP {e.code} ".encode() + e.read()


def norm_json(b):
    return re.sub(rb'"generationtime_ms":[0-9.eE+-]+', b'"generationtime_ms":0', b)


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


def norm_fb(b):
    return mask_flatbuffers(b) if not b.startswith((b"HTTP ", b"{")) else b


def variants(path):
    path = path.replace("https://", "").split("/v1/", 1)
    path = "/v1/" + path[1] if len(path) == 2 else path[0]
    q = up.urlsplit(path)
    params = [(k, v) for k, v in up.parse_qsl(q.query, keep_blank_values=True) if k != "format"]
    out = []
    for fmt in ("flatbuffers", "json"):
        out.append((fmt, q.path + "?" + up.urlencode(params + [("format", fmt)], safe=",:/")))
    return out


def main():
    a, b, files = sys.argv[1], sys.argv[2], sys.argv[3:]
    paths = []
    for f in files:
        for line in open(f):
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            paths.append(line.split("\t")[-1])
    n = same = 0
    for p in paths:
        for fmt, path in variants(p):
            n += 1
            norm = norm_fb if fmt == "flatbuffers" else norm_json
            for attempt in range(3):
                ra, rb = norm(fetch(a, path)), norm(fetch(b, path))
                if ra == rb:
                    break
            ok = ra == rb
            same += ok
            print(f"{'same' if ok else 'DIFF'} {fmt:11s} {len(ra):>10d} {len(rb):>10d} {path[:140]}", flush=True)
    print(f"TOTAL {n} requests, {same} identical, {n - same} different")


if __name__ == "__main__":
    main()
