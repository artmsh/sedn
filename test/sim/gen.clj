(ns sim.gen
  "Random EDN text and random programs for it. Everything follows from the java.util.Random in *r*."
  (:require [clojure.edn :as edn]
            [clojure.string :as str]
            [sim.edn :as e]
            [sim.model :as model])
  (:import [java.util Random]))

(def ^:dynamic *r* nil)
(def ^:dynamic *note* "A counter: every comment and discard of a case has text of its own." nil)
(def ^:dynamic *spell* "Value to spelling: one spelling of a value per case." nil)

(defn- rnd [n] (.nextInt ^Random *r* (int n)))
(defn- chance [p] (< (.nextDouble ^Random *r*) p))
(defn- pick [xs] (nth xs (rnd (count xs))))
(defn- weighted
  "One of the values of [weight value ...]."
  [& wvs]
  (let [ps (partition 2 wvs)]
    (loop [n (rnd (reduce + (map first ps))) [[w v] & more] ps]
      (if (< n w) v (recur (- n w) more)))))

(defn- note! [] (swap! *note* inc))

;; --- scalars

(def ^:private plain-scalars ["1" "2" "3" "0" "-1" "7" "true" "false" "nil" "\"s\"" "\"t u\"" ":x" ":y" "foo" "1.5"])

(def ^:private odd-scalars
  "Spellings of one value side by side: a case uses one of them. A path compares forms as they
  are written (README, Limitations), so a second spelling in the same case would be a limit, not a gap."
  [["10" "0xA" "012" "+10" "2r1010" "10N"] ["1.25" "125e-2" "1.250"] ["1.5M"] ["1/2" "2/4"] ["-1/3"]
   ["9223372036854775807"] ["-9223372036854775808"] ["12345678901234567890"] ["1e100" "1.0E100"]
   ["0.1"] ["-2.5"] ["##Inf"] ["##-Inf"] ["100"] ["4611686018427387904"]
   ["\"x\\ny\"" "\"x\ny\""] ["\"q\\\"q\""] ["\"é ☃ 日本\""] ["\"\""] ["\"; no comment\""] ["\"}])\""] ["\"\\\\\""]
   ["\\a"] ["\\newline"] ["\\space"] ["\\{"] ["\\;"] ["\\\""]
   [":db/host"] [":a.b/c-d"] [":k?"] [":1"] ["db/host"] ["+"] ["->x"] ["a'b"] ["a#"] ["x.y/z"] ["<="]])

(def ^:private rare-scalars
  "Tokens that most of a document's ops fail on, as long as SIM-4 and SIM-9 are open: kept to the
  few cases with *rare*, so that they do not hide anything else."
  [["été"] [":é"] ["\\é"] ["a:b"] [":a:b"]])

(def ^:dynamic *rare* false)

(defn- scalar []
  (if (chance 0.8)
    (pick plain-scalars)
    (let [vs (pick (if (and *rare* (chance 0.3)) rare-scalars odd-scalars))]
      (or (get @*spell* vs)
          (let [s (pick vs)] (swap! *spell* assoc vs s) s)))))

(def ^:private key-pool [":a" ":b" ":c" ":d" ":id" ":on" ":a" ":b" ":id" "\"s\"" "k" ":db/host" ":db/port" "1" "2"])
(defn- key-text [] (if (chance 0.93) (pick key-pool) (scalar)))

;; --- layout

(defn- comment-text [] (str (pick ["; c" ";; c" ";c" "; ] } \" c"]) (note!)))
(defn- discard-text []
  (let [n (note!)]
    (case (int (rnd 4)) 0 (str "#_d" n) 1 (str "#_ {:d " n "}") 2 (str "#_ #_ d" n " e") (str "#_[ d" n " ; in\n ]"))))

(defn- wild-gap []
  (case (int (rnd 12))
    (0 1 2) " " 3 "\n" 4 ", " 5 "  " 6 " ,\n  " 7 (str " " (comment-text) "\n") 8 (str " " (discard-text) " ")
    9 "\t" 10 (str (comment-text) "\n   ") "\n\n "))

(defn- style [indent]
  (case (int (weighted 5 0 5 1 2 2))
    0 (let [sep (weighted 7 " " 3 ", " 1 "," 1 "  ")]
        {:open (constantly (if (chance 0.06) " " "")) :sep (constantly sep) :close (constantly (if (chance 0.06) " " ""))})
    1 (let [in (str "\n" indent (pick [" " "  "])) c (if (chance 0.3) 0.3 0.0) d (if (chance 0.15) 0.2 0.0)
            own-open (chance 0.25) own-close (chance 0.3) blank (if (chance 0.15) 0.3 0.0) comma (chance 0.1)
            before (fn [] (str (when comma ",") (when (chance c) (str " " (comment-text)))
                               (when (chance blank) "\n") in
                               (when (chance (/ c 2)) (str (comment-text) in))
                               (when (chance d) (str (discard-text) (if (chance 0.5) in " ")))))]
        {:open (fn [] (if own-open in "")) :sep before
         :close (fn [] (let [k (when (chance c) (str " " (comment-text)))]
                         (if (or k own-close) (str k "\n" indent) "")))})
    2 {:open (fn [] (if (chance 0.5) "" (wild-gap))) :sep wild-gap :close (fn [] (if (chance 0.5) "" (wild-gap)))}))

(defn- pair-gap []
  (weighted 30 " " 2 "  " 1 "\n     " 1 (str " " (comment-text) "\n  ") 1 (str " " (discard-text) " ")))

(defn- distinct-texts
  "Up to n texts from f whose values differ, also as the reader compares them."
  [n f]
  (loop [n n seen #{} out []]
    (if (zero? n)
      out
      (let [t (f) v (edn/read-string {:default tagged-literal} t)]
        (if (or (contains? seen v) (and (double? v) (Double/isNaN v))) (recur (dec n) seen out)
            (recur (dec n) (conj seen v) (conj out t)))))))

(declare form)

(defn- layout [st open close texts]
  (str open ((:open st))
       (when (seq texts) (str (first texts) (str/join (mapcat (fn [t] [((:sep st)) t]) (rest texts)))))
       ((:close st)) close))

(defn- coll-size [] (weighted 2 0 4 1 6 2 6 3 3 4 1 6))

(defn- coll [kind depth indent]
  (let [st (style indent) in (str indent " ") sub #(form (dec depth) in)]
    (case kind
      :vec (layout st "[" "]" (vec (repeatedly (coll-size) sub)))
      :list (layout st "(" ")" (vec (repeatedly (coll-size) sub)))
      :set (layout st "#{" "}" (distinct-texts (coll-size) #(if (chance 0.7) (scalar) (sub))))
      :maps (layout st "[" "]" (vec (repeatedly (inc (rnd 4)) #(coll :map (dec depth) in))))
      :map (let [ns? (chance 0.1)
                 ks (if ns?
                      (distinct (repeatedly (coll-size) #(pick [":a" ":b" ":host" ":port" "host" ":_/a" ":o/x" "\"s\"" "3"])))
                      (distinct-texts (coll-size) #(if (chance 0.96) (key-text) (coll (pick [:vec :map]) 0 in))))]
             (layout st (if ns? (if (chance 0.1) "#:db {" "#:db{") "{") "}"
                     (mapv (fn [k] (str k (pair-gap) (sub))) ks))))))

(defn- prefix []
  (cond (chance 0.05) (pick ["#foo/bar " "#t " "#profile "])
        (chance 0.05) (pick ["^:m " "^{:doc \"d\"} " "^String " "^:m ^:n "])))

(defn form
  "The text of a random form, at most depth collections deep."
  [depth indent]
  (if (or (<= depth 0) (chance 0.35))
    (if (chance 0.02) (str "#t " (scalar)) (scalar))
    (str (prefix) (coll (weighted 5 :map 3 :vec 1 :list 2 :set 2 :maps) depth indent))))

(defn document []
  (let [n (weighted 1 0 16 1 2 2 1 3 1 4)
        depth (weighted 1 1 4 2 5 3 1 4)
        top #(if (chance 0.93) (str (prefix) (coll (weighted 8 :map 2 :vec 1 :list 1 :set 2 :maps) depth "")) (scalar))
        between #(pick ["\n" "\n\n" "\n" " " (str "\n" (comment-text) "\n") (str " " (comment-text) "\n")])
        s (str (when (chance 0.2) (str (comment-text) "\n")) (when (chance 0.03) (str (discard-text) "\n"))
               (when (pos? n) (str (top) (str/join (repeatedly (dec n) #(str (between) (top))))))
               (weighted 12 "\n" 4 "" 1 "\n\n" 1 (str " " (comment-text)) 1 (str "\n" (comment-text) "\n")))]
    (if (chance 0.07) (str/replace s #"\r?\n" "\r\n") s)))

(def ^:private twins
  "Spellings of keys that differ as written; clojure.edn takes some pairs for one key."
  ["1" "+1" "1N" "0x1" "1.0" "1M" "10" "0xA" "[1]" "(1)" "0.0" "-0.0" ":db/a" ":a" "\"a\"" "a" "db/a" "1/2" "2/4" "{:a 1}" "#{1}" "\\a" "nil" "#a 1" "#b 1"])

(defn twin [] (pick twins))

(defn twin-keys "A map or a set of two keys that may be one." []
  (let [a (pick twins) b (pick twins)]
    (pick [(str "#{" a " " b "}") (str "{" a " 1 " b " 2}") (str "#:db{" a " 1 " b " 2}")])))

(defn mutate
  "s with one to three characters gone, doubled or replaced."
  [s]
  (reduce (fn [s _]
            (let [i (rnd (inc (count s))) j (min (count s) (inc i))]
              (case (int (rnd 4))
                0 (str (subs s 0 i) (subs s j))
                1 (str (subs s 0 i) (pick ["(" ")" "[" "]" "{" "}" "\"" "\\" "#" ";" "^" "'" "@" "~" ":" "/" "#_" "##" "#:" "\n" " " "0" "N" "#{"]) (subs s i))
                2 (str (subs s 0 i) (pick [")" "]" "}" "x" "1" " "]) (subs s j))
                (str (subs s 0 j) (subs s i)))))
          s (range (inc (rnd 3)))))

;; --- programs

(defn- key-spelling "How a path names key k of node m." [s m k]
  (let [v (e/value s k)]
    (if (and (:ns m) (or (keyword? v) (symbol? v)))
      (let [make (if (keyword? v) keyword symbol)]
        (pr-str (case (namespace v) nil (make (:ns m) (name v)) "_" (make (name v)) v)))
      (e/text s k))))

(defn- bare [n] (if (#{:tagged :meta} (:t n)) (recur (:form n)) n))

(defn- walk
  "A path into node as [segment-texts, node reached or nil]."
  [s node stop]
  (let [n (bare node) fs (vec (e/forms n))]
    (if (or (= :atom (:t n)) (empty? fs) (chance stop))
      [[] node]
      (let [i (rnd (count fs))
            [seg child]
            (case (:t n)
              :map (let [i (* 2 (quot i 2))] [(key-spelling s n (fs i)) (fs (inc i))])
              (:vec :list) (let [m (bare (fs i)) ks (when (= :map (:t m)) (partition 2 (e/forms m)))]
                             [(if (and (seq ks) (chance 0.5))
                                (let [[k v] (pick (vec ks))] (str "{" (key-spelling s m k) " " (e/text s v) "}"))
                                (str (if (chance 0.25) (- i (count fs)) i)))
                              (fs i)])
              :set [(e/text s (fs i)) (fs i)])
            seg (if (chance 0.07) "*" seg)
            [more end] (walk s child (min 1.0 (+ stop 0.15)))]
        [(into [seg] more) end]))))

(defn- path-text [segs]
  (let [segs (if (and (seq segs) (chance 0.12))
               (assoc segs (rnd (count segs)) (weighted 3 (key-text) 2 (str (- (rnd 9) 4)) 1 "*" 1 (str "{" (key-text) " " (scalar) "}")))
               segs)
        segs (if (chance 0.02) (conj segs (str "[" (scalar) "]")) segs)]
    (str "[" (str/join (weighted 20 " " 1 ", " 1 (str " " (comment-text) "\n")) segs) "]")))

(defn- literal [] (form (weighted 5 0 3 1 1 2) ""))

(defn- pairs [n f] (str/join " " (repeatedly n #(str (f) " " (literal)))))

(defn- function
  "A function and its arguments that fit the value v, mostly."
  [v key?]
  (let [i (model/inner v)
        kind (cond (chance 0.08) (pick [:map :num :coll :any]) (map? i) :map (number? i) :num (coll? i) :coll :else :any)
        ks (when (map? i) (filterv #(or (keyword? %) (string? %) (instance? Long %)) (keys i)))
        some-key (fn [] (if (and (seq ks) (chance 0.6)) (pr-str (pick ks)) (key-text)))
        any (fn [] (case (int (rnd 7)) 0 "not" (1 2) (str "str " (pick ["\"x\"" ":k" "7" "\"a\" \"b\""])) 3 "identity" 4 "str"
                         5 (str "conj " (literal)) (str "assoc " (pairs 1 key-text))))]
    (if key?
      (weighted 3 "identity" 3 "str \"k\"" 3 "str" 1 "not" 1 "inc")
      (case kind
        :map (case (int (rnd 14))
               (0 1 2) (str "assoc " (pairs (weighted 4 1 1 2) some-key))
               (3 4) (str "dissoc " (str/join " " (repeatedly (weighted 1 0 6 1 2 2) some-key)))
               (5 6) (str "merge " (if (chance 0.1) "nil" (coll :map 1 "")) (when (chance 0.2) (str " " (coll :map 0 ""))))
               7 (str "conj [" (some-key) " " (scalar) "]") 8 (str "into " (pick ["{:a 1 :z 2}" "[[:z 1]]" "nil" "{}" "[]"]))
               9 "keys" 10 "vals" 11 "sort" 12 (pick ["count" "first" "last"]) (any))
        :num (case (int (rnd 7)) (0 1) "inc" 2 "dec" 3 (str "+ " (pick ["1" "5" "1.5" "-3" "1 2"])) 4 (str "- " (pick ["1" "7" "0.5"]))
                   5 (str "* " (pick ["2" "3" "2.0" "-1"])) (any))
        :coll (case (int (rnd 11))
                (0 1 2) (str "conj " (literal) (when (chance 0.2) (str " " (literal))))
                (3 4) (str "into " (coll (pick [:vec :list :set :map]) 1 ""))
                (5 6) "sort" 7 "count" 8 (pick ["first" "last"])
                9 (str "assoc " (rnd 3) " " (literal)) (any))
        (any)))))

(defn- predicate [depth]
  (case (int (rnd (if (pos? depth) 12 9)))
    (0 1) (key-text) 2 (str "#{" (str/join " " (distinct-texts 3 scalar)) "}")
    (3 4) (str "{" (key-text) " " (scalar) "}")
    (5 6) (pick ["nil?" "some?" "string?" "keyword?" "symbol?" "number?" "integer?" "int?" "float?" "double?" "map?" "vector?"
                 "list?" "seq?" "set?" "coll?" "identity" "true?" "false?" "boolean?"])
    7 (pick ["odd?" "even?" "pos?" "neg?" "zero?" "empty?" "not-empty"])
    8 (pick ["map?" "number?" "coll?" "some?"])
    9 (str "(complement " (predicate (dec depth)) ")")
    10 (str "(every-pred " (pick ["number?" "map?" "coll?" "some?"]) " " (predicate (dec depth)) ")")
    (str "(some-fn " (predicate (dec depth)) " " (predicate (dec depth)) ")")))

(defn- lens-tail [depth]
  (case (int (rnd (if (pos? depth) 18 14)))
    (0 1 2) "each" 3 "all-values" 4 "all-keys" 5 "all-entries" 6 "indexed" 7 (str "(xth " (- (rnd 5) 1) (when (chance 0.3) (str " " (scalar))) ")")
    (8 9) (str "(only " (predicate 2) ")") 10 (str "(conditionally " (predicate 2) ")") 11 "maybe"
    12 (str "(select-entries " (pick ["[:a :b]" "#{:id :a}" "[:db/host]" "[\"s\" nil]"]) ")")
    13 (pick ["it" "nothing" "[0]" "[1]" "[:a]" "[*]"])
    14 (str "(+> " (lens-tail 0) " " (lens-tail 0) ")") 15 (str "(both " (lens-tail 0) " " (lens-tail 0) ")")
    16 (str "(combine " (lens-tail 0) " " (lens-tail (dec depth)) ")") (str "(*> " (lens-tail 0) " " (lens-tail (dec depth)) ")")))

(defn- lens [s node]
  (let [[segs _] (walk s node 0.35) p (path-text segs)]
    (case (int (rnd 10))
      (0 1) p 2 (str "(in " p (when (chance 0.5) (str " " (scalar))) ")") (3 4) (lens-tail 2)
      (5 6 7) (str "(*> " p " " (lens-tail 1) ")") 8 (str "(*> " p " " (lens-tail 0) " " (lens-tail 1) ")")
      (str "(+> " p " " (path-text (first (walk s node 0.35))) ")"))))

(defn- foci [forms l]
  (let [r (binding [model/*seen* nil] (model/run forms (e/values (str "(view " l ")"))))]
    (:forms r)))

(def ^:private broken
  ["(assoc-in :a 1)" "(assoc-in [:a])" "(frob)" "(update-in [:a])" "(update-in [:a] frob)" "(dissoc-in [])" "(view)" "(view (frob))"
   "(update [:a] put 1)" "(update [:a] (put 1 2))" "(delete)" "(assoc-in [:a] 1" "assoc" "(view (only frob?))" "(get-in)" "[]" "(assoc-in [:a] $nope)"
   "(update (combine each) inc)" "(assoc :a 'x)" "(assoc-in [] #\"x\")" "(conj @x)" "(conj #(f))" "(assoc :a)" "(view-single each)" "(view (xth :a))"])

(defn op
  "The text of one op for document s."
  [s last?]
  (let [nodes (vec (e/forms (e/parse s))) forms (e/values s)
        node (if (seq nodes) (pick nodes) {:t :atom :s 0 :e 0})
        val-at (fn [n] (when (and n (< (:s n) (:e n))) (e/value s n)))]
    (case (int (weighted 10 0 9 1 7 2 (if last? 5 0) 3 5 4 9 5 6 6 (if last? 5 0) 7 1 8))
      0 (let [[segs end] (walk s node 0.25) n (bare end)
              segs (if (and (chance 0.5) (#{:map :vec :list} (:t n)))
                     (into segs (concat [(if (= :map (:t n)) (key-text) (str (count (e/forms n))))]
                                        (when (chance 0.2) [(key-text)]) (when (chance 0.05) [(key-text)])))
                     segs)]
          (str "(assoc-in " (path-text segs) " " (literal) ")"))
      1 (let [[segs end] (walk s node 0.25) segs (if (chance 0.08) (conj segs (key-text)) segs)]
          (str "(update-in " (path-text segs) " " (function (val-at end) false) ")"))
      2 (let [[segs _] (walk s node 0.1)] (str "(dissoc-in " (path-text (if (seq segs) segs [(key-text)])) ")"))
      3 (str "(get-in " (path-text (first (walk s node 0.25))) ")")
      4 (str "(" (function (first forms) false) ")")
      5 (let [l (lens s node) fs (vec (foci forms l)) v (when (seq fs) (pick fs))
              entry? (and (vector? v) (nil? (meta v)) (= 2 (count v)))
              f (cond (and (keyword? v) (chance 0.8)) (str "(put " (key-text) ")")
                      (and entry? (chance 0.8)) (str "(put [" (key-text) " " (literal) "])")
                      (chance 0.25) (str "(put " (literal) ")")
                      :else (function v false))]
          (str "(update " l " " (if (and (chance 0.3) (not (str/starts-with? f "("))) (str "(" f ")") f) ")"))
      6 (str "(delete " (lens s node) ")")
      7 (str "(" (weighted 5 "view" 1 "view-single") " " (lens s node) ")")
      8 (pick broken))))

(defn program
  "Up to n ops for s: each is generated for the document the model says the ops before it leave."
  [s n run-model]
  (loop [n n s s ops []]
    (if (zero? n)
      ops
      (let [o (op s (or (= 1 n) (chance 0.15))) s2 (run-model s o)]
        (recur (if s2 (dec n) 0) (or s2 s) (conj ops o))))))

(defn separator [] (weighted 6 " " 3 "\n" 1 (str " " (comment-text) "\n") 1 ""))
(defn op-count [] (weighted 8 1 6 2 4 3 2 4 1 5 1 6))
(defn bound
  "op with its last literal bound to a name, or nil: [op name text]."
  [o]
  (when-let [[_ head lit] (and (chance 0.08) (re-matches #"(?s)(\(assoc-in \[[^\]]*\] )(.*)\)" o))]
    [(str head "$v)") "v" lit]))
