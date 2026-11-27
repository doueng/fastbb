(require '[babashka.fs :as fs] '[babashka.process :as p] '[cheshire.core :as json])
(println (json/generate-string {:cwd (str (fs/cwd)) :ok (some? p/shell)}))
