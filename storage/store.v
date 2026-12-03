// Hybrid pi/raw storage.
//
// WRITE PATH
//   1. try to find the block's hex form inside the configured pi range;
//   2. if found, re-read it through the ordinary read path and compare bytes;
//   3. only then record a `pi` location; otherwise append to raw and record a
//      `raw` location with the block's checksum.
//
// ORDERING AND CRASH SAFETY
// Payload first, index record second. The index append is fsynced, and a record
// is never written for a payload that did not reach the disk. On open, the index
// is read until the first damaged record and truncated there, so a crash can
// lose the newest block but can never expose a half-written one as valid.
//
// A lookup that fails to find a match is NOT an error: it is a normal outcome
// that routes the block to raw. A technical failure (I/O, uncertifiable digit)
// is an error and never silently becomes "not found".
module storage

import os
import os.filelock
import pi
import raw
import index
import search

// Config bounds the work done by one store and the memory used for caching.
pub struct Config {
pub mut:
	// search_start and search_end are inclusive HEX DIGIT positions.
	//
	// 16384 is a deliberate default, not a guess: BBP costs O(position) per
	// window, so the same digits get more expensive the deeper you look. The
	// measured curve for one full scan is ~1.1 s to 4k digits, ~5.6 s to 16k
	// and roughly ~25 s to 32k (tools/bench_scan.v). A store that takes half a
	// minute to accept its first block is not a usable default, so
	// the range stops where a miss still costs seconds. Raise it explicitly when
	// the hit rate matters more than latency -- and remember the digits are
	// cached, so a second block pays a fraction of the first.
	search_start u64
	search_end   u64 = 16_384
	// block_bytes is the maximum payload size handed to store().
	block_bytes int = 1024
	// cache_digits bounds the pi window cache.
	cache_digits int = 262_144
}

// Location is the address of one stored block.
//
// UNITS -- deliberately spelled out, because mixing them is the classic bug:
//   kind == .pi:  position is a HEX DIGIT index (0 = first digit after the
//                 point), length is a BYTE count, so the digit span is 2*length.
//   kind == .raw: position is a BYTE offset into the raw file, length is a
//                 BYTE count.
//   checksum always covers the original payload bytes.
pub struct Location {
pub:
	id       u64
	kind     index.Kind
	position u64
	length   u64
	checksum u32
}

// Store is an open hybrid store.
pub struct Store {
pub mut:
	dir string
mut:
	cfg       Config
	raw       raw.Store
	log       index.Log
	cache     pi.Cache
	guard     filelock.FileLock
	next_id   u64
	closed    bool
	truncated u64
}

// Open opens or creates a store in `dir`. It takes an exclusive file lock so two
// PROCESSES cannot corrupt the same files, and recovers a truncated index.
//
// The lock is advisory and process-scoped (flock), so it does not stop a second
// Store on the same directory inside one process: flock never conflicts with
// the process that already holds it. Two Store values sharing a directory in
// one process is a caller bug, and the raw append offset would still be
// consistent because each Store tracks its own size -- but index ids could
// collide. Keep one Store per directory per process.
pub fn open(dir string, cfg Config) !Store {
	if cfg.block_bytes < 1 {
		return error('storage: block_bytes must be at least 1')
	}
	if cfg.search_start > cfg.search_end {
		return error('storage: search_start exceeds search_end')
	}
	if cfg.search_end > pi.max_position {
		return error('storage: search_end exceeds pi.max_position ${pi.max_position}')
	}
	os.mkdir_all(dir)!

	// new_file locks an EXISTING file (O_RDWR), so create the lock file first.
	lock_path := os.join_path(dir, 'LOCK')
	if !os.exists(lock_path) {
		os.write_bytes(lock_path, []u8{})!
	}
	mut guard := filelock.new_file(lock_path)
	if !guard.try_acquire() {
		return error('storage: ${dir} is locked by another process')
	}
	raw_store := raw.open(os.join_path(dir, 'raw'))!
	log, truncated := index.open(os.join_path(dir, 'index'))!
	return Store{
		dir:       dir
		cfg:       cfg
		raw:       raw_store
		log:       log
		cache:     pi.new_cache(cfg.cache_digits)
		guard:     guard
		next_id:   log.next_id()
		truncated: truncated
	}
}

// config returns the active configuration.
pub fn (s &Store) config() Config {
	return s.cfg
}

// Match is the outcome of a pi search.
//
// "not found" is a normal result and a technical failure is an error, so they
// travel on different channels: only `found == false` may route a block to raw.
pub struct Match {
pub:
	found    bool
	position u64
}

// find_match searches the configured digit range for `needle`.
//
// The scan is KMP over blocks of certified digits, so a needle straddling a
// block boundary is still found, and each block is computed once.
fn (mut s Store) find_match(needle string) !Match {
	if u64(needle.len) > s.cfg.search_end - s.cfg.search_start + 1 {
		return Match{ found: false }
	}
	mut finder := search.new_finder(needle)!
	// Feed one extra block so a match starting near the end is still complete.
	last := s.cfg.search_end + 1
	mut p := s.cfg.search_start
	for p <= last {
		remaining := last - p + 1
		take := if remaining < u64(pi.block_digits) { int(remaining) } else { pi.block_digits }
		block := s.cache.hex(p, take)!
		if found := finder.feed(block) {
			if found >= s.cfg.search_start && found <= s.cfg.search_end {
				return Match{ found: true, position: found }
			}
		}
		p += u64(take)
	}
	return Match{ found: false }
}

// store saves `data` and returns its location.
//
// The returned location is only produced after the payload is durable and, for
// pi placements, after the bytes have been read back and compared.
pub fn (mut s Store) store(data []u8) !Location {
	if s.closed {
		return error('storage: store is closed')
	}
	if data.len > s.cfg.block_bytes {
		return error('storage: block of ${data.len} bytes exceeds block_bytes ${s.cfg.block_bytes}')
	}
	sum := raw.checksum(data)
	id := s.next_id

	if data.len > 0 {
		needle := pi.bytes_to_hex(data)
		m := s.find_match(needle)!
		if m.found {
			pos := m.position
			// Verify by reading back through the public read path.
			back := pi.hex(pos, u64(needle.len))!
			if back == needle {
				s.log.append(index.Entry{
					id:       id
					kind:     .pi
					position: pos
					length:   u64(data.len)
					checksum: sum
				})!
				s.next_id++
				return Location{
					id:       id
					kind:     .pi
					position: pos
					length:   u64(data.len)
					checksum: sum
				}
			}
			// A match that does not read back identically is a technical
			// failure, not an absent sequence: never fall through to raw
			// silently, because that would hide a broken digit path.
			return error('storage: pi candidate at ${pos} did not verify on read-back')
		}
	}

	// Not found (or empty): the payload goes to raw.
	offset := s.raw.append(data)!
	s.log.append(index.Entry{
		id:       id
		kind:     .raw
		position: offset
		length:   u64(data.len)
		checksum: sum
	})!
	s.next_id++
	return Location{
		id:       id
		kind:     .raw
		position: offset
		length:   u64(data.len)
		checksum: sum
	}
}

// read returns the payload of a location, checksum-verified.
//
// A mismatch is an error: corrupt data is never returned as if it were valid.
pub fn (mut s Store) read(loc Location) ![]u8 {
	if s.closed {
		return error('storage: store is closed')
	}
	if loc.length > u64(s.cfg.block_bytes) {
		return error('storage: location length ${loc.length} exceeds block_bytes')
	}
	mut data := []u8{}
	if loc.kind == .pi {
		data = pi.bytes(loc.position, loc.length)!
	} else {
		data = s.raw.read(loc.position, loc.length)!
	}
	got := raw.checksum(data)
	if got != loc.checksum {
		return error('storage: checksum mismatch for block ${loc.id}: stored ${loc.checksum:08x}, computed ${got:08x}')
	}
	return data
}

// verify checks that the payload at `loc` matches `expected`.
pub fn (mut s Store) verify(loc Location, expected []u8) !bool {
	if raw.checksum(expected) != loc.checksum {
		return error('storage: expected data does not match the location checksum')
	}
	data := s.read(loc)!
	return data == expected
}

// lookup returns a location by block id, or none when the id is unknown.
pub fn (s &Store) lookup(id u64) ?Location {
	e := s.log.get(id) or { return none }
	return Location{
		id:       e.id
		kind:     e.kind
		position: e.position
		length:   e.length
		checksum: e.checksum
	}
}

// blocks returns every live location in the index.
pub fn (s &Store) blocks() []Location {
	mut out := []Location{cap: s.log.entries.len}
	for e in s.log.all() {
		out << Location{
			id:       e.id
			kind:     e.kind
			position: e.position
			length:   e.length
			checksum: e.checksum
		}
	}
	return out
}

// flush pushes buffered bytes and the index to disk.
pub fn (mut s Store) flush() ! {
	s.raw.flush()!
	s.log.flush()!
}

// close flushes, closes files, and releases the file lock. Safe to call twice.
pub fn (mut s Store) close() ! {
	if s.closed {
		return
	}
	s.closed = true
	s.raw.close()!
	s.log.close()!
	s.guard.release()
}

// stats reports cache effectiveness and index size, for the CLI and tests.
pub fn (s &Store) stats() (u64, u64, int) {
	hits, misses := s.cache.stats()
	return hits, misses, s.log.entries.len
}
