;; Load bbh's super state machine (1,400 lines): reader and analyser speed.
;; Needs -cp /home/engstrand/guix/desktop/build/bbh/src
(require 'bbh.super.model)
(println (count (ns-publics 'bbh.super.model)))
