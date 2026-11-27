;; Protocols, records and multimethods dispatch.
(defprotocol Area (area [s]))
(defrecord Sq [a] Area (area [_] (* a a)))
(defrecord Rect [a b] Area (area [_] (* a b)))
(defmulti kind :t)
(defmethod kind :x [m] 1)
(defmethod kind :default [m] 2)
(println (reduce + (map #(area (if (even? %) (->Sq %) (->Rect % 2))) (range 200000))) (reduce + (map #(kind {:t (if (even? %) :x :y)}) (range 200000))))
