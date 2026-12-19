(ns example.routes
  (:require [compojure.core :as cp]))

(cp/GET "/good" [] "ok")
(client/get "/remote-path" {})
