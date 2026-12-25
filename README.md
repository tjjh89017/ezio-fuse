# ezio-fuse

ezio-fuse is a FUSE filesystem that shows a raw block device as files. Each
file is named by a hex byte offset on the device, and its data starts at that
offset. A standard BitTorrent client can then seed a disk, or restore a disk,
directly, with the torrents of [EZIO](https://github.com/tjjh89017/ezio).

An EZIO torrent holds one file for each used range of a partition, and the
name of each file is the hex byte offset of that range. ezio-fuse knows
nothing about torrents: it reads no `.torrent` file and no manifest. It only
opens, reads and writes files whose name is a number.

## How names map to offsets

The mount is one flat directory. The physical offset of a byte is:

```text
physical offset = N + offset from the name + offset in the file
```

N is the value of `--offset`, and is 0 by default. ezio-fuse serves the
area from byte N to the device end. The served size is device size - N, and
every limit below uses it.

A valid name has one or more hex digits (`0-9`, `a-f`, `A-F`) and nothing
else: no `0x` prefix, no sign, no extension. Zero padding of any width is
allowed, so `0`, `00` and `0000000000000000` are the same file with the same
inode, and share one page cache.

The directory depends on the mode:

- **Read-only (seed).** Every valid name below the served size exists, and
  its file ends at the device end. The directory lists no entries, because
  ezio-fuse does not know which offsets a client uses.
- **Read-write (restore).** The directory starts empty, as a download
  directory does. A client creates each file, which starts with size 0, and
  sets its size with write, truncate or fallocate. The directory lists the
  created files. The list is kept in memory and is gone at unmount.

| Name | Offset | Read-only size | Read-write size |
| --- | --- | --- | --- |
| `0000000000000000` | `0x0` | served size | 0 after create |
| `0000000000020000` | `0x20000` | served size - `0x20000` | 0 after create |
| `20000` | `0x20000` | the same file as above | the same file as above |

### Serve part of a disk

Use `--offset` to serve a whole disk from the start of a partition. A
partition starts at a sector, and `/sys/class/block/sda1/start` gives that
sector in units of 512 bytes. For a partition that starts at sector 2048:

```sh
sudo ezio-fuse --device /dev/sda --offset $((2048 * 512)) --rw /mnt/ezio
```

`--offset` takes a decimal number such as `1048576`, or a hex number with
`0x` such as `0x100000`. Any byte value is allowed. A number without `0x`
must be decimal: `AABBCC` and `0100000` are refused, because a copied file
name is hex. An offset at or above the device size fails before the mount.
ezio-fuse serves an offset that is not aligned, but logs a warning: for an
offset that is not a multiple of the sector size (512 for a regular file),
which is probably a typing error, or else for one that is not a multiple of
4096, which can make the I/O slower.

- Only the start is set, not the end. A file can reach the end of the whole
  disk, so a client can write past the end of the partition into the next
  one. Use the partition device, such as `/dev/sda1`, when it exists.
- `--rw` opens the whole disk with `O_EXCL`. This fails with `EBUSY` while
  any partition of the disk is mounted.

## Requirements

- Linux with FUSE (`/dev/fuse`).
- `fusermount3` (or `fusermount`) installed setuid root, to mount without
  root. See [Permissions](#permissions).
- Go 1.27 or newer to build.

## Permissions

### The easy way: root

Run ezio-fuse with `sudo`. Root needs no `setfacl`, no change in
`/etc/fuse.conf` and no `fusermount3`.

- The client also runs as root: no `--allow-other` is needed.
- The client runs as an ordinary user or as a service user: add
  `--allow-other`. Root needs no `user_allow_other` for it.

[Quick start](#quick-start) has the commands. The cost: root can open every
disk, and a wrong `--device` with `--rw` overwrites that disk. Check
the device with `lsblk` first. A device with a mounted filesystem is refused
with `EBUSY`, but an unmounted one is not.

### Minimum permissions

Root is not needed. ezio-fuse needs only these permissions:

| Task | Minimum permission |
| --- | --- |
| Seed (read-only) | Read access to the device. |
| Restore (`--rw`) | Read and write access to the device. |
| Mount without root | `fusermount3` installed setuid root, read and write access to `/dev/fuse`, and write access to the mount point (for example a directory that the user owns). |
| Mount without `fusermount3` | `CAP_SYS_ADMIN`: ezio-fuse then calls `mount(2)` itself. |
| `--allow-other` without root | `user_allow_other` in `/etc/fuse.conf`. |
| BitTorrent client | No access to the device. Without `--allow-other` it must run as the same user as ezio-fuse: FUSE denies every other user, root too. |

ezio-fuse first tries `mount(2)`. Without `CAP_SYS_ADMIN` that fails, and it
falls back to `fusermount3`. Opening the device with `O_EXCL`, reading its
size with `BLKGETSIZE64` and `fsync` need no capability.

Example without root, for one device and the user `USER`:

```sh
sudo setfacl -m u:USER:rw /dev/sdb1    # restore; use "r" to seed
mkdir -p ~/ezio/sda1
ezio-fuse --device /dev/sdb1 --rw ~/ezio/sda1
```

Ubuntu confines `fusermount3` with the AppArmor profile
`/etc/apparmor.d/fusermount3`: a user mount point must be `/mnt` or a
directory below `$HOME`, `/mnt`, `/media`, `/run/user/UID` or `/tmp`, else
the mount fails with "Permission denied". `~/ezio/sda1` above is below
`$HOME`.

Without `--allow-other`, FUSE denies every other user access to the mount,
root too. So `sudo mountpoint -q` fails although the mount works. Check with
`findmnt MOUNTPOINT`, which reads the mount table, or run `mountpoint` as
the user that started ezio-fuse.

The ACL is lost when the kernel or udev creates the device node again, for
example after a reboot or a new partition table. To keep it, add a udev rule,
for example in `/etc/udev/rules.d/99-ezio-fuse.rules`:

```text
ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="sdb1", RUN+="/usr/bin/setfacl -m u:USER:rw /dev/%k"
```

Do not add the user to the group `disk` for this. That group gives read and
write access to every disk, which is almost equal to root, so it is not the
minimum.

Unmount without root with `fusermount3 -u MOUNTPOINT`, or send SIGTERM to
ezio-fuse.

With `--allow-other`, every local user can read the device through the
mount, and on a read-write mount also write it. Prefer to run the client and
ezio-fuse as the same user, without `--allow-other`.

## Install and build

### Release binary

Each [release](https://github.com/tjjh89017/ezio-fuse/releases) has a static
binary for amd64 and for arm64, named `ezio-fuse-linux-ARCH-TAG`, and a file
`ezio-fuse-TAG-SHA256SUMS` with their checksums. For v0.0.1 on amd64:

```sh
TAG=v0.0.1
BIN=ezio-fuse-linux-amd64-$TAG
URL=https://github.com/tjjh89017/ezio-fuse/releases/download/$TAG
curl -fLO "$URL/$BIN" -fLO "$URL/ezio-fuse-$TAG-SHA256SUMS"
sha256sum --check --ignore-missing "ezio-fuse-$TAG-SHA256SUMS"
sudo install -m 755 "$BIN" /usr/local/bin/ezio-fuse
ezio-fuse --version
```

### From source

```sh
go install github.com/tjjh89017/ezio-fuse/cmd/ezio-fuse@latest
```

Or from a clone:

```sh
make build              # static binary ./ezio-fuse (CGO_ENABLED=0)
sudo make install       # installs to /usr/local/bin; PREFIX and BINDIR change it
make test               # go test -race -cover ./...
```

`make build` honors `GOOS`, `GOARCH` and `APP` (the output name).

## Benchmark

The workflow
[Benchmark](https://github.com/tjjh89017/ezio-fuse/actions/workflows/bench.yml)
compares BitTorrent clients on ezio-fuse with native EZIO each week: seed,
restore, and restore with the final sync. The summary of each job has the
median MB/s and the ratio to EZIO, and the artifacts `bench-result-*` have
every single run as JSON. The time starts when the client gets the torrent and
ends at 100 %. The jobs run on small shared virtual machines over
loopback, so the ratios are a guide and not the speed of a real network or
disk. A run on a pull request is only a quick check of the benchmark itself.

## Quick start

Mount the device on `<save path>/<torrent name>`. For a torrent named `sda1`
and the save path `/mnt/ezio`, mount on `/mnt/ezio/sda1`. The client then
finds each file of the torrent in the mount, and its own files, such as
`.parts` or resume data, stay outside the mount.

These commands run ezio-fuse as root. Drop `--allow-other` when the client
also runs as root. See [Permissions](#permissions) to run without root.
Check the device first: `lsblk -o NAME,SIZE,FSTYPE,MOUNTPOINTS`.

Seed from a source disk that nothing changes, read-only:

```sh
sudo -v
sudo mkdir -p /mnt/ezio/sda1
sudo ezio-fuse --device /dev/sda1 --ro --allow-other /mnt/ezio/sda1 &
pid=$!
# Wait for the log line with "mounted". The file 0 is the whole partition.
sudo cmp -n 1048576 /mnt/ezio/sda1/100000 /dev/sda1 0 1048576 && echo same bytes
# Add the torrent to the client with save path /mnt/ezio, and seed.
# When done, stop the client, then:
sudo umount /mnt/ezio/sda1
wait "$pid"; echo "ezio-fuse exit code: $?"
```

Restore to a target disk:

```sh
sudo -v
sudo mkdir -p /mnt/ezio/sda1
sudo chmod 0555 /mnt/ezio/sda1    # nothing can write here when not mounted
sudo ezio-fuse --device /dev/sdb1 --rw --allow-other /mnt/ezio/sda1 &
pid=$!
# Wait for the log line with "mounted", then check it:
mountpoint -q /mnt/ezio/sda1 && echo mounted
# Add the torrent to the client with save path /mnt/ezio, and download.
# When the download is complete, stop the client, then:
sudo umount /mnt/ezio/sda1
wait "$pid"; echo "ezio-fuse exit code: $?"    # 0: the disk is synced
```

ezio-fuse stays in the foreground and logs a line with `mounted` when the
mount is ready. Ctrl-C, SIGTERM or `umount` stops it.

100% in the client does not mean that the data is on the disk. The restore
is complete only when these steps succeed:

1. Stop the client, or remove the torrent, so that it closes its files.
2. Unmount: `sudo umount /mnt/ezio/sda1`, or send SIGTERM to ezio-fuse.
3. Wait until ezio-fuse exits with code 0. It syncs the device before it
   exits, and any other exit code means that the restore failed.

## Client settings

A client must write each file of the torrent in place, under its own name,
in the mount. ezio-fuse refuses every other name, such as `.part` or `.!qB`,
and logs a warning with the name, once for each name.

| Client | Settings |
| --- | --- |
| qBittorrent | The defaults are correct. Keep "Append .!qB extension to incomplete files" off, keep "Keep incomplete torrents in" (temporary path) off, and never use "Skip hash check" for a restore. |
| Transmission | `"rename-partial-files": false`, `"incomplete-dir-enabled": false`, `"torrent-added-verify-mode": "full"`. |
| aria2 (BitTorrent) | `--dir` is the save path. To seed files that exist without an aria2 control file, add `--check-integrity=true`; `--seed-ratio=0.0` seeds until stopped. To restore, `--file-allocation` can be `prealloc` (the default), `none` or `falloc`. |
| aria2c (HTTP) | `--allow-overwrite=false --auto-file-renaming=false -d MOUNT -o NAME`. |
| rsync | `--inplace --whole-file`. Without `--inplace`, rsync writes a temporary file, which ezio-fuse refuses. |
| wget | `-O NAME`, or `-P` with the save path. No `--no-clobber`. |
| curl | `-o NAME`. |

Transmission 4.1.1 with `rename-partial-files` on exits without a log line
when ezio-fuse refuses the create of `NAME.part`. The ezio-fuse log has the
warning with the refused name.

For a restore, TCP is the better peer protocol: over uTP, libtorrent-based
clients such as qBittorrent can pause for 60 s or more when the target disk
is slower than the network. The data stays correct; in qBittorrent, set
"Peer connection protocol" to TCP.

Do not resume a download (`wget -c`, `curl -C -`) with a tool that
preallocates the file: the size looks complete, and the tool skips the data.

Dangers:

- An option that skips the hash check reports 100% while the disk keeps its
  old data.
- Moving a finished download into the mount (qBittorrent temporary path,
  Deluge "move completed", Transmission `incomplete-dir`) can skip the holes
  of a sparse file, which then keep old disk data.
- If ezio-fuse is not mounted, the client writes into the plain directory
  below the mount point and also reports 100%. With the root way, make the
  empty mount point owned by root with mode 0555, and check with
  `mountpoint -q` before the client starts. Without root this does not
  work, because `fusermount3` needs write access to the mount point; check
  with `findmnt`, or with `mountpoint -q` as the same user.
- `O_SYNC`, and the qBittorrent disk IO write modes "Write-through" and
  "Disable OS cache", sync the whole device after each write and are very
  slow. Keep the default write mode; ezio-fuse syncs at unmount.

## Command line

```text
ezio-fuse --device PATH [--offset N] [--ro | --rw] [--allow-other]
          [--debug] MOUNTPOINT
ezio-fuse --version
ezio-fuse --help
```

| Option | Meaning |
| --- | --- |
| `-d`, `--device PATH` | Block device or regular file to serve. Required. |
| `-o`, `--offset N` | Device byte where the served area starts: decimal, or hex with `0x`. Default 0. See [Serve part of a disk](#serve-part-of-a-disk). |
| `-r`, `--ro`, `--read-only` | Read-only. This is the default. The device is opened read-only, and the daemon refuses each change. |
| `-w`, `--rw`, `--read-write` | Allow writes. Only these names allow writes; `--rw=false` is read-only. |
| `-a`, `--allow-other` | Let users other than the mounting user use the mount. See [Permissions](#permissions). |
| `--debug` | Log every FUSE request. |
| `-v`, `--version` | Print the version and exit. |
| `-h`, `--help` | Print the help to stdout and exit with 0. |

The options come before `MOUNTPOINT`. Short options cannot be combined:
write `-w -a`, not `-wa`. A read-only and a read-write name together are a
usage error, with any value and in any order. The device size comes from
`BLKGETSIZE64` for a block device and from `stat` for a regular file. Other
file types and a size of zero are rejected. A wrong `--offset` number is a
usage error; an offset at or above the device size exits with 1 before the
mount. With a non-zero offset, the "mounted" log line shows the offset in
hex and in decimal, and the served size.

Ctrl-C (SIGINT), SIGTERM and SIGHUP unmount and sync cleanly, also when
they arrive during the mount or during the final sync. If the mount is busy,
ezio-fuse logs it and keeps serving; send the signal again to retry.
`kill -9` gives no guarantee that the data is on the disk, and can leave a
dead mount, which `umount` or `fusermount3 -u` removes. An external `umount` also ends the
daemon. The exit code is 0 only when the mount, the unmount and the final
sync of the device succeeded, 1 on a failure and 2 on a usage error. A
usage error, also a run without arguments, prints the error and
`Try 'ezio-fuse --help'` to stderr.

## Semantics

"Size limit" is served size - offset from the name: a file never reaches
past the device end. A read-only mount does not use the kernel `ro` option, because a seeder
such as Transmission opens its files `O_RDWR` to set their size. The daemon
refuses the changes instead, and the device is open read-only.

| Operation | Read-only mount | Read-write mount |
| --- | --- | --- |
| lookup of a valid name below the served size | the file, size = size limit | the file if a client created it, else `ENOENT` |
| lookup of a malformed name | `ENOENT` | `ENOENT` |
| name at or above the served size, or above `0x7fffffffffffffff` | `ENXIO` | `ENXIO` |
| open `O_RDWR` or `O_WRONLY` | succeeds; each write gives `EROFS` | succeeds |
| create of a valid name | opens the existing file; `EEXIST` with `O_EXCL` | new file with size 0; an existing file opens, `EEXIST` with `O_EXCL` |
| create of a malformed name | `EROFS`, with a warning in the log | `EINVAL`, with a warning in the log |
| readdir | empty | the created files in offset order, with the name used at create |
| unlink | `EROFS` | removes the file for every spelling; the disk data stays; an open handle keeps working |
| read | data from the device up to the size | data from the device up to the size; a range that no client wrote shows the old disk data or zeros |
| write inside the device | `EROFS` | writes the device; a write past the size grows it |
| write that crosses the device end | `EROFS` | `ENOSPC`; no byte of the request is written |
| truncate to a size from 1 to the size limit | sets the size of this inode only, until the kernel forgets it | sets the size; ezio-fuse writes no data for it |
| truncate to 0, `O_TRUNC` | `EROFS` | sets the size to 0; ezio-fuse writes no data for it |
| truncate past the device end | `EFBIG` | `EFBIG` |
| fallocate mode 0 or `KEEP_SIZE` | `EROFS` | succeeds without a write; mode 0 can grow the size |
| fallocate past the device end | `EROFS` | `ENOSPC` |
| fallocate punch hole, zero range and other modes | `EROFS` | `EOPNOTSUPP` |
| fsync, fdatasync | syncs the device and returns its error | the same; after one failure, every later sync fails too |
| close | does not sync the device | the same; the kernel first sends dirty mmap pages to the daemon |
| chmod, chown, utimens | `EROFS` | succeed and change nothing |
| rename, mkdir, rmdir, symlink, link, mknod | `EROFS` | `EPERM` |
| stat | mode 0444, constant times | mode 0666, constant times |
| ioctl | not supported (`ENOTTY`); never reaches the device | the same |
| SEEK_DATA, SEEK_HOLE | the file is all data | the same |
| statfs | total, free and available all equal the served size; no read-only flag | the same |
| access | read for every user of the mount; write gives `EROFS`; never execute | read and write for every user of the mount; never execute |

The kernel keeps attributes and the page cache for a long time, because
ezio-fuse is the only writer. On a read-write mount it asks the daemon for
each name, because create and unlink change the names. Writes go through the
page cache to the daemon at once (write-through); the writeback cache is off.

## Safety

- The default is read-only. A block device opened with `--rw` is
  opened with `O_EXCL`: it fails with `EBUSY` while a filesystem on it is
  mounted, and the device cannot be mounted while ezio-fuse uses it.
- Do not change the device in another way while ezio-fuse serves it. Seed
  from a source that is offline, read-only or a snapshot.
- Blocks that the torrent does not cover keep their old data. ezio-fuse does
  not erase the rest of the disk.
- An interrupted restore leaves a partly written disk. There is no rollback.
- A failed fsync makes the whole mount failed: ezio-fuse exits non-zero, and
  you must restore the disk again.

## Limits

- The byte ranges that clients use in different files must not overlap.
  ezio-fuse takes no lock on data and cannot check this, because a name has
  no length. If ranges overlap, the page caches of the two files can differ.
- A client that writes through a shared mmap writes back whole 4 KiB pages
  up to the file size. (libtorrent 2.0.12 writes with pwrite by default and
  uses mmap to read; libtorrent 2.1 reads and writes without mmap by
  default.) Only a client that extends a file past its extent can overwrite
  the next range this way.
- A range of a file that no client wrote has no defined content: the old
  disk data or zeros. After a write through a shared mmap, the kernel can
  write the zeros after the old end of the last cached page when the file
  grows by truncate, write or fallocate. Bytes outside the files, from the
  offset of the name to the file size, never change: the kernel writes back
  only up to the file size. A BitTorrent client writes every piece, also an
  all-zero one, so a complete restore leaves no such range.
- Tools that skip zero blocks leave old disk data in place, without an
  error. Do not use `cp --sparse=always`, `rsync --sparse` or
  `dd conv=sparse` on a read-write mount. Use `cp --sparse=never`, because
  cp also skips the holes of a sparse source by default.
- After a file shrinks and grows again, bytes between the old and the new
  end can read as zeros from the page cache while the disk keeps its data.
- On a read-write mount the created files and their sizes last until
  unmount. A restore cannot continue after an unmount: the client sees an
  empty directory and downloads again.
- Names are offsets only: no subdirectories, no temporary files and no
  rename, so a client must not use them inside the mount.
- One ezio-fuse serves one device.

## License

ezio-fuse is free software: you can redistribute it and/or modify it under
the terms of the GNU General Public License as published by the Free Software
Foundation, either version 2 of the License, or (at your option) any later
version. See [LICENSE](LICENSE).

The release asset `ezio-fuse-TAG-LICENSES.txt` holds this license and the
licenses of the Go standard library and of each module in the binary.
