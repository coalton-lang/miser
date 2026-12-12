(defpackage #:miser-internal/numbers/constants
  (:use #:cl)
  (:documentation
   "The numeric constants. Short and long floats are single and double,
respectively. Float constants are specified by their target IEEE bits."))

(in-package #:miser-internal/numbers/constants)

(defconstant most-positive-fixnum 2305843009213693951
  "The largest 62-bit signed fixnum.")
(defconstant most-negative-fixnum -2305843009213693952
  "The smallest 62-bit signed fixnum.")
(defconstant pi #.(miser-internal/compiler/load:bits-double-float #x400921fb54442d18)
  "Pi, rounded to the most precise supported float format.")

(defconstant most-positive-single-float #.(miser-internal/compiler/load:bits-single-float #x7f7fffff)
  "The largest finite single float.")
(defconstant most-negative-single-float #.(miser-internal/compiler/load:bits-single-float #xff7fffff)
  "The most negative finite single float.")
(defconstant least-positive-single-float #.(miser-internal/compiler/load:bits-single-float #x00000001)
  "The least positive single subnormal.")
(defconstant least-negative-single-float #.(miser-internal/compiler/load:bits-single-float #x80000001)
  "The negative single subnormal closest to zero.")
(defconstant least-positive-normalized-single-float
  #.(miser-internal/compiler/load:bits-single-float #x00800000)
  "The least positive normal single float.")
(defconstant least-negative-normalized-single-float
  #.(miser-internal/compiler/load:bits-single-float #x80800000)
  "The negative normal single float closest to zero.")
(defconstant single-float-epsilon #.(miser-internal/compiler/load:bits-single-float #x33800001)
  "The least positive single E for which 1+E differs from 1.")
(defconstant single-float-negative-epsilon #.(miser-internal/compiler/load:bits-single-float #x33000001)
  "The least positive single E for which 1-E differs from 1.")

(defconstant most-positive-double-float #.(miser-internal/compiler/load:bits-double-float #x7fefffffffffffff)
  "The largest finite double float.")
(defconstant most-negative-double-float #.(miser-internal/compiler/load:bits-double-float #xffefffffffffffff)
  "The most negative finite double float.")
(defconstant least-positive-double-float #.(miser-internal/compiler/load:bits-double-float #x0000000000000001)
  "The least positive double subnormal.")
(defconstant least-negative-double-float #.(miser-internal/compiler/load:bits-double-float #x8000000000000001)
  "The negative double subnormal closest to zero.")
(defconstant least-positive-normalized-double-float
  #.(miser-internal/compiler/load:bits-double-float #x0010000000000000)
  "The least positive normal double float.")
(defconstant least-negative-normalized-double-float
  #.(miser-internal/compiler/load:bits-double-float #x8010000000000000)
  "The negative normal double float closest to zero.")
(defconstant double-float-epsilon #.(miser-internal/compiler/load:bits-double-float #x3ca0000000000001)
  "The least positive double E for which 1+E differs from 1.")
(defconstant double-float-negative-epsilon #.(miser-internal/compiler/load:bits-double-float #x3c90000000000001)
  "The least positive double E for which 1-E differs from 1.")

(defconstant most-positive-short-float most-positive-single-float
  "The largest finite short (single) float.")
(defconstant most-negative-short-float most-negative-single-float
  "The most negative finite short (single) float.")
(defconstant least-positive-short-float least-positive-single-float
  "The least positive short (single) subnormal.")
(defconstant least-negative-short-float least-negative-single-float
  "The negative short (single) subnormal closest to zero.")
(defconstant least-positive-normalized-short-float least-positive-normalized-single-float
  "The least positive normal short (single) float.")
(defconstant least-negative-normalized-short-float least-negative-normalized-single-float
  "The negative normal short (single) float closest to zero.")
(defconstant short-float-epsilon single-float-epsilon
  "The addition epsilon for short (single) floats.")
(defconstant short-float-negative-epsilon single-float-negative-epsilon
  "The subtraction epsilon for short (single) floats.")

(defconstant most-positive-long-float most-positive-double-float
  "The largest finite long (double) float.")
(defconstant most-negative-long-float most-negative-double-float
  "The most negative finite long (double) float.")
(defconstant least-positive-long-float least-positive-double-float
  "The least positive long (double) subnormal.")
(defconstant least-negative-long-float least-negative-double-float
  "The negative long (double) subnormal closest to zero.")
(defconstant least-positive-normalized-long-float least-positive-normalized-double-float
  "The least positive normal long (double) float.")
(defconstant least-negative-normalized-long-float least-negative-normalized-double-float
  "The negative normal long (double) float closest to zero.")
(defconstant long-float-epsilon double-float-epsilon
  "The addition epsilon for long (double) floats.")
(defconstant long-float-negative-epsilon double-float-negative-epsilon
  "The subtraction epsilon for long (double) floats.")

(defconstant boole-clr 0 "BOOLE operation: clear all bits.")
(defconstant boole-set 1 "BOOLE operation: set all bits.")
(defconstant boole-1 2 "BOOLE operation: first argument.")
(defconstant boole-2 3 "BOOLE operation: second argument.")
(defconstant boole-c1 4 "BOOLE operation: complement first argument.")
(defconstant boole-c2 5 "BOOLE operation: complement second argument.")
(defconstant boole-and 6 "BOOLE operation: and.")
(defconstant boole-ior 7 "BOOLE operation: inclusive or.")
(defconstant boole-xor 8 "BOOLE operation: exclusive or.")
(defconstant boole-eqv 9 "BOOLE operation: equivalence.")
(defconstant boole-nand 10 "BOOLE operation: not and.")
(defconstant boole-nor 11 "BOOLE operation: not inclusive or.")
(defconstant boole-andc1 12 "BOOLE operation: and with complemented first argument.")
(defconstant boole-andc2 13 "BOOLE operation: and with complemented second argument.")
(defconstant boole-orc1 14 "BOOLE operation: or with complemented first argument.")
(defconstant boole-orc2 15 "BOOLE operation: or with complemented second argument.")
