package copier

import "strings"

// Order keys. Every copied version carries an Order: a string that sorts (byte-wise) in the order the source's versions of ONE key were
// created, oldest first. It is assigned once, when the version is first recorded in a manifest, and never changes, whatever happens to
// the source listing afterwards (an older version expiring, a new one appearing): a version that is new gets a key strictly between
// the keys of its neighbours in the current listing, so a version copied late (it failed an earlier run) still lands in its place, and
// a version after the newest recorded one lands after it. A restore sorts by Order and by nothing else (a tie, which only a version that
// is older than an expired, already copied one can cause, is broken by the source's last-modified time and then the version id).
//
// The keys are fractions in base 36 ("0.<digits>"), with no trailing zero, so there is always room between two of them.
const orderDigits = "0123456789abcdefghijklmnopqrstuvwxyz"

func digitOf(b byte) int { return strings.IndexByte(orderDigits, b) }

// OrderBetween returns a key strictly between a and b. a == "" is below every key, b == "" above every key. a must sort below b
// (when b is not empty); the result has no trailing "0" and uses only the digits above.
func OrderBetween(a, b string) string {
	if b != "" {
		// the common prefix (a is read as padded with zeros)
		n := 0
		for n < len(b) {
			da := byte('0')
			if n < len(a) {
				da = a[n]
			}
			if da != b[n] {
				break
			}
			n++
		}
		if n > 0 {
			ra := ""
			if n < len(a) {
				ra = a[n:]
			}
			return b[:n] + OrderBetween(ra, b[n:])
		}
	}
	da, db := 0, len(orderDigits)
	if a != "" {
		da = digitOf(a[0])
	}
	if b != "" {
		db = digitOf(b[0])
	}
	if db-da > 1 {
		return string(orderDigits[(da+db)/2])
	}
	// consecutive first digits
	if len(b) > 1 {
		return b[:1] // sorts above a (its first digit is higher) and below b (a proper prefix)
	}
	ra := ""
	if len(a) > 1 {
		ra = a[1:]
	}
	return string(orderDigits[da]) + OrderBetween(ra, "")
}

// ValidOrder reports whether s is a well-formed order key.
func ValidOrder(s string) bool {
	if s == "" || s[len(s)-1] == '0' || len(s) > 256 {
		return false
	}
	for i := 0; i < len(s); i++ {
		if digitOf(s[i]) < 0 {
			return false
		}
	}
	return true
}
