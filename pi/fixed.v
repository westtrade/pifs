// Fixed-point arithmetic for the BBP series, without a general bignum.
//
// WHY THIS EXISTS
// The first version of this module used math.big. It was exact but it LEAKED:
// V 0.5.2 has neither a garbage collector nor usable autofree in this
// environment, and every big.Int arithmetic operator allocates a fresh value
// that is never reclaimed. Measured growth was ~199 MB for one 4096-digit
// window and ~1.3 GB for a scan of 16384 digits, which makes a long-running
// store impossible.
//
// This module keeps the same exact fixed-point semantics with flat []u64
// accumulators, allocated once per window and mutated in place. Nothing is
// allocated inside a term loop.
//
// REPRESENTATION
// A Frac is a value modulo 2^scale, holding `scale` fractional bits: the
// represented number is raw * 2^-scale, where raw is a little-endian array of
// 32-bit limbs. 32 bits is chosen so that limb*divisor + carry always fits in
// u64 for any divisor below 2^32, which covers every BBP denominator in the
// supported position range.
module pi

// limb_bits is the width of one limb. 32 keeps every intermediate product
// comfortably inside u64.
const limb_bits = 32
const limb_mask = u64(0xFFFFFFFF)

// limbs_for returns how many limbs hold `scale` fractional bits, plus one spare
// limb so intermediate sums cannot silently drop a carry.
fn limbs_for(scale int) int {
	return (scale + limb_bits - 1) / limb_bits + 1
}

// Frac is an unsigned fixed-point accumulator modulo 2^scale.
struct Frac {
mut:
	limbs   []u64 // little-endian 32-bit limbs
	scratch []u64 // reused quotient buffer, never allocated per term
}

// new_frac allocates a zero value with room for `scale` bits.
fn new_frac(scale int) Frac {
	n := limbs_for(scale)
	return Frac{
		limbs:   []u64{len: n, init: 0}
		scratch: []u64{len: n, init: 0}
	}
}

// clone returns an independent accumulator with the same value.
//
// A plain struct assignment in V copies the slice HEADER, not the limbs, so the
// copy would alias this accumulator. Every place that needs a snapshot must use
// this method.
fn (f &Frac) clone() Frac {
	mut g := Frac{
		limbs:   []u64{len: f.limbs.len, init: 0}
		scratch: []u64{len: f.scratch.len, init: 0}
	}
	for i in 0 .. f.limbs.len {
		g.limbs[i] = f.limbs[i]
	}
	return g
}

// sub_assign reduces this accumulator by `other` modulo 2^(total bits).
fn (mut f Frac) sub_assign(other &Frac) {
	f.sub_frac(other)
}

// zero clears the accumulator.
fn (mut f Frac) zero() {
	for i in 0 .. f.limbs.len {
		f.limbs[i] = 0
	}
}

// is_zero reports whether the accumulator holds nothing.
fn (f &Frac) is_zero() bool {
	for l in f.limbs {
		if l != 0 {
			return false
		}
	}
	return true
}

// add_mul_shifted_div adds or subtracts floor(mult * 2^bit / divisor).
//
// This is the only nontrivial operation the BBP series needs. It is exact: the
// division runs limb by limb from the most significant end with a u64
// remainder, then the quotient is added or subtracted limb by limb. `mult`
// stays below 2^28 in practice, so `mult << 32` cannot overflow.
fn (mut f Frac) add_mul_shifted_div(mult u64, bit int, divisor u64, subtract bool) {
	if divisor == 0 || mult == 0 || bit < 0 {
		return
	}
	li := bit / limb_bits
	off := bit % limb_bits
	// `mult << off` is split across limbs li and li+1. When off is zero the high
	// half can still be non-zero for large mult, so both cases are checked
	// against the spare limb the accumulator always carries.
	mut hi := mult >> u64(limb_bits)
	mut lo := mult & limb_mask
	if off > 0 {
		hi = mult >> u64(limb_bits - off)
		lo = (mult << u64(off)) & limb_mask
	}
	need := if hi != 0 { li + 2 } else { li + 1 }
	if need > f.limbs.len {
		return
	}

	// Pass 1: divide, most significant limb first, so the remainder flows down.
	mut carry := u64(0)
	for i := f.limbs.len - 1; i >= 0; i-- {
		mut extra := u64(0)
		if i == li + 1 {
			extra = hi
		} else if i == li {
			extra = lo
		}
		cur := (carry << u64(limb_bits)) | extra
		f.scratch[i] = cur / divisor
		carry = cur % divisor
	}

	// Pass 2: combine, least significant limb first.
	if subtract {
		mut borrow := u64(0)
		for i in 0 .. f.limbs.len {
			cur := f.limbs[i]
			sub := f.scratch[i] + borrow
			if cur >= sub {
				f.limbs[i] = cur - sub
				borrow = 0
			} else {
				f.limbs[i] = (cur + limb_mask + 1) - sub
				borrow = 1
			}
		}
	} else {
		mut c := u64(0)
		for i in 0 .. f.limbs.len {
			cur := f.limbs[i] + f.scratch[i] + c
			f.limbs[i] = cur & limb_mask
			c = cur >> u64(limb_bits)
		}
	}
}

// add_u64 adds a small non-negative value.
fn (mut f Frac) add_u64(v u64) {
	mut carry := v
	mut i := 0
	for carry != 0 && i < f.limbs.len {
		sum := f.limbs[i] + (carry & limb_mask)
		f.limbs[i] = sum & limb_mask
		carry = (carry >> u64(limb_bits)) + (sum >> u64(limb_bits))
		i++
	}
}

// sub_u64 subtracts a small non-negative value, assuming it fits.
fn (mut f Frac) sub_u64(v u64) {
	mut borrow := v
	mut i := 0
	for borrow != 0 && i < f.limbs.len {
		cur := f.limbs[i]
		sub := borrow & limb_mask
		if cur >= sub {
			f.limbs[i] = cur - sub
			borrow >>= u64(limb_bits)
		} else {
			f.limbs[i] = (cur + limb_mask + 1) - sub
			borrow = (borrow >> u64(limb_bits)) + 1
		}
		i++
	}
}

// mul_small multiplies the whole accumulator by a small factor.
fn (mut f Frac) mul_small(m u64) {
	mut carry := u64(0)
	for i in 0 .. f.limbs.len {
		cur := f.limbs[i] * m + carry
		f.limbs[i] = cur & limb_mask
		carry = cur >> u64(limb_bits)
	}
}

// add_frac adds another accumulator into this one.
fn (mut f Frac) add_frac(other &Frac) {
	mut c := u64(0)
	n := if f.limbs.len < other.limbs.len { f.limbs.len } else { other.limbs.len }
	for i in 0 .. n {
		cur := f.limbs[i] + other.limbs[i] + c
		f.limbs[i] = cur & limb_mask
		c = cur >> u64(limb_bits)
	}
}

// sub_frac subtracts another accumulator, assuming the result is non-negative.
fn (mut f Frac) sub_frac(other &Frac) {
	mut borrow := u64(0)
	n := if f.limbs.len < other.limbs.len { f.limbs.len } else { other.limbs.len }
	for i in 0 .. n {
		cur := f.limbs[i]
		sub := other.limbs[i] + borrow
		if cur >= sub {
			f.limbs[i] = cur - sub
			borrow = 0
		} else {
			f.limbs[i] = (cur + limb_mask + 1) - sub
			borrow = 1
		}
	}
}

// reduce drops everything at and above bit `scale`: reduction modulo 2^scale.
// The spare top limb is cleared so comparisons see a canonical value.
fn (mut f Frac) reduce(scale int) {
	li := scale / limb_bits
	off := scale % limb_bits
	if li < f.limbs.len {
		if off == 0 {
			f.limbs[li] = 0
		} else {
			f.limbs[li] &= (u64(1) << u64(off)) - 1
		}
		for i := li + 1; i < f.limbs.len; i++ {
			f.limbs[i] = 0
		}
	}
}

// get_bit returns bit `i` counted from the least significant fractional bit.
fn (f &Frac) get_bit(i int) u8 {
	if i < 0 {
		return 0
	}
	li := i / limb_bits
	if li >= f.limbs.len {
		return 0
	}
	return u8((f.limbs[li] >> u64(i % limb_bits)) & 1)
}

// nibble returns the four bits ending at `hi_bit` (bits hi_bit-3 .. hi_bit).
fn (f &Frac) nibble(hi_bit int) u8 {
	mut v := u8(0)
	for k in 0 .. 4 {
		v = (v << 1) | f.get_bit(hi_bit - k)
	}
	return v
}
