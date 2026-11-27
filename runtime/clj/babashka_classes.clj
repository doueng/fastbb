;; babashka.classes: the classes this runtime knows, built in and host.
(ns babashka.classes)

(defn all-classes [] (fastbb.impl/all-classes*))
