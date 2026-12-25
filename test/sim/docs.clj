(ns sim.docs
  "Machine 1: random documents and programs, sedn beside the model."
  (:require [clojure.edn :as edn]
            [clojure.java.io :as io]
            [clojure.string :as str]
            [sim.edn :as e :refer [canon]]
            [sim.gen :as gen]
            [sim.layout :as layout]
            [sim.model :as model])
  (:import [java.io File PushbackReader StringReader]
           [java.nio.charset StandardCharsets]
           [java.nio.file Files]
           [java.util Random]
           [java.util.concurrent TimeUnit]))

;; --- running sedn

(def ^:dynamic *sedn* nil)
(def ^:dynamic *dir* "A scratch directory of this thread." nil)
(def runs (atom 0))
(def ^:dynamic *cache* "Results of this case by input and arguments, so that a case is judged again without a run." nil)

(defn- put! [^File f ^String s] (Files/write (.toPath f) (.getBytes s StandardCharsets/UTF_8) (make-array java.nio.file.OpenOption 0)))
(defn- get! [^File f] (String. (Files/readAllBytes (.toPath f)) StandardCharsets/UTF_8))

(defn- run-sedn [in args]
  (swap! runs inc)
  (let [fi (io/file *dir* "in") fo (io/file *dir* "out") fe (io/file *dir* "err")
        _ (put! fi in)
        p (.start (doto (ProcessBuilder. ^java.util.List (into [*sedn*] args))
                    (.redirectInput fi) (.redirectOutput fo) (.redirectError fe)))]
    (if (.waitFor p 60 TimeUnit/SECONDS)
      {:exit (.exitValue p) :out (get! fo) :err (get! fe)}
      (do (.destroyForcibly p) {:exit :hang :out "" :err ""}))))

(defn sedn
  "Runs sedn with args and the text in on stdin: {:exit n :out s :err s}. A run of 60 s is a hang."
  [in & args]
  (or (get @*cache* [in args])
      (let [r (run-sedn in args)] (swap! *cache* assoc [in args] r) r)))

(def ^:dynamic *why* "Where strict puts clojure.edn's message; an atom, or nil." nil)

(defn strict
  "The forms of s as clojure.edn reads them, or nil when it does not. Tags stay tags."
  [s]
  (let [r (PushbackReader. (StringReader. s))
        t (fn [tag] (fn [v] (tagged-literal tag v)))]
    (try (loop [out []]
           (let [v (edn/read {:eof ::eof :default tagged-literal :readers {'inst (t 'inst) 'uuid (t 'uuid)}} r)]
             (if (= ::eof v) out (recur (conj out v)))))
         (catch Exception ex (when *why* (reset! *why* (ex-message ex))) nil))))

(defn selects? [op] (boolean (re-find #"^\s*\((get-in|view|view-single)\b" op)))

;; --- judging a case: {:doc s :ops [s...] :bind [name s] :sep [s...]}

(defn- program-text [ops sep] (str/join (mapcat vector ops (concat sep (repeat " ")))))

(defn- read-ops
  "The ops of a program text as values, $NAME replaced, or nil when it does not parse."
  [text bind mark]
  (try (let [[n t] bind
             vs (mapv #(e/value text % mark) (e/forms (e/parse text)))
             b (when n (first (e/values t)))
             put (fn put [v] (cond (and (symbol? v) (str/starts-with? (name v) "$"))
                                   (if (= (name v) (str "$" n)) b (throw (ex-info "unbound" {})))
                                   (seq? v) (with-meta (apply list (map put v)) (meta v))
                                   :else v))]
         (mapv put vs))
       (catch Exception _ nil)))

(defn- predict [forms ops text]
  (cond (nil? ops) {:status :error :why "the program does not parse"}
        (e/two-spellings? text) {:status :unsaid :why "an integer in two spellings"}
        :else (model/run forms ops)))

(defn- short [x] (let [s (if (string? x) x (pr-str x))] (if (< 400 (count s)) (str (subs s 0 400) "...") s)))

(def limits "How often a documented limit excused a run, by the limit." (atom {}))
(defn excuse! [limit] (swap! limits update limit (fnil inc 0)) nil)

(defn- judge-run
  "Failures of one run against the model's outcome m; text is the document and the program.
  [[class expected seen]...]"
  [m r text]
  (let [{:keys [exit out err]} r vs (when (= 0 exit) (strict out)) limit (e/reader-limit text)]
    (cond
      (not (contains? #{0 1 2} exit)) [[:crash "exit 0, 1 or 2" (str exit " " err)]]
      (and (= 2 exit) (or (not= "" out) (= "" err))) [[:error-output "a message on stderr and nothing on stdout" (str out err)]]
      (and (= 0 exit) (nil? vs)) [[:invalid-output "EDN that clojure.edn reads" out]]
      ;; a text that clz-reader may read otherwise: refused, or the right answer
      (and (= 2 exit) limit (not= :error (:status m))) (excuse! limit)
      :else
      (case (:status m)
        :unsaid nil
        ;; two lenses side by side: the second may replace the map in which the first made two keys one
        :error (when (and (not= 2 exit) (not (and (= "a key would be in the map twice" (:why m)) (re-find #"\+>|\(both\s" text))))
                 [[:exit (str "exit 2: " (:why m)) (str "exit " exit ": " out)]])
        :none (when-not (or (and (= 1 exit) (= "" out)) (and (:more? m) (= 2 exit))) [[:exit "exit 1 and no output" (str "exit " exit ": " out err)]])
        :ok (if (not= 0 exit)
              [[:exit (str "exit 0: " (short (:forms m))) (str "exit " exit ": " err)]]
              (let [got (try (e/values out) (catch Exception ex [::reader (ex-message ex)]))]
                (cond
                  (not= (map canon (:forms m)) (map canon got)) [[:value (:forms m) out]]
                  (not= (map #(canon % true) (:forms m)) (map #(canon % true) got)) [[:order (:forms m) out]]
                  :else nil)))))))

(defn- bind-args [[n t kind]] (when n [(if (= :arg kind) "--arg" "--edn") n (if (= :arg kind) (edn/read-string t) t)]))

(defn- literal-collection?
  "Whether a value of the result comes from the program text."
  [v]
  (cond (tagged-literal? v) (recur (:form v))
        (not (coll? v)) false
        (:sim/prog (meta v)) true
        (nil? (:sim/src (meta v))) true
        (map? v) (boolean (some (fn [[k x]] (or (literal-collection? k) (literal-collection? x))) v))
        :else (boolean (some literal-collection? v))))

(defn- step-failures
  "What one op did to text cur, value and layout. [failures next-text]"
  [cur op bind r]
  (let [doc (e/parse cur) forms (mapv #(e/value cur % :sim/src) (e/forms doc))
        m (predict forms (read-ops op bind :sim/prog) (str/join "\n" [cur op (second bind)]))
        fs (judge-run m r (str/join "\n" [cur op (second bind)]))
        ok? (and (empty? fs) (= :ok (:status m)) (= 0 (:exit r)))]
    (when model/*seen*
      (swap! model/*seen* update
             [:outcome (or (second (re-find #"^\s*\(([^\s()\[\]{}]+)" op)) "?")
              (cond (not= :ok (:status m)) (:status m) (:selected? m) :selected
                    (= (map #(canon % true) forms) (map #(canon % true) (:forms m))) :unchanged :else :changed)]
             (fnil inc 0))
      (when (= :unsaid (:status m)) (swap! model/*seen* update [:unsaid (:why m)] (fnil inc 0))))
    [(concat fs
             (when ok?
               (map (fn [[c d]] [c "the layout rules of docs/GUIDE.md" d])
                    (if (:selected? m)
                      (layout/check-selection cur (:out r) op (:forms m))
                      (layout/check-document cur doc (:out r) op (:forms m)))))
             (when (and ok? (not (:selected? m)) (not= cur (:out r))
                        (= (map #(canon % true) forms) (map #(canon % true) (:forms m)))
                        (not (layout/computes? op))
                        (not-any? literal-collection? (:forms m)))
               [[:noop-changed cur (:out r)]])
             (when (and ok? (not (:selected? m)) (str/includes? cur "\r\n") (not (re-find #"(?<!\r)\n" cur))
                        (not (str/includes? (str op (second bind)) "\n")) (re-find #"(?<!\r)\n" (:out r)))
               [[:bare-newline "CRLF line ends as in the rest of the file" (:out r)]]))
     m]))


(defn- unindented [s] (str/replace (str/replace s "\r\n" "\n") #"(?m)^[ \t]+" ""))

(defn- judge*
  [{:keys [doc ops bind sep]}]
  (when (strict doc)
   (binding [model/*spelled* (e/spelled (str/join "\n" (concat [doc] ops [(second bind)])))]
    (let [out (atom []) add (fn [at fs] (doseq [[c w g] fs] (swap! out conj {:class c :want w :got g :at at})))
          prog (program-text ops sep) bargs (bind-args bind)
          whole (apply sedn doc (concat bargs [prog]))
          m (predict (e/values doc) (read-ops prog bind nil) (str/join "\n" [doc prog (second bind)]))
          file (io/file *dir* "f.edn") pfile (io/file *dir* "prog")]
      (add :program (judge-run m whole (str/join "\n" [doc prog (second bind)])))
      (when (and (selects? (last ops)) (= 0 (:exit whole)) (= :ok (:status m)) (empty? @out))
        (let [r (apply sedn doc (concat bargs ["-r" prog]))
              text (loop [vs (:forms m) ns (e/forms (e/parse (:out whole))) s ""]
                     (if (empty? vs) s
                         (recur (rest vs) (rest ns) (str s (if (string? (first vs)) (first vs) (e/text (:out whole) (first ns))) "\n"))))]
          (when (not= [0 text] [(:exit r) (:out r)]) (add :raw [[:raw-differs text (:out r)]]))))
      ;; -f
      (put! pfile prog)
      (let [r (apply sedn doc (concat bargs ["-f" (str pfile)]))]
        (when (not= (dissoc r :err) (dissoc whole :err)) (add :f [[:f-differs whole r]])))
      ;; -i
      (put! file doc)
      (let [r (apply sedn "" (concat bargs ["-i" prog (str file)])) now (get! file)]
        (cond
          (not= "" (:out r)) (add :i [[:i-differs "nothing on stdout" r]])
          (some selects? ops) (when-not (and (= 2 (:exit r)) (= doc now)) (add :i [[:i-differs "exit 2, the file as it was" [r now]]]))
          (= 0 (:exit whole)) (when-not (and (= 0 (:exit r)) (= now (:out whole))) (add :i [[:i-differs whole [r now]]]))
          :else (when-not (and (= (:exit whole) (:exit r)) (= doc now)) (add :i [[:i-differs whole [r now]]]))))
      ;; one op at a time
      (loop [cur doc [op & more] ops i 0]
        (cond
          (nil? op)
          (when (and (= 0 (:exit whole)) (not= cur (:out whole))
                     ;; without a form, a line end more or less is not said
                     (not (and (= (str/trimr cur) (str/trimr (:out whole))) (empty? (e/forms (e/parse cur)))))
                     ;; a selection is printed, so the next op in a run of its own meets other text
                     (not-any? selects? (butlast ops)))
            ;; after an earlier op on the same line the indentation is not said, nor is which line end
            ;; a new line gets when that op brought in another one
            (if (= (unindented cur) (unindented (:out whole)))
              (when model/*seen* (swap! model/*seen* update [:unsaid "indentation or line end after an earlier op"] (fnil inc 0)))
              (add :steps [[:steps-differ cur (:out whole)]])))
          (nil? (strict cur)) nil
          ;; a delete of every form leaves nothing for the ops after it, while a run of their own
          ;; starts on an empty document (GUIDE, Lenses)
          (and (pos? i) (empty? (e/forms (e/parse cur))) (some #(str/starts-with? (str/triml %) "(delete") (take i ops)))
          (when model/*seen* (swap! model/*seen* update [:unsaid "one run per op after a delete of every form"] (fnil inc 0)))
          :else
          (let [r (if (and (= 1 (count ops)) (empty? sep)) whole (apply sedn cur (concat bargs [op])))
                [fs m1] (step-failures cur op bind r)]
            (add i fs)
            (cond
              (= 0 (:exit r)) (recur (:out r) more (inc i))
              (and (= 2 (:exit r)) (= 0 (:exit whole)) (not-any? selects? ops) (not= :unsaid (:status m1))
                   (not (e/reader-limit (str doc "\n" prog))))
              (add :steps [[:steps-differ (str "exit 2 at op " i) (:out whole)]])))))
      @out))))

(defn judge
  "The failures of a case, each {:class :want :got :at}; nil when the document is not valid EDN."
  [c]
  (binding [*cache* (atom {})] (judge* c)))

;; --- names for failures

(def open-gaps
  "Gaps of sim-gaps.md that are not ruled on or not fixed yet, each with a look at a failure and
  the text of its case. A failure with a name still fails the run."
  [[:SIM-40 "a keyword that starts with a digit goes into a #:ns map as :_/1, which clojure.edn refuses"
    (fn [f text] (and (= :invalid-output (:class f)) (str/includes? text "#:") (re-find #":_/\d" (str (:got f)))))]])

(defn attribute "The open gap that shows in failure f of case c, or nil." [c f]
  (let [text (str/join "\n" (concat [(:doc c)] (:ops c) [(second (:bind c))]))]
    (some (fn [[id _ look]] (when (look f text) id)) open-gaps)))

;; --- shrinking

(defn- cut [s a b with] (str (subs s 0 a) with (subs s b)))

(defn- smaller-texts
  "Texts a little smaller than s: a form gone, a form in place of the collection around it, a
  plainer gap or scalar. head is the depth from which on nodes may go."
  [s head]
  (try
    (let [doc (e/parse s) out (atom [])
          add (fn [t] (when (and (not= t s) (<= (count t) (count s))) (swap! out conj t)))
          visit
          (fn visit [node depth]
            (let [items (:items node) fs (vec (e/forms node))
                  us (if (= :map (:t node)) (partition 2 fs) (map vector fs))]
              (when (>= depth head)
                (doseq [u us :let [a (:s (first u)) b (:e (last u))]]
                  (add (cut s a b "")) (add (cut s a b " "))))
              (doseq [i items]
                (when (e/trivia? i) (add (cut s (:s i) (:e i) "")) (add (cut s (:s i) (:e i) " "))
                      (when (= :comment (:t i)) (add (cut s (:s i) (:e i) ";"))) (add (cut s (:s i) (:e i) "\n"))))
              (doseq [f fs]
                (when (>= depth head)
                  (let [b (loop [n f] (if (#{:tagged :meta} (:t n)) (recur (:form n)) n))]
                    (when-not (identical? b f) (add (cut s (:s f) (:e f) (e/text s b))))
                    (doseq [k (e/forms b)] (add (cut s (:s f) (:e f) (e/text s k)))))
                  (doseq [t ["1" ":a" "[]" "{}"]] (when (and (not= t (e/text s f)) (<= (count t) (- (:e f) (:s f)))
                                                              (not (contains? #{"1" ":a" "[]" "{}"} (e/text s f))))
                                                     (add (cut s (:s f) (:e f) t)))))
                (visit (loop [n f] (if (#{:tagged :meta} (:t n)) (recur (:form n)) n)) (inc depth)))))]
      (visit doc 0)
      (sort-by count (distinct @out)))
    (catch Exception _ [])))

(defn shrink
  "A small case that still fails in the class of f, by a gap that has no name when f had none."
  [c f name tries]
  (let [budget (atom tries)
        same? (fn [c2] (when (pos? @budget)
                         (swap! budget dec)
                         (let [fs (binding [model/*seen* nil] (judge c2))]
                           (some #(and (= (:class f) (:class %)) (= name (attribute c2 %)) %) fs))))
        smaller (fn [c] (concat
                       (when (seq (:sep c)) [(assoc c :sep nil)])
                       (for [i (range (count (:ops c))) :when (< 1 (count (:ops c)))]
                         (assoc c :ops (vec (concat (take i (:ops c)) (drop (inc i) (:ops c))))))
                       (map #(assoc c :doc %) (smaller-texts (:doc c) 0))
                       (for [i (range (count (:ops c))) t (smaller-texts (nth (:ops c) i) 1)] (assoc-in c [:ops i] t))))]
    (loop [c c f f]
      (if-let [[c2 f2] (first (keep (fn [c2] (when-let [f2 (same? c2)] [c2 f2])) (smaller c)))]
        (recur c2 f2)
        [c f]))))

;; --- generating

(defn make-case [seed i]
  (let [r (Random. (+ (* (long seed) 1000003) (long i)))]
    (.nextInt r)
    (binding [gen/*r* r gen/*note* (atom 0) gen/*spell* (atom {}) gen/*rare* (< (.nextDouble r) 0.04)]
      (let [doc (gen/document)
            next-doc (fn [s o]
                       (let [m (binding [model/*seen* nil model/*spelled* (e/spelled (str s "\n" o))] (predict (e/values s) (read-ops o nil nil) ""))]
                         (when (= :ok (:status m)) (str/join "\n" (map pr-str (:forms m))))))
            ops (gen/program doc (gen/op-count) next-doc)
            [o n t] (when (= 1 (count ops)) (gen/bound (first ops)))
            sep (when (< 1 (count ops)) (vec (repeatedly (dec (count ops)) gen/separator)))
            twins (when (< (.nextDouble r) 0.03) [(gen/twin) (gen/twin)])
            broken (if (< (.nextDouble r) 0.05) (gen/twin-keys) (gen/mutate doc))]
        {:doc doc :ops (if o [o] ops) :bind (when o [n t (if (and (str/starts-with? t "\"") (string? (edn/read-string t))) :arg :edn)])
         :sep sep :broken broken :twins twins :rare gen/*rare*}))))

(defn clojure-only?
  "clojure.edn reads 'a as a symbol and #: n{} as #:n{}; the EDN format has neither, and the
  guide says that --check refuses Clojure-only syntax."
  [s]
  (let [bad? (fn bad? [n] (or (and (= :atom (:t n)) (= \' (.charAt ^String s (:s n))))
                              (some bad? (concat (:items n) (keep n [:form :meta])))))]
    (or (re-find #"#\^|#_[\s,]*#_[\s,]*'" (str/replace s #"(?s)\"(\\.|[^\"\\])*\"" "\"\""))
        (try (bad? (e/parse s)) (catch Exception ex (= "a map is missing" (ex-message ex)))))))

(defn- reason
  "A message without its particulars."
  [m]
  (-> (str m) str/trim (str/replace #"^stdin:\d+:\d+: " "") (str/replace #"(?s)(Duplicate key|Invalid \w+( \w+)?|Unsupported character|Map literal must|Metadata \w+|Unmatched delimiter|not allowed|unexpected).*" "$1")))

(defn- judge-text
  "What --check says of a text that may not be EDN, and ops on it."
  [{:keys [broken ops]}]
  (let [why (atom nil)
        valid (and (binding [*why* why] (strict broken)) (not (clojure-only? broken))) r (sedn broken "--check") out (atom [])
        add (fn [c w g] (swap! out conj {:class c :want w :got g :at :broken}))]
    (cond (not (contains? #{0 1} (:exit r))) (add :crash "exit 0 or 1" r)
          (and valid (= 1 (:exit r))) (add [:check-refuses (reason (:err r))] "valid EDN" (:err r))
          (and (not valid) (= 0 (:exit r))) (add [:check-accepts (reason @why)] (str "clojure.edn: " @why) "exit 0")
          (and (= 1 (:exit r)) (not (re-find #"^stdin:\d+:\d+: ." (:err r)))) (add :check-position "stdin:LINE:COL: message" (:err r)))
    (let [r (sedn broken "(update nothing identity)")]
      (cond (not (contains? #{0 2} (:exit r))) (add :crash "exit 0 or 2" r)
            (and valid (not= 0 (:exit r))) (add [:edit-refuses (reason (str/replace-first (:err r) "sedn: " ""))] "exit 0" r)
            (and (= 0 (:exit r)) (not= broken (:out r))) (add :noop-changed broken (:out r))))
    (let [r (sedn broken (program-text ops nil))]
      (when-not (contains? #{0 1 2} (:exit r)) (add :crash "exit 0, 1 or 2" r)))
    @out))

(defn shrink-broken
  "The document of c with as much gone as leaves a failure of the same class."
  [c f]
  (let [fails? (fn [s] (some #(when (= (:class f) (:class %)) %) (binding [*cache* (atom {})] (judge-text (assoc c :broken s :ops nil)))))]
    (if-not (fails? (:broken c))
      [c f]
      (loop [s (:broken c) n (max 1 (quot (count (:broken c)) 2)) i 0]
        (cond (< i (count s)) (let [t (str (subs s 0 i) (subs s (min (count s) (+ i n))))]
                                (if (fails? t) (recur t n i) (recur s n (+ i n))))
              (< 1 n) (recur s (quot n 2) 0)
              :else [(assoc c :broken s) (fails? s)])))))

(defn- limit-of
  "The limit behind the verdict on s, the shortest text that shows it: one that README names or
  that is filed with clz-reader, or nil."
  [s f]
  (let [c (:class f) [verdict why] (if (vector? c) c [c nil]) why (str why)]
    (cond
      (and (= [:check-accepts "Duplicate key"] c) (e/missed-twins? s)) :keys-equal-in-another-spelling
      (and (= [:check-accepts "Duplicate key"] c) (str/includes? s "#:")) :a-key-with-and-without-the-namespace-of-its-map
      (and (= [:check-accepts "Duplicate key"] c) (re-find #"#[a-z]" s)) :equal-keys-under-a-tag
      (and (= :check-refuses verdict) (re-find #"##[\s,]" s)) :a-blank-after-##
      (e/reader-limit s) (e/reader-limit s)
      (re-find #"\r(?!\n)" s) :a-lone-carriage-return
      (and (= :check-accepts verdict) (re-find #"^(Metadata|No dispatch macro for: |Invalid token|Reader tag must|Namespaced map must|Unknown symbolic)" why))
      :metadata-tags-and-prefixes-that-clojure-refuses
      (and (= :check-accepts verdict) (str/starts-with? why "Invalid number") (re-find #"#:\d" s)) :metadata-tags-and-prefixes-that-clojure-refuses
      (and (#{:check-refuses :edit-refuses} verdict) (re-find #"\d\.?#" s)) :a-hash-inside-a-number)))

(defn judge-twins
  "Writes a key or a member beside one that the reader may call the same: the result reads, or
  the op is refused. Which of the two is not compared here."
  [[a b]]
  (binding [*cache* (atom {})]
    (vec (for [[doc op] [[(str "{" a " 1}") (str "(assoc " b " 2)")] [(str "{" a " 1}") (str "(assoc-in [" b "] 2)")]
                         [(str "{" a " 1}") (str "(merge {" b " 2})")] [(str "#{" a "}") (str "(conj " b ")")]
                         [(str "{" a " 1 :other 2}") (str "(update (*> all-keys (conditionally #{:other})) (put " b "))")]]
               :let [r (sedn doc op)]
               :when (and (strict doc) (not (or (= 2 (:exit r)) (and (= 0 (:exit r)) (strict (:out r))))))]
           {:class :twin :at :twins :want "EDN that clojure.edn reads, or exit 2" :got (:out r) :c {:doc doc :ops [op]}}))))

(defn judge-verdict
  "Whether --check reads s as clojure.edn does: (), (:limit) or failures."
  [s]
  (binding [*cache* (atom {})]
    (doall (for [f (judge-text {:broken s :ops nil}) :when (vector? (:class f))
                 :let [[c2 f2] (shrink-broken {:broken s} f)]]
             (if-let [l (limit-of (:broken c2) f2)] (do (excuse! l) :limit) (assoc f2 :c c2 :name (attribute {:doc (:broken c2)} f2)))))))

(defn judge-broken
  "The failures on a document with a few characters changed, each with the shortest text. Those a
  limit explains are counted and left out."
  [c]
  (binding [*cache* (atom {})]
    (vec (keep (fn [f]
                 (let [[c2 f2] (shrink-broken c f)]
                   (if-let [l (limit-of (:broken c2) f2)]
                     (excuse! l)
                     (assoc f2 :c (assoc c2 :ops (when (= (:broken c2) (:broken c)) (:ops c))) :name (attribute {:doc (:broken c2)} f2)))))
               (judge-text c)))))
