// SPDX-License-Identifier: GPL-2.0-or-later

package filesystem

import (
	"errors"
	"math"
	"strconv"
	"strings"
)

var (
	// errMalformed marks a name that is not a hex number.
	errMalformed = errors.New("name is not a hex number")
	// errOutOfRange marks a hex number that does not fit in int64.
	errOutOfRange = errors.New("offset does not fit in int64")
)

// parseName returns the byte offset that a file name encodes. A valid name
// has one or more hex digits of either case, with any number of leading
// zeros, and nothing else.
func parseName(name string) (int64, error) {
	if name == "" {
		return 0, errMalformed
	}
	for i := range len(name) {
		if !isHexDigit(name[i]) {
			return 0, errMalformed
		}
	}
	// Zero padding can make the name longer than 16 digits.
	digits := strings.TrimLeft(name, "0")
	if digits == "" {
		return 0, nil
	}
	if len(digits) > 16 {
		return 0, errOutOfRange
	}
	v, err := strconv.ParseUint(digits, 16, 64)
	if err != nil || v > math.MaxInt64 {
		return 0, errOutOfRange
	}
	return int64(v), nil
}

func isHexDigit(c byte) bool {
	return '0' <= c && c <= '9' || 'a' <= c && c <= 'f' || 'A' <= c && c <= 'F'
}

// addInt64 returns a+b for non-negative a and b, and false when the sum
// overflows int64.
func addInt64(a, b int64) (int64, bool) {
	if a < 0 || b < 0 || a > math.MaxInt64-b {
		return 0, false
	}
	return a + b, true
}
