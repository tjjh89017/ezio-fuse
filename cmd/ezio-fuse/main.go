// SPDX-License-Identifier: GPL-2.0-or-later

// Command ezio-fuse mounts a block device as a directory of files named by a
// hex byte offset on the device.
package main

import (
	"errors"
	"flag"
	"fmt"
	"io"
	"math"
	"os"
	"os/signal"
	"runtime/debug"
	"strconv"
	"syscall"
	"time"

	"github.com/rs/zerolog"

	"github.com/tjjh89017/ezio-fuse/internal/blockdev"
	"github.com/tjjh89017/ezio-fuse/internal/filesystem"
)

// busyRetry is how long a busy unmount is retried before it is reported.
const busyRetry = time.Second

const (
	exitOK    = 0
	exitError = 1
	exitUsage = 2
)

type commandLine struct {
	device     string
	offset     int64
	readOnly   bool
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
  ezio-fuse --device PATH [--offset N] [--ro | --rw] [--allow-other]
            [--debug] MOUNTPOINT
  ezio-fuse --version
  ezio-fuse --help

Options, before MOUNTPOINT:
  -d, --device PATH        block device or regular file to serve (required)
  -o, --offset N           device byte where the served area starts, in
                           decimal or 0x hex (default: 0)
  -r, --ro, --read-only    read-only (the default)
  -w, --rw, --read-write   allow writes
  -a, --allow-other        let other users use the mount (default: off)
      --debug              log every FUSE request (default: off)
  -v, --version            print the version and exit
  -h, --help               print this help and exit

Names: MOUNTPOINT/20000 starts at byte N + 0x20000 of the device. Any hex
name works, with any zero padding: 0, 00, 1A. Read-only, each name exists
and ends at the device end. With --rw the directory starts empty, and a
client creates its files.

Examples:
  sudo ezio-fuse --device /dev/sda1 --ro /mnt/ezio/sda1   # seed
  sudo ezio-fuse --device /dev/sdb1 --rw /mnt/ezio/sda1   # restore
  sudo umount /mnt/ezio/sda1                              # unmount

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
	for _, name := range []string{"o", "offset"} {
		flags.Var((*offsetValue)(&line.offset), name, "device byte where the served area starts")
	}
	for _, name := range []string{"r", "ro", "read-only"} {
		flags.BoolVar(&line.readOnly, name, false, "read-only (the default)")
	}
	for _, name := range []string{"w", "rw", "read-write"} {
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
	// Only a read-write name allows writes. A read-only and a read-write name
	// together, with any value, are a usage error, so that a mistyped mode
	// never reaches the device.
	var readOnlyGiven, readWriteGiven bool
	flags.Visit(func(f *flag.Flag) {
		switch f.Name {
		case "r", "ro", "read-only":
			readOnlyGiven = true
		case "w", "rw", "read-write":
			readWriteGiven = true
		}
	})
	if readOnlyGiven && readWriteGiven {
		return line, errors.New("--ro and --rw cannot be used together")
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

// offsetValue is the flag value of --offset.
type offsetValue int64

func (v *offsetValue) String() string { return strconv.FormatInt(int64(*v), 10) }

func (v *offsetValue) Set(text string) error {
	off, err := parseOffset(text)
	if err != nil {
		return err
	}
	*v = offsetValue(off)
	return nil
}

// parseOffset reads a decimal number, or a hex number after 0x or 0X. It
// does not guess the base: hex digits need 0x, and a decimal number with a
// leading zero is refused, because it can be a copied file name, which is
// hex. strconv base 0 is not used, because it accepts octal and underscores.
func parseOffset(text string) (int64, error) {
	digits, base := text, 10
	if len(text) > 2 && text[0] == '0' && (text[1] == 'x' || text[1] == 'X') {
		digits, base = text[2:], 16
	}
	if digits == "" {
		return 0, fmt.Errorf("%q is not a number: write decimal digits, or 0x and hex digits", text)
	}
	for _, c := range []byte(digits) {
		decimal := c >= '0' && c <= '9'
		hex := (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
		switch {
		case decimal, base == 16 && hex:
		case hex:
			return 0, fmt.Errorf("%q has hex digits: write 0x for hex, for example 0x%s", text, digits)
		default:
			return 0, fmt.Errorf("%q is not a number: write decimal digits, or 0x and hex digits", text)
		}
	}
	if base == 10 && len(digits) > 1 && digits[0] == '0' {
		return 0, fmt.Errorf("%q starts with 0: write 0x for hex, or the decimal number without leading zeros", text)
	}
	off, err := strconv.ParseInt(digits, base, 64)
	if err != nil {
		return 0, fmt.Errorf("%q is larger than %d", text, int64(math.MaxInt64))
	}
	return off, nil
}

// offsetWarning returns the warning for an offset that is not aligned, or
// "" for an aligned offset. A partition always starts at a sector, so an
// offset off the sector size is probably a typing error.
func offsetWarning(offset, sectorSize int64) string {
	switch {
	case offset%sectorSize != 0:
		return "offset is not a multiple of the sector size; check that it is correct"
	case offset%4096 != 0:
		return "offset is not a multiple of 4096: the data is correct, but the I/O can be slower"
	default:
		return ""
	}
}

// serve mounts the device and blocks until the mount ends. It returns
// exitOK only when the mount, the unmount and the final sync succeeded.
func serve(line commandLine, logger zerolog.Logger) int {
	// Catch the signals before the mount: a signal that arrives during the
	// mount unmounts right after it, instead of killing the daemon.
	stop := &shutdown{signals: catchSignals(), logger: logger}

	device, err := blockdev.Open(line.device, line.readWrite, line.offset)
	if err != nil {
		if errors.Is(err, syscall.EBUSY) {
			err = fmt.Errorf("%w: the device is in use, for example by a mounted filesystem", err)
		}
		logger.Error().Err(err).Msg("open device")
		return exitError
	}

	if warning := offsetWarning(device.Base(), device.SectorSize()); warning != "" {
		base := device.Base()
		logger.Warn().
			Str("offset", fmt.Sprintf("%#x (%d)", base, base)).
			Int64("sector_size", device.SectorSize()).
			Msg(warning)
	}

	fileSystem := filesystem.New(device, filesystem.Config{
		ReadOnly:   !line.readWrite,
		AllowOther: line.allowOther,
		Debug:      line.debug,
		Logger:     logger,
	})
	server, err := fileSystem.Mount(line.mountpoint)
	if err != nil {
		logger.Error().Err(err).Str("mountpoint", line.mountpoint).Msg("mount")
		_ = device.Close()
		return exitError
	}
	mounted := logger.Info().Str("device", line.device)
	if base := device.Base(); base != 0 {
		mounted = mounted.Str("offset", fmt.Sprintf("%#x (%d)", base, base)).
			Int64("served_size", device.Size())
	} else {
		mounted = mounted.Int64("size", device.Size())
	}
	mounted.Str("mode", accessMode(line.readWrite)).
		Str("mountpoint", line.mountpoint).
		Msg("mounted")

	done := make(chan struct{})
	go func() {
		server.Wait()
		close(done)
	}()
	stop.waitUnmount(done, func() error {
		return unmount(line.mountpoint, syscall.Unmount, server.Unmount, time.Sleep)
	})

	code := exitOK
	// The final sync also reports an error that a client fsync took first.
	if err := stop.sync(device.Sync); err != nil {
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

// unmount calls umount(2) first, which reports the real errno. go-fuse would
// fall back to fusermount3 after any umount error, also EBUSY as root, and
// fusermount3 can then fail for another reason, such as an AppArmor
// denial, which hides that a program still uses the mount. Without
// CAP_SYS_ADMIN umount gives EPERM, and fusermount3 unmounts.
//
// EBUSY is retried for busyRetry in total: a script that stops the client
// and sends SIGTERM at once can still hold the last file for a moment.
func unmount(
	mountpoint string, umount func(string, int) error, fallback func() error, sleep func(time.Duration),
) error {
	err := umount(mountpoint, 0)
	delay := 5 * time.Millisecond
	for waited := time.Duration(0); errors.Is(err, syscall.EBUSY) && waited < busyRetry; delay *= 2 {
		step := min(delay, busyRetry-waited)
		sleep(step)
		waited += step
		err = umount(mountpoint, 0)
	}
	switch {
	case err == nil:
		return nil
	case errors.Is(err, syscall.EBUSY):
		return fmt.Errorf("%w: a program still uses the mount, for example an open file or a shell in it", err)
	default:
		return fallback()
	}
}

// catchSignals catches SIGINT, SIGTERM and SIGHUP until the process ends, so
// that no signal can skip the unmount and the final sync.
func catchSignals() <-chan os.Signal {
	// A log write to a closed pipe (ezio-fuse 2>&1 | tee) raises SIGPIPE,
	// which would kill the daemon before the sync.
	signal.Ignore(syscall.SIGPIPE)
	wanted := []os.Signal{syscall.SIGTERM}
	// Notify would enable a signal that the parent ignored (nohup, a
	// background job of a script), so keep those ignored.
	for _, candidate := range []os.Signal{syscall.SIGINT, syscall.SIGHUP} {
		if !signal.Ignored(candidate) {
			wanted = append(wanted, candidate)
		}
	}
	signals := make(chan os.Signal, 1)
	signal.Notify(signals, wanted...)
	return signals
}

// shutdown turns a signal into an unmount. It never stops catching signals.
type shutdown struct {
	signals <-chan os.Signal
	logger  zerolog.Logger
}

// waitUnmount returns when done is closed: after a signal and a successful
// unmount, or after an external umount. A busy mount stays served, and a
// later signal tries again.
func (s *shutdown) waitUnmount(done <-chan struct{}, unmount func() error) {
	for {
		select {
		case <-done:
			return
		case received := <-s.signals:
			s.logger.Info().Str("signal", received.String()).Msg("unmounting")
			if err := unmount(); err != nil {
				s.logger.Error().Err(err).Msg("unmount failed, still serving; send the signal again to retry")
				continue
			}
			<-done
			return
		}
	}
}

// sync runs syncDevice. A signal during the sync is logged and ignored, so
// that the sync always completes.
func (s *shutdown) sync(syncDevice func() error) error {
	s.logger.Info().Msg("syncing the device")
	result := make(chan error, 1)
	go func() { result <- syncDevice() }()
	for {
		select {
		case err := <-result:
			return err
		case received := <-s.signals:
			s.logger.Warn().Str("signal", received.String()).Msg("sync in progress, the signal is ignored")
		}
	}
}

func accessMode(readWrite bool) string {
	if readWrite {
		return "rw"
	}
	return "ro"
}

func version() string {
	info, ok := debug.ReadBuildInfo()
	if !ok || info.Main.Version == "" || info.Main.Version == "(devel)" {
		return "dev"
	}
	return info.Main.Version
}
