;; String building and clojure.string.
(require '[clojure.string :as str])
(def lines (map #(str "line " % " of " (format "%05d" %)) (range 50000)))
(def text (str/join "\n" lines))
(println (count text) (count (str/split-lines (str/upper-case text))) (count (filter #(str/includes? % "99") lines)))
