;; Regex scanning, the relay's kind of work.
(def text (apply str (repeat 20000 "abc \u001b[31mred\u001b[0m 12;34R x=1,y=22 ")))
(println (count (re-seq #"\u001b\[([0-9;]*)m" text)) (count (re-seq #"\d+" text)) (count (clojure.string/replace text #"[a-z]+" "w")))
