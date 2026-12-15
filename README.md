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
physical offset = offset from the name + offset in the file
```

A valid name has one or more hex digits (`0-9`, `a-f`, `A-F`) and nothing
else: no `0x` prefix, no sign, no extension. Zero padding of any width is
allowed, so `0`, `00` and `0000000000000000` are the same file with the same
inode, and share one page cache.

| Name | Offset | Initial size |
| --- | --- | --- |
| `0000000000000000` | `0x0` | device size |
| `0000000000020000` | `0x20000` | device size - `0x20000` |
| `20000` | `0x20000` | the same file as above |

Every valid name below the device size exists, but the directory lists no
entries, because ezio-fuse does not know which offsets a client uses. The
client sets the length of each file with truncate, as BitTorrent clients do.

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
sudo ezio-fuse --device /dev/sdb1 --rw --allow-other /mnt/ezio/sda1 &
pid=$!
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

## Command line

```text
ezio-fuse --device PATH [--ro | --rw] [--allow-other] [--debug] MOUNTPOINT
ezio-fuse --version
ezio-fuse --help
```

| Option | Meaning |
| --- | --- |
| `-d`, `--device PATH` | Block device or regular file to serve. Required. |
| `-r`, `--ro`, `--read-only` | Read-only, also in the kernel (`ro`). This is the default. |
| `-w`, `--rw`, `--read-write` | Allow writes. Only these names allow writes; `--rw=false` is read-only. |
| `-a`, `--allow-other` | Let users other than the mounting user use the mount. See [Permissions](#permissions). |
| `--debug` | Log every FUSE request. |
| `-v`, `--version` | Print the version and exit. |
| `-h`, `--help` | Print the help to stdout and exit with 0. |

The options come before `MOUNTPOINT`. Short options cannot be combined:
write `-w -a`, not `-wa`. A read-only and a read-write name together are a
usage error, with any value and in any order. The device size comes from
`BLKGETSIZE64` for a block device and from `stat` for a regular file. Other
file types and a size of zero are rejected.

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

"Size limit" is device size - offset: a file never reaches past the device
end. On a read-only mount every change gives `EROFS`.

| Operation | Result |
| --- | --- |
| lookup of a malformed name | `ENOENT` |
| create of a malformed name | `EINVAL` |
| name at or above the device size, or above `0x7fffffffffffffff` | `ENXIO` |
| create of a valid name | opens the existing file; `EEXIST` with `O_EXCL` |
| stat | size = virtual size (initially the size limit); mode 0666 (0444 read-only); constant times |
| read | data from the device, clamped to the virtual size and the device end; 0 bytes at EOF |
| write inside the device | writes the device; a write past the virtual size grows it |
| write that crosses the device end | `ENOSPC`; no byte of the request is written |
| truncate, `O_TRUNC` | sets the virtual size until unmount; never changes disk data |
| truncate past the device end | `EFBIG` |
| fallocate mode 0 or `KEEP_SIZE` | succeeds without a write; mode 0 can grow the virtual size |
| fallocate past the device end | `ENOSPC` |
| fallocate punch hole, zero range and other modes | `EOPNOTSUPP` |
| fsync, fdatasync | syncs the device and returns its error; after one failure, every later sync fails too |
| close | does not sync the device; the kernel first sends dirty mmap pages to the daemon |
| chmod, chown, utimens | succeed and change nothing |
| unlink, rename, mkdir, rmdir, symlink, link, mknod | `EPERM` |
| ioctl | not supported (`ENOTTY`); never reaches the device |
| SEEK_DATA, SEEK_HOLE | the file is all data |
| readdir | empty |
| statfs | total, free and available all equal the device size |
| access | allowed for every user of the mount; never execute |

The kernel keeps entries, attributes and the page cache for a long time,
because ezio-fuse is the only writer. Writes go through the page cache to the
daemon at once (write-through); the writeback cache is off.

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
- A client that writes through a shared mmap (libtorrent 2.x) writes back
  whole 4 KiB pages; if a file is not a multiple of 4 KiB and the client did
  not truncate it to its exact size, a page tail can overwrite the next range
  with stale bytes. libtorrent 2.0 truncates each file to its torrent size
  when it first opens it for writing, which avoids this.
- truncate does not zero data. After a file shrinks and grows again, bytes
  between the old and the new end can read as zeros from the page cache
  while the disk keeps its data.
- Sizes set with truncate last until unmount.
- Names are offsets only: no subdirectories, no temporary files and no
  rename, so a client must not use them inside the mount.
- One ezio-fuse serves one device.

## License

ezio-fuse is free software: you can redistribute it and/or modify it under
the terms of the GNU General Public License as published by the Free Software
Foundation, either version 2 of the License, or (at your option) any later
version. See [LICENSE](LICENSE).
