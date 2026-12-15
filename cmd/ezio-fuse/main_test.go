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
		{name: "version", args: []string{"--version"}, want: commandLine{version: true}},
		{name: "help", args: []string{"--help"}, help: true},
		{name: "no device", args: []string{"/mnt"}, wantErr: true},
		{name: "no mountpoint", args: []string{"--device", "/dev/sda1"}, wantErr: true},
		{name: "two mountpoints", args: []string{"--device", "/dev/sda1", "/a", "/b"}, wantErr: true},
		{name: "option after mountpoint", args: []string{"--device", "/dev/sda1", "/mnt", "--read-write"}, wantErr: true},
		{name: "unknown option", args: []string{"--device", "/dev/sda1", "--torrent", "x", "/mnt"}, wantErr: true},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, err := parseArgs(tt.args, io.Discard)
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

func TestRunVersionAndUsage(t *testing.T) {
	var stdout bytes.Buffer
	if code := run([]string{"--version"}, &stdout, io.Discard); code != exitOK {
		t.Errorf("--version exit code = %d, want %d", code, exitOK)
	}
	if !strings.HasPrefix(stdout.String(), "ezio-fuse ") {
		t.Errorf("--version printed %q", stdout.String())
	}
	if code := run(nil, io.Discard, io.Discard); code != exitUsage {
		t.Errorf("no arguments exit code = %d, want %d", code, exitUsage)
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
