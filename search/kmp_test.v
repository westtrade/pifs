// Tests for the KMP finder, including matches that straddle block boundaries.
module search

fn test_failure_table() {
	assert failure('') == []int{}
	assert failure('A') == [0]
	assert failure('ABAB') == [0, 0, 1, 2]
	assert failure('AAAA') == [0, 1, 2, 3]
}

fn test_finds_needle_inside_one_block() {
	mut f := new_finder('243F')!
	assert (f.feed('XX243FXX') or { u64(0xFFFFFFFF) }) == 2
}

fn test_reports_absolute_position() {
	mut f := new_finder('243F')!
	assert (f.feed('0123456789') or { u64(0xFFFFFFFF) }) == 0xFFFFFFFF
	assert (f.feed('ABCD243F') or { u64(0xFFFFFFFF) }) == 10 + 4
}

fn test_finds_needle_straddling_a_block_boundary() {
	mut f := new_finder('243F6A')!
	// The needle starts at index 3 of the whole stream: "243" ends block one
	// and "F6A" begins block two.
	assert (f.feed('ABC243') or { u64(0xFFFFFFFF) }) == 0xFFFFFFFF
	assert (f.feed('F6A') or { u64(0xFFFFFFFF) }) == 3
}

fn test_only_the_first_match_per_block_is_reported() {
	mut f := new_finder('AA')!
	// The earliest match wins: index 0, not 1 or 2.
	assert (f.feed('AAAA') or { u64(0xFFFFFFFF) }) == 0
	// The border is kept, so a match that starts inside the consumed block and
	// ends in the next one is still found (it starts at 3 here).
	assert (f.feed('A') or { u64(0xFFFFFFFF) }) == 3
}

fn test_no_match_returns_none() {
	mut f := new_finder('ZZZ')!
	assert (f.feed('ABCDEFGH') or { u64(0xFFFFFFFF) }) == 0xFFFFFFFF
	assert (f.feed('IJKLMNOP') or { u64(0xFFFFFFFF) }) == 0xFFFFFFFF
}

fn test_empty_needle_is_rejected() {
	if _ := new_finder('') {
		assert false, 'empty needle was accepted'
	}
}

fn test_needle_longer_than_haystack() {
	mut f := new_finder('AAAAAAAAAA')!
	assert (f.feed('AAAA') or { u64(0xFFFFFFFF) }) == 0xFFFFFFFF
	assert (f.feed('AAAAAA') or { u64(0xFFFFFFFF) }) == 0
}

fn test_block_index_tracks_the_stream() {
	mut f := new_finder('QQ')!
	assert f.block_index() == 0
	_ := f.feed('abc') or { u64(0) }
	assert f.block_index() == 3
	_ := f.feed('de') or { u64(0) }
	assert f.block_index() == 5
}
