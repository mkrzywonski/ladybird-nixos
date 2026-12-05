# ladybird-nixos

Build scripts for building the [Ladybird](https://ladybird.org) browser from source on
NixOS, and wiring the result up as a normal desktop app.

Ladybird has no NixOS package and its upstream build assumes a FHS distro. Building it
under Nix works, but a number of things go wrong in ways that are tedious to rediscover —
vcpkg's host tools inheriting force-linked libs they can't resolve, `aclocal` not finding
its macros, the wrong `libstdc++` shadowing the right one, video silently failing to
render. These scripts encode the fixes, each one commented with *why* it's there.

Everything is idempotent. Re-run any script at any time.

## Prebuilt alpha (recommended)

Since the November 2026 alpha, upstream publishes official AppImages. `update-ladybird.sh`
installs the newest one, so you don't need to build anything:

```sh
./update-ladybird.sh          # install, or update to the newest release
./update-ladybird.sh --force  # download again even if already current
```

It reads `https://download.ladybird.org/releases.json`, downloads the newest AppImage for
this CPU into `~/.local/share/ladybird/appimages/`, checks its sha256, and points
`~/.local/share/ladybird/ladybird.AppImage` at it. It keeps the previous image so you can
roll back by hand, and deletes any older ones. It also writes the same launcher, desktop
entry and icon that `install-launcher.sh` writes, but they run the AppImage through
`appimage-run`. That needs `programs.appimage.enable = true` in the NixOS config. This
setup needs no `LD_LIBRARY_PATH` or `--disable-sandbox`, and its ffmpeg is bundled.
AppImages don't update themselves, so re-run the script to update.

It also installs `~/.local/bin/ladybird-driver`, which runs the AppImage's WebDriver
server (e.g. `ladybird-driver --port 5080 --profile ai`). That is what
[ladybird-mcp](https://github.com/mkrzywonski/ladybird-mcp) uses to give AI agents a
browser window you share with them.

`build-ladybird.sh` / `install-launcher.sh` below still work for building from source,
for example to test an unreleased commit. Running either one replaces the AppImage
launcher with the source-build launcher. Run `update-ladybird.sh` to switch back.

## Requirements (building from source)

- NixOS (or Nix with flakes enabled)
- The [`nix-environments`](https://github.com/nix-community/nix-environments) `ladybird`
  devshell, fetched automatically — no manual setup
- ~20 GB free disk and a lot of patience on the first run
- Optional: `gdb`, for symbolicated backtraces in `ladybird-lastcrash.sh`

## Layout

The Ladybird checkout lives in `src/`, which is git-ignored — this repo holds only the
tooling, never upstream's tree.

```
ladybird/
├── update-ladybird.sh      install/update the official prebuilt AppImage
├── build-ladybird.sh       build (or rebuild) from the latest upstream commit
├── install-launcher.sh     desktop integration: launcher, .desktop entry, icon, GC roots
├── ladybird-lastcrash.sh   one-shot crash report for the most recent crash
└── src/                    upstream Ladybird clone (git-ignored)
```

## Setup

```sh
git clone git@github.com:mkrzywonski/ladybird-nixos.git ~/ladybird
cd ~/ladybird
git clone https://github.com/LadybirdBrowser/ladybird.git src
./build-ladybird.sh
```

The first build compiles every third-party dependency from source via vcpkg (skia,
ffmpeg, harfbuzz, icu, …) before Ladybird's own sources — budget an hour or more.

When it finishes, `install-launcher.sh` runs automatically and you can pin **Ladybird**
to your panel from the application launcher.

## Scripts

### `build-ladybird.sh`

Fetches the latest upstream commit and does a clean build:

1. `git pull --ff-only` in `src/`, after restoring the in-tree version patch
2. Stamps today's date into `BROWSER_VERSION` (e.g. `1.0.2026.07.19`), so the
   User-Agent string identifies which build you're running
3. Enters the `nix-environments#ladybird` devshell, plus a `nix shell` for tools the
   devshell is missing (nasm, autotools, gperf, ccache, …)
4. Applies the NixOS workarounds below
5. Runs `./Meta/ladybird.py build`
6. Writes `qt.conf`, symlinks a few runtime libs into `lib64/`, then runs
   `install-launcher.sh`

> **Note:** this wipes `Build/release` on every run, so every build is a full rebuild.
> That's deliberate — a half-populated CMake cache from an interrupted run causes
> confusing failures — but it does mean "just pull the latest commits" costs a full
> rebuild.

### `install-launcher.sh`

Run automatically by the build; also fine to run standalone against an existing build.
It does **not** need `nix develop`, since it derives everything from the built tree.

Produces:

| Path | Purpose |
| --- | --- |
| `~/.local/bin/ladybird` | launcher that sets `LD_LIBRARY_PATH`/`QT_PLUGIN_PATH` and starts the binary |
| `~/.local/share/applications/org.ladybird.Ladybird.desktop` | menu entry, with a "New Window" action |
| `~/.local/share/icons/hicolor/…` | app icon, scalable + 128×128 |
| `.gcroots/` | nix GC roots pinning every store path the binary references |

Those GC roots matter: the binary bakes absolute `/nix/store` paths into its `RUNPATH`,
so without them a `nix-collect-garbage` deletes the libraries out from under a working
browser.

Launched from a terminal, output stays in the terminal. Launched from the panel (no tty),
stdout and stderr go to `~/.local/state/ladybird/ladybird.log`, with the previous run
rotated to `.log.1`.

### `ladybird-lastcrash.sh`

Assembles a ready-to-paste crash report — build commit, OS and kernel, crash metadata, a
symbolicated `gdb` backtrace, and the tail of the launcher log with request spam filtered
out. It finds the newest coredump belonging to a Ladybird-family process (`Ladybird`,
`WebContent`, `RequestServer`, `ImageDecoder`, `Compositor`, `WebWorker`), matching on the
executable's basename so the word "ladybird" in the build path doesn't produce false hits.

Saves to `~/.local/state/ladybird/lastcrash.txt` and prints it. Degrades gracefully when
`gdb` is missing or systemd has already discarded the core.

## What the NixOS workarounds actually are

The interesting content of this repo. Each is commented in place with the failure it
prevents.

**vcpkg host tools exit 127.** Nix's gcc-wrapper force-links `-lGL` and `-lfontconfig`
into *every* binary via `NIX_LDFLAGS`. vcpkg's host tools inherit these as `NEEDED`
entries they never use, then vcpkg's patchelf rewrites their `RUNPATH` to just `$ORIGIN` —
so at runtime the loader can't find them and the tool dies, failing the build (e.g.
fontconfig's meson configure invoking gperf). Fix: put *only* the dirs providing those
force-linked libs on `LD_LIBRARY_PATH`, looked up from `NIX_LDFLAGS`' own `-L` paths.
Adding *all* of them instead shadows libraries vcpkg itself needs and breaks it earlier.

**cmake fails to start: `CXXABI_1.3.15' not found`.** The `libstdc++` lookup globs
`/nix/store/*-gcc-*-lib/lib`. The nix hash precedes the version in the store path, so
sorting those paths sorts by *hash* — effectively at random — and can select an ancient
gcc whose `libstdc++` then shadows the correct one. Fix: sort on an extracted version
field.

**Video decodes audio but never renders a frame.** The devshell exposes ffmpeg 8.1 via
pkg-config, so `pkg_check_modules(libavcodec)` resolves 8.1 instead of the 7.1.1 that
Ladybird pins in `vcpkg.json`. Under ffmpeg 8.x the vp9 decoder reports a color-primaries
value LibMedia's CICP enum no longer accepts, so `ColorSpace::from_cicp()` errors with
`Illegal color primaries` and every frame is discarded — audio plays, video doesn't.
YouTube only negotiates vp9+opus here, so it breaks completely. Fix: drop the nix ffmpeg
pkgconfig dir from `PKG_CONFIG_PATH` and prepend vcpkg's.

**Thousands of `-march=native` warnings.** The devshell sets `NIX_ENFORCE_NO_NATIVE=1`,
making the wrapper strip the `-march=native` Ladybird's CMake adds — one warning per
compiled file, and a generic binary. Fix: set it to `0`. Trade-off: the resulting binary
is tuned to the building CPU and isn't portable to another machine.

**`aclocal` can't find its macros.** `ACLOCAL_PATH` is derived by walking `PATH` for
nix-store packages shipping `share/aclocal`, including autoconf-archive, which installs
macros but no binary.

**`libedit` can't find `-lncurses`.** nixpkgs splits ncurses into separate `out` (libs)
and `dev` (headers) store paths; both get located and exported via `LIBRARY_PATH` and
`CFLAGS`.

**Qt can't find its platform plugin.** A `qt.conf` is written next to the binary pointing
at the exact qtbase in the binary's own `RUNPATH`, so a stale `QT_PLUGIN_PATH` in the
environment can't point Qt at an incompatible Qt version.

**dlopen'd libraries don't resolve.** `DT_RUNPATH` is not searched transitively, so libs
opened via `dlopen` — and vcpkg libs whose `RUNPATH` is just `$ORIGIN` — can't see the
dirs in the main binary's `RUNPATH`. The launcher exports the binary's own `RUNPATH` dirs
as `LD_LIBRARY_PATH` so every consumer resolves the same libraries it was built against.

**The browser starts, then its helpers die.** The binary is linked against Nix glibc,
which uses `readv`/`writev` — syscalls Ladybird's seccomp allowlist blocks, killing the
network and compositor helpers. The launcher passes `--disable-sandbox`, which the main
process forwards to them.

## Gotchas

- **Don't export the launcher's `LD_LIBRARY_PATH` into your shell.** Those nix libs get
  force-loaded into system tools (`mkdir`, `mv`, `timeout`, `/bin/sh`) and segfault them.
  Both the launcher and these scripts are careful to scope it to the Ladybird exec only.
- **A running Ladybird keeps the old binary in memory.** Restart it after a rebuild.
- The build binary is CPU-specific (see `-march=native` above) — don't copy it to another
  machine.

## License

The scripts here are trivial glue; treat them as public domain. Ladybird itself is
[BSD-2-Clause](https://github.com/LadybirdBrowser/ladybird/blob/master/LICENSE).
