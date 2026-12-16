#!/usr/bin/env python3
"""oci-pull.py <ghcr.io/owner/repo:tag> <rootfs-dir> [--platform linux/amd64]

Docker-free image pull: downloads a public image from ghcr.io (anonymous token) and unpacks its layers into
<rootfs-dir>, applying OCI whiteouts (.wh.<name> deletes, .wh..wh..opq clears the directory). Run as root so owners
and modes are kept. Stdlib + GNU tar only. Writes <rootfs-dir>/.oci-image with the manifest digest when done, and
does nothing if that file already names the same digest.
"""
import json, os, shutil, subprocess, sys, tempfile, urllib.request

ACCEPT = ",".join([
    "application/vnd.oci.image.index.v1+json", "application/vnd.docker.distribution.manifest.list.v2+json",
    "application/vnd.oci.image.manifest.v1+json", "application/vnd.docker.distribution.manifest.v2+json"])


def get(url, tok, accept=ACCEPT):
    req = urllib.request.Request(url, headers={"Authorization": "Bearer " + tok, "Accept": accept})
    return urllib.request.urlopen(req, timeout=600)


def main():
    ref, root = sys.argv[1], os.path.abspath(sys.argv[2])
    plat = sys.argv[sys.argv.index("--platform") + 1] if "--platform" in sys.argv else "linux/amd64"
    os_, arch = plat.split("/")
    host, _, rest = ref.partition("/")
    assert host == "ghcr.io", "only ghcr.io images"
    repo, _, tag = rest.rpartition(":")
    tok = json.load(urllib.request.urlopen(f"https://ghcr.io/token?scope=repository:{repo}:pull"))["token"]
    m = json.load(get(f"https://ghcr.io/v2/{repo}/manifests/{tag}", tok))
    if "manifests" in m:
        d = next(x["digest"] for x in m["manifests"] if x.get("platform", {}).get("os") == os_
                 and x["platform"].get("architecture") == arch)
        m = json.load(get(f"https://ghcr.io/v2/{repo}/manifests/{d}", tok))
    else:
        d = tag
    marker = os.path.join(root, ".oci-image")
    if os.path.exists(marker) and open(marker).read().strip() == f"{ref} {d}":
        print(f"{root}: already {ref} ({d[:19]})")
        return
    if os.path.exists(root):
        shutil.rmtree(root)
    os.makedirs(root)
    cfg = json.load(get(f"https://ghcr.io/v2/{repo}/blobs/{m['config']['digest']}", tok, "*/*"))
    tmp = tempfile.mkdtemp(prefix="oci-")
    for i, layer in enumerate(m["layers"]):
        f = os.path.join(tmp, "layer")
        with get(f"https://ghcr.io/v2/{repo}/blobs/{layer['digest']}", tok, "*/*") as r, open(f, "wb") as out:
            shutil.copyfileobj(r, out, 16 << 20)
        comp = ["--zstd"] if "zstd" in layer["mediaType"] else []
        names = subprocess.run(["tar", *comp, "-tf", f], check=True, capture_output=True, text=True).stdout.splitlines()
        whiteouts = []
        for n in names:
            n = n[2:] if n.startswith("./") else n
            base = os.path.basename(n.rstrip("/"))
            if base == ".wh..wh..opq":  # opaque dir: drop what lower layers put there
                dpath = os.path.join(root, os.path.dirname(n))
                if os.path.isdir(dpath):
                    for e in os.listdir(dpath):
                        p = os.path.join(dpath, e)
                        shutil.rmtree(p) if os.path.isdir(p) and not os.path.islink(p) else os.unlink(p)
                whiteouts.append(n)
            elif base.startswith(".wh."):
                whiteouts.append(n)
                victim = os.path.join(root, os.path.dirname(n), base[4:])
                if os.path.lexists(victim):
                    shutil.rmtree(victim) if os.path.isdir(victim) and not os.path.islink(victim) else os.unlink(victim)
        subprocess.run(["tar", *comp, "-xf", f, "-C", root, "--numeric-owner", "--same-owner", "-p"], check=True)
        for n in whiteouts:
            p = os.path.join(root, n)
            if os.path.lexists(p):
                os.unlink(p)
        os.unlink(f)
        print(f"layer {i + 1}/{len(m['layers'])} {layer['size'] / 1e6:.0f} MB", flush=True)
    os.rmdir(tmp)
    json.dump(cfg.get("config", {}), open(os.path.join(root, ".oci-config.json"), "w"), indent=1)
    open(marker, "w").write(f"{ref} {d}\n")
    print(f"{root}: {ref} ({d[:19]}) ready")


main()
