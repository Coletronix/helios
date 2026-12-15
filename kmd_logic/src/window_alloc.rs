//! Offset allocator for the host-visible BAR window (the KMD-owned part above
//! the VidMm reserve), plus the deferred-free quarantine that keeps a range
//! from being reissued while a user view of the old blob still exists.
//!
//! Lives here rather than in `kmd_render` so it has a host test oracle. The
//! KMD wraps it (`virtio/gpu/mod.rs`'s `WindowAllocator`) and turns the
//! outcomes below into its counters; nothing in here touches an atomic.
//!
//! # Free list invariant
//!
//! Free ranges are pairwise disjoint and pairwise **non-adjacent**, and none
//! ends at `next_offset` (that space is returned to the bump region instead).
//! The old free path merged a freed range into at most ONE neighbour and never
//! re-checked the high-water mark after merging, so a range freed between two
//! free neighbours left two adjacent entries that were never joined again. The
//! list then filled to its 1024-entry cap and every later free was dropped,
//! leaking that offset space for the rest of the boot.
//!
//! With the invariant, every free range is immediately followed by allocated
//! space, so the list never holds more entries than there are live
//! allocations. [`WindowAllocator::new`] sizes it from that bound, which makes
//! [`FreeOutcome::Dropped`] unreachable unless the caller exceeds the
//! allocation count it declared.
//!
//! # Deferred frees
//!
//! `DestroyAllocation` of an adopted (shared) blob unmaps the host side and used
//! to return the window range immediately. A process that had mapped the blob
//! with `MAP_BLOB` still had a user VA over those BAR pages until it sent
//! `RELEASE_BLOB` or its device was destroyed, so the next blob placed in the
//! range was readable and writable through that stale view: another
//! resource's contents, possibly another process's. [`WindowAllocator::defer`]
//! parks the range under its resource id; the KMD releases it with
//! [`WindowAllocator::release_deferred`] once no mapping of that id remains.

extern crate alloc;

use alloc::vec::Vec;

/// A span of window offset space.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct WindowRange {
    pub offset: u64,
    pub len: u64,
}

impl WindowRange {
    fn end(&self) -> u64 {
        self.offset + self.len
    }
}

/// Result of [`WindowAllocator::free`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FreeOutcome {
    /// Returned to the free list or the bump region.
    Freed,
    /// Zero length, or below the VidMm reserve (VidMm owns those offsets).
    Ignored,
    /// Overlaps space that is already free: a double free. Nothing changed.
    Overlap,
    /// The free list was full, so the range is lost until reboot. Unreachable
    /// while live allocations stay within the bound given to `new`.
    Dropped,
}

/// Result of [`WindowAllocator::defer`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DeferOutcome {
    Deferred,
    /// Zero length or below the reserve: nothing to hold back.
    Ignored,
    /// The quarantine is full. The range is deliberately LEAKED rather than
    /// freed: losing offset space is recoverable at reboot, aliasing a live
    /// user view is not.
    Leaked,
}

#[derive(Clone, Copy)]
struct Deferred {
    resource_id: u32,
    range: WindowRange,
}

pub struct WindowAllocator {
    /// Total bytes of the host-visible window (0 if the device exposes none).
    pub window_len: u64,
    /// First `reserve` bytes belong to VidMm; never issued or reclaimed here.
    pub reserve: u64,
    /// Bump high-water.
    pub next_offset: u64,
    free_ranges: Vec<WindowRange>,
    free_cap: usize,
    deferred: Vec<Deferred>,
    deferred_cap: usize,
}

impl WindowAllocator {
    /// Allocates both lists up front; nothing after this allocates, so `alloc`,
    /// `free`, `defer` and `release_deferred` are safe under a spinlock.
    ///
    /// `max_live` is the most allocations that can be outstanding at once (the
    /// KMD passes its blob-table size). The free list is sized `max_live +
    /// max_deferred + 1`: deferred ranges still occupy space, so they count as
    /// live for the invariant's bound.
    pub fn new(window_len: u64, max_live: usize, max_deferred: usize) -> Self {
        let free_cap = max_live + max_deferred + 1;
        Self {
            window_len,
            reserve: 0,
            next_offset: 0,
            free_ranges: Vec::with_capacity(free_cap),
            free_cap,
            deferred: Vec::with_capacity(max_deferred),
            deferred_cap: max_deferred,
        }
    }

    /// True while nothing has been issued, freed or deferred.
    pub fn is_pristine(&self) -> bool {
        self.next_offset == self.reserve && self.free_ranges.is_empty() && self.deferred.is_empty()
    }

    /// Install the VidMm reserve. Only legal while pristine; returns whether
    /// it was installed.
    pub fn set_reserve(&mut self, len: u64) -> bool {
        if !self.is_pristine() {
            return false;
        }
        self.reserve = len;
        self.next_offset = len;
        true
    }

    /// Bytes issued and not yet returned (deferred ranges count as issued).
    /// Includes the reserve, as the old accounting did.
    pub fn used(&self) -> u64 {
        let free: u64 = self.free_ranges.iter().map(|r| r.len).sum();
        self.next_offset.saturating_sub(free)
    }

    /// Number of free-list entries (diagnostics, tests).
    pub fn free_range_count(&self) -> usize {
        self.free_ranges.len()
    }

    /// Number of deferred ranges (diagnostics, tests).
    pub fn deferred_count(&self) -> usize {
        self.deferred.len()
    }

    /// First fit from the free list, else bump. `None` = window exhausted.
    pub fn alloc(&mut self, len: u64) -> Option<u64> {
        if len == 0 {
            return None;
        }
        if let Some(idx) = self.free_ranges.iter().position(|r| r.len >= len) {
            let r = &mut self.free_ranges[idx];
            let offset = r.offset;
            if r.len == len {
                self.free_ranges.swap_remove(idx);
            } else {
                // The remainder keeps its upper neighbour (allocated space) and
                // gains the new allocation as its lower one: still non-adjacent.
                r.offset += len;
                r.len -= len;
            }
            return Some(offset);
        }
        let end = self.next_offset.checked_add(len).filter(|&e| e <= self.window_len)?;
        let offset = self.next_offset;
        self.next_offset = end;
        Some(offset)
    }

    /// Return a range, merging it with BOTH free neighbours and folding the
    /// result into the bump region if it reaches `next_offset`.
    pub fn free(&mut self, offset: u64, len: u64) -> FreeOutcome {
        if len == 0 || offset < self.reserve {
            return FreeOutcome::Ignored;
        }
        let Some(end) = offset.checked_add(len) else {
            return FreeOutcome::Overlap;
        };
        if end > self.next_offset {
            // Never issued (or already folded into the bump region).
            return FreeOutcome::Overlap;
        }
        let mut left = None;
        let mut right = None;
        for (i, r) in self.free_ranges.iter().enumerate() {
            if r.offset < end && offset < r.end() {
                return FreeOutcome::Overlap;
            }
            if r.end() == offset {
                left = Some(i);
            } else if r.offset == end {
                right = Some(i);
            }
        }
        let mut start = offset;
        let mut stop = end;
        // Remove the higher index first so the lower one stays valid across
        // swap_remove.
        let (first, second) = match (left, right) {
            (Some(l), Some(r)) if l > r => (Some(l), Some(r)),
            (l, r) => (r, l),
        };
        for idx in [first, second].into_iter().flatten() {
            let r = self.free_ranges.swap_remove(idx);
            start = start.min(r.offset);
            stop = stop.max(r.end());
        }
        if stop == self.next_offset {
            // No free range can end at `start`: the left neighbour, if any, was
            // just merged, and ranges are non-adjacent.
            self.next_offset = start;
            return FreeOutcome::Freed;
        }
        if self.free_ranges.len() >= self.free_cap {
            // Only reachable with no neighbour merged (a merge frees a slot),
            // so exactly the caller's range is lost; the caller counts it.
            return FreeOutcome::Dropped;
        }
        self.free_ranges.push(WindowRange {
            offset: start,
            len: stop - start,
        });
        FreeOutcome::Freed
    }

    /// Hold `[offset, offset + len)` back until [`Self::release_deferred`] is
    /// called for `resource_id`.
    pub fn defer(&mut self, resource_id: u32, offset: u64, len: u64) -> DeferOutcome {
        if len == 0 || offset < self.reserve {
            return DeferOutcome::Ignored;
        }
        if self.deferred.len() >= self.deferred_cap {
            return DeferOutcome::Leaked;
        }
        self.deferred.push(Deferred {
            resource_id,
            range: WindowRange { offset, len },
        });
        DeferOutcome::Deferred
    }

    /// Whether anything is deferred under `resource_id` (cheap: the quarantine
    /// is almost always empty).
    pub fn has_deferred(&self, resource_id: u32) -> bool {
        self.deferred.iter().any(|d| d.resource_id == resource_id)
    }

    /// Free every range deferred under `resource_id`. Idempotent: returns how
    /// many were released, and any `Dropped`/`Overlap` outcome among them
    /// through `on_bad` so the caller can count it.
    pub fn release_deferred(
        &mut self,
        resource_id: u32,
        mut on_bad: impl FnMut(FreeOutcome),
    ) -> usize {
        let mut released = 0;
        let mut i = 0;
        while i < self.deferred.len() {
            if self.deferred[i].resource_id == resource_id {
                let d = self.deferred.swap_remove(i);
                match self.free(d.range.offset, d.range.len) {
                    FreeOutcome::Freed | FreeOutcome::Ignored => {}
                    bad => on_bad(bad),
                }
                released += 1;
            } else {
                i += 1;
            }
        }
        released
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const PAGE: u64 = 4096;

    fn check_invariant(w: &WindowAllocator) {
        let mut r: Vec<WindowRange> = w.free_ranges.clone();
        r.sort_by_key(|x| x.offset);
        for pair in r.windows(2) {
            assert!(pair[0].end() < pair[1].offset, "adjacent or overlapping: {pair:?}");
        }
        for x in &r {
            assert!(x.offset >= w.reserve);
            assert!(x.end() < w.next_offset, "free range touches high-water: {x:?}");
        }
    }

    #[test]
    fn bridging_free_merges_both_neighbours() {
        let mut w = WindowAllocator::new(1 << 30, 16, 4);
        let a = w.alloc(PAGE).unwrap();
        let b = w.alloc(PAGE).unwrap();
        let c = w.alloc(PAGE).unwrap();
        let _d = w.alloc(PAGE).unwrap();
        assert_eq!(w.free(a, PAGE), FreeOutcome::Freed);
        assert_eq!(w.free(c, PAGE), FreeOutcome::Freed);
        assert_eq!(w.free_range_count(), 2);
        // The old code merged b into one side only and kept two adjacent entries.
        assert_eq!(w.free(b, PAGE), FreeOutcome::Freed);
        assert_eq!(w.free_range_count(), 1);
        assert_eq!(w.alloc(3 * PAGE), Some(a));
        check_invariant(&w);
    }

    #[test]
    fn merge_into_high_water_folds_everything_below() {
        let mut w = WindowAllocator::new(1 << 30, 16, 4);
        let a = w.alloc(PAGE).unwrap();
        let b = w.alloc(PAGE).unwrap();
        let c = w.alloc(PAGE).unwrap();
        w.free(a, PAGE);
        w.free(c, PAGE); // folds into bump
        w.free(b, PAGE); // merges with a AND reaches the high-water mark
        assert_eq!(w.free_range_count(), 0);
        assert_eq!(w.next_offset, 0);
    }

    #[test]
    fn reserve_offsets_are_never_touched() {
        let mut w = WindowAllocator::new(1 << 30, 16, 4);
        assert!(w.set_reserve(1 << 20));
        assert_eq!(w.alloc(PAGE), Some(1 << 20));
        assert_eq!(w.free(0, PAGE), FreeOutcome::Ignored);
        assert!(!w.set_reserve(2 << 20));
    }

    #[test]
    fn double_free_is_refused() {
        let mut w = WindowAllocator::new(1 << 30, 16, 4);
        let a = w.alloc(PAGE).unwrap();
        let _b = w.alloc(PAGE).unwrap();
        assert_eq!(w.free(a, PAGE), FreeOutcome::Freed);
        assert_eq!(w.free(a, PAGE), FreeOutcome::Overlap);
        assert_eq!(w.free(1 << 29, PAGE), FreeOutcome::Overlap);
    }

    #[test]
    fn deferred_range_is_not_reissued_until_released() {
        let mut w = WindowAllocator::new(1 << 30, 16, 4);
        let a = w.alloc(PAGE).unwrap();
        let _b = w.alloc(PAGE).unwrap();
        assert_eq!(w.defer(7, a, PAGE), DeferOutcome::Deferred);
        assert!(w.has_deferred(7) && !w.has_deferred(8));
        assert_ne!(w.alloc(PAGE), Some(a), "deferred range was handed out");
        assert_eq!(w.release_deferred(8, |_| panic!()), 0);
        assert_eq!(w.release_deferred(7, |o| panic!("{o:?}")), 1);
        assert_eq!(w.release_deferred(7, |_| panic!()), 0, "not idempotent");
        assert_eq!(w.alloc(PAGE), Some(a));
    }

    #[test]
    fn full_quarantine_leaks_instead_of_freeing() {
        let mut w = WindowAllocator::new(1 << 30, 16, 1);
        let a = w.alloc(PAGE).unwrap();
        let b = w.alloc(PAGE).unwrap();
        let _c = w.alloc(PAGE).unwrap();
        assert_eq!(w.defer(1, a, PAGE), DeferOutcome::Deferred);
        assert_eq!(w.defer(2, b, PAGE), DeferOutcome::Leaked);
        assert!(w.alloc(PAGE) != Some(b));
    }

    /// The workload that wedged the real driver: a pool of live blobs of random
    /// page-rounded sizes, randomly replaced. With the free list sized from the
    /// live bound, nothing is ever dropped and nothing leaks.
    #[test]
    fn random_churn_never_drops_or_leaks() {
        let live_max = 300usize;
        let mut w = WindowAllocator::new(8 << 30, live_max, 64);
        w.set_reserve(1 << 30);
        let mut rng = 0x9E37_79B9_7F4A_7C15u64;
        let mut next = || {
            rng ^= rng << 13;
            rng ^= rng >> 7;
            rng ^= rng << 17;
            rng
        };
        let mut live: Vec<Option<(u64, u64)>> = alloc::vec![None; live_max];
        for i in 0..200_000 {
            let k = (next() % live_max as u64) as usize;
            if let Some((o, l)) = live[k].take() {
                if i % 7 == 0 {
                    // Some frees go through the quarantine, as adopted blobs do.
                    assert_eq!(w.defer(k as u32, o, l), DeferOutcome::Deferred);
                    assert_eq!(w.release_deferred(k as u32, |o| panic!("{o:?}")), 1);
                } else {
                    assert_eq!(w.free(o, l), FreeOutcome::Freed);
                }
            }
            let len = ((next() % (8 << 20)) + 256 + PAGE - 1) & !(PAGE - 1);
            let o = w.alloc(len).expect("window exhausted with ~1.2 GB live of 7 GB");
            live[k] = Some((o, len));
            if i % 1000 == 0 {
                check_invariant(&w);
                assert!(w.free_range_count() <= live_max);
            }
        }
        for (o, l) in live.into_iter().flatten() {
            assert_eq!(w.free(o, l), FreeOutcome::Freed);
        }
        assert_eq!(w.free_range_count(), 0);
        assert_eq!(w.next_offset, w.reserve, "space leaked");
    }
}
