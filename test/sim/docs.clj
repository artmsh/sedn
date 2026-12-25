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
(def ^:dynamic *again* "True when a case is judged again." false)

(defn- put! [^File f ^String s] (Files/write (.toPath f) (.getBytes s StandardCharsets/UTF_8) (make-array java.nio.file.OpenOption 0)))
(defn- get! [^File f] (String. (Files/readAllBytes (.toPath f)) StandardCharsets/UTF_8))

(defn- run-sedn [in args]
  (swap! runs inc)
  (let [fi (io/file *dir* "in") fo (io/file *dir* "out") fe (io/file *dir* "err")
        _ (put! fi in)
        p (.start (doto (ProcessBuilder. ^java.util.List (into [*sedn*] args))
                    (.redirectInput fi) (.redirectOutput fo) (.redirectError fe)))]
    (if (.waitFor p 20 TimeUnit/SECONDS)
      {:exit (.exitValue p) :out (get! fo) :err (get! fe)}
      (do (.destroyForcibly p) {:exit :hang :out "" :err ""}))))

(defn sedn
  "Runs sedn with args and the text in on stdin: {:exit n :out s :err s}. A run of 20 s is a hang."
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

(defn- clojure-form?
  "Whether the program text holds syntax that is Clojure's and not EDN's."
  [text]
  (boolean (re-find #"[\s(\[]('|@|#\"|#\()" text)))

(defn- read-ops
  "The ops of a program text as values, $NAME replaced, or nil when it does not parse."
  [text bind mark]
  (when-not (clojure-form? (str text " " (second bind)))
  (try (let [[n t] bind
             vs (mapv #(e/value text % mark) (e/forms (e/parse text)))
             b (when n (first (e/values t)))
             put (fn put [v] (cond (and (symbol? v) (str/starts-with? (name v) "$"))
                                   (if (= (name v) (str "$" n)) b (throw (ex-info "unbound" {})))
                                   (seq? v) (with-meta (apply list (map put v)) (meta v))
                                   :else v))]
         (mapv put vs))
       (catch Exception _ nil))))

(defn- predict [forms ops]
  (if ops (model/run forms ops) {:status :error :why "the program does not parse"}))

(defn- short [x] (let [s (if (string? x) x (pr-str x))] (if (< 400 (count s)) (str (subs s 0 400) "...") s)))

(defn- other-spelling?
  "README, Limitations: arithmetic is on decimal integers. The model sees values, so it cannot
  tell 0xA from 10; sedn may refuse these."
  [text]
  (boolean (re-find #"(?<![\w.])[+-]?(0[xX][0-9a-fA-F]|0[0-7]|\d+[rR])" text)))

(def limits "How often a documented limit excused a case." (atom {}))

(defn- judge-run
  "Failures of one run on text against the model's outcome m. [[class expected seen]...]"
  [m r text]
  (let [{:keys [exit out err]} r vs (when (= 0 exit) (strict out))]
    (cond
      (and (= 2 exit) (= :ok (:status m)) (str/includes? err "is not a number") (other-spelling? text))
      (do (when-not *again* (swap! limits update :arithmetic-on-a-non-decimal-integer (fnil inc 0))) nil)
      (not (contains? #{0 1 2} exit)) [[:crash "exit 0, 1 or 2" (str exit " " err)]]
      (and (= 2 exit) (or (not= "" out) (= "" err))) [[:error-output "a message on stderr and nothing on stdout" (str out err)]]
      (and (= 0 exit) (nil? vs)) [[:invalid-output "EDN that clojure.edn reads" out]]
      :else
      (case (:status m)
        :unsaid nil
        :error (when (not= 2 exit) [[:exit (str "exit 2: " (:why m)) (str "exit " exit ": " out)]])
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
        m (predict forms (read-ops op bind :sim/prog))
        fs (judge-run m r (str cur op))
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


(defn- judge*
  [{:keys [doc ops bind sep]}]
  (when (strict doc)
    (let [out (atom []) add (fn [at fs] (doseq [[c w g] fs] (swap! out conj {:class c :want w :got g :at at})))
          prog (program-text ops sep) bargs (bind-args bind)
          whole (apply sedn doc (concat bargs [prog]))
          m (predict (e/values doc) (read-ops prog bind nil))
          file (io/file *dir* "f.edn") pfile (io/file *dir* "prog")]
      (add :program (judge-run m whole (str doc prog)))
      (when (and (selects? (last ops)) (= 0 (:exit whole)) (= :ok (:status m)) (empty? @out))
        (let [r (apply sedn doc (concat bargs ["-r" prog]))
              text (loop [vs (:forms m) ns (e/forms (e/parse (:out whole))) s ""]
                     (if (empty? vs) s
                         (recur (rest vs) (rest ns) (str s (if (string? (first vs)) (first vs) (e/text (:out whole) (first ns))) "\n"))))]
          (when (not= [0 text] [(:exit r) (:out r)]) (add :raw [[:raw-differs text (:out r)]]))))
      ;; -f
      (when-not *again*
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
          :else (when-not (and (= (:exit whole) (:exit r)) (= doc now)) (add :i [[:i-differs whole [r now]]])))))
      ;; one op at a time
      (loop [cur doc [op & more] ops i 0]
        (cond
          (nil? op)
          (when (and (= 0 (:exit whole)) (not= cur (:out whole))
                     ;; a selection is printed, so the next op in a run of its own meets other text
                     (not-any? selects? (butlast ops)))
            (add :steps [[:steps-differ cur (:out whole)]]))
          (nil? (strict cur)) nil
          :else
          (let [r (if (and (= 1 (count ops)) (empty? sep)) whole (apply sedn cur (concat bargs [op])))
                [fs m1] (step-failures cur op bind r)]
            (add i fs)
            (cond
              (= 0 (:exit r)) (recur (:out r) more (inc i))
              (and (= 2 (:exit r)) (= 0 (:exit whole)) (not-any? selects? ops) (not= :unsaid (:status m1)))
              (add :steps [[:steps-differ (str "exit 2 at op " i) (:out whole)]])))))
      @out)))

(defn judge
  "The failures of a case, each {:class :want :got :at}; nil when the document is not valid EDN."
  [c]
  (binding [*cache* (atom {})]
    (when-let [fs (judge* c)] (with-meta fs {:cache *cache*}))))

;; --- names for failures

(def quirks "Known gaps the model can imitate." [:SIM-19 :SIM-1 :SIM-2 :SIM-3 :SIM-5 :SIM-6 :SIM-8 :SIM-10 :SIM-11 :SIM-12 :SIM-13 :SIM-14 :SIM-15 :SIM-23 :DK-1325])

(def ^:private bad-char (str "unexpected " (char 65533)))

(defn- by-look
  "The known gap that shows in failure f itself."
  [c f]
  (let [err (str (:got f)) ops (str/join " " (:ops c)) text (str/join " " [(:doc c) ops (second (:bind c))])]
    (cond
      (re-find #"[^\s,()\[\]{}\";:#^]:[^\s,()\[\]{}\";]" text) :SIM-9
      (re-find #"(?<!\\)\\(newline|space|[^\s])[;\"]" text) :SIM-17
      (clojure-form? text) :SIM-25
      (and (= :comment-lost (:class f)) (str/includes? err "appeared")) :SIM-27
      (= :twin (:class f)) :SIM-26
      (and (= :exit (:class f)) (str/starts-with? err "exit 0") (re-find #"\d{19}" text) (layout/computes? ops)) :SIM-7
      (and (#{:value :exit :program :noop-changed :steps-differ} (:class f)) (re-find #"#_[^\n]*$" (:doc c)) (re-find #"#_[^\n]*$" (str (:got f)))) :SIM-24
      (and (= :closer-moved (:class f)) (re-find #"\n[ \t,]*\r?\n" (:doc c))) :SIM-18
      (and (= :steps-differ (:class f)) (= (mapv canon (strict (:want f))) (mapv canon (strict (:got f))))
           (= (str/replace (:want f) #"[ ]" "") (str/replace (:got f) #"[ ]" ""))) :SIM-20
      (and (= :exit (:class f)) (or (str/includes? err bad-char) (and (str/includes? err "Invalid token: :") (str/includes? text ":é")) (str/includes? err "Unsupported character: \\é"))) :SIM-4
      (and (#{:bare-newline :closer-moved} (:class f)) (str/includes? (:doc c) "\r\n")) :SIM-16
      (and (= :value (:class f)) (other-spelling? text) (re-find #"\b(inc|dec|[-+*]) ?" ops)) :SIM-7
      (and (= :steps-differ (:class f)) (str/includes? ops "(delete") (= [] (strict (str (:got f))))) :SIM-13)))

(defn attribute
  "The known gap behind failure f of case c, or nil: the quirk that makes the model agree. fs are
  the failures of c, with the runs they came from."
  [c f fs]
  (or (by-look c f)
      (let [key #(select-keys % [:class :at])
            again (fn [qs] (binding [model/*quirks* qs model/*seen* nil *again* true *cache* (:cache (meta fs))]
                             (set (map key (judge* c)))))]
        (when (#{:value :exit :order} (:class f))
          (or (first (filter #(not (contains? (again #{%}) (key f))) quirks))
              (when (not (contains? (again (set quirks)) (key f))) :several))))
      ;; dk 1325: first or last of nothing is taken for no value by the ops after it
      (when (and (or (= :program (:at f)) (= :steps-differ (:class f)))
                 (re-find #"[(\s\]](first|last)\b" (str/join " " (:ops c))))
        :DK-1325)))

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
                           (some #(and (= (:class f) (:class %)) (= name (attribute c2 % fs)) %) fs))))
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
                       (let [m (binding [model/*seen* nil] (predict (e/values s) (read-ops o nil nil)))]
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
    (or (str/includes? s "#^")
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

(defn broken-name
  "The known gap behind the verdict on s, the shortest text that shows it."
  [s f]
  (cond
    (#{[:check-accepts "Duplicate key"]} (:class f)) :SIM-26
    (re-find #"[^\s,()\[\]{}\";#^]#?:[^\s,()\[\]{}\";]" s) :SIM-9
    (re-find #"[^\x00-\x7f]" s) :SIM-4
    (re-find #"\\.\w*[;\"\\]" s) :SIM-17
    (re-find #"\r(?!\n)" s) :SIM-21
    (re-find #"#:\d" s) :SIM-22
    (= [:check-refuses "Invalid number"] (:class f)) (when (re-find #"\d#" s) :SIM-22)
    (contains? #{"Metadata can" "Metadata must" "No dispatch macro for: /" "Invalid token" "Reader tag must be a symbol"} (second (:class f))) :SIM-22
    (str/starts-with? (str (second (:class f))) "Namespaced map must specify") :SIM-22
    (str/starts-with? (str (second (:class f))) "Unknown symbolic value: ##") :SIM-22))

(defn judge-twins
  "Writes a key or a member beside one that the reader may call the same: the result reads, or
  the op is refused. Which of the two is not compared: README, Limitations, says that a path
  tells 10 from 0xA, and that the checks after a write do not."
  [[a b]]
  (binding [*cache* (atom {})]
    (vec (for [[doc op] [[(str "{" a " 1}") (str "(assoc " b " 2)")] [(str "{" a " 1}") (str "(assoc-in [" b "] 2)")]
                         [(str "{" a " 1}") (str "(merge {" b " 2})")] [(str "#{" a "}") (str "(conj " b ")")]
                         [(str "{" a " 1 :other 2}") (str "(update (*> all-keys (conditionally #{:other})) (put " b "))")]]
               :let [r (sedn doc op)]
               :when (and (strict doc) (not (or (= 2 (:exit r)) (and (= 0 (:exit r)) (strict (:out r))))))]
           {:class :twin :at :twins :want "EDN that clojure.edn reads, or exit 2" :got (:out r) :c {:doc doc :ops [op]} :name :SIM-26}))))

(defn judge-broken
  "The failures on a document with a few characters changed, each with the shortest text and a name."
  [c]
  (binding [*cache* (atom {})]
    (mapv (fn [f] (let [[c2 f2] (shrink-broken c f)]
                    (assoc f2 :c (assoc c2 :ops (when (= (:broken c2) (:broken c)) (:ops c))) :name (broken-name (:broken c2) f2))))
          (judge-text c))))
