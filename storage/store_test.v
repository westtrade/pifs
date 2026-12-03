// Tests for the hybrid store: routing, verification, recovery, corruption.
module storage

import os
import pi
import raw

fn tmps(name string) !string {
	dir := os.join_path('tests', 'tmp', name)
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir)!
	return dir
}

fn open_test(dir string, end u64) !Store {
	return open(dir, Config{
		search_start: 0
		search_end:   end
		block_bytes:  1024
		cache_digits: 8192
	})
}

fn test_store_and_read_roundtrip() {
	dir := tmps('st_roundtrip')!
	defer {
		os.rmdir_all(dir) or {}
	}
	mut s := open_test(dir, 200)!
	defer {
		s.close() or {}
	}
	data := [u8(0x24), 0x3F]
	loc := s.store(data)!
	assert loc.length == 2
	assert s.read(loc)! == data
	assert s.verify(loc, data)!
}

fn test_block_found_in_pi_is_stored_as_pi() {
	dir := tmps('st_pi')!
	defer {
		os.rmdir_all(dir) or {}
	}
	mut s := open_test(dir, 200)!
	defer {
		s.close() or {}
	}
	// 0x24 0x3F is "243F", the first four hex digits of pi.
	loc := s.store([u8(0x24), 0x3F])!
	assert loc.kind == .pi
	assert loc.position == 0
}

fn test_block_not_in_pi_falls_back_to_raw() {
	dir := tmps('st_raw')!
	defer {
		os.rmdir_all(dir) or {}
	}
	mut s := open_test(dir, 64)!
	defer {
		s.close() or {}
	}
	// Deliberately long and random: it will not occur in the first 64 digits.
	mut data := []u8{len: 32}
	for i in 0 .. 32 {
		data[i] = u8(0xF0 + i % 16)
	}
	loc := s.store(data)!
	assert loc.kind == .raw
	assert loc.position == 0
	assert s.read(loc)! == data
}

fn test_binary_data_with_zero_bytes() {
	dir := tmps('st_binary')!
	defer {
		os.rmdir_all(dir) or {}
	}
	mut s := open_test(dir, 16)!
	defer {
		s.close() or {}
	}
	data := [u8(0), 0, 0, 0xFF, 0, 0x7F, 0]
	loc := s.store(data)!
	assert loc.kind == .raw
	assert s.read(loc)! == data
}

fn test_empty_block() {
	dir := tmps('st_empty')!
	defer {
		os.rmdir_all(dir) or {}
	}
	mut s := open_test(dir, 16)!
	defer {
		s.close() or {}
	}
	loc := s.store([]u8{})!
	assert loc.length == 0
	assert s.read(loc)!.len == 0
}

fn test_store_the_same_block_twice() {
	dir := tmps('st_dup')!
	defer {
		os.rmdir_all(dir) or {}
	}
	mut s := open_test(dir, 200)!
	defer {
		s.close() or {}
	}
	a := s.store([u8(0x24), 0x3F])!
	b := s.store([u8(0x24), 0x3F])!
	// Both are valid addresses; they may share a position, but they are
	// distinct entries with their own ids.
	assert a.id != b.id
	assert s.read(a)! == s.read(b)!
	assert s.blocks().len == 2
}

fn test_oversized_block_is_rejected() {
	dir := tmps('st_big')!
	defer {
		os.rmdir_all(dir) or {}
	}
	mut s := open(dir, Config{
		search_start: 0
		search_end:   16
		block_bytes:  4
		cache_digits: 64
	})!
	defer {
		s.close() or {}
	}
	if _ := s.store([u8(1), 2, 3, 4, 5]) {
		assert false, 'block larger than block_bytes was accepted'
	}
}

fn test_invalid_search_range_is_rejected() {
	dir := tmps('st_badrange')!
	defer {
		os.rmdir_all(dir) or {}
	}
	if _ := open(dir, Config{
		search_start: 100
		search_end:   10
	}) {
		assert false, 'inverted search range was accepted'
	}
	if _ := open(dir, Config{
		search_start: 0
		search_end:   pi.max_position + 1
	}) {
		assert false, 'search range past max_position was accepted'
	}
}

fn test_index_survives_restart() {
	dir := tmps('st_restart')!
	defer {
		os.rmdir_all(dir) or {}
	}
	mut data := [u8(0x11), 0x22, 0x33, 0x00, 0xFF]
	mut id := u64(0)
	{
		mut s := open_test(dir, 8)!
		loc := s.store(data)!
		id = loc.id
		s.flush()!
		s.close()!
	}
	mut s := open_test(dir, 8)!
	defer {
		s.close() or {}
	}
	loc := s.lookup(id) or { panic('block ${id} vanished across restart') }
	assert s.read(loc)! == data
}

fn test_crash_between_raw_append_and_index_write() {
	dir := tmps('st_crash')!
	defer {
		os.rmdir_all(dir) or {}
	}
	// Simulate the real crash window: the payload reached the raw file, but the
	// process died before the index record was appended. Deriving a location
	// for the orphaned bytes must be impossible, so the block simply does not
	// exist -- but the store must still open and serve the blocks that do.
	mut s := open_test(dir, 8)!
	first := s.store([u8(0x01), 0x02])!
	s.close()!

	mut rawfile := raw.open(os.join_path(dir, 'raw'))!
	rawfile.append([u8(0xEE), 0xFF, 0xAA])!
	rawfile.close()!

	mut s2 := open_test(dir, 8)!
	defer {
		s2.close() or {}
	}
	assert s2.lookup(first.id) or { panic('committed block lost') }.id == first.id
	// The orphan is nobody's: ids come from the index, not from the raw file.
	assert s2.lookup(1) == none
	assert s2.blocks().len == 1
	// The next store must not silently reuse the orphan's bytes.
	next := s2.store([u8(0x0A), 0x0B])!
	assert s2.read(next)! == [u8(0x0A), 0x0B]
}

fn test_corrupt_raw_is_detected_not_returned() {
	dir := tmps('st_corrupt')!
	defer {
		os.rmdir_all(dir) or {}
	}
	mut s := open_test(dir, 8)!
	data := [u8(0xAA), 0xBB, 0xCC]
	loc := s.store(data)!
	s.close()!

	// Flip a byte in the raw file behind the store's back.
	path := os.join_path(dir, 'raw')
	mut bytes := os.read_bytes(path)!
	assert bytes.len == 3
	bytes[1] = 0x00
	os.write_bytes(path, bytes)!

	mut s2 := open_test(dir, 8)!
	defer {
		s2.close() or {}
	}
	if got := s2.read(loc) {
		assert false, 'corrupt block was returned as valid: ${got}'
	}
}

fn test_truncated_raw_is_detected() {
	dir := tmps('st_trunc')!
	defer {
		os.rmdir_all(dir) or {}
	}
	mut s := open_test(dir, 8)!
	loc := s.store([u8(1), 2, 3, 4])!
	s.close()!
	os.truncate(os.join_path(dir, 'raw'), 2)!
	mut s2 := open_test(dir, 8)!
	defer {
		s2.close() or {}
	}
	if _ := s2.read(loc) {
		assert false, 'truncated block was returned as valid'
	}
}

fn test_corrupt_index_tail_is_recovered() {
	dir := tmps('st_idxtail')!
	defer {
		os.rmdir_all(dir) or {}
	}
	mut s := open_test(dir, 8)!
	a := s.store([u8(0x01)])!
	b := s.store([u8(0x02)])!
	s.close()!

	// Append a torn record: magic is right, the rest is garbage.
	ipath := os.join_path(dir, 'index')
	mut idx := os.read_bytes(ipath)!
	idx << [u8(`P`), `I`, `F`, `S`, 1, 0, 64, 0, 0, 0, 0, 0, 9, 9, 9]
	os.write_bytes(ipath, idx)!

	mut s2 := open(dir, Config{
		search_start: 0
		search_end:   8
		block_bytes:  1024
		cache_digits: 8192
	})!
	defer {
		s2.close() or {}
	}
	assert s2.truncated > 0
	assert s2.lookup(a.id) != none
	assert s2.lookup(b.id) != none
	assert s2.read(s2.lookup(b.id) or { panic('lost') })! == [u8(0x02)]
}

fn test_location_length_beyond_block_bytes_is_rejected() {
	dir := tmps('st_badloc')!
	defer {
		os.rmdir_all(dir) or {}
	}
	mut s := open_test(dir, 8)!
	defer {
		s.close() or {}
	}
	loc := Location{
		id:       0
		kind:     .raw
		position: 0
		length:   u64(999999)
		checksum: 0
	}
	if _ := s.read(loc) {
		assert false, 'oversized location was read'
	}
}

fn test_invalid_raw_offset_is_rejected() {
	dir := tmps('st_badoff')!
	defer {
		os.rmdir_all(dir) or {}
	}
	mut s := open_test(dir, 8)!
	defer {
		s.close() or {}
	}
	loc := Location{
		id:       0
		kind:     .raw
		position: u64(0xFFFFFFFFFFFFFFFF)
		length:   1
		checksum: 0
	}
	if _ := s.read(loc) {
		assert false, 'wild raw offset was read'
	}
}

fn test_lock_is_held_against_other_processes() {
	dir := tmps('st_lock')!
	defer {
		os.rmdir_all(dir) or {}
	}
	mut s := open_test(dir, 8)!
	defer {
		s.close() or {}
	}
	// flock is process-scoped, so a second open in THIS process is expected to
	// succeed. What must hold is that the lock file exists and that another
	// process sees it as held; that is checked by the CLI-level test in
	// tests/lock_test.v and by `flock -n` on the same file.
	assert os.exists(os.join_path(dir, 'LOCK'))
	mut s2 := open_test(dir, 8)!
	s2.close() or {}
}

fn test_closed_store_refuses_work() {
	dir := tmps('st_closed')!
	defer {
		os.rmdir_all(dir) or {}
	}
	mut s := open_test(dir, 8)!
	s.close()!
	if _ := s.store([u8(1)]) {
		assert false, 'closed store accepted a write'
	}
	if _ := s.read(Location{}) {
		assert false, 'closed store accepted a read'
	}
	// close is idempotent.
	s.close()!
}
