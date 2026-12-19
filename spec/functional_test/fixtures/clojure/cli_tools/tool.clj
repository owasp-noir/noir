(ns tool.core
  (:require [clojure.tools.cli :refer [parse-opts]]))

(def cli-options
  [["-p" "--port PORT" "Port number"]
   ["-v" "--verbose"]
   ["-d" "--debug" "The text --phantom is not an option."]])

(defn -main [& args]
  (let [{:keys [options]} (parse-opts args cli-options)
        token (System/getenv "API_TOKEN")]
    [options token]))

(def documentation ":command \"fake\" :option \"ghost\" (System/getenv \"DOC_SECRET\") (nth args 4) [\"--phantom\"]")
