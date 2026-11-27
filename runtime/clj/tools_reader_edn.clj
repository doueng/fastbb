;; clojure.tools.reader.edn: clojure.edn's reader under tools.reader's name.
(ns clojure.tools.reader.edn
  (:refer-clojure :exclude [read read-string])
  (:require [clojure.edn :as edn]))

(defn read
  ([] (edn/read *in*))
  ([reader] (edn/read reader))
  ([opts reader] (edn/read opts reader))
  ([reader eof-error? eof opts] (edn/read (assoc opts :eof eof) reader)))

(defn read-string
  ([s] (edn/read-string s))
  ([opts s] (edn/read-string opts s)))
