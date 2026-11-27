// -*- mode: quint; -*-
// Layer (a): the reference types the person's code uses, atom, future and
// promise, with the semantics of clojure.lang.Atom, future-call and promise
// that bb inherits from Clojure.
//
// swap! is a compare-and-set loop: read, compute (f), validate, CAS; on a
// lost race it reads again, so f can run more often than the atom changes.
// The validator runs before the CAS and a rejected value throws
// IllegalStateException without changing the atom. Watches run on the
// swapping thread after its CAS, so two threads' watch calls can arrive in
// either order.
module atoms {
  const Threads: Set[str]
  const Swaps: int  // swap! calls per thread
  const Max: int    // the validator: (<= % Max)

  type Pc = Idle | Start | Read(int) | Computed({ old: int, nu: int }) | Notify({ old: int, nu: int })

  var value: int
  var pc: str -> Pc
  var finished: str -> int   // swap! calls returned or thrown, per thread
  var fCalls: int
  var changes: int           // successful CAS
  var rejected: int          // validator said no
  var watchLog: List[{ old: int, nu: int }]

  action init = all {
    value' = 0, pc' = Threads.mapBy(_ => Idle), finished' = Threads.mapBy(_ => 0),
    fCalls' = 0, changes' = 0, rejected' = 0, watchLog' = [],
  }
  action keepCounts = all { fCalls' = fCalls, changes' = changes, rejected' = rejected, watchLog' = watchLog }

  action call(t: str): bool = all { pc.get(t) == Idle, finished.get(t) < Swaps,
    pc' = pc.set(t, Start), value' = value, finished' = finished, keepCounts }
  action read(t: str): bool = all { pc.get(t) == Start,
    pc' = pc.set(t, Read(value)), value' = value, finished' = finished, keepCounts }
  // f is inc; the validator rejects anything over Max.
  action compute(t: str): bool = all {
    match pc.get(t) { | Read(_) => true | _ => false },
    val old = match pc.get(t) { | Read(v) => v | _ => 0 }
    all {
      fCalls' = fCalls + 1, value' = value, changes' = changes, watchLog' = watchLog,
      if (old + 1 > Max) all { pc' = pc.set(t, Idle), finished' = finished.setBy(t, n => n + 1), rejected' = rejected + 1 }
      else all { pc' = pc.set(t, Computed({ old: old, nu: old + 1 })), finished' = finished, rejected' = rejected },
    },
  }
  action cas(t: str): bool = all {
    match pc.get(t) { | Computed(_) => true | _ => false },
    val c = match pc.get(t) { | Computed(x) => x | _ => { old: 0, nu: 0 } }
    all {
      finished' = finished, fCalls' = fCalls, rejected' = rejected, watchLog' = watchLog,
      if (value == c.old) all { value' = c.nu, changes' = changes + 1, pc' = pc.set(t, Notify(c)) }
      else all { value' = value, changes' = changes, pc' = pc.set(t, Start) },  // lost the race: read again
    },
  }
  action notify(t: str): bool = all {
    match pc.get(t) { | Notify(_) => true | _ => false },
    val c = match pc.get(t) { | Notify(x) => x | _ => { old: 0, nu: 0 } }
    all { watchLog' = watchLog.append(c), pc' = pc.set(t, Idle), finished' = finished.setBy(t, n => n + 1),
          value' = value, fCalls' = fCalls, changes' = changes, rejected' = rejected },
  }
  action ended = all { Threads.forall(t => pc.get(t) == Idle and finished.get(t) == Swaps),
    value' = value, pc' = pc, finished' = finished, keepCounts }

  action step = any { ended, nondet t = Threads.oneOf() any { call(t), read(t), compute(t), cas(t), notify(t) } }
  val vars = (value, pc, finished, fCalls, changes, rejected, watchLog)

  pure def isNotify(p: Pc): bool = match p { | Notify(_) => true | _ => false }

  // Rules

  // No update is lost: every successful CAS is one increment.
  val noLostUpdate = value == changes
  // The atom never holds a value its validator rejects.
  val validatorHolds = value <= Max
  // Each change reaches the watches exactly once (some may still be on their way).
  val watchedOnce = watchLog.length() + Threads.filter(t => isNotify(pc.get(t))).size() == changes
  // f runs at least once per change or rejection, and more under contention.
  val fRunsEnough = fCalls >= changes + rejected
  // When all threads are done, every call either changed the atom or was rejected.
  val allAccounted = Threads.forall(t => pc.get(t) == Idle and finished.get(t) == Swaps)
    implies changes + rejected == Threads.size() * Swaps
}

// future and promise. A future runs its body on another thread with the
// binding frame it was created under (binding-conveyor-fn); deref blocks
// until it ends, rethrows its exception wrapped in ExecutionException, and
// throws CancellationException after future-cancel. A promise is delivered
// at most once; a second deliver changes nothing and returns nil.
module futures {
  type F = Pending | Running | Done(int) | Failed | Cancelled

  var binding: int        // the creating thread's binding of *x*
  var conveyed: int       // the frame the future captured
  var fut: F
  var created: bool
  var promised: int       // -1 until delivered
  var delivers: int       // deliver calls made
  var derefGot: str       // what the last deref of the future returned or threw

  action init = all { binding' = 0, conveyed' = 0, fut' = Pending, created' = false, promised' = -1, delivers' = 0, derefGot' = "" }

  action create = all { not(created), created' = true, conveyed' = binding, fut' = Pending,
    binding' = binding, promised' = promised, delivers' = delivers, derefGot' = derefGot }
  // The creating thread moves on: (binding [*x* v] ...) after (future ...).
  action rebind(v: int): bool = all { binding' = v,
    conveyed' = conveyed, fut' = fut, created' = created, promised' = promised, delivers' = delivers, derefGot' = derefGot }
  action start = all { created, fut == Pending, fut' = Running,
    binding' = binding, conveyed' = conveyed, created' = created, promised' = promised, delivers' = delivers, derefGot' = derefGot }
  // The body returns *x* as it sees it, or throws.
  action finish(ok: bool): bool = all { fut == Running, fut' = if (ok) Done(conveyed) else Failed,
    binding' = binding, conveyed' = conveyed, created' = created, promised' = promised, delivers' = delivers, derefGot' = derefGot }
  action cancel = all { created, (fut == Pending or fut == Running), fut' = Cancelled,
    binding' = binding, conveyed' = conveyed, created' = created, promised' = promised, delivers' = delivers, derefGot' = derefGot }
  pure def terminal(f: F): bool = match f { | Pending => false | Running => false | _ => true }
  // deref blocks: it can only happen once the future has ended.
  action derefFuture = all { created, terminal(fut),
    derefGot' = match fut { | Done(v) => if (v == 0) "0" else if (v == 1) "1" else "2" | Failed => "ExecutionException" | _ => "CancellationException" },
    binding' = binding, conveyed' = conveyed, fut' = fut, created' = created, promised' = promised, delivers' = delivers }
  action deliver(v: int): bool = all { delivers < 2, delivers' = delivers + 1, promised' = if (promised < 0) v else promised,
    binding' = binding, conveyed' = conveyed, fut' = fut, created' = created, derefGot' = derefGot }

  action step = any { create, start, finish(true), finish(false), cancel, derefFuture,
                      nondet v = Set(1, 2).oneOf() any { rebind(v), deliver(v) } }
  val vars = (binding, conveyed, fut, created, promised, delivers, derefGot)

  // Rules

  // The future sees the binding frame of its creation, not the creator's later one.
  val futureSeesConveyed = match fut { | Done(v) => v == conveyed | _ => true }
  // A delivered promise keeps its first value.
  temporal deliveredOnce = always(orKeep(promised >= 0 implies next(promised) == promised, vars))
  // A cancelled future stays cancelled; an ended one never runs again.
  temporal endedStays = always(orKeep(terminal(fut) implies next(fut) == fut, vars))
  // Given a fair scheduler, a created future ends, so deref returns.
  temporal derefReturns = (weakFair(start, vars) and weakFair(finish(true), vars)) implies
    always(created implies eventually(terminal(fut)))
}

module contention {
  import atoms(Threads = Set("t1", "t2"), Swaps = 2, Max = 3).*

  // Two threads race: the loser's f runs again, so f ran three times for two changes.
  run retryTest =
    init.then(call("t1")).then(call("t2")).then(read("t1")).then(read("t2"))
        .then(compute("t1")).then(compute("t2")).then(cas("t1")).then(cas("t2"))
        .then(read("t2")).then(compute("t2")).then(cas("t2"))
        .expect(fCalls == 3 and changes == 2 and value == 2)
  // The validator rejects the fourth increment and the atom keeps 3.
  run validatorTest =
    init.then(call("t1")).then(read("t1")).then(compute("t1")).then(cas("t1")).then(notify("t1"))
        .then(call("t1")).then(read("t1")).then(compute("t1")).then(cas("t1")).then(notify("t1"))
        .then(call("t2")).then(read("t2")).then(compute("t2")).then(cas("t2")).then(notify("t2"))
        .then(call("t2")).then(read("t2")).then(compute("t2"))
        .expect(rejected == 1 and value == 3)
  // Watch calls of two threads can arrive out of order.
  run watchOrderTest =
    init.then(call("t1")).then(read("t1")).then(compute("t1")).then(cas("t1"))
        .then(call("t2")).then(read("t2")).then(compute("t2")).then(cas("t2"))
        .then(notify("t2")).then(notify("t1"))
        .expect(watchLog == [{ old: 1, nu: 2 }, { old: 0, nu: 1 }])
}

module conveyance {
  import futures.*

  // (binding [*x* 0] (let [f (future *x*)] (binding [*x* 2] @f))) is 0.
  run conveyTest = init.then(create).then(rebind(2)).then(start).then(finish(true)).then(derefFuture)
                       .expect(derefGot == "0")
  run cancelTest = init.then(create).then(cancel).then(derefFuture).expect(derefGot == "CancellationException")
  run failTest = init.then(create).then(start).then(finish(false)).then(derefFuture).expect(derefGot == "ExecutionException")
  run deliverTwiceTest = init.then(deliver(1)).then(deliver(2)).expect(promised == 1)
}
