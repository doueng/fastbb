(ns fastbb.pbt
  "bb pbt CANDIDATE [TRIALS]: test.check over fastbb.gens.builtins/program
  with the property fastbb.props.diff/check, oracle bb. A failure is shrunk
  by test.check and printed. With CANDIDATE bb it checks the harness itself:
  bb must agree with bb."
  (:require [clojure.test.check :as tc]
            [clojure.test.check.properties :as prop]
            [fastbb.gens.builtins :as gens]
            [fastbb.props.diff :as props]))

(defn -main [& [candidate trials]]
  (let [candidate (keyword (or candidate "bb"))
        n (if trials (parse-long trials) 50)
        r (tc/quick-check n (prop/for-all [p gens/program] (empty? (props/check :bb candidate p))) :seed 249)]
    (prn (select-keys r [:pass? :num-tests :seed]))
    (when-not (:pass? r)
      (prn (get-in r [:shrunk :smallest]))
      (System/exit 1))))
