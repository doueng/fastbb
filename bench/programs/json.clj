;; JSON encode and decode with cheshire.
(require '[cheshire.core :as json])
(def data (vec (for [i (range 20000)] {:id i :name (str "n" i) :tags ["a" "b"] :ok (even? i)})))
(def s (json/generate-string data))
(println (count s) (count (json/parse-string s true)))
