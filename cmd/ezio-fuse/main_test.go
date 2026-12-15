// SPDX-License-Identifier: GPL-2.0-or-later

package main

import (
	"bytes"
	"errors"
	"flag"
	"io"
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
			args: []string{"--device=/dev/sda1", "--read-write", "--allow-other", "--debug", "/mnt"},
			want: commandLine{device: "/dev/sda1", readWrite: true, allowOther: true, debug: true, mountpoint: "/mnt"},
		},
		{
			name: "short names",
			args: []string{"-d", "/dev/sda1", "-w", "-a", "--debug", "/mnt"},
			want: commandLine{device: "/dev/sda1", readWrite: true, allowOther: true, debug: true, mountpoint: "/mnt"},
		},
		{
			name: "short and long names mixed",
			args: []string{"-d=/dev/sda1", "--read-write", "-a", "/mnt"},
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
		{name: "option after mountpoint", args: []string{"--device", "/dev/sda1", "/mnt", "--read-write"}, wantErr: true},
		{name: "unknown option", args: []string{"--device", "/dev/sda1", "--torrent", "x", "/mnt"}, wantErr: true},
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
