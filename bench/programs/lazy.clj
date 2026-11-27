;; Lazy sequence pipeline through clojure.core.
(println (->> (range 1000000) (map inc) (filter even?) (map #(* % %)) (take-while #(< % 1e15)) (reduce +)))
