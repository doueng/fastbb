;; clojure.data/diff, as Clojure's (clojure/data.clj) with the protocol
;; dispatch on java.util.Set, List and Map written as predicates.
(ns clojure.data
  (:require [clojure.set :as set]))

(declare diff)

(defn- atom-diff [a b]
  (if (= a b) [nil nil a] [a b nil]))

(defn- vectorize [m]
  (when (seq m)
    (reduce (fn [result [k v]] (assoc result k v))
            (vec (repeat (apply max (keys m)) nil))
            m)))

(defn- diff-associative-key [a b k]
  (let [va (get a k)
        vb (get b k)
        [a* b* ab] (diff va vb)
        in-a (contains? a k)
        in-b (contains? b k)
        same (and in-a in-b
                  (or (not (nil? ab))
                      (and (nil? va) (nil? vb))))]
    [(when (and in-a (or (not (nil? a*)) (not same))) {k a*})
     (when (and in-b (or (not (nil? b*)) (not same))) {k b*})
     (when same {k ab})]))

(defn- diff-associative [a b ks]
  (reduce (fn [diff1 diff2] (doall (map merge diff1 diff2)))
          [nil nil nil]
          (map (partial diff-associative-key a b) ks)))

(defn- diff-sequential [a b]
  (vec (map vectorize (diff-associative
                       (if (vector? a) a (vec a))
                       (if (vector? b) b (vec b))
                       (range (max (count a) (count b)))))))

(defn equality-partition [x]
  (cond (nil? x) :atom
        (set? x) :set
        (map? x) :map
        (or (sequential? x) (and (some? x) (.isArray (class x)))) :sequential
        :else :atom))

(defn- as-set-value [s] (if (set? s) s (into #{} s)))

(defn diff-similar [a b]
  (case (equality-partition a)
    :set (let [aval (as-set-value a) bval (as-set-value b)]
           [(not-empty (set/difference aval bval))
            (not-empty (set/difference bval aval))
            (not-empty (set/intersection aval bval))])
    :sequential (diff-sequential a b)
    :map (diff-associative a b (set/union (keys a) (keys b)))
    (atom-diff a b)))

(defn diff
  "Recursively compares a and b, returning a tuple of
  [things-only-in-a things-only-in-b things-in-both]."
  [a b]
  (if (= a b)
    [nil nil a]
    (if (= (equality-partition a) (equality-partition b))
      (diff-similar a b)
      (atom-diff a b))))
