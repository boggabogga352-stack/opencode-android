# OpenCode CLI APK v2.2.2 — Security + Data-Loss Audit (05)

Scope: `termux-app/app/src/main/assets/opencode/run.sh` (2179 lines),
`inside.sh` (539 lines), `OpenCodeSetup.java` (261 lines). Read-only audit;
no source modified. No real secret values found or printed.
Labels: **[PROVEN]** = verified by reading code and/or a local semantics test;
**[RISK]** = plausible chain depending on environment/other apps.

Verified-good first (do not regress): config is never sourced — whitelist
parser + charset validation + duplicate-key rejection + sanitize/clamp
(run.sh:138-188); Tor control port is cookie-authenticated and loopback-only,
`tor-data` is chmod 700 (run.sh:976-979); NEWNYM requires 2× `250 OK` and
respects the ~10s rate limit (run.sh:1053-1085); downloads use HTTPS +
`--proto '=https'` in most places; OpenCode installer is download-then-exec
(not `curl|bash`) with rollback (inside.sh:305-350); git secret excludes run
*before* `git add` (run.sh:1545-1560); backup/export tar/zip excludes do match
nested `.env`/`*.pem`/`auth.json`/`node_modules` at any depth (locally tested);
zip export uses `-y` (stores symlinks, does not follow them into secrets);
vault snapshot is gzip-verified before replacing the good copy and keeps a
`.prev` (run.sh:493-569); empty-project sync does not overwrite the vault
project (run.sh:617-626); dpkg locks are never deleted.

---

## CRITICAL

### C1. [PROVEN] Hidden vault = plaintext copy of ALL secrets on shared storage
- Where: run.sh:275 (`VAULT=/sdcard/.opencode-cli`), 493-540
  (`vault_snapshot` tars all of `usr` + `home`), 617-649
  (`project_sync_to_vault` tars whole project incl. `.git`).
- Excluded: tor-data, proxy.env, logs, history-archive, run/inside.sh.
  **Not excluded:** `~/.ssh/*`, OpenCode auth (`~/.local/share/opencode/auth.json`
  and equivalents under home/Debian rootfs), project `.env*` at any depth,
  `.git/config` (may embed credential URLs), `config.env`, `bridges.txt`
  (bridge lines are secrets — also copied into `torrc`, which is snapshotted),
  `opencode.json.bak`/`global-opencode.json.bak` (may contain inline apiKey),
  `config.env.bad-*`, git credentials, `.npmrc`, browser/npm tokens in rootfs.
- Scenario: `/sdcard` is FUSE shared storage. Any app with storage/media
  permission, any USB/MTP connection, any other Android user/profile, and
  anyone with the unlocked phone can read `system.tar.gz` + `project.tar.gz`.
  `.nomedia` only hides it from galleries. `vault_status` warns (run.sh:688)
  but the snapshot is automatic (first install + weekly), so exposure is default.
- Patch (choose, in order of strength):
  1. Encrypt before writing to /sdcard (e.g. `age`/openssl AES-256-GCM) with a
     key derived from a user passphrase or a recovery key shown once; store
     only ciphertext + salt in vault. Key must NOT live only in app-private
     storage or uninstall-restore breaks — document that tradeoff to Arsham.
  2. Interim minimum: exclude the worst paths even at cost of re-login:
     `--exclude='home/.ssh' --exclude='**/auth.json' --exclude='home/.opencode-apk/bridges.txt' --exclude='home/.opencode-apk/torrc' --exclude='home/.git-credentials' --exclude='home/.npmrc' --exclude='home/.netrc'`
     and project-sync excludes mirroring backup_cmd. State clearly in
     `vault_status`/success screen that vault = private, unencrypted.
  3. Never put `project.tar.gz` secrets on sdcard unencrypted while
     backup/export carefully exclude them — inconsistency misleads the user.

### C2. [PROVEN] Vault integrity ≠ authenticity: planted archive = code execution on restore
- Where: run.sh:571-578 (`vault_verify`: gzip + sha256 file *stored next to
  the archive*), 589-613 (`vault_restore` extracts `-xzpf` over
  `$FILES_ROOT`, only run.sh/inside.sh excluded), 704-723 (first install
  **auto-restores** if `installed` marker missing), 1713-1732 (restore system).
- Scenario: anyone/anything that can write `/sdcard/.opencode-cli` (C1 writers)
  replaces `system.tar.gz` **and** recomputes `system.sha256`. Restore then
  overwrites `usr/bin/*` wrappers, `~/.bashrc` (auto-launch hook), the OpenCode
  binary in the rootfs, `torrc`, `config.env` → persistent RCE as the app user
  on next launch. Also TOCTOU: verify, `tar_members_safe`, and extract each
  re-open the sdcard path, so the file can be swapped between check and use.
- Patch:
  - Authenticate: HMAC-SHA256 or minisign/age-sign with a key that is **not**
    in the vault (app-private key + exported recovery, or passphrase-derived).
    Refuse auto-restore of unauthenticated archives; require explicit
    `opencode-restore` + confirmation for legacy unsigned vaults.
  - Copy archive to app-private staging first, verify+extract the *copy*:
    `cp "$src" "$STATE/restore-stage.tar.gz"` then all checks on the copy.
  - Extract to a staging dir, allowlist top-level `usr/`+`home/` only, reject
    links/devices/setuid (C3), then swap; keep pre-restore backup (H5).

### C3. [PROVEN] `tar_members_safe` bypasses (path traversal via links)
- Where: run.sh:580-587; used by vault/project restore and import tar
  (655, 1718, 1748). Extraction is `tar --no-same-owner -xzpf` (609, 669,
  1723, 1749) — `-p` preserves modes incl. setuid bits where the FS allows.
- Bypasses in the two greps:
  1. Symlink target check `' -> (/|\.\./)'` only catches targets *starting*
     with `/` or `../`. `link -> x/../../escape` and `link -> a/b/../../../x`
     pass, then a later member `link/pwned` writes outside the dest.
  2. Hardlinks are never checked (`tar -tv` prints `name link to target`;
     no ` -> `), so `home/x link to /data/.../file` / `../../` escapes.
  3. Member names containing newlines break line-based grep (a name
     `a\n../evil` style split can hide the traversal segment from `^/` and
     `(^|/)\.\.(/|$)` matching on the reassembled lines).
  4. Device/fifo members and setuid/setgid modes are not rejected.
  5. `list="$(tar -tzf)"` loads whole listing in memory (zip-bomb-ish DoS on
     huge member counts) and a truncated listing on error is treated via
     `|| return 1` only if tar exits nonzero.
- Patch: validate with a real parser before extraction, e.g. python3 tarfile
  (available in Debian; on host fall back to strict grep + `--delay-directory-restore` is NOT sufficient):
  ```python
  import tarfile,sys,posixpath
  tf=tarfile.open(sys.argv[1],'r:gz')
  for m in tf.getmembers():
      n=posixpath.normpath(m.name)
      if m.name.startswith('/') or n=='..' or n.startswith('../'): sys.exit(1)
      if m.isdev() or m.isfifo(): sys.exit(1)
      if m.issym() or m.islnk():
          t=posixpath.normpath(posixpath.join(posixpath.dirname(n), m.linkname)) \
            if not m.linkname.startswith('/') else None
          if t is None or t=='..' or t.startswith('../'): sys.exit(1)
      if m.mode & 0o6000: sys.exit(1)
  ```
  Plus extract with `--no-same-owner --no-same-permissions` (drop `-p`) and
  re-check that no extracted symlink points outside dest before use.
  Same validator for import zip (H5).

### C4. [PROVEN] Imported/restored `.git` executes on next auto-commit
- Where: run.sh:1734-1762 (`import_cmd` `cp -a "$src"/. "$PROJECT"/` incl.
  `.git`), 651-670 / 1716-1724 (project restore incl. `.git`),
  1521-1568 (`project_auto_commit`: `git status/add/commit` in `$PROJECT`).
- Scenario: a shared/malicious backup zip containing `.git/hooks/pre-commit`,
  `.git/config` with `core.fsmonitor=<cmd>` or `core.sshCommand`, or
  `.gitattributes` filter drivers → `git status` (fsmonitor) or `git commit`
  (hook) runs attacker code automatically at app exit/launch checkpoint,
  no user action. Imported `opencode.json` with MCP/plugin `command` entries
  is the same class on OpenCode launch [RISK, depends on OpenCode config].
  Related: `ensure_gitignore_safety` (1511-1519) and inside.sh init_project
  append to `$PROJECT/.gitignore` following symlinks — a planted symlink
  `.gitignore -> ~/.bashrc` gets appended to (corruption/injection).
- Patch:
  - On import/restore: delete `$PROJECT/.git/hooks/*` (except samples) and
    strip dangerous config keys, or exclude `.git` entirely on import
    (backup/export already exclude it — import should match).
  - Harden every git call in run.sh:
    `git -c core.fsmonitor= -c core.hooksPath=/dev/null -c core.sshCommand= -C "$PROJECT" ...`
    and export `GIT_CONFIG_NOSYSTEM=1` is not enough (local config is the vector).
  - Before appending to `.gitignore`, require `[ -f "$gi" ] && [ ! -L "$gi" ]`
    else replace symlink with a regular file.

### C5. [PROVEN] TOR_FAIL_CLOSED is bypassed by inside.sh and other modes
- Where: run.sh:2109-2119 (fail-closed only in `auto|run` when
  `setup_new_ip` returns nonzero); inside.sh:412-430 (`apply_proxy`: invalid
  proxy.env or dead 9080 → prints "direct connection" and continues; inside.sh
  never reads TOR_FAIL_CLOSED); run.sh:2129-2132 (`shell` mode: proxy removed
  if Tor dead, then shell direct); `update|tools|version` always direct
  (by design for installs, but leaks real IP to opencode.ai/apt — see M2).
- Scenario: user sets TOR_FAIL_CLOSED=1. Tor dies between setup_new_ip and
  apply_proxy (or 9080 is taken by another local app, H4), or user opens
  `linux` shell → traffic goes direct with real IP, only a one-line notice.
  The setting promises "not launching with your real IP"; it does not hold.
- Patch: inside.sh reads TOR_FAIL_CLOSED from config.env (same whitelist grep
  as UPDATE_CHECK, inside.sh:46-51) and `apply_proxy` returns nonzero /
  exits when fail-closed and proxy missing/invalid/dead, except explicit
  `direct` mode which must pass an explicit env flag from run.sh
  (`OPENCODE_DIRECT_OK=1`). Apply same gate to `shell`.

## HIGH

### H1. [PROVEN] "New IP" can be same IP / avoided country / unverified — still claims success
- Where: run.sh:1087-1157 (`setup_new_ip`), 1369-1395 (`rotate_ip_inner`),
  1302-1323 (`ip_check`).
- Defects:
  1. After the 4-try loop, only `[ -z "$ip" ]` fails. Same-as-last IP,
     `GEO_CC == IP_AVOID_COUNTRY` (IR), or geo-lookup failure all still
     write proxy.env, update `last-exit-ip`, log "🌍 New public IP" and
     return 0 (1125-1156). Loop break conditions are advisory only.
  2. Exit IP is never compared with `direct_ip` at launch (only in manual
     ip-check). A hijacked/misconfigured local SOCKS that returns the real
     IP passes if it differs from last-exit and geo is non-IR.
  3. Verification uses SOCKS 9050, but OpenCode uses HTTP tunnel 9080 —
     9080 is never verified to be Tor (apply_proxy only TCP-connects).
  4. Daemon rotation: NEWNYM may succeed but verification fail (IR exit /
     geo down) → new connections already use the bad exit while
     `last-exit-ip`/status still show the old good one. False assurance.
  5. `ip_check` prints "DNS: resolved through Tor, no local leak" (1316) —
     false in general (M2).
- Patch: make break conditions the acceptance conditions; on exhaustion
  return 1 (letting TOR_FAIL_CLOSED decide) or explicitly log
  "IP NOT rotated / country unverified" and do not update last-exit-ip.
  Compare `ip != direct_ip` (cache direct IP once). Verify through the HTTP
  tunnel too: `curl -x http://127.0.0.1:9080 https://api.ipify.org`.
  Daemon: on failed verification after NEWNYM, mark exit unknown
  (`rm last-exit-ip` / write `unknown`) instead of stale value.

### H2. [PROVEN] Secret-exclusion gaps in backup/export/gitignore/auto-commit
- Where: run.sh:1227-1232 (backup), 1253-1257 (export), 1511-1519 +
  inside.sh:187-194 (gitignore), 1545-1567 (auto-commit excludes + token scan).
  Locally tested: nested `.env`, `*.pem`, `auth.json`, `node_modules` ARE
  excluded at depth; **`.npmrc`, `foo.env`, `opencode.json` are included**
  in backup, export, and git staging.
- Missing everywhere: `.npmrc` (registry authToken), `.netrc`, `.pypirc`,
  `.git-credentials`, `.envrc`, `*.env` (e.g. `prod.env`), `.aws/`, `.ssh/`
  (only `id_rsa*`/`id_ed25519*` — not `id_ecdsa*`, `*.ppk`, `config`,
  `authorized_keys`), `.gnupg/`, `.kube/`, `.docker/config.json`,
  `*.p12`, `*.pfx`, `*.jks`, `service-account*.json`, `firebase-adminsdk*.json`,
  `token.json`/`tokens.json`, `opencode.json`/`.opencode/` (inline apiKey/MCP
  env), `wallet*`, `*.keytab`, `htpasswd`, `.htpasswd`.
- `.env.example` is force-added (1558-1560) — if a real key was pasted into
  it, only the narrow token scan can catch it.
- Token scan (1561-1567) misses: `sk-ant-...` (hyphen breaks `sk-[A-Za-z0-9]{20,}`),
  `github_pat_...`, `glpat-...`, `xox[baprs]-...`, `AIza...`, JWT `eyJ...`,
  `Bearer ...`, generic `api_key=`, `password=`, `aws_secret_access_key`.
  Binary files aren't scanned (`diff -G`); already-tracked/committed secrets
  stay in history forever (unstaging does not purge `.git` objects — the
  comment at 1545 knows this for add, but a secret committed before v2.1
  remains, and is copied to vault project.tar.gz incl. `.git`).
- Patch: one shared pattern list used by backup/export/gitignore/auto-commit
  adding at least: `.npmrc .netrc .pypirc .git-credentials .envrc *.env
  .aws/ .ssh/ .gnupg/ .kube/ *.p12 *.pfx *.jks *service-account*.json
  firebase-adminsdk*.json token*.json .docker/`; expand token regex:
  `sk-(ant-)?[A-Za-z0-9_-]{20,}|ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|glpat-[A-Za-z0-9_-]{20,}|xox[baprs]-[A-Za-z0-9-]{10,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{35}|eyJ[A-Za-z0-9_-]{10,}\.eyJ|-----BEGIN [A-Z ]*PRIVATE KEY-----`
  and scan staged file *names* against the pattern list as a second gate.
  Warn in backup/export output that excludes are best-effort.

### H3. [PROVEN] Download integrity: optional checksum, unauthenticated sums, unpinned installer
- LXC Debian: run.sh:850-866. If `SHA256SUMS` fetch fails or `want` is empty,
  verification is silently skipped and the rootfs is accepted on `xz -t`
  alone. Sums come from the same origin over HTTPS with no GPG check
  (linuxcontainers publishes signed sums) and that curl lacks
  `--proto-redir '=https'` (850). Resume (`-C -`) + checksum-mismatch retry
  is good; fail-open is not.
- Bundled rootfs: run.sh:805-814 extracts `$STATE/debian-rootfs.tar.xz`
  with no checksum and no `tar_members_safe` — whoever can write STATE
  (Debian root/OpenCode processes share home) plants a rootfs.
- Docker Hub `debian:12` via proot-distro (818) and final retry (885):
  integrity depends entirely on proot-distro; not verified here [RISK].
- OpenCode installer: inside.sh:318-331. HTTPS + download-then-exec +
  shebang/size check is good, but the SHA256 is only *logged*, never pinned
  or compared; the installer then downloads the binary — whether it verifies
  a checksum/signature is outside this code [RISK]. This is remote-code-exec
  trust in opencode.ai on every update, as root-in-proot with shared home.
  `latest_version` curl (287) lacks `--proto-redir` (no `-L`, so low impact);
  version string is unsanitized but only compared, not executed.
- Patch: fail closed — `[ -n "$want" ] || { log checksum unavailable; continue; }`;
  add `--proto-redir '=https'` to 850; verify GPG signature of SHA256SUMS if
  keyring available, else pin expected signer fingerprint in code. Checksum
  + members-check bundled rootfs against a hash baked into the APK/scripts.
  For installer: pin/log-and-alert on hash change is weak; prefer verifying
  the downloaded binary against the release SHA256SUMS from the same API if
  published, and document residual trust.

### H4. [PROVEN] proxy.env is sourced; validation allows arbitrary variables
- Where: inside.sh:412-430. Regex `^(export )?[A-Za-z_]+="?[A-Za-z0-9.:/_@%,\[\]-]+"?$`
  permits any variable name: `export LD_PRELOAD=/path/x.so`,
  `export PATH=/tmp/evil:...`, `export BASH_ENV=...`, `export GIT_SSH_COMMAND=...`
  (value charset blocks spaces but not these). STATE is writable by every
  process in the shared home (OpenCode itself, Debian root, project scripts),
  so a project script that writes proxy.env gets code exec in the next
  inside.sh launch *before* OpenCode starts. Fixed ports 9050/9080/9051 have
  no client auth (SOCKS/HTTP): any local app can use the Tor proxy, and if
  Tor is dead another app can bind 9080 and MITM/observe proxy requests
  (apply_proxy only checks TCP connect succeeds).
- Patch: don't source; parse whitelist exactly like config:
  only the 8 known keys, values must equal `http://127.0.0.1:9080` /
  `socks5h://127.0.0.1:9050` / `localhost,127.0.0.1`, then export them
  explicitly. Verify 9080 speaks Tor by fetching exit IP through it (H1).

### H5. [PROVEN] Restore/import overwrite newer work; no staging; zip-slip/bombs
- project_restore_from_vault (651-670): "newer" = project.tar.gz mtime vs
  system.tar.gz mtime only — live project edits newer than both are
  overwritten. Pre-restore `cp -a` failure is ignored (`|| true`, 665-667)
  and extraction proceeds anyway. No sha256 check here (gzip only).
- vault_restore (589-613) / restore system: extracts over the live tree with
  no pre-backup and no staging; a mid-extract failure (disk full, kill)
  leaves a half-old/half-new usr+home. Free-space gate uses `need/3` (606),
  which can still fill the disk during extract.
- import_cmd (1734-1762): zip check `unzip -l | grep -Eq ' (^|/)\.\./| /'`
  (1744) is fragile (listing-format dependent, misses symlink entries —
  unzip creates symlinks and later entries write through them = zip-slip);
  no uncompressed-size/file-count limit (zip/tar bomb fills disk); merge-copy
  never deletes files removed in the backup, so "restore" is not a restore;
  imported symlinks pointing outside project persist (then auto-commit,
  backup, vault copy them). Tar import uses tar_members_safe (C3 bypasses).
- Patch: extract to `$STATE/import-stage.$$` (already staged — validate
  there: reject symlinks/hardlinks escaping stage, cap total uncompressed
  size e.g. 4× archive or free-space check), mandatory pre-restore backup
  (`cp -a ... || return 1`), then rsync/swap; for project restore compare
  archive mtime against newest file mtime in live project and skip/ask if
  live is newer; verify project.sha256 in project_restore_from_vault.

### H6. [PROVEN] Races: auto-commit unlocked, checkpoint kill orphans git, live snapshot
- project_auto_commit has no lock; launch checkpoint runs it backgrounded
  and `kill "$_ckpt"` (run.sh:~2095-2105) kills only the subshell — git/tar
  children keep running and race the exit-time auto-commit/project-sync.
  `index.lock` older than 120s is deleted (1527-1532) even if a slow legit
  git holds it → index corruption. vault_snapshot (locked) tars live
  usr/home while OpenCode/SQLite/auth.json mutate → torn DBs in snapshot;
  `gzip -t` does not detect logical inconsistency. project-sync and
  snapshot use different locks and read the same project concurrently.
- Patch: single `project` lock around auto-commit + project-sync; kill
  checkpoint process group (`setsid` + `kill -- -pgid`) or wait instead of
  kill; only delete index.lock if no git process for the repo is alive
  (`pid_is` style check); snapshot: quiesce note + exclude sqlite `-wal/-shm`
  or use `tar --warning=no-file-changed` handling and verify a manifest.

### H7. [PROVEN] Permissions: no umask, predictable temp files, secret-bearing logs
- No `umask` in either script; only tor-data gets chmod 700. STATE, config,
  proxy.env, state.json, torrc (with bridge lines), session-history.log
  (everything typed in tmux, incl. pasted keys — inside.sh:530 pipe-pane),
  history-archive, installer-hashes.log are default-mode (typically 644).
  App-private storage mitigates other-app access, but every Termux/Debian/
  project process shares the uid/home, and vault copies preserve modes to
  sdcard where they mean nothing.
- atomic_write tmp is `"$dest.tmp.$$"` (run.sh:40, inside.sh:52) — predictable;
  a pre-planted symlink at that path is followed by `cat >`, overwriting the
  symlink target, then `mv` replaces dest. Same pattern: config_cmd tmp
  (1678), backup tmp on sdcard (1223), vault tmp (501, 634), installer tmp
  (inside.sh:321), opencode-prev tmp (313). On sdcard another app can plant
  the symlink (PID guessable/brute-forceable).
- Patch: `umask 077` at top of both scripts; `chmod 700 "$STATE"`; create
  temps with `mktemp "$dest.tmp.XXXXXX"` (O_EXCL) + chmod 600 before write;
  on sdcard, write tmp in app-private dir then copy+rename is impossible
  cross-FS — at least O_EXCL + refuse if tmp is a symlink.

## MEDIUM

### M1. [PROVEN/RISK] Env-override and parser edges
- `OPENCODE_VAULT`, `OPENCODE_FILES_ROOT` (run.sh:275-276), `PREFIX`/`HOME`
  (23-24), `OPENCODE_INSIDE_HOME` (inside.sh:8) are trusted from environment:
  a wrapper/shortcut env can redirect vault snapshot/restore extraction
  (`tar -C "$FILES_ROOT"`) or `rm -rf "$HOME/.cache"/*` to arbitrary paths.
  Acceptable for self-use; dangerous if any intent/shortcut passes env.
  Patch: ignore these unless a debug flag file exists; canonicalize and
  require vault under /sdcard and FILES_ROOT == Termux files dir.
- parse_config: value leading whitespace kept, then sanitizers fix known
  keys; duplicate keys rejected by config_valid but inside.sh UPDATE_CHECK
  grep takes last value (inside.sh:48) — inconsistent if hand-edited.
  config_cmd set uses `grep -vE "^$key="` with whitelisted key (safe).
  bridges.txt: only `^bridge ` lines appended to torrc (1008) — a bridge
  line cannot inject a second directive, but torrc paths interpolate
  `$STATE` unquoted (982-997): newline/space in HOME path = torrc injection.
- write_state_json interpolates `$VAULT`/`$PROJECT` unescaped (1334-1335):
  quote in path breaks JSON (consumers may misparse). Escape or drop paths.

### M2. [PROVEN] Real-IP / DNS leakage by design, overstated claims
- Installs/updates/apt/OpenCode-installer go direct (documented), so
  Termux/Debian mirrors + opencode.ai see real IP on every update check
  (latest_version every 6h, inside.sh:273-296) even with Tor on.
  `direct_ip`/`doctor`/`my-ip`/`wait_online` probe ipify/icanhazip/mirrors
  directly. Inside Debian, resolv.conf is 8.8.8.8/1.1.1.1 (inside.sh:22-24,
  run.sh auto_repair): any tool ignoring proxy env (git ssh, npm, pip,
  Go binaries, DNS lookups by OpenCode subprocesses) leaks DNS + direct
  connections. Proxy env is not a network namespace. Fix claims in
  ip_check/help ("no local leak" → "proxy-aware traffic only") and consider
  routing update checks through Tor when Tor is already running.

### M3. [PROVEN] rm -rf / prune word-splitting and symlink-following deletes
- prune_old_backups (1268-1274) and history-archive prune (~1825):
  `for f in $(ls -t "$dir"/$pat)` splits on whitespace — a backup filename
  with spaces on sdcard makes `rm -f` target path fragments relative to cwd
  (could delete project files). Patch: `find "$dir" -maxdepth 1 -name "$pat" -printf '%T@ %p\0' | sort -z ...` or nullglob array + `ls -t` on array.
- clean/deep_repair `rm -rf "$HOME/.cache"/*` (1283, 1920) and rootfs cache
  (1292): if `.cache` is a symlink to the project, contents are deleted.
  Guard `[ ! -L "$HOME/.cache" ]`. auto_repair lock cleanup `rm -rf "$ld"`
  (1856) on glob `.lock-*`: symlink itself is removed, not target (GNU rm
  without trailing slash) — OK, but verify Termux rm behaves same [RISK].
- ensure_debian `rm -rf .../containers/debian` (798, 823) is fixed-path,
  gated by installed-marker check — good; still add prefix sanity assert.

### M4. [PROVEN] PID-reuse kill races; rotation not serialized with daemon
- start_tor_fresh/stop_ip_daemon re-read pid file and `kill` after
  `pid_is` check (1029-1050, 1475-1495): PID can be recycled between check
  and kill → kills an unrelated same-uid process. Capture pid once,
  re-verify cmdline immediately before kill, prefer control-port
  `SIGNAL SHUTDOWN` for Tor.
- setup_new_ip/new_identity do not take the `ip-rotate` lock that
  rotate_ip_once uses (1356-1367): manual new-ip races daemon rotation;
  `last-newnym` read/write race can defeat rate-limit respect and cause
  silently-ignored NEWNYM with success claimed (compounds H1).
- lock_acquire steal path (67-97): owner between mkdir and pid-write for
  >5s (slow storage) can have its lock stolen, then both proceed.
  Mitigate: write pid via tmp+rename is still racy; increase grace to 30s
  for snapshot/update locks or include boot-id/start-time in pid file.

### M5. [RISK] Injection via filenames / terminal escapes / tmux interpolation
- inside.sh:524-530: tmux session command and pipe-pane interpolate
  `$HOME`/`$STATE` into shell strings; a HOME containing `"`/`$(...)`
  breaks out. Fixed Android path makes this low, but quote with printf %q.
- search_history_cmd (1765-1778) is injection-safe (`grep -F --`) but prints
  raw history incl. ANSI escapes to terminal; same for log lines containing
  GEO_CITY/GEO_COUNTRY from ipapi JSON (958-967, printed 1155, logged to
  ip-history). Strip control chars: `tr -d '\000-\010\013-\037\177'`.
- Auto-commit log prints filenames (1549, 1564) — newline in filename forges
  log lines. Minor; sanitize when logging.

### M6. [PROVEN] Huge-file / bloat gaps
- Auto-commit excludes >50MB files (1547-1553) but unlimited 49MB files and
  already-committed blobs bloat `.git` forever; symlink to a huge file is
  committed as a link (fine) but project_sync tar stores the link while
  backup tar also stores link — restored link may dangle/point at secrets.
- backup/export have no huge-file exclusion → multi-GB shareable archive on
  sdcard, disk fill. project_sync excludes only top-level
  `opencodefiles/node_modules` (635) — nested `*/node_modules` is synced to
  vault every exit; snapshot excludes only `home/opencodefiles/node_modules`
  (531). Patch: `--exclude='*/node_modules'` style patterns + warn >500MB.

### M7. [PROVEN] Java setup (OpenCodeSetup.java)
- Good: scripts/wrappers chmod 0700 (205, 210), atomic rename, sync before
  rename (222-245). Issues: tmp name predictable (`name.tmp.<pid>`, 227) —
  symlink plant in prefix/bin or home followed by FileOutputStream;
  appendHookIfMissing reads `.bashrc` through symlink then rename replaces
  the symlink (breaks user's symlinked dotfile; not a target overwrite);
  concurrent ensure() calls share same tmp path. Patch: createTempFile in
  parent + ATOMIC_MOVE, refuse symlink dest for wrappers.
- Hook auto-runs run.sh from .bashrc/.bash_profile (140-151): anyone who can
  write home dotfiles already has exec — consistent with threat model, but
  note vault restore overwriting .bashrc (C2) lands here.

### M8. [RISK] Misc correctness-with-security-impact
- `exit_ip`/`direct_ip` accept any valid IPv4 from ipify/icanhazip/
  ifconfig.me over HTTPS via Tor — a compromised/MITM'd provider (TLS
  aside) can fake exit IP; multi-provider is first-valid-wins, not quorum.
  Require 2 providers agreeing for fail-closed decisions.
- Tor `NumEntryGuards 2`, `MaxCircuitDirtiness 600` with NEWNYM every 120s:
  rotation is circuit-level; guard persistence is correct Tor hygiene —
  do not wipe tor-data except failure recovery (already the case, 1045-1050;
  note wipe destroys guard state and is triggered by bootstrap failure,
  which an attacker who can block Tor can force → guard-rotation risk).
- `clean_cmd` deletes vault `*.tmp.*` older than 60m only if snapshot lock
  absent (1285-1287) — lock dir presence is not ownership proof; a stale
  lock blocks cleanup forever, a stolen lock allows deleting live tmp.
- Session history + ip-history + backend.log in vault? Excluded from
  snapshot (good) but present in project sync if user copies them in;
  history-archive excluded, session-history.log excluded — verify
  `home/.opencode-apk/history-archive` exclusion pattern matches actual
  path (it does, 529).

## Priority order for v2.2.2 patch
1. C5+H1+H4: fail-closed actually closed; acceptance = verified new,
   non-avoided, non-direct exit via both SOCKS and HTTP tunnel; parse
   proxy.env by whitelist, never source.
2. C3+H5: real archive validator (links/hardlinks/devices/setuid/newlines),
   staged restore/import, mandatory pre-restore backup, zip symlink/size caps.
3. C4: strip/sanitize imported `.git`, harden all git invocations.
4. C1+C2: encrypt vault or at minimum exclude credential paths + HMAC and
   no unauthenticated auto-restore. Needs Arsham decision (passphrase UX).
5. H2: shared secret-pattern list + expanded token scan.
6. H3: fail-closed LXC checksum; bundled-rootfs hash; installer hash pinning.
7. H6+H7+M3+M4: project lock, umask 077, mktemp O_EXCL, prune splitting,
   kill re-verification, rotation lock in setup_new_ip.
8. M2/M5/M6/M7/M8: honest leak claims, escape stripping, nested
   node_modules, Java temp files, provider quorum.
