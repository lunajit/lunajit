// Bundled memory allocator.
//
// Beware: this is a HEAVILY CUSTOMIZED version of dlmalloc.
// The original bears the following remark:
//
//   This is a version (aka dlmalloc) of malloc/free/realloc written by
//   Doug Lea and released to the public domain, as explained at
//   https://creativecommons.org/licenses/publicdomain.
//
//   * Version pre-2.8.4 Wed Mar 29 19:46:29 2006    (dl at gee)
//
// No additional copyright is claimed over the customizations.
// Please do NOT bother the original author about this version here!
//
// If you want to use dlmalloc in another project, you should get
// the original from: ftp://gee.cs.oswego.edu/pub/misc/
// For thread-safe derivatives, take a look at:
// - ptmalloc: https://www.malloc.de/
// - nedmalloc: https://www.nedprod.com/programs/portable/nedmalloc/

// To get the mremap prototype. Must be defined before any system includes.
#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif

#include "core/alloc.h"
#include "core/arch.h"

#ifndef LUAJIT_USE_SYSMALLOC

#include "core/alloc_sys.h"

#define ALIGNMENT      ((size_t)8)
#define ALIGN_MASK     (ALIGNMENT - 1)
#define WORD           sizeof(size_t)
#define WORD_BITS      (sizeof(size_t) * 8)
#define GRANULARITY    ((size_t)128 * 1024)
#define TRIM_THRESHOLD ((size_t)2 * 1024 * 1024)
#define MMAP_THRESHOLD ((size_t)128 * 1024)

#define MAX_RELEASE_CHECK_RATE 255

// -- Chunks -------------------------------------------------------------------

// The memory of the user starts at fd. The list is only used for free chunks.
typedef struct Chunk {
	size_t prev_foot; // Size of previous chunk (if free).
	size_t head;      // Size and inuse bits.
	struct Chunk *fd;
	struct Chunk *bk;
} Chunk;

// A large free chunk is the node of a tree, too.
typedef struct TreeChunk {
	// The first four fields must be compatible with Chunk.
	size_t prev_foot;
	size_t head;
	struct TreeChunk *fd;
	struct TreeChunk *bk;

	struct TreeChunk *child[2];
	struct TreeChunk *parent;
	uint32_t index;
} TreeChunk;

// Bits of head: the previous chunk or this chunk is in use.
#define PINUSE     ((size_t)1)
#define CINUSE     ((size_t)2)
#define INUSE_BITS (PINUSE | CINUSE)

// A direct chunk has its own block of memory. This bit is in prev_foot.
#define IS_DIRECT ((size_t)1)

// Head value for fenceposts.
#define FENCEPOST_HEAD (INUSE_BITS | WORD)

#define CHUNK_OVERHEAD        WORD
#define DIRECT_CHUNK_OVERHEAD (2 * WORD)
// Padding for the fake chunk after a direct chunk.
#define DIRECT_FOOT_PAD (4 * WORD)

// The smallest chunk. Bounds on request (not chunk) sizes.
#define MIN_CHUNK_SIZE ((sizeof(Chunk) + ALIGN_MASK) & ~ALIGN_MASK)
#define MAX_REQUEST    ((~MIN_CHUNK_SIZE + 1) << 2)
#define MIN_REQUEST    (MIN_CHUNK_SIZE - CHUNK_OVERHEAD - 1)

// Number of bytes to align an address, which has to be 2*WORD below the memory
// of the user.
static LJ_AINLINE size_t align_offset(const char *p) {
	return -((size_t)p + 2 * WORD) & ALIGN_MASK;
}

static LJ_AINLINE Chunk *align_as_chunk(char *p) { return (Chunk *)(p + align_offset(p)); }

static LJ_AINLINE void *chunk2mem(void *p) { return (char *)p + 2 * WORD; }

static LJ_AINLINE Chunk *mem2chunk(void *mem) { return (Chunk *)((char *)mem - 2 * WORD); }

// Size of a chunk for a request, without the check for the minimum.
static LJ_AINLINE size_t pad_request(size_t size) {
	return (size + CHUNK_OVERHEAD + ALIGN_MASK) & ~ALIGN_MASK;
}

static LJ_AINLINE size_t request2size(size_t size) {
	return size < MIN_REQUEST ? MIN_CHUNK_SIZE : pad_request(size);
}

static LJ_AINLINE bool cinuse(const Chunk *p) { return (p->head & CINUSE) != 0; }

static LJ_AINLINE bool pinuse(const Chunk *p) { return (p->head & PINUSE) != 0; }

static LJ_AINLINE size_t chunksize(const void *p) { return ((const Chunk *)p)->head & ~INUSE_BITS; }

static LJ_AINLINE bool is_direct(const Chunk *p) {
	return !pinuse(p) && (p->prev_foot & IS_DIRECT);
}

static LJ_AINLINE size_t overhead_for(const Chunk *p) {
	return is_direct(p) ? DIRECT_CHUNK_OVERHEAD : CHUNK_OVERHEAD;
}

static LJ_AINLINE Chunk *chunk_at(void *p, size_t ofs) { return (Chunk *)((char *)p + ofs); }

// Free chunk. The previous chunk is in use.
static LJ_AINLINE void set_free(Chunk *p, size_t size) {
	p->head = size | PINUSE;
	chunk_at(p, size)->prev_foot = size;
}

static LJ_AINLINE void set_free_before(Chunk *p, size_t size, Chunk *next) {
	next->head &= ~PINUSE;
	set_free(p, size);
}

// Chunk in use. The previous chunk is in use.
static LJ_AINLINE void set_used(void *p, size_t size) {
	((Chunk *)p)->head = size | PINUSE | CINUSE;
}

// Ditto, but the next chunk doesn't know this yet.
static LJ_AINLINE void set_used_before(void *p, size_t size) {
	set_used(p, size);
	chunk_at(p, size)->head |= PINUSE;
}

// Chunk in use. Keep the bit for the previous chunk.
static LJ_AINLINE void set_inuse(Chunk *p, size_t size) {
	p->head = (p->head & PINUSE) | size | CINUSE;
	chunk_at(p, size)->head |= PINUSE;
}

// -- State --------------------------------------------------------------------

// Memory from the operating system.
typedef struct Segment {
	char *base;
	size_t size;
	struct Segment *next;
} Segment;

#define NSMALLBINS        32
#define NTREEBINS         32
#define SMALLBIN_SHIFT    3
#define TREEBIN_SHIFT     8
#define MAX_SMALL_SIZE    (((size_t)1 << TREEBIN_SHIFT) - 1)
#define MAX_SMALL_REQUEST (MAX_SMALL_SIZE - ALIGN_MASK - CHUNK_OVERHEAD)

typedef struct AllocState {
	uint32_t smallmap; // Bins which are not empty.
	uint32_t treemap;
	size_t dvsize;
	size_t topsize;
	Chunk *dv;  // Remainder of the last split ("designated victim").
	Chunk *top; // Unused end of the current segment.
	size_t trim_check;
	size_t release_checks;
	Chunk *smallbins[(NSMALLBINS + 1) * 2];
	TreeChunk *treebins[NTREEBINS];
	Segment seg;
	PRNGState *prng;
	uintptr_t hint; // For sys_alloc().
} AllocState;

static LJ_AINLINE size_t page_align(size_t size) {
	return (size + (LJ_PAGESIZE - 1)) & ~(size_t)(LJ_PAGESIZE - 1);
}

static LJ_AINLINE size_t granularity_align(size_t size) {
	return (size + (GRANULARITY - 1)) & ~(GRANULARITY - 1);
}

static LJ_AINLINE size_t direct_align(size_t size) {
	return LJ_TARGET_WINDOWS ? granularity_align(size) : page_align(size);
}

static LJ_AINLINE bool segment_holds(const Segment *sp, const void *p) {
	return (const char *)p >= sp->base && (const char *)p < sp->base + sp->size;
}

// Segment which holds the given address.
static Segment *segment_holding(AllocState *m, const void *p) {
	Segment *sp = &m->seg;
	while (sp && !segment_holds(sp, p))
		sp = sp->next;
	return sp;
}

// Does the segment hold the description of a segment?
static bool has_segment_link(AllocState *m, const Segment *ss) {
	for (Segment *sp = &m->seg; sp; sp = sp->next)
		if (segment_holds(ss, sp))
			return true;
	return false;
}

// Padding at the end of a segment, including space that may be needed to place
// segment records and fenceposts when new noncontiguous segments are added.
#define SEGMENT_SIZE  ((sizeof(Segment) + CHUNK_OVERHEAD + ALIGN_MASK) & ~ALIGN_MASK)
#define TOP_FOOT_SIZE (SEGMENT_SIZE + MIN_CHUNK_SIZE)

// -- Bins ---------------------------------------------------------------------

static LJ_AINLINE bool is_small(size_t size) { return (size >> SMALLBIN_SHIFT) < NSMALLBINS; }

static LJ_AINLINE uint32_t small_index(size_t size) { return (uint32_t)(size >> SMALLBIN_SHIFT); }

static LJ_AINLINE size_t small_size(uint32_t i) { return (size_t)i << SMALLBIN_SHIFT; }

// The fields fd and bk of a header are the only ones which are used, so the
// headers overlap.
static LJ_AINLINE Chunk *smallbin_at(AllocState *m, uint32_t i) {
	return (Chunk *)&m->smallbins[i << 1];
}

static LJ_AINLINE uint32_t tree_index(size_t size) {
	size_t x = size >> TREEBIN_SHIFT;
	if (x == 0)
		return 0;
	if (x > 0xffff)
		return NTREEBINS - 1;
	uint32_t k = lj_fls((uint32_t)x);
	return (k << 1) + (uint32_t)((size >> (k + (TREEBIN_SHIFT - 1))) & 1);
}

// Shift placing maximum resolved bit in a tree at i as sign bit.
static LJ_AINLINE uint32_t tree_shift(uint32_t i) {
	return i == NTREEBINS - 1 ? 0 : (uint32_t)(WORD_BITS - 1) - ((i >> 1) + TREEBIN_SHIFT - 2);
}

static LJ_AINLINE TreeChunk *leftmost_child(const TreeChunk *t) {
	return t->child[0] ? t->child[0] : t->child[1];
}

// All bits above the lowest bit of x.
static LJ_AINLINE uint32_t left_bits(uint32_t x) { return (x << 1) | -(x << 1); }

static LJ_AINLINE void insert_small(AllocState *m, Chunk *p, size_t size) {
	uint32_t i = small_index(size);
	Chunk *b = smallbin_at(m, i), *f = b;
	if (m->smallmap & (1u << i))
		f = b->fd;
	else
		m->smallmap |= 1u << i;
	b->fd = p;
	f->bk = p;
	p->fd = f;
	p->bk = b;
}

static LJ_AINLINE void unlink_small(AllocState *m, Chunk *p, uint32_t i) {
	Chunk *f = p->fd, *b = p->bk;
	if (f == b) {
		m->smallmap &= ~(1u << i);
	} else {
		f->bk = b;
		b->fd = f;
	}
}

static void insert_large(AllocState *m, TreeChunk *x, size_t size) {
	uint32_t i = tree_index(size);
	TreeChunk **h = &m->treebins[i];
	x->index = i;
	x->child[0] = x->child[1] = NULL;
	if (!(m->treemap & (1u << i))) {
		m->treemap |= 1u << i;
		*h = x;
		x->parent = (TreeChunk *)h;
		x->fd = x->bk = x;
		return;
	}
	TreeChunk *t = *h;
	for (size_t k = size << tree_shift(i); chunksize(t) != size; k <<= 1) {
		TreeChunk **c = &t->child[(k >> (WORD_BITS - 1)) & 1];
		if (!*c) {
			*c = x;
			x->parent = t;
			x->fd = x->bk = x;
			return;
		}
		t = *c;
	}
	// Same size as another chunk: only one of them is in the tree.
	TreeChunk *f = t->fd;
	t->fd = f->bk = x;
	x->fd = f;
	x->bk = t;
	x->parent = NULL;
}

static void unlink_large(AllocState *m, TreeChunk *x) {
	TreeChunk *xp = x->parent, *r;
	if (x->bk != x) {
		TreeChunk *f = x->fd;
		r = x->bk;
		f->bk = r;
		r->fd = f;
	} else { // Replace it with any leaf below.
		TreeChunk **rp = &x->child[x->child[1] != NULL];
		r = *rp;
		if (r) {
			TreeChunk **cp;
			while (*(cp = &r->child[1]) || *(cp = &r->child[0]))
				r = *(rp = cp);
			*rp = NULL;
		}
	}
	if (!xp)
		return;
	TreeChunk **h = &m->treebins[x->index];
	if (x == *h) {
		if (!(*h = r))
			m->treemap &= ~(1u << x->index);
	} else {
		xp->child[xp->child[0] != x] = r;
	}
	if (!r)
		return;
	r->parent = xp;
	for (int i = 0; i < 2; i++) {
		TreeChunk *c = x->child[i];
		if (c) {
			r->child[i] = c;
			c->parent = r;
		}
	}
}

static LJ_AINLINE void insert_chunk(AllocState *m, Chunk *p, size_t size) {
	if (is_small(size))
		insert_small(m, p, size);
	else
		insert_large(m, (TreeChunk *)p, size);
}

static LJ_AINLINE void unlink_chunk(AllocState *m, Chunk *p, size_t size) {
	if (is_small(size))
		unlink_small(m, p, small_index(size));
	else
		unlink_large(m, (TreeChunk *)p);
}

// Bin the old dv, which must be small.
static LJ_AINLINE void replace_dv(AllocState *m, Chunk *p, size_t size) {
	if (m->dvsize != 0)
		insert_small(m, m->dv, m->dvsize);
	m->dvsize = size;
	m->dv = p;
}

// -- Direct-mmapping chunks ---------------------------------------------------

static void *direct_alloc(AllocState *m, size_t nb) {
	size_t mmsize = direct_align(nb + 6 * WORD + ALIGN_MASK);
	if (LJ_LIKELY(mmsize > nb)) { // Check for wrap around 0
		char *mm = (char *)sys_alloc_direct(&m->hint, m->prng, mmsize);
		if (mm != NULL) {
			size_t offset = align_offset((char *)mm);
			size_t psize = mmsize - offset - DIRECT_FOOT_PAD;
			Chunk *p = (Chunk *)(mm + offset);
			p->prev_foot = offset | IS_DIRECT;
			p->head = psize | CINUSE;
			chunk_at(p, psize)->head = FENCEPOST_HEAD;
			chunk_at(p, psize + WORD)->head = 0;
			return chunk2mem(p);
		}
	}
	UNUSED(m);
	return NULL;
}

static Chunk *direct_resize(Chunk *oldp, size_t nb) {
	size_t oldsize = chunksize(oldp);
	if (is_small(nb)) // Can't shrink direct regions below small size
		return NULL;
	// Keep old chunk if big enough but not too big
	if (oldsize >= nb + WORD && (oldsize - nb) <= (GRANULARITY >> 1)) {
		return oldp;
	} else {
		size_t offset = oldp->prev_foot & ~IS_DIRECT;
		size_t oldmmsize = oldsize + offset + DIRECT_FOOT_PAD;
		size_t newmmsize = direct_align(nb + 6 * WORD + ALIGN_MASK);
		char *cp = (char *)sys_resize((char *)oldp - offset, oldmmsize, newmmsize, true);
		if (cp != NULL) {
			Chunk *newp = (Chunk *)(cp + offset);
			size_t psize = newmmsize - offset - DIRECT_FOOT_PAD;
			newp->head = psize | CINUSE;
			chunk_at(newp, psize)->head = FENCEPOST_HEAD;
			chunk_at(newp, psize + WORD)->head = 0;
			return newp;
		}
	}
	return NULL;
}

// -- Mspace management --------------------------------------------------------

// Initialize top chunk and its size
static void init_top(AllocState *m, Chunk *p, size_t psize) {
	// Ensure alignment
	size_t offset = align_offset((char *)p);
	p = (Chunk *)((char *)p + offset);
	psize -= offset;

	m->top = p;
	m->topsize = psize;
	p->head = psize | PINUSE;
	// set size of fake trailing chunk holding overhead space only once
	chunk_at(p, psize)->head = TOP_FOOT_SIZE;
	m->trim_check = TRIM_THRESHOLD; // reset on each update
}

// Initialize bins for a new AllocState *that is otherwise zeroed out
static void init_bins(AllocState *m) {
	// Establish circular links for smallbins
	for (uint32_t i = 0; i < NSMALLBINS; i++) {
		Chunk *bin = smallbin_at(m, i);
		bin->fd = bin->bk = bin;
	}
}

// Allocate chunk and prepend remainder with chunk in successor base.
static void *prepend_alloc(AllocState *m, char *newbase, char *oldbase, size_t nb) {
	Chunk *p = align_as_chunk(newbase);
	Chunk *oldfirst = align_as_chunk(oldbase);
	size_t psize = (size_t)((char *)oldfirst - (char *)p);
	Chunk *q = chunk_at(p, nb);
	size_t qsize = psize - nb;
	set_used(p, nb);

	// consolidate remainder with first chunk of old base
	if (oldfirst == m->top) {
		size_t tsize = m->topsize += qsize;
		m->top = q;
		q->head = tsize | PINUSE;
	} else if (oldfirst == m->dv) {
		size_t dsize = m->dvsize += qsize;
		m->dv = q;
		set_free(q, dsize);
	} else {
		if (!cinuse(oldfirst)) {
			size_t nsize = chunksize(oldfirst);
			unlink_chunk(m, oldfirst, nsize);
			oldfirst = chunk_at(oldfirst, nsize);
			qsize += nsize;
		}
		set_free_before(q, qsize, oldfirst);
		insert_chunk(m, q, qsize);
	}

	return chunk2mem(p);
}

// Add a segment to hold a new noncontiguous region
static void add_segment(AllocState *m, char *tbase, size_t tsize) {
	// Determine locations and sizes of segment, fenceposts, old top
	char *old_top = (char *)m->top;
	Segment *oldsp = segment_holding(m, old_top);
	char *old_end = oldsp->base + oldsp->size;
	size_t ssize = pad_request(sizeof(Segment));
	char *rawsp = old_end - (ssize + 4 * WORD + ALIGN_MASK);
	size_t offset = align_offset((char *)rawsp);
	char *asp = rawsp + offset;
	char *csp = (asp < (old_top + MIN_CHUNK_SIZE)) ? old_top : asp;
	Chunk *sp = (Chunk *)csp;
	Segment *ss = (Segment *)(chunk2mem(sp));
	Chunk *tnext = chunk_at(sp, ssize);
	Chunk *p = tnext;

	// reset top to new space
	init_top(m, (Chunk *)tbase, tsize - TOP_FOOT_SIZE);

	// Set up segment record
	set_used(sp, ssize);
	*ss = m->seg; // Push current record
	m->seg.base = tbase;
	m->seg.size = tsize;
	m->seg.next = ss;

	// Insert trailing fenceposts
	for (;;) {
		Chunk *nextp = chunk_at(p, WORD);
		p->head = FENCEPOST_HEAD;
		if ((char *)(&(nextp->head)) < old_end)
			p = nextp;
		else
			break;
	}

	// Insert the rest of old top into a bin as an ordinary free chunk
	if (csp != old_top) {
		Chunk *q = (Chunk *)old_top;
		size_t psize = (size_t)(csp - old_top);
		Chunk *tn = chunk_at(q, psize);
		set_free_before(q, psize, tn);
		insert_chunk(m, q, psize);
	}
}

// -- System allocation --------------------------------------------------------

static void *alloc_sys(AllocState *m, size_t nb) {
	char *tbase = NULL;
	size_t tsize = 0;

	// Directly map large chunks
	if (LJ_UNLIKELY(nb >= MMAP_THRESHOLD)) {
		void *mem = direct_alloc(m, nb);
		if (mem != NULL)
			return mem;
	}

	{
		size_t req = nb + TOP_FOOT_SIZE + 1;
		size_t rsize = granularity_align(req);
		if (LJ_LIKELY(rsize > nb)) { // Fail if wraps around zero
			char *mp = (char *)sys_alloc(&m->hint, m->prng, rsize);
			if (mp != NULL) {
				tbase = mp;
				tsize = rsize;
			}
		}
	}

	if (tbase != NULL) {
		Segment *sp = &m->seg;
		// Try to merge with an existing segment
		while (sp != NULL && tbase != sp->base + sp->size)
			sp = sp->next;
		if (sp != NULL && segment_holds(sp, m->top)) { // append
			sp->size += tsize;
			init_top(m, m->top, m->topsize + tsize);
		} else {
			sp = &m->seg;
			while (sp != NULL && sp->base != tbase + tsize)
				sp = sp->next;
			if (sp != NULL) {
				char *oldbase = sp->base;
				sp->base = tbase;
				sp->size += tsize;
				return prepend_alloc(m, tbase, oldbase, nb);
			} else {
				add_segment(m, tbase, tsize);
			}
		}

		if (nb < m->topsize) { // Allocate from new or extended top space
			size_t rsize = m->topsize -= nb;
			Chunk *p = m->top;
			Chunk *r = m->top = chunk_at(p, nb);
			r->head = rsize | PINUSE;
			set_used(p, nb);
			return chunk2mem(p);
		}
	}

	return NULL;
}

// -- System deallocation ------------------------------------------------------

// Unmap and unlink any mmapped segments that don't contain used chunks
static size_t release_unused_segments(AllocState *m) {
	size_t released = 0;
	size_t nsegs = 0;
	Segment *pred = &m->seg;
	Segment *sp = pred->next;
	while (sp != NULL) {
		char *base = sp->base;
		size_t size = sp->size;
		Segment *next = sp->next;
		nsegs++;
		{
			Chunk *p = align_as_chunk(base);
			size_t psize = chunksize(p);
			// Can unmap if first chunk holds entire segment and not pinned
			if (!cinuse(p) && (char *)p + psize == (char *)mem2chunk(sp)) {
				TreeChunk *tp = (TreeChunk *)p;
				if (p == m->dv) {
					m->dv = NULL;
					m->dvsize = 0;
				} else {
					unlink_large(m, tp);
				}
				if (sys_free(base, size)) {
					released += size;
					// unlink obsoleted record
					sp = pred;
					sp->next = next;
				} else { // back out if cannot unmap
					insert_large(m, tp, psize);
				}
			}
		}
		pred = sp;
		sp = next;
	}
	// Reset check counter
	m->release_checks = nsegs > MAX_RELEASE_CHECK_RATE ? nsegs : MAX_RELEASE_CHECK_RATE;
	return released;
}

static bool alloc_trim(AllocState *m, size_t pad) {
	size_t released = 0;
	if (pad < MAX_REQUEST && m->top) {
		pad += TOP_FOOT_SIZE; // ensure enough room for segment overhead

		if (m->topsize > pad) {
			// Shrink top space in granularity-size units, keeping at least one
			size_t unit = GRANULARITY;
			size_t extra = ((m->topsize - pad + (unit - 1)) / unit - 1) * unit;
			Segment *sp = segment_holding(m, (char *)m->top);

			if (sp->size >= extra && !has_segment_link(m, sp)) { // can't shrink if pinned
				size_t newsize = sp->size - extra;
				// Prefer mremap, fall back to munmap
				if (sys_resize(sp->base, sp->size, newsize, false) ||
					sys_free(sp->base + newsize, extra)) {
					released = extra;
				}
			}

			if (released != 0) {
				sp->size -= released;
				init_top(m, m->top, m->topsize - released);
			}
		}

		// Unmap any unused mmapped segments
		released += release_unused_segments(m);

		// On failure, disable autotrim to avoid repeated failed future calls
		if (released == 0 && m->topsize > m->trim_check)
			m->trim_check = SIZE_MAX;
	}

	return released != 0;
}

// -- Malloc support -----------------------------------------------------------

// allocate a large request from the best fitting chunk in a treebin
static void *tmalloc_large(AllocState *m, size_t nb) {
	TreeChunk *v = NULL;
	size_t rsize = ~nb + 1; // Unsigned negation
	TreeChunk *t;
	uint32_t idx = tree_index(nb);

	if ((t = m->treebins[idx]) != 0) {
		// Traverse tree for this bin looking for node with size == nb
		size_t sizebits = nb << tree_shift(idx);
		TreeChunk *rst = NULL; // The deepest untaken right subtree
		for (;;) {
			size_t trem = chunksize(t) - nb;
			if (trem < rsize) {
				v = t;
				if ((rsize = trem) == 0)
					break;
			}
			TreeChunk *rt = t->child[1];
			t = t->child[(sizebits >> (WORD_BITS - 1)) & 1];
			if (rt != NULL && rt != t)
				rst = rt;
			if (t == NULL) {
				t = rst; // set t to least subtree holding sizes > nb
				break;
			}
			sizebits <<= 1;
		}
	}

	if (t == NULL && v == NULL) { // set t to root of next non-empty treebin
		uint32_t leftbits = left_bits(1u << idx) & m->treemap;
		if (leftbits != 0)
			t = m->treebins[lj_ffs(leftbits)];
	}

	while (t != NULL) { // find smallest of tree or subtree
		size_t trem = chunksize(t) - nb;
		if (trem < rsize) {
			rsize = trem;
			v = t;
		}
		t = leftmost_child(t);
	}

	//  If dv is a better fit, return NULL so malloc will use it
	if (v != NULL && rsize < (size_t)(m->dvsize - nb)) {
		Chunk *r = chunk_at(v, nb);
		unlink_large(m, v);
		if (rsize < MIN_CHUNK_SIZE) {
			set_used_before(v, (rsize + nb));
		} else {
			set_used(v, nb);
			set_free(r, rsize);
			insert_chunk(m, r, rsize);
		}
		return chunk2mem(v);
	}
	return NULL;
}

// allocate a small request from the best fitting chunk in a treebin
static void *tmalloc_small(AllocState *m, size_t nb) {
	TreeChunk *t, *v;
	uint32_t i = lj_ffs(m->treemap);

	v = t = m->treebins[i];
	size_t rsize = chunksize(t) - nb;

	while ((t = leftmost_child(t)) != 0) {
		size_t trem = chunksize(t) - nb;
		if (trem < rsize) {
			rsize = trem;
			v = t;
		}
	}

	Chunk *r = chunk_at(v, nb);
	unlink_large(m, v);
	if (rsize < MIN_CHUNK_SIZE) {
		set_used_before(v, (rsize + nb));
	} else {
		set_used(v, nb);
		set_free(r, rsize);
		replace_dv(m, r, rsize);
	}
	return chunk2mem(v);
}

// -- Interface ----------------------------------------------------------------

void *lj_alloc_create(PRNGState *rs) {
	uintptr_t hint = 0;
	char *base = (char *)sys_alloc(&hint, rs, GRANULARITY);
	if (!base)
		return NULL;
	size_t size = pad_request(sizeof(AllocState));
	Chunk *p = align_as_chunk(base);
	AllocState *m = (AllocState *)chunk2mem(p);
	memset(m, 0, size);
	set_used(p, size);
	m->hint = hint;
	m->seg.base = base;
	m->seg.size = GRANULARITY;
	m->release_checks = MAX_RELEASE_CHECK_RATE;
	init_bins(m);
	Chunk *top = chunk_at(p, size);
	init_top(m, top, (size_t)(base + GRANULARITY - (char *)top) - TOP_FOOT_SIZE);
	return m;
}

void lj_alloc_setprng(void *msp, PRNGState *rs) {
	AllocState *ms = (AllocState *)msp;
	ms->prng = rs;
}

void lj_alloc_destroy(void *msp) {
	AllocState *ms = (AllocState *)msp;
	Segment *sp = &ms->seg;
	while (sp != NULL) {
		char *base = sp->base;
		size_t size = sp->size;
		sp = sp->next;
		sys_free(base, size);
	}
}

static LJ_NOINLINE void *lj_alloc_malloc(void *msp, size_t nsize) {
	AllocState *ms = (AllocState *)msp;
	void *mem;
	size_t nb;
	if (nsize <= MAX_SMALL_REQUEST) {
		nb = (nsize < MIN_REQUEST) ? MIN_CHUNK_SIZE : pad_request(nsize);
		uint32_t idx = small_index(nb);
		uint32_t smallbits = ms->smallmap >> idx;

		if ((smallbits & 0x3U) != 0) { // Remainderless fit to a smallbin.
			idx += ~smallbits & 1;     // Uses next bin if idx empty
			Chunk *b = smallbin_at(ms, idx);
			Chunk *p = b->fd;
			unlink_small(ms, p, idx);
			set_used_before(p, small_size(idx));
			mem = chunk2mem(p);
			return mem;
		} else if (nb > ms->dvsize) {
			if (smallbits != 0) { // Use chunk in next nonempty smallbin
				uint32_t leftbits = (smallbits << idx) & left_bits(1u << idx);
				uint32_t i = lj_ffs(leftbits);
				Chunk *b = smallbin_at(ms, i);
				Chunk *p = b->fd;
				unlink_small(ms, p, i);
				size_t rsize = small_size(i) - nb;
				// Fit here cannot be remainderless if 4byte sizes
				if (WORD != 4 && rsize < MIN_CHUNK_SIZE) {
					set_used_before(p, small_size(i));
				} else {
					set_used(p, nb);
					Chunk *r = chunk_at(p, nb);
					set_free(r, rsize);
					replace_dv(ms, r, rsize);
				}
				mem = chunk2mem(p);
				return mem;
			} else if (ms->treemap != 0 && (mem = tmalloc_small(ms, nb)) != 0) {
				return mem;
			}
		}
	} else if (nsize >= MAX_REQUEST) {
		nb = SIZE_MAX; // Too big to allocate. Force failure (in sys alloc)
	} else {
		nb = pad_request(nsize);
		if (ms->treemap != 0 && (mem = tmalloc_large(ms, nb)) != 0) {
			return mem;
		}
	}

	if (nb <= ms->dvsize) {
		size_t rsize = ms->dvsize - nb;
		Chunk *p = ms->dv;
		if (rsize >= MIN_CHUNK_SIZE) { // split dv
			Chunk *r = ms->dv = chunk_at(p, nb);
			ms->dvsize = rsize;
			set_free(r, rsize);
			set_used(p, nb);
		} else { // exhaust dv
			size_t dvs = ms->dvsize;
			ms->dvsize = 0;
			ms->dv = NULL;
			set_used_before(p, dvs);
		}
		mem = chunk2mem(p);
		return mem;
	} else if (nb < ms->topsize) { // Split top
		size_t rsize = ms->topsize -= nb;
		Chunk *p = ms->top;
		Chunk *r = ms->top = chunk_at(p, nb);
		r->head = rsize | PINUSE;
		set_used(p, nb);
		mem = chunk2mem(p);
		return mem;
	}
	return alloc_sys(ms, nb);
}

static LJ_NOINLINE void *lj_alloc_free(void *msp, void *ptr) {
	if (ptr != NULL) {
		Chunk *p = mem2chunk(ptr);
		AllocState *fm = (AllocState *)msp;
		size_t psize = chunksize(p);
		Chunk *next = chunk_at(p, psize);
		if (!pinuse(p)) {
			size_t prevsize = p->prev_foot;
			if ((prevsize & IS_DIRECT) != 0) {
				prevsize &= ~IS_DIRECT;
				psize += prevsize + DIRECT_FOOT_PAD;
				sys_free((char *)p - prevsize, psize);
				return NULL;
			} else {
				Chunk *prev = (Chunk *)((char *)p - prevsize);
				psize += prevsize;
				p = prev;
				// consolidate backward
				if (p != fm->dv) {
					unlink_chunk(fm, p, prevsize);
				} else if ((next->head & INUSE_BITS) == INUSE_BITS) {
					fm->dvsize = psize;
					set_free_before(p, psize, next);
					return NULL;
				}
			}
		}
		if (!cinuse(next)) { // consolidate forward
			if (next == fm->top) {
				size_t tsize = fm->topsize += psize;
				fm->top = p;
				p->head = tsize | PINUSE;
				if (p == fm->dv) {
					fm->dv = NULL;
					fm->dvsize = 0;
				}
				if (tsize > fm->trim_check)
					alloc_trim(fm, 0);
				return NULL;
			} else if (next == fm->dv) {
				size_t dsize = fm->dvsize += psize;
				fm->dv = p;
				set_free(p, dsize);
				return NULL;
			} else {
				size_t nsize = chunksize(next);
				psize += nsize;
				unlink_chunk(fm, next, nsize);
				set_free(p, psize);
				if (p == fm->dv) {
					fm->dvsize = psize;
					return NULL;
				}
			}
		} else {
			set_free_before(p, psize, next);
		}

		if (is_small(psize)) {
			insert_small(fm, p, psize);
		} else {
			TreeChunk *tp = (TreeChunk *)p;
			insert_large(fm, tp, psize);
			if (--fm->release_checks == 0)
				release_unused_segments(fm);
		}
	}
	return NULL;
}

static LJ_NOINLINE void *lj_alloc_realloc(void *msp, void *ptr, size_t nsize) {
	if (nsize >= MAX_REQUEST) {
		return NULL;
	} else {
		AllocState *m = (AllocState *)msp;
		Chunk *oldp = mem2chunk(ptr);
		size_t oldsize = chunksize(oldp);
		Chunk *next = chunk_at(oldp, oldsize);
		Chunk *newp = NULL;
		size_t nb = request2size(nsize);

		// Try to either shrink or extend into top. Else malloc-copy-free
		if (is_direct(oldp)) {
			newp = direct_resize(oldp, nb); // this may return NULL.
		} else if (oldsize >= nb) {         // already big enough
			size_t rsize = oldsize - nb;
			newp = oldp;
			if (rsize >= MIN_CHUNK_SIZE) {
				Chunk *rem = chunk_at(newp, nb);
				set_inuse(newp, nb);
				set_inuse(rem, rsize);
				lj_alloc_free(m, chunk2mem(rem));
			}
		} else if (next == m->top && oldsize + m->topsize > nb) {
			// Expand into top
			size_t newsize = oldsize + m->topsize;
			size_t newtopsize = newsize - nb;
			Chunk *newtop = chunk_at(oldp, nb);
			set_inuse(oldp, nb);
			newtop->head = newtopsize | PINUSE;
			m->top = newtop;
			m->topsize = newtopsize;
			newp = oldp;
		}

		if (newp != NULL) {
			return chunk2mem(newp);
		} else {
			void *newmem = lj_alloc_malloc(m, nsize);
			if (newmem != NULL) {
				size_t oc = oldsize - overhead_for(oldp);
				memcpy(newmem, ptr, oc < nsize ? oc : nsize);
				lj_alloc_free(m, ptr);
			}
			return newmem;
		}
	}
}

void *lj_alloc_f(void *msp, void *ptr, size_t osize, size_t nsize) {
	(void)osize;
	if (nsize == 0) {
		return lj_alloc_free(msp, ptr);
	} else if (ptr == NULL) {
		return lj_alloc_malloc(msp, nsize);
	} else {
		return lj_alloc_realloc(msp, ptr, nsize);
	}
}

#endif
