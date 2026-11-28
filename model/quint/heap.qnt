// -*- mode: quint; -*-
// Two pieces of heap.zig and one of lib_flat.zig (docs/design.html, step 17).
//
// budget: what the collector's budget counts. allocated grows when a hole
// is retired, by top - holeStart, and a collection runs once it reaches
// Budget. Booting from the image seals the heap at its frontier; before
// the fix holeStart kept its old value there (0), so the first retire
// counted the whole address and every script collected once at its first
// block. With Fixed the seal moves holeStart to top too. In arena mode
// (FBB_ARENA) the heap past the seal is one hole to its end: no retire, no
// collection and no side bits, until it runs out.
//
// flat: lib_flat's writer copies a value's objects through a work list,
// each object once, and fills each slot with the copy's offset. Read back,
// the copy has the original's shape, sharing included: one copy per
// object reached, and each slot points at the copy of what it pointed at.
module budget {
  const Fixed: bool
  const Arena: bool
  // Address units: the image ends at Base, holes are Hole long, the heap
  // ends at End; a collection is due after Budget units.
  const Base: int
  const Hole: int
  const End: int
  const Budget: int
  // Where holeStart may be when the image has mapped.
  const Stale: Set[int]

  var booted: bool
  var top: int
  var limit: int
  var holeStart: int
  var allocated: int
  // Ghosts: units handed out since the last collection or the seal, in
  // all, objects allocated and the side bits set for them.
  var handed: int
  var total: int
  var collections: int
  var objects: int
  var bits: int
  var arena: bool

  action init = all {
    booted' = false, top' = Base, limit' = Base,
    // What the image mapping leaves: holeStart as the raw binary's
    // boot left it, or 0.
    nondet hs = Stale.oneOf()
    holeStart' = hs,
    allocated' = 0, handed' = 0, total' = 0, collections' = 0, objects' = 0, bits' = 0, arena' = false,
  }

  action seal = all {
    not(booted),
    booted' = true,
    holeStart' = if (Fixed) top else holeStart,
    limit' = if (Arena) End else top,
    arena' = Arena,
    allocated' = 0, handed' = 0,
    top' = top, total' = total, collections' = collections, objects' = objects, bits' = bits,
  }

  // bytes(n): a bump in the hole, with two side bits unless an arena.
  action bump(n: int): bool = all {
    booted, top + n <= limit,
    top' = top + n, handed' = handed + n, total' = total + n, objects' = objects + 1,
    bits' = if (arena) bits else bits + 2,
    limit' = limit, holeStart' = holeStart, allocated' = allocated, collections' = collections,
    booted' = booted, arena' = arena,
  }

  // slowBytes: retire the hole, collect when due, take the next hole.
  // The model's collection frees nothing: what it checks is when one runs.
  action nextHole = all {
    booted, not(arena), top + Hole <= End,
    val counted = allocated + (top - holeStart)
    val due = counted >= Budget
    all {
      allocated' = if (due) 0 else counted,
      handed' = if (due) 0 else handed,
      collections' = if (due) collections + 1 else collections,
      holeStart' = top,
      limit' = top + Hole,
    },
    top' = top, total' = total, objects' = objects, bits' = bits, booted' = booted, arena' = arena,
  }

  action stutter = all {
    booted, top' = top, limit' = limit, holeStart' = holeStart, allocated' = allocated, handed' = handed,
    total' = total, collections' = collections, objects' = objects, bits' = bits, booted' = booted, arena' = arena,
  }

  action step = any { seal, bump(1), bump(2), nextHole, stutter }

  // Rules

  // The budget counts only units really handed out since it was reset.
  val budgetHonest = allocated <= handed
  // A collection runs only after a budget's worth of allocation.
  val noEarlyCollection = collections * Budget <= total
  val arenaNeverCollects = arena implies collections == 0
  val arenaSetsNoBits = arena implies bits == 0
  val bitsPerObject = not(arena) implies bits == 2 * objects
  val withinHeap = top <= limit and limit <= End
}

module small {
  import budget(Fixed = true, Arena = false, Base = 4, Hole = 3, End = 16, Budget = 5, Stale = Set(0, 4)).*

  // Fixed, the same moves count only what bump handed out.
  run sealCountsFromTopTest =
    init.then(seal).then(nextHole).then(bump(1)).then(bump(1)).then(nextHole)
      .expect(collections == 0 and allocated == 2 and budgetHonest)
}

module arenaMode {
  import budget(Fixed = true, Arena = true, Base = 4, Hole = 3, End = 16, Budget = 5, Stale = Set(0, 4)).*

  // Past a budget's worth of allocation, an arena has still not collected,
  // set no bits and needs no next hole.
  run fillsWithoutCollectingTest =
    init.then(seal).then(6.reps(_ => bump(2)))
      .expect(total == 12 and collections == 0 and bits == 0 and top == 16 and limit == End)
}

// The heap before the fix: a mapped image leaves holeStart at 0, so the
// first retire counts Base units that were never allocated, and collects.
module unfixed {
  import budget(Fixed = false, Arena = false, Base = 4, Hole = 3, End = 16, Budget = 5, Stale = Set(0)).*

  run staleStartCollectsTest =
    init.then(seal).then(nextHole).then(bump(1)).then(bump(1)).then(nextHole)
      .expect(collections == 1 and total == 2 and not(noEarlyCollection))
}

module flat {
  // A value's objects and their slots: object i's slots point at the
  // objects listed, as a vector's nodes or a map's entries do. Object 0 is
  // the root; 3 is shared by 1 and 2 (structural sharing), 4 by 3 twice.
  pure val Slots: int -> List[int] = Map(0 -> [1, 2], 1 -> [3], 2 -> [3, 4], 3 -> [4, 4], 4 -> [])
  pure val Objects = Slots.keys()

  // copied: object -> its offset; out: offset -> slots, -1 until filled;
  // work: (offset, slot, object) still to fill.
  var copied: int -> int
  var out: int -> List[int]
  var work: Set[(int, int, int)]

  pure def blank(n: int): List[int] = range(0, n).foldl([], (l, _) => l.append(-1))

  action init = all {
    copied' = Map(0 -> 0),
    out' = Map(0 -> blank(Slots.get(0).length())),
    work' = range(0, Slots.get(0).length()).foldl(Set(), (s, i) => s.union(Set((0, i, Slots.get(0)[i])))),
  }

  // Fill one pending slot, in any order the work list might pop them.
  action fill = {
    nondet w = work.oneOf()
    val at = w._1
    val i = w._2
    val o = w._3
    if (copied.keys().contains(o)) all {
      out' = out.set(at, out.get(at).replaceAt(i, copied.get(o))),
      copied' = copied,
      work' = work.exclude(Set(w)),
    } else {
      val off = copied.keys().size()
      val n = Slots.get(o).length()
      all {
        copied' = copied.put(o, off),
        out' = out.put(off, blank(n)).set(at, out.get(at).replaceAt(i, off)),
        work' = work.exclude(Set(w)).union(range(0, n).foldl(Set(), (s, j) => s.union(Set((off, j, Slots.get(o)[j]))))),
      }
    }
  }

  val done = work == Set()
  action step = if (done) all { copied' = copied, out' = out, work' = work } else all { work != Set(), fill }

  // Rules

  // Each object is copied at most once: offsets are distinct.
  val copiedOnce = copied.keys().forall(a => copied.keys().forall(b => a != b implies copied.get(a) != copied.get(b)))
  // Done, every object reached is copied, and the copy has the same shape.
  val sameShape = done implies (copied.keys() == Objects and copied.keys().forall(o =>
    val s = Slots.get(o)
    s.indices().forall(i => out.get(copied.get(o))[i] == copied.get(s[i]))))
  val outMatchesCopied = out.keys().size() == copied.keys().size()

  run copiesSharedOnceTest = init.then(12.reps(_ => step)).expect(done and sameShape and out.keys().size() == 5)
}
