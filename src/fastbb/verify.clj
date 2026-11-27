(ns fastbb.verify
  "bb verify: the Quint checks of model/quint, the same way ~/guix runs its own
  (quint.checks: typecheck, quint test, a seeded quint run, then TLC over every
  state, failing when a model's state count drifts from checks.edn). quint.core
  lives in the person's guix checkout, so it is added to the classpath here."
  (:require [babashka.classpath :as cp]))

(def quint-src "/home/engstrand/guix/desktop/build/quint/src")

(defn -main [& args]
  (cp/add-classpath quint-src)
  (require 'quint.checks)
  (apply (resolve 'quint.checks/-main) "model/quint" args))
