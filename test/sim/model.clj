(ns sim.model
  "What docs/GUIDE.md says a program does, on Clojure values.

  The functions are Clojure's own and the lenses are written from traversy's README and docstrings.
  Three outcomes: a result; an error (sedn exits 2 and changes nothing); or 'unsaid', where the
  documentation promises nothing about the value. An unsaid case is still run and checked for
  valid output, but its value is not compared. sim.docs counts them by reason."
  (:require [flatland.ordered.map :refer [ordered-map]]
            [flatland.ordered.set :refer [ordered-set]]
            [sim.edn :refer [canon]]))

(def ^:dynamic *spelled* "sim.edn/spelled of the document and the program." {})
(def ^:dynamic *made* "The integers that ops have worked out; an atom." nil)

(def ^:dynamic *seen* "Counts what the ops met; an atom, or nil." nil)
(defn- saw! [& k] (when *seen* (swap! *seen* update (vec k) (fnil inc 0))))

(defn- fail! [& why] (throw (ex-info (apply str why) {:model :error})))
(defn- unsaid! [why] (throw (ex-info why {:model :unsaid :why why})))

;; --- values

(defn inner
  "The value under tags: a path walks through them."
  [v]
  (if (tagged-literal? v) (recur (:form v)) v))

(defn- rewrap [old new]
  (if (tagged-literal? old) (tagged-literal (:tag old) (rewrap (:form old) new)) new))

(defn- same? "Equal as written." [a b] (= (canon a) (canon b)))
(defn- seq-like? [c] (and (sequential? c) (not (tagged-literal? c))))

(defn- like
  "xs as a collection of the kind and with the metadata of c. Set members that become equal: the
  first stays."
  [c xs]
  (with-meta (cond (vector? c) (vec xs) (set? c) (into (ordered-set) xs) :else (apply list xs)) (meta c)))

(defn- key-of "The key of m that is written as k, in a vector, or nil." [m k]
  (first (keep (fn [x] (when (same? x k) [x])) (keys m))))

(defn- holds? "The selector {:k v}: el is a map holding those entries." [el sel]
  (let [m (inner el)]
    (and (map? m)
         (every? (fn [[k v]] (when-let [[k'] (key-of m k)] (same? (get m k') v))) (inner sel)))))

(defn- odd-integer?
  "Whether x stands in the text as an integer that is not decimal (0xA, 012). The value alone does
  not tell, so one that an op also worked out is not judged."
  [x]
  (when (and (instance? Long x) (contains? *spelled* x) (not (re-matches #"[+-]?(0|[1-9]\d*)" (*spelled* x))))
    (when (contains? @*made* x) (unsaid! "an integer in two spellings"))
    true))

(defn- put-key
  "m with v at k. A key that reads the same as one written otherwise is refused."
  [m k v]
  (if-let [[k'] (key-of m k)]
    (assoc m k' v)
    (if (contains? m k) (fail! "a key that is there in another spelling") (assoc m k v))))

;; --- paths

(defn- at-index [c i]
  (let [n (count c) i (if (neg? i) (+ n i) i)]
    (when (< -1 i n) i)))

(defn- steps
  "Where seg leads from v: the keys (of a map) or positions (of the rest) it names, or why it
  leads nowhere: :missing, :nothing (v is nil), :scalar or :not-an-index."
  [v seg]
  (let [c (inner v) all? (= '* seg) sel? (map? (inner seg))
        where (fn [p] (keep-indexed (fn [i x] (when (p x) i)) c))]
    (cond
      (nil? c) (if (nil? v) :nothing :scalar)
      (map? c) (cond all? (vec (keys c)) :else (or (key-of c seg) :missing))
      (not (coll? c)) :scalar
      all? (vec (range (count c)))
      sel? (vec (where #(holds? % seg)))
      (set? c) (or (not-empty (vec (where #(same? % seg)))) :missing)
      (and (int? seg) (not (odd-integer? seg))) (if-let [i (at-index c seg)] [i] :missing)
      :else :not-an-index)))

(defn- child [v step] (let [c (inner v)] (if (map? c) (get c step) (nth (seq c) step))))

(defn- change [v ss f]
  (let [c (inner v) hit (set ss)]
    (rewrap v (if (map? c)
                (reduce (fn [m k] (assoc m k (f (get m k)))) c ss)
                (like c (map-indexed (fn [i x] (if (hit i) (f x) x)) c))))))

(defn- select
  "The values path names in v."
  ([v path] (select v path false))
  ([v path op?]
   (if (empty? path)
     [v]
     (let [ss (steps v (first path))]
       (saw! :path (if (vector? ss) (if (seq ss) :hit :hit-none) ss))
       (when (and op? (= :not-an-index ss)) (fail! "not an index"))
       (if (vector? ss) (doall (mapcat #(select (child v %) (rest path) op?) ss)) [])))))

(defn- fan? [v seg]
  (or (= '* seg) (and (map? (inner seg)) (coll? (inner v)) (not (map? (inner v))))))

(defn- write
  "v with f applied at path, building what is missing. ::none when there was nothing and nothing
  is to be written."
  [v [seg & more :as path] f]
  (if (empty? path)
    (f v)
    (let [c (inner v) ss (steps v seg)
          fresh #(write nil more f)
          add (fn [g] (let [x (fresh)] (if (= ::none x) v (rewrap v (g x)))))]
      (saw! :path (cond (vector? ss) (if (seq ss) :hit :hit-none) (= :missing ss) :create :else ss))
      (cond
        (vector? ss) (if (and (set? c) (not (fan? v seg)))
                       (fail! "a set member cannot be changed in place")
                       (change v ss (fn [x] (let [r (write x more f)] (if (= ::none r) x r)))))
        (= :scalar ss) (fail! "not a collection")
        (= :not-an-index ss) (fail! "not an index")
        (= :nothing ss) (if (= '* seg) (if (nil? v) ::none v)
                            (let [x (fresh)] (if (= ::none x) ::none (ordered-map seg x))))
        (map? c) (add #(put-key c seg %))
        (set? c) (fail! "not in the set")
        (= seg (count c)) (add #(like c (concat c [%])))
        :else (fail! "index out of range")))))

(defn- through-member!
  "dissoc-in inside a set member that the path names: update-in refuses to change one, and no
  page says what dissoc-in does."
  [v path]
  (when (< 1 (count path))
    (let [ss (steps v (first path))]
      (when (vector? ss)
        (when (and (set? (inner v)) (not (fan? v (first path))))
          (unsaid! "dissoc-in inside a set member"))
        (run! #(through-member! (child v %) (rest path)) ss)))))

(defn- edit-existing
  "v with f applied to what path names, as update through traversy's in: nothing is created."
  [v path f]
  (if (empty? path)
    (f v)
    (let [ss (steps v (first path))]
      (saw! :path (if (vector? ss) (if (seq ss) :hit :hit-none) ss))
      (if (vector? ss) (change v ss #(edit-existing % (rest path) f)) v))))

;; --- functions

(defn- num! [x]
  (cond (odd-integer? x) (fail! "arithmetic takes decimal integers")
        (instance? Long x) x
        (and (double? x) (not (Double/isNaN x)) (not (Double/isInfinite x))) x
        (number? x) (fail! "arithmetic takes 64-bit integers and finite floats")
        :else (fail! "not a number")))

(defn- arith [f x args]
  (when (empty? args) (fail! "+ - * take a number"))
  (let [r (try (reduce f (num! x) (map num! args))
               (catch ArithmeticException _ (fail! "integer overflow")))]
    (cond (instance? Long r) (do (swap! *made* conj r) r)
          (Double/isInfinite r) (fail! "a result that is not finite")
          :else r)))

(defn- entry? [x] (and (vector? x) (= 2 (count x))))

(defn- conj* [c x]
  (let [i (inner c)]
    (cond
      (nil? i) (with-meta [x] nil)
      (map? i) (cond (map? x) (rewrap c (reduce (fn [m [k v]] (put-key m k v)) i x))
                     (entry? x) (rewrap c (put-key i (first x) (second x)))
                     (nil? x) c
                     (tagged-literal? x) (unsaid! "conj of a tagged value onto a map")
                     :else (fail! "conj onto a map takes a map or a pair"))
      (coll? i) (rewrap c (conj i x))
      :else (fail! "conj takes a collection"))))

(defn- elements [x what]
  (let [i (inner x)]
    (cond (nil? i) []
          (map? i) (map (fn [[k v]] [k v]) i)
          (coll? i) (seq i)
          :else (fail! what " takes a collection"))))

(defn- plain-number? [x]
  (or (and (instance? Long x) (not (odd-integer? x)))
      (and (double? x) (not (Double/isNaN x)) (not (Double/isInfinite x)))))

(defn- before
  "The order of sort: decimal integers and finite floats by value, then the rest by their text,
  strings among themselves by their characters."
  [a b]
  (let [na (plain-number? a) nb (plain-number? b) text #(get *spelled* % (pr-str %))]
    (cond (and na nb) (let [c (compare a b)]
                        (when (and (zero? c) (not= a b)) (unsaid! "sort of an integer and a float of one value"))
                        c)
          na -1 nb 1
          (and (string? a) (string? b)) (compare a b)
          :else (compare (text a) (text b)))))

(defn- sort* [c]
  (let [i (inner c) ks (if (map? i) (keys i) (when (coll? i) i))]
    (cond
      (nil? i) (unsaid! "sort of nil")
      (not (coll? i)) (fail! "cannot sort")
      ;; the text of a collection has a layout, and that of a tagged value has too
      (some #(or (coll? %) (tagged-literal? %)) ks) (unsaid! "sort of collections or tagged values")
      (and (map? i) (:sim/ns (meta i))) (unsaid! "sort of a #:ns map")
      (map? i) (rewrap c (with-meta (into (ordered-map) (map (fn [[k v]] [k v])) (sort-by key before i)) (meta i)))
      :else (rewrap c (like i (sort before i))))))

(defn- str* [x args]
  (let [plain? #(or (nil? %) (string? %) (keyword? %) (symbol? %) (boolean? %) (char? %) (instance? Long %))
        ;; strings and characters by what they are, the rest as written
        text (fn [v] (if-let [t (and (instance? Long v) (*spelled* v))]
                       (if (contains? @*made* v) (unsaid! "an integer in two spellings") t)
                       (str v)))]
    (if (every? plain? (cons x args)) (apply str (map text (cons x args))) (unsaid! "str of a collection or an unusual number"))))

(declare write-key remove-at)

(defn- index-only
  "In the arguments of a function * and {:k v} are no selectors, so in a vector they name nothing."
  [k ss]
  (if (int? k) ss :not-an-index))

(defn- call [f x args]
  (saw! :fn f)
  (let [i (inner x)]
    (when (and (nil? i) (tagged-literal? x)) (unsaid! "a function of a tagged nil"))
    (case f
      identity x
      put (first args)
      inc (arith + x [1])
      dec (arith - x [1])
      + (arith + x args)
      - (arith - x args)
      * (arith * x args)
      not (not x)
      str (str* x args)
      count (if (or (nil? i) (coll? i)) (let [n (long (count i))] (swap! *made* conj n) n) (fail! "cannot count"))
      sort (sort* x)
      keys (cond (nil? i) nil (map? i) (vec (keys i)) :else (fail! "keys takes a map"))
      vals (cond (nil? i) nil (map? i) (vec (vals i)) :else (fail! "vals takes a map"))
      first (first (elements x "first"))
      last (last (elements x "last"))
      conj (reduce conj* x args)
      into (reduce conj* x (mapcat #(elements % "into") args))
      ;; nil adds nothing, to whatever is there
      merge (cond (every? nil? args) x
                  (not (or (nil? i) (map? i))) (fail! "merge into something that is not a map")
                  (not-every? #(or (nil? %) (map? %)) args) (fail! "merge of something that is not a map")
                  (and (nil? i) (every? nil? args)) nil
                  :else (reduce conj* (if (nil? i) (ordered-map) x) args))
      assoc (do (when (or (empty? args) (odd? (count args))) (fail! "assoc takes key value pairs"))
                (reduce (fn [c [k v]]
                          (when (set? (inner c)) (fail! "assoc onto a set"))
                          (write-key c k v))
                        x (partition 2 args)))
      dissoc (cond (or (nil? i) (empty? args)) x
                   (map? i) (rewrap x (reduce (fn [m k] (if-let [[k'] (key-of m k)] (dissoc m k') m)) i args))
                   (sequential? i) (reduce (fn [c k]
                                             (let [ss (steps c k)]
                                               (when (= :not-an-index (index-only k ss)) (fail! "not an index"))
                                               (if (vector? ss) (remove-at c [[[:nth (first ss)]]]) c)))
                                           x args)
                   :else (unsaid! "dissoc from a set or a scalar"))
      (fail! "no function " f))))

(defn- write-key
  "assoc of one key; unlike in a path, * and {:k v} are keys like any other."
  [c k v]
  (let [i (inner c)]
    (if (or (nil? i) (map? i))
      (if (nil? i) (ordered-map k v) (rewrap c (put-key i k v)))
      (if (int? k) (write c [k] (constantly v)) (fail! "not an index")))))

;; --- predicates

(declare pred)

(defn- int-like? [x] (or (instance? Long x) (integer? x)))

(defn- named-pred [p]
  (let [flat (fn [f] (fn [x] (when (and (tagged-literal? x) (not (coll? (inner x))))
                               (unsaid! "a predicate on a tagged scalar"))
                       (f (inner x))))
        numeric (fn [f] (flat (fn [x] (if (number? x) (f x) (fail! p " takes a number")))))
        integral (fn [f] (flat (fn [x] (if (int-like? x) (f x) (fail! p " takes an integer")))))
        sized (fn [f] (flat (fn [x] (if (or (nil? x) (coll? x) (string? x)) (f x) (fail! p " takes a collection")))))
        list-like? #(and (seq-like? %) (not (vector? %)))]
    (case p
      nil? nil? some? some? identity identity
      true? (flat true?) false? (flat false?) boolean? (flat boolean?) string? (flat string?)
      keyword? (flat keyword?) symbol? (flat symbol?) number? (flat number?)
      integer? (flat integer?) int? (flat int?) float? (flat float?) double? (flat double?)
      map? (flat map?) vector? (flat vector?) list? (flat list-like?) seq? (flat list-like?)
      set? (flat set?) coll? (flat coll?)
      empty? (sized empty?) not-empty (sized not-empty)
      odd? (integral odd?) even? (integral even?)
      pos? (numeric pos?) neg? (numeric neg?) zero? (numeric zero?)
      (fail! p " is not a predicate"))))

(defn- pred [p]
  (cond
    (keyword? p) (fn [x] (let [m (inner x)] (when (map? m) (when-let [[k] (key-of m p)] (get m k)))))
    (set? p) (fn [x] (boolean (some #(same? % x) p)))
    (map? p) (fn [x] (holds? x p))
    (symbol? p) (named-pred p)
    (and (seq? p) (seq p))
    (let [[f & args] p]
      (case f
        complement (if (= 1 (count args)) (complement (pred (first args))) (fail! "complement takes one"))
        every-pred (if (seq args) (let [ps (mapv pred args)] (fn [x] (every? #(% x) ps))) (fail! "every-pred takes predicates"))
        some-fn (if (seq args) (let [ps (mapv pred args)] (fn [x] (some #(% x) ps))) (fail! "some-fn takes predicates"))
        (fail! "not a predicate")))
    :else (fail! "not a predicate")))

;; --- lenses: :view x gives the foci, :upd f x the changed value, as in traversy. :locs gives
;; the places of the foci, for delete, which traversy does not have.

(defn- entries [m] (map (fn [[k v]] [k v]) m))

(defn- from-entries [m es]
  (doseq [e es] (when-not (entry? e) (fail! "an entry is a [key value] vector")))
  (when-not (apply distinct? ::none (map first es)) (fail! "a key would be in the map twice"))
  (with-meta (into (ordered-map) es) (meta m)))

(def ^:private it {:view list :upd (fn [f x] (f x)) :locs (fn [x] [[[] x]])})
(def ^:private nothing {:view (constantly ()) :upd (fn [_ x] x) :locs (constantly ())})

(def ^:private each
  {:view (fn [x] (let [c (inner x)] (cond (map? c) (entries c) (coll? c) (seq c))))
   :upd (fn [f x] (let [c (inner x)]
                    (cond (map? c) (rewrap x (from-entries c (mapv f (entries c))))
                          (coll? c) (rewrap x (like c (mapv f c)))
                          :else x)))
   :locs (fn [x] (let [c (inner x)]
                   (cond (map? c) (map (fn [e] [[[:entry (first e)]] e]) (entries c))
                         (coll? c) (map-indexed (fn [i e] [[[:nth i]] e]) c))))})

(defn- no-map! [what x]
  (when (map? (inner x)) (fail! what " takes a sequence, not a map")))

(def ^:private indexed
  {:view (fn [x] (no-map! "indexed" x) (let [c (inner x)] (when (coll? c) (map-indexed vector c))))
   :upd (fn [f x] (no-map! "indexed" x)
          (let [c (inner x)]
            (if (coll? c)
              (rewrap x (like c (map-indexed (fn [i e] (let [r (f [i e])]
                                                         (when-not (and (entry? r) (= i (first r)))
                                                           (fail! "the index of an element cannot change"))
                                                         (second r))) c)))
              x)))
   :locs (fn [x] (no-map! "indexed" x)
           (let [c (inner x)] (when (coll? c) (map-indexed (fn [i e] [[[:pair i]] [i e]]) c))))})

(defn- xth [n nf]
  (when-not (int? n) (fail! "xth takes an index"))
  (let [spot (fn [x] (no-map! "xth" x) (let [c (inner x)] (when (coll? c) (at-index c n))))]
    {:view (fn [x] (if-let [i (spot x)] [(nth (seq (inner x)) i)] nf))
     :upd (fn [f x] (if-let [i (spot x)] (change x [i] f) x))
     :locs (fn [x] (when-let [i (spot x)] [[[[:nth i]] (nth (seq (inner x)) i)]]))}))

(defn- path-locs [v path]
  (if (empty? path)
    [[[] v]]
    (let [ss (steps v (first path)) kind (if (map? (inner v)) :val :nth)]
      (when (vector? ss)
        (mapcat (fn [s] (map (fn [[l x]] [(cons [kind s] l) x]) (path-locs (child v s) (rest path)))) ss)))))

(defn- in [path nf]
  (when-not (vector? path) (fail! "a path is a vector"))
  {:view (fn [x] (or (seq (select x path)) nf))
   :upd (fn [f x] (edit-existing x path f))
   :locs (fn [x] (path-locs x path))})

(defn- combine [outer inner]
  {:view (fn [x] (mapcat (:view inner) ((:view outer) x)))
   :upd (fn [f x] ((:upd outer) #((:upd inner) f %) x))
   :locs (fn [x] (mapcat (fn [[l y]] (map (fn [[l2 z]] [(concat l l2) z]) ((:locs inner) y)))
                         ((:locs outer) x)))})

(defn- both [a b]
  {:view (fn [x] (concat ((:view a) x) ((:view b) x)))
   :upd (fn [f x] ((:upd b) f ((:upd a) f x)))
   :locs (fn [x] (let [la (doall ((:locs a) x))]
                   (concat la (if (some (comp empty? first) la)
                                (try (doall ((:locs b) x))
                                     (catch clojure.lang.ExceptionInfo _ (unsaid! "an error beside a delete of the whole value")))
                                ((:locs b) x)))))})

(defn- conditionally [p]
  {:view (fn [x] (if (p x) [x] []))
   :upd (fn [f x] (if (p x) (f x) x))
   :locs (fn [x] (if (p x) [[[] x]] []))})

(defn- lens [l]
  (saw! :lens (cond (symbol? l) l (vector? l) :path (seq? l) (first l) :else :bad))
  (cond
    (vector? l) (in l nil)
    (symbol? l) (case l
                  it it nothing nothing (each all-entries) each indexed indexed
                  all-values (combine each (in [1] nil))
                  all-keys (combine each (in [0] nil))
                  maybe (conditionally some?)
                  (fail! l " is not a lens"))
    (and (seq? l) (seq l))
    (let [[f & [a b :as args]] l n (count args)
          want (fn [& ns] (when-not (some #{n} ns) (fail! f " takes another number of arguments")))]
      (case f
        in (do (want 1 2) (in a (when (= 2 n) [b])))
        xth (do (want 1 2) (xth a (when (= 2 n) [b])))
        only (do (want 1) (combine each (conditionally (pred a))))
        conditionally (do (want 1) (conditionally (pred a)))
        select-entries (do (want 1)
                           (when-not (coll? a) (fail! "select-entries takes keys"))
                           (combine each (conditionally
                                          (fn [e] (if (and (entry? e) (not (tagged-literal? e)))
                                                    (boolean (some #(same? (first e) %) a))
                                                    (unsaid! "select-entries on something that is not a map"))))))
        combine (do (want 2) (combine (lens a) (lens b)))
        both (do (want 2) (both (lens a) (lens b)))
        *> (reduce combine it (mapv lens args))
        +> (reduce both nothing (mapv lens args))
        (fail! f " is not a lens")))
    :else (fail! "not a lens")))

(defn- of-pair "The place in an element that a place in its [index element] pair stands for." [l]
  (cond (empty? l) l
        (= [:nth 1] (first l)) (rest l)
        :else (unsaid! "delete of an index")))

(defn- remove-at
  "v without the places in locs; ::gone when one of them is v itself."
  [v locs]
  (if (some empty? locs)
    ::gone
    (let [c (inner v) by (group-by first locs)
          below (fn [k] (map rest (get by k)))]
      (cond
        (empty? locs) v
        (map? c)
        (rewrap v (from-entries c
                                (keep (fn [[k x]]
                                        (let [e (below [:entry k]) vl (below [:val k])
                                              part (fn [i] (keep (fn [l] (cond (= [:nth i] (first l)) (rest l)
                                                                                (= [:pair i] (first l)) (of-pair (rest l))))
                                                                 e))
                                              kls (part 0) vls (concat vl (part 1))]
                                          (when-not (or (some empty? e) (some empty? kls) (some empty? vls))
                                            [(remove-at k kls) (remove-at x vls)])))
                                      c)))
        :else
        (rewrap v (like c (map first (keep-indexed
                           (fn [i x]
                             (let [pair (below [:pair i])
                                   own (concat (below [:nth i])
                                               (map of-pair pair))
                                   r (remove-at x own)]
                               (when-not (= ::gone r) [r])))
                           c))))))))

;; --- programs

(defn- lens-fn
  "F and its arguments after a lens: F ARG..., (F ARG...) or (put V)."
  [args]
  (let [[f & more] args]
    (cond (and (seq? f) (empty? more)) [(first f) (rest f)]
          (= 'put f) (fail! "put is (put V)")
          (symbol? f) [f more]
          :else (fail! "a function is missing"))))

(defn- path! [p] (if (vector? p) p (fail! "a path is a vector")))
(defn- need [n args] (when-not (= n (count args)) (fail! "wrong number of arguments")))

(def ^:private functions '#{identity put inc dec + - * not str count sort keys vals first last conj into merge assoc dissoc})

(defn- check-call!
  "What is wrong with a call whatever it is applied to: sedn says so also where nothing is."
  [f args]
  (cond (not (functions f)) (fail! "no function " f)
        ('#{inc dec not count sort keys vals first last identity} f) (when (seq args) (fail! f " takes no arguments"))
        ('#{+ - *} f) (when (empty? args) (fail! f " takes a number"))
        (= 'assoc f) (when (or (empty? args) (odd? (count args))) (fail! "assoc takes key value pairs"))))

(defn step
  "One op on the state {:forms [value...] :selected? bool}."
  [{:keys [forms] :as state} op]
  (when-not (and (seq? op) (symbol? (first op))) (fail! "an op is a list"))
  (let [[o & args] op
        each-form (fn [f] (assoc state :forms (vec (mapcat f forms))))
        ;; an empty document is nothing to look into, and something to build in
        build (fn [f] (cond
                        ;; the ops after a delete do not see the forms it removed
                        (and (empty? forms) (:deleted? state)) state
                        (empty? forms)
                        (assoc state :forms (let [v (f nil)] (if (or (= ::none v) (and (nil? v) (not= 'assoc-in o))) [] [v])))
                        :else (each-form (fn [v] (let [r (f v)] [(if (= ::none r) v r)])))))
        chosen (fn [f] (let [s (each-form f)]
                         (assoc s :selected? true :none? (empty? (:forms s)))))]
    (saw! :op (if ('#{assoc-in update-in dissoc-in get-in view view-single update delete} o) o :call))
    (case o
      assoc-in (do (need 2 args)
                   (path! (first args))
                   (build #(write % (first args) (constantly (second args)))))
      update-in (let [[p f & more] args]
                  (path! p)
                  (when-not (symbol? f) (fail! "a function is missing"))
                  (when (= 'put f) (fail! "put is for lenses"))
                  (check-call! f more)
                  (build #(write % p (fn [x] (let [r (call f x more)]
                                               (if (and (nil? x) (nil? r)) ::none r))))))
      dissoc-in (do (need 1 args)
                    (when (empty? (path! (first args))) (fail! "dissoc-in takes a path that names something"))
                    (each-form (fn [v]
                                 (select v (first args) true)
                                 (through-member! v (first args))
                                 [(remove-at v (map first (path-locs v (first args))))])))
      get-in (do (need 1 args) (path! (first args)) (chosen #(select % (path! (first args)) true)))
      view (do (need 1 args) (chosen (:view (lens (first args)))))
      view-single (do (need 1 args)
                      (let [l (lens (first args))]
                        (when (empty? forms) (unsaid! "view-single of an empty document"))
                        (chosen (fn [v] (let [fs (doall ((:view l) v))]
                                          (if (= 1 (count fs)) fs (fail! "expected exactly one focus")))))))
      update (let [l (lens (first args)) [f more] (lens-fn (rest args))]
               (when (and (= 'put f) (not= 1 (count more))) (fail! "put takes one value"))
               (check-call! f more)
               (each-form (fn [v] [((:upd l) #(call f % more) v)])))
      delete (do (need 1 args)
                 (let [l (lens (first args))]
                   (assoc (each-form (fn [v] (let [r (remove-at v (map first ((:locs l) v)))]
                                               (if (= ::gone r) [] [r]))))
                          :deleted? (boolean (or (:deleted? state) (seq forms))))))
      (do (when (= 'put o) (fail! "put is for lenses"))
          (check-call! o args)
          (build #(call o % args))))))

(defn run
  "The outcome of the ops on forms: {:status :ok :forms [...] :selected? bool}, {:status :none}
  (exit 1), {:status :error :why s} or {:status :unsaid :why s}."
  [forms ops]
  (try
    (binding [*made* (atom #{})]
     (loop [state {:forms (vec forms)} ops ops]
      (cond (:none? state) {:status :none :more? (boolean (seq ops))}
            (seq ops) (recur (step state (first ops)) (rest ops))
            (and (:selected? state) (empty? (:forms state))) {:status :unsaid :why "a selection that later ops empty"}
            :else (assoc state :status :ok))))
    (catch clojure.lang.ExceptionInfo e
      (if-let [k (:model (ex-data e))]
        {:status k :why (ex-message e)}
        (throw e)))))
