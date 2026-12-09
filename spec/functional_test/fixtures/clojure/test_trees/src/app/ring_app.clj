(ns app.ring-app
  (:require [ring.adapter.jetty :as jetty]))

(defn handler [req]
  (case [(:request-method req) (:uri req)]
    [:get "/ring-live"] {:status 200 :body "ok"}
    {:status 404})
  (quote
    (case [(:request-method req) (:uri req)]
      [:get "/quoted-ring-form"] {:status 200 :body "not served"}))
  `(case [(:request-method req) (:uri req)]
     [:get "/quoted-ring-syntax"] {:status 200 :body "not served"}))
