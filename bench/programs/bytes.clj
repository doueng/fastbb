;; Byte streams: 4 MB through a ByteArrayOutputStream in 64 KB writes, then
;; back through a DataInputStream over a ByteArrayInputStream, as ghostty-rex's
;; client relays a pane's snapshot (T261: 9 ms a 64 KB write when the buffer
;; held boxed bytes in a vector).
(let [chunk (byte-array 65536 (byte 7))
      o (java.io.ByteArrayOutputStream.)]
  (dotimes [_ 64] (.write o chunk 0 65536))
  (let [in (java.io.DataInputStream. (java.io.ByteArrayInputStream. (.toByteArray o)))
        buf (byte-array 65536)]
    (dotimes [_ 64] (.readFully in buf))
    (println (.size o) (aget buf 65535))))
