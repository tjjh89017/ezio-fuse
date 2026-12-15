// SPDX-License-Identifier: GPL-2.0-or-later

// Command ezio-fuse mounts a block device as a directory of files named by a
// hex byte offset on the device.
package main

import (
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"runtime/debug"
	"syscall"
	"time"

	"github.com/hanwen/go-fuse/v2/fuse"
	"github.com/rs/zerolog"

	"github.com/tjjh89017/ezio-fuse/internal/blockdev"
	"github.com/tjjh89017/ezio-fuse/internal/filesystem"
)

const (
	exitOK    = 0
	exitError = 1
	exitUsage = 2
)

type commandLine struct {
	device     string
	readWrite  bool
	allowOther bool
	debug      bool
	version    bool
	mountpoint string
}

func main() {
	os.Exit(run(os.Args[1:], os.Stdout, os.Stderr))
}

const helpText = `ezio-fuse shows a block device as files named by a hex byte offset, so
that a standard BitTorrent client can seed or restore the disk directly.

Usage:
  ezio-fuse --device PATH [--read-write] [--allow-other] [--debug] MOUNTPOINT
  ezio-fuse --version
  ezio-fuse --help

Options, before MOUNTPOINT:
  -d, --device PATH   block device or regular file to serve (required)
  -w, --read-write    allow writes (default: read-only)
  -a, --allow-other   let other users use the mount (default: off)
      --debug         log every FUSE request (default: off)
  -v, --version       print the version and exit
  -h, --help          print this help and exit

Names: MOUNTPOINT/20000 starts at byte 0x20000 of the device and ends at
the device end. Any hex name works, with any zero padding: 0, 00, 1A.

Examples:
  sudo ezio-fuse --device /dev/sda1 /mnt/ezio/sda1              # seed
  sudo ezio-fuse --device /dev/sdb1 --read-write /mnt/ezio/sda1  # restore
  sudo umount /mnt/ezio/sda1             # unmount; or Ctrl-C, SIGTERM

Exit codes:
  0  mounted, unmounted and the device synced
  1  error, for example a failed device sync: restore the disk again
  2  usage error

https://github.com/tjjh89017/ezio-fuse
`

func run(args []string, stdout, stderr io.Writer) int {
	line, err := parseArgs(args)
	if errors.Is(err, flag.ErrHelp) {
		_, _ = io.WriteString(stdout, helpText)
		return exitOK
	}
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "ezio-fuse: %v\nTry 'ezio-fuse --help'\n", err)
		return exitUsage
	}
	if line.version {
		_, _ = fmt.Fprintf(stdout, "ezio-fuse %s\n", version())
		return exitOK
	}

	logger := zerolog.New(zerolog.ConsoleWriter{Out: stderr, TimeFormat: time.RFC3339}).
		With().Timestamp().Logger()
	if line.debug {
		logger = logger.Level(zerolog.DebugLevel)
	} else {
		logger = logger.Level(zerolog.InfoLevel)
	}
	return serve(line, logger)
}

// newFlagSet defines the flags into line. helpText lists them; a test keeps
// the two in step.
func newFlagSet(line *commandLine) *flag.FlagSet {
	flags := flag.NewFlagSet("ezio-fuse", flag.ContinueOnError)
	// run prints the help text and the errors itself.
	flags.SetOutput(io.Discard)
	flags.Usage = func() {}
	// A short name shares the variable of its long name. --debug has none:
	// -d is the device, and a mistake there must not pass silently.
	// -h and --help are built into the flag package.
	for _, name := range []string{"d", "device"} {
		flags.StringVar(&line.device, name, "", "block device or regular file to serve")
	}
	for _, name := range []string{"w", "read-write"} {
		flags.BoolVar(&line.readWrite, name, false, "allow writes")
	}
	for _, name := range []string{"a", "allow-other"} {
		flags.BoolVar(&line.allowOther, name, false, "let other users use the mount")
	}
	for _, name := range []string{"v", "version"} {
		flags.BoolVar(&line.version, name, false, "print the version and exit")
	}
	flags.BoolVar(&line.debug, "debug", false, "log every FUSE request")
	return flags
}

func parseArgs(args []string) (commandLine, error) {
	var line commandLine
	flags := newFlagSet(&line)
	if err := flags.Parse(args); err != nil {
		return line, err
	}
	if line.version {
		return line, nil
	}
	if line.device == "" {
		return line, errors.New("--device is required")
	}
	if flags.NArg() != 1 {
		return line, errors.New("exactly one MOUNTPOINT is required, after the options")
	}
	line.mountpoint = flags.Arg(0)
	return line, nil
}

// serve mounts the device and blocks until the mount ends. It returns
// exitOK only when the mount, the unmount and the final sync succeeded.
func serve(line commandLine, logger zerolog.Logger) int {
	device, err := blockdev.Open(line.device, line.readWrite)
	if err != nil {
		if errors.Is(err, syscall.EBUSY) {
			err = fmt.Errorf("%w: the device is in use, for example by a mounted filesystem", err)
		}
		logger.Error().Err(err).Msg("open device")
		return exitError
	}

	fileSystem := filesystem.New(device, filesystem.Config{
		ReadOnly:   !line.readWrite,
		AllowOther: line.allowOther,
		Debug:      line.debug,
	})
	server, err := fileSystem.Mount(line.mountpoint)
	if err != nil {
		logger.Error().Err(err).Str("mountpoint", line.mountpoint).Msg("mount")
		_ = device.Close()
		return exitError
	}
	logger.Info().
		Str("device", line.device).
		Int64("size", device.Size()).
		Bool("read_write", line.readWrite).
		Str("mountpoint", line.mountpoint).
		Msg("mounted")

	waitUnmount(server, logger)

	code := exitOK
	// The final sync also reports an error that a client fsync took first.
	if err := device.Sync(); err != nil {
		logger.Error().Err(err).Msg("final device sync failed: data may be lost")
		code = exitError
	}
	if err := device.Close(); err != nil {
		logger.Error().Err(err).Msg("close device")
		code = exitError
	}
	if code == exitOK {
		logger.Info().Msg("unmounted and synced")
	}
	return code
}

// waitUnmount returns when the mount is gone: after SIGINT or SIGTERM, or
// after an external umount. A busy mount stays served, and a later signal
// tries again.
func waitUnmount(server *fuse.Server, logger zerolog.Logger) {
	done := make(chan struct{})
	go func() {
		server.Wait()
		close(done)
	}()

	signals := make(chan os.Signal, 1)
	signal.Notify(signals, syscall.SIGINT, syscall.SIGTERM)
	defer signal.Stop(signals)

	for {
		select {
		case <-done:
			return
		case received := <-signals:
			logger.Info().Str("signal", received.String()).Msg("unmounting")
			if err := server.Unmount(); err != nil {
				logger.Error().Err(err).Msg("unmount failed, still serving; send the signal again to retry")
				continue
			}
			<-done
			return
		}
	}
}

func version() string {
	info, ok := debug.ReadBuildInfo()
	if !ok || info.Main.Version == "" || info.Main.Version == "(devel)" {
		return "dev"
	}
	return info.Main.Version
}
