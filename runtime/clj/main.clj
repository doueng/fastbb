;; clojure.main's repl as bb runs it: prompt before every read (bb's
;; need-prompt is always true), print with prn, errors to *err*.
(ns clojure.main)

(defn repl-prompt [] (print (str (ns-name *ns*) "=> ")))

(defn repl-caught [e]
  (binding [*out* *err*]
    (println (str "Execution error (" (.getSimpleName (class e)) ") at user/eval (REPL:1)."))
    (println (ex-message e))
    (flush)))

(defn repl-read [request-prompt request-exit]
  (let [x (read {:eof request-exit :read-cond :allow} *in*)]
    x))

(defn repl
  [& options]
  (let [{:keys [init need-prompt prompt flush read eval print caught]
         :or {init #()
              need-prompt (constantly true)
              prompt repl-prompt
              flush clojure.core/flush
              read repl-read
              eval clojure.core/eval
              print prn
              caught repl-caught}}
        (apply hash-map options)
        request-prompt (Object.)
        request-exit (Object.)
        read-eval-print (fn []
                          (try
                            (let [input (read request-prompt request-exit)]
                              (or (#{request-prompt request-exit} input)
                                  (let [value (eval input)]
                                    (print value)
                                    nil)))
                            (catch Throwable e (caught e) nil)))]
    (try (init) (catch Throwable e (caught e)))
    (prompt)
    (flush)
    (loop [n 0]
      (when (and (< n 100000000) (not (identical? (read-eval-print) request-exit)))
        (when (need-prompt) (prompt) (flush))
        (recur (inc n))))))
