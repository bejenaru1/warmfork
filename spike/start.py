"""Takes the starts that spike/start.sh logged apart: the median per variant, and the range."""
import glob, re, statistics, sys

steps = [
    ("agent speaks", r"Starting k3s agent"),
    ("has its certificates", r"Module overlay was already loaded|Running containerd|Getting list of apiserver"),
    ("container runtime answers", r"(containerd|CRI) is now running"),
    ("kubelet started", r'"Started kubelet"'),
    ("node registered", r'"Successfully registered node"'),
    ("node Ready", r"became ready"),
    ("flannel has its subnet", r"Running flannel backend|Wrote subnet file"),
]
found: dict[str, dict[str, list[int]]] = {}
for variant in ("files", "live"):
    rows = found.setdefault(variant, {})
    for path in sorted(glob.glob(f"{sys.argv[1]}/{variant}-*.log")):
        lines = re.findall(r"@(\d+\.\d+) (.*)", open(path, errors="replace").read())
        told = max(i for i, (_, text) in enumerate(lines) if text == "warmfork: told")
        for name, pattern in steps:
            at = next((float(up) for up, text in lines[told:] if re.search(pattern, text)), None)
            if at is not None:
                rows.setdefault(name, []).append(round((at - float(lines[told][0])) * 1000))
    for line in open(f"{sys.argv[1]}/times.tsv"):
        name, what, ms = line.split("\t")
        if name.startswith(variant + "-"):
            rows.setdefault({"ready_ms": "from the create call: Ready", "pod_ms": "from the create call: first pod Ready", "three_ms": "three at once: all three pods Ready"}[what], []).append(int(ms))

print("| | files | live |\n| - | - | - |")
for name in dict.fromkeys(name for rows in found.values() for name in rows):
    cells = [f"{statistics.median(v):.0f} ({min(v)}–{max(v)}, n={len(v)})" if (v := found[k].get(name)) else "–" for k in ("files", "live")]
    print(f"| {name} | {cells[0]} | {cells[1]} |")
