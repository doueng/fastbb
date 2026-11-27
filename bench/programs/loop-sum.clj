;; A tight loop/recur over longs.
(println (loop [i 0 acc 0] (if (< i 3000000) (recur (inc i) (+ acc (bit-and i 255))) acc)))
