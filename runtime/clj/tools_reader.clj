;; clojure.tools.reader as bb exposes it: its public vars, read by the core
;; reader with these vars bound to the core ones.
(ns clojure.tools.reader
  (:refer-clojure :exclude [read read-string *data-readers* *default-data-reader-fn*]))

(def ^:dynamic *data-readers* {})
(def ^:dynamic *default-data-reader-fn* nil)
(def ^:dynamic *alias-map* nil)

(defn resolve-symbol [s]
  (if (namespace s) s (symbol (str *ns*) (name s))))

(defmacro ^:private with-readers [& body]
  `(binding [clojure.core/*data-readers* (merge clojure.core/*data-readers* *data-readers*)
             clojure.core/*default-data-reader-fn* (if-let [f# *default-data-reader-fn*]
                                                     (fn [tag# v#] ((f# tag#) v#))
                                                     clojure.core/*default-data-reader-fn*)]
     ~@body))

(defn read
  "Reads the first object from an IPushbackReader."
  ([] (read *in*))
  ([reader] (read reader true nil))
  ([opts reader] (with-readers (clojure.core/read opts reader)))
  ([reader eof-error? eof-value] (with-readers (clojure.core/read reader eof-error? eof-value)))
  ([reader eof-error? eof-value _recursive?] (read reader eof-error? eof-value)))

(defn read-string
  "Reads one object from the string s."
  ([s] (when (and s (not= s "")) (with-readers (clojure.core/read-string s))))
  ([opts s] (when (and s (not= s "")) (with-readers (clojure.core/read-string opts s)))))
