# AGENTS.md

Onboarding for coding agents and new contributors. Read this first.

## Intent

ezio-fuse is a FUSE filesystem in Go. It shows a raw block device as files
named by a hex byte offset, so that a standard BitTorrent client can seed and
restore EZIO disk images directly. README.md describes the user view and the
full semantics table.

## Layout

| Path | Content |
| --- | --- |
| `cmd/ezio-fuse/main.go` | Command line, signals, unmount, final sync, exit code |
| `internal/blockdev` | Open the device (type and size checks, `O_EXCL`), `pwrite` loop, sync with a latched error |
| `internal/filesystem` | Name parser, go-fuse nodes, virtual sizes, unit and mounted tests |
| `.github/scripts/licenses.sh` | The license file of a release: LICENSE, then Go and each linked module |
| `tests/e2e` | End-to-end tests on loop devices: the command line, and transfers between libtorrent, Transmission, qBittorrent and EZIO |
| `tests/e2e/libtorrent` | Container image with the newest libtorrent of Debian sid or experimental, for the clients `libtorrent-2.1-pread` and `libtorrent-2.1-mmap` of `transfer.sh`; `client.sh` has the minimum version |
| `tests/bench` | Benchmark of BitTorrent clients on ezio-fuse against native EZIO |
| `.github` | CI workflows and actions |

## Commands

```sh
make build          # static binary ./ezio-fuse
make test           # go test -race -cover ./...
make test-deadlock  # filesystem tests with GOGC=1, GOMAXPROCS=1 and 2
make vet
make lint           # golangci-lint, config in .golangci.yml
make fmt
```

The mounted tests in `internal/filesystem` need `/dev/fuse`. They skip
without it, and fail instead when `CI` is set.

## Semantics that must not change

- No torrent knowledge: no `.torrent`, no manifest, no file list. The daemon
  only opens, reads and writes files whose name is a hex number.
- Physical offset = `--offset` + offset from the name + file offset. Only
  `internal/blockdev` adds `--offset`; the filesystem sees the served area
  (device size - `--offset`), and every limit uses that served size.
- Every name with the same value maps to the same inode (`0`, `00`, ...),
  and all nodes of one file share one state, so Read and Write take no lock.
- Read-only mount: every valid name below the served size exists, ends at
  the device end, and readdir is empty.
- Read-write mount: starts empty. A table in memory holds the files that a
  client created (size 0 at create). unlink removes a file for every
  spelling and never changes disk data. A file created again gets a new
  generation, so the kernel sees a new inode without the old page cache.
  Entry timeout is 0, so the kernel asks the daemon for each name.
- Errors on overflow: a malformed name gives `ENOENT` (lookup) or `EINVAL`
  (create); an offset at or above the served size, or above int64, gives
  `ENXIO`; truncate past the device end gives `EFBIG`; a write or fallocate
  past it gives `ENOSPC`. Check every addition for overflow.
- A write that crosses the device end writes nothing.
- Read fills each reply up to the clamped size. The kernel takes a short
  READ reply as the end of the file and shrinks the file size, so Read does
  not use go-fuse splice (`ReadResultFd`), which can send a short reply.
- The byte ranges that clients use in different files do not overlap. The
  daemon relies on it and takes no lock on data. It cannot check it, because
  a name has no length.
- The daemon writes no data for truncate, chmod, chown, utimens and
  fallocate (mode 0, `KEEP_SIZE`); rename, mkdir, rmdir, symlink, link and
  mknod give `EPERM`.
- A range of a file that no client wrote has no defined content: the old
  data or zeros. The kernel can write back the zero tail of a dirty mmap
  page after the file grew. Bytes outside the files never change, because
  writeback stops at the file size.
- Read-only is enforced by the daemon, not by the `ro` mount option: a
  seeder may open `O_RDWR` and truncate to a size from 1 to the size limit
  (this inode only). Every other change gives `EROFS`, and the device fd is
  `O_RDONLY`.
- A create of a malformed name is logged as a warning, once for each name.
- fsync syncs the device and returns the error. The first sync error is kept,
  so the final sync at unmount fails too and the daemon exits non-zero.
- Constant mtime, long cache timeouts, write-through I/O, no writeback cache.

## Conventions

- Go 1.27 or newer. Dependencies: go-fuse v2, zerolog, x/sys. No testify, no
  cobra; tests are table tests with the standard library.
- Every Go file starts with `// SPDX-License-Identifier: GPL-2.0-or-later`.
- Write full words in identifiers, for example `Inode` and not `Ino`. Usual
  short Go names (`ctx`, `err`, `buf`, `off`, `fd`, `n`) are fine. Fields of
  external APIs keep their names.
- Comments are short English, one to three lines, and say only what the code
  does not show. Use ASCII arrows (`->`), no emoji.
- Code must not point to a document section, and must not contain the
  section sign character.
- Commit with `git commit -s` and a conventional commit subject
  (`feat:`, `fix:`, `test:`, `docs:`, `ci:`, `chore:`).
- No AI attribution in commits, pull requests or code.
- Rebase only; no merge commits.
- `main` is protected: no direct push and no force push. Each change goes
  through a pull request, which is merged by rebase only.
- The required checks are the CI jobs Lint, Test, Deadlock test, Build and
  E2E. Their names are part of the ruleset; a rename needs a ruleset change.
- The author of a change does not merge it without the approval of the
  maintainer.
- Never `git add -A` or `git add .`; add explicit paths.
- Reference issues with `Refs #N`, not `Closes #N`.
- Python: packages come from apt (for example python3-libtorrent). If apt
  has no usable version of a package, use uv. Never use pip. Scripts that
  need only the standard library run with python3.
- Shell scripts in `tests/e2e` and `tests/bench` start with `#!/usr/bin/env bash` and
  `set -euo pipefail` and must pass shellcheck.

## How CI tests it

CI runs `make test` as root with `CI` set, so the mounted tests in
`internal/filesystem` run against a real FUSE mount of a regular file. It
also runs golangci-lint, builds the release binaries, and runs the
end-to-end tests in `tests/e2e` on loop devices, with a seeder and a leecher
for each pair of clients. ezio-fuse and the clients of a transfer run on the
runner; only libtorrent 2.1 runs in a container, because Ubuntu has no
package of it.

The workflow Stress (`.github/workflows/stress.yml`, not required) repeats
random rounds of the Go tests, file operations, copy tools, mount cycles and
transfers to find rare races, hangs and leaks. It runs each Saturday; start
it by hand with `gh workflow run stress.yml -f minutes=60`.

The workflow Benchmark (`.github/workflows/bench.yml`, not required) measures
seed and restore of libtorrent 2.0, libtorrent 2.1 (pread) and qBittorrent on
ezio-fuse, with native EZIO as the baseline. Only a failed transfer or a wrong
byte fails it, never a speed.

- Quick run: on a pull request that changes the daemon, the benchmark or the
  test files that it uses. One run of a small image; its numbers are not
  reliable.
- Full run: each Sunday, by hand with
  `gh workflow run bench.yml -f mode=full`, or by a push to a branch
  `bench/run*`. Delete that branch after the run.
- Each job writes a table to its summary and uploads an artifact
  `bench-result-*` with one JSON file. `tests/bench/report.py` describes the
  layout of the JSON.
- One job is one machine. A ratio to EZIO is sound only between setups of the
  same job of the same run.
- Do not compare ratios between two runs, two machine types, amd64 and arm64,
  or a tmpfs job and a disk job. In the first full run, the same job on the
  same commit gave 0.22 on one runner type and 0.40 on another for one setup.
- The one exception between two runs: compare tmpfs jobs, and only when the
  recorded `cpu_model` is the same.
- On disk, the noise inside one job can be larger than 0.1. Use the direction
  of a large gap, not the value. Look at the minimum and maximum of the EZIO
  runs first.
- "Restore, transfer only" can end while libtorrent or qBittorrent still holds
  its write queue. "Restore with stop and sync" includes the write of it.
- The sum of `stop_s` and `sync_s` is comparable between setups. One of them
  alone is not, because the flush of the data falls in a different part for each
  client. The likely reason, not proven: the kernel flushes a block device when
  its last user closes it. EZIO closes the device in its stop, and ezio-fuse
  does the same work in the sync.
- The timed interval is the same for every client: from directly before the add
  of the torrent, with its parse, to 100 %. No client starts the torrent
  paused. The finish is exact to about 0.05 s.
- The finish of qBittorrent has a resolution of about 0.25 s, with a mean error
  of about 0.15 s, because its state refresh is set to 250 ms. The full run
  51816601051 used 50 ms, which probably made qBittorrent slower by about 3 %
  on small extents. Do not compare its qBittorrent numbers with later runs.
- Results with `"schema": 1` in the JSON have other intervals. Do not compare
  their speeds or ratios with those of `"schema": 2`.
- A run with wrong data fails the job, and is not in a median or ratio.
- libtorrent 2.0 and 2.1 differ in more than the disk backend: the library
  version, the default plugins, and the container with its own distribution.
  The JSON records these for each setup.
