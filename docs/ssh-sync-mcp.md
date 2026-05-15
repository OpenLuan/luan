# ssh_sync MCP tool

`ssh_sync` is an rsync-based directory sync built on top of the builtin ssh
MCP transport's existing ControlMaster session. It is a sibling of
`ssh_upload` / `ssh_download` (which remain scp-based) and is intended for
cases where scp's `-r existing-directory` nesting behavior causes trouble.

## Default resume and replacement limits

**Use `ssh_sync` first for file and directory transfers in either direction. Only fall back to `ssh_upload` / `ssh_download` when sync cannot be used**, for example when either host lacks rsync, the remote only permits scp, or the operation specifically requires scp semantics. A sync timeout is normally a reason to retry sync, not to switch to scp. These compatibility tools remain available; sync is not an exact semantic replacement.

Every sync passes `--partial-dir=.luan-rsync-partial`. Unfinished files are saved under this relative directory on the **receiver** (remote for push, local for pull). Retry with the same source, destination and contents options: rsync verifies and reuses retained blocks as a delta basis, rather than blindly appending at an offset. The final target is not modified in place; an existing completed target stays intact until replacement completes. Successful transfers remove their partial files.

`.luan-rsync-partial` is a reserved directory name, excluded from transfer and protected from normal `--delete`; do not use it for application data or let untrusted users write there. Keep receiving directories private. Partial data consumes receiver disk space until retry succeeds or you explicitly remove it (which discards resume progress). Do not run concurrent transfers to the same target. Source changes are handled by rsync's normal delta verification; its unchanged-file quick check is still based on size/mtime, not an unconditional checksum of all files.

Timeout still stops the transfer rather than creating an attachable task. At the configured wait cap (default/max 270 seconds), sync signals the rsync leader with SIGINT, leaving the SSH child/pipes open for up to **2 additional seconds** of cleanup, then forcibly closes remaining processes. This improves partial retention for ordinary interruption/timeout; SIGKILL, crashes, inaccessible/full disks, or removal of partial files cannot guarantee resume. `ssh_attach` only applies to background commands from `ssh_exec`, not sync. No `--inplace`, `--append` or `--append-verify` is enabled.

The options target rsync 2.6.7/3.x and contemporary macOS openrsync; openrsync and rsync 3.2.8 were exercised, not legacy 2.6.7. Availability is probed remotely, not a complete feature negotiation; an older/custom implementation that rejects these flags returns its diagnostic rather than silently disabling resume.

## When to use which

| Need | Use |
|------|-----|
| File transfer or directory copy, including a one-shot copy | **`ssh_sync` first** (`push` / `pull`) |
| Resume an interrupted sync | **Retry `ssh_sync` with the same paths/options** |
| Sync a directory's **contents** into an existing destination (no basename nesting) | **`ssh_sync` with `contents=true`** |
| Incremental re-sync (only changed files) | **`ssh_sync`** |
| Also remove destination files absent from the source | **`ssh_sync` with `delete=true`** (requires the slug's `ssh` Unrestricted scope) |
| Sync cannot be used: missing rsync, scp-only remote or specifically required scp behavior | `ssh_upload` / `ssh_download` fallback |

## scp vs rsync semantics recap

The reason `ssh_sync` exists at all is that scp's `-r` has a long-standing
UX trap:

```
scp -r src/service remote:/dst/service
```

* If `/dst/service` does **not** exist on the remote → result is
  `/dst/service/a.txt` (flat).
* If `/dst/service` **already** exists on the remote → result is
  `/dst/service/service/a.txt` (basename nested one level deeper).

This is documented standard OpenSSH behavior (and mirrors `cp -r`). It is
not a bug in `ssh_upload`; `ssh_upload` is a thin pass-through to scp.

`ssh_sync` offers rsync's trailing-slash control instead:

```
ssh_sync direction=push local_path=src/service remote_path=/dst/service contents=true
```

Behaves like `rsync -a src/service/ host:/dst/service/` — the contents of
`src/service` land directly under `/dst/service`, no basename nesting,
regardless of whether `/dst/service` already exists.

## Arguments

| Name | Type | Default | Notes |
|------|------|---------|-------|
| `direction` | `"push"` \| `"pull"` | required | push = local → remote; pull = remote → local |
| `local_path` | string | required | sandbox-relative path |
| `remote_path` | string | required | absolute or home-relative on remote |
| `contents` | bool | false | if true, append `/` to source to copy the directory's contents instead of the directory itself |
| `delete` | bool | false | **destructive** — see scope below |
| `dry_run` | bool | false | adds `-n`: show what would change |
| `preserve` | bool | true | `-a` when true; `-rltD` when false (drops perms/owner/group; retains times, symlinks, devices and special files) |
| `timeout` | number | 270 | seconds, capped at 270 |
| `session_id`, `host`, `service_connection_id`, … | | | same as `ssh_upload` |

## `delete=true` is behind a scope

`--delete` is destructive — it removes files from the destination that are
not present in the source. Because this is one of the easiest ways to lose
data by accident, it is gated behind a slug-level **Unrestricted scope**.

To enable it for a given site:

1. Click the shield icon (**Permission and status**) next to the site title.
2. Under **Unrestricted scopes**, tick **SSH --delete**.
3. Click **Save**.

Behavior:

* `delete=false` (default) — works for all slugs that have the ssh MCP
  transport granted. No scope needed.
* `delete=true` without the scope — the handler rejects the call with a
  message pointing at the shield panel. No session is opened, no network
  traffic.
* `delete=true` with the scope — the call proceeds and passes `--delete`
  to rsync.
* `delete=true` in a workspace with the global `SANDBOX_UNRESTRICTED=1`
  env — proceeds (same precedence as other scopes).

Both `direction=push` and `direction=pull` honor the same scope: a push
--delete removes orphan files on the remote, a pull --delete removes
orphan files locally — both are destructive.

## Session reuse and auth

`ssh_sync` reuses the existing SSH ControlMaster that `ssh_test` /
`ssh_exec` / `ssh_upload` already open per session. Specifically it
spawns:

```
rsync -a -h --stats --partial-dir=.luan-rsync-partial --exclude=.luan-rsync-partial/ \
  -e 'ssh -S <control_path> -o ControlMaster=no -o BatchMode=yes ...' \
  <src> <dst>
```

The ssh child reuses the authenticated master socket, so there is no
re-auth, no askpass, no password/passphrase re-prompt. If the master is
not alive it is lazily (re-)established the same way `ssh_upload` does.

The implementation lives alongside the other handlers in
`mcp_client_ssh.lua`:

* `probe_remote_rsync(client, conn, sess)` — one-shot `rsync --version`
  check over the master; result cached on `sess.rsync_probed`.
* `rsync_ssh_cmd(conn, control_path)` — builds the `-e` string.
* `tool_handlers.ssh_sync(client, args)` — the handler itself.

## Remote prerequisite

The remote host must have `rsync` on `PATH`. If it does not, the handler
returns:

```
remote rsync not found; install rsync on remote or use
ssh_upload/ssh_download (scp semantics)
```

Most Linux distros and macOS have rsync preinstalled; sftp-only shells
and some stripped containers do not.

## Reproducing the standard scp-vs-rsync behavior

The behavior differences above have been verified live against a Linux
host (`arm1` service connection) via the QA app on port 8081. The real
matrix (both ends tested with ssh_sync at 2026-10-10):

| local | remote dst pre-exists | `ssh_upload` (scp -r) | `ssh_sync contents=false` | `ssh_sync contents=true` |
|---|---|---|---|---|
| `src` | no  | **flat** `dst/a.txt` | **nest** `dst/src/a.txt` | **flat** `dst/a.txt` |
| `src` | yes | **nest** `dst/src/a.txt` | **nest** `dst/src/a.txt` | **flat** `dst/a.txt` |

Also:

* `pull direction=pull contents=true remote_path=/data local_path=pulled`
  → `pulled/x.txt, pulled/sub/z.txt` (no `data/` nesting).
* `pull direction=pull contents=false remote_path=/data local_path=pulled`
  → `pulled/data/x.txt, pulled/data/sub/z.txt` (nested under `data/`).

Key takeaways:

* **scp** nests the source basename only when the destination already
  exists, which is the long-standing UX trap behind the original
  "service inside service" bug — flat vs nest depends on remote state.
* **rsync without a trailing slash** (`contents=false`) always nests the
  basename, regardless of destination state. More predictable than scp.
* **rsync with a trailing slash** (`contents=true`) always lands the
  source's contents directly in the destination. This is the mode you
  want for predictable deploys.
* Trailing slash on `remote_path` is irrelevant (rsync looks at the
  source side).

## Tests

`tests/test_ssh_sync_resume.lua` is a pure isolated test of the real handler with mocked process/filesystem dependencies. It covers push/pull defaults, contents/file paths, preservation, dry-run, delete scope rejection/protection, timeout caps, owned-leader signaling, bounded graceful cleanup, unchanged timeout behavior for other tools, and API preference/fallback descriptions.

`tests/test_ssh_sync_interrupt.lua` runs real **local** rsync with generated disposable data and `--no-whole-file` to exercise delta mode. It verifies interrupted partial retention, unchanged formal target, matched-byte reuse, final byte equality, partial cleanup and source changes between interruption and retry. It requires rsync; missing dependencies fail explicitly. This is not a credentialed SSH end-to-end test. Both tests are registered in the HTTP and CLI unit runners.

Existing integration test `tests/test_mcp_ssh_sync.lua` covers:

* the `ssh` scope appears in `/_api/slugs/<slug>/access`
* GET / PUT round-trip of `unrestricted_scopes.ssh`
* `list_mcp_tools(server="ssh")` exposes `ssh_sync` and key arguments/scope requirements
* `delete=true` rejection without scope and scope gate passage with authorization
* `direction` validation
* `ssh_upload` remains available for compatibility

Credentialed end-to-end push/pull/delete/contents verification needs an explicitly authorized test connection. Use a unique disposable remote directory, never an existing checkout. For interrupted transfer testing, limit bandwidth externally or use a sufficiently large generated fixture, interrupt normally, inspect receiver partial data, then repeat the same call and compare hashes. Clean only the unique fixture directory. A successful local rsync test alone does not prove remote transport cleanup for every rsync version.
