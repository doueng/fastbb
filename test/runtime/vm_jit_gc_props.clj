;; Property-based tests for fastbb's VM, ARM64 JIT, generational GC write
;; barriers, transient edit-token isolation, HostIC invalidation, fastbb.flat
;; and fastbb.parallel.
;;
;;   build/fbb test/runtime/vm_jit_gc_props.clj build/fbb
;;   FBB_GC_BUDGET_KB=64 build/fbb test/runtime/vm_jit_gc_props.clj build/fbb
(require '[babashka.fs :as fs]
         '[babashka.process :as p]
         '[clojure.string :as str])

(def fbb-bin (or (first *command-line-args*) "build/fbb"))
(def failures (atom []))
(def checks (atom 0))

(defn check! [label ok detail]
  (swap! checks inc)
  (when-not ok
    (swap! failures conj {:label label :detail detail})))

(defn rand-int-n [^java.util.Random r n] (.nextInt r (int n)))
(defn rand-pick [^java.util.Random r xs] (nth xs (rand-int-n r (count xs))))

;; ---------------------------------------------------------------- 1. VM/JIT vs FBB_NO_JIT=1

(def ^:private boundary-vals
  [0 1 -1 2 -2 7 -7 255 256 4095 4096 -4096
   (bit-shift-left 1 59) (- (bit-shift-left 1 59))
   (dec (bit-shift-left 1 60)) (- (bit-shift-left 1 60))
   (bit-shift-left 1 60) (- (inc (bit-shift-left 1 60)))
   Long/MAX_VALUE Long/MIN_VALUE
   0.0 1.5 -2.5 Double/NaN nil true false :k "s"])

(defn gen-jit-programs [seed n]
  (let [r (java.util.Random. seed)
        ops '[+ - * bit-and bit-or bit-xor < <= > >= = == identical?]]
    (vec
     (concat
      ;; Fixed edge-case programs: variadic recursion, multi-arity, NaN, overflow,
      ;; polymorphic ShapeMap kw_get IC, and with-redefs inside loops.
      ['(letfn [(vf [& xs]
                  (let [x (first xs)]
                    (if (and (number? x) (> x 0)) (+ x (vf (dec x))) 0)))]
          (mapv (fn [k] (vf k)) (range 1 26)))
       '(letfn [(vf1 [a & xs]
                  (if (<= a 0) (count xs) (+ a (vf1 (dec a) a))))]
          (mapv (fn [k] (vf1 k :x)) (range 1 25)))
       '(let [f (fn f ([x] (if (<= x 0) 1 (+ x (f (dec x)))))
                      ([x y] (+ (f x) y)))]
          [(mapv f (range 22)) (mapv #(f % 3) (range 22))])
       '(let [f (fn [x]
                  [(if (< x 1.0) :lt :ge)
                   (if (<= x 1.0) :le :gt)
                   (if (> x 1.0) :gt :le)
                   (if (>= x 1.0) :ge :lt)
                   (= x x) (== 1 1.0) (identical? x x)])]
          (mapv f (concat (repeat 20 0) [Double/NaN 1.0 2.0 -1.0 (bit-shift-left 1 60)])))
       '(let [get-a (fn [m] [(:a m) (:a m :nf) (:z m :miss)])
              ms (concat (repeat 20 {:a 1 :b 2})
                         [{:b 2 :a 3} {:a 4 :c 5 :d 6} {:b 9} nil
                          (hash-map :a 7 :b 8 :c 9 :d 10 :e 11 :f 12 :g 13 :h 14 :i 15)])]
          (mapv get-a ms))
       '(let [orig+ +
              sum-loop (fn [n]
                         (loop [i 0 acc 0]
                           (if (< i n) (recur (inc i) (+ acc i)) acc)))]
          [(sum-loop 50)
           (with-redefs [+ (fn [a b] (orig+ a b 1))]
             (sum-loop 6))])
       ;; Tight comparison loop verifying tail-call dispatch does not grow native stack
       '(let [f (fn [n]
                  (loop [i 0 acc 0]
                    (if (< i n)
                      (recur (inc i) (if (<= i 100) (+ acc i) acc))
                      acc)))]
          (f 50000))]
      ;; Randomly generated arithmetic/comparison/loop/shape programs
      (for [_ (range n)]
        (let [op (rand-pick r ops)
              a (rand-pick r boundary-vals)
              b (rand-pick r boundary-vals)
              lim (+ 18 (rand-int-n r 15))]
          (list 'let
                ['f (list 'fn ['x 'y]
                          (list 'try
                                (list op 'x 'y)
                                (list 'catch 'Throwable 'e
                                      (list '.getName (list 'class 'e)))))]
                (list 'loop ['i 0 'acc []]
                      (list 'if (list '< 'i lim)
                            (list 'recur (list 'inc 'i)
                                  (list 'conj 'acc (list 'f (if (number? a) a (list 'quote a))
                                                         (if (number? b) b (list 'quote b)))))
                            'acc)))))))))

(defn run-jit-oracle! []
  (let [progs (gen-jit-programs 42 50)
        ;; Run in-process (JIT on)
        jit-results (mapv eval progs)
        ;; Run under FBB_NO_JIT=1 as oracle
        script (str "(prn (mapv eval '" (pr-str progs) "))")
        res (p/sh {:extra-env {"FBB_NO_JIT" "1"}} fbb-bin "-e" script)
        no-jit-results (when (zero? (:exit res))
                         (read-string (:out res)))]
    (check! "jit-oracle-exit" (zero? (:exit res)) (:err res))
    (when no-jit-results
      (doseq [[i p jr nr] (map vector (range) progs jit-results no-jit-results)]
        (check! (str "jit-vs-interp-" i) (= jr nr) {:prog p :jit jr :interp nr})))
    ;; Verify VM bytecode comparison loops do not leak native stack frames (RSS stays bounded)
    (let [rss-res (p/sh {:extra-env {"FBB_NO_JIT" "1"}}
                        fbb-bin "-e"
                        "(let [rss #(parse-long (second (clojure.string/split (clojure.string/trim (slurp \"/proc/self/statm\")) #\"\\s+\")))
                               f (fn [n] (loop [i 0 acc 0] (if (< i n) (recur (inc i) (if (<= i 5) (+ acc i) acc)) acc)))]
                           (f 1000)
                           (let [before (rss)
                                 v (f 400000)
                                 after (rss)]
                             (prn [v (- after before)])))")]
      (check! "vm-tail-call-rss-exit" (zero? (:exit rss-res)) (:err rss-res))
      (when (zero? (:exit rss-res))
        (let [[v delta-pages] (read-string (:out rss-res))]
          (check! "vm-tail-call-result" (= 15 v) v)
          (check! "vm-tail-call-flat-rss" (< delta-pages 64) {:delta-pages delta-pages}))))))

;; ---------------------------------------------------------------- 2. Minor-GC write barriers & transient isolation

(defn churn!
  "Allocate short-lived objects so minor/major GC triggers frequently."
  [^java.util.Random r]
  (let [n (+ 20 (rand-int-n r 40))]
    (loop [i 0 acc nil]
      (if (< i n)
        (recur (inc i) {:k (str "junk-" i "-" (rand-int-n r 10000)) :v [i (inc i)]})
        acc))))

(defn run-gc-transient-props! []
  (let [r (java.util.Random. 101)]
    ;; 2a. Transient vectors + persistent immutability + GC write barriers
    (dotimes [trial 25]
      (let [init-len (+ 5 (rand-int-n r 40))
            orig (vec (for [i (range init-len)] (str "init-" i)))
            _ (when (zero? (rand-int-n r 2)) (hash orig))
            orig-snap (vec orig)]
        (loop [step 0 tv (transient orig) ref-v orig]
          (if (< step 80)
            (let [op (rand-int-n r 3)
                  val (str "v-" trial "-" step "-" (rand-int-n r 99999))]
              (when (zero? (mod step 7)) (churn! r))
              (cond
                ;; conj!
                (= op 0)
                (recur (inc step) (conj! tv val) (conj ref-v val))
                ;; assoc! at existing index
                (and (= op 1) (pos? (count ref-v)))
                (let [idx (rand-int-n r (count ref-v))]
                  (recur (inc step) (assoc! tv idx val) (assoc ref-v idx val)))
                ;; pop!
                (and (= op 2) (pos? (count ref-v)))
                (recur (inc step) (pop! tv) (pop ref-v))
                :else
                (recur (inc step) (conj! tv val) (conj ref-v val))))
            (let [res (persistent! tv)]
              (churn! r)
              (check! (str "tvec-orig-immutable-" trial) (= orig orig-snap) [orig orig-snap])
              (check! (str "tvec-matches-model-" trial) (= res ref-v) [(count res) (count ref-v)]))))))

    ;; 2b. Transient maps (array_map, shape_map, hash_map) with pre-hashing + GC churn
    (dotimes [trial 30]
      (let [kind (mod trial 3)
            orig (case kind
                   0 {}
                   1 (let [a (str "a" trial) b (str "b" trial)] {:a a :b b :c trial}) ; ShapeMap
                   2 (zipmap (map #(keyword (str "k" %)) (range (+ 10 (rand-int-n r 40))))
                             (map #(str "v" %) (range 60))))
            ;; Always hash half the originals to exercise flag_hashed vs edit token!
            _ (when (zero? (mod trial 2)) (hash orig))
            orig-snap (into {} orig)
            key-pool (vec (concat [nil :a :b :c]
                                  (for [i (range 45)] (keyword (str "k" i)))
                                  (for [i (range 15)] (str "sk" i))))]
        (loop [step 0 tm (transient orig) ref-m orig-snap]
          (if (< step 100)
            (let [op (rand-int-n r 4)
                  k (rand-pick r key-pool)
                  v (str "mv-" trial "-" step "-" (rand-int-n r 99999))]
              (when (zero? (mod step 5)) (churn! r))
              (cond
                (= op 0) (recur (inc step) (assoc! tm k v) (assoc ref-m k v))
                (= op 1) (recur (inc step) (dissoc! tm k) (dissoc ref-m k))
                (= op 2) (recur (inc step) (conj! tm [k v]) (assoc ref-m k v))
                :else    (recur (inc step) (conj! tm {k v}) (assoc ref-m k v))))
            (let [res (persistent! tm)]
              (churn! r)
              (check! (str "tmap-orig-immutable-" trial) (= orig orig-snap) [kind (count orig) (count orig-snap)])
              (check! (str "tmap-matches-model-" trial) (= res ref-m) [kind (count res) (count ref-m)]))))))

    ;; 2c. Transient sets with pre-hashing + GC churn
    (dotimes [trial 20]
      (let [orig (set (for [i (range (+ 1 (rand-int-n r 30)))] (str "s" i)))
            _ (hash orig)
            orig-snap (into #{} orig)]
        (loop [step 0 ts (transient orig) ref-s orig-snap]
          (if (< step 80)
            (let [el (str "s" (rand-int-n r 40))]
              (when (zero? (mod step 6)) (churn! r))
              (if (zero? (rand-int-n r 2))
                (recur (inc step) (conj! ts el) (conj ref-s el))
                (recur (inc step) (disj! ts el) (disj ref-s el))))
            (let [res (persistent! ts)]
              (churn! r)
              (check! (str "tset-orig-immutable-" trial) (= orig orig-snap) nil)
              (check! (str "tset-matches-model-" trial) (= res ref-s) nil))))))

    ;; 2d. Mutable refs, object/primitive arrays, seq on primitive arrays, arraycopy under GC churn
    (let [a (atom nil)
          v (volatile! nil)
          oa (object-array 64)
          la (long-array (map #(+ (bit-shift-left 1 60) %) (range 1500)))
          da (double-array (map #(+ 0.25 %) (range 1500)))]
      (dotimes [i 120]
        (let [s (str "ref-" i "-" (apply str (repeat 16 "z")))]
          (reset! a {:i i :s s})
          (vreset! v [i s])
          (aset oa (mod i 64) s)
          (when (zero? (mod i 10)) (churn! r))))
      (let [oa2 (object-array 64)]
        (System/arraycopy oa 0 oa2 0 64)
        (churn! r)
        (check! "atom-survives-gc" (= 119 (:i @a)) @a)
        (check! "volatile-survives-gc" (= 119 (first @v)) @v)
        (check! "object-array-survives-gc" (every? string? (seq oa2)) nil)
        (let [ls (seq la)
              ds (seq da)]
          (churn! r)
          (check! "long-array-seq-survives-gc" (and (= 1500 (count ls)) (= (+ (bit-shift-left 1 60) 1499) (last ls))) nil)
          (check! "double-array-seq-survives-gc" (and (= 1500 (count ds)) (= 1499.25 (last ds))) nil))))))

;; ---------------------------------------------------------------- 3. HostIC invalidation property

(defrecord RecA [x] Object (toString [this] (str "A0:" (:x this))))
(defrecord RecB [x] Object (toString [this] (str "B0:" (:x this))))
(defrecord RecC [x] Object (toString [this] (str "C0:" (:x this))))

(defn call-host-site [o] (.toString o))

(defn run-host-ic-props! []
  (let [r (java.util.Random. 202)
        classes [RecA RecB RecC]
        ctors [->RecA ->RecB ->RecC]
        versions (atom [0 0 0])]
    (dotimes [step 60]
      (if (zero? (mod step 5))
        (let [ci (rand-int-n r 3)
              nv (inc (@versions ci))
              tag (nth ["A" "B" "C"] ci)]
          (swap! versions assoc ci nv)
          (fastbb.impl/set-methods* (nth classes ci)
                                    {:toString (fn [this] (str tag nv ":" (:x this)))}))
        (let [ci (rand-int-n r 3)
              x (rand-int-n r 1000)
              inst ((nth ctors ci) x)
              want (str (nth ["A" "B" "C"] ci) (@versions ci) ":" x)
              got (call-host-site inst)]
          (check! (str "host-ic-" step) (= want got) {:want want :got got}))))))

;; ---------------------------------------------------------------- 4. fastbb.flat property

(defn gen-plain-val [^java.util.Random r depth]
  (if (<= depth 0)
    (case (rand-int-n r 8)
      0 nil
      1 (zero? (rand-int-n r 2))
      2 (- (rand-int-n r 200000) 100000)
      3 (+ (bit-shift-left 1 60) (rand-int-n r 1000))
      4 (/ (double (- (rand-int-n r 1000) 500)) 7.0)
      5 (apply str (repeat (rand-int-n r 40) (char (+ 97 (rand-int-n r 26)))))
      6 (keyword (str "k" (rand-int-n r 25)))
      7 (symbol (str "s" (rand-int-n r 25))))
    (case (rand-int-n r 5)
      0 (vec (repeatedly (rand-int-n r 6) #(gen-plain-val r (dec depth))))
      1 (apply list (repeatedly (rand-int-n r 5) #(gen-plain-val r (dec depth))))
      2 (into {} (for [_ (range (rand-int-n r 6))]
                   [(keyword (str "f" (rand-int-n r 15))) (gen-plain-val r (dec depth))]))
      3 (set (repeatedly (rand-int-n r 5) #(gen-plain-val r (dec depth))))
      4 {:a (gen-plain-val r (dec depth)) :b (gen-plain-val r (dec depth))}))) ; ShapeMap

(defn run-flat-props! []
  (let [r (java.util.Random. 303)
        tmp-dir (str (fs/create-temp-dir {:prefix "fbb-flat-prop"}))]
    (try
      ;; 4a. Random values round-trip via write/read, memfd/read-fd, and framed file write-fd/read-fd
      (dotimes [i 40]
        (let [v (gen-plain-val r 3)
              p (str tmp-dir "/v-" i ".flat")
              sz (fastbb.flat/write p v)
              back-f (fastbb.flat/read p)
              mfd (fastbb.flat/memfd v)
              back-m (fastbb.flat/read-fd mfd)]
          (check! (str "flat-file-rt-" i) (= v back-f) [v back-f])
          (check! (str "flat-memfd-rt-" i) (= v back-m) [v back-m])
          (when (and (map? v) (< (count (pr-str v)) 128))
            (check! (str "flat-small-size-" i) (< sz 4096) sz))
          (fastbb.flat/unmap! back-f)
          (fastbb.flat/unmap! back-m)
          (fastbb.impl/fd-close* mfd)
          ;; Framed write-fd -> read-fd on a regular file!
          (let [fp (str tmp-dir "/framed-" i ".flat")
                wfd (fastbb.impl/fd-open* fp 1)]
            (fastbb.flat/write-fd wfd v)
            (fastbb.impl/fd-close* wfd)
            (let [rfd (fastbb.impl/fd-open* fp 0)
                  back-fr (fastbb.flat/read-fd rfd)]
              (check! (str "flat-framed-file-rt-" i) (= v back-fr) [v back-fr])
              (fastbb.flat/unmap! back-fr)
              (fastbb.impl/fd-close* rfd)))))

      ;; 4b. >1024 mappings tracked and unmapped cleanly
      (let [before (fastbb.flat/mapped-bytes)]
        (dotimes [i 1100]
          (let [mfd (fastbb.flat/memfd {:i i :s "ok"})
                v (fastbb.flat/read-fd mfd)]
            (fastbb.flat/unmap! v)
            (fastbb.impl/fd-close* mfd)))
        (check! "flat-unmap-past-1024" (= before (fastbb.flat/mapped-bytes))
                {:before before :after (fastbb.flat/mapped-bytes)}))

      ;; 4c. Negative / out-of-range fds throw IllegalArgumentException (never crash)
      (doseq [bad-fd [-1 -999 4000000000]]
        (check! (str "flat-read-bad-fd-" bad-fd)
                (= :iae (try (fastbb.flat/read-fd bad-fd) :ok (catch IllegalArgumentException _ :iae)))
                bad-fd)
        (check! (str "flat-write-bad-fd-" bad-fd)
                (= :iae (try (fastbb.flat/write-fd bad-fd {:a 1}) :ok (catch IllegalArgumentException _ :iae)))
                bad-fd))
      (finally
        (fs/delete-tree tmp-dir)))))

;; ---------------------------------------------------------------- 5. fastbb.parallel property

(defn run-parallel-props! []
  (let [tmp-dir (str (fs/create-temp-dir {:prefix "fbb-pool-prop"}))]
    (try
      ;; 5a. Deep nesting (120 levels — exercises iterative walkDuDir)
      (let [deep (loop [i 0 cur (str tmp-dir "/deep")]
                   (if (< i 120)
                     (recur (inc i) (str cur "/d" i))
                     cur))]
        (fs/create-dirs deep)
        (spit (str deep "/leaf.txt") "hello-deep")
        (let [[bytes files] (fastbb.parallel/du (str tmp-dir "/deep"))]
          (check! "parallel-du-deep-files" (= 1 files) files)
          (check! "parallel-du-deep-bytes" (>= bytes 10) bytes)))

      ;; 5b. Many symlinks with long (>120-char) targets (exercises dynamic symlink buffer)
      (let [sym-dir (str tmp-dir "/syms")
            long-tgt (str "/gnu/store/" (apply str (repeat 140 "a")) "/bin/tool")]
        (fs/create-dirs sym-dir)
        (dotimes [i 100]
          (fs/create-sym-link (str sym-dir "/l" (format "%03d" i)) (str long-tgt "-" i)))
        (let [entries (fastbb.parallel/dir-stat sym-dir false)]
          (check! "parallel-dirstat-count" (= 100 (count entries)) (count entries))
          (check! "parallel-dirstat-targets-intact"
                  (every? (fn [[i e]] (= (str long-tgt "-" i) (:target e)))
                          (map-indexed vector entries))
                  (first (remove (fn [[i e]] (= (str long-tgt "-" i) (:target e)))
                                 (map-indexed vector entries))))))

      ;; 5c. slurp-many under tight GC
      (let [fdir (str tmp-dir "/files")
            paths (vec (for [i (range 150)]
                         (let [p (str fdir "/f" i ".txt")]
                           (fs/create-dirs fdir)
                           (spit p (str "content-" i "-" (apply str (repeat 40 "x"))))
                           p)))
            got (fastbb.parallel/slurp-many paths)]
        (check! "parallel-slurp-many"
                (and (= 150 (count got))
                     (every? (fn [[i s]] (str/starts-with? s (str "content-" i "-")))
                             (map-indexed vector got)))
                nil))
      (finally
        (fs/delete-tree tmp-dir)))))

(run-jit-oracle!)
(run-gc-transient-props!)
(run-host-ic-props!)
(run-flat-props!)
(run-parallel-props!)

(if (seq @failures)
  (do (println "FAIL vm_jit_gc_props:" (count @failures) "of" @checks "checks failed")
      (doseq [f (take 5 @failures)] (prn f))
      (System/exit 1))
  (println "ok   vm/jit/gc/flat/parallel properties (" @checks "checks)"))
