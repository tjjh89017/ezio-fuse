// SPDX-License-Identifier: GPL-2.0-or-later

package filesystem

import (
	"errors"
	"math"
	"strings"
	"testing"
)

func TestParseName(t *testing.T) {
	tests := []struct {
		name    string
		want    int64
		wantErr error
	}{
		{name: "0", want: 0},
		{name: "00", want: 0},
		{name: "0000000000000000", want: 0},
		{name: strings.Repeat("0", 255), want: 0},
		{name: "1", want: 1},
		{name: "1a", want: 0x1a},
		{name: "1A", want: 0x1a},
		{name: "001A", want: 0x1a},
		{name: "abcdef", want: 0xabcdef},
		{name: "ABCDEF", want: 0xabcdef},
		{name: "0000000000020000", want: 0x20000},
		{name: "7fffffffffffffff", want: math.MaxInt64},
		{name: "00000007fffffffffffffff", want: math.MaxInt64},
		{name: strings.Repeat("0", 30) + "12345", want: 0x12345},
		{name: "8000000000000000", wantErr: errOutOfRange},
		{name: "ffffffffffffffff", wantErr: errOutOfRange},
		{name: "10000000000000000", wantErr: errOutOfRange},
		{name: "1" + strings.Repeat("0", 30), wantErr: errOutOfRange},
		{name: "", wantErr: errMalformed},
		{name: "0x10", wantErr: errMalformed},
		{name: "-1", wantErr: errMalformed},
		{name: "+1", wantErr: errMalformed},
		{name: "10.bin", wantErr: errMalformed},
		{name: "g", wantErr: errMalformed},
		{name: " 1", wantErr: errMalformed},
		{name: "1 ", wantErr: errMalformed},
		{name: "1_000", wantErr: errMalformed},
		{name: ".parts", wantErr: errMalformed},
		{name: "١", wantErr: errMalformed},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, err := parseName(tt.name)
			if !errors.Is(err, tt.wantErr) {
				t.Fatalf("parseName(%q) error = %v, want %v", tt.name, err, tt.wantErr)
			}
			if err == nil && got != tt.want {
				t.Errorf("parseName(%q) = %#x, want %#x", tt.name, got, tt.want)
			}
		})
	}
}

func TestAddInt64(t *testing.T) {
	tests := []struct {
		a, b   int64
		want   int64
		wantOK bool
	}{
		{a: 0, b: 0, want: 0, wantOK: true},
		{a: 1, b: 2, want: 3, wantOK: true},
		{a: math.MaxInt64, b: 0, want: math.MaxInt64, wantOK: true},
		{a: math.MaxInt64 - 1, b: 1, want: math.MaxInt64, wantOK: true},
		{a: math.MaxInt64, b: 1, wantOK: false},
		{a: 1, b: math.MaxInt64, wantOK: false},
		{a: math.MaxInt64, b: math.MaxInt64, wantOK: false},
		{a: -1, b: 1, wantOK: false},
		{a: 1, b: -1, wantOK: false},
	}
	for _, tt := range tests {
		got, ok := addInt64(tt.a, tt.b)
		if ok != tt.wantOK || (ok && got != tt.want) {
			t.Errorf("addInt64(%d, %d) = %d, %v, want %d, %v", tt.a, tt.b, got, ok, tt.want, tt.wantOK)
		}
	}
}

func TestToInt64(t *testing.T) {
	tests := []struct {
		v      uint64
		want   int64
		wantOK bool
	}{
		{v: 0, want: 0, wantOK: true},
		{v: math.MaxInt64, want: math.MaxInt64, wantOK: true},
		{v: math.MaxInt64 + 1, wantOK: false},
		{v: math.MaxUint64, wantOK: false},
	}
	for _, tt := range tests {
		got, ok := toInt64(tt.v)
		if ok != tt.wantOK || (ok && got != tt.want) {
			t.Errorf("toInt64(%d) = %d, %v, want %d, %v", tt.v, got, ok, tt.want, tt.wantOK)
		}
	}
}

func TestFileInode(t *testing.T) {
	tests := []struct {
		off  int64
		want uint64
	}{
		{off: 0, want: 2},
		{off: 1, want: 3},
		{off: math.MaxInt64, want: math.MaxInt64 + 2},
	}
	for _, tt := range tests {
		if got := fileInode(tt.off); got != tt.want {
			t.Errorf("fileInode(%d) = %d, want %d", tt.off, got, tt.want)
		}
	}
}
