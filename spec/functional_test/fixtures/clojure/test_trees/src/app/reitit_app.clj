(ns app.reitit-app
  (:require [reitit.ring :as ring]))

(def app
  (ring/ring-handler
    (ring/router
      [["/reitit-live" {:get {:handler (fn [_] {:status 200 :body "ok"})}}]])))

;; Quoted route forms are not routers that the application serves.
(def quoted-router
  (quote (ring/router [["/quoted-reitit-form" {:get {:handler identity}}]])))
(def syntax-quoted-router
  `(ring/router [["/quoted-reitit-syntax" {:get {:handler identity}}]]))
