package copier

import (
	"math/rand"
	"sort"
	"testing"
)

func TestOrderBetweenIsStrictlyBetweenAndWellFormed(t *testing.T) {
	rnd := rand.New(rand.NewSource(7))
	keys := []string{}
	// insert at random places 2000 times: the list stays sorted, strictly, every key well formed
	for i := 0; i < 2000; i++ {
		pos := rnd.Intn(len(keys) + 1)
		a, b := "", ""
		if pos > 0 {
			a = keys[pos-1]
		}
		if pos < len(keys) {
			b = keys[pos]
		}
		k := OrderBetween(a, b)
		if !ValidOrder(k) {
			t.Fatalf("OrderBetween(%q,%q) = %q is not well formed", a, b, k)
		}
		if (a != "" && !(a < k)) || (b != "" && !(k < b)) {
			t.Fatalf("OrderBetween(%q,%q) = %q is not strictly between", a, b, k)
		}
		keys = append(keys[:pos], append([]string{k}, keys[pos:]...)...)
	}
	if !sort.StringsAreSorted(keys) {
		t.Fatal("not sorted")
	}
}

func TestOrderBetweenAppendsAndPrependsForever(t *testing.T) {
	k, prev := "", ""
	for i := 0; i < 500; i++ { // always after the newest
		k = OrderBetween(prev, "")
		if !(prev < k) || !ValidOrder(k) {
			t.Fatalf("append %d: %q after %q", i, k, prev)
		}
		prev = k
	}
	first := OrderBetween("", "")
	low := first
	for i := 0; i < 500; i++ { // always before the oldest
		k = OrderBetween("", low)
		if !(k < low) || !ValidOrder(k) {
			t.Fatalf("prepend %d: %q before %q", i, k, low)
		}
		low = k
	}
}
