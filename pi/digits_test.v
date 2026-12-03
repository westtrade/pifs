// Tests for the pi digit evaluator.
//
// The reference data in tests/testdata was produced by two independent exact
// algorithms (Chudnovsky with integer binary splitting and BBP in exact
// rationals) that must agree with each other before the digits are emitted.
// See tools/pi_reference.py.
module pi

import os

fn reference(name string) string {
	return os.read_file(os.join_path('tests', 'testdata', name)) or {
		panic('cannot read reference ${name}: ${err}')
	}.trim_space()
}

fn test_first_digits() {
	assert hex(0, 1)! == '2'
	assert hex(1, 1)! == '4'
	assert hex(2, 1)! == '3'
	assert hex(3, 1)! == 'F'
	assert hex(0, 16)! == '243F6A8885A308D3'
	assert digit(0)! == 2
	assert digit(1)! == 4
	assert digit(2)! == 3
	assert digit(3)! == 15
}

fn test_prefix_matches_reference() {
	ref := reference('pi_hex_2048.txt')
	assert hex(0, 2048)! == ref
}

fn test_ranges_of_different_lengths() {
	ref := reference('pi_hex_2048.txt')
	// Every window must match the same reference, no matter its length, so a
	// bug in tail handling or in the error bound cannot hide behind one size.
	for start in [0, 1, 7, 61, 512, 1000, 2047] {
		for len in [1, 2, 3, 5, 8, 16, 33] {
			if start + len > 2048 {
				continue
			}
			got := hex(u64(start), u64(len))!
			want := ref[start..start + len]
			assert got == want, 'window at ${start} len ${len}: got ${got}, want ${want}'
		}
	}
}

fn test_deep_positions_match_reference() {
	ref := reference('pi_hex_16384.txt')
	for start in [4096, 8191, 8192, 12000, 16320] {
		got := hex(u64(start), 64)!
		assert got == ref[start..start + 64], 'deep window at ${start}'
	}
}

fn test_bytes_and_hex_roundtrip() {
	// Every byte value, including 0x00 and 0xFF.
	mut data := []u8{len: 256}
	for i in 0 .. 256 {
		data[i] = u8(i)
	}
	h := bytes_to_hex(data)
	assert h.len == 512
	back := hex_to_bytes(h)!
	assert back == data
}

fn test_char_digit_mapping() {
	assert (char_to_digit(`0`) or { 255 }) == 0
	assert (char_to_digit(`9`) or { 255 }) == 9
	assert (char_to_digit(`a`) or { 255 }) == 10
	assert (char_to_digit(`F`) or { 255 }) == 15
	assert char_to_digit(`G`) == none
	assert char_to_digit(` `) == none
	assert digit_to_char(0)! == `0`
	assert digit_to_char(15)! == `F`
	if _ := digit_to_char(16) {
		assert false, 'digit_to_char must reject values above 15'
	}
}

fn test_invalid_positions_and_lengths() {
	// V 0.5.2 has no way to pass a Result around, so each case is checked
	// in place: a successful call means the guard did not fire.
	if _ := hex(max_position + 1, 1) {
		assert false, 'position past max_position was accepted'
	}
	if _ := hex(0, 0) {
		assert false, 'zero length was accepted'
	}
	if _ := hex(0, u64(max_digits) + 1) {
		assert false, 'length past max_digits was accepted'
	}
	if _ := hex(max_position, 2) {
		assert false, 'range crossing max_position was accepted'
	}
}

fn test_overflow_in_range_arithmetic() {
	// position + count must not wrap around u64; the range check has to catch
	// it before any arithmetic on the wrapped value happens.
	if _ := hex(u64(0xFFFFFFFFFFFFFFFF), 8) {
		assert false, 'u64 max position was accepted'
	}
	if _ := hex(u64(0xFFFFFFFFFFFFFFF0), 64) {
		assert false, 'near-u64 max position was accepted'
	}
}

fn test_pow16_mod_guards() {
	assert pow16_mod(0, 8)! == 1
	assert pow16_mod(1, 8)! == 0
	assert pow16_mod(4, 3)! == 1
	if _ := pow16_mod(2, 0) {
		assert false, 'modulus 0 must be rejected'
	}
}

fn test_certification_is_reported() {
	// A full window must still be certified digit by digit.
	assert hex(0, max_digits)!.len == max_digits
	// The bound used for certification must grow with the position: a fixed
	// bound would silently accept wrong digits deeper in the stream.
	a := error_units(0, 1)
	b := error_units(10_000, 1)
	assert b > a
}

fn test_cache_matches_direct_evaluation() {
	mut c := new_cache(1024)
	for start in [0, 60, 63, 64, 65, 200] {
		got := c.hex(u64(start), 100)!
		want := hex(u64(start), 100)!
		assert got == want, 'cache disagrees with evaluator at ${start}'
	}
	hits, misses := c.stats()
	assert hits + misses > 0
}

fn rss_kb() u64 {
	// Linux only; other platforms return 0 and the assertion is skipped.
	data := os.read_file('/proc/self/status') or { return 0 }
	for line in data.split_into_lines() {
		if line.starts_with('VmRSS:') {
			parts := line.fields()
			if parts.len > 1 {
				return parts[1].u64()
			}
		}
	}
	return 0
}

// Regression guard for the memory bug that forced the fixed-point rewrite.
//
// The math.big version leaked every temporaries: one 4096-digit window cost
// ~163 MB, and twenty windows reached ~818 MB. The fixed-point accumulator is
// flat-allocated, so a long scan must stay in a few megabytes. Without this
// test the leak could come back silently, because it is invisible to every
// correctness assertion.
fn test_scan_does_not_leak_memory() {
	if rss_kb() == 0 {
		return // not Linux: no RSS figure to check
	}
	mut c := new_cache(1_000_000)
	// Warm up so the measured growth is not one-off allocator overhead.
	c.hex(0, 4096) or { panic(err) }
	before := rss_kb()
	for p := u64(4096); p <= 8192; p += 4096 {
		_ := c.hex(p, 4096) or { panic(err) }
	}
	after := rss_kb()
	growth := after - before
	// The old code grew by ~163 MB per window here; 64 MB total leaves a wide
	// margin for page-cache noise while still failing loudly on a real leak.
	assert growth < 64 * 1024, 'scan leaked ${growth} kB of RSS (before ${before}, after ${after})'
}

// Deep sample against the 65536-digit reference.
//
// The rest of the suite stops at 16384 digits, which is also the default search
// range. This one reaches the far half of the reference file, because a bug in
// the carry chain of the fixed-point accumulator would show up at depth long
// before it showed up at position 0.
fn test_deep_sample_matches_65536_reference() {
	ref := os.read_file(os.join_path('tests', 'testdata', 'pi_hex_65536.txt')) or {
		assert false, 'cannot read the 65536-digit reference'
		return
	}.trim_space()
	assert ref.len == 65536

	mut state := u64(0x2545F4914F6CDD1D)
	mut checked := 0
	for _ in 0 .. 12 {
		state = state * 6364136223846793005 + 1442695040888963407
		pos := state % (65536 - 256)
		got := hex(pos, 64) or { panic(err) }
		assert got == ref[pos..pos + 64], 'deep window at ${pos}'
		checked++
	}
	// Fixed anchors, including the very end of the reference.
	for pos in [u64(65472), 60000, 49152, 32768] {
		got := hex(pos, 64) or { panic(err) }
		assert got == ref[pos..pos + 64], 'anchor window at ${pos}'
		checked++
	}
	assert checked == 16
}

// The boundary of the supported range must be a clean error, never a hang or a
// silently truncated window, and the last legal digit must still be usable.
fn test_max_position_boundary() {
	if _ := hex(max_position + 1, 1) {
		assert false, 'position beyond max_position was accepted'
	}
	if _ := hex(max_position - 10, 64) {
		assert false, 'a window running past max_position was accepted'
	}
	d := digit(max_position) or { panic(err) }
	assert d <= 15
	s := hex(max_position - 63, 64) or { panic(err) }
	assert s.len == 64
}
