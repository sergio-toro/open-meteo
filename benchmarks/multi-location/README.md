# Multi-location forecast benchmark

Tooling used to measure the `perf:` pull requests of December 2026 (decode chunks once, variable names, series directory
snapshot, `TimerangeDt` iterator, shared variable mappings, releasing location caches, specialised readers). It is published
here for reproducibility only and is not meant to be merged.

## Set-up used for the numbers in the PRs

- Host: OVH VPS, 6 vCPU Intel Haswell, 12 GB RAM, local NVMe, Ubuntu, Docker.
- Each API build runs in its own container with 2 CPUs (`--cpus 2`), the `.om` data directory mounted read-only, warm page
  cache, no `REMOTE_DATA_DIRECTORY`.
- Requests (`bench-urls.tsv`): 21 requests, the largest captured example of each request shape of a production client that
  queries many locations at once. 19 are `format=flatbuffers` with 25-400 locations and 2-88 hourly variables (ICON, ICON-D2,
  AROME, ARPEGE, GFS, IFS, KNMI, DMI, MeteoSwiss, CHMI, Italia Meteo ICON-2I), 2 are single-location JSON.
- Baseline: upstream `main` at `18c9926b`. Builds were compared with `PREFETCH_LOOK_AHEAD=0` on all containers, so the
  look-ahead prefetch introduced in 1.9.0 does not mask the change being measured.
- Metric: CPU time of the container per request, from the cgroup `cpu.stat` (all threads), median of N iterations.
  These requests are single-threaded and CPU bound, so latency follows CPU time.

## Files

| File | Purpose |
|---|---|
| `bench-urls.tsv` | The 21 requests, `label<TAB>path`. Start and end hours are fixed (December 2026); edit them for other data |
| `start.sh` | `DATA_DIR=<dir> ./start.sh <name> <image> [docker args]`: starts a container bound to 127.0.0.1 on a random port |
| `ombench.py` | Median latency, CPU ms per request and byte identity of N containers (the first is the baseline). Container names must start with `om-` |
| `diffout.py` | Byte comparison of two servers for every URL in FlatBuffers and JSON |
| `build-image.sh` | Incremental linux/amd64 release build of a checkout into a runnable image, same flags as the upstream Dockerfile |
| `no-docker/` | The same A/B and identity method without a Docker daemon (chroot into the upstream images), see its README |

## Usage

```sh
./build-image.sh <checkout> om-bench:base 18c9926b
./build-image.sh <checkout> om-bench:new  <branch>
export DATA_DIR=/path/to/data
./start.sh om-base om-bench:base -e PREFETCH_LOOK_AHEAD=0
./start.sh om-new  om-bench:new  -e PREFETCH_LOOK_AHEAD=0
python3 ombench.py --urls bench-urls.tsv --iters 3 om-base om-new                    # serial
python3 ombench.py --urls bench-urls.tsv --iters 2 --concurrency 6 om-base om-new    # 6 clients
python3 diffout.py <base host:port> <new host:port> bench-urls.tsv                   # identity, FlatBuffers and JSON
```

Run each comparison in both container orders.

## Reading the results

- Identity: FlatBuffers bodies are compared with only `WeatherApiResponse.generationTimeMilliseconds` zeroed; JSON bodies
  without `generationtime_ms`. A mismatch is read again up to 3 times, because a data sync can land between two reads.
- Noise: two byte-identical binaries differed by 1.5% on the total and by up to about 20% on single rows. Changes below 3% on
  the total, or below about 10% on a single row from one run, are not significant.
- Everything here is measured with a warm page cache. It says nothing about reads from disk.
