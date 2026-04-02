# GVFS Copilot Instructions

## Build System

GVFS uses **Meson** (>= 0.60.0) with **Ninja**.

```bash
# Development build
meson setup _build --prefix /usr -Dunit_tests=true -Ddevel_utils=true
ninja -C _build

# Full CI build (all backends, werror)
meson setup _build --prefix /usr --werror \
  -Dinstalled_tests=true -Ddevel_utils=true -Dman=true \
  -Dburn=true -Dgoogle=true -Dunit_tests=true
ninja -C _build

# Run all tests (requires D-Bus session)
dbus-run-session -- gnome-desktop-testing-runner gvfs

# Run a single unit test
ninja -C _build && _build/test/unit/outputstream localtest:///tmp/
```

Unit tests require `-Dunit_tests=true` at configure time and a D-Bus session to be running. Integration tests use `gnome-desktop-testing-runner`.

### Key Meson options

Most backends are individually toggleable: `-D<backend>=true/false` (e.g., `-Dsftp=true`, `-Dsmb=true`, `-Dnfs=true`). Most default to `true`. Exceptions: `burn` and `google` default to `false`. Other toggles: `-Dfuse`, `-Dkeyring`, `-Dlogind`, `-Dgcr`, `-Dgudev`.

## Architecture

GVFS implements a **client-server architecture over D-Bus** extending GIO for remote filesystems and local device access.

```
GIO Application
    ↓ (loads shared lib)
client/libgvfsdbus.so       — proxy layer; routes GIO calls to daemon
    ↓ (D-Bus, session bus)
daemon/gvfsd                — master daemon; spawns backend sub-processes
    ├─ gvfsbackend*.c       — one process per mount (sftp, smb, ftp, etc.)
    └─ gvfsjob*.c           — one job class per operation type (~39 total)
monitor/*/                  — separate daemon per device type (udisks2, mtp, afc…)
metadata/gvfs-metadata      — persistent file attribute storage
```

All daemons use the **session** D-Bus bus (`org.gtk.vfs.*`) and are auto-activated on first use. They exit when the D-Bus session ends.

### Directory roles

| Directory | Purpose |
|-----------|---------|
| `client/` | GIO extension modules loaded in application processes; proxies calls to daemon |
| `daemon/` | Core daemon + all backend implementations + job class hierarchy |
| `daemon/trashlib/` | Trash can implementation |
| `common/` | Shared code: mount specs, D-Bus protocol definitions, DNS-SD, file info utils |
| `monitor/` | Volume monitor daemons (udisks2, gphoto2, mtp, afc, goa) |
| `monitor/proxy/` | Client-side proxy for remote volume monitors; D-Bus interface XML |
| `metadata/` | Persistent metadata daemon and storage library |

### Job system

Every file operation maps to a `GVfsJob` subclass in `daemon/gvfsjob*.c`. Jobs are dispatched to the active backend. The base class is `GVfsJob` (`daemon/gvfsjob.h`); each subclass implements the virtual `run` method. When adding a new operation, follow the pattern of an existing job file (e.g., `gvfsjobopenforread.c`).

### Backend system

Each protocol backend is a `GVfsBackend` subclass in `daemon/gvfsbackend<protocol>.c`. The abstract base class (`daemon/gvfsbackend.h`) defines virtual methods for all file operations. Backends run in their own processes, so crashes are isolated and treated as unmounts.

### Volume monitors

Each monitor lives in `monitor/<name>/` and ships a `.monitor` registration file. On startup, `libgioremote-volume-monitor.so` scans `/usr/share/gvfs/remote-volume-monitors/` for `.monitor` files and auto-activates the corresponding D-Bus service.

## Key Conventions

### GObject / GLib style

- **2-space indentation**, K&R braces.
- Function naming: `g_vfs_module_action_verb()` (e.g., `g_vfs_backend_open_for_read()`).
- Header include guards: `__G_VFS_MODULE_NAME_H__`.
- All public headers wrap declarations in `G_BEGIN_DECLS` / `G_END_DECLS`.
- Type definitions use `G_DEFINE_TYPE` / `G_DEFINE_TYPE_WITH_CODE`.
- Error propagation: always accept and set `GError **` where failure is possible.
- GTK-Doc comments (`/**`) on all public API.
- Files begin with an LGPL-2.1-or-later copyright header.

### D-Bus services

- Service namespace: `org.gtk.vfs.*`
- Service auto-start files are `.service.in` templates; use `@libexecdir@` placeholder.
- D-Bus interface XML lives next to the component that owns it (e.g., `monitor/proxy/dbus-interfaces.xml`, `metadata/dbus-interface.xml`).
- The central D-Bus protocol constants are in `common/gvfsdaemonprotocol.h`.

### Meson build conventions

- Backend enable/disable follows a top-level `enable_<backend>` variable set from `get_option('<backend>')`.
- Compile-time feature flags are written with `config_h.set('HAVE_FEATURE', ...)`.
- Service/unit files use `configure_file()` with `.in` → final name.
- Tests go in `test/meson.build`; unit tests in `test/unit/`.

### Adding a new backend

1. Create `daemon/gvfsbackend<protocol>.c` and `.h`.
2. Subclass `GVfsBackend`, implement relevant virtual methods.
3. Add a `<protocol>.mount` setup file and a `.service.in` D-Bus service file.
4. Wire up in `daemon/meson.build` behind an `enable_<protocol>` option.

## Debugging

```bash
GVFS_DEBUG=1              # verbose daemon output (all backends)
GVFS_DEBUG_FUSE=1         # FUSE daemon verbosity
GVFS_HTTP_DEBUG=all       # HTTP: "all", "body", "header"
GVFS_SMB_DEBUG=5          # SMB: 0–10
GVFS_NFS_DEBUG=5          # NFS: integer
GVFS_MTP_DEBUG=all        # MTP: "all", "data", "usb", "ptp"
GVFS_GPHOTO2_DEBUG=all    # GPhoto2: "all", "data", "debug", "verbose"
GVFS_AFC_DEBUG=1          # AFC backend extra messages
SIGUSR2                   # toggle GVFS_DEBUG at runtime on a running daemon
```

Send `SIGUSR2` to a running daemon process to toggle debug output without restarting.

## FIDO2 Token Unlock

`monitor/udisks2/gvfsudisks2volume.c` contains an implementation of FIDO2
security-token unlock for LUKS2 encrypted volumes, built on top of a custom
udisks2 fork (see `/home/lereverandnox/src/perso/LeReverandNox/udisks` and its
`FIDO2-CONTEXT.md` handoff document).

### Design: raw GDBus, no compile-time dependency

All FIDO2 D-Bus calls use `g_dbus_proxy_call()` / `g_dbus_proxy_get_cached_property()`
directly rather than the fork's generated stubs. This means the code compiles
against upstream udisks2 headers and degrades gracefully (returns `FALSE` /
falls through to the passphrase dialog) if the fork is not installed.

### Key functions (all in `gvfsudisks2volume.c`)

| Function | Role |
|----------|------|
| `has_fido2_token()` | Reads `EnrolledTokenTypes` property; returns `TRUE` if `"systemd-fido2"` is present |
| `do_unlock_with_tokens()` | Issues `UnlockWithTokens` D-Bus call; passes `fido2_pin` if already set |
| `unlock_with_tokens_cb()` | Callback: on success → `do_mount()`; `TokenRequiresPin` → PIN dialog; other → `do_unlock()` |
| `on_fido2_pin_operation_reply()` | `GMountOperation` reply handler; reads PIN from `g_mount_operation_get_password()` and retries |

### Flow

```
gvfs_udisks2_volume_mount()
  └─ has_fido2_token() == TRUE?
       ├─ YES → do_unlock_with_tokens()
       │          ├─ SUCCESS          → do_mount()
       │          ├─ TokenRequiresPin → PIN dialog → retry
       │          └─ TokenNotFound / retry fails → do_unlock() (passphrase)
       └─ NO  → do_unlock() (existing passphrase flow, unchanged)
```

### `MountData` fields added

- `fido2_pin` (`gchar *`) — PIN entered by user; freed securely with `secret_password_free()` (or `g_free()` without keyring).
- `pin_prompted` (`gboolean`) — prevents infinite PIN prompt loop.

### Error strings matched

- `"org.freedesktop.UDisks2.Error.TokenRequiresPin"` — ask for PIN
- `"org.freedesktop.UDisks2.Error.TokenNotFound"` — fall through to passphrase

### Devbox scripts (for this repo)

```bash
devbox run setup    # meson setup _build (first time)
devbox run build    # ninja -C _build + patchelf
devbox run rebuild  # meson wipe + setup + build
devbox run deploy   # stop monitor, sudo cp binary, start monitor
devbox run restore  # restore original system binary from .bak
devbox run clean    # rm -rf _build
```

The Nix gcc-wrapper does not include `/usr/include`; `init_hook` exports
`NIX_CFLAGS_COMPILE` and `NIX_LDFLAGS` to fix this. After each build the
binary is `patchelf`-ed to use the system `ld-linux` and `/usr/lib` rpath.

## Key Files

| File | What it defines |
|------|----------------|
| `docs/documentation.md` | In-depth architecture narrative |
| `common/gvfsdaemonprotocol.h` | All D-Bus message constants |
| `common/gmountspec.h` | Mount specification (URI scheme + parameters) |
| `daemon/gvfsbackend.h` | Backend abstract interface |
| `daemon/gvfsjob.h` | Job base class |
| `client/gdaemonvfs.c` | VFS entry point loaded in client processes |
| `monitor/proxy/dbus-interfaces.xml` | Volume monitor D-Bus protocol |
| `metadata/dbus-interface.xml` | Metadata service D-Bus protocol |
| `monitor/udisks2/gvfsudisks2volume.c` | FIDO2 token unlock + encrypted volume mount flow |
