#!/usr/bin/env python3
"""Bulk-prefetch transitive deps by parsing POMs + .module files already fetched."""
import pathlib, re, subprocess, concurrent.futures, json
import xml.etree.ElementTree as ET

ROOT = pathlib.Path.home() / "workspace/opencode-apk"
REPO = ROOT / "local-repo"
REPOS = ["https://dl.google.com/dl/android/maven2",
         "https://repo.maven.apache.org/maven2",
         "https://jitpack.io"]
NS = {'m': 'http://maven.apache.org/POM/4.0.0'}

def fetch(gav):
    g, a, v = gav
    if not v or v.startswith(('[', '(')) or '${' in v or v.endswith('-SNAPSHOT'):
        return None
    path = f"{g.replace('.', '/')}/{a}/{v}"
    dest = REPO / path
    dest.mkdir(parents=True, exist_ok=True)
    got = []
    for ext in ("pom", "module", "jar", "aar"):
        fn = f"{a}-{v}.{ext}"
        if (dest / fn).exists() and (dest / fn).stat().st_size > 0:
            got.append(ext); continue
        for repo in REPOS:
            r = subprocess.run(["curl", "-fsSL", "--max-time", "60",
                                "-o", str(dest / fn), f"{repo}/{path}/{fn}"],
                               capture_output=True)
            if r.returncode == 0 and (dest / fn).stat().st_size > 0:
                got.append(ext); break
            (dest / fn).unlink(missing_ok=True)
    return (gav, got)

def text(el, tag):
    c = el.find(f'm:{tag}', NS)
    return c.text.strip() if c is not None and c.text else None

def collect():
    gavs = set()
    for pom in REPO.rglob("*.pom"):
        try:
            root = ET.parse(pom).getroot()
        except Exception:
            continue
        props = {}
        pel = root.find('m:properties', NS)
        if pel is not None:
            for c in pel:
                props[c.tag.split('}')[-1]] = (c.text or '').strip()
        # own coords for ${project.version} etc
        props.setdefault('project.version', text(root, 'version') or '')
        props.setdefault('pom.version', props['project.version'])
        parent = root.find('m:parent', NS)
        if parent is not None:
            pg, pa, pv = text(parent,'groupId'), text(parent,'artifactId'), text(parent,'version')
            if pg and pa and pv:
                gavs.add((pg, pa, pv))
                props.setdefault('project.parent.version', pv)
        def resolve(v):
            if not v: return v
            for _ in range(5):
                m = re.search(r'\$\{([^}]+)\}', v)
                if not m: break
                v = v.replace(m.group(0), props.get(m.group(1), ''))
            return v
        # dependencyManagement versions
        dm = {}
        dmel = root.find('m:dependencyManagement/m:dependencies', NS)
        if dmel is not None:
            for d in dmel.findall('m:dependency', NS):
                dm[(text(d,'groupId'), text(d,'artifactId'))] = resolve(text(d,'version'))
                if text(d,'scope') == 'import' and text(d,'type') == 'pom':
                    gavs.add((text(d,'groupId'), text(d,'artifactId'), resolve(text(d,'version'))))
        deps = root.find('m:dependencies', NS)
        if deps is not None:
            for d in deps.findall('m:dependency', NS):
                scope = text(d, 'scope') or 'compile'
                if scope in ('test', 'system'):
                    continue
                g, a = resolve(text(d,'groupId')), resolve(text(d,'artifactId'))
                v = resolve(text(d,'version')) or dm.get((g, a))
                if g and a and v:
                    gavs.add((g, a, v))
    for mod in REPO.rglob("*.module"):
        try:
            data = json.loads(mod.read_text())
        except Exception:
            continue
        for var in data.get('variants', []):
            for dep in var.get('dependencies', []):
                v = (dep.get('version') or {}).get('requires') or (dep.get('version') or {}).get('prefers')
                if dep.get('group') and dep.get('module') and v:
                    gavs.add((dep['group'], dep['module'], v))
            for con in var.get('dependencyConstraints', []):
                v = (con.get('version') or {}).get('requires')
                if con.get('group') and con.get('module') and v:
                    gavs.add((con['group'], con['module'], v))
    return gavs

for round_ in range(1, 8):
    gavs = collect()
    missing = []
    for g, a, v in gavs:
        if not v or '${' in v or v.startswith(('[','(')):
            continue
        d = REPO / g.replace('.', '/') / a / v
        if not (d / f"{a}-{v}.pom").exists():
            missing.append((g, a, v))
    print(f"round {round_}: known={len(gavs)} missing-pom={len(missing)}", flush=True)
    if not missing:
        break
    with concurrent.futures.ThreadPoolExecutor(max_workers=12) as ex:
        for res in ex.map(fetch, sorted(missing)):
            if res:
                print(" ", res, flush=True)
print("prefetch done")
