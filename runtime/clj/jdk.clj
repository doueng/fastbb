;; The mutable JDK classes scripts make: java.util collections and the
;; java.io byte streams, as host classes (host.clj) over a volatile holding
;; a Clojure value. Collections print as that value, as bb prints them.
(ns fastbb.jdk
  (:require [fastbb.host :refer [defhost new*]]))

(defn- state [this] (fastbb.impl/field* this 0))

(defn- call-fn
  "A Clojure fn or a functional interface object (Function, Consumer...)."
  [f & args]
  (if-let [m (and (not (fn? f)) (some #(fastbb.impl/method* f %) [:apply :accept :test :compare :run :call]))]
    (apply m f args)
    (apply f args)))

(defn- join-str [open xs close]
  (str open (clojure.string/join ", " (map #(if (identical? % ::self) "(this Collection)" (str %)) xs)) close))

(defn- out-of-bounds [i n]
  (throw (IndexOutOfBoundsException. (str "Index " i " out of bounds for length " n))))

(defn- check-index [i n] (when-not (and (>= i 0) (< i n)) (out-of-bounds i n)))

(defn- vec-remove [v i] (into (subvec v 0 i) (subvec v (inc i))))

(defn- vec-insert [v i x] (into (conj (subvec v 0 i) x) (subvec v i)))

;; ---------------------------------------------------------------- Iterator

(defhost Iterator "java.util.Iterator" [s]
  {}
  (hasNext [_] (some? (seq @s)))
  (next [_] (if-let [xs (seq @s)]
              (do (vreset! s (rest xs)) (first xs))
              (throw (java.util.NoSuchElementException.))))
  (forEachRemaining [this f] (while (.hasNext this) (call-fn f (.next this)))))

(defn iterator* [xs] (new* Iterator (volatile! (seq xs))))

;; ---------------------------------------------------------------- lists

(defmacro ^:private deflist [vname cname extra-ifaces & extra]
  `(defhost ~vname ~cname [~'a]
     {:ifaces [java.util.List java.util.Collection java.lang.Iterable ~@extra-ifaces]
      :new (fn ([] (new* ~vname (volatile! [])))
             ([x#] (new* ~vname (volatile! (if (number? x#) [] (vec x#))))))
      :as (fn [this#] (deref (state this#)))}
     (~'add [~'_ ~'x] (vswap! ~'a conj ~'x) true)
     (~'add [~'_ ~'i ~'x] (check-index ~'i (inc (count @~'a))) (vswap! ~'a vec-insert ~'i ~'x) nil)
     (~'addAll [~'_ ~'c] (let [n# (count @~'a)] (vswap! ~'a into ~'c) (not= n# (count @~'a))))
     (~'get [~'_ ~'i] (check-index ~'i (count @~'a)) (nth @~'a ~'i))
     (~'set [~'_ ~'i ~'x] (check-index ~'i (count @~'a)) (let [old# (nth @~'a ~'i)] (vswap! ~'a assoc ~'i ~'x) old#))
     (~'remove [~'_ ~'x]
      (if (integer? ~'x)
        (do (check-index ~'x (count @~'a)) (let [old# (nth @~'a ~'x)] (vswap! ~'a vec-remove ~'x) old#))
        (let [i# (.indexOf ^java.util.List @~'a ~'x)]
          (if (neg? i#) false (do (vswap! ~'a vec-remove i#) true)))))
     (~'removeIf [~'_ ~'p] (let [n# (count @~'a)] (vswap! ~'a #(vec (remove (fn [x#] (call-fn ~'p x#)) %))) (not= n# (count @~'a))))
     (~'size [~'_] (count @~'a))
     (~'count [~'_] (count @~'a))
     (~'isEmpty [~'_] (empty? @~'a))
     (~'clear [~'_] (vreset! ~'a []) nil)
     (~'contains [~'_ ~'x] (boolean (some #(= ~'x %) @~'a)))
     (~'indexOf [~'_ ~'x] (or (first (keep-indexed #(when (= ~'x %2) %1) @~'a)) -1))
     (~'lastIndexOf [~'_ ~'x] (or (last (keep-indexed #(when (= ~'x %2) %1) @~'a)) -1))
     (~'subList [~'_ ~'from ~'to] (new* ~vname (volatile! (subvec @~'a ~'from ~'to))))
     (~'sort [~'_ ~'cmp] (vswap! ~'a #(vec (if ~'cmp (sort (fn [x# y#] (call-fn ~'cmp x# y#)) %) (sort %)))) nil)
     (~'forEach [~'_ ~'f] (run! #(call-fn ~'f %) @~'a))
     (~'toArray [~'_] (object-array @~'a))
     (~'toArray [~'_ ~'_arr] (into-array (or (some-> (first @~'a) class) Object) @~'a))
     (~'iterator [~'_] (iterator* @~'a))
     (~'stream [~'_] (seq @~'a))
     (~'seq [~'_] (seq @~'a))
     (~'nth [~'_ ~'i] (nth @~'a ~'i))
     (~'toString [~'_] (join-str "[" @~'a "]"))
     (~'equals [~'_ ~'o] (and (instance? java.util.List ~'o) (= @~'a (vec ~'o))))
     (~'hashCode [~'_] (reduce #(unchecked-int (+ (unchecked-multiply-int 31 %1) (hash %2))) 1 @~'a))
     ~@extra))

(deflist ArrayList "java.util.ArrayList" [java.util.RandomAccess])

(deflist LinkedList "java.util.LinkedList" []
  (addFirst [_ x] (vswap! a #(into [x] %)) nil)
  (addLast [_ x] (vswap! a conj x) nil)
  (push [_ x] (vswap! a #(into [x] %)) nil)
  (offer [_ x] (vswap! a conj x) true)
  (getFirst [_] (if (seq @a) (first @a) (throw (java.util.NoSuchElementException.))))
  (getLast [_] (if (seq @a) (peek @a) (throw (java.util.NoSuchElementException.))))
  (peek [_] (first @a))
  (peekFirst [_] (first @a))
  (peekLast [_] (peek @a))
  (poll [_] (when-let [x (first @a)] (vswap! a subvec 1) x))
  (pollFirst [_] (when-let [x (first @a)] (vswap! a subvec 1) x))
  (pollLast [_] (when (seq @a) (let [x (peek @a)] (vswap! a pop) x)))
  (pop [_] (if (seq @a) (let [x (first @a)] (vswap! a subvec 1) x) (throw (java.util.NoSuchElementException.))))
  (removeFirst [_] (if (seq @a) (let [x (first @a)] (vswap! a subvec 1) x) (throw (java.util.NoSuchElementException.))))
  (removeLast [_] (if (seq @a) (let [x (peek @a)] (vswap! a pop) x) (throw (java.util.NoSuchElementException.)))))

(deflist ArrayDeque "java.util.ArrayDeque" []
  (addFirst [_ x] (vswap! a #(into [x] %)) nil)
  (addLast [_ x] (vswap! a conj x) nil)
  (push [_ x] (vswap! a #(into [x] %)) nil)
  (offer [_ x] (vswap! a conj x) true)
  (offerFirst [_ x] (vswap! a #(into [x] %)) true)
  (offerLast [_ x] (vswap! a conj x) true)
  (getFirst [_] (if (seq @a) (first @a) (throw (java.util.NoSuchElementException.))))
  (getLast [_] (if (seq @a) (peek @a) (throw (java.util.NoSuchElementException.))))
  (peek [_] (first @a))
  (peekFirst [_] (first @a))
  (peekLast [_] (peek @a))
  (poll [_] (when-let [x (first @a)] (vswap! a subvec 1) x))
  (pollFirst [_] (when-let [x (first @a)] (vswap! a subvec 1) x))
  (pollLast [_] (when (seq @a) (let [x (peek @a)] (vswap! a pop) x)))
  (pop [_] (if (seq @a) (let [x (first @a)] (vswap! a subvec 1) x) (throw (java.util.NoSuchElementException.))))
  (removeFirst [_] (if (seq @a) (let [x (first @a)] (vswap! a subvec 1) x) (throw (java.util.NoSuchElementException.))))
  (removeLast [_] (if (seq @a) (let [x (peek @a)] (vswap! a pop) x) (throw (java.util.NoSuchElementException.)))))

;; ---------------------------------------------------------------- maps
;; State: {:m map, :ks key order or nil}. LinkedHashMap and TreeMap keep
;; an order; HashMap iterates in the Clojure map's order.

(defn- map-keys [{:keys [m ks]}] (or ks (keys m)))

(defn- map-entries [st] (map (fn [k] (clojure.lang.MapEntry/create k (get (:m st) k))) (map-keys st)))

(defn- map-put [st k v]
  (-> st
      (assoc-in [:m k] v)
      (update :ks #(if (and % (not (contains? (:m st) k))) (conj % k) %))))

(defn- map-del [st k]
  (-> st
      (update :m dissoc k)
      (update :ks #(when % (vec (remove (fn [x] (= x k)) %))))))

(defmacro ^:private defmap [vname cname ordered?]
  `(defhost ~vname ~cname [~'st]
     {:ifaces [java.util.Map]
      :new (fn ([] (new* ~vname (volatile! {:m {} :ks ~(when ordered? [])})))
             ([x#] (new* ~vname (volatile! (reduce (fn [s# [k# v#]] (map-put s# k# v#))
                                                   {:m {} :ks ~(when ordered? [])}
                                                   (if (map? x#) x# (when (instance? java.util.Map x#) (seq x#)))))))
             ([x# _lf#] (new* ~vname (volatile! {:m {} :ks ~(when ordered? [])})))
             ([x# _lf# _ao#] (new* ~vname (volatile! {:m {} :ks ~(when ordered? [])}))))
      :as (fn [this#] (let [s# (deref (state this#))] (if (:ks s#) (apply array-map (mapcat identity (map-entries s#))) (:m s#))))}
     (~'put [~'_ ~'k ~'v] (let [old# (get (:m @~'st) ~'k)] (vswap! ~'st map-put ~'k ~'v) old#))
     (~'putAll [~'_ ~'m] (doseq [[k# v#] ~'m] (vswap! ~'st map-put k# v#)))
     (~'putIfAbsent [~'_ ~'k ~'v] (let [old# (get (:m @~'st) ~'k)] (when (nil? old#) (vswap! ~'st map-put ~'k ~'v)) old#))
     (~'get [~'_ ~'k] (get (:m @~'st) ~'k))
     (~'valAt [~'_ ~'k] (get (:m @~'st) ~'k))
     (~'valAt [~'_ ~'k ~'nf] (get (:m @~'st) ~'k ~'nf))
     (~'getOrDefault [~'_ ~'k ~'d] (get (:m @~'st) ~'k ~'d))
     (~'containsKey [~'_ ~'k] (contains? (:m @~'st) ~'k))
     (~'containsValue [~'_ ~'v] (boolean (some #(= ~'v %) (vals (:m @~'st)))))
     (~'remove [~'_ ~'k] (let [old# (get (:m @~'st) ~'k)] (vswap! ~'st map-del ~'k) old#))
     (~'computeIfAbsent [~'_ ~'k ~'f]
      (if-let [v# (get (:m @~'st) ~'k)]
        v#
        (let [v# (call-fn ~'f ~'k)] (when (some? v#) (vswap! ~'st map-put ~'k v#)) v#)))
     (~'computeIfPresent [~'_ ~'k ~'f]
      (when-let [v# (get (:m @~'st) ~'k)]
        (let [nv# (call-fn ~'f ~'k v#)] (if (nil? nv#) (vswap! ~'st map-del ~'k) (vswap! ~'st map-put ~'k nv#)) nv#)))
     (~'compute [~'_ ~'k ~'f]
      (let [nv# (call-fn ~'f ~'k (get (:m @~'st) ~'k))] (if (nil? nv#) (vswap! ~'st map-del ~'k) (vswap! ~'st map-put ~'k nv#)) nv#))
     (~'merge [~'_ ~'k ~'v ~'f]
      (let [old# (get (:m @~'st) ~'k)
            nv# (if (nil? old#) ~'v (call-fn ~'f old# ~'v))]
        (if (nil? nv#) (vswap! ~'st map-del ~'k) (vswap! ~'st map-put ~'k nv#))
        nv#))
     (~'size [~'_] (count (:m @~'st)))
     (~'count [~'_] (count (:m @~'st)))
     (~'isEmpty [~'_] (empty? (:m @~'st)))
     (~'clear [~'_] (vreset! ~'st {:m {} :ks ~(when ordered? [])}) nil)
     (~'keySet [~'_] (set (map-keys @~'st)))
     (~'values [~'_] (mapv #(get (:m @~'st) %) (map-keys @~'st)))
     (~'entrySet [~'_] (set (map-entries @~'st)))
     (~'forEach [~'_ ~'f] (doseq [[k# v#] (map-entries @~'st)] (call-fn ~'f k# v#)))
     (~'seq [~'_] (seq (map-entries @~'st)))
     (~'iterator [~'_] (iterator* (map-entries @~'st)))
     (~'toString [~'_] (join-str "{" (map (fn [[k# v#]] (str k# "=" v#)) (map-entries @~'st)) "}"))
     (~'equals [~'_ ~'o] (and (instance? java.util.Map ~'o) (= (:m @~'st) (into {} ~'o))))
     (~'hashCode [~'_] (reduce + 0 (map (fn [[k# v#]] (bit-xor (hash k#) (hash v#))) (:m @~'st))))))

(defmap HashMap "java.util.HashMap" false)
(defmap ConcurrentHashMap "java.util.concurrent.ConcurrentHashMap" false)

;; ---------------------------------------------------------------- sets

(defmacro ^:private defset [vname cname ordered?]
  `(defhost ~vname ~cname [~'st]
     {:ifaces [java.util.Set java.util.Collection java.lang.Iterable]
      :new (fn ([] (new* ~vname (volatile! {:m {} :ks ~(when ordered? [])})))
             ([x#] (new* ~vname (volatile! (reduce (fn [s# k#] (map-put s# k# true))
                                                   {:m {} :ks ~(when ordered? [])}
                                                   (when-not (number? x#) x#))))))
      :as (fn [this#] (set (map-keys (deref (state this#)))))}
     (~'add [~'_ ~'x] (if (contains? (:m @~'st) ~'x) false (do (vswap! ~'st map-put ~'x true) true)))
     (~'addAll [~'_ ~'c] (let [n# (count (:m @~'st))] (doseq [x# ~'c] (vswap! ~'st map-put x# true)) (not= n# (count (:m @~'st)))))
     (~'contains [~'_ ~'x] (contains? (:m @~'st) ~'x))
     (~'remove [~'_ ~'x] (if (contains? (:m @~'st) ~'x) (do (vswap! ~'st map-del ~'x) true) false))
     (~'size [~'_] (count (:m @~'st)))
     (~'count [~'_] (count (:m @~'st)))
     (~'isEmpty [~'_] (empty? (:m @~'st)))
     (~'clear [~'_] (vreset! ~'st {:m {} :ks ~(when ordered? [])}) nil)
     (~'forEach [~'_ ~'f] (run! #(call-fn ~'f %) (map-keys @~'st)))
     (~'seq [~'_] (seq (map-keys @~'st)))
     (~'iterator [~'_] (iterator* (map-keys @~'st)))
     (~'stream [~'_] (seq (map-keys @~'st)))
     (~'toArray [~'_] (object-array (map-keys @~'st)))
     (~'toString [~'_] (join-str "[" (map-keys @~'st) "]"))
     (~'equals [~'_ ~'o] (and (instance? java.util.Set ~'o) (= (set (keys (:m @~'st))) (set ~'o))))
     (~'hashCode [~'_] (reduce + 0 (map hash (keys (:m @~'st)))))))

(defset HashSet "java.util.HashSet" false)
(defset LinkedHashSet "java.util.LinkedHashSet" true)

;; ---------------------------------------------------------------- byte streams

(defn- signed-byte [n] (let [b (bit-and (long n) 0xff)] (if (> b 127) (- b 256) b)))

(defhost InputStream "java.io.InputStream" [] {:ifaces [java.io.Closeable]})
(defhost OutputStream "java.io.OutputStream" [] {:ifaces [java.io.Closeable]})

(defn- write-bytes [buf b off len]
  (vswap! buf into (map signed-byte) (take len (drop off (seq b)))))

(defn- utf8 [bs] (String. (byte-array bs)))

(defhost ByteArrayOutputStream "java.io.ByteArrayOutputStream" [buf]
  {:super OutputStream
   :ifaces [java.io.Closeable]
   :new (fn ([] (new* ByteArrayOutputStream (volatile! []))) ([_n] (new* ByteArrayOutputStream (volatile! []))))}
  (write [_ b] (if (integer? b) (vswap! buf conj (signed-byte b)) (write-bytes buf b 0 (alength b))) nil)
  (write [_ b off len] (write-bytes buf b off len) nil)
  (writeBytes [_ b] (write-bytes buf b 0 (alength b)) nil)
  (writeTo [_ out] (.write out (byte-array @buf)) nil)
  (toByteArray [_] (byte-array @buf))
  (toString [_] (utf8 @buf))
  (toString [_ _charset] (utf8 @buf))
  (size [_] (count @buf))
  (reset [_] (vreset! buf []) nil)
  (flush [_] nil)
  (close [_] nil))

(defn- read-into [bs pos arr off len]
  (let [avail (- (count bs) @pos)]
    (cond (zero? len) 0
          (<= avail 0) -1
          :else (let [n (min len avail)]
                  (dotimes [i n] (aset-byte arr (+ off i) (nth bs (+ @pos i))))
                  (vswap! pos + n)
                  n))))

(defn- input-methods
  "The reads of a stream over bs (a form over this's fields) with its read
  position pos."
  [bs]
  `[(~'read [~'_] (let [bs# ~bs] (if (< @~'pos (count bs#)) (let [b# (nth bs# @~'pos)] (vswap! ~'pos inc) (bit-and b# 0xff)) -1)))
    (~'read [~'_ ~'arr] (read-into ~bs ~'pos ~'arr 0 (alength ~'arr)))
    (~'read [~'_ ~'arr ~'off ~'len] (read-into ~bs ~'pos ~'arr ~'off ~'len))
    (~'readAllBytes [~'_] (let [bs# ~bs r# (subvec bs# (min @~'pos (count bs#)))] (vreset! ~'pos (count bs#)) (byte-array r#)))
    (~'readNBytes [~'_ ~'n] (let [bs# ~bs e# (min (count bs#) (+ @~'pos ~'n)) r# (subvec bs# (min @~'pos e#) e#)] (vreset! ~'pos e#) (byte-array r#)))
    (~'available [~'_] (max 0 (- (count ~bs) @~'pos)))
    (~'skip [~'_ ~'n] (let [k# (max 0 (min ~'n (- (count ~bs) @~'pos)))] (vswap! ~'pos + k#) k#))
    (~'transferTo [~'_ ~'out] (let [bs# ~bs r# (subvec bs# (min @~'pos (count bs#)))] (vreset! ~'pos (count bs#)) (.write ~'out (byte-array r#)) (count r#)))
    (~'close [~'_] nil)])

(defmacro ^:private definput [vname cname fields opts bs & more]
  `(defhost ~vname ~cname ~fields ~opts ~@(input-methods bs) ~@more))

(definput ByteArrayInputStream "java.io.ByteArrayInputStream" [bs pos mark]
  {:super InputStream
   :ifaces [java.io.Closeable]
   :new (fn ([arr] (new* ByteArrayInputStream (vec arr) (volatile! 0) (volatile! 0)))
          ([arr off len] (new* ByteArrayInputStream (vec (take (+ off len) arr)) (volatile! off) (volatile! off))))}
  bs
  (markSupported [_] true)
  (mark [_ _limit] (vreset! mark @pos) nil)
  (reset [_] (vreset! pos @mark) nil))

;; A pipe: the output stream's buffer, which the input stream reads.
(defhost PipedOutputStream "java.io.PipedOutputStream" [buf]
  {:super OutputStream
   :ifaces [java.io.Closeable]
   :new (fn ([] (new* PipedOutputStream (volatile! [])))
          ([in] (let [o (new* PipedOutputStream (volatile! []))] (.connect in o) o)))}
  (write [_ b] (if (integer? b) (vswap! buf conj (signed-byte b)) (write-bytes buf b 0 (alength b))) nil)
  (write [_ b off len] (write-bytes buf b off len) nil)
  (flush [_] nil)
  (close [_] nil))

(definput PipedInputStream "java.io.PipedInputStream" [src pos]
  {:super InputStream
   :ifaces [java.io.Closeable]
   :new (fn ([] (new* PipedInputStream (volatile! nil) (volatile! 0)))
          ([out] (new* PipedInputStream (volatile! (fastbb.impl/field* out 0)) (volatile! 0)))
          ([out _size] (new* PipedInputStream (volatile! (fastbb.impl/field* out 0)) (volatile! 0))))}
  (if-let [b @src] @b [])
  (connect [_ out] (vreset! src (fastbb.impl/field* out 0)) nil))
