(ns sim.model
  "What docs/GUIDE.md says a program does, on Clojure values.

  The functions are Clojure's own and the lenses are written from traversy's README and docstrings.
  Three outcomes: a result; an error (sedn exits 2 and changes nothing); or 'unsaid', where the
  documentation promises nothing about the value. An unsaid case is still run and checked for
  valid output, but its value is not compared. sim.docs counts them by reason.

  *quirks* holds the ids of known gaps whose present behaviour the model should imitate. It is
  empty when a case is judged. sim.docs binds it afterwards, only to put a name on a failure."
  (:require [flatland.ordered.map :refer [ordered-map]]
            [flatland.ordered.set :refer [ordered-set]]
            [sim.edn :refer [canon]]))

(def ^:dynamic *quirks* #{})
(defn quirk? [id] (contains? *quirks* id))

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

(declare short-key)

(defn- holds? "The selector {:k v}: el is a map holding those entries." [el sel]
  (let [m (inner el) sel (if (quirk? :DK-1325) (into {} (map (fn [[k v]] [(short-key sel k) v])) (inner sel)) sel)]
    (and (map? m)
         (every? (fn [[k v]] (when-let [[k'] (key-of m k)] (same? (get m k') v))) (inner sel)))))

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
      (int? seg) (if-let [i (at-index c seg)] [i] :missing)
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
       (when (and op? (= :not-an-index ss) (quirk? :SIM-12)) (fail! "not an index"))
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
        (map? c) (add #(assoc c seg %))
        (set? c) (fail! "not in the set")
        (= seg (count c)) (add #(like c (concat c [%])))
        :else (fail! "index out of range")))))

(defn- through-member!
  "dissoc-in inside a set member that the path names: update-in refuses to change one, and no
  page says what dissoc-in does when there is something to remove."
  [v path]
  (when (< 1 (count path))
    (let [ss (steps v (first path))]
      (when (vector? ss)
        (when (and (set? (inner v)) (not (fan? v (first path))))
          (when (quirk? :SIM-12) (fail! "a set member cannot be changed in place"))
          (when (seq (mapcat #(select (child v %) (rest path)) ss)) (unsaid! "dissoc-in inside a set member")))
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
  ;; README: arithmetic is on decimal integers that fit 64 bits, and floats.
  (cond (instance? Long x) x
        (double? x) (if (or (Double/isNaN x) (Double/isInfinite x)) (unsaid! "arithmetic on NaN or Inf") x)
        (number? x) (fail! "arithmetic takes 64-bit integers and floats")
        :else (fail! "not a number")))

(defn- arith [f x args]
  (when (empty? args) (unsaid! "+ - * without an argument"))
  (let [r (try (reduce f (num! x) (map num! args))
               (catch ArithmeticException _ (fail! "integer overflow")))]
    (if (and (double? r) (Double/isInfinite r) (quirk? :SIM-8)) (if (pos? r) 'inf '-inf) r)))

(defn- short-key
  "Known gaps SIM-1 and SIM-10: a key of #:n{...} taken as it is spelled, without its namespace."
  [m k]
  (let [n (:sim/ns (meta m))]
    (cond (or (nil? n) (not (or (keyword? k) (symbol? k)))) k
          (nil? (namespace k)) (if (keyword? k) (keyword "_" (name k)) (symbol "_" (name k)))
          (not= n (namespace k)) k
          (keyword? k) (keyword (name k))
          :else (symbol (name k)))))

(defn- raw-key "Known gap SIM-1: the key k of map x as it lands in map m." [m x k]
  (let [r (short-key x k)]
    (if (and (:sim/ns (meta m)) (or (keyword? r) (symbol? r)) (= "_" (namespace r)))
      (if (keyword? r) (keyword (name r)) (symbol (name r)))
      r)))

(defn- entry? [x] (and (vector? x) (= 2 (count x))))

(defn- conj* [c x]
  (let [i (inner c)]
    (cond
      (nil? i) (with-meta [x] nil)
      (map? i) (cond (map? x) (rewrap c (reduce (fn [m [k v]] (assoc m (if (quirk? :SIM-1) (raw-key i x k) k) v)) i x))
                     (entry? x) (rewrap c (assoc i (first x) (second x)))
                     (nil? x) (if (quirk? :SIM-23) (fail! "conj of nil onto a map") c)
                     (tagged-literal? x) (unsaid! "conj of a tagged value onto a map")
                     :else (fail! "conj onto a map takes a map or a pair"))
      (coll? i) (rewrap c (conj i x))
      :else (fail! "conj takes a collection"))))

(defn- elements [x what]
  (let [i (inner x)]
    (when (and (string? i) (quirk? :SIM-14)) (fail! what " of a string"))
    (cond (nil? i) []
          (map? i) (map (fn [[k v]] [k v]) i)
          (or (coll? i) (string? i)) (seq i)
          :else (fail! what " takes a collection"))))

(defn- clojure-only-order?
  "Known gap SIM-5: whether Clojure's order of xs is one of those sedn does not follow."
  [xs]
  (some #(or (nil? %) (vector? %) (and (number? %) (not (instance? Long %)))
             (and (or (keyword? %) (symbol? %)) (namespace %))) xs))

(defn- sort* [c]
  (let [i (inner c)
        any-tagged (some tagged-literal? (if (map? i) (keys i) (when (coll? i) i)))]
    (cond
      (nil? i) (unsaid! "sort of nil")
      (not (coll? i)) (fail! "cannot sort")
      (and (quirk? :SIM-5) (clojure-only-order? (if (map? i) (keys i) i))) (unsaid! "SIM-5")
      any-tagged (unsaid! "sort of values Clojure does not compare")
      :else (let [sorted (try (if (map? i) (sort-by key i) (sort i))
                              (catch ClassCastException _ (unsaid! "sort of values Clojure does not compare"))
                              (catch Exception _ (unsaid! "sort of values Clojure does not compare")))]
              (rewrap c (if (map? i)
                          (with-meta (into (ordered-map) (map (fn [[k v]] [k v])) sorted) (meta i))
                          (like i sorted)))))))

(defn- str* [x args]
  (let [plain? #(or (nil? %) (string? %) (keyword? %) (symbol? %) (boolean? %) (instance? Long %) (char? %))
        spelled #(if (and (char? %) (quirk? :SIM-6)) (pr-str %) %)]
    (if (every? plain? (cons x args)) (apply str (map spelled (cons x args))) (unsaid! "str of a collection or an unusual number"))))

(defn- seq-of
  "keys and vals: a sequence, written as a vector. That it is a vector no page says."
  [xs]
  (if (or (seq xs) (quirk? :SIM-15)) (vec xs) nil))

(declare write-key)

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
      count (cond (string? i) (if (quirk? :SIM-14) (fail! "count of a string") (long (count i)))
                  (or (nil? i) (coll? i)) (long (count i)) :else (fail! "cannot count"))
      sort (sort* x)
      keys (cond (nil? i) nil (map? i) (seq-of (if (quirk? :SIM-10) (map #(short-key i %) (keys i)) (keys i)))
                 :else (fail! "keys takes a map"))
      vals (cond (nil? i) nil (map? i) (seq-of (vals i)) :else (fail! "vals takes a map"))
      first (if (and (map? i) (quirk? :SIM-2))
              (some->> (first (keys i)) (short-key i))
              (first (elements x "first")))
      last (if (and (map? i) (quirk? :SIM-2)) (last (vals i)) (last (elements x "last")))
      conj (reduce conj* x args)
      into (reduce conj* x (mapcat #(if (and (map? (inner %)) (or (quirk? :SIM-3) (map? i))) [%] (elements % "into")) args))
      merge (cond (not (or (nil? i) (map? i))) (unsaid! "merge into something that is not a map")
                  (not-every? #(or (nil? %) (map? %)) args) (unsaid! "merge of something that is not a map")
                  (and (nil? i) (or (every? nil? args) (and (quirk? :SIM-19) (every? empty? args)))) nil
                  :else (reduce conj* (if (nil? i) (ordered-map) x) args))
      assoc (do (when (or (empty? args) (odd? (count args))) (fail! "assoc takes key value pairs"))
                (reduce (fn [c [k v]]
                          (when (set? (inner c)) (fail! "assoc onto a set"))
                          (write-key c k v))
                        x (partition 2 args)))
      dissoc (cond (or (nil? i) (empty? args)) x
                   (map? i) (rewrap x (reduce (fn [m k] (if-let [[k'] (key-of m k)] (dissoc m k') m)) i args))
                   :else (unsaid! "dissoc from something that is not a map"))
      (fail! "no function " f))))

(defn- write-key
  "assoc of one key; unlike in a path, * and {:k v} are keys like any other."
  [c k v]
  (let [i (inner c)]
    (if (or (nil? i) (map? i))
      (if (nil? i) (ordered-map k v) (rewrap c (assoc i (if-let [[k'] (key-of i k)] k' k) v)))
      (write c [k] (constantly v)))))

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

(defn step
  "One op on the state {:forms [value...] :selected? bool}."
  [{:keys [forms] :as state} op]
  (when-not (and (seq? op) (symbol? (first op))) (fail! "an op is a list"))
  (let [[o & args] op
        each-form (fn [f] (assoc state :forms (vec (mapcat f forms))))
        ;; an empty document is nothing to look into, and something to build in
        build (fn [f] (cond
                        (and (empty? forms) (:deleted? state) (quirk? :SIM-13)) state
                        (empty? forms)
                        (assoc state :forms (let [v (f nil)] (if (or (= ::none v) (and (nil? v) (not= 'assoc-in o))) [] [v])))
                        :else (each-form (fn [v] (let [r (f v)] [(if (= ::none r) v r)])))))
        chosen (fn [f] (let [s (each-form f)]
                         (assoc s :selected? true :none? (empty? (:forms s)))))]
    (saw! :op (if ('#{assoc-in update-in dissoc-in get-in view view-single update delete} o) o :call))
    (case o
      assoc-in (do (need 2 args)
                   (build #(write % (path! (first args)) (constantly (second args)))))
      update-in (let [[p f & more] args]
                  (path! p)
                  (when-not (symbol? f) (fail! "a function is missing"))
                  (when (= 'put f) (fail! "put is for lenses"))
                  (build #(write % p (fn [x] (let [r (call f x more)]
                                               (if (and (nil? x) (nil? r) (seq p) (quirk? :SIM-11)) ::none r))))))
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
                        (chosen (fn [v] (let [fs ((:view l) v)]
                                          (if (= 1 (count fs)) fs (fail! "expected exactly one focus")))))))
      update (let [l (lens (first args)) [f more] (lens-fn (rest args))]
               (when (and (= 'put f) (not= 1 (count more))) (fail! "put takes one value"))
               (each-form (fn [v] [((:upd l) #(call f % more) v)])))
      delete (do (need 1 args)
                 (let [l (lens (first args))]
                   (assoc (each-form (fn [v] (let [r (remove-at v (map first ((:locs l) v)))]
                                               (if (= ::gone r) [] [r]))))
                          :deleted? true)))
      (build #(call o % args)))))

(defn run
  "The outcome of the ops on forms: {:status :ok :forms [...] :selected? bool}, {:status :none}
  (exit 1), {:status :error :why s} or {:status :unsaid :why s}."
  [forms ops]
  (try
    (loop [state {:forms (vec forms)} ops ops]
      (cond (:none? state) {:status :none :more? (boolean (seq ops))}
            (seq ops) (recur (step state (first ops)) (rest ops))
            (and (:selected? state) (empty? (:forms state))) {:status :unsaid :why "a selection that later ops empty"}
            :else (assoc state :status :ok)))
    (catch clojure.lang.ExceptionInfo e
      (if-let [k (:model (ex-data e))]
        {:status k :why (ex-message e)}
        (throw e)))))
