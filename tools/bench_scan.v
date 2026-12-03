// Measures the pi digit path: window cost, scan cost, cache benefit, and peak
// memory. Run with: v run tools/bench_scan.v
//
// Every number in the README comes from here. BBP is O(position) per window,
// so these curves are the whole reason the default search range is small.
import pi
import time
import os

fn rss_kb() u64 {
	// Status: VmRSS in kB, Linux only. Returns 0 elsewhere.
	data := os.read_file('/proc/self/status') or { return 0 }
	for line in data.split_into_lines() {
		if line.starts_with('VmRSS:') {
			return line.all_after(':').trim_space().all_before(' ').u64()
		}
	}
	return 0
}

// V 0.5.2 names the type StopWatch and exposes .elapsed() as a Duration.
fn ms(sw time.StopWatch) i64 {
	return sw.elapsed().milliseconds()
}

fn scan(end u64, step u64) (i64, string) {
	sw := time.new_stopwatch()
	mut p := u64(0)
	mut out := ''
	for p < end {
		take := if end - p < step { end - p } else { step }
		h := pi.hex(p, take) or { panic(err) }
		if p == 0 {
			out = h
		}
		p += take
	}
	return ms(sw), out
}

fn main() {
	println('== single window cost (digits per one BBP call) ==')
	for pos in [u64(0), 1024, 4096, 16384, 65536] {
		sw := time.new_stopwatch()
		h := pi.hex(pos, 4096) or { panic(err) }
		println('  4096 digits @${pos}: ${ms(sw)} ms (${h.len} digits)')
	}

	println('')
	println('== scan cost by block size (how the search reads the stream) ==')
	mut small := u64(0)
	mut large := u64(0)
	for end in [u64(4096), 16384] {
		for step in [u64(64), 256, 1024, 4096] {
			if step > end {
				continue
			}
			d, _ := scan(end, step)
			if step == 4096 {
				if end == 4096 {
					small = d
				} else {
					large = d
				}
			}
			println('  scan to ${end} in ${step}-digit blocks: ${d} ms')
		}
	}

	println('')
	// The projection is COMPUTED from the two measured points above rather than
	// hardcoded: earlier hardcoded figures survived a rewrite that changed the
	// evaluator and silently became wrong. Cost grows with the start position an
	// evaluator has to walk through, so a scan to N is roughly quadratic in N.
	if small > 0 && large > 0 {
		ratio := f64(large) / f64(small)
		println('== measured growth ==')
		println('  scan to 4096: ${small} ms')
		println('  scan to 16384: ${large} ms (${ratio:.1f}x for 4x the range)')
		// Quadratic is a slight OVERestimate, measured at 32768 (14062 ms against a
		// projection of 15372 ms), which is the safe direction for a projection. It
		// is printed as "up to" rather than as a number to quote.
		for end in [u64(32768), 65536] {
			k := f64(end) / 16384.0
			println('  scan to ${end}: up to ~${u64(f64(large) * k * k)} ms (projection, quadratic)')
		}
	}

	println('')
	println('== cache benefit within one process ==')
	mut c := pi.new_cache(16384)
	for round in 0 .. 3 {
		sw := time.new_stopwatch()
		mut p := u64(0)
		for p < 16384 {
			take := if 16384 - p < 4096 { 16384 - p } else { 4096 }
			_ := c.hex(p, int(take)) or { panic(err) }
			p += take
		}
		println('  pass ${round + 1} over 16384 digits: ${ms(sw)} ms')
	}
	hits, misses := c.stats()
	println('  cache hits=${hits} misses=${misses}')

	println('')
	println('== memory ==')
	println('  peak RSS after the runs above: ${rss_kb()} kB')
	println('  a 4096-digit window is a ${4096} byte string; the cache keeps at most')
	println('  cache_digits digits, so its ceiling is bounded and predictable.')
}
