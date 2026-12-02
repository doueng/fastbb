// -*- mode: quint; -*-
// Namespace images (runtime/ns_image.zig): runs map an image of a
// classpath's loaded namespaces when every input it recorded still holds,
// load the rest from source, and ask for a new image when they loaded one
// it lacks; a builder (one at a time: the lock) loads the asked-for
// namespaces, and a namespace whose loading does an effect, reads an input
// that has changed under an image before (volatile), or needs one left out,
// is left out with everything that needs it, a round each, until none is.
// The world changes between runs: a source file is edited, an environment
// variable takes another value.
module nsimage {
  // Namespaces 0..K-1; Deps(n) are loaded first. Reads(n): the inputs its
  // loading reads (its own source file among them). Effect: loading does an
  // effect. Inputs named f... are files, e... environment variables.
  const K: int
  const Deps: int -> Set[int]
  const Reads: int -> Set[str]
  const Effect: Set[int]
  const Files: Set[str]
  const Envs: Set[str]
  // World changes TLC may make, so the state space stays finite.
  const MaxChanges: int

  pure val All = 0.to(K - 1)
  pure val Inputs = Files.union(Envs)

  // N with every namespace it needs, K levels deep (Deps is a DAG).
  pure def close(s: Set[int]): Set[int] =
    0.to(K).fold(s, (acc, _) => acc.union(acc.map(n => Deps.get(n)).flatten()))
  pure def readsOf(s: Set[int]): Set[str] = s.map(n => Reads.get(n)).flatten()

  type Image = { has: bool, names: Set[int], excl: Set[int], rec: str -> int, vol: Set[str] }
  type Builder = { on: bool, req: Set[int], excl: Set[int], vol: Set[str], round: int }

  var vals: str -> int
  var changes: int
  var edits: int
  var image: Image
  var builder: Builder
  var builds: int
  // The last run: mapped the image, and what it loaded from source.
  var mapped: bool
  var fromSource: Set[int]

  pure val noImage: Image = { has: false, names: Set(), excl: Set(), rec: Map(), vol: Set() }
  pure val idleBuilder: Builder = { on: false, req: Set(), excl: Set(), vol: Set(), round: 0 }

  action init = all {
    vals' = Inputs.mapBy(_ => 0), changes' = 0, edits' = 0, image' = noImage,
    builder' = idleBuilder, builds' = 0, mapped' = false, fromSource' = Set(),
  }

  // A recorded input holds when the world still has the value it read.
  def holds(img: Image): bool = img.rec.keys().forall(i => img.rec.get(i) == vals.get(i))

  // A run that needs ROOTS. A stale image still gives its volatile set and
  // its names (the builder's order); an env input it saw change becomes
  // volatile. It asks when it loaded from source what the image lacks and
  // does not exclude, or anything when it mapped nothing; a builder already
  // running holds the lock, and the ask is dropped.
  action start(roots: Set[int]): bool = {
    val need = close(roots)
    val ok = image.has and holds(image)
    val src = if (ok) need.exclude(image.names) else need
    val changedEnvs = if (image.has) image.rec.keys().filter(i => Envs.contains(i) and image.rec.get(i) != vals.get(i)) else Set()
    val vol = image.vol.union(changedEnvs)
    val ask = if (ok) src.exclude(image.excl) != Set() else src != Set()
    all {
      not(builder.on) or not(ask),
      mapped' = ok, fromSource' = src,
      builder' = if (ask) ({ on: true, req: image.names.union(need), excl: if (ok) image.excl else Set(), vol: vol, round: 0 }) else builder,
      vals' = vals, changes' = changes, edits' = edits, image' = image, builds' = builds,
    }
  }

  // One builder round: load what is asked for less what is left out. A
  // namespace taints when it does an effect, reads a volatile input, or
  // needs a tainted or excluded one (its require fails).
  def taintedIn(b: Builder): Set[int] = {
    val load = close(b.req).exclude(b.excl)
    val direct = load.filter(n => Effect.contains(n) or Reads.get(n).intersect(b.vol) != Set())
    0.to(K).fold(direct, (t, _) => t.union(load.filter(n => Deps.get(n).intersect(t.union(b.excl)) != Set())))
  }

  action buildRound = all {
    builder.on,
    val t = taintedIn(builder)
    val load = close(builder.req).exclude(builder.excl).exclude(t)
    if (t != Set()) all {
      builder' = { ...builder, excl: builder.excl.union(t), round: builder.round + 1 },
      image' = image, builds' = builds,
    } else all {
      // Saved: what it loaded, the inputs it read as the world has them now.
      image' = { has: true, names: load, excl: builder.excl.union(close(builder.req).exclude(load)), rec: readsOf(load).mapBy(i => vals.get(i)), vol: builder.vol },
      builder' = idleBuilder, builds' = builds + 1,
    },
    // The last run is over: what it mapped is not this image's.
    vals' = vals, changes' = changes, edits' = edits, mapped' = false, fromSource' = fromSource,
  }

  action change(i: str): bool = all {
    changes < MaxChanges,
    vals' = vals.set(i, 1 - vals.get(i)), changes' = changes + 1,
    edits' = if (Files.contains(i)) edits + 1 else edits,
    image' = image, builder' = builder, builds' = builds, mapped' = false, fromSource' = fromSource,
  }

  action step = any {
    nondet roots = All.powerset().exclude(Set(Set())).oneOf()
    start(roots),
    buildRound,
    nondet i = Inputs.oneOf()
    change(i),
  }

  // Rules

  // No image holds a namespace whose loading does an effect, nor one that
  // reads an input already seen to change.
  val noEffectImaged = image.names.forall(n => not(Effect.contains(n)) and Reads.get(n).intersect(image.vol) == Set())
  // An image holds what each of its namespaces needs.
  val closedUnderDeps = close(image.names) == image.names
  // What it excludes, it excludes with everything that needs it.
  val exclusionClosed = image.names.forall(n => Deps.get(n).intersect(image.excl) == Set())
  // A run that mapped the image saw every input as the image recorded it:
  // what it did not load from source is what loading would have made. (It
  // holds until the world or the image next changes.)
  val mappedHolds = mapped implies holds(image)
  // Each round leaves out at least one more: at most K rounds.
  val roundsBounded = builder.round <= K
  // No thrash: builds come in epochs, each begun by a source edit or an
  // environment input becoming volatile (once each), and within one a build
  // follows a run asking for more or leaves out one more namespace. A stale
  // image's exclusions are dropped, since an edit may have removed the
  // effect, so an effect is found again once per epoch.
  val buildsBounded = builds <= (1 + edits + Envs.size()) * (K + 1)
}

// Like a daemon's namespaces: 0 reads HOME, 1 needs 0 and reads its file, 2 needs 1 and
// starts a thread as it loads, 3 needs 0 only.
module small {
  import nsimage(
    K = 4,
    Deps = Map(0 -> Set(), 1 -> Set(0), 2 -> Set(1), 3 -> Set(0)),
    Reads = Map(0 -> Set("f0", "eHome"), 1 -> Set("f1"), 2 -> Set("f2"), 3 -> Set("f3")),
    Effect = Set(2),
    Files = Set("f0", "f1", "f2", "f3"),
    Envs = Set("eHome"),
    MaxChanges = 2
  ).*

  run buildThenMapTest =
    init.then(start(Set(1, 3))).then(buildRound)
      .then(start(Set(1))).expect(mapped and fromSource == Set())
  run effectLeftOutTest =
    init.then(start(Set(2))).then(buildRound).then(buildRound)
      .then(start(Set(2))).expect(mapped and fromSource == Set(2) and image.excl.contains(2))
  run envChangeMakesVolatileTest =
    init.then(start(Set(0))).then(buildRound).then(change("eHome"))
      .then(start(Set(0))).expect(not(mapped) and builder.vol.contains("eHome"))
      .then(buildRound).then(buildRound).expect(image.excl.contains(0))
      .then(change("eHome")).then(start(Set(0))).expect(mapped and fromSource == Set(0))
}
