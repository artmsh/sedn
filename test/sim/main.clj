(ns sim.main
  "Random simulation of sedn beside a model of docs/GUIDE.md.

    bb -cp test -m sim.main PATH-TO-SEDN      (zig build sim)

  SIM_SEED    the seed (default 1)
  SIM_COUNT   documents (default 100); as many calls of the hook, half as many of -i and --check
  SIM_CASE    run only document case N of the seed and print it
  SIM_SHRINK  failures to make small per class (default 1; 0: none)
  SIM_LONG    larger kill, writer and temporary file runs; SIM_DISK also mounts a small full disk

  Prints a line per check: ok NAME, or FAIL NAME with the seed and the smallest failing case.
  Exit 1 when one fails."
  (:require [clojure.java.io :as io]
            [clojure.string :as str]
            [sim.docs :as docs]
            [sim.files :as files]
            [sim.model :as model])
  (:import [java.nio.file Files]
           [java.nio.file.attribute FileAttribute]))

(def checks
  "What is checked, and the classes of failure that belong to each check."
  [["a program gives the model's values" #{:value :order :exit}]
   ["output is EDN, a refusal is a message and exit 2" #{:invalid-output :error-output :crash}]
   ["comments, discards and layout stay as the layout rules say"
    #{:comment-lost :gap-changed :line-left :share-left :added-off-line :added-separator :closer-moved :opener-changed
      :prefix-changed :literal-changed :respelled :bare-newline}]
   ["a program that changes nothing gives the same bytes" #{:noop-changed}]
   ["one program is its ops run one by one" #{:steps-differ}]
   ["stdin, -f, -i and -r agree" #{:f-differs :i-differs :raw-differs}]
   ["--check and edits of broken text agree with clojure.edn" #{:check-refuses :check-accepts :edit-refuses :check-position}]
   ["no write leaves two equal keys" #{:twin}]
   ["-i on several files, links, modes and refused files"
    #{:files-crash :files-exit :files-silent :files-left-over :files-text :files-rewritten :files-mode :link-replaced}]
   ["--check on several files" #{:check-exit :check-report}]
   ["kill -9 during -i leaves old or new bytes" #{:kill-setup :kill-torn :kill-stale}]
   ["stale temporary files" #{:stale-refused}]
   ["two writers and a reader" #{:writers-exit :writers-torn :reader-torn}]
   ["no room, closed stdout" #{:no-room :closed-stdout :full-disk}]
   ["the hook decides as its rules say" #{:hook-decision :hook-exit :hook-json :hook-reason :hook-position :hook-commands}]
   ["the simulator itself" #{:simulator-broke}]])

(defn- check-of [f]
  (let [c (:class f) c (if (vector? c) (first c) c)]
    (or (some (fn [[title cs]] (when (cs c) title)) checks) "the simulator itself")))

(defn- env [k default] (or (some-> (System/getenv k) str/trim not-empty parse-long) default))

(defn- pool
  "f of every task, on some threads with a scratch directory each. An exception is a failure."
  [sedn seen fails tasks f]
  (let [k (atom -1) tasks (vec tasks)
        work (fn []
               (let [dir (io/file (str (Files/createTempDirectory "sedn-sim" (make-array FileAttribute 0))))]
                 (binding [docs/*sedn* sedn docs/*dir* dir docs/*cache* (atom {}) model/*seen* seen]
                   (loop []
                     (let [i (swap! k inc)]
                       (when (< i (count tasks))
                         (reset! docs/*cache* {})
                         (try (f (nth tasks i))
                              (catch Throwable t
                                (swap! fails conj {:class :simulator-broke :at (nth tasks i) :got (str t " " (ex-data t))})))
                         (recur)))))
                 (run! io/delete-file (reverse (file-seq dir)))))]
    (run! deref (mapv (fn [_] (future (work))) (range (max 2 (dec (.availableProcessors (Runtime/getRuntime)))))))))

(defn- features [doc]
  (for [[k re] {"comment" #";" "discard" #"#_" "metadata" #"\^" "tag" #"#[a-z]" "#:ns map" #"#:" "CRLF" #"\r\n" "comma" #","
                "several lines" #"\n\s*\S"} :when (re-find re doc)]
    [:doc k]))

(defn- table [title rows]
  (println (str "\n" title))
  (doseq [r (partition-all 6 (sort-by (comp - val) rows))]
    (println (str "  " (str/join "   " (map (fn [[k n]] (str (if (keyword? k) (name k) k) " " n)) r))))))

(defn- show [f]
  (let [c (:c f) cut #(let [s (if (string? %) (pr-str %) (pr-str %))] (if (< 300 (count s)) (str (subs s 0 300) "...") s))]
    (if c
      (do (println "     document" (pr-str (if (= :broken (:at f)) (:broken c) (:doc c))))
          (when (and (:ops c) (not= :broken (:at f))) (println "     program " (str/join " " (:ops c))))
          (when (:bind c) (println "     bound   " (pr-str (:bind c)))))
      (println "     at      " (cut (:at f))))
    (println "     expected" (cut (:want f)))
    (println "     seen    " (cut (:got f)))
    (when (:i f) (println (str "     repeat   SIM_CASE=" (:i f))))))

(defn- size [f] (count (pr-str (select-keys (:c f) [:doc :ops :broken]) (:at f))))

(defn- run-documents [sedn seed n seen fails]
  (pool sedn seen fails (range n)
        (fn [i]
          (let [c (docs/make-case seed i) fs (docs/judge c) keep! #(swap! fails conj (merge {:c c :i i} %))]
            (when-not fs (throw (ex-info "the generator made a document that is not EDN" {:doc (:doc c)})))
            (swap! seen update [:forms (count (docs/strict (:doc c)))] (fnil inc 0))
            (swap! seen update [:ops-in-program (count (:ops c))] (fnil inc 0))
            (doseq [k (features (:doc c))] (swap! seen update k (fnil inc 0)))
            (doseq [f fs] (keep! (assoc f :name (docs/attribute c f))))
            (run! keep! (docs/judge-broken c))
            (when (:twins c) (run! keep! (docs/judge-twins (:twins c))))))))

(defn- run-files [sedn seed n size seen fails]
  (let [note! (fn [r] (swap! seen #(merge-with + % (:seen r))) (swap! fails into (:fails r)))
        one-offs (files/one-offs seed size)]
    (pool sedn seen fails (concat (map (fn [i] [:hook i]) (range n)) (map (fn [i] [:files i]) (range (quot n 2))) (map (fn [i] [:check i]) (range (quot n 2))))
          (fn [[k i]] (note! ((case k :files files/files-case :check files/check-case :hook files/hook-case) seed i))))
    ;; alone, since they are about timing
    (doseq [one one-offs] (binding [docs/*sedn* sedn] (note! (one))))))

(defn- shrunk
  "The failures to show: n of each class, those of machine 1 made small."
  [sedn n fails]
  (let [out (atom []) small? #(and (:c %) (:i %) (not (contains? #{:broken :twins} (:at %))))
        chosen (mapcat #(take n (sort-by size %)) (vals (group-by (juxt :class :name) fails)))]
    (pool sedn nil out (filter small? chosen)
          (fn [f] (let [[c f2] (try (docs/shrink (:c f) f (:name f) 400)
                                    (catch Throwable t (println "not made smaller:" (str t)) [(:c f) f]))]
                    (swap! out conj (assoc f2 :name (:name f) :c c :i (:i f))))))
    (concat @out (remove small? chosen))))

(defn- report
  "A line per check, with the smallest case of each class that failed."
  [seed fails small]
  (let [by (group-by check-of fails) small (group-by check-of small) open (into {} (map (fn [[id title]] [id title]) docs/open-gaps))]
    (doseq [[title] checks ]
      (if-let [fs (by title)]
        (do (println (str "FAIL sim: " title " (" (count fs) " failures, seed " seed ")"))
            (doseq [f (small title)]
              (println (str "   " (:class f) (when-let [n (:name f)] (str ", open gap " (name n) ": " (open n)))))
              (show f)))
        (println (str "ok sim: " title))))))

(defn -main [sedn]
  (let [seed (env "SIM_SEED" 1) n (env "SIM_COUNT" 100) shrink (env "SIM_SHRINK" 1) size (cond (System/getenv "SIM_LONG") :long (< n 1000) :small :else :usual)
        only (env "SIM_CASE" nil) sedn (.getAbsolutePath (io/file sedn))
        seen (atom {}) fails (atom []) t0 (System/currentTimeMillis)]
    (if only
      (pool sedn seen fails [only]
            (fn [i] (let [c (docs/make-case seed i) fs (docs/judge c)]
                      (println "document\n" (:doc c)) (println "program\n" (str/join "\n " (:ops c)) (or (:bind c) ""))
                      (doseq [f (concat (map #(assoc % :name (docs/attribute c %)) fs) (docs/judge-broken c) (when (:twins c) (docs/judge-twins (:twins c))))]
                        (swap! fails conj f)
                        (println (:class f) (:name f) "at" (:at f)) (show (merge {:c c} f))))))
      (do
        (run-documents sedn seed n seen fails)
        (run-files sedn seed n size seen fails)
        (let [group (fn [k] (into {} (keep (fn [[[a b] v]] (when (= a k) [b v]))) @seen))]
          (println (str "seed " seed ", " n " documents, " @docs/runs " runs of sedn, " (- (System/currentTimeMillis) t0) " ms"))
          (table "documents that hold" (group :doc))
          (table "top-level forms" (group :forms))
          (table "ops in a program" (group :ops-in-program))
          (table "path segments met" (group :path))
          (table "op outcomes" (into {} (keep (fn [[[a b c] v]] (when (= a :outcome) [(str b ": " (name c)) v]))) @seen))
          (table "functions" (group :fn))
          (table "lenses" (group :lens))
          (table "not compared, the docs do not say" (group :unsaid))
          (table "excused by a documented limit of clz-reader" @docs/limits)
          (table "files" (into {} (keep (fn [[[a b] v]] (when (#{:kind :files :file :check :kill :stale :writers :no-room :disk} a) [(str (name a) ": " (if (keyword? b) (name b) b)) v]))) @seen))
          (table "hook" (merge (group :hook) (group :hook-file))))
        (println)
        (report seed @fails (if (pos? shrink) (shrunk sedn shrink @fails) (take 5 @fails)))
        (println (str "seed " seed ", " n " documents, " @docs/runs " runs of sedn: "
                      (if (empty? @fails) "all passed" (str (count (distinct (map (juxt :class :name) @fails))) " failing classes, "
                                                            (count (remove :name @fails)) " failures that are not an open gap"))))))
    (shutdown-agents)
    (System/exit (if (empty? @fails) 0 1))))
