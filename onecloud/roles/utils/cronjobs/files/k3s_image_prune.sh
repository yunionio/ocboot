#!/bin/bash
# Remove unused k3s/containerd images, but never delete pause or k3s/rancher
# airgap system images (crictl rmi --prune would delete them when no pod refs).
set -euo pipefail

export PATH="/usr/local/bin:/usr/bin:/bin:${PATH:-}"

if ! command -v k3s >/dev/null 2>&1; then
  echo "k3s not found, skip image prune" >&2
  exit 0
fi

if ! command -v python3 >/dev/null 2>&1; then
  echo "python3 not found, skip image prune" >&2
  exit 0
fi

python3 - <<'PY'
import json
import re
import subprocess
import sys

PROTECTED_REPOS = {
    "rancher/klipper-helm",
    "rancher/klipper-lb",
    "rancher/local-path-provisioner",
    "rancher/mirrored-coredns-coredns",
    "rancher/mirrored-library-busybox",
    "rancher/mirrored-library-traefik",
    "rancher/mirrored-metrics-server",
    "rancher/mirrored-pause",
}

PAUSE_RE = re.compile(r"(?:^|/)pause(?:[:@]|$)")


def crictl(*args):
    return subprocess.check_output(["k3s", "crictl", *args], text=True)


def normalize_repo(ref):
    """Return registry-less repository path, e.g. rancher/mirrored-pause."""
    if not ref:
        return ""
    name = ref.split("@", 1)[0]
    name = name.rsplit(":", 1)[0]
    # docker.io/rancher/foo -> rancher/foo; registry/.../yunionio/pause -> .../yunionio/pause
    if name.startswith("docker.io/"):
        name = name[len("docker.io/") :]
    return name


def is_protected(ref):
    if not ref:
        return False
    if PAUSE_RE.search(ref):
        return True
    repo = normalize_repo(ref)
    if repo in PROTECTED_REPOS:
        return True
    # Also match without requiring docker.io prefix already stripped above.
    if repo.startswith("rancher/") and repo in PROTECTED_REPOS:
        return True
    return False


def collect_used(containers):
    used = set()
    for c in containers or []:
        image = c.get("image") or {}
        if isinstance(image, dict):
            for key in ("image", "id"):
                val = image.get(key) or ""
                if val:
                    used.add(val)
        elif image:
            used.add(image)
        image_ref = c.get("imageRef") or ""
        if image_ref:
            used.add(image_ref)
    return used


def image_in_use(img, used):
    img_id = img.get("id") or ""
    if img_id and img_id in used:
        return True
    # short id prefix match (crictl table style)
    short = img_id.replace("sha256:", "")[:13] if img_id else ""
    for u in used:
        if not u:
            continue
        if u == img_id or (short and short in u.replace("sha256:", "")):
            return True
        if u in (img.get("repoTags") or []):
            return True
        if u in (img.get("repoDigests") or []):
            return True
    return False


def main():
    try:
        images = json.loads(crictl("images", "-o", "json")).get("images") or []
        containers = json.loads(crictl("ps", "-a", "-o", "json")).get("containers") or []
    except subprocess.CalledProcessError as e:
        print("failed to list images/containers: %s" % e, file=sys.stderr)
        return 1

    used = collect_used(containers)
    deleted = 0
    for img in images:
        refs = list(img.get("repoTags") or []) + list(img.get("repoDigests") or [])
        if any(is_protected(r) for r in refs):
            continue
        # Untagged image whose id was only referenced as pause content: skip if no tags
        # but digest path still contains pause (rare).
        if image_in_use(img, used):
            continue
        img_id = img.get("id")
        if not img_id:
            continue
        # Prefer deleting by tag for clearer logs; fall back to id.
        targets = img.get("repoTags") or [img_id]
        for target in targets:
            try:
                out = subprocess.check_output(
                    ["k3s", "crictl", "rmi", target],
                    text=True,
                    stderr=subprocess.STDOUT,
                )
                print(out.strip() or ("Deleted: %s" % target))
                deleted += 1
            except subprocess.CalledProcessError as e:
                # Image may already be gone after deleting another tag of same id.
                msg = (e.output or str(e)).strip()
                if "not found" in msg.lower() or "no such image" in msg.lower():
                    continue
                print("skip %s: %s" % (target, msg), file=sys.stderr)
    print("k3s image prune done, deleted=%d" % deleted)
    return 0


sys.exit(main())
PY
