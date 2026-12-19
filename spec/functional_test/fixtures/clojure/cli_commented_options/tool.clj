(ns tool
  (:require [clojure.tools.cli :refer [parse-opts]]))

(def cli-options
  [["-a" "--active"] ; ["-f" "--false"]
   ])

(defn -main [& args]
  (parse-opts args cli-options))
