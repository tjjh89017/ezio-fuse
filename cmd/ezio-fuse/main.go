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

func run(args []string, stdout, stderr io.Writer) int {
	line, err := parseArgs(args, stderr)
	if errors.Is(err, flag.ErrHelp) {
		return exitOK
	}
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "ezio-fuse: %v\n", err)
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

func parseArgs(args []string, stderr io.Writer) (commandLine, error) {
	var line commandLine
	flags := flag.NewFlagSet("ezio-fuse", flag.ContinueOnError)
	flags.SetOutput(stderr)
	flags.StringVar(&line.device, "device", "", "block device or regular file to serve (required)")
	flags.BoolVar(&line.readWrite, "read-write", false, "allow writes; the default is read-only")
	flags.BoolVar(&line.allowOther, "allow-other", false, "let users other than the mounting user access the mount")
	flags.BoolVar(&line.debug, "debug", false, "log every FUSE request")
	flags.BoolVar(&line.version, "version", false, "print the version and exit")
	flags.Usage = func() {
		_, _ = fmt.Fprintf(stderr, "Usage: ezio-fuse --device PATH [--read-write] [--allow-other] [--debug] MOUNTPOINT\n"+
			"       ezio-fuse --version\n\nOptions:\n")
		flags.PrintDefaults()
	}
	if err := flags.Parse(args); err != nil {
		return line, err
	}
	if line.version {
		return line, nil
	}
	if line.device == "" {
		flags.Usage()
		return line, errors.New("--device is required")
	}
	if flags.NArg() != 1 {
		flags.Usage()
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
