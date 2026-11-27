;; clojure.datafy, as Clojure's; a class datafies to bb's subset.
(ns clojure.datafy
  (:require [clojure.core.protocols :as p]))

(defn datafy
  "Attempts to return x as data."
  [x]
  (let [v (p/datafy x)]
    (if (identical? v x)
      v
      (if (instance? clojure.lang.IObj v)
        (vary-meta v assoc ::obj x ::class (-> x class .getName symbol))
        v))))

(defn nav
  "Returns (possibly transformed) v in the context of coll and k."
  [coll k v]
  (p/nav coll k v))

(defn- sortmap [m] (into (sorted-map) m))

(extend-protocol p/Datafiable
  Throwable
  (datafy [x] (Throwable->map x))
  clojure.lang.Atom
  (datafy [r] (with-meta [(deref r)] (meta r)))
  clojure.lang.Namespace
  (datafy [n]
    (with-meta {:name (.getName n)
                :publics (-> n ns-publics sortmap)
                :imports (-> n ns-imports sortmap)
                :interns (-> n ns-interns sortmap)}
      (meta n)))
  java.lang.Class
  (datafy [c]
    {:name (-> c .getName symbol)
     :flags #{:public}
     :bases (set (map #(-> % .getName symbol) (cons (.getSuperclass c) (.getInterfaces c))))
     :members {}}))
