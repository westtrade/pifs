// Tests for the raw append-only store.
module raw

import os

fn tmpdir(name string) !string {
	dir := os.join_path('tests', 'tmp', name)
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir)!
	return dir
}

fn test_append_and_read_all_byte_values() {
	dir := tmpdir('raw_all_bytes')!
	defer {
		os.rmdir_all(dir) or {}
	}
	mut s := open(os.join_path(dir, 'raw'))!
	defer {
		s.close() or {}
	}
	mut data := []u8{len: 256}
	for i in 0 .. 256 {
		data[i] = u8(i)
	}
	off := s.append(data)!
	assert off == 0
	assert s.size() == 256
	back := s.read(off, 256)!
	assert back == data
}

fn test_append_is_additive_and_offsets_are_byte_based() {
	dir := tmpdir('raw_offsets')!
	defer {
		os.rmdir_all(dir) or {}
	}
	mut s := open(os.join_path(dir, 'raw'))!
	defer {
		s.close() or {}
	}
	a := s.append([u8(0), 0xFF])!
	b := s.append([u8(1), 2, 3])!
	assert a == 0
	assert b == 2
	assert s.read(a, 2)! == [u8(0), 0xFF]
	assert s.read(b, 3)! == [u8(1), 2, 3]
	assert s.size() == 5
}

fn test_empty_append_does_not_move_the_offset() {
	dir := tmpdir('raw_empty')!
	defer {
		os.rmdir_all(dir) or {}
	}
	mut s := open(os.join_path(dir, 'raw'))!
	defer {
		s.close() or {}
	}
	assert s.append([]u8{})! == 0
	assert s.append([u8(7)])! == 0
	assert s.append([]u8{})! == 1
	assert s.size() == 1
}

fn test_read_bounds_are_rejected() {
	dir := tmpdir('raw_bounds')!
	defer {
		os.rmdir_all(dir) or {}
	}
	mut s := open(os.join_path(dir, 'raw'))!
	defer {
		s.close() or {}
	}
	s.append([u8(1), 2, 3, 4])!
	// Offset past the end.
	if _ := s.read(5, 1) {
		assert false, 'offset past end was accepted'
	}
	// Range that starts inside but ends outside.
	if _ := s.read(3, 2) {
		assert false, 'range past end was accepted'
	}
	// Exactly the whole file is fine.
	assert s.read(0, 4)!.len == 4
}

fn test_reopen_keeps_existing_bytes() {
	dir := tmpdir('raw_reopen')!
	defer {
		os.rmdir_all(dir) or {}
	}
	path := os.join_path(dir, 'raw')
	mut s := open(path)!
	s.append([u8(0xDE), 0xAD])!
	s.close()!
	mut s2 := open(path)!
	defer {
		s2.close() or {}
	}
	assert s2.size() == 2
	assert s2.append([u8(0xBE)])! == 2
	assert s2.read(0, 3)! == [u8(0xDE), 0xAD, 0xBE]
}

fn test_checksum_detects_a_flipped_bit() {
	a := [u8(0), 1, 2, 3]
	b := [u8(0), 1, 2, 2]
	assert checksum(a) != checksum(b)
	assert checksum(a) == checksum(a.clone())
}
