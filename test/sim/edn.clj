(ns sim.edn
  "A small EDN reader that keeps positions, comments, commas and discards.

  sim.model and sim.layout read documents through it. It shares nothing with sedn or
  clz-reader; sim.docs checks every value it reads against clojure.edn."
  (:require [clojure.edn :as edn]
            [clojure.string :as str]
            [flatland.ordered.map :refer [ordered-map]]
            [flatland.ordered.set :refer [ordered-set]]))

(defn- bad! [pos why]
  (throw (ex-info why {:edn :bad :pos pos})))

(def ^:private ends #{\space \, \tab \newline \return \formfeed \( \) \[ \] \{ \} \" \; \\ \^})
(def ^:private blank #{\space \, \tab \newline \return \formfeed})

(defn- run-end
  "The first index from i on where p holds of the character, or the end of s."
  [^String s i p]
  (let [n (.length s)]
    (loop [i i]
      (if (or (>= i n) (p (.charAt s i))) i (recur (inc i))))))

(def ^:private atom-value
  (memoize (fn [text] (edn/read-string {:default tagged-literal} text))))

(defn- string-end [^String s start]
  (let [n (.length s)]
    (loop [i (inc start)]
      (cond (>= i n) (bad! start "unterminated string")
            (= \\ (.charAt s i)) (recur (+ i 2))
            (= \" (.charAt s i)) (inc i)
            :else (recur (inc i))))))

(declare read-form read-items)

(defn- trivia
  "The comment, blank run or discard at i, or nil."
  [^String s i]
  (let [c (.charAt s i)]
    (cond
      (blank c) {:t :ws :s i :e (run-end s i (complement blank))}
      (= \; c) {:t :comment :s i :e (run-end s i #{\newline \return})}
      (and (= \# c) (< (inc i) (.length s)) (= \_ (.charAt s (inc i))))
      (let [f (read-form s (+ i 2))]
        {:t :discard :s i :e (:e f) :form f}))))

(defn- read-form
  "The next form at or after i, past trivia."
  [^String s i]
  (when (>= i (.length s)) (bad! i "a form is missing"))
  (if-let [t (trivia s i)]
    (recur s (:e t))
    (let [c (.charAt s i)
          coll (fn [t open close]
                 (let [[items e] (read-items s (+ i open) close)]
                   {:t t :s i :e e :body (+ i open) :items items}))]
      (case c
        \[ (coll :vec 1 \])
        \( (coll :list 1 \))
        \{ (coll :map 1 \})
        (\] \) \}) (bad! i "unexpected closer")
        \" (let [e (string-end s i)] {:t :atom :s i :e e})
        \^ (let [m (read-form s (inc i)) f (read-form s (:e m))]
             {:t :meta :s i :e (:e f) :meta m :form f})
        \\ (if (= (inc i) (.length s))
             (bad! i "a character is missing")
             {:t :atom :s i :e (run-end s (+ i 2) ends)})
        \# (let [d (if (< (inc i) (.length s)) (.charAt s (inc i)) \space)]
             (cond
               (= \{ d) (coll :set 2 \})
               (= \# d) {:t :atom :s i :e (run-end s (+ i 2) ends)}
               (= \: d) (let [e (run-end s (+ i 2) ends)
                              f (read-form s e)]
                          (when-not (and (= :map (:t f)) (> e (+ i 2))) (bad! i "a map is missing"))
                          (assoc f :s i :ns (subs s (+ i 2) e)))
               (Character/isLetter ^char d)
               (let [e (run-end s (inc i) ends) f (read-form s e)]
                 {:t :tagged :s i :e (:e f) :tag (symbol (subs s (inc i) e)) :form f})
               :else (bad! i "unknown dispatch")))
        {:t :atom :s i :e (run-end s i ends)}))))

(defn- read-items
  "The items (forms and trivia) from i to the closer, or to the end when close is nil."
  [^String s i close]
  (loop [i i items []]
    (cond
      (>= i (.length s)) (if close (bad! i "unterminated collection") [items i])
      (= close (.charAt s i)) [items (inc i)]
      :else (let [x (or (trivia s i) (read-form s i))]
              (recur (:e x) (conj items x))))))

(defn trivia? [x] (contains? #{:ws :comment :discard} (:t x)))
(defn forms [node] (remove trivia? (:items node)))
(defn text [s node] (subs s (:s node) (:e node)))

(def ^:private ^:dynamic *twice* "Collects the groups of equal keys and members instead of an error; an atom." nil)

(defn- distinct! [node ks]
  (when-not (apply distinct? ::none ks)
    (if *twice*
      (swap! *twice* into (filter next (vals (group-by identity ks))))
      (bad! (:s node) "duplicate key"))))

(defn in-ns "Key k as a map #:n{} reads it." [n k]
  (if (or (keyword? k) (symbol? k))
    (let [make (if (keyword? k) keyword symbol)]
      (case (namespace k) nil (make n (name k)) "_" (make (name k)) k))
    k))

(defn value
  "The Clojure value of node. Maps and sets keep the order of the text. With src, every
  collection carries :sim/src, its node, in its metadata, so that sim.layout can tell what a
  collection of the result was made from."
  ([s node] (value s node nil))
  ([s node src]
   (let [v (fn [n] (value s n src))
         mark (fn [x] (if src (vary-meta x assoc src node) x))]
     (case (:t node)
       :atom (try (atom-value (text s node))
                  (catch Exception e (bad! (:s node) (ex-message e))))
       :vec (mark (mapv v (forms node)))
       :list (mark (apply list (map v (forms node))))
       :set (let [xs (map v (forms node))] (distinct! node xs) (mark (into (ordered-set) xs)))
       :map (let [kvs (map v (forms node))
                  _ (when (odd? (count kvs)) (bad! (:s node) "odd map"))
                  kvs (partition 2 kvs)
                  kvs (if-let [n (:ns node)] (map (fn [[k x]] [(in-ns n k) x]) kvs) kvs)]
              (distinct! node (map first kvs))
              (cond-> (mark (into (ordered-map) (map vec) kvs))
                (:ns node) (vary-meta assoc :sim/ns (:ns node))))
       :tagged (tagged-literal (:tag node) (v (:form node)))
       :meta (let [m (value s (:meta node)) x (v (:form node))
                   m (cond (map? m) m (keyword? m) {m true} (or (symbol? m) (string? m)) {:tag m}
                           :else (bad! (:s node) "metadata of an unknown kind"))]
               (when-not (instance? clojure.lang.IObj x) (bad! (:s node) "metadata on a value that takes none"))
               (vary-meta x #(merge m %)))))))

(defn parse
  "The document s as a node of type :doc whose items are the top-level forms and trivia."
  [^String s]
  (let [[items e] (read-items s 0 nil)]
    {:t :doc :s 0 :e e :body 0 :items items}))

(defn values
  "The top-level values of s, without positions."
  [s]
  (mapv #(value s %) (forms (parse s))))

(defn own-meta [x]
  (not-empty (dissoc (meta x) :sim/src :sim/prog :sim/ns)))

(defn canon
  "x as plain data that = tells apart as sedn's documents do: a list is not a vector, metadata
  counts, NaN equals itself. With ordered?, the order of map entries and set members counts."
  ([x] (canon x false))
  ([x ordered?]
   (let [c #(canon % ordered?)
         body (cond
                (map? x) (let [es (map (fn [[k v]] [(c k) (c v)]) x)]
                           [:map (if ordered? (vec es) (into {} es))])
                (set? x) [:set (if ordered? (mapv c x) (into #{} (map c) x))]
                (vector? x) [:vec (mapv c x)]
                (sequential? x) [:list (mapv c x)]
                (tagged-literal? x) [:tagged (:tag x) (c (:form x))]
                (and (double? x) (Double/isNaN x)) :nan
                (instance? clojure.lang.BigInt x) [:N x]
                (decimal? x) [:M (str x)]
                :else x)]
     (if-let [m (own-meta x)] [:meta (into {} (map (fn [[k v]] [(canon k) (canon v)])) m) body] body))))

(defn- reader-key
  "x as clz-reader compares keys: an integer with N, a decimal of another scale, a list beside a
  vector, and maps and sets in another order are other keys (README, Limitations)."
  [x]
  (cond (map? x) [:map (mapv (fn [[k v]] [(reader-key k) (reader-key v)]) x)]
        (set? x) [:set (mapv reader-key x)]
        (vector? x) [:vec (mapv reader-key x)]
        (sequential? x) [:list (mapv reader-key x)]
        (tagged-literal? x) [:tagged (:tag x) (reader-key (:form x))]
        :else (canon x)))

(defn missed-twins?
  "Whether s is EDN but for keys or members that are equal, all of them pairs clz-reader is known
  to miss."
  [s]
  (let [found (atom [])]
    (and (try (binding [*twice* found] (values s) true) (catch clojure.lang.ExceptionInfo _ false))
         (seq @found)
         (every? #(apply distinct? (map reader-key %)) @found))))

;; --- tokens of a text that may not be EDN

(defn lexemes
  "The tokens of any text: [{:k kind :t text}]. Kinds: :string, :open (a string without its end),
  :char, :mark (brackets, ^ and #_) and :atom. Comments and blanks are left out."
  [^String s]
  (let [n (.length s) at (fn [i] (when (< i n) (.charAt s i)))]
    (loop [i 0 out []]
      (if (>= i n)
        out
        (let [c (.charAt s i)
              tok (fn [k e] {:k k :t (subs s i e) :next (at e)})
              more (fn [t] (conj out t))]
          (cond
            (blank c) (recur (inc i) out)
            (= \; c) (recur (run-end s i #{\newline}) out)
            (= \" c) (let [e (try (string-end s i) (catch clojure.lang.ExceptionInfo _ nil))]
                       (if (and e (<= e n)) (recur (long e) (more (tok :string e))) (recur n (more (tok :open n)))))
            (= \\ c) (let [e (if (< (inc i) n) (run-end s (+ i 2) ends) n)] (recur (long e) (more (tok :char e))))
            (#{\( \) \[ \] \{ \} \^} c) (recur (inc i) (more (tok :mark (inc i))))
            (and (= \# c) (#{\_ \{} (at (inc i)))) (recur (+ i 2) (more (tok :mark (+ i 2))))
            :else (let [e (run-end s (inc i) ends)] (recur (long e) (more (tok :atom e))))))))))

(defn unclean?
  "Whether a text cannot be cut into tokens with certainty."
  [s]
  (boolean (or (re-find #"\r(?!\n)" s) (some #(or (= :open (:k %)) (and (= :char (:k %)) (#{\; \" \\ \^} (:next %)))) (lexemes s)))))

(defn reader-limit
  "Why clz-reader may read s otherwise than clojure.edn, by a limit that README names or that is
  filed there, or nil: a colon inside a token, a token that is not ASCII, a character literal that
  runs into what follows it or touches what stands before it."
  [s]
  (let [colon? (fn [^String t] (str/includes? (subs t (min (count t) (if (str/starts-with? t "#:") 2 1))) ":"))]
    (some (fn [{:keys [k t next]}]
            (case k
              :atom (cond (re-find #"[^\x00-\x7f]" t) :a-token-outside-ASCII
                          (colon? t) :a-colon-inside-a-token
                          (= \\ next) :a-character-that-touches-a-token)
              :char (cond (re-find #"[^\x00-\x7f]" t) :a-token-outside-ASCII
                          (#{\; \" \\ \^} next) :a-character-that-runs-on)
              nil))
          (lexemes s))))

(defn spelled
  "The numbers of s that are not written as Clojure prints them, by value: {10 0xA, 11 +11}."
  [s]
  (into {} (for [{:keys [k t]} (lexemes s)
                 :when (and (= :atom k) (re-matches #"[+-]?\d.*" t))
                 :let [v (try (atom-value t) (catch Exception _ nil))]
                 :when (and (number? v) (not (double? v)) (or (not (instance? Long v)) (not= t (str v))))]
             [v t])))

(defn two-spellings?
  "Whether s writes one integer in two ways (10 and +10), which its value does not tell."
  [s]
  (let [ts (distinct (keep (fn [{:keys [k t]}] (when (and (= :atom k) (re-matches #"[+-]?\d.*" t)) t)) (lexemes s)))
        vs (filter integer? (keep #(try (atom-value %) (catch Exception _ nil)) ts))]
    (not= (count vs) (count (distinct vs)))))
