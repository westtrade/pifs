// Persistent block index.
//
// FORMAT
// A single append-only log of fixed-size records. Each record is:
//
//	offset  size  field
//	     0     4  magic   'PIFS'
//	     4     2  version
//	     6     2  record length in bytes (constant, self-check)
//	     8     4  CRC-32 of bytes 12..end of record
//	    12     8  block id
//	    20     8  kind (0 = pi, 1 = raw)
//	    28     8  position   (hex digit index for pi, byte offset for raw)
//	    36     8  length     (bytes)
//	    44     4  checksum of the block payload
//	    48    16  name / padding (reserved, zero)
//
// Little-endian throughout, written explicitly byte by byte so the format does
// not depend on struct layout or on the host being little-endian.
//
// WHY APPEND-ONLY
// Updating in place would leave a window where a record is half overwritten.
// Appending means a torn write can only damage the tail record. Recovery reads
// records until the first one whose magic, length or CRC does not check out,
// and truncates there, so a crash never yields a half-applied update.
//
// ORDERING
// The data (raw bytes or pi digits) is always durable BEFORE its index record is
// appended, so an index entry never points at data that was not written. The
// reverse case -- data written, crash before the index record -- wastes bytes
// but is never visible to a reader.
module index

import os
import hash.crc32

fn C.fsync(fd int) int

// version of the on-disk format.
pub const version = u16(1)

// record_size is fixed; a mismatch means the file is not ours.
pub const record_size = 64

// Kind distinguishes the two placement strategies.
pub enum Kind {
	pi  = 0
	raw = 1
}

// Entry is one block location as persisted.
pub struct Entry {
pub:
	id       u64
	kind     Kind
	position u64
	length   u64
	checksum u32
}

// Log is an append-only index file.
pub struct Log {
pub mut:
	path    string
	entries []Entry
mut:
	file os.File
}

const magic = [u8(`P`), `I`, `F`, `S`]

fn put_u16(mut b []u8, at int, v u16) {
	b[at] = u8(v & 0xFF)
	b[at + 1] = u8((v >> 8) & 0xFF)
}

fn put_u32(mut b []u8, at int, v u32) {
	for i in 0 .. 4 {
		b[at + i] = u8((v >> (8 * i)) & 0xFF)
	}
}

fn put_u64(mut b []u8, at int, v u64) {
	for i in 0 .. 8 {
		b[at + i] = u8((v >> (8 * i)) & 0xFF)
	}
}

fn get_u16(b []u8, at int) u16 {
	return u16(b[at]) | (u16(b[at + 1]) << 8)
}

fn get_u32(b []u8, at int) u32 {
	mut v := u32(0)
	for i in 0 .. 4 {
		v |= u32(b[at + i]) << (8 * i)
	}
	return v
}

fn get_u64(b []u8, at int) u64 {
	mut v := u64(0)
	for i in 0 .. 8 {
		v |= u64(b[at + i]) << (8 * i)
	}
	return v
}

// encode serializes an entry into a fresh record buffer.
pub fn encode(e Entry) []u8 {
	mut b := []u8{len: record_size, init: 0}
	for i, c in magic {
		b[i] = c
	}
	put_u16(mut b, 4, version)
	put_u16(mut b, 6, u16(record_size))
	put_u64(mut b, 12, e.id)
	put_u64(mut b, 20, u64(e.kind))
	put_u64(mut b, 28, e.position)
	put_u64(mut b, 36, e.length)
	put_u32(mut b, 44, e.checksum)
	put_u32(mut b, 8, crc32.sum(b[12..]))
	return b
}

// decode parses one record. It returns an error for anything malformed, which
// recovery treats as the end of the valid log.
pub fn decode(b []u8) !Entry {
	if b.len != record_size {
		return error('index: record has ${b.len} bytes, expected ${record_size}')
	}
	for i, c in magic {
		if b[i] != c {
			return error('index: bad magic at record start')
		}
	}
	v := get_u16(b, 4)
	if v != version {
		return error('index: unsupported version ${v}, this build writes ${version}')
	}
	if int(get_u16(b, 6)) != record_size {
		return error('index: record length field disagrees with format')
	}
	want := get_u32(b, 8)
	got := crc32.sum(b[12..])
	if want != got {
		return error('index: CRC mismatch (stored ${want:08x}, computed ${got:08x})')
	}
	kind := match get_u64(b, 20) {
		0 { Kind.pi }
		1 { Kind.raw }
		else {
			return error('index: unknown placement kind')
		}
	}
	return Entry{
		id:       get_u64(b, 12)
		kind:     kind
		position: get_u64(b, 28)
		length:   get_u64(b, 36)
		checksum: get_u32(b, 44)
	}
}

// open loads an existing log or creates one. A damaged tail is truncated to the
// last complete, valid record, and the number of discarded bytes is reported.
pub fn open(path string) !(Log, u64) {
	mut log := Log{
		path: path
	}
	if !os.exists(path) {
		os.write_bytes(path, []u8{})!
	}
	data := os.read_bytes(path)!
	mut valid := u64(0)
	mut truncated := u64(0)
	for valid + u64(record_size) <= u64(data.len) {
		rec := data[int(valid)..int(valid) + record_size]
		e := decode(rec) or {
			// Anything from here on is not trustworthy: stop and truncate.
			truncated = u64(data.len) - valid
			break
		}
		log.entries << e
		valid += u64(record_size)
	}
	if truncated == 0 && valid < u64(data.len) {
		// A partial record at the tail (crash mid-append).
		truncated = u64(data.len) - valid
	}
	if truncated > 0 {
		os.truncate(path, i64(valid))!
	}
	log.file = os.open_file(path, 'a')!
	return log, truncated
}

// append persists one entry. The record reaches the disk before the call
// returns, so a crash after this point cannot lose it.
pub fn (mut log Log) append(e Entry) ! {
	rec := encode(e)
	written := log.file.write(rec)!
	if written != rec.len {
		return error('index: short write: wrote ${written} of ${rec.len} bytes')
	}
	log.file.flush()
	if C.fsync(log.file.fd) != 0 {
		return error('index: fsync failed for ${log.path}')
	}
	log.entries << e
}

// get returns the entry with this id.
pub fn (log &Log) get(id u64) ?Entry {
	// Newest wins: the log can contain a superseded record for the same id.
	for i := log.entries.len - 1; i >= 0; i-- {
		if log.entries[i].id == id {
			return log.entries[i]
		}
	}
	return none
}

// all returns every entry, newest record per id.
pub fn (log &Log) all() []Entry {
	mut seen := map[u64]bool{}
	mut out := []Entry{cap: log.entries.len}
	for i := log.entries.len - 1; i >= 0; i-- {
		e := log.entries[i]
		if seen[e.id] {
			continue
		}
		seen[e.id] = true
		out << e
	}
	return out
}

// next_id returns the next unused block id.
pub fn (log &Log) next_id() u64 {
	mut max := u64(0)
	for e in log.entries {
		if e.id >= max {
			max = e.id + 1
		}
	}
	return max
}

// flush ensures everything written so far is on disk.
pub fn (mut log Log) flush() ! {
	log.file.flush()
	if C.fsync(log.file.fd) != 0 {
		return error('index: fsync failed for ${log.path}')
	}
}

// close flushes and closes the log file.
pub fn (mut log Log) close() ! {
	log.file.flush()
	C.fsync(log.file.fd)
	log.file.close()
}
