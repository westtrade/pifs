// Tests for the persistent index: format, recovery, and corruption handling.
module index

import os
import hash.crc32

fn tmppath(name string) !string {
	dir := os.join_path('tests', 'tmp', name)
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir)!
	return os.join_path(dir, 'index')
}

fn sample(id u64) Entry {
	return Entry{
		id:       id
		kind:     .raw
		position: id * 7
		length:   id + 3
		checksum: u32(id * 13)
	}
}

fn test_encode_decode_roundtrip() {
	e := Entry{
		id:       42
		kind:     .pi
		position: 1234
		length:   16
		checksum: 0xDEADBEEF
	}
	rec := encode(e)
	assert rec.len == record_size
	back := decode(rec)!
	assert back == e
}

fn test_decode_rejects_bad_magic() {
	mut rec := encode(sample(1))
	rec[0] = `X`
	if _ := decode(rec) {
		assert false, 'bad magic was accepted'
	}
}

fn test_decode_rejects_bad_crc() {
	mut rec := encode(sample(1))
	rec[30] = rec[30] ^ 0xFF
	if _ := decode(rec) {
		assert false, 'corrupt payload was accepted'
	}
}

fn test_decode_rejects_truncated_record() {
	rec := encode(sample(1))
	if _ := decode(rec[..16]) {
		assert false, 'short record was accepted'
	}
}

fn test_append_and_reload() {
	path := tmppath('idx_reload')!
	mut log, _ := open(path)!
	log.append(sample(0))!
	log.append(sample(1))!
	log.append(sample(2))!
	log.close()!
	mut log2, truncated := open(path)!
	defer {
		log2.close() or {}
	}
	assert truncated == 0
	assert log2.entries.len == 3
	assert (log2.get(1) or { Entry{} }).length == 4
	assert log2.next_id() == 3
}

fn test_damaged_tail_is_truncated_and_reported() {
	path := tmppath('idx_damage')!
	mut log, _ := open(path)!
	log.append(sample(0))!
	log.append(sample(1))!
	log.close()!
	// Simulate a crash mid-append: a partial record at the tail.
	mut data := os.read_bytes(path)!
	data << [u8(`P`), `I`, `F`, `S`, 1, 0]
	os.write_bytes(path, data)!
	mut log2, truncated := open(path)!
	defer {
		log2.close() or {}
	}
	assert truncated == 6, 'expected 6 discarded bytes, got ${truncated}'
	assert log2.entries.len == 2
	assert os.file_size(path) == record_size * 2
}

fn test_garbage_in_the_middle_stops_reading_there() {
	path := tmppath('idx_garbage')!
	mut log, _ := open(path)!
	log.append(sample(0))!
	log.append(sample(1))!
	log.append(sample(2))!
	log.close()!
	mut data := os.read_bytes(path)!
	// Keep record 0, destroy record 1, leave record 2 intact. Everything from
	// the first bad record on must be dropped: a hole is not a record boundary
	// that can be trusted.
	data[record_size] = 0
	os.write_bytes(path, data)!
	mut log2, truncated := open(path)!
	defer {
		log2.close() or {}
	}
	assert log2.entries.len == 1
	assert truncated == u64(record_size * 2)
}

fn test_get_returns_the_newest_record_for_an_id() {
	path := tmppath('idx_supersede')!
	mut log, _ := open(path)!
	first := sample(5)
	log.append(first)!
	updated := Entry{
		id:       5
		kind:     .raw
		position: 999
		length:   1
		checksum: 7
	}
	log.append(updated)!
	log.close()!
	mut log2, _ := open(path)!
	defer {
		log2.close() or {}
	}
	assert (log2.get(5) or { Entry{} }).position == 999
	assert log2.all().len == 1
}

fn test_unknown_id_is_none() {
	path := tmppath('idx_missing')!
	mut log, _ := open(path)!
	defer {
		log.close() or {}
	}
	log.append(sample(0))!
	assert log.get(12345) == none
}

fn test_unknown_kind_value_is_rejected() {
	mut rec := encode(sample(1))
	// kind lives at byte 20; set it to 2 and repair the CRC so the failure is
	// attributable to the kind, not to the checksum.
	rec[20] = 2
	mut recomputed := crc32.sum(rec[12..])
	for i in 0 .. 4 {
		rec[8 + i] = u8((recomputed >> (8 * i)) & 0xFF)
	}
	if _ := decode(rec) {
		assert false, 'unknown kind was accepted'
	}
}
