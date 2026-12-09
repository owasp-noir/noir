(ns app.compojure-app
  (:require [compojure.core :refer [context defroutes GET]]))

(defroutes app-routes
  (context "/api" [] mounted-routes)
  (GET "/compojure-live" [] "ok"))

(defroutes mounted-routes
  (GET "/compojure-mounted-live" [] "ok"))

;; These are data and documentation, not active route declarations.
(def route-examples
  '(do
     (defroutes quoted-routes
       (GET "/quoted-compojure-defroutes" [] ""))
     (context "/quoted-compojure-context" [] mounted-routes)
     mounted-routes))
(def route-example-text "(context \"/quoted-compojure-string\" [] mounted-routes)")
