# Build-time syntax highlighting via Neovim's TOhtml and runtime/syntax/ecl.vim.

(def- script-path
  (let [parts (string/split "/" (or (dyn :current-file) "."))]
    (if (> (length parts) 1)
      (string (string/join (array/slice parts 0 -2) "/") "/highlight.lua")
      "highlight.lua")))

(def- unescape-peg
  (peg/compile
    ~(% (any (+ (* "&lt;" (constant "<"))
                (* "&gt;" (constant ">"))
                (* "&quot;" (constant "\""))
                (* "&#39;" (constant "'"))
                (* "&#x27;" (constant "'"))
                (* "&apos;" (constant "'"))
                (* "&amp;" (constant "&"))
                '1)))))

(def- plain-langs {"" true "text" true "plain" true "txt" true})

(defn code
  "Highlight a source snippet for `lang` and return its inner HTML spans."
  [lang source]
  (def env (merge (os/environ)
                  {"NVIM_LOG_FILE" (or (os/getenv "NVIM_LOG_FILE") "/dev/null")
                   :in :pipe
                   :out :pipe
                   :err :pipe}))
  (def proc (os/spawn ["nvim" "--headless" "--clean" "--noplugin"
                       "-l" script-path (string/ascii-lower (or lang ""))]
                      :pe env))
  (def [_ out err]
    (ev/gather
      (do (:write (proc :in) (string source)) (:close (proc :in)))
      (let [s (:read (proc :out) :all)] (:close (proc :out)) (string (or s "")))
      (let [s (:read (proc :err) :all)] (:close (proc :err)) (string (or s "")))))
  (def status (:wait proc))
  (unless (= status 0)
    (errorf "nvim highlight failed (exit %d): %s" status err))
  out)

(def- code-block-peg
  (peg/compile
    ~{:ws (any (set " \t\r\n"))
      :lang (some (range "09" "AZ" "az" "--" "__" "++"))
      :open (* (<- (* "<pre" (any (if-not ">" 1)) ">" :ws "<code" :ws "class="))
               (+ (* (<- "\"") (<- (? "language-")) (<- :lang) (<- "\""))
                  (* (<- "'") (<- (? "language-")) (<- :lang) (<- "'")))
               (<- (* (any (if-not ">" 1)) ">")))
      :block (cmt (* :open (<- (any (if-not "</code>" 1))) (<- (* "</code>" :ws "</pre>")))
                  ,(fn [pre q1 pfx lang q2 end body close]
                     {:open (string pre q1 pfx lang q2 end)
                      :lang (string/ascii-lower lang)
                      :body body
                      :close close}))
      :main (any (+ :block (<- (some (if-not "<pre" 1))) (<- "<pre")))}))

(defn html
  "Highlight all <pre><code class=\"language-...\"> blocks in an HTML string."
  [html-str]
  (def parts (peg/match code-block-peg (string html-str)))
  (unless parts (break (string html-str)))
  (string/join
    (map (fn [part]
           (if (string? part)
             part
             (let [{:open open :lang lang :body body :close close} part]
               (if (plain-langs lang)
                 (string open body close)
                 (string open (code lang (in (peg/match unescape-peg body) 0)) close)))))
         parts)))
