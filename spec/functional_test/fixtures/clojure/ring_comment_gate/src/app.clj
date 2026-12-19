(ns app
  (:require [ring.adapter.jetty :as jetty]))

; compojure.core only mentioned in a comment must not exclude Ring detection.
(defn handler [request]
  (if (= "/health" (:uri request))
    {:status 200}
    {:status 404}))
