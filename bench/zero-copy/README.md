# Zero-copy and collector measurements

Run pinned to a performance core, from the repo root:

    taskset -c 6 build/fbb bench/zero-copy/flat-read.clj          # parse against fastbb.flat/read
    taskset -c 6,7 build/fbb bench/zero-copy/handoff.clj build/fbb # child to parent: text pipe against /dev/shm
    FBB_STATS=1 taskset -c 6 build/fbb bench/zero-copy/daemon.clj 400000   # add FBB_GC_BUDGET_KB=32768 or FBB_ARENA=1
    taskset -c 6 build/fbb bench/zero-copy/map-literal-slow.clj   # the 4.4x edn/read-string slowdown in a map literal

flat-read.clj and handoff.clj expect /tmp/fastbb-zc-golden.edn (a copy of corpus/golden.edn)
and /tmp/fastbb-zc-router.jsonl (any JSON Lines file of a few MB, such as a chat log); handoff.clj
also reads /tmp/fastbb-zc-router.flat, which flat-read.clj writes.
