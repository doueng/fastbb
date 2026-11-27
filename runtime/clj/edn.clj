(ns clojure.edn
  "EDN reading over fastbb's reader: tags resolve through :readers, #inst
  and #uuid, then :default, never *data-readers*.")

(defn read-string
  ([s] (read-string {} s))
  ([opts s] (fastbb.impl/edn-read-string* opts s)))

(defn read
  ([] (read *in*))
  ([stream] (read {} stream))
  ([opts stream] (fastbb.impl/edn-read* opts stream)))
