;; The rexg reply filter (T225's relay hot path), unchanged, over 0.8 MB of
;; synthetic terminal output with questions and answers mixed in.
;; Needs -cp /home/engstrand/guix/desktop/build/ghostty-rex/src
(require '[rexg.replies :as r])
(def latin1 java.nio.charset.StandardCharsets/ISO_8859_1)
(def chunk (.getBytes (apply str (repeat 40 "ls -la \u001b[31mfile\u001b[0m \u001b[6n text \u001b]11;?\u0007 more ")) latin1))
(def answer (.getBytes "a\u001b[12;40Rb\u001b]11;rgb:0000/0000/0000\u0007c" latin1))
(println (loop [i 0 st (r/new-state) n 0]
          (if (< i 400)
            (let [st (r/out st chunk i) [st b] (r/in st answer i)] (recur (inc i) st (+ n (alength b))))
            [n (count (:open st))])))
