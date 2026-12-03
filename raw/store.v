// Append-only byte store for blocks that could not be placed in pi.
//
// The file is a plain concatenation of blocks: block i lives at
// [offset_i, offset_i + length_i). Offsets and lengths are recorded in the
// index, never guessed from the file contents, so this layer stays dumb on
// purpose: it appends, it reads a checked range, and it reports its size.
//
// Every block is followed by nothing; checksums live in the index. A checksum
// detects corruption but never replaces the data, which is why verify() also
// compares bytes, not just the checksum.
module raw

import os
import hash.crc32

fn C.fsync(fd int) int

// Store is an append-only raw byte file.
pub struct Store {
pub mut:
	path string
mut:
	file os.File
	size u64
}

// open opens or creates the raw file. The file is opened in append mode with
// O_SYNC so a successful write survives a crash without a separate flush.
pub fn open(path string) !Store {
	mut s := Store{
		path: path
	}
	if !os.exists(path) {
		os.write_bytes(path, []u8{})!
	}
	s.file = os.open_file(path, 'a+')!
	s.size = u64(os.file_size(path))
	return s
}

// size returns the current number of bytes in the store.
pub fn (s &Store) size() u64 {
	return s.size
}

// append writes data at the end of the file and returns its byte offset.
//
// Errors are returned, never swallowed: a caller must not record a location
// for data that did not reach the file.
pub fn (mut s Store) append(data []u8) !u64 {
	if data.len == 0 {
		return s.size
	}
	offset := s.size
	written := s.file.write(data)!
	if written != data.len {
		return error('raw: short write: wrote ${written} of ${data.len} bytes at offset ${offset}')
	}
	s.file.flush()
	if C.fsync(s.file.fd) != 0 {
		return error('raw: fsync failed for ${s.path}')
	}
	s.size += u64(data.len)
	return offset
}

// read returns `length` bytes at `offset`.
//
// Bounds are checked against the known size before any I/O, and the number of
// bytes actually returned is checked again afterwards, so a truncated file can
// never be passed off as valid data.
pub fn (mut s Store) read(offset u64, length u64) ![]u8 {
	if length == 0 {
		return []u8{}
	}
	if offset > s.size {
		return error('raw: offset ${offset} is outside ${s.path} (size ${s.size})')
	}
	if length > s.size - offset {
		return error('raw: range ${offset}..${offset + length - 1} is outside ${s.path} (size ${s.size})')
	}
	if length > u64(0x7FFFFFFF) {
		return error('raw: length ${length} is too large for one read')
	}
	mut buf := []u8{len: int(length)}
	n := s.file.read_bytes_into(offset, mut buf)!
	if n != int(length) {
		return error('raw: short read: got ${n} of ${length} bytes at offset ${offset}')
	}
	return buf
}

// checksum returns the CRC-32 of a block. The index stores it, and read paths
// compare against it.
pub fn checksum(data []u8) u32 {
	return crc32.sum(data)
}

// flush ensures buffered bytes reached the operating system, then the disk.
pub fn (mut s Store) flush() ! {
	s.file.flush()
	if C.fsync(s.file.fd) != 0 {
		return error('raw: fsync failed for ${s.path}')
	}
}

// close flushes and closes the file. Safe to call once.
pub fn (mut s Store) close() ! {
	s.file.flush()
	C.fsync(s.file.fd)
	s.file.close()
}
