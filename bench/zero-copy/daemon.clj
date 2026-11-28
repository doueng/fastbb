
;; A daemon's shape: a live table of 20k sessions in an atom, each request
;; replaces one session's map and builds a response it then drops.
(def n (parse-long (or (first *command-line-args*) "400000")))
(def state (atom (into {} (map (fn [i] [i {:id i :events (vec (range 8)) :name (str "s" i)}]) (range 20000)))))
(def t0 (System/nanoTime))
(dotimes [r n]
  (let [k (mod (* r 7919) 20000)]
    (swap! state update k (fn [s] (-> s (update :events #(conj (subvec % 1) r)) (assoc :last r))))
    (pr-str {:ok true :session k :events (get-in @state [k :events])})))
(println {:ms (/ (- (System/nanoTime) t0) 1e6) :live (count @state)})
