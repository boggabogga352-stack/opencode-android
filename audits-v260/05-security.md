# 05 — Security / secrets audit (OpenCode APK v2.6.0)

Scope read: `inside.sh` web block (1972–2155), `run.sh` vault/backup/export/checkpoint/git
(971–1660, 2660–2965), `TermuxActivity.java` web overlay (251–330, 540–660, 1280–2250),
`AndroidManifest.xml`, `build_v222.py` cleartext/debuggable gates. No code edited.
Secret scan of `termux-app/app/src/main`: only 2 hits, both variable assignments in
`inside.sh:2086-2087` (env pass-through), no literal secrets in repo.

## Threat model (what actually matters here)

The server is a **remote-code-execution service by design** (the agent runs shell commands
in Debian). Anyone who authenticates to `127.0.0.1:4096` owns the project, the Debian
rootfs, provider keys in `auth.json`, and — via shared home — everything in Termux home.
So the whole security boundary is: (1) bind address, (2) password + pair-code + session
token secrecy, (3) not leaking those into shared storage (`/sdcard` vault/backups),
logs, history, or to other local processes/apps. Android app sandbox protects
`$HOME/.opencode-apk` (STATE) from other apps; **nothing protects localhost TCP** —
any app with INTERNET permission can connect to `127.0.0.1:4096`.

## Already good (keep, don't regress)

- `WEB_HOST="127.0.0.1"` constant; fallback `serve --hostname "$WEB_HOST" --port "$WEB_PORT"`
  explicit (inside.sh:1972, 2089); managed service hostname/port/password are set when
  config differs, and a failed `service set` fails closed into fallback after 2 tries
  (2044–2055, 2122).
- Password: 24 bytes `/dev/urandom` → 48 hex chars (~192 bit), `atomic_write` (mktemp
  O_EXCL + chmod 600 before rename), `umask 077` both scripts, STATE `chmod 700` in
  run.sh, pair file chmod 600, never logged (grep: no log/ui/Logger line prints password
  or pair code), `web_health` passes password via curl config **stdin**, not argv (1997–2002).
- Vault/project-sync/backup/inside-export exclude `web-password`, `web-pair-url`,
  `auth.json*`, `.env*`, keys, `.ssh` etc. with wildcard + explicit patterns; restore
  also excludes web-password/pair so an old vault can't resurrect them (run.sh:1052–1119,
  1262–1265, 1373–1374, 2692, inside.sh:2350). `session-history.log`, `backend.log`,
  `install.log`, `history-archive` excluded from system snapshot.
- WebView: no `addJavascriptInterface` (no JS bridge at all), file/content access off,
  file-URL access off, geolocation off, SSL errors cancelled (never proceed),
  `allowBackup="false"`, debuggable=false gate in build. Pair code not persisted by Java
  (only its mtime in MODE_PRIVATE prefs). WebView data (`app_webview/`) is outside
  `usr`+`home`, so vault snapshots never contain the localStorage token/cookies.
- Git auto-commit: hardened git config, secret filename excludes **before** `git add`,
  token-shape content scan, `.git` sanitization on restore (run.sh:1309–1335, 2840–2928).

## Findings, ranked

### S1 HIGH — Origin is not pinned: password can be sent to the wrong local server
`isLocalWebUrl()` (Java:1343) accepts **any port**, `localhost`, `::1`, and https.
`loadWebUrl()` (1710–1735) attaches `Authorization: Basic …` to whatever URL it is
given with no origin check, and `onReceivedHttpAuthRequest()` (1947–1966) answers
**any** host/realm challenge with the web password — including a subresource or a
redirect target. `web_health()` accepts any HTTP 200 from `:4096` as "our server".
Attack: another app (or a leftover process) binds `127.0.0.1:4096` before the managed
service starts (cold boot, service crash loop, user force-stop). Watchdog health-checks
it (sending Basic credentials), Java loads it with the Authorization header, and the
squatter harvests the persistent password → full agent access later, at leisure.
Same hole via a tampered/stale `web-ready`/`web-pair-url` pointing at another local port.
**Fix (no flow change):** pin one exact origin everywhere —
`scheme=http && host=127.0.0.1 && port=4096 && userInfo==null` — in `isLocalWebUrl`,
and re-check it inside `loadWebUrl` before adding the header and inside
`onReceivedHttpAuthRequest` (cancel otherwise). In `web_health`, also require an
unauthenticated probe to return 401 and the authed `/api/info` body to contain an
expected marker field; a squatter returning blanket 200 then fails health and the
watchdog keeps retrying/falls back instead of publishing ready. Add a bind check after
service start: parse `/proc/net/tcp{,6}` for `0100007F:1000` (127.0.0.1:4096) and fail
if `00000000:1000` (0.0.0.0) is listening — that is the on-device proof of localhost-only.

### S2 HIGH — Vault is plaintext on shared storage and likely contains a second copy of the password
`/sdcard/.opencode-cli/system.tar.gz` is readable by any app with storage access
(run.sh itself warns, 1448–1452). Exclusions cover `web-password`/`web-pair-url` by
name, but `web_service_configure` stores the same password **inside OpenCode's own
service config** (wherever `opencode service set password` persists it — not in this
repo, must be located on device), and the snapshot includes all of `home` + rootfs
`root/` except the listed patterns. If that config file is named e.g. `service.json`
under `.config/opencode/` or `.local/share/opencode/`, it is in the vault in plaintext.
Same exposure class: `.config/opencode/opencode.json*` (provider `apiKey` values are
common there), `.local/share/opencode/` session DB/storage (conversations, possibly
server-side session tokens), project `.git` objects. **Fix:** on device, find every file
containing the password (`grep -rl` with the value read from `web-password`, print
filenames only) and add those paths + `*/.config/opencode/*`, `*/.local/share/opencode/*`
(or at least `*.db*`, `storage/`) to vault + project-sync exclusions; then add a
post-tar gate in `vault_snapshot`: `tar -tzf` listing must not match
`web-password|web-pair|auth\.json|service.*\.json` or the snapshot is discarded.
Longer term: encrypt the vault (age/passphrase) — already a known open decision; until
then treat exclusion completeness as the control. Note existing vaults on the phone may
already contain the copy: after fixing, force one fresh snapshot and rotate the web
password once (delete `web-password`, restart) so any leaked copy is worthless.

### S3 MED — Pair link outlives redemption; pair/password URL persists in WebView history
Java never deletes `web-pair-url` after a confirmed pair; it sits in STATE until the
watchdog restarts/traps (inside.sh:2114, 2144). If the code is not strictly one-time
(unverified — see S4), anyone/anything with same-uid access (the agent shell itself,
a future plugin) can redeem it again. The loaded `#pair=CODE` (and fallback
`?password=…`, which is the **persistent password in a URL**) also enters WebView
history/back-stack and the `saveState` Bundle (Java:647, restored 1569), so Back can
revisit it and it survives process death in saved state. Identity is mtime-only:
a pair file rewritten within the same mtime tick as the confirmed one is treated as
already-paired forever (stuck connect page), and `pairedPairMtime` never expires.
**Fix:** on `onWebPageConfirmed`, delete `web-pair-url` (Java) and `clearHistory()`
once; skip `saveState` (or strip) when current URL `isPairUrl`; store a SHA-256 of the
pair URL in prefs instead of mtime for identity; watchdog: if pair file still exists
unconsumed after ~120 s, delete + republish a fresh code (bounds code lifetime even
when the app is backgrounded). Fallback `?password=` form: keep only if truly needed
for old binaries; it puts the long-lived password in history/logs of the server —
prefer failing to the loading screen with a repair hint over password-in-URL.

### S4 MED — Localhost exposure to other apps: strong password, unknown pair/token parameters
Any app can TCP-connect to 127.0.0.1:4096, fingerprint the service, DoS it, squat the
port (S1), and online-guess credentials. Password guessing is hopeless (~192 bit).
Unknowns that decide the rest, **not verifiable from this repo — probe the real binary**:
pair-code length/entropy (code accepts ≥8 chars, inside.sh:2061 — if codes are short,
online guessing + no rate limit is the weakest link), code expiry/one-time-ness,
session-token lifetime/revocation, cookie attributes (SameSite/HttpOnly), CORS
(`Access-Control-Allow-Origin`), and Host-header validation (DNS rebinding: a website
whose name resolves to 127.0.0.1, or plain cross-site fetch to 127.0.0.1 from a browser/
WebView — with cookie auth and no SameSite, a malicious page could drive the API;
CORS would block reading responses but not blind state-changing requests).
**Fix/probe matrix (one device session, curl from inside Debian + a second app/browser):**
unauth `GET /api/info` → 401?; wrong pair code ×20 → rate-limited/locked?; reuse a
redeemed code → rejected?; `Origin: https://evil.example` preflight + simple request
with cookies → ACAO/ACAC headers?; `Host: evil.example` → rejected?; cookie flags via
`/auth/connect` response headers. Mitigations available regardless: S3 code-lifetime
bounds, rotate web password on each cold start (watchdog already reconfigures service
+ republishes pair each launch, so rotation is nearly free — verify token invalidation
doesn't break the SPA, pair is fresh anyway), and never widen bind/CORS for convenience.

### S5 MED — External-intent and download handling accept any scheme
`shouldOverrideUrlLoading` (1932) and the `DownloadListener` (1500) fire
`ACTION_VIEW` for **any** non-local URI: `intent://`, `file://`, `content://`,
`market://`, `tel:`, custom app schemes. Page content is agent/model-influenced
(markdown links in chat), so a crafted link can launch arbitrary apps/intents.
**Fix:** allowlist `https`, `http`, `mailto` only; drop everything else silently.
For downloads, same allowlist (handle `blob:`/`data:` in-page if the SPA needs export,
don't intent them out). Local navigation stays pinned per S1.

### S6 MED — WebView settings broader than the local UI needs
`setAcceptThirdPartyCookies(true)`, `MIXED_CONTENT_COMPATIBILITY_MODE`,
`setSafeBrowsingEnabled(false)`, `setJavaScriptCanOpenWindowsAutomatically(true)`,
`setDatabaseEnabled(true)`, media autoplay (1465–1496). The page is same-origin http
on localhost; mixed-content compatibility only helps an https embed load http
subresources (i.e. reach the local server) — set `MIXED_CONTENT_NEVER_ALLOW`
(local http page + http subresources is not mixed content, so the SPA is unaffected;
verify SSE/assets on device). Third-party cookies off, safe browsing back on
(test localhost isn't interstitialed), JS window-open off (`supportMultipleWindows`
already false; external links go through S5 path), database off if SPA doesn't need
WebSQL/IndexedDB-off switch (test — DOM storage must stay **on**, token lives there).
Cookie flush on pause/finish/confirm is correct and needed; keep.

### S7 MED — DOM connect-check misses the current failure page and can false-confirm
Check looks only for `Connect to a server` (1866); the device screenshot shows
**"No OpenCode server found / opencode serve --service"**, which contains neither that
string nor emptiness → confirmed as "real app", overlay lifts on the error page
(the reported v2.5.0 bug). Conversely, empty DOM after 8 tries also confirms
(1888–1895), and chat content containing the connect string could trigger re-pair.
**Fix:** match a set of failure strings (`Connect to a server`,
`No OpenCode server found`, `Couldn't load mobile navigation` as a warning sign),
require a positive app marker before confirming (composer/nav element or known
route), and on timeout keep the overlay with a repair/retry action instead of
confirming. Text checks are a UX gate, not a security boundary — S1 pinning is.

### S8 LOW — Password in argv/environ in two places (same-uid only, document or remove)
`service set password "$WEB_PASSWORD"` (2053) puts it in `/proc/<pid>/cmdline`;
fallback exports it in environ (2086–2087). Other apps can't read these (hidepid /
uid isolation), but any same-uid process can — including the agent's own shell, which
can already read `web-password` directly, so no privilege is gained. Still: it also
lands in `session-history.log` if ever echoed by a wrapper, and `service get password`
prints it to a pipe. Check if the CLI accepts password via env/stdin/file; if yes use
it, if no, keep (already only-on-change) and note as accepted. Related: `web_password`
accepts any existing ≥16-char file content — a weak or quote-containing value breaks
curl-config parsing (config injection via `"`/newline in the stdin config, 2001).
**Fix:** validate existing password against `^[A-Za-z0-9_-]{32,}$`, else regenerate
(and reconfigure service); same for the weak time/PID/RANDOM fallback path — fail
closed instead of minting a guessable password if `/dev/urandom`+`od` are missing.

### S9 LOW — Exclusion lists drift between the five archive paths
Host `export_cmd` zip (run.sh:2730s) lacks `web-password`/`web-pair-url` patterns that
inside-export has (inside.sh:2350); git auto-commit excludes lack `web-*`,
`opencode.json*`, `.opencode/` (project config with keys gets committed, then
project-sync ships `.git` to the vault); content scan misses `#pair=…`/`?password=…`
shapes. STATE files aren't in the project today, so this is defense-in-depth against
the agent/user copying them in. **Fix:** one shared pattern list applied in vault,
project-sync, backup, both exports, gitignore-safety, git excludes; add content-scan
regex `pair=[A-Za-z0-9_-]{8,}|[?&]password=`. Checkpoint (`stage_checkpoint`,
1527–1578) is clean: only downloads, `config.env` (whitelist keys, parsed never
sourced), markers — no secrets; keep it that way (never add STATE wholesale).

### S10 LOW — App-wide cleartext + inherited Termux permissions
`usesCleartextTraffic="true"` is app-global (manifest + build_v222 AXML patch), so any
http URL the app/WebView touches is allowed, not just localhost. Proper fix is a
`networkSecurityConfig` permitting cleartext only to 127.0.0.1 — but that needs a new
resource + manifest attribute through the surgical build (R-ID risk); S1+S5 pinning
makes the residual risk small. Schedule it only if the build gains a safe resource
path; do not hand-patch arsc for this. `MANAGE_EXTERNAL_STORAGE`, `READ_LOGS`,
`SYSTEM_ALERT_WINDOW` etc. are inherited Termux surface — don't add more for v2.6.0;
the vault design is what requires storage access.

### Token in localStorage (assessed, accept with S3/S4)
Origin-bound to `http://127.0.0.1:4096`; other apps/origins can't read it; not in
vault/backup (`app_webview` outside snapshot roots); `allowBackup=false`;
debuggable=false so no `run-as` extraction. Residual: any XSS in the SPA = token =
full agent shell — but the SPA is the agent UI, so this is inherent to the product;
password rotation (S4) should invalidate tokens server-side (verify). No JS bridge
exists to abuse. `FLAG_SECURE` is **not** recommended (breaks screenshots user wants).

### Repair-request file (proposed design — safe if built exactly like this)
No such mechanism exists yet (grep: none). If v2.6.0 adds Java→script signalling:
fixed filename in STATE (700), Java writes **one enum word** from a hardcoded set
(`re-pair`, `restart-server`, `repair`) via tmp+rename, mode 600. Scripts: read first
line, `case` whitelist, **delete before acting**, ignore if mtime >60 s old or a
cooldown stamp is fresh (rate-limit, no repair loops), never `eval`/`source`/interpolate
the content into a command, reject symlinks (`[ -f ] && [ ! -L ]`). Threat check: only
same-uid writers can create it and the agent shell is already same-uid, so it grants
no new privilege; the real risks are loop/DoS and future content creep — the enum +
consume + cooldown design closes both. Never put pair codes/passwords in it.

### Rename / relabel (assessed)
Safe: change only the label strings — `TERMUX_APP_NAME` entity in
`res/values/strings.xml:5` + `manifestPlaceholders.TERMUX_APP_NAME` in
`app/build.gradle:56` (application_name, shared_user_label, permission labels derive
from it), plus shortcut labels. Through the surgical build this is an arsc string
edit: keep the new name ≤ old length or rebuild resources properly and re-run the
R-ID/arsc gates — a length-changing string-pool patch is exactly the v2.2.1 failure
class. **Never change** package name, `sharedUserId`, `TERMUX_PACKAGE_NAME`,
provider authorities, or signing cert: that orphans all app data, the vault-restore
path, RUN_COMMAND permission, and install-over updates. New name must not imply
official OpenCode endorsement beyond current usage.

## Priority fix list for v2.6.0 (in order)
1. S1 origin pinning (Java ×3 sites + health marker/401 + bind check).
2. S2 locate service-password copy, extend vault exclusions + tar-listing gate,
   fresh snapshot + one password rotation.
3. S7 DOM failure-string set + positive marker (fixes the screenshot bug) with S3
   pair-file delete-on-confirm + clearHistory + hash identity.
4. S5 scheme allowlist; S6 WebView tightening (test each toggle on device).
5. S4 probe matrix against real binary; decide cold-start password rotation.
6. S8 password format validation; S9 unify exclusion lists; repair-file per design above.
