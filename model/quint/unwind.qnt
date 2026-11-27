// -*- mode: quint; -*-
// Layer (a): the dynamic binding stack and exception unwinding of one
// thread, as SCI does them: binding is push-thread-bindings with a finally
// that pops (clojure.core/binding), try pushes a handler, throw unwinds frame
// by frame running finally blocks, an exception in a finally replaces the one
// in flight, and set! changes the innermost binding of a var or throws.
// The program is not fixed: every action is a step some program could take,
// so the rules hold for all programs up to the depth bound.
module unwind {
  const Depth: int     // deepest frame stack
  const Tries: int     // try blocks entered per run
  pure val Vars = Set("x", "y")
  pure val Vals = Set(0, 1, 2)
  pure val roots = Map("x" -> 0, "y" -> 0)

  // The binding stack is its own structure, as in SCI (a thread's binding
  // frames) and in any runtime with fixed arrays; a Bind frame on the control
  // stack marks where unwinding must pop it. A try remembers how deep the
  // binding stack was when it was entered.
  type Binding = { v: str, value: int }
  type Frame =
    | Bind
    | Try({ id: int, catches: bool, fin: bool, depth: int })
    | Handler({ id: int, fin: bool, depth: int })
    | Fin({ id: int, pending: Mode })
  type Mode = Normal | Unwinding(int)  // the exception in flight, by id

  var stack: List[Frame]
  var binds: List[Binding]
  var mode: Mode
  var nextTry: int
  var finRuns: int -> int   // try id -> times its finally ran
  var lastSetFailed: str    // the var whose set! just threw IllegalStateException, or ""

  // deref: the innermost binding of v on this thread, else the root.
  pure def visible(bs: List[Binding], v: str): int =
    bs.foldl(roots.get(v), (cur, b) => if (b.v == v) b.value else cur)
  pure def view(bs: List[Binding]): str -> int = Vars.mapBy(v => visible(bs, v))
  pure def markers(st: List[Frame]): int = st.foldl(0, (n, f) => if (f == Bind) n + 1 else n)

  def top: Frame = stack[stack.length() - 1]
  def rest: List[Frame] = stack.slice(0, stack.length() - 1)
  def room: bool = stack.length() < Depth
  action keep = all { nextTry' = nextTry, finRuns' = finRuns, lastSetFailed' = "" }

  pure def isBind(f: Frame): bool = f == Bind
  pure def isFin(f: Frame): bool = match f { | Fin(_) => true | _ => false }
  pure def isTryOrHandler(f: Frame): bool = match f { | Try(_) => true | Handler(_) => true | _ => false }
  pure def finId(f: Frame): int = match f { | Fin(x) => x.id | _ => -1 }
  pure def finPending(f: Frame): Mode = match f { | Fin(x) => x.pending | _ => Normal }

  // The stack after a try body or handler returns: its finally is due, if any.
  pure def afterLeave(f: Frame, below: List[Frame]): List[Frame] = match f {
    | Try(t) => if (t.fin) below.append(Fin({ id: t.id, pending: Normal })) else below
    | Handler(h) => if (h.fin) below.append(Fin({ id: h.id, pending: Normal })) else below
    | _ => below
  }

  // One unwinding step: exception mode meets frame f on top of below.
  // Returns the new stack and mode, and the try whose finally it ended (-1).
  pure def unwindNext(f: Frame, below: List[Frame], m: Mode): { st: List[Frame], mode: Mode, ran: int } = match f {
    | Bind => { st: below, mode: m, ran: -1 }
    | Try(t) =>
      if (t.catches) { st: below.append(Handler({ id: t.id, fin: t.fin, depth: t.depth })), mode: Normal, ran: -1 }
      else if (t.fin) { st: below.append(Fin({ id: t.id, pending: m })), mode: Normal, ran: -1 }
      else { st: below, mode: m, ran: -1 }
    // An exception in a handler still runs the finally.
    | Handler(h) => { st: if (h.fin) below.append(Fin({ id: h.id, pending: m })) else below, mode: m, ran: -1 }
    // One in a finally ends that finally and replaces the pending exception.
    | Fin(x) => { st: below, mode: m, ran: x.id }
  }

  action init = all {
    stack' = [], binds' = [], mode' = Normal, nextTry' = 0, finRuns' = Map(), lastSetFailed' = "",
  }

  // (binding [v x] ...): push a frame.
  action bind(v: str, x: int): bool = all {
    mode == Normal, room, stack' = stack.append(Bind), binds' = binds.append({ v: v, value: x }), mode' = mode, keep,
  }
  def popBinds = binds.slice(0, binds.length() - 1)
  // The binding body returned: its finally pops the frame.
  action unbind = all { mode == Normal, stack.length() > 0, isBind(top), stack' = rest, binds' = popBinds, mode' = mode, keep }
  // (try ... (catch ...)? (finally ...)?)
  action enterTry(c: bool, f: bool): bool = all {
    mode == Normal, room, nextTry < Tries,
    stack' = stack.append(Try({ id: nextTry, catches: c, fin: f, depth: binds.length() })), binds' = binds,
    mode' = mode, nextTry' = nextTry + 1, lastSetFailed' = "",
    finRuns' = if (f) finRuns.put(nextTry, 0) else finRuns,  // only tries with a finally owe one
  }
  // The try body or its handler returned normally: run finally, if any.
  action leaveTry = all {
    mode == Normal, stack.length() > 0, isTryOrHandler(top),
    stack' = afterLeave(top, rest), binds' = binds, mode' = mode, keep,
  }
  // A finally block finished normally: it counts as run, and what was
  // pending (a return or an exception) goes on.
  action finishFinally = all {
    mode == Normal, stack.length() > 0, isFin(top),
    stack' = rest, binds' = binds, mode' = finPending(top), nextTry' = nextTry,
    finRuns' = finRuns.setBy(finId(top), n => n + 1), lastSetFailed' = "",
  }
  // (throw e) anywhere, including inside a finally block.
  action raise(e: int): bool = all { mode == Normal, stack' = stack, binds' = binds, mode' = Unwinding(e), keep }
  // One unwinding step.
  action unwindStep = all {
    stack.length() > 0, mode != Normal,
    val r = unwindNext(top, rest, mode)
    all {
      stack' = r.st, mode' = r.mode, nextTry' = nextTry, lastSetFailed' = "",
      binds' = if (isBind(top)) popBinds else binds,
      finRuns' = if (r.ran >= 0) finRuns.setBy(r.ran, n => n + 1) else finRuns,
    },
  }
  // (set! v x): change the innermost binding of v, or throw when v has none.
  pure def innermost(bs: List[Binding], v: str): int =
    bs.indices().fold(-1, (best, i) => if (bs[i].v == v) i else best)
  action setBang(v: str, x: int): bool = all {
    mode == Normal, stack' = stack, nextTry' = nextTry, finRuns' = finRuns,
    val i = innermost(binds, v)
    if (i < 0) all { binds' = binds, mode' = Unwinding(99), lastSetFailed' = v }
    else all { binds' = binds.replaceAt(i, { v: v, value: x }), mode' = mode, lastSetFailed' = "" },
  }

  action step = any {
    nondet v = Vars.oneOf()
    nondet x = Vals.oneOf()
    nondet c = Set(true, false).oneOf()
    nondet f = Set(true, false).oneOf()
    any { bind(v, x), setBang(v, x), enterTry(c, f) },
    unbind, leaveTry, finishFinally, raise(1), unwindStep,
  }

  val vars = (stack, binds, mode, nextTry, finRuns, lastSetFailed)

  // Rules

  // The binding stack has one entry per Bind marker: unwinding pops them in step.
  val bindsMatchMarkers = binds.length() == markers(stack)
  // A caught exception leaves the binding stack as deep as when its try was
  // entered: every binding made inside the try was popped on the way out.
  // (Values that set! changed stay changed, as in Clojure.)
  val catchRestoresBindings = stack.indices().forall(i => match stack[i] {
    | Handler(h) => markers(stack.slice(0, i)) == h.depth
    | Try(t) => markers(stack.slice(0, i)) == t.depth
    | _ => true
  })
  // A finally block runs at most once, whichever way its try ends.
  val finallyAtMostOnce = finRuns.keys().forall(t => finRuns.get(t) <= 1)
  // A try that is gone ran its finally exactly once, on every path out of it.
  pure def frameId(f: Frame): int = match f { | Try(t) => t.id | Handler(h) => h.id | Fin(x) => x.id | _ => -1 }
  val goneTriesRanFinally = finRuns.keys().forall(t =>
    stack.indices().exists(i => frameId(stack[i]) == t) or finRuns.get(t) == 1)
  // set! throws only when the var has no binding on this thread.
  val setNeedsBinding = lastSetFailed != "" implies (mode != Normal and innermost(binds, lastSetFailed) < 0)
  // With nothing on the stack, every var shows its root again.
  val emptyStackSeesRoots = stack.length() == 0 implies view(binds) == roots
  // While an exception is in flight the stack only shrinks.
  temporal unwindingOnlyPops = always(orKeep(
    (mode != Normal and next(mode) != Normal) implies next(stack).length() <= stack.length(), vars))
}

// unwind.small: two vars, frames four deep, two try blocks.
module small {
  import unwind(Depth = 4, Tries = 2).*

  // (try (binding [x 1] (throw e)) (catch e x)) sees the root again.
  run catchSeesRootTest =
    init.then(enterTry(true, true)).then(bind("x", 1)).then(raise(1))
        .then(unwindStep).then(unwindStep)
        .expect(visible(binds, "x") == 0 and mode == Normal)

  // An exception in a finally replaces the one in flight.
  run finallyThrowReplacesTest =
    init.then(enterTry(false, true)).then(raise(1)).then(unwindStep)
        .then(raise(2)).then(unwindStep)
        .expect(mode == Unwinding(2) and finRuns.get(0) == 1)

  // set! outside any binding throws.
  run setBangUnboundTest = init.then(setBang("x", 2)).expect(lastSetFailed == "x" and mode != Normal)
  // set! inside a binding changes only that binding; the root shows after it.
  run setBangBoundTest =
    init.then(bind("x", 1)).then(setBang("x", 2)).expect(visible(binds, "x") == 2)
        .then(unbind).expect(visible(binds, "x") == 0)
}
