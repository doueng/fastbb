;; A sandboxed evaluator: a fresh SCI context, then 200 small evaluations.
(require '[sci.core :as sci])
(def ctx (sci/init {:namespaces {'user {'verb (fn [x] (str "v" x))}}}))
(println (reduce + (for [i (range 200)] (count (sci/eval-string* ctx (str "(verb (+ 1 " i "))"))))))
