;; Persistent map building and nested updates.
(def m (reduce (fn [m i] (assoc m (keyword (str "k" (mod i 5000))) i)) {} (range 200000)))
(def n (reduce (fn [acc i] (update-in acc [(mod i 17) :n] (fnil + 0) i)) {} (range 100000)))
(println (count m) (reduce + (map :n (vals n))))
