// -*- mode: quint; -*-
// Layer (c): the effect interface. Everything the runtime does to the world
// goes through these operations, the ones the person's code uses most
// (usage/usage.edn): files (spit, slurp, babashka.fs exists?, create-dirs,
// delete), streams (with-open over a writer, *out* with its buffer and
// flush), and processes (babashka.process process, deref/wait, shell, which
// throws on a non-zero exit unless :continue). It is the contract of the
// runtime's syscall layer, and bounded in the TIGER_STYLE sense: at most
// Handles open streams and Procs live processes, and running out is an
// error, never a silent wait.
module effects {
  const Handles: int
  const Procs: int
  pure val Paths = Set("a", "d/b")
  pure val Data = Set(1, 2)  // two values, so order shows; files and writers use one

  type Node = File(int) | Dir
  type Proc = Running(int) | Exited(int)  // the exit code it will have, or has
  type Err = NoErr | FileNotFound | NotEmpty | TooManyOpen | TooManyProcs | NonZeroExit | WriteClosed

  var fs: str -> Node
  var open: Set[int]            // writer handles open, by id
  var everOpened: int
  var written: int -> List[int] // what each handle has written (flushed on close)
  var procs: int -> Proc
  var outBuf: List[int]         // *out*, not yet flushed
  var outSeen: List[int]        // what the terminal has received
  var err: Err
  var exited: bool

  pure def parent(p: str): str = if (p == "d/b") "d" else ""
  pure def isDir(f: str -> Node, p: str): bool = f.keys().contains(p) and f.get(p) == Dir

  action init = all {
    fs' = Map(), open' = Set(), everOpened' = 0, written' = Map(), procs' = Map(),
    outBuf' = [], outSeen' = [], err' = NoErr, exited' = false,
  }
  action same = all { fs' = fs, open' = open, everOpened' = everOpened, written' = written, procs' = procs,
                      outBuf' = outBuf, outSeen' = outSeen, exited' = exited }

  // (spit p x): replace the file; its folder must exist.
  action spit(p: str, x: int): bool = all { not(exited),
    if (parent(p) == "" or isDir(fs, parent(p)))
      all { fs' = fs.put(p, File(x)), err' = NoErr, open' = open, everOpened' = everOpened, written' = written,
            procs' = procs, outBuf' = outBuf, outSeen' = outSeen, exited' = exited }
    else all { err' = FileNotFound, same },
  }
  action slurp(p: str): bool = all { not(exited),
    err' = if (fs.keys().contains(p) and fs.get(p) != Dir) NoErr else FileNotFound, same }
  // (fs/create-dirs "d"): idempotent.
  action createDirs = all { not(exited),
    fs' = fs.put("d", Dir), err' = NoErr, open' = open, everOpened' = everOpened, written' = written,
    procs' = procs, outBuf' = outBuf, outSeen' = outSeen, exited' = exited }
  // (fs/delete p): a folder must be empty.
  action delete(p: str): bool = all { not(exited), fs.keys().contains(p),
    if (fs.get(p) == Dir and fs.keys().exists(q => parent(q) == p))
      all { err' = NotEmpty, same }
    else all { fs' = fs.keys().exclude(Set(p)).mapBy(q => fs.get(q)), err' = NoErr, open' = open,
               everOpened' = everOpened, written' = written, procs' = procs, outBuf' = outBuf, outSeen' = outSeen, exited' = exited },
  }
  // (with-open [w (io/writer ...)] ...): open, write, then close on every path.
  action openWriter = all { not(exited), everOpened < 2,
    if (open.size() >= Handles) all { err' = TooManyOpen, same }
    else all { open' = open.union(Set(everOpened)), written' = written.put(everOpened, []), everOpened' = everOpened + 1,
               err' = NoErr, fs' = fs, procs' = procs, outBuf' = outBuf, outSeen' = outSeen, exited' = exited },
  }
  action write(h: int, x: int): bool = all { not(exited), written.keys().contains(h), written.get(h).length() < 1,
    if (open.contains(h)) all { written' = written.setBy(h, l => l.append(x)), err' = NoErr,
                                fs' = fs, open' = open, everOpened' = everOpened, procs' = procs, outBuf' = outBuf, outSeen' = outSeen, exited' = exited }
    else all { err' = WriteClosed, same },
  }
  // with-open's finally: runs whether the body returned or threw.
  action close(h: int): bool = all { open.contains(h), open' = open.exclude(Set(h)), err' = err,
    fs' = fs, everOpened' = everOpened, written' = written, procs' = procs, outBuf' = outBuf, outSeen' = outSeen, exited' = exited }
  // println: into *out*'s buffer; flush hands it to the terminal.
  action print(x: int): bool = all { not(exited), outBuf.length() + outSeen.length() < 3, outBuf' = outBuf.append(x), err' = NoErr,
    fs' = fs, open' = open, everOpened' = everOpened, written' = written, procs' = procs, outSeen' = outSeen, exited' = exited }
  action flush = all { outBuf' = [], outSeen' = outSeen.concat(outBuf), err' = err,
    fs' = fs, open' = open, everOpened' = everOpened, written' = written, procs' = procs, exited' = exited }
  // (p/process ...) and (p/shell ...): start; it will exit with code c.
  action start(c: int): bool = all { not(exited), procs.keys().size() < 2,
    if (procs.keys().filter(i => match procs.get(i) { | Running(_) => true | _ => false }).size() >= Procs)
      all { err' = TooManyProcs, same }
    else all { procs' = procs.put(procs.keys().size(), Running(c)), err' = NoErr,
               fs' = fs, open' = open, everOpened' = everOpened, written' = written, outBuf' = outBuf, outSeen' = outSeen, exited' = exited },
  }
  action finish(i: int): bool = all { procs.keys().contains(i),
    match procs.get(i) { | Running(_) => true | _ => false },
    procs' = procs.setBy(i, p => match p { | Running(c) => Exited(c) | Exited(c) => Exited(c) }), err' = err,
    fs' = fs, open' = open, everOpened' = everOpened, written' = written, outBuf' = outBuf, outSeen' = outSeen, exited' = exited }
  // shell's wait: blocks until the process exits, then throws on non-zero unless :continue.
  action waitShell(i: int, cont: bool): bool = all { not(exited), procs.keys().contains(i),
    match procs.get(i) { | Exited(_) => true | _ => false },
    err' = match procs.get(i) { | Exited(c) => if (c != 0 and not(cont)) NonZeroExit else NoErr | _ => NoErr }, same }
  // The script ends (normally or by System/exit): open writers close and *out* is flushed.
  action exit = all { not(exited), exited' = true, open' = Set(), outBuf' = [], outSeen' = outSeen.concat(outBuf), err' = err,
    fs' = fs, everOpened' = everOpened, written' = written, procs' = procs }
  action ended = all { exited, err' = err, same }

  action step = any {
    nondet p = Paths.oneOf()
    nondet x = Data.oneOf()
    nondet h = 0.to(1).oneOf()
    nondet c = Set(0, 1).oneOf()
    nondet cont = Set(true, false).oneOf()
    any { spit(p, 1), slurp(p), delete(p), write(h, 1), close(h), print(x), start(c), finish(h), waitShell(h, cont) },
    createDirs, openWriter, flush, exit, ended,
  }
  val vars = (fs, open, everOpened, written, procs, outBuf, outSeen, err, exited)

  // Rules

  // Never more open writers or live processes than the bounds.
  val withinBounds = open.size() <= Handles and
    procs.keys().filter(i => match procs.get(i) { | Running(_) => true | _ => false }).size() <= Procs
  // A file's folder exists: spit never creates folders behind the caller's back.
  val foldersExist = fs.keys().forall(p => parent(p) == "" or isDir(fs, parent(p)))
  // Once the script has exited, nothing stays open and all output reached the terminal.
  val exitFlushes = exited implies (open.size() == 0 and outBuf.length() == 0)
  // Output reaches the terminal in the order it was printed: the terminal only ever gains a suffix.
  temporal outInOrder = always(orKeep(
    outSeen.indices().forall(i => next(outSeen)[i] == outSeen[i]), vars))
  // A closed writer takes no more data.
  temporal closedStaysClosed = always(orKeep(
    written.keys().forall(h => not(open.contains(h)) implies next(written).get(h) == written.get(h)), vars))
}

module small {
  import effects(Handles = 1, Procs = 1).*

  run spitNeedsFolderTest = init.then(spit("d/b", 1)).expect(err == FileNotFound)
  run spitAfterDirsTest = init.then(createDirs).then(spit("d/b", 1)).then(slurp("d/b")).expect(err == NoErr)
  run deleteNonEmptyTest = init.then(createDirs).then(spit("d/b", 1)).then(delete("d")).expect(err == NotEmpty)
  run shellThrowsTest = init.then(start(1)).then(finish(0)).then(waitShell(0, false)).expect(err == NonZeroExit)
  run shellContinueTest = init.then(start(1)).then(finish(0)).then(waitShell(0, true)).expect(err == NoErr)
  run handleBoundTest = init.then(openWriter).then(openWriter).expect(err == TooManyOpen)
  run exitFlushesTest = init.then(print(1)).then(print(2)).then(exit).expect(outSeen == [1, 2])
}
