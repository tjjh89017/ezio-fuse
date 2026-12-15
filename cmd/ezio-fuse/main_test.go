// SPDX-License-Identifier: GPL-2.0-or-later

package main

import (
	"bytes"
	"errors"
	"flag"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestParseArgs(t *testing.T) {
	tests := []struct {
		name    string
		args    []string
		want    commandLine
		wantErr bool
		help    bool
	}{
		{
			name: "read-only",
			args: []string{"--device", "/dev/sda1", "/mnt/ezio/sda1"},
			want: commandLine{device: "/dev/sda1", mountpoint: "/mnt/ezio/sda1"},
		},
		{
			name: "all options",
			args: []string{"--device=/dev/sda1", "--rw", "--allow-other", "--debug", "/mnt"},
			want: commandLine{device: "/dev/sda1", readWrite: true, allowOther: true, debug: true, mountpoint: "/mnt"},
		},
		{
			name: "short names",
			args: []string{"-d", "/dev/sda1", "-w", "-a", "--debug", "/mnt"},
			want: commandLine{device: "/dev/sda1", readWrite: true, allowOther: true, debug: true, mountpoint: "/mnt"},
		},
		{
			name: "short and long names mixed",
			args: []string{"-d=/dev/sda1", "--rw", "-a", "/mnt"},
			want: commandLine{device: "/dev/sda1", readWrite: true, allowOther: true, mountpoint: "/mnt"},
		},
		{name: "version", args: []string{"--version"}, want: commandLine{version: true}},
		{name: "short version", args: []string{"-v"}, want: commandLine{version: true}},
		{name: "combined short names", args: []string{"-d", "/dev/sda1", "-wa", "/mnt"}, wantErr: true},
		{name: "help", args: []string{"--help"}, help: true},
		{name: "short help", args: []string{"-h"}, help: true},
		{name: "no arguments", args: nil, wantErr: true},
		{name: "no device", args: []string{"/mnt"}, wantErr: true},
		{name: "no mountpoint", args: []string{"--device", "/dev/sda1"}, wantErr: true},
		{name: "two mountpoints", args: []string{"--device", "/dev/sda1", "/a", "/b"}, wantErr: true},
		{name: "option after mountpoint", args: []string{"--device", "/dev/sda1", "/mnt", "--rw"}, wantErr: true},
		{
			name: "explicit read-only",
			args: []string{"--device", "/dev/sda1", "--ro", "/mnt"},
			want: commandLine{device: "/dev/sda1", readOnly: true, mountpoint: "/mnt"},
		},
		{
			name: "short read-only",
			args: []string{"-d", "/dev/sda1", "-r", "/mnt"},
			want: commandLine{device: "/dev/sda1", readOnly: true, mountpoint: "/mnt"},
		},
		{
			name: "rw false is read-only",
			args: []string{"--device", "/dev/sda1", "--rw=false", "/mnt"},
			want: commandLine{device: "/dev/sda1", mountpoint: "/mnt"},
		},
		{name: "ro and rw", args: []string{"--device", "/dev/sda1", "--ro", "--rw", "/mnt"}, wantErr: true},
		{name: "rw and ro", args: []string{"--device", "/dev/sda1", "--rw", "--ro", "/mnt"}, wantErr: true},
		{name: "short ro and rw", args: []string{"-d", "/dev/sda1", "-r", "-w", "/mnt"}, wantErr: true},
		{name: "short and long", args: []string{"-d", "/dev/sda1", "-w", "--ro", "/mnt"}, wantErr: true},
		{name: "rw and ro false", args: []string{"--device", "/dev/sda1", "--rw", "--ro=false", "/mnt"}, wantErr: true},
		{
			name: "read-write alias",
			args: []string{"--device", "/dev/sda1", "--read-write", "/mnt"},
			want: commandLine{device: "/dev/sda1", readWrite: true, mountpoint: "/mnt"},
		},
		{
			name: "read-only alias",
			args: []string{"--device", "/dev/sda1", "--read-only", "/mnt"},
			want: commandLine{device: "/dev/sda1", readOnly: true, mountpoint: "/mnt"},
		},
		{
			name: "two read-write names",
			args: []string{"--device", "/dev/sda1", "--rw", "--read-write", "-w", "/mnt"},
			want: commandLine{device: "/dev/sda1", readWrite: true, mountpoint: "/mnt"},
		},
		{
			name: "two read-only names",
			args: []string{"--device", "/dev/sda1", "-r", "--read-only", "/mnt"},
			want: commandLine{device: "/dev/sda1", readOnly: true, mountpoint: "/mnt"},
		},
		{name: "read-only and read-write", args: []string{"--device", "/dev/sda1", "--read-only", "--read-write", "/mnt"}, wantErr: true},
		{name: "ro and read-write", args: []string{"--device", "/dev/sda1", "--ro", "--read-write", "/mnt"}, wantErr: true},
		{name: "read-write and r", args: []string{"--device", "/dev/sda1", "--read-write", "-r", "/mnt"}, wantErr: true},
		{name: "read-only and w", args: []string{"--device", "/dev/sda1", "--read-only", "-w", "/mnt"}, wantErr: true},
		{name: "rw and read-only false", args: []string{"--device", "/dev/sda1", "--rw", "--read-only=false", "/mnt"}, wantErr: true},
		{name: "unknown option", args: []string{"--device", "/dev/sda1", "--torrent", "x", "/mnt"}, wantErr: true},
		{
			name: "offset",
			args: []string{"--device", "/dev/sda", "--offset", "1048576", "/mnt"},
			want: commandLine{device: "/dev/sda", offset: 1048576, mountpoint: "/mnt"},
		},
		{
			name: "short offset in hex",
			args: []string{"-d", "/dev/sda", "-o", "0x100000", "/mnt"},
			want: commandLine{device: "/dev/sda", offset: 0x100000, mountpoint: "/mnt"},
		},
		{name: "bad offset", args: []string{"-d", "/dev/sda", "-o", "AABBCC", "/mnt"}, wantErr: true},
		{name: "empty offset", args: []string{"-d", "/dev/sda", "--offset=", "/mnt"}, wantErr: true},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, err := parseArgs(tt.args)
			if tt.help {
				if !errors.Is(err, flag.ErrHelp) {
					t.Fatalf("parseArgs() error = %v, want flag.ErrHelp", err)
				}
				return
			}
			if (err != nil) != tt.wantErr {
				t.Fatalf("parseArgs() error = %v, wantErr %v", err, tt.wantErr)
			}
			if err == nil && got != tt.want {
				t.Errorf("parseArgs() = %+v, want %+v", got, tt.want)
			}
		})
	}
}

func TestParseOffset(t *testing.T) {
	tests := []struct {
		text    string
		want    int64
		wantErr string
	}{
		{text: "0", want: 0},
		{text: "12345", want: 12345},
		{text: "1048576", want: 1 << 20},
		{text: "0x0", want: 0},
		{text: "0x3039", want: 12345},
		{text: "0X3039", want: 12345},
		{text: "0xaBcD", want: 0xabcd},
		{text: "0x00010", want: 0x10},
		{text: "9223372036854775807", want: 1<<63 - 1},
		{text: "0x7fffffffffffffff", want: 1<<63 - 1},
		{text: "", wantErr: "not a number"},
		{text: "0x", wantErr: "not a number"},
		{text: "AABBCC", wantErr: "write 0x for hex"},
		{text: "1f", wantErr: "write 0x for hex"},
		{text: "0100000", wantErr: "write 0x for hex"},
		{text: "00", wantErr: "write 0x for hex"},
		{text: "+5", wantErr: "not a number"},
		{text: "-5", wantErr: "not a number"},
		{text: "0x-5", wantErr: "not a number"},
		{text: "1_000", wantErr: "not a number"},
		{text: "0x1_0", wantErr: "not a number"},
		{text: "0o17", wantErr: "not a number"},
		{text: "0b101", wantErr: "write 0x for hex"},
		{text: "1M", wantErr: "not a number"},
		{text: "1k", wantErr: "not a number"},
		{text: " 5", wantErr: "not a number"},
		{text: "0x 5", wantErr: "not a number"},
		{text: "9223372036854775808", wantErr: "larger than"},
		{text: "0x8000000000000000", wantErr: "larger than"},
		{text: "0x10000000000000000", wantErr: "larger than"},
	}
	for _, tt := range tests {
		t.Run(tt.text, func(t *testing.T) {
			got, err := parseOffset(tt.text)
			if tt.wantErr != "" {
				if err == nil || !strings.Contains(err.Error(), tt.wantErr) {
					t.Fatalf("parseOffset(%q) = %d, %v, want an error with %q", tt.text, got, err, tt.wantErr)
				}
				return
			}
			if err != nil || got != tt.want {
				t.Errorf("parseOffset(%q) = %d, %v, want %d", tt.text, got, err, tt.want)
			}
		})
	}
}

func TestOffsetWarning(t *testing.T) {
	const sector = "offset is not a multiple of the sector size; check that it is correct"
	const page = "offset is not a multiple of 4096: the data is correct, but the I/O can be slower"
	tests := []struct {
		offset, sectorSize int64
		want               string
	}{
		{offset: 0, sectorSize: 512, want: ""},
		{offset: 0, sectorSize: 4096, want: ""},
		{offset: 512, sectorSize: 512, want: page},
		{offset: 512, sectorSize: 4096, want: sector},
		{offset: 4096, sectorSize: 512, want: ""},
		{offset: 4096, sectorSize: 4096, want: ""},
		{offset: 63 * 512, sectorSize: 512, want: page},
		{offset: 63 * 512, sectorSize: 4096, want: sector},
		{offset: 2048 * 512, sectorSize: 4096, want: ""},
		{offset: 12345, sectorSize: 512, want: sector},
		{offset: 12345, sectorSize: 4096, want: sector},
	}
	for _, tt := range tests {
		if got := offsetWarning(tt.offset, tt.sectorSize); got != tt.want {
			t.Errorf("offsetWarning(%d, %d) = %q, want %q", tt.offset, tt.sectorSize, got, tt.want)
		}
	}
}

func TestRunHelpVersionAndUsage(t *testing.T) {
	tests := []struct {
		name       string
		args       []string
		wantCode   int
		wantStdout string
		wantStderr string
	}{
		{name: "help", args: []string{"--help"}, wantCode: exitOK, wantStdout: helpText},
		{name: "short help", args: []string{"-h"}, wantCode: exitOK, wantStdout: helpText},
		{name: "version", args: []string{"--version"}, wantCode: exitOK, wantStdout: "ezio-fuse "},
		{name: "no arguments", wantCode: exitUsage, wantStderr: "Try 'ezio-fuse --help'"},
		{name: "unknown option", args: []string{"--torrent", "x"}, wantCode: exitUsage, wantStderr: "Try 'ezio-fuse --help'"},
		{name: "bad offset", args: []string{"-d", "/dev/sda", "-o", "AABBCC", "/mnt"}, wantCode: exitUsage, wantStderr: "write 0x for hex"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			var stdout, stderr bytes.Buffer
			if code := run(tt.args, &stdout, &stderr); code != tt.wantCode {
				t.Errorf("exit code = %d, want %d", code, tt.wantCode)
			}
			if !strings.HasPrefix(stdout.String(), tt.wantStdout) {
				t.Errorf("stdout = %q, want prefix %q", stdout.String(), tt.wantStdout)
			}
			if !strings.Contains(stderr.String(), tt.wantStderr) {
				t.Errorf("stderr = %q, want %q", stderr.String(), tt.wantStderr)
			}
			if tt.wantCode == exitUsage && stdout.Len() != 0 {
				t.Errorf("a usage error printed %q to stdout", stdout.String())
			}
		})
	}
}

func TestHelpTextListsEveryFlag(t *testing.T) {
	var line commandLine
	newFlagSet(&line).VisitAll(func(f *flag.Flag) {
		name := "--" + f.Name
		if len(f.Name) == 1 {
			name = "-" + f.Name + ", --"
		}
		if !strings.Contains(helpText, name) {
			t.Errorf("help text does not list %s", name)
		}
	})
	number := 0
	for text := range strings.SplitSeq(helpText, "\n") {
		number++
		if len(text) > 79 {
			t.Errorf("help line %d is %d columns long", number, len(text))
		}
	}
	if lines := strings.Count(helpText, "\n"); lines > 40 {
		t.Errorf("help text has %d lines, want at most 40", lines)
	}
}

// TestHelpTextColumns checks that the descriptions of the options and the
// comments of the examples each start in one column.
func TestHelpTextColumns(t *testing.T) {
	section := ""
	columns := map[string]map[int][]string{}
	for text := range strings.SplitSeq(helpText, "\n") {
		if text != "" && !strings.HasPrefix(text, " ") {
			section = text
			continue
		}
		column := -1
		switch section {
		case "Options, before MOUNTPOINT:":
			start := len(text) - len(strings.TrimLeft(text, " "))
			if gap := strings.Index(text[start:], "  "); gap >= 0 {
				rest := text[start+gap:]
				column = start + gap + len(rest) - len(strings.TrimLeft(rest, " "))
			}
		case "Examples:":
			column = strings.Index(text, "#")
		}
		if column >= 0 {
			if columns[section] == nil {
				columns[section] = map[int][]string{}
			}
			columns[section][column] = append(columns[section][column], text)
		}
	}
	for _, section := range []string{"Options, before MOUNTPOINT:", "Examples:"} {
		if len(columns[section]) != 1 {
			t.Errorf("%s: lines start their text in %d columns: %v", section, len(columns[section]), columns[section])
		}
	}
}

// TestServeRejectsOffsetPastEnd checks that an offset at the device end
// fails before the mount, with exit code 1.
func TestServeRejectsOffsetPastEnd(t *testing.T) {
	path := filepath.Join(t.TempDir(), "disk.img")
	if err := os.WriteFile(path, make([]byte, 4096), 0o600); err != nil {
		t.Fatal(err)
	}
	var stderr bytes.Buffer
	args := []string{"--device", path, "--offset", "0x1000", t.TempDir()}
	if code := run(args, io.Discard, &stderr); code != exitError {
		t.Errorf("exit code = %d, want %d", code, exitError)
	}
	if !strings.Contains(stderr.String(), "offset is not before the device end") {
		t.Errorf("stderr = %q, want the offset message", stderr.String())
	}
}

func TestServeRejectsBadDevice(t *testing.T) {
	var stderr bytes.Buffer
	args := []string{"--device", t.TempDir(), t.TempDir()}
	if code := run(args, io.Discard, &stderr); code != exitError {
		t.Errorf("exit code = %d, want %d", code, exitError)
	}
	if !strings.Contains(stderr.String(), "not a block device or regular file") {
		t.Errorf("stderr = %q, want the file type message", stderr.String())
	}
}
