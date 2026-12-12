(defpackage #:miser-mop
  (:use)
  (:import-from #:cl
                #:built-in-class #:class #:generic-function #:method #:method-combination
                #:standard-class #:standard-generic-function #:standard-method
                #:standard-object #:defclass #:defgeneric #:define-method-combination
                #:defmethod #:ensure-generic-function #:subtypep #:typep)
  (:export
   #:built-in-class #:class #:generic-function #:method #:method-combination
   #:standard-class #:standard-generic-function #:standard-method #:standard-object
   #:defclass #:defgeneric #:define-method-combination #:defmethod
   #:ensure-generic-function #:subtypep #:typep
   #:classp #:ensure-finalized #:ensure-method #:fix-slot-initargs #:required-args #:subclassp
   #:warn-on-defmethod-without-generic-function
   #:metaobject #:specializer #:eql-specializer #:forward-referenced-class
   #:funcallable-standard-class #:funcallable-standard-object
   #:slot-definition #:direct-slot-definition #:effective-slot-definition
   #:standard-slot-definition #:standard-direct-slot-definition
   #:standard-effective-slot-definition #:standard-accessor-method
   #:standard-reader-method #:standard-writer-method
   #:class-direct-superclasses #:class-direct-subclasses #:class-precedence-list
   #:class-direct-slots #:class-slots #:class-direct-default-initargs
   #:class-default-initargs #:class-finalized-p #:class-prototype
   #:ensure-class #:ensure-class-using-class #:validate-superclass #:finalize-inheritance
   #:compute-class-precedence-list #:compute-slots #:compute-effective-slot-definition
   #:compute-default-initargs #:direct-slot-definition-class #:effective-slot-definition-class
   #:slot-definition-name #:slot-definition-allocation #:slot-definition-type
   #:slot-definition-initargs #:slot-definition-initform #:slot-definition-initfunction
   #:slot-definition-readers #:slot-definition-writers #:slot-definition-location
   #:slot-value-using-class #:slot-boundp-using-class #:slot-makunbound-using-class
   #:standard-instance-access #:funcallable-standard-instance-access
   #:set-funcallable-instance-function
   #:generic-function-name #:generic-function-methods #:generic-function-lambda-list
   #:generic-function-argument-precedence-order #:generic-function-method-class
   #:generic-function-method-combination #:generic-function-declarations
   #:ensure-generic-function-using-class #:compute-discriminating-function
   #:compute-applicable-methods-using-classes #:compute-effective-method #:compute-effective-method-function
   #:find-method-combination #:make-method-lambda #:extract-lambda-list
   #:extract-specializer-names #:method-function #:method-generic-function
   #:method-lambda-list #:method-specializers #:accessor-method-slot-definition
   #:reader-method-class #:writer-method-class #:intern-eql-specializer
   #:eql-specializer-object #:specializer-direct-methods #:specializer-direct-generic-functions
   #:add-direct-method #:remove-direct-method #:add-direct-subclass #:remove-direct-subclass
   #:add-dependent #:remove-dependent #:map-dependents #:update-dependent)
  (:documentation
   "MISER-MOP is the public class, generic function, method and slot metaobject protocol.
It also exports the Common Lisp operators that belong to the protocol.
COMPUTE-EFFECTIVE-METHOD-FUNCTION returns a function of ordinary arguments.
Generic functions are native funcallable instances. Their Lisp discriminators
cache by wrapper or matching EQL specializer; dispatch needs no extra VM opcode."))
