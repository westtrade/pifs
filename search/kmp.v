// KMP substring search over a stream of hex digits.
//
// The needle is the hex representation of the block being stored. The haystack
// is the computed pi digit stream, produced lazily in blocks so the search never
// materializes a whole range in memory.
//
// KMP matters here because a naive scan restarts the comparison at every
// position; over a million digits that is the difference between one pass and
// a quadratic number of comparisons. The failure table is built once per store
// call, in O(m), and the scan is O(n) with no backtracking.
module search

// failure returns the KMP failure table for needle: failure[i] is the length of
// the longest proper prefix of needle[0..i] that is also its suffix.
pub fn failure(needle string) []int {
	mut f := []int{len: needle.len, init: 0}
	if needle.len == 0 {
		return f
	}
	mut k := 0
	for i in 1 .. needle.len {
		for k > 0 && needle[i] != needle[k] {
			k = f[k - 1]
		}
		if needle[i] == needle[k] {
			k++
		}
		f[i] = k
	}
	return f
}

// Finder is a compiled needle, reused across blocks.
pub struct Finder {
pub:
	needle  string
	failure []int
mut:
	matched int // how much of the needle matches at the current block edge
	base    u64 // haystack index of the first digit of the next block
}

// new_finder compiles a needle. An empty needle has no match by definition.
pub fn new_finder(needle string) !Finder {
	if needle.len == 0 {
		return error('search: needle must not be empty')
	}
	return Finder{
		needle:  needle
		failure: failure(needle)
	}
}

// feed consumes the next haystack block and returns the absolute index of the
// earliest start position where the needle occurs, if any.
//
// Matching state carries across calls, so a needle that straddles a block
// boundary is still found. Because matches may start in the previous block, the
// returned index can be behind `base`; callers must check the lower bound they
// asked for themselves.
//
// At most one match is reported per feed: a block containing several
// occurrences yields only the earliest. That is what a caller storing a block
// needs -- any valid address will do -- and it keeps the state machine honest.
// A caller that wants every occurrence must re-scan the block itself.
pub fn (mut f Finder) feed(block string) ?u64 {
	mut k := f.matched
	for i, c in block {
		for k > 0 && c != f.needle[k] {
			k = f.failure[k - 1]
		}
		if c == f.needle[k] {
			k++
		}
		if k == f.needle.len {
			start := f.base + u64(i) - u64(f.needle.len - 1)
			// Keep the border for overlapping matches before reporting.
			f.matched = f.failure[k - 1]
			f.base += u64(block.len)
			return start
		}
	}
	f.matched = k
	f.base += u64(block.len)
	return none
}

// block_index returns the haystack index of the next block to feed.
pub fn (f &Finder) block_index() u64 {
	return f.base
}
