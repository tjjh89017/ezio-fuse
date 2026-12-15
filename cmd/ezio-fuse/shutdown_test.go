// SPDX-License-Identifier: GPL-2.0-or-later

package main

import (
	"bytes"
	"errors"
	"os"
	"strings"
	"syscall"
	"testing"

	"github.com/rs/zerolog"
)

func TestUnmount(t *testing.T) {
	fallbackErr := errors.New("fusermount3: failed to unmount: Permission denied")
	tests := []struct {
		name         string
		umountErr    error
		wantErr      error
		wantText     string
		wantFallback bool
	}{
		{name: "umount succeeds", umountErr: nil},
		{name: "busy", umountErr: syscall.EBUSY, wantErr: syscall.EBUSY, wantText: "a program still uses the mount"},
		{name: "not root", umountErr: syscall.EPERM, wantErr: fallbackErr, wantFallback: true},
		{name: "already gone", umountErr: syscall.EINVAL, wantErr: fallbackErr, wantFallback: true},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			fellBack := false
			umount := func(path string, flags int) error {
				if path != "/mnt/ezio" || flags != 0 {
					t.Errorf("umount(%q, %d), want /mnt/ezio and 0", path, flags)
				}
				return tt.umountErr
			}
			err := unmount("/mnt/ezio", umount, func() error {
				fellBack = true
				return fallbackErr
			})
			if !errors.Is(err, tt.wantErr) || (tt.wantErr == nil) != (err == nil) {
				t.Errorf("unmount() = %v, want %v", err, tt.wantErr)
			}
			if err != nil && !strings.Contains(err.Error(), tt.wantText) {
				t.Errorf("unmount() = %v, want the text %q", err, tt.wantText)
			}
			if fellBack != tt.wantFallback {
				t.Errorf("fallback called = %v, want %v", fellBack, tt.wantFallback)
			}
		})
	}
}

// fakeMount counts unmount calls. Each call takes its result from results,
// and a nil result ends the mount.
type fakeMount struct {
	done    chan struct{}
	called  chan struct{}
	results []error
	calls   int
}

func newFakeMount(results ...error) *fakeMount {
	return &fakeMount{done: make(chan struct{}), called: make(chan struct{}, len(results)), results: results}
}

func (m *fakeMount) unmount() error {
	err := m.results[m.calls]
	m.calls++
	if err == nil {
		close(m.done)
	}
	m.called <- struct{}{}
	return err
}

func TestWaitUnmount(t *testing.T) {
	tests := []struct {
		name string
		// early signals arrive before waitUnmount starts, as during the mount.
		early     int
		late      int
		results   []error
		external  bool
		wantCalls int
	}{
		{name: "signal", late: 1, results: []error{nil}, wantCalls: 1},
		{name: "signal during the mount", early: 1, results: []error{nil}, wantCalls: 1},
		{name: "busy then success", late: 2, results: []error{syscall.EBUSY, nil}, wantCalls: 2},
		{name: "external umount", external: true, results: []error{}, wantCalls: 0},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			signals := make(chan os.Signal, 1)
			var log bytes.Buffer
			stop := &shutdown{signals: signals, logger: zerolog.New(&log)}
			mount := newFakeMount(tt.results...)
			for range tt.early {
				signals <- syscall.SIGTERM
			}

			returned := make(chan struct{})
			go func() {
				stop.waitUnmount(mount.done, mount.unmount)
				close(returned)
			}()
			if tt.external {
				close(mount.done)
			}
			for range tt.late {
				signals <- syscall.SIGINT
				<-mount.called
			}
			<-returned

			if mount.calls != tt.wantCalls {
				t.Errorf("unmount called %d times, want %d", mount.calls, tt.wantCalls)
			}
			if tt.wantCalls > 1 && !strings.Contains(log.String(), "still serving") {
				t.Errorf("log %q does not report the busy mount", log.String())
			}
		})
	}
}

func TestSyncIgnoresSignals(t *testing.T) {
	signals := make(chan os.Signal)
	var log bytes.Buffer
	stop := &shutdown{signals: signals, logger: zerolog.New(&log)}
	release := make(chan struct{})
	syncErr := errors.New("sync failed")

	result := make(chan error)
	go func() {
		result <- stop.sync(func() error {
			<-release
			return syncErr
		})
	}()
	// An unbuffered send returns only when sync took the signal.
	signals <- syscall.SIGTERM
	signals <- syscall.SIGHUP
	close(release)

	if err := <-result; !errors.Is(err, syncErr) {
		t.Errorf("sync() = %v, want %v", err, syncErr)
	}
	for _, want := range []string{"syncing the device", "sync in progress"} {
		if !strings.Contains(log.String(), want) {
			t.Errorf("log %q does not contain %q", log.String(), want)
		}
	}
}
