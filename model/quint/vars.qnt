// -*- mode: quint; -*-
// Layer (a): namespaces, vars and macros. A namespace maps symbols to var
// objects, its own (interned by def) or referred from another namespace. def
// on a name the namespace already owns keeps the same var and sets its root,
// so code compiled earlier sees the new value. Code holds the var, not its
// value; a macro, though, is expanded when the calling code is analysed, so a
// later defmacro does not change code already analysed. ns-unmap then def
// makes a new var: old code keeps calling the old one. Resolving an unmapped
// symbol throws. Referring a name the namespace already owns replaces the
// mapping in bb, silently (corpus core-refer-clash); JVM Clojure 1.12 keeps
// its own var and prints REJECTED. The model follows bb.
module vars {
  pure val Nss = Set("user", "lib")
  pure val Syms = Set("f", "m")
  pure val Vals = Set(1, 2)  // two values tell "saw the new root" from "kept the old"
  const Gens: int  // var objects per name: bounds unmap and re-def

  type VarKey = { ns: str, sym: str, gen: int }
  type VarObj = { root: int, macro: bool }  // root -1: unbound
  // A call analysed in some namespace: through a var, or expanded from a macro.
  type Code = Via(VarKey) | Expanded(int) | Unresolved

  var current: str
  var mappings: str -> (str -> VarKey)
  var objs: VarKey -> VarObj
  var gens: (str, str) -> int     // var objects made so far for ns/sym
  var code: List[Code]
  var err: str                    // the last action's exception, or ""

  action init = all {
    current' = "user", mappings' = Nss.mapBy(_ => Map()), objs' = Map(),
    gens' = tuples(Nss, Syms).mapBy(_ => 0), code' = [], err' = "",
  }

  def own(n: str, s: str): bool = mappings.get(n).keys().contains(s) and mappings.get(n).get(s).ns == n
  def mapped(n: str, s: str): bool = mappings.get(n).keys().contains(s)

  // def and defmacro in the current namespace.
  action define(s: str, v: int, isMacro: bool): bool = all {
    current == "user" or s == "f",  // lib only defines f, to keep the state space small
    current' = current, code' = code,
    if (mapped(current, s) and not(own(current, s)))
      all { err' = "already refers to", mappings' = mappings, objs' = objs, gens' = gens }
    else if (own(current, s))
      val k = mappings.get(current).get(s)
      all { objs' = objs.set(k, { root: v, macro: isMacro }), mappings' = mappings, gens' = gens, err' = "" }
    else all {
      gens.get((current, s)) < Gens,
      val k = { ns: current, sym: s, gen: gens.get((current, s)) }
      all {
        objs' = objs.put(k, { root: v, macro: isMacro }),
        mappings' = mappings.setBy(current, m => m.put(s, k)),
        gens' = gens.setBy((current, s), g => g + 1), err' = "",
      }
    },
  }
  action inNs(n: str): bool = all { current' = n, mappings' = mappings, objs' = objs, gens' = gens, code' = code, err' = "" }
  // (refer 'lib :only [s]) from the current namespace.
  action refer(from: str, s: str): bool = all {
    from == "lib", current == "user", own(from, s), current' = current, objs' = objs, gens' = gens, code' = code,
    mappings' = mappings.setBy(current, m => m.put(s, mappings.get(from).get(s))), err' = "",
  }
  action unmap(s: str): bool = all { current == "user", mapped(current, s),
    mappings' = mappings.setBy(current, m => m.keys().exclude(Set(s)).mapBy(k => m.get(k))),
    current' = current, objs' = objs, gens' = gens, code' = code, err' = "" }
  // Analyse a call (s) in the current namespace.
  action analyse(s: str): bool = all {
    code.length() < 2, current' = current, mappings' = mappings, objs' = objs, gens' = gens,
    if (not(mapped(current, s))) all { code' = code.append(Unresolved), err' = "Unable to resolve symbol" }
    else
      val k = mappings.get(current).get(s)
      val o = objs.get(k)
      all { code' = code.append(if (o.macro) Expanded(o.root) else Via(k)), err' = "" },
  }

  action step = any {
    nondet s = Syms.oneOf()
    nondet v = Vals.oneOf()
    nondet n = Nss.oneOf()
    // f is defined with defn, m with defmacro.
    any { define(s, v, s == "m"), inNs(n), refer(n, s), unmap(s), analyse(s) }
  }
  val vs = (current, mappings, objs, gens, code, err)

  // What running analysed code gives: the var's root now, or the expansion.
  def runs(c: Code): int = match c { | Via(k) => objs.get(k).root | Expanded(v) => v | Unresolved => -2 }

  // Rules

  // Every mapping names a var object that exists.
  val mappingsLive = Nss.forall(n => mappings.get(n).keys().forall(s => objs.keys().contains(mappings.get(n).get(s))))
  // A namespace's own mapping is a var of that namespace; a refer is another's.
  val ownIsHome = Nss.forall(n => mappings.get(n).keys().forall(s =>
    mappings.get(n).get(s).sym == s))
  // def on an owned name keeps the var object: code that holds it sees the new root.
  temporal defKeepsVar = always(orKeep(
    Nss.forall(n => Syms.forall(s => (own(n, s) and next(own(n, s)) and next(err) == "" and next(code) == code)
      implies next(mappings).get(n).get(s) == mappings.get(n).get(s))), vs))
  // Analysed code never changes: macro expansions are fixed when analysed.
  temporal codeFixed = always(orKeep(code.indices().forall(i => next(code)[i] == code[i]), vs))
}

module small {
  import vars(Gens = 2).*

  // (defn f [] 1) (defn g [] (f)) (defn f [] 2) (g) is 2: core-vars-fn-sees-redef.
  run redefSeenTest = init.then(define("f", 1, false)).then(analyse("f")).then(define("f", 2, false))
                          .expect(runs(code[0]) == 2)
  // A macro redefined after use: the old expansion stays.
  run macroFixedTest = init.then(define("m", 1, true)).then(analyse("m")).then(define("m", 2, true))
                           .expect(runs(code[0]) == 1)
  // ns-unmap then def: old code keeps the old var: core-vars-unmap-redef.
  run unmapNewVarTest = init.then(define("f", 1, false)).then(analyse("f")).then(unmap("f")).then(define("f", 2, false))
                            .expect(runs(code[0]) == 1)
  // Referring a name the namespace owns replaces it, without an error.
  run referClashTest = init.then(inNs("lib")).then(define("f", 1, false)).then(inNs("user"))
                           .then(define("f", 2, false)).then(refer("lib", "f"))
                           .expect(err == "" and mappings.get("user").get("f").ns == "lib")
}
