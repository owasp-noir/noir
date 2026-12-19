(ns example.routes
  (:require [compojure.core :as cp]))

(cp/GET "/good" [] "ok")
(client/get "/remote-path" {})
(client/context "/remote" [] (cp/GET "/nested" [] "not a route"))
