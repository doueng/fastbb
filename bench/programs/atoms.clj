;; Atoms, swap! and dynamic binding.
(def a (atom {}))
(def ^:dynamic *k* 0)
(dotimes [i 100000] (binding [*k* (mod i 10)] (swap! a update *k* (fnil inc 0))))
(println (into (sorted-map) @a))
