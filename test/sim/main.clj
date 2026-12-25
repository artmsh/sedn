(ns sim.main
  "Random simulation of sedn beside a model of docs/GUIDE.md.

    bb -cp test -m sim.main PATH-TO-SEDN      (zig build sim)

  SIM_SEED    the seed (default 1)
  SIM_COUNT   documents (default 250); a third as many calls of -i and of the hook
  SIM_CASE    run only document case N of the seed and print it
  SIM_SHRINK  failures without a name to make small per class (default 1; 0: none, names included)
  SIM_LONG    larger kill, writer and temporary file runs; SIM_DISK also mounts a small full disk

  Exit 1 when a case fails, also in a class that has a name: a name says which gap of dk 2195 a
  failure belongs to, not that it is accepted."
  (:require [clojure.java.io :as io]
            [clojure.string :as str]
            [sim.docs :as docs]
            [sim.files :as files]
            [sim.model :as model])
  (:import [java.nio.file Files]
           [java.nio.file.attribute FileAttribute]))

(def gaps
  "The failing classes that are known, by name."
  [[:SIM-1 "merge, conj and into lose the namespace of a #:ns{...} argument"]
   [:SIM-2 "first and last of a map give a key and a value, not an entry"]
   [:SIM-3 "into a vector, list or set adds a map whole, not its entries"]
   [:SIM-4 "a symbol, keyword or character outside ASCII is refused"]
   [:SIM-5 "sort does not follow Clojure's order (mixed numbers, vectors, namespaced names, nil)"]
   [:SIM-6 "str of a character gives its spelling"]
   [:SIM-7 "arithmetic on octal, hexadecimal and over-long integers gives a wrong number"]
   [:SIM-8 "a float overflow is written as the symbol inf"]
   [:SIM-9 "a colon inside a token splits it in two"]
   [:SIM-10 "keys of #:ns{...} lose the namespace"]
   [:SIM-11 "a nil result where nothing was is not written"]
   [:SIM-12 "a path segment that cannot name anything is an error in get-in and dissoc-in"]
   [:SIM-13 "after delete of every form, later ops do not see an empty document"]
   [:SIM-14 "count, first, last and into refuse a string"]
   [:SIM-15 "keys and vals of {} give [], not nil"]
   [:SIM-16 "a CRLF file gets bare newlines"]
   [:SIM-17 "a character literal takes a ; or \" that follows it into the token"]
   [:SIM-18 "a new last entry removes the blank line before the closer"]
   [:SIM-19 "merge of {} onto nothing writes nothing"]
   [:SIM-20 "one program indents a new entry otherwise than one run per op"]
   [:SIM-21 "a lone carriage return does not end a comment"]
   [:SIM-22 "--check disagrees with clojure.edn on metadata, tags, #: and 1#"]
   [:SIM-23 "conj of nil onto a map is an error"]
   [:SIM-24 "a value written after a final discard joins its last token"]
   [:SIM-25 "a program can write Clojure-only syntax into the file"]
   [:SIM-26 "keys and members that the reader calls equal are written and pass --check"]
   [:SIM-27 "conj and into onto a list copy the comment before its first element"]
   [:SIM-28 "-i replaces a dangling symlink with a regular file"]
   [:SIM-31 "the hook's reason is a list of numbers when it quotes a byte outside ASCII"]
   [:SIM-32 "the hook passes an Edit that creates a file that is not EDN"]
   [:SIM-33 "-i is refused when a stale temporary file has the name it would use"]
   [:DK-1325 "known before: dk 1325"]])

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
            (doseq [f fs] (keep! (assoc f :name (docs/attribute c f fs))))
            (run! keep! (docs/judge-broken c))
            (when (:twins c) (run! keep! (docs/judge-twins (:twins c))))))))

(defn- run-files [sedn seed n long? seen fails]
  (let [note! (fn [r] (swap! seen #(merge-with + % (:seen r)))
                (swap! fails into (map #(assoc % :name (or (:name %) ({:link-replaced :SIM-28 :stale-refused :SIM-33} (:class %)))) (:fails r))))]
    (pool sedn seen fails (concat (map (fn [i] [:files i]) (range n)) (map (fn [i] [:hook i]) (range n))
                                  (map-indexed (fn [i _] [:one i]) (files/one-offs seed long?)))
          (fn [[k i]]
            (note! (case k :files (files/files-case seed i) :hook (files/hook-case seed i)
                         :one ((nth (files/one-offs seed long?) i))))))))

(defn- shrunk
  "The failures to show: n of each class without a name and one of each name, both made small."
  [sedn n fails]
  (let [out (atom []) docs? #(and (:c %) (not (contains? #{:broken :twins} (:at %))))
        smallest (fn [k fs] (take k (sort-by size fs)))
        chosen (concat (mapcat #(smallest n %) (vals (group-by :class (filter docs? (remove :name fails)))))
                       (mapcat #(smallest 1 %) (vals (group-by :name (filter #(and (docs? %) (:name %) (not= :several (:name %))) fails)))))]
    (pool sedn nil (atom []) chosen
          (fn [f] (let [[c f2] (docs/shrink (:c f) f (:name f) (if (:name f) 120 500))]
                    (swap! out conj (assoc f2 :name (:name f) :c c :i (:i f))))))
    (concat @out (remove docs? fails))))

(defn- report-gaps [fails small]
  (let [by (group-by :name fails) small (group-by :name small)]
    (doseq [[id title] gaps :let [fs (by id)] :when (seq fs)]
      (println (str "\nFAIL " (name id) " " title " (" (count fs) ")"))
      (show (first (sort-by size (or (small id) fs)))))
    (when-let [fs (by :several)]
      (println (str "\nFAIL more than one of the above at once (" (count fs) ")")))))

(defn -main [sedn]
  (let [seed (env "SIM_SEED" 1) n (env "SIM_COUNT" 250) shrink (env "SIM_SHRINK" 1) long? (some? (System/getenv "SIM_LONG"))
        only (env "SIM_CASE" nil) sedn (.getAbsolutePath (io/file sedn))
        seen (atom {}) fails (atom []) t0 (System/currentTimeMillis)]
    (if only
      (pool sedn seen fails [only]
            (fn [i] (let [c (docs/make-case seed i) fs (docs/judge c)]
                      (println "document\n" (:doc c)) (println "program\n" (str/join "\n " (:ops c)) (or (:bind c) ""))
                      (doseq [f (concat (map #(assoc % :name (docs/attribute c % fs)) fs) (docs/judge-broken c))]
                        (println (:class f) (:name f) "at" (:at f)) (show (merge {:c c} f))))))
      (do
        (run-documents sedn seed n seen fails)
        (run-files sedn seed (quot n 3) long? seen fails)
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
          (table "excused by a documented limit" @docs/limits)
          (table "files" (into {} (keep (fn [[[a b] v]] (when (#{:kind :files :file :kill :stale :writers :no-room :disk} a) [(str (name a) ": " (if (keyword? b) (name b) b)) v]))) @seen))
          (table "hook" (merge (group :hook) (group :hook-file))))
        (let [small (if (pos? shrink) (shrunk sedn shrink @fails) @fails)]
          (report-gaps @fails small)
          (doseq [f (remove :name small)]
            (println (str "\nFAIL without a name: " (:class f)))
            (show f)))
        (println (str "\n" (if (empty? @fails) "all passed" (str (count (distinct (map #(or (:name %) (:class %)) @fails))) " failing classes, "
                                                               (count (remove :name @fails)) " failures without a name"))
                      "; seed " seed ", SIM_COUNT=" n))))
    (shutdown-agents)
    (System/exit (if (empty? @fails) 0 1))))
