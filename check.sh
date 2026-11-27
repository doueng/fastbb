#!/usr/bin/env bash
# fastbb's checks. Each step is a gate of the roadmap in docs/design.html:
#   1. the Quint models (typecheck, tests, a seeded run, TLC with state counts)
#   2. the core model computes bb's answer for every generated program
#   3. the differential harness: bb against its golden outcomes, then every
#      built runtime against them, held to corpus/gates.edn
#   4. the benchmark budgets of bench/budgets.edn
# FAST=1 skips TLC and the benchmarks.
set -euo pipefail
cd "$(dirname "$0")"

mkdir -p bench/bin
if [ ! bench/bin/peakrss -nt bench/peakrss.c ]; then
  gcc -O2 -Wall -Wextra -Werror -o bench/bin/peakrss bench/peakrss.c
fi

echo '== quint models'
if [ "${FAST:-}" = 1 ]; then bb verify --quick; else bb verify; fi

echo '== model agrees with bb'
quint test --main generated --max-samples 1 model/quint/generated.qnt | grep -E 'passing|failed'

echo '== differential harness'
bb diff bb
if [ -x build/fbb ]; then
  bb diff fastbb | tee /tmp/fastbb-diff.txt
  # The collector under pressure: a 256 KB budget collects thousands of
  # times a run, so a root it misses shows as a case that fails only here.
  if [ "${FAST:-}" != 1 ]; then
    FBB_GC_BUDGET_KB=256 bb diff fastbb > /tmp/fastbb-diff-gc.txt
    if ! diff <(grep -E '^(diff|failing)' /tmp/fastbb-diff.txt) <(grep -E '^(diff|failing)' /tmp/fastbb-diff-gc.txt); then
      echo 'diff fastbb: results differ when the collector runs often'; exit 1
    fi
    echo 'gc stress: same results with FBB_GC_BUDGET_KB=256'
  fi
else
  echo 'diff fastbb: not built (stage 1)'
fi
# The harness must catch a runtime that is wrong on purpose (bench/mutant.clj).
if bb diff mutant > /tmp/fastbb-mutant.txt; then
  echo 'diff mutant: the harness passed a broken runtime'; exit 1
fi
grep -E '^diff mutant' /tmp/fastbb-mutant.txt | sed 's/^/caught: /'

if [ "${FAST:-}" != 1 ]; then
  echo '== benchmark budgets'
  bb bench check
fi
echo 'check.sh: all gates hold'
