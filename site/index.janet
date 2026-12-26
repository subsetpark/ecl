(import ./highlight :as hl)

(bagatto/set-defaults! {:attrs bagatto/parse-mago})
(bagatto/set-output-dir! "./site")

(defn renderer
  [key path &opt i]
  (fn
    [site &opt item]
    (let [obj (if i item site)]
      (-> (bagatto/render
            "/temple/layout"
            site
            {key (get-in obj path)
             :title (obj :title)})
          hl/html))))

(defn make-path
  [prefix slug]
  (string
    (path/join ;prefix slug)
    ".html"))

(defn format-index-entry
  [{:slug slug :prefix prefix :title title}]
  (string/format "<li><a href=\"%s\">%s</a></li>"
                 (make-path prefix slug)
                 title))

(def data {:meta {:src "./ecl.jdn"
                  :attrs bagatto/parse-jdn}
           :assets {:src (bagatto/slurp-* "./assets/*")}
           :home {:src "./content/home.md"}
           :getting-started {:src "./content/getting-started.md"}
           :docs {:src (bagatto/slurp-* "./docs/*")}})

(def site {:index {:dest "index.html"
                   :out (renderer :markdown [:home :contents])}
           :getting-started {:dest "getting-started.html"
                             :out (renderer :markdown [:getting-started :contents])}
           :docs {:dest "docs.html"
                  :out (renderer :index [:docs])}
           :docs-pages {:each :docs
                        :dest (bagatto/%p "docs" '%i :slug '% ".html")
                        :out (renderer :markdown [:body] true)}
           :assets {:each :assets
                    :dest (bagatto/path-copier "assets")}})
