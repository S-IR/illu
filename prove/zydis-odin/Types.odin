/***************************************************************************************************

  Zyan Core Library (Zyan-C)

  Original Author : Florian Bernd, Joel Hoener

 * Permission is hereby granted, free of charge, to any person obtaining a copy
 * of this software and associated documentation files (the "Software"), to deal
 * in the Software without restriction, including without limitation the rights
 * to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
 * copies of the Software, and to permit persons to whom the Software is
 * furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included in all
 * copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
 * OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
 * SOFTWARE.

***************************************************************************************************/

/**
 * @file
 * Includes and defines some default data types.
 */
package zydis

import "core:c"

foreign import lib {
	"../zydis-build/libZydis.a",
	"../zydis-build/zycore/libZycore.a",
}


ZyanU8       :: u8
ZyanU16      :: u16
ZyanU32      :: u32
ZyanU64      :: u64
ZyanI8       :: i8
ZyanI16      :: i16
ZyanI32      :: i32
ZyanI64      :: i64
ZyanUSize    :: c.size_t
ZyanISize    :: c.ptrdiff_t
ZyanUPointer :: c.uintptr_t
ZyanIPointer :: c.intptr_t

ZYAN_INT8_MIN         :: (-128)
ZYAN_INT16_MIN        :: (-32767-1)
ZYAN_INT32_MIN        :: (-2147483647-1)
ZYAN_INT8_MAX         :: (127)
ZYAN_INT16_MAX        :: (32767)
ZYAN_INT32_MAX        :: max(i32)
ZYAN_INT64_MAX        :: max(i64)
ZYAN_UINT8_MAX        :: (255)
ZYAN_UINT16_MAX       :: (65535)
ZYAN_UINT32_MAX       :: max(u32)
ZYAN_UINT64_MAX       :: max(u64)

/**
* Defines the `ZyanVoidPointer` data-type.
*/
ZyanVoidPointer :: rawptr

/**
* Defines the `ZyanConstVoidPointer` data-type.
*/
ZyanConstVoidPointer :: rawptr

/* ============================================================================================== */
/* Logic types                                                                                    */
/* ============================================================================================== */

/* ---------------------------------------------------------------------------------------------- */
/* Boolean                                                                                        */
/* ---------------------------------------------------------------------------------------------- */
ZYAN_FALSE :: 0
ZYAN_TRUE  :: 1

/**
* Defines the `ZyanBool` data-type.
*
* Represents a default boolean data-type where `0` is interpreted as `false` and all other values
* as `true`.
*/
ZyanBool :: ZyanU8

/**
* Defines the `ZyanTernary` data-type.
*
* The `ZyanTernary` is a balanced ternary type that uses three truth values indicating `true`,
* `false` and an indeterminate third value.
*/
ZyanTernary :: ZyanI8

ZYAN_TERNARY_FALSE    :: (-1)
ZYAN_TERNARY_UNKNOWN  :: 0x00
ZYAN_TERNARY_TRUE     :: 0x01

/**
* Defines the `ZyanCharPointer` data-type.
*
* This type is most often used to represent null-terminated strings aka. C-style strings.
*/
ZyanCharPointer :: cstring

/**
* Defines the `ZyanConstCharPointer` data-type.
*
* This type is most often used to represent null-terminated strings aka. C-style strings.
*/
ZyanConstCharPointer :: cstring

