;; clojure.core.protocols: Datafiable and Navigable, as Clojure's.
(ns clojure.core.protocols)

(defprotocol Datafiable
  :extend-via-metadata true
  (datafy [o] "return a representation of o as data (default identity)"))

(extend-protocol Datafiable
  nil
  (datafy [_] nil)
  Object
  (datafy [x] x))

(defprotocol Navigable
  :extend-via-metadata true
  (nav [coll k v] "return (possibly transformed) v in the context of coll and k (a key/index or nil),
defaults to returning v."))

(extend-protocol Navigable
  Object
  (nav [_ _ x] x))

;; bb exposes IKVReduce for satisfies? only, and every value satisfies it.
(defprotocol IKVReduce
  (kv-reduce [amap f init]))

(extend-protocol IKVReduce
  nil
  (kv-reduce [_ _ init] init)
  Object
  (kv-reduce [amap f init] (reduce-kv f init amap)))
