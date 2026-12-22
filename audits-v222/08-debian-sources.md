# 08 — Debian download sources verification (2026-12-22)

Read-only research. Live checks from build VM (HEAD / small GET only,
no rootfs downloaded). Trigger: on Arsham's Iran network,
`proot-distro install --name debian debian:12` and plain `debian`
fail with `Unauthorized: ... does not exist or is a private image`,
and the LXC fallback was silently skipped by the `%3A` href regex bug.

## Verdicts

1. **proot-distro v5 accepts full OCI refs** — `mirror.gcr.io/library/debian:12`,
   `docker.io/library/debian:12`, `quay.io/lib/debian:12`,
   `public.ecr.aws/docker/library/debian:12` are all valid ref shapes
   (`<registryhost>/<user>/<image>:<tag>`, custom registry detected by
   `.`/`:` in first component, anonymous Bearer token from `/v2/`
   challenge; `--name debian` sets local container name).
   Sources: termux/proot-distro README + v5.0.2 release notes
   (debian:12 is even a recommended image there).
2. **The Unauthorized error is a known Docker Hub failure mode**, not a
   syntax error: termux/proot-distro issue #692 reports the identical
   message for `docker.io/library/ubuntu:24.04` / `alpine:latest`;
   maintainer: docker.io anonymous per-IP pull limits, use another
   registry. On a filtered/NAT-heavy network the anonymous token flow
   to auth.docker.io / registry-1.docker.io is the fragile part.
   Retrying the same ref is pointless; move to next source immediately.
3. **LXC official + TUNA mirror both healthy and identical** (below).
4. **inside.sh has NO apt mirror fallback** — if deb.debian.org is
   slow/filtered, first-run tools install will crawl/fail even after
   Debian itself downloads fine. Fix recommended below.

## Live evidence

### OCI registries (manifest for debian:12, anonymous)

| Registry ref | Result | arm64 | Freshness |
|---|---|---|---|
| `mirror.gcr.io/library/debian:12` | 200 OCI index, no auth needed | yes (v8) | created 2026-12-18 |
| `docker.io/library/debian:12` | token OK, manifest 200 (one timeout first try) | yes | current |
| `public.ecr.aws/docker/library/debian:12` | token OK, manifest 200 | yes | current (ECR mirror of Docker Hub library) |
| `quay.io/lib/debian:12` / `:bookworm` | 200 OCI index, no auth | yes (v8) | **stale**: created 2025-02-24 |

mirror.gcr.io is the best OCI fallback: Google mirror of Docker Hub
library images, anonymous, no Docker Hub auth endpoint involved.
quay.io/lib works but is ~10 months stale — last resort only
(apt upgrade on first run would have to catch up).

### LXC rootfs (bookworm/arm64/default)

- Listing format on BOTH mirrors: `href="20261218_05%3A24/"` —
  colon is percent-encoded `%3A` in hrefs (the original regex bug).
  Latest build at check time: `20261218_05%3A24` on both.
- `rootfs.tar.xz`: **94,956,700 B** both mirrors.
  Official: 302 → `fra1mirror01.do.images.linuxcontainers.org`, then
  200 with same size. TUNA: direct 200.
- `SHA256SUMS` present on both, byte-identical content;
  rootfs sha256 `d5fe965b…ac8b4` (full hash in sums file).
  Format: `<sha256>  rootfs.tar.xz` (two spaces) — existing awk parse OK.
- `meta.tar.xz` 1,004 B both.
- USTC lxc-images mirror: 404 for this path — do not use.

### Other rootfs sources

- Debian cloud: `https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-genericcloud-arm64.tar.xz`
  → 302 to umu.se mirror, 200, **207,099,128 B** (2.2× LXC size,
  includes cloud-init/kernel-adjacent baggage). `SHA512SUMS` exists
  (6,416 B). Usable as deep fallback; note tarball layout is a disk
  image tar (contains rootfs dir?) — verify layout before relying on
  `proot-distro install <tarball>`; manual extraction path may need
  adjustment. Not verified beyond HEAD.
- TUNA debian-cloud mirror path: 404.
- debuerreotype/GitHub: no stable, versioned bookworm arm64 rootfs
  release asset found worth depending on; skip.

### apt mirrors (bookworm InRelease, live)

All 200 from VM: deb.debian.org (0.59s), ftp.debian.org (0.57s),
mirrors.tuna.tsinghua.edu.cn/debian (1.81s),
mirrors.ustc.edu.cn/debian (1.82s), mirror.yandex.ru/debian (1.64s).
Security suite also 200 on deb.debian.org, TUNA, USTC
(`debian-security/dists/bookworm-security/InRelease`).
VM timings don't predict Iran; the point is these mirrors exist,
carry bookworm + security, and are independent of deb.debian.org CDN.

## inside.sh apt/DNS review

Current state (`inside.sh`):
- No sources.list handling at all. LXC bookworm image ships apt
  sources pointing at deb.debian.org (build logs show
  `Get: http://deb.debian.org/debian bookworm/main`); Docker
  debian:12 ships deb.debian.org + debian-security similarly.
  So first-run `apt-get update` (retry×3, 600s cap) depends entirely
  on deb.debian.org reachability from Iran, direct (proxy unset for
  apt by design).
- DNS: `dns_repair_deep` tests `getent hosts deb.debian.org`, then
  appends 8.8.8.8/1.1.1.1/9.9.9.9. Those resolvers may themselves be
  filtered/slow in Iran; existing (Android/proot-provided) nameserver
  is preserved first, which is good. Shecan DNS (178.22.122.100 /
  185.51.200.2) could not be verified from VM (UDP blocked) — treat
  as unverified candidate, don't hardcode blindly.
- APT_OPTS already sane: retries=3, 30s timeouts, pipeline-depth=0.

### Recommended apt fallback (inside.sh, first-run + repair)

Probe-then-rewrite, only when default fails (don't churn working setups):
1. Try `apt-get update` as-is (short cap, e.g. 120s first attempt).
2. On failure, rewrite `/etc/apt/sources.list` (+ sources.list.d/*.sources
   deb822 if present) mirror host in order, retrying update each time:
   `deb.debian.org` → `mirrors.tuna.tsinghua.edu.cn` →
   `mirrors.ustc.edu.cn` → `mirror.yandex.ru` → `ftp.debian.org`,
   keeping suites/components identical and mapping
   `debian-security` suite to the same mirror's `/debian-security`.
   Use https where the rootfs has ca-certificates (LXC/Docker images
   do); fall back to http for the same mirror if TLS fails (apt
   still verifies Release signatures either way).
3. Persist the working mirror (it's just sources.list) so weekly
   upgrade and top-ups inherit it; log which mirror won.
4. Also probe the mirror host in dns_repair_deep, not only
   deb.debian.org, so DNS repair triggers correctly when only the
   default host is filtered.

## Recommended Debian source chain (run.sh)

Order by independence from Docker Hub auth + size + freshness:
1. Cached verified tarball (offline) — existing.
2. **LXC official direct** (94.9 MB, SHA256SUMS fail-closed) — with
   `%3A`-aware latest-dir parse.
3. **LXC TUNA mirror direct** (same bytes/hash; independent CDN) —
   arguably before Tor: direct is faster than Tor for 95 MB.
4. LXC official via Tor (if direct filtered).
5. **OCI `mirror.gcr.io/library/debian:12`** (no Docker Hub auth).
6. OCI `public.ecr.aws/docker/library/debian:12`.
7. OCI `docker.io/library/debian:12` (known-broken on this network;
   keep late, no retries on Unauthorized).
8. OCI `quay.io/lib/debian:12` (stale; last resort).
9. Debian cloud tarball (207 MB, SHA512SUMS) only if layout verified.

Per-source rules: Unauthorized/private → next source immediately, no
retry loop (the v2.2.2 log burned 3 retries × 2 refs). Keep checksum
fail-closed for tarballs. Keep resumable curl + `.url` sidecar logic;
resume across mirrors is safe because final sha256 decides.

Note: at research time run.sh already contained a generalized
`debian_lxc_source`/`debian_oci_source` chain (LXC direct → Tor →
TUNA → mirror.gcr.io → docker.io) with the `%3A` parse fixed —
recommendations above mainly add: TUNA before Tor, ECR + quay as
extra OCI fallbacks, and the inside.sh apt mirror fallback.
