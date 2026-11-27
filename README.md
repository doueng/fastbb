# fastbb

A replacement for Babashka that starts in a few milliseconds and idles in a
few MB, for this M1 under Asahi Linux. Stage 1 of 6: the formal model of bb,
the differential harness against real bb, the benchmarks and their budgets,
and the design. No runtime yet. The design gate chose a Zig interpreter
(docs/design.html, step 15), which stage 2 builds.

## Layout

    docs/design.html        the design: baseline, survey, targets, language, roadmap
    docs/style.md           TIGER_STYLE adapted to the runtime and the harness
    model/quint/            the Quint models and checks.edn (state counts)
      eval.qnt              layer (a): CEK machine for SCI's core
      unwind.qnt            layer (a): binding stack and exception unwinding
      lazy.qnt              layer (a): lazy seq realisation, chunked and not
      refs.qnt              layer (a): atoms, futures, promises
      vars.qnt              layer (a): namespaces, vars, macros
      effects.qnt           layer (c): fs, streams, *out*, processes
      generated.qnt         bb model: one test per generated program, bb's answer
      samples.qnt           bb model: TLC over a few of those runs
    corpus/                 programs and bb's golden outcomes
      core.edn              hand-written, one semantic point each
      mined.edn             from SCI's and bb's test suites (bb mine)
      generated.edn         built-in calls at a fixed seed (bb gen)
      model.edn             core-subset programs the model also runs (bb model)
      real.edn              the person's own namespaces, called unchanged
      golden.edn            bb's outcome for each (bb golden)
      gates.edn             minimum compatible share per layer and runtime
      divergences.edn       where bb differs from JVM Clojure; the runtime follows bb
    usage/usage.edn         built-ins the person's code uses, counted (bb usage)
    bench/                  workloads, runtimes, budgets, bb's baseline, peakrss.c, hw/hw.c
    src/fastbb/             the harness (bb): diff, compat, bench, usage, corpus, model
    test/fastbb/gens/       generators only (test.check)
    test/fastbb/props/      properties only

## Commands

    ./check.sh              every gate: bb verify, model vs bb, bb diff, bb bench check
    FAST=1 ./check.sh       without TLC and benchmarks
    bb verify [--quick]     Quint: typecheck, tests, seeded run, TLC with state counts
    bb diff [bb|fastbb]     a runtime against the golden outcomes, per layer
    bb golden               re-record bb's outcomes (after bb changes)
    bb model [N]            regenerate the model programs and generated.qnt
    bb gen [N]              regenerate corpus/generated.edn
    bb mine                 re-mine the SCI and bb suites
    bb usage                rescan the person's code for built-in use
    bb pbt [RUNTIME] [N]    test.check: generated built-in calls against bb
    bb bench baseline       re-measure bb into bench/baseline-bb.edn
    bb bench check          every built runtime against bench/budgets.edn

A runtime joins by adding it to bench/runtimes.edn; the harness skips one
whose binary does not exist. The new runtime's binary is build/fbb.
