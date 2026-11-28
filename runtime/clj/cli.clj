;; bb's command line, the parts written in Clojure: a bb.edn (--config, or
;; bb.edn in the working directory) adds its :paths to the classpath, as
;; bb's does, and -m calls a namespace's -main. main.zig parses the flags,
;; sets babashka.file and babashka.config, and calls these only when needed,
;; since a start that runs none stays small (bench :idle).
(ns fastbb.cli
  (:require [clojure.edn :as edn]))

(defn config!
  "Reads the bb.edn at abs, an absolute path (main.zig finds it, and has
  babashka.config name it): its :paths, relative to its directory, join the
  classpath. Returns the config."
  [abs]
  (let [dir (.getParentFile (java.io.File. ^String abs))
        cfg (edn/read-string (slurp abs))]
    (doseq [p (:paths cfg)]
      (fastbb.impl/add-classpath* (str (java.io.File. dir ^String p))))
    cfg))

(def ^:private input-form
  (delay (edn/read {:eof nil} (java.io.PushbackReader. *in*))))

(defn input
  "bb's *input*: the first EDN form on stdin, read once, when first used."
  []
  @input-form)

(intern 'user '*input* nil)

(defn main!
  "bb -m: requires ns and applies its -main, or the fn ns/f names, to args."
  [target args]
  (let [s (symbol target)
        ns-sym (symbol (or (namespace s) (name s)))
        f-sym (if (namespace s) (symbol (name s)) '-main)]
    (require ns-sym)
    (let [f (or (ns-resolve ns-sym f-sym)
                (throw (ex-info (str "Unable to resolve symbol: " ns-sym "/" f-sym) {:type :sci/error})))]
      (apply f args))))
