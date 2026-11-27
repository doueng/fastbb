;; cheshire.generate: custom encoders. An encoder here is (fn [obj opts])
;; returning a value cheshire can encode, or the cheshire form (fn [obj
;; generator]) writing through the generator's writeString and friends.
(ns cheshire.generate
  (:require [cheshire.core :as core]))

(defn encode-str [obj _jg] (str obj))
(defn encode-number [obj _jg] obj)
(defn encode-seq [obj _jg] (seq obj))
(defn encode-map [obj _jg] (into {} obj))
(defn encode-symbol [obj _jg] (str obj))
(defn encode-nil [_ _jg] nil)
(defn encode-bool [obj _jg] (boolean obj))
(defn encode-date [obj _jg] (str (.toInstant obj)))
(defn encode-uuid [obj _jg] (str obj))

(defn add-encoder
  "Provide an encoder for a type not handled by cheshire. Here the encoder
  returns the value to encode in place of the object."
  [cls encoder]
  (swap! core/encoders assoc cls encoder))

(defn remove-encoder [cls] (swap! core/encoders dissoc cls))
