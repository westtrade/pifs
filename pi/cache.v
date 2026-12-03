// Cached hex windows of pi.
//
// BBP costs O(position) per window, so a naive read of an arbitrary location is
// far too slow to repeat. This cache stores fixed-size aligned blocks and
// evicts by insertion order once a digit budget is exceeded.
//
// ponytail: FIFO eviction, not LRU -- the access pattern is a sequential tape
// during search, so FIFO is as good here and needs no extra bookkeeping.
module pi

// Cache holds aligned blocks of certified digits with a bounded total size.
pub struct Cache {
mut:
	blocks  map[u64]string
	order   []u64
	used    int
	budget  int
	compute int
	hits    u64
	misses  u64
}

// new_cache returns a cache that keeps at most `budget_digits` digits.
pub fn new_cache(budget_digits int) Cache {
	return Cache{
		budget:  budget_digits
		compute: block_digits
	}
}

// block_digits is the granularity of the cache: one BBP window per block.
//
// MEASURED, not guessed. BBP costs O(position) per window, so many tiny windows
// over the same span cost far more than one wide window: scanning to 16384
// digits took 11825 ms in 64-digit blocks versus 2903 ms in 1024-digit blocks
// (tools/bench_scan.v). A 4096-digit block keeps a 16 KiB string in memory,
// which is nothing, and makes a scan of the default range a single round number
// of calls instead of thousands.
pub const block_digits = 4096

// stats returns (hits, misses) for reporting.
pub fn (c &Cache) stats() (u64, u64) {
	return c.hits, c.misses
}

// clear drops everything. Used by tests.
pub fn (mut c Cache) clear() {
	c.blocks.clear()
	c.order.clear()
	c.used = 0
	c.hits = 0
	c.misses = 0
}

// block returns the certified digits of one aligned block.
fn (mut c Cache) block(start u64) !string {
	if d := c.blocks[start] {
		c.hits++
		return d
	}
	c.misses++
	remaining := max_position - start + 1
	want := if remaining < u64(block_digits) { int(remaining) } else { block_digits }
	wnd := eval_window(start, want)!
	digits := wnd.digits
	c.blocks[start] = digits
	c.order << start
	c.used += digits.len
	// Evict oldest blocks until the budget is respected. Never evict the block
	// that was just inserted, or a single huge block could thrash forever.
	for c.used > c.budget && c.order.len > 1 {
		oldest := c.order[0]
		c.order.delete(0)
		if old := c.blocks[oldest] {
			c.used -= old.len
			c.blocks.delete(oldest)
		}
	}
	return digits
}

// hex returns `count` certified digits starting at `position`, served from the
// cache when possible. The result always has exactly `count` digits.
pub fn (mut c Cache) hex(position u64, count int) !string {
	if count < 1 {
		return RangeError{ msg: 'count must be at least 1' }
	}
	if u64(count) - 1 > max_position - position {
		return RangeError{ msg: 'range ${position}..${position + u64(count) - 1} exceeds max_position' }
	}
	mut out := []u8{cap: count}
	mut p := position
	for out.len < count {
		start := p / u64(block_digits) * u64(block_digits)
		blk := c.block(start)!
		offset := int(p - start)
		if offset >= blk.len {
			return PrecisionError{
				position: p
				msg:      'cached block at ${start} is shorter than requested offset'
			}
		}
		mut take := blk.len - offset
		if take > count - out.len {
			take = count - out.len
		}
		out << blk.bytes()[offset..offset + take]
		p += u64(take)
	}
	return out.bytestr()
}
