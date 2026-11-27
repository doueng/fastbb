;; Vector conj, nth and assoc.
(def v (reduce conj [] (range 300000)))
(def w (reduce (fn [v i] (assoc v (mod (* i 7919) 300000) i)) v (range 100000)))
(println (count w) (reduce + (map #(nth w %) (range 0 300000 3))))
