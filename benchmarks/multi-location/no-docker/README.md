# Docker-free variant

The same method as `../ombench.py`, for hosts without a Docker daemon (for example a cloud notebook VM with root). The
upstream runtime and build images are unpacked as plain root filesystems and entered with `chroot`; CPU per request is
read from `/proc/<pid>/task/*/schedstat` of the server process instead of a container cgroup. Run everything as root.

| File | Purpose |
|---|---|
| `setup.sh` | Unpacks `ghcr.io/open-meteo/docker-container-run:0.0.17` and `docker-container-build:0.0.10` under `$OMK` (default `/var/tmp/omk`) with `oci-pull.py` |
| `oci-pull.py` | Anonymous pull of a public ghcr.io image into a directory, OCI whiteouts applied (stdlib and GNU tar only) |
| `build.sh <rev> <name> [--test <filter>]` | Release build of a git rev of `$OMK_REPO_URL` (default upstream) with the upstream Dockerfile flags, kept as `$OMK/bin/<name>`. One build tree with a persistent `.build` cache: only changed files are copied in. `--test` runs `swift test --filter` instead |
| `serve.sh`, `stop.sh` | Start or stop `openmeteo-api serve` of a built binary in the runtime rootfs, `$OMK/data` read-only at `/data`, pinned with `taskset` |
| `ab.sh <binA> <binB> [VAR=value ...]` | Fresh instances A and B, `ombench.py` serial in both orders and with 6 clients, `../diffout.py` identity, `summary.txt` and `meta.json` under `$OMK/results/` |
| `ombench.py` | `../ombench.py` with instances instead of containers |

```sh
./setup.sh
ln -s /path/to/data /var/tmp/omk/data
OMK_REPO_URL=https://github.com/<fork>/open-meteo.git ./build.sh <base-rev> base
OMK_REPO_URL=https://github.com/<fork>/open-meteo.git ./build.sh <branch> new
./build.sh <branch> "" --test '<TestFilter>'
OMK_IDENTITY_URLS="more-urls.txt" ./ab.sh base new PREFETCH_LOOK_AHEAD=0
```

Notes:

- Compare A and B only on the same host. CPU models differ between cloud VMs, and so do absolute numbers.
- Threads that exit during a request are not counted. The server's thread pools are long-lived, so in practice this matched
  the cgroup totals to within the noise.
- One build or A/B at a time per host (`$OMK/locks/cpu`): a build never runs during a measurement.
