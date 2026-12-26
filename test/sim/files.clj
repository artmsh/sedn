(ns sim.files
  "Machine 2: files under -i, and the Claude Code hook."
  (:require [cheshire.core :as json]
            [clojure.java.io :as io]
            [clojure.string :as str]
            [sim.docs :as docs :refer [*sedn*]]
            [sim.edn :as e]
            [sim.gen :as gen])
  (:import [java.io File]
           [java.nio.file Files LinkOption OpenOption Path]
           [java.nio.file.attribute FileAttribute FileTime PosixFilePermissions]
           [java.util Arrays Random]
           [java.util.concurrent TimeUnit]
           [java.util.regex Pattern]))

(def ^:private no-follow (into-array LinkOption [LinkOption/NOFOLLOW_LINKS]))
(def ^:private no-attrs (make-array FileAttribute 0))

(defn- path ^Path [f] (.toPath (io/file f)))
(defn- bytes-of [f] (Files/readAllBytes (path f)))
(defn- write! [f ^String s] (Files/write (path f) (.getBytes s "UTF-8") (make-array OpenOption 0)))
(defn- link? [f] (Files/isSymbolicLink (path f)))
(defn- exists? [f] (Files/exists (path f) no-follow))
(defn- mode [f] (PosixFilePermissions/toString (Files/getPosixFilePermissions (path f) (make-array LinkOption 0))))
(defn- chmod! [f m] (Files/setPosixFilePermissions (path f) (PosixFilePermissions/fromString m)))
(defn- link! [f target] (Files/createSymbolicLink (path f) (.toPath (File. ^String target)) no-attrs))
(defn- names [dir] (set (map #(.getName ^File %) (.listFiles (io/file dir)))))

(defn- start [dir & cmd]
  (.start (doto (ProcessBuilder. ^java.util.List (mapv str cmd))
            (.directory (io/file dir)) (.redirectErrorStream true)
            (.redirectInput (io/file "/dev/null")))))

(defn- run
  "Runs cmd in dir: {:exit n :out s}, stderr included. A run of 60 s is a hang."
  [dir & cmd]
  (let [p (apply start dir cmd) out (future (slurp (.getInputStream p)))]
    (if (.waitFor p 60 TimeUnit/SECONDS) {:exit (.exitValue p) :out @out}
        (do (.destroyForcibly p) {:exit :hang :out ""}))))

(defn- wipe! [dir]
  (doseq [^File f (reverse (file-seq (io/file dir)))]
    (when (and (.isDirectory f) (not (link? f))) (chmod! f "rwxr-xr-x")))
  (letfn [(go [^File f] (when (and (.isDirectory f) (not (link? f))) (run! go (.listFiles f))) (Files/deleteIfExists (.toPath f)))]
    (go (io/file dir))))

(defn- with-dir [f]
  (let [d (str (Files/createTempDirectory "sedn-files" no-attrs))]
    (try (f d) (finally (wipe! d)))))

(defn- fail [class at want got] {:class class :at at :want want :got got})

;; --- several files under -i

(def ^:private contents ["{:a 1}\n" "{:a 1 ; c\n :b 2}\n" "{:a :k}" "[1 2]\n" "" "; only a comment\n" "{:a 1" "{:a 1} {:a 2}\n"])
(def ^:private programs ["(assoc-in [:n] 5)" "(delete [:b])" "(update nothing identity)" "(update [:a] str)" "(dissoc-in [:zz])" "(update-in [:a] inc)" "(update [:a] (put 5))" "(delete [:a])" "(get-in [:a])"])
(def ^:private good-kinds [:file :file :file :link :chain :dangling :missing :read-only])
(def ^:private kinds [:file :file :file :file :link :chain :dangling :missing :read-only :closed-dir :directory :loop :unreadable :lost-link :fifo])

(defn- pick [^Random r xs] (nth xs (.nextInt r (count xs))))

(defn- make-entry! [^Random r dir good? i]
  (let [kind (pick r (if good? good-kinds kinds)) text (pick r (if good? (subvec contents 0 6) contents)) f (str dir "/f" i ".edn") t (str dir "/t" i ".edn")
        old (FileTime/fromMillis 1000000000000)
        put (fn [f] (write! f text) (chmod! f (pick r ["rw-r--r--" "rw-------" "rwxr-xr-x" "rw-rw-r--"])) (Files/setLastModifiedTime (path f) old) f)
        e (case kind
            :file {:real (put f)}
            :link (do (link! f (str "t" i ".edn")) {:real (put t) :link f})
            :chain (do (link! f (str "u" i ".edn")) (link! (str dir "/u" i ".edn") t) {:real (put t) :link f})
            :dangling (do (link! f (str "t" i ".edn")) {:real t :link f :new true})
            :missing {:real f :new true}
            :read-only {:real (doto (put f) (chmod! "r--r--r--"))}
            :closed-dir (let [d (str dir "/d" i) g (str d "/f.edn")]
                          (.mkdir (io/file d)) (put g) (chmod! d "r-xr-xr-x") {:real g :arg g :closed true})
            :directory (do (.mkdir (io/file f)) {:real nil :bad true})
            :lost-link (do (link! f (str "no" i "/t.edn")) {:real nil :bad true :link f})
            :fifo (do (run dir "mkfifo" f) {:real nil :bad true})
            :loop (do (link! f (str "f" i ".edn")) {:real nil :bad true :link f})
            :unreadable {:real (doto (put f) (chmod! "---------")) :bad true})]
    (assoc e :kind kind :arg (:arg e f) :text (if (:new e) "" text))))

(defn- look [{:keys [real]}]
  (when (and real (exists? real))
    (let [m (mode real)]
      (when (= m "---------") (chmod! real "rw-------"))
      (let [r {:text (String. ^bytes (bytes-of real) "UTF-8") :mode m
               :time (str (Files/getLastModifiedTime (path real) (make-array LinkOption 0)))
               :inode (Files/getAttribute (path real) "unix:ino" (make-array LinkOption 0))}]
        (when (= m "---------") (chmod! real m))
        r))))

(defn- shuffled "The words of a call with the options at a random place." [^Random r options words]
  (let [i (.nextInt r (int (inc (count words))))] (concat (take i words) options (drop i words))))

(defn files-case
  "One random call of sedn -i on one to four files. The text each file should hold is what the
  same program makes of it on stdin, which machine 1 checks. When one of the files is refused, or
  one is named twice, all of them stay as they were."
  [seed i]
  (let [r (Random. (+ (* 7919 (long seed)) (long i)))]
    (.nextInt r)
    (with-dir
      (fn [dir]
        (let [es (mapv (partial make-entry! r dir (< (.nextDouble r) 0.6)) (range (inc (.nextInt r 4)))) prog (pick r programs)
              again (when (< (.nextDouble r) 0.08) (let [e (pick r es)] (if (and (:link e) (:real e) (.nextBoolean r)) (:real e) (:arg e))))
              dash (when (< (.nextDouble r) 0.04) "-")
              files (concat (map :arg es) (keep identity [again dash]))
              before (mapv look es)
              fresh-mode (let [f (str dir "/fresh")] (write! f "") (let [m (mode f)] (io/delete-file f) m))
              wants (mapv (fn [e] (if (:bad e) {:exit 2} (docs/sedn (:text e) prog))) es)
              fine (mapv (fn [e w] (and (not (:bad e)) (= 0 (:exit w)) (not (and (:closed e) (not= (:out w) (:text e)))))) es wants)
              all? (and (every? true? fine) (not again) (not dash) (not (docs/selects? prog)))
              pf (when (< (.nextDouble r) 0.2) (write! (str dir "/prog") prog) (str dir "/prog"))
              listed (names dir)
              res (apply run dir *sedn* (if pf (shuffled r ["-i" "-f" pf] files) (shuffled r ["-i"] (cons prog files))))
              after (mapv look es)
              case-of (fn [j] (str (:kind (es j)) " " (pr-str (:text (es j))) " " prog " file " (inc j) " of " (count es)))
              all-of (str (str/join "; " (map case-of (range (count es)))) (when again " and one again") (when dash " and -"))
              problems
              (concat
               (when-not (contains? #{0 2} (:exit res)) [(fail :files-crash all-of "exit 0 or 2" res)])
               (when (not= all? (= 0 (:exit res))) [(fail :files-exit all-of (if all? "exit 0" "exit 2") res)])
               (when (and (= 2 (:exit res)) (str/blank? (:out res))) [(fail :files-silent all-of "a message" res)])
               (let [made (if all? (set (keep #(when (:new %) (.getName (io/file (:real %)))) es)) #{})]
                 (when-let [x (seq (remove (into listed made) (names dir)))]
                   [(fail :files-left-over all-of "no temporary file and no new one" (vec x))]))
               (mapcat
                (fn [j e b a w]
                  (let [new-text (if (and all? (not= (:out w) (:text e))) (:out w) (when b (:text b)))]
                    (concat
                     (when (and (:link e) (not (link? (:link e)))) [(fail :link-replaced (case-of j) "a symlink keeps pointing where it did" "a regular file")])
                     (when (not= new-text (:text a)) [(fail :files-text (case-of j) new-text (:text a))])
                     (when (and (= new-text (:text b)) (not= b a)) [(fail :files-rewritten (case-of j) "a file that does not change is not written" [b a])])
                     (when (and a (not= (if b (:mode b) fresh-mode) (:mode a))) [(fail :files-mode (case-of j) (if b (:mode b) fresh-mode) (:mode a))]))))
                (range) es before after wants))]
          {:fails (vec problems)
           :seen (frequencies (concat (map (fn [e] [:kind (:kind e)]) es)
                                      [[:files (if (= 0 (:exit res)) "exit 0" "exit 2")]]
                                      (when again [[:files "a file named twice"]]) (when dash [[:files "- among the files"]]) (when pf [[:files "program from -f"]])
                                      (when (and (not all?) (some true? fine)) [[:files "good files beside a refused one"]])
                                      (map (fn [b a] [:file (if (= b a) "as it was" "written")]) before after)))})))))

(defn check-case
  "sedn --check of one to four files: each bad one is named, and exit 2 wins over 1."
  [seed i]
  (let [r (Random. (+ (* 15485863 (long seed)) (long i)))]
    (.nextInt r)
    (with-dir
      (fn [dir]
        (let [es (filterv #(not= :fifo (:kind %)) (mapv (partial make-entry! r dir (< (.nextDouble r) 0.6)) (range (inc (.nextInt r 4)))))
              state (fn [e] (cond (or (:bad e) (:new e)) :unread (docs/strict (:text e)) :good :else :invalid))
              ss (mapv state es) want (cond (some #{:unread} ss) 2 (some #{:invalid} ss) 1 :else 0)
              res (apply run dir *sedn* (shuffled r ["--check"] (map :arg es)))
              at (str/join "; " (map #(str (:kind %) " " (pr-str (:text %))) es))]
          {:seen {[:check (str "exit " want)] 1}
           :fails (when (seq es)
                    (concat
                     (when (not= want (:exit res)) [(fail :check-exit at want res)])
                     (for [[e s] (map vector es ss) :when (not= (= :good s) (not (str/includes? (:out res) (:arg e))))]
                       (fail :check-report at (str (:arg e) (if (= :good s) " is not named" " is named")) (:out res)))))})))))

;; --- one-off situations

(defn- big-text [n]
  (let [sb (StringBuilder. "{:items [\n")]
    (dotimes [i n] (.append sb "  {:id ") (.append sb i) (.append sb " :name \"item\" ; note\n   :tags [:a :b]}\n"))
    (.append sb " ]\n :n 0}\n") (str sb)))

(defn- killed
  "Kills sedn -i on a large file at random moments. The file is the old bytes or the new ones."
  [seed items rounds]
  (let [r (Random. seed)]
    (with-dir
      (fn [dir]
        (let [f (str dir "/big.edn") old (.getBytes ^String (big-text items) "UTF-8") prog "(assoc-in [:n] 1)"
              reset (fn [] (Files/write (path f) old (make-array OpenOption 0)))
              _ (reset) t0 (System/nanoTime) full (run dir *sedn* "-i" prog f) ms (max 4 (quot (- (System/nanoTime) t0) 1000000))
              new (bytes-of f)]
          (loop [k 0 fails (if (= 0 (:exit full)) [] [(fail :kill-setup "a large file" "exit 0" full)]) seen {}]
            (if (= k rounds)
              {:fails fails :seen seen}
              (let [_ (reset) p (start dir *sedn* "-i" prog f)]
                (Thread/sleep (long (.nextInt r (int (inc ms)))))
                (.destroyForcibly p) (.waitFor p)
                (let [now (bytes-of f) is (cond (Arrays/equals ^bytes now ^bytes old) "old" (Arrays/equals ^bytes now ^bytes new) "new" :else "torn")
                      left (remove #{"big.edn"} (names dir))
                      again (do (reset) (run dir *sedn* "-i" prog f))]
                  (doseq [l left] (io/delete-file (io/file dir l)))
                  (recur (inc k)
                         (cond-> fails
                           (= "torn" is) (conj (fail :kill-torn "kill -9 during -i" "the old bytes or the new ones" (count now)))
                           (not= 0 (:exit again)) (conj (fail :kill-stale "-i beside a stale temporary file" "exit 0" again)))
                         (-> seen (update [:kill (str is " bytes")] (fnil inc 0))
                             (cond-> (seq left) (update [:kill "a temporary file left"] (fnil inc 0)))))))))))))) 

(defn- stale-temporary
  "Files with the names the next processes would give their temporary files."
  []
  (with-dir
    (fn [dir]
      (let [f (str dir "/f.edn") _ (write! f "{:a 1}\n")
            p (start dir *sedn* "--version") pid (.pid p) _ (.waitFor p)
            _ (doseq [k (range 1 400) n (range 2)] (write! (str dir "/.sedn-" (+ pid k) "-" n ".tmp") "stale"))
            res (run dir *sedn* "-i" "(assoc-in [:b] 2)" f) now (slurp f)
            stale (disj (names dir) "f.edn")]
        {:seen {[:stale (str "exit " (:exit res))] 1}
         :fails (when-not (and (= 0 (:exit res)) (= now "{:a 1 :b 2}\n") (= 798 (count stale)) (every? #(= "stale" (slurp (str dir "/" %))) stale))
                  [(fail :stale-refused "stale temporary files of the names it would use" "the edit, and those files as they were" [res now (count stale)])])}))))

(defn- two-writers [rounds]
  (with-dir
    (fn [dir]
      (let [f (str dir "/f.edn") base (big-text 300) want #{(str/replace base ":n 0" ":n 1") (str/replace base ":n 0" ":n 2")}]
        (loop [k 0 fails [] seen {}]
          (if (= k rounds)
            {:fails (distinct fails) :seen seen}
            (let [_ (write! f base) stop (atom false)
                  torn (future (loop [bad nil] (if (or bad @stop) bad (let [t (slurp f)] (recur (when-not (or (= t base) (want t)) (count t)))))))
                  ps (doall (repeatedly 2 #(start dir *sedn* "-i" "(update-in [:n] inc)" f)))
                  xs (mapv (fn [p] (.waitFor ^Process p) (.exitValue ^Process p)) ps)
                  _ (reset! stop true) now (slurp f) left (disj (names dir) "f.edn")]
              (recur (inc k)
                     (cond-> fails
                       (not= [0 0] xs) (conj (fail :writers-exit "two sedn -i on one file" [0 0] xs))
                       (not (want now)) (conj (fail :writers-torn "two sedn -i on one file" "one result or the other" (count now)))
                       @torn (conj (fail :reader-torn "a reader beside two sedn -i" "old bytes or new ones" @torn))
                       (seq left) (conj (fail :files-left-over "two sedn -i on one file" "no temporary file" left)))
                     (update seen [:writers (if (str/includes? now ":n 2") "both edits kept" "one edit lost")] (fnil inc 0))))))))))

(defn- no-room []
  (with-dir
    (fn [dir]
      (let [f (str dir "/f.edn") text (big-text 200) _ (write! f text)
            ;; a file size limit stands for a full disk: write fails half way
            res (run dir "sh" "-c" "trap '' XFSZ; ulimit -f 8; exec \"$0\" -i '(assoc-in [:n] 1)' f.edn" *sedn*)
            out (fn [redirect] (run dir "sh" "-c" (str "exec \"$0\" '(get-in [])' f.edn " redirect) *sedn*))]
        {:seen {[:no-room "file size limit"] 1 [:no-room "closed stdout"] 1}
         :fails (concat
                 (when-not (and (= 2 (:exit res)) (= text (slurp f)) (= #{"f.edn"} (names dir)) (not (str/blank? (:out res))))
                   [(fail :no-room "-i when the disk is full" "exit 2, a message, the file as it was, no temporary file" [res (names dir)])])
                 (let [r (out ">&-")] (when-not (= 2 (:exit r)) [(fail :closed-stdout "stdout closed" "exit 2" r)])))}))))

(defn- full-disk
  "The same on a disk image that is really full. Only with SIM_DISK set: it mounts an image."
  []
  (with-dir
    (fn [dir]
      (let [img (str dir "/d.dmg") mnt (str dir "/mnt") _ (.mkdir (io/file mnt))
            made (run dir "hdiutil" "create" "-size" "3m" "-fs" "HFS+" "-volname" "sednsim" img)
            on (run dir "hdiutil" "attach" "-nobrowse" "-mountpoint" mnt img)]
        (if-not (= 0 (:exit made) (:exit on))
          {:fails [] :seen {[:disk "not run: no disk image"] 1}}
          (try
            (let [f (str mnt "/f.edn") text (big-text 22000) _ (write! f text)
                  _ (write! (str mnt "/out") "-") _ (run dir "dd" "if=/dev/zero" (str "of=" mnt "/fill") "bs=4096") ;; the shell can still open out
                  before (names mnt) res (run dir *sedn* "-i" "(assoc-in [:n] 1)" f) left (remove before (names mnt))
                  out (run dir "sh" "-c" (str "exec \"$0\" '(get-in [])' " f " >> " mnt "/out") *sedn*)]
              {:seen {[:disk (str "full: -i exit " (:exit res) ", stdout exit " (:exit out))] 1}
               :fails (concat
                       (when-not (and (= 2 (:exit res)) (= text (slurp f)) (empty? left))
                         [(fail :full-disk "-i on a full disk" "exit 2, the file as it was, no temporary file" [res left])])
                       (when-not (= 2 (:exit out)) [(fail :full-disk "stdout on a full disk" "exit 2" out)]))})
            (finally (run dir "hdiutil" "detach" "-force" mnt))))))))

;; --- the hook

(defn- edn? [s] (and (docs/strict s) (not (docs/clojure-only? s))))
(defn- tokens [s] (map :t (e/lexemes s)))

(defn- straight [s] (-> s (str/replace #"[“”]" "\"") (str/replace #"[‘’]" "'")))
(defn- unix [s] (str/replace s "\r\n" "\n"))

(defn- replace-in
  "t with old replaced: a set of the texts the tool may leave, :absent when old is not there, or
  :unsaid when it is there more than once and all? is false. The tool finds an exact match first,
  then one that takes curly and straight quotes for the same."
  [t old new all?]
  (let [count-in (fn [t old] (count (re-seq (re-pattern (Pattern/quote old)) t)))
        swap (fn [t find old new] ;; old stands at the same places in find as in t
               (loop [i 0 out ""]
                 (let [j (str/index-of find old i)]
                   (if (and j (or all? (zero? i))) (recur (long (+ j (count old))) (str out (subs t i j) new)) (str out (subs t i))))))
        go (fn [find old news]
             (let [n (count-in find old)]
               (cond (zero? n) nil
                     (and (< 1 n) (not all?)) :unsaid
                     :else (let [old (if (and (= "" new) (not (str/ends-with? old "\n")) (str/includes? find (str old "\n"))) (str old "\n") old)]
                             (set (map #(swap t find old %) news))))))]
    (or (go t old [new])
        (go (straight t) (straight old) [new (str/replace new "\"" "“") (str/replace new "\"" "”")])
        :absent)))

(defn- apply-edits
  "The texts the edits may leave of text (nil: no file), :absent when the tool refuses one, or :unsaid."
  [text edits]
  (reduce (fn [ts {:strs [old_string new_string replace_all]}]
            (let [out (map (fn [t]
                             (if (= "" old_string)
                               (cond (= "" new_string) :absent (str/blank? (str t)) #{new_string} :else :unsaid)
                               (cond
                                 (or (nil? t) (= old_string new_string)) :absent
                                 ;; only the line ends differ: seen to leave a CRLF file as it was
                                 (= (unix old_string) (unix new_string))
                                 (cond (not (str/includes? (unix t) (unix old_string))) :absent
                                       (re-find #"(?<!\r)\n" t) :unsaid
                                       :else #{(unix t)})
                                 :else
                                   ;; whether CR LF in new_string is read as LF is not said: either may be left
                                   (let [go #(replace-in (unix t) (unix old_string) % (contains? #{true "true"} replace_all)) a (go new_string) b (go (unix new_string))]
                                     (if (set? a) (into a b) a)))))
                           ts)]
              (cond (some #{:unsaid} out) (reduced :unsaid)
                    (every? #{:absent} out) (reduced :absent)
                    :else (into #{} (mapcat #(when (set? %) %)) out))))
          #{text} edits))

(defn- some-edit [^Random r text]
  (let [cs (re-seq #";[^\r\n]*" text) n (count text) i (.nextInt r (int (inc n))) j (min n (+ i 1 (.nextInt r 8)))
        [old new] (case (int (.nextInt r 8))
                    (0 1) (if (seq cs) (let [c (pick r cs)] [(pick r [c (straight c)]) (pick r [";; other" "; é ☃ \"" "; \"q\"" (str c " more") ";" ""])]) [" " "  "])
                    2 (pick r [[" " "  "] ["\n" "\n\n"] [" " ", "] ["\n" "\r\n"]])
                    3 [(subs text i j) (pick r ["" " " "x" "{}" "}" "\"" ":k 1" "\n" ";"])]
                    4 [(subs text i j) (subs text i j)]
                    5 (pick r [["1" "2"] [":a" ":zz"] ["{" "{:new 1 "] ["]" " 7]"] ["\"s\"" "\"é\""] ["}" ""]])
                    6 [(straight (subs text i j)) (pick r ["" "\"" "; \"" "1"])]
                    ["not there" "x"])]
    (cond-> {"old_string" old "new_string" new} (< (.nextDouble r) 0.5) (assoc "replace_all" (pick r [true true true "true" false])))))

(defn- verdict
  "What the guide's rules say of a text that a call leaves."
  [before after]
  (let [same? (and before (= (tokens before) (tokens after)))]
    (cond (and same? (or (e/unclean? before) (e/unclean? after))) (if (edn? after) :none :unsaid)
          same? :none
          (not (edn? after)) :deny
          (or (nil? before) (not (edn? before))) :none
          :else :deny)))

(defn hook-case [seed i]
  (let [r (Random. (+ (* 104729 (long seed)) (long i))) _ (.nextInt r)]
    (binding [gen/*r* r gen/*note* (atom 0) gen/*spell* (atom {}) docs/*cache* (atom {})]
      (with-dir
        (fn [dir]
          (let [doc (let [d (gen/document) d (if (< (.nextDouble r) 0.1) (str/replace d #"; c" "; “c” ‘d’") d)]
                      (cond (< (.nextDouble r) 0.15) (gen/mutate d) (< (.nextDouble r) 0.03) " \n" :else d))
                there (pick r [:file :file :file :file :link :missing :other])
                f (str dir (case there :other "/f.txt" (pick r ["/f.edn" "/f.edn" "/f.EDN"])))
                _ (case there (:file :other) (write! f doc) :link (do (write! (str dir "/t.edn") doc) (link! f "t.edn")) nil)
                before (when-not (= :missing there) doc)
                tool (pick r ["Edit" "Edit" "Write" "MultiEdit" "Read"])
                edit #(if (and (str/blank? (str before)) (< (.nextDouble r) 0.7))
                        {"old_string" "" "new_string" (if (< (.nextDouble r) 0.3) (gen/mutate doc) doc)}
                        (some-edit r doc))
                input (case tool
                        "Write" {"content" (case (int (.nextInt r 4)) 0 (str/replace doc " " "  ") 1 (gen/mutate doc) 2 (gen/document) doc)}
                        "MultiEdit" {"edits" (vec (repeatedly (inc (.nextInt r 3)) edit))}
                        (edit))
                call {"session_id" "s" "hook_event_name" "PreToolUse" "tool_name" tool "tool_input" (assoc input "file_path" f)}
                text (json/generate-string call {:escape-non-ascii (.nextBoolean r)})
                broken-json (when (< (.nextDouble r) 0.12) (gen/mutate text))
                res (docs/sedn (or broken-json text) "hook")
                afters (case tool "Write" #{(get input "content")} "MultiEdit" (apply-edits before (get input "edits")) "Edit" (apply-edits before [input]) nil)
                seen-as (fn [after] (verdict (if (= "Write" tool) before (some-> before unix)) after))
                vs (when (set? afters) (set (map seen-as afters)))
                want (cond (or (= "Read" tool) (= :other there) (= :absent afters)) :none
                           (= :unsaid afters) :unsaid
                           (vs :deny) :deny (vs :unsaid) :unsaid :else :none)
                out (when-not (= "" (:out res)) (try (get (json/parse-string (:out res)) "hookSpecificOutput") (catch Exception _ :unreadable)))
                got (cond (= "" (:out res)) :none (and (map? out) (= "deny" (get out "permissionDecision"))) :deny :else :other)
                reason (when (map? out) (get out "permissionDecisionReason"))
                texts (when (set? afters) (cond->> afters before (cons before)))
                at (str tool " " (name there) " " (pr-str before) " " (pr-str input))
                fails
                (cond
                  (not= 0 (:exit res)) [(fail :hook-exit at "exit 0" res)]
                  broken-json (when (or (= :other got) (and (= :deny got) (try (json/parse-string broken-json) false (catch Exception _ true))))
                                [(fail :hook-json (pr-str broken-json) "no decision, or a well-formed one" (:out res))])
                  (and (= :deny got) (not (string? reason))) [(fail :hook-reason at "a reason that is a string" (:out res))]
                  (= :unsaid want) nil
                  (not= want got) (let [f (fail :hook-decision at want [got reason])] [(assoc f :name (docs/attribute {:doc (str/join "\n" texts)} f))])
                  (= :none got) nil
                  (and (not-any? edn? afters) (not-any? #(re-find #"\r(?!\n)" %) afters) (not (re-find #"\(\d+:\d+: " reason))) [(fail :hook-position at "the position" reason)]
                  (and (every? edn? afters) (not (str/includes? reason "sedn -i"))) [(fail :hook-commands at "the sedn commands" reason)])
                ;; where --check itself reads a text otherwise than clojure.edn, that is what is judged
                checks (when (and (seq fails) texts (not broken-json)) (doall (mapcat docs/judge-verdict texts)))]
            {:seen {[:hook (if broken-json "broken JSON" (str tool ", " (name want) " expected"))] 1 [:hook-file there] 1}
             :fails (or (seq checks) fails)}))))))

(defn one-offs
  "The situations that are run once, as thunks. The form for the gate is small."
  [seed size]
  (let [[items kills writers] (case size :small [3000 3 4] :usual [20000 8 12] :long [200000 60 150])]
    (cond-> [#(killed seed items kills) stale-temporary #(two-writers writers) no-room]
      (System/getenv "SIM_DISK") (conj full-disk))))
