(defpackage #:miser-internal/clos/instances
  (:use #:cl #:miser-internal/clos/metaobjects #:miser-internal/clos/storage)
  (:import-from #:miser-internal/clos/syntax
                #:cached-slot-value #:cached-slot-boundp #:clos-program-error #:start-instance)
  (:local-nicknames (#:mop #:miser-mop) (#:dispatch #:miser-internal/clos/dispatch)
                    (#:struct #:miser-internal/clos/structures))
  (:export #:read-slot #:write-slot #:bound-slot-p #:unbind-slot #:cached-slot-value
           #:make-standard #:shared-init #:check-initargs #:change-standard #:different-init)
  (:documentation "Slot access and the standard object initialization and migration protocols."))

(in-package #:miser-internal/clos/instances)

(defun %native-location (slot)
  (unless (member (s-allocation slot) '(:instance :class))
    (error "Slot ~S requires a slot access method for allocation ~S." (s-name slot) (s-allocation slot)))
  (s-location slot))

(defun %value (instance slot)
  (let ((loc (%native-location slot)))
    (cond ((consp loc) (car loc))
          ((instance-kind instance) (mop:standard-instance-access instance loc))
          (t (struct:read-location instance loc)))))

(defun write-slot (value class instance slot)
  "Store VALUE in an effective SLOT of a standard INSTANCE of CLASS."
  (declare (ignore class))
  (let ((loc (%native-location slot)))
    (cond ((consp loc) (setf (car loc) value))
          ((instance-kind instance) (setf (mop:standard-instance-access instance loc) value))
          (t (struct:write-location instance loc value)))))

(defun bound-slot-p (class instance slot)
  "True if the effective SLOT of INSTANCE holds a value."
  (declare (ignore class))
  (not (eq (%value instance slot) *unbound*)))

(defun unbind-slot (class instance slot)
  "Make the effective SLOT of INSTANCE unbound."
  (write-slot *unbound* class instance slot)
  instance)

(defun read-slot (class instance slot)
  "Read effective SLOT, invoking SLOT-UNBOUND when necessary."
  (let ((value (%value instance slot)))
    (if (eq value *unbound*) (values (slot-unbound class instance (s-name slot))) value)))

(defun %slot (wrapper name)
  (dolist (slot (wrapper-slots wrapper))
    (when (eq name (s-name slot)) (return slot))))

(defun %cache-location (object name cache)
  ;; Resolve a miss once, including migration, before using the location.
  (when (instance-kind object)
    (let* ((epoch *slot-epoch*)
           (wrapper (current-wrapper object))
           (slot (and (c-fast-slots (class-of (wrapper-class wrapper))) (%slot wrapper name))))
      (when (and slot (eq (s-allocation slot) ':instance) (not (wrapper-successor wrapper)))
        (let ((location (s-location slot)))
          ;; Keep the previous entry for alternating classes. Publish whole entries.
          (setf (cdr cache) (car cache)
                (car cache) (list* wrapper epoch location))
          location)))))

(declaim (inline %cached-location))
(defun %cached-location (object name cache)
  (let ((entry (car cache))
        (wrapper (wrapper-of object)))
    (unless (eq (car entry) wrapper)
      (let ((other (cdr cache)))
        (setf entry (and (eq (car other) wrapper) other))))
    ;; An empty entry has NIL in place of the numeric epoch.
    (if (eq (cadr entry) *slot-epoch*)
        (cddr entry)
        (%cache-location object name cache))))

(defun cached-slot-value (object name cache)
  "Read NAME through CACHE, a cons holding up to two slot locations by wrapper."
  (declare (inline raw-slots))
  (let ((location (%cached-location object name cache)))
    (if location
        (let ((value (svref (raw-slots object) location)))
          (if (eq value *unbound*) (slot-value object name) value))
        (slot-value object name))))

(defun (setf cached-slot-value) (value object name cache)
  (declare (inline raw-slots))
  (let ((location (%cached-location object name cache)))
    (if location
        (setf (svref (raw-slots object) location) value)
        (setf (slot-value object name) value))))

(defun cached-slot-boundp (object name cache)
  "Test whether NAME is bound, caching its location as CACHED-SLOT-VALUE does."
  (declare (inline raw-slots))
  (let ((location (%cached-location object name cache)))
    (if location
        (not (eq (svref (raw-slots object) location) *unbound*))
        (slot-boundp object name))))

(defun slot-value (object name)
  "Return the value of the named slot of OBJECT."
  (let* ((w (current-wrapper object)) (class (wrapper-class w)) (slot (%slot w name)))
    (cond ((null slot) (values (slot-missing class object name 'slot-value)))
          ((c-fast-slots (class-of class)) (read-slot class object slot))
          (t (values (mop:slot-value-using-class class object slot))))))

(defun (setf slot-value) (value object name)
  (let* ((w (current-wrapper object)) (class (wrapper-class w)) (slot (%slot w name)))
    (cond ((null slot) (slot-missing class object name 'setf value))
          ((c-fast-slots (class-of class)) (write-slot value class object slot))
          (t (setf (mop:slot-value-using-class class object slot) value))))
  value)

(defun slot-exists-p (object name)
  "True if NAME designates a slot of OBJECT."
  (not (null (%slot (current-wrapper object) name))))

(defun slot-boundp (object name)
  "True if OBJECT's slot NAME is bound."
  (let* ((w (current-wrapper object)) (c (wrapper-class w)) (s (%slot w name)))
    (cond ((null s) (not (null (slot-missing c object name 'slot-boundp))))
          ((c-fast-slots (class-of c)) (bound-slot-p c object s))
          (t (not (null (mop:slot-boundp-using-class c object s)))))))

(defun slot-makunbound (object name)
  "Make OBJECT's slot NAME unbound and return OBJECT."
  (let* ((w (current-wrapper object)) (c (wrapper-class w)) (s (%slot w name)))
    (cond ((null s) (slot-missing c object name 'slot-makunbound))
          ((c-fast-slots (class-of c)) (unbind-slot c object s))
          (t (mop:slot-makunbound-using-class c object s))))
  object)

(defun %check-initarg-list (args)
  (do ((tail args (cddr tail))) ((null tail))
    (unless (cdr tail) (clos-program-error "Missing value for initarg ~S." (car tail)))
    (unless (symbolp (car tail)) (clos-program-error "Invalid initarg name ~S." (car tail)))))

(defun %initarg-names (class calls)
  "Return the initialization argument names that CLASS's slots and the methods
applicable to CALLS accept, with :ALLOW-OTHER-KEYS, or T if one of those methods
accepts any."
  (let ((keys (list ':allow-other-keys)))
    (dolist (s (wrapper-slots (c-wrapper class)))
      (setf keys (append (s-initargs s) keys)))
    (dolist (call calls keys)
      (dolist (method (compute-applicable-methods (fdefinition (car call)) (cdr call)))
        (multiple-value-bind (extra all) (dispatch:method-keys (m-lambda-list method))
          (when all (return-from %initarg-names t))
          (setf keys (append extra keys)))))))

(defun %check-initarg-names (class args names)
  "Signal an error unless NAMES, a list or T for any, has each initialization
argument name of ARGS."
  (unless (eq names t)
    (do ((tail args (cddr tail))) ((null tail))
      (unless (member (car tail) names)
        (clos-program-error "Unknown initarg ~S for ~S." (car tail) (c-name class))))))

(defun check-initargs (class args calls)
  "Validate ARGS against CLASS's slots and the applicable initialization method CALLS."
  (%check-initarg-list args)
  (unless (or (null args) (getf args ':allow-other-keys))
    (%check-initarg-names class args (%initarg-names class calls))))

(defun %make-instance-initarg-names (class)
  "Return the initialization argument names that MAKE-INSTANCE accepts for CLASS,
as %INITARG-NAMES does, which CLASS's wrapper remembers until a method of
ALLOCATE-INSTANCE, INITIALIZE-INSTANCE, or SHARED-INITIALIZE is added or removed,
or CLASS's own class changes."
  (let* ((wrapper (c-wrapper class))
         (cache (wrapper-initargs wrapper))
         (epoch *initarg-epoch*)
         (meta (wrapper-of class)))
    (cond ((and cache (eql (car cache) epoch) (eq (cadr cache) meta)) (cddr cache))
          (t (let* ((prototype (mop:class-prototype class))
                    (names (%initarg-names class (list (list 'allocate-instance class)
                                                       (list 'initialize-instance prototype)
                                                       (list 'shared-initialize prototype t)))))
               (setf (wrapper-initargs wrapper) (list* epoch meta names))
               names)))))

(defun %defaulted (class args)
  (let ((extra nil))
    (dolist (default (c-defaults class))
      (when (eq (getf args (first default) *unbound*) *unbound*)
        (push (first default) extra)
        (push (funcall (third default)) extra)))
    (if extra (append args (nreverse extra)) args)))

(defun make-standard (class initargs)
  "Allocate and initialize an instance using the class's effective default initargs."
  (unless (c-cpl class) (mop:finalize-inheritance class))
  (let ((args (%defaulted class initargs)))
    (when args
      (%check-initarg-list args)
      (unless (getf args ':allow-other-keys)
        (%check-initarg-names class args (%make-instance-initarg-names class))))
    (let ((object (apply #'allocate-instance class args)))
      (apply #'initialize-instance object args)
      object)))

(defstruct (constructor (:constructor %constructor (epoch slot-epoch wrapper meta locations))
                        (:copier nil) (:predicate nil))
  epoch slot-epoch wrapper meta locations)

(defun %constructor-locations (wrapper keys)
  ;; Each supplied key must initialize exactly one local slot. Leave defaults,
  ;; unsupplied initforms, shared slots and ambiguous keys to the protocol.
  (let ((locations (make-array (length keys) :initial-element nil)))
    (dolist (slot (wrapper-slots wrapper))
      (unless (eq (s-allocation slot) ':instance) (return-from %constructor-locations nil))
      (let ((i (position-if (lambda (key) (member key (s-initargs slot))) keys)))
        (cond (i (when (svref locations i) (return-from %constructor-locations nil))
                 (setf (svref locations i) (s-location slot)))
              ((s-initfunction slot) (return-from %constructor-locations nil)))))
    (and (every #'identity locations) locations)))

(defun %plan-constructor (name keys)
  (let* ((epoch *constructor-epoch*)
         (slot-epoch *slot-epoch*)
         (class (find-class name nil))
         (wrapper (and class (c-cpl class) (not (c-defaults class))
                       (dispatch:standard-construction-p class) (c-wrapper class)))
         (locations (and wrapper (%constructor-locations wrapper keys))))
    (%constructor epoch slot-epoch (and locations wrapper) (and locations (wrapper-of class)) locations)))

(defun start-instance (name keys cache)
  "Return a fresh instance, its slots and the positions for KEYS, or NIL to call MAKE-INSTANCE."
  (declare (inline allocate-slots raw-instance))
  (let ((plan (car cache)))
    (cond ((and plan (eql (constructor-epoch plan) *constructor-epoch*)
                (eql (constructor-slot-epoch plan) *slot-epoch*))
           (let ((wrapper (constructor-wrapper plan)))
             (when (and wrapper (eq (constructor-meta plan) (wrapper-of (wrapper-class wrapper)))
                        (constructor-bindings-p))
               (let ((slots (allocate-slots (wrapper-size wrapper) *unbound*)))
                 (values (raw-instance wrapper slots nil) slots (constructor-locations plan))))))
          ((eql (cdr cache) *slot-epoch*)
           ;; Publish the whole plan, including a negative result, at once.
           (setf (car cache) (%plan-constructor name keys))
           nil)
          (t
           ;; Don't compute applicable methods at one-shot call sites.
           (setf (cdr cache) *slot-epoch*)
           nil))))

(defun %slot-initarg (args keys)
  "Return the tail of ARGS starting at the leftmost initarg in KEYS."
  (cond ((null keys) nil)
        ((cdr keys) (nth-value 2 (get-properties args keys)))
        (t (do ((tail args (cddr tail))) ((null tail))
             (when (eq (car tail) (car keys)) (return tail))))))

(declaim (inline %direct-init-p))
(defun %direct-init-p (instance wrapper epoch)
  ;; An initform can change the class or install a slot access method.
  (and (eq epoch *slot-epoch*) (eq wrapper (wrapper-of instance))
       (c-fast-slots (class-of (wrapper-class wrapper)))))

(defun shared-init (instance names args)
  "Apply supplied initargs to all slots and evaluate initforms for unbound slots in NAMES."
  (%check-initarg-list args)
  (let* ((wrapper (current-wrapper instance))
         (class (wrapper-class wrapper))
         (epoch *slot-epoch*))
    (dolist (s (wrapper-slots wrapper))
      (let* ((tail (and args (%slot-initarg args (s-initargs s))))
             (init (and names (not tail) (s-initfunction s))))
        (when (or tail
                  (and init (or (eq names t) (member (s-name s) names))
                       (not (if (%direct-init-p instance wrapper epoch)
                                (bound-slot-p class instance s)
                                (slot-boundp instance (s-name s))))))
          (let ((value (if tail (second tail) (funcall init))))
            (if (%direct-init-p instance wrapper epoch)
                (write-slot value class instance s)
                (setf (slot-value instance (s-name s)) value)))))))
  instance)

(defun change-standard (object class args)
  "Change OBJECT to CLASS in place and call the different-class update protocol."
  (let* ((old (current-wrapper object))
         (new (apply #'allocate-instance class args))
         (wrapper (raw-wrapper new))
         (previous (raw-instance old (raw-slots object) (functionp object))))
    (unless (eq (instance-kind new) (instance-kind object))
      (error "CHANGE-CLASS cannot change the VM calling convention."))
    (when (functionp object) (copy-callable-function object previous))
    (dolist (s (wrapper-slots wrapper))
      (let ((from (%slot old (s-name s))))
        (when (and (eq (s-allocation s) ':instance) from (member (s-allocation from) '(:instance :class)))
          (write-slot (%value previous from) class new s))))
    (setf (raw-wrapper object) wrapper (raw-slots object) (raw-slots new))
    (apply #'update-instance-for-different-class previous object args)
    object))

(defun different-init (previous current args)
  "Initialize newly local slots after CHANGE-CLASS, leaving retained slots alone."
  (let* ((class (class-of current))
         (names nil))
    (dolist (s (wrapper-slots (raw-wrapper current)))
      (when (eq (s-allocation s) ':instance)
        (let ((from (%slot (raw-wrapper previous) (s-name s))))
          (unless (and from (member (s-allocation from) '(:instance :class)))
            (push (s-name s) names)))))
    (check-initargs class args (list (list 'update-instance-for-different-class previous current)
                                     (list 'shared-initialize current names)))
    (apply #'shared-initialize current names args)))
