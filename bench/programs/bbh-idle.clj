;; An idle bbh process, for private memory per process (stage 5): bbh's
;; daemons' namespaces loaded through its bb.edn, then a wait.
(require 'bbh.super 'bbh.repl 'bbh.super.sandbox 'bbh.workflow)
(Thread/sleep 5000)
