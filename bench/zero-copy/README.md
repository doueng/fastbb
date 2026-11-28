# Zero-copy and collector measurements (docs/design.html, step 17)

Run pinned to a performance core, from the repo root:

    taskset -c 6 build/fbb bench/zero-copy/flat-read.clj          # parse against fastbb.flat/read
    taskset -c 6,7 build/fbb bench/zero-copy/handoff.clj build/fbb # child to parent: text pipe against /dev/shm
    FBB_STATS=1 taskset -c 6 build/fbb bench/zero-copy/daemon.clj 400000   # add FBB_GC_BUDGET_KB=32768 or FBB_ARENA=1
    taskset -c 6 build/fbb bench/zero-copy/map-literal-slow.clj   # the 4.4x edn/read-string slowdown in a map literal

flat-read.clj and handoff.clj expect /tmp/w352-golden.edn (a copy of corpus/golden.edn)
and /tmp/w352-router.jsonl (a copy of a bbh conversation's messages.jsonl); handoff.clj
also reads /tmp/w352-router.flat, which flat-read.clj writes.
