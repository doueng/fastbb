;; What a long-running fbb must give back (check.sh runs this with a small
;; collection budget, FBB_GC_BUDGET_KB=4096). fbb has no finalizers, and the
;; bbh controller grew by 150 MB an hour on fastbb (83 MB flat on bb):
;;  - a compiled regex's PCRE2 code and match data were never freed; a
;;    re-matches on a fresh pattern held 22 KB, an fs/glob 65 KB;
;;  - a child's stdin pipe stayed open after it exited (p/sh: one descriptor
;;    per call), and so did a stdout or stderr nobody read;
;;  - /proc/self/pagemap was opened without close-on-exec, so each child
;;    inherited it.
;;   build/fbb test/runtime/leaks.clj
(require '[babashka.process :as p]
         '[clojure.string :as str])

(def failures (atom 0))

(defn check [what ok? detail]
  (if ok?
    (println "ok  " what)
    (do (swap! failures inc) (println "FAIL" what detail))))

(defn rss-mb []
  (quot (parse-long (second (re-find #"VmRSS:\s+(\d+) kB" (slurp "/proc/self/status")))) 1024))

(defn fds [] (count (.listFiles (java.io.File. "/proc/self/fd"))))

;; Patterns that stay reachable must survive every collection the rest
;; causes, and keep matching.
(def kept (vec (for [i (range 500)] (re-pattern (str "k" i "(\\d*)")))))
(dorun (map #(re-matches % "k1") kept))

(let [before (rss-mb)]
  (dotimes [i 20000] (re-matches (re-pattern (str "a" i "b")) "xa1b"))
  (dotimes [i 2000] (load-string "(re-matches #\"a\\d+b\" \"a1b\")"))
  (let [grew (- (rss-mb) before)]
    ;; Before the fix: 22000 patterns of about 22 KB each, over 400 MB.
    (check "dead regexes are freed" (< grew 120) (str "RSS grew " grew " MB"))))

(check "live regexes still match"
       (and (= ["k7" ""] (re-matches (nth kept 7) "k7"))
            (= ["k499123" "123"] (re-matches (nth kept 499) "k499123"))
            (= 500 (count (filter identity (map-indexed #(re-matches %2 (str "k" %1)) kept)))))
       "a kept pattern stopped matching")

(let [before (fds)]
  (dotimes [_ 100] (p/sh "true"))
  (dotimes [_ 50] (:out @(p/process ["true"] {:out :string})))
  (dotimes [_ 50] (-> (p/process ["sh" "-c" "echo out; echo err >&2"]) deref :exit))
  (check "children's pipes close at their exit" (= before (fds))
         (str (- (fds) before) " descriptors more after 200 children")))

(let [pr (.start (ProcessBuilder. ["sh" "-c" "echo hi; echo there >&2"]))]
  (.waitFor pr)
  (check "output unread at exit is still read"
         (and (= "hi\n" (slurp (.getInputStream pr)))
              (= "there\n" (slurp (.getErrorStream pr))))
         "lost the child's output"))

;; A fiber reading the pipe keeps it: the exit does not take it away.
(let [proc (p/process ["sh" "-c" "for i in 1 2 3; do echo $i; sleep 0.05; done"])
      lines (future (vec (line-seq (clojure.java.io/reader (:out proc)))))]
  @proc
  (check "a reader fiber keeps its pipe" (= ["1" "2" "3"] (deref lines 5000 :timeout)) @lines))

;; Its own: what an older parent leaked may be inherited from further up.
(let [mine (str "/proc/" (.pid (ProcessHandle/current)) "/pagemap")
      listing (:out (p/sh "sh" "-c" "ls -l /proc/$$/fd"))]
  (check "children do not inherit fbb's /proc/self/pagemap" (not (str/includes? listing mine)) listing))

(when (pos? @failures) (System/exit 1))
(println "leaks: all hold")
