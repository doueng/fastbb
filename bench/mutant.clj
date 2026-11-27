;; A deliberately wrong runtime: bb with rest made eager (rest is next) and
;; conj on vectors adding at the front. check.sh runs the harness on it and
;; requires failures: a harness that cannot catch this would pass anything.
(alter-var-root #'clojure.core/rest (constantly next))
(alter-var-root #'clojure.core/conj
                (fn [conj*] (fn ([] []) ([c] c) ([c x] (if (vector? c) (vec (cons x c)) (conj* c x)))
                              ([c x & xs] (reduce conj* (conj* c x) xs)))))
