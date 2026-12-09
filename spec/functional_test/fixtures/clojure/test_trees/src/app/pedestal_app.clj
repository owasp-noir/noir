(ns app.pedestal-app
  (:require [io.pedestal.http.route.definition.table :as table]))

(defn live-handler [_request] {:status 200 :body "ok"})

(def routes
  (table/table-routes
    [["/pedestal-live" :get live-handler :route-name :live]]))

;; These forms are not evaluated route tables.
(def quoted-routes
  (quote (table/table-routes [["/quoted-pedestal-form" :get live-handler]])))
(def syntax-quoted-routes
  `(table/table-routes [["/quoted-pedestal-syntax" :get live-handler]]))
