;; Print and read EDN, as a program's saved state does.
(require '[clojure.edn :as edn])
(def data (vec (for [i (range 20000)] {:id i :name (str "n" i) :tags #{:a :b} :at [i (* 2 i)]})))
(def s (pr-str data))
(println (count s) (= data (edn/read-string s)))
