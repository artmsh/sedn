(ns sim.layout
  "Compares the text of a result with the text it was made from, for one op.

  The model's result carries :sim/src, the node a collection was read from, through Clojure's own
  functions, which keep metadata. So the result, its text and the old text can be walked together,
  and what docs/GUIDE.md says under Layout rules can be checked at each collection."
  (:require [clojure.string :as str]
            [sim.edn :as e :refer [canon]]
            [sim.model :as model]))

(def ^:dynamic *a* "The old text." nil)
(def ^:dynamic *b* "The new text." nil)
(def ^:dynamic *prog* "The text of the op." nil)

(defn- bare "node without tags and metadata." [node]
  (if (#{:tagged :meta} (:t node)) (recur (:form node)) node))

(defn- units
  "The entries of a map, or the forms of any other collection."
  [node]
  (let [fs (e/forms node)]
    (if (= :map (:t node))
      (mapv (fn [[k v]] {:s (:s k) :e (:e v) :forms [k v] :ns (:ns node)}) (partition 2 fs))
      (mapv (fn [f] {:s (:s f) :e (:e f) :forms [f]}) fs))))

(defn- end-of [node] (if (= :doc (:t node)) (:e node) (dec (:e node))))

(defn- gaps
  "The text before each unit and before the closer: [{:text s :trivia [node...]}]."
  [s node us]
  (let [starts (cons (:body node) (map :e us)) ends (concat (map :s us) [(end-of node)])]
    (mapv (fn [a b] {:text (subs s a b)
                     :trivia (filterv #(and (e/trivia? %) (<= a (:s %)) (<= (:e %) b)) (:items node))})
          starts ends)))

(defn- notes
  "The comments and discards of a gap. :own marks a comment that ends the line of the unit before it."
  [s gap]
  (let [ts (:trivia gap)]
    (keep-indexed (fn [i t]
                    (when-not (= :ws (:t t))
                      {:text (str/trimr (e/text s t))
                       :own (and (= :comment (:t t))
                                 (every? #(and (= :ws (:t %)) (not (str/includes? (e/text s %) "\n"))) (take i ts)))}))
                  ts)))

(defn- lost
  "The first note of want that got lacks (one that may go is skipped), or that got has in excess."
  [want got]
  (loop [w want g got]
    (cond (and (empty? w) (empty? g)) nil
          (empty? w) (str "a comment or discard appeared: " (:text (first g)))
          (= (:text (first w)) (:text (first g))) (recur (rest w) (rest g))
          (:may-go (first w)) (recur (rest w) g)
          :else (:text (first w)))))

(def ^:private newline-re #"\r?\n")

(defn- first-line-end [s] (let [m (re-matcher newline-re s)] (when (.find m) (.start m))))
(defn- last-line-end [s]
  (let [i (str/last-index-of s "\n")]
    (when i (if (and (pos? i) (= \return (.charAt ^String s (dec i)))) (dec i) i))))
(defn- after-line [s] (subs s (inc (or (str/last-index-of s "\n") -1))))
(defn- blank-text? [s] (boolean (re-matches #"[ \t,]*" s)))

(defn- own-line? "Does the unit between these gaps stand on a line of its own?" [before after last?]
  (and (last-line-end (:text before))
       (blank-text? (after-line (:text before)))
       (not-any? #(= :discard (:t %)) (:trivia before))
       (not-any? #(= :discard (:t %)) (:trivia after))
       (let [e (first-line-end (:text after))]
         (if e
           (boolean (re-matches #"[ \t,]*(;.*)?" (subs (:text after) 0 e)))
           (and last? (blank-text? (:text after)))))))

(defn- without-lines
  "The text that is left of gaps gs when the units between them go with their lines."
  [gs]
  (let [ts (map :text gs)
        head (subs (first ts) 0 (last-line-end (first ts)))
        mid (map (fn [t] (subs t (first-line-end t) (last-line-end t))) (butlast (rest ts)))
        tail (let [t (last ts)] (subs t (or (first-line-end t) (count t))))]
    (str head (str/join mid) tail)))

(declare check-child)

(defn- subsequences
  "The ways to keep n of the indices 0..m-1, in order, so that (fits i j) holds of each."
  [m n fits]
  (letfn [(go [i j] (cond (= j n) [()]
                          (> (- n j) (- m i)) []
                          :else (lazy-cat (when (fits i j) (map #(cons i %) (go (inc i) (inc j))))
                                          (go (inc i) j))))]
    (take 200 (go 0 0))))

(defn- parts [v] (if (map? v) (mapv (fn [[k x]] [k x]) v) (mapv vector v)))

(defn- mark [k v] (if (tagged-literal? v) (recur k (:form v)) (get (meta v) k)))

(defn- fits? [unit part]
  (let [n (first (:forms unit)) v (first part)]
    (if-let [s (mark :sim/src v)]
      (identical? s (bare n))
      (= (canon (cond->> (e/value *a* n) (:ns unit) (e/in-ns (:ns unit)))) (canon v)))))

(defn- alignments
  "Candidate lists that give, for each unit of the result, the unit of a it was, or nil."
  [v ua ps]
  (let [m (count ua) n (count ps)]
    (cond (= m n) [(range m)]
          (< m n) (let [new (repeat (- n m) nil)]
                    (cond-> [(concat (range m) new)] (list? v) (conj (concat new (range m)))))
          :else (or (seq (if (set? v)
                               ;; a write that made members equal: any of them may be the one that stayed
                               (subsequences m n (constantly true))
                               (subsequences m n (fn [i j] (fits? (nth ua i) (nth ps j))))))
                    [nil]))))

(defn- check-gaps [al ga gb]
  (let [m (dec (count ga)) n (dec (count gb)) kept (set al)
        want (mapcat (fn [i g] (map #(assoc % :may-go (and (:own %) (pos? i) (not (kept (dec i))))) (notes *a* g)))
                     (range) ga)
        miss (lost want (mapcat #(notes *b* %) gb))
        edges (partition 2 1 (concat [-1] al [m]))
        clean? (fn [g] (every? #(= :ws (:t %)) (:trivia g)))]
    (concat
     (when miss [[:comment-lost miss]])
     (mapcat
      (fn [j [x y]]
        (let [got (:text (nth gb j))]
          (cond
            (or (nil? x) (nil? y)) nil
            (= y (inc x)) (when-not (or (= got (:text (nth ga y)))
                                          ;; and one between a character and a comment
                                          (and (str/starts-with? (:text (nth ga y)) ";") (= got (str " " (:text (nth ga y)))))
                                          ;; a blank between tokens that would otherwise touch
                                          (and (str/ends-with? got " ") (= (:text (nth ga y)) (subs got 0 (dec (count got))))
                                               (not (re-find #"\s$" (:text (nth ga y))))))
                            [[:gap-changed (pr-str (:text (nth ga y)) '-> got)]])
            (neg? x) nil
            :else
            (let [gs (subvec ga (inc x) (inc y)) last? (= y m)
                  own (map (fn [[p q] i] (own-line? p q (and last? (= i (- y x 2))))) (partition 2 1 gs) (range))]
              (cond
                (every? true? own)
                (let [w (without-lines gs)]
                  (when (and (not= w got) ;; after the last entry goes, what blank text stays before the closer is not said
                             (not (and last? (or (not (clean? (first gs)))
                                                 (str/blank? (str/replace (str (:text (first gs)) got) "," ""))))))
                    [[:line-left (pr-str w '-> got)]]))
                (and (not last?) (every? clean? gs) (not-any? #(first-line-end (:text %)) gs))
                (when-not (some #(= got (:text %)) gs)
                  [[:share-left (pr-str (map :text gs) '-> got)]]))))))
      (range) edges)
     ;; entries added at the end
     (let [added (count (take-while nil? (reverse al)))]
       (when (and (pos? added) (< added n) (>= m 2) (= (range m) (take m al)))
         (let [between (subvec ga 1 m) new (subvec gb m n) final (peek ga)]
           (concat
            (when (every? #(and (first-line-end (:text %)) (blank-text? (after-line (:text %)))) between)
              (let [ind (after-line (:text (peek between)))]
                (for [g new :when (not (and (first-line-end (:text g)) (= ind (after-line (:text g)))))]
                  [:added-off-line (pr-str {:indent ind :gap (:text g)})])))
            (when (and (apply = (map :text between)) (clean? (first between)) (clean? final)
                       (not (first-line-end (:text (first between)))))
              ;; a comma that ends the last entry stays, with the text before it
              (let [sep (:text (first between)) comma (re-find #"(?s)^.*," (:text final))
                    own (re-find #"[^,]*$" sep)
                    after-comma (when comma (str comma (if (= "" own) " " own)))]
                (for [g new :when (not (contains? (hash-set sep after-comma) (:text g)))]
                  [:added-separator (pr-str sep '-> (:text g))])))
            (when (and (clean? final) (not (str/includes? (:text final) ",")) (not= (:text final) (:text (peek gb))))
              [[:closer-moved (pr-str (:text final) '-> (:text (peek gb)))]]))))))))

(defn- check-coll [v a b]
  (let [ua (units a) ub (units b) ga (gaps *a* a ua) gb (gaps *b* b ub) ps (parts v)
        head (fn [s n] (subs s (:s n) (:body n)))
        mid (fn [s [k x]] (subs s (:e k) (:s x)))
        try-one
        (fn [al]
          (when al
            (concat
             (check-gaps al ga gb)
             (mapcat (fn [i u p]
                       (let [fa (when i (:forms (nth ua i))) fb (:forms u)]
                         (concat
                          ;; an entry that a function gave back may get a blank between a key and a value that touched
                          (when (and (= 2 (count fa)) (not= (mid *a* fa) (mid *b* fb))
                                     (not= ["" " "] [(mid *a* fa) (mid *b* fb)]))
                            [[:gap-changed (pr-str (mid *a* fa) '-> (mid *b* fb))]])
                          (mapcat check-child p (or fa [nil nil]) fb))))
                     al ub ps))))
        found (map try-one (alignments v ua ps))]
    (concat (when (not= (head *a* a) (head *b* b)) [[:opener-changed (str (head *a* a) " -> " (head *b* b))]])
            (when-not (some empty? found) (first (sort-by count found))))))

(defn computes? "Whether an op writes numbers it has worked out, in a spelling of its own." [op]
  (boolean (re-find #"[(\s\]](inc|dec|[-+*])[\s)]" op)))

(defn- prefix [s node] (subs s (:s node) (:s (bare node))))

(defn check-child
  "Problems in the text of b, a node of the result with the value v. a is the node that stood in
  its place, or nil."
  [v a b]
  (let [bb (bare b) s (mark :sim/src v) prog (mark :sim/prog v)]
    (cond
      s (concat (when (and a (identical? s (bare a)) (not= (prefix *a* a) (prefix *b* b)))
                  [[:prefix-changed (str (prefix *a* a) " -> " (prefix *b* b))]])
                (check-coll (model/inner v) s bb))
      (and prog (= (canon (model/inner v)) (canon (e/value *prog* prog))))
      (when (not= (e/text *prog* prog) (e/text *b* bb))
             [[:literal-changed (str (e/text *prog* prog) " -> " (e/text *b* bb))]])
      (and a (= :atom (:t a)) (not (coll? v)) (= (canon v) (canon (e/value *a* a)))
           (not= (e/text *a* a) (e/text *b* b))
           ;; :b for :db/b in a #:db map is a new key, :_/b
           (not= (e/text *b* b) (str/replace (e/text *a* a) #"^:?" "$0_/"))
           (not (computes? *prog*)))
      [[:respelled (str (e/text *a* a) " -> " (e/text *b* b))]])))

(defn check-document
  "Problems in new, the text one op made of old. doc is old parsed; vs are the model's values,
  read from doc with :sim/src marks and from the op's text with :sim/prog marks."
  [old doc new op-text vs]
  (binding [*a* old *b* new *prog* op-text]
    (vec (check-coll (vec vs) doc (e/parse new)))))

(defn check-selection
  "Problems in out, what a get-in or a view printed: each value as it is written in the file."
  [old out op-text vs]
  (binding [*a* old *b* out *prog* op-text]
    (vec (mapcat (fn [v b] (check-child v nil b)) vs (e/forms (e/parse out))))))
