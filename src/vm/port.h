/* port.h -- Portability assumptions of the Miser VM.
 *
 * The VM is strict ISO C11 (docs/design.md section 12.2). The
 * implementation-defined behavior it relies on is checked here, at
 * compile time, so that an unsuitable platform fails to build instead
 * of misbehaving. Little-endianness cannot be checked by a constant
 * expression in ISO C and is checked at startup by os_check_platform.
 */

#ifndef MISER_PORT_H
#define MISER_PORT_H

#include <float.h>
#include <limits.h>
#include <stddef.h>
#include <stdint.h>

_Static_assert(CHAR_BIT == 8, "Miser requires 8-bit bytes");
_Static_assert(sizeof(void *) == 8, "Miser requires 64-bit pointers");
_Static_assert(sizeof(uintptr_t) == 8, "Miser requires 64-bit uintptr_t");
_Static_assert(sizeof(double) == 8 && sizeof(float) == 4,
               "Miser requires 32-bit float and 64-bit double");
_Static_assert(FLT_RADIX == 2 && FLT_MANT_DIG == 24 && FLT_MAX_EXP == 128 &&
                   DBL_MANT_DIG == 53 && DBL_MAX_EXP == 1024,
               "Miser requires IEEE 754 single and double formats");
_Static_assert((-8 >> 1) == -4,
               "Miser requires arithmetic right shift of negative integers");

#endif
