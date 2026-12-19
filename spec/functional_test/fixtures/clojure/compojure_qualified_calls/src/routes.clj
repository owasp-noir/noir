(ns example.routes
  (:require [compojure.core :refer [GET] :as cp]))

(cp/GET "/good" [] "ok")
(client/get "/remote-path" {})
