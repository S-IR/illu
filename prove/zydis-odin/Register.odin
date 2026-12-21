/***************************************************************************************************

  Zyan Disassembler Library (Zydis)

  Original Author : Florian Bernd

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
 * Utility functions and constants for registers.
 */
package zydis

foreign import lib {
	"../zydis-build/libZydis.a",
	"../zydis-build/zycore/libZycore.a",
}


/**
* Defines the `ZydisRegisterKind` enum.
*
* Please note that this enum does not contain a matching entry for all values of the
* `ZydisRegister` enum, but only for those registers where it makes sense to logically group them
* for decoding/encoding purposes.
*
* These are mainly the registers that can be identified by an id within their corresponding
* register-class.
*/
ZydisRegisterKind_ :: enum u32 {
	INVALID   = 0,
	GPR       = 1,
	X87       = 2,
	MMX       = 3,
	VR        = 4,
	TMM       = 5,
	SEGMENT   = 6,
	TEST      = 7,
	CONTROL   = 8,
	DEBUG     = 9,
	MASK      = 10,
	BOUND     = 11,

	/**
	* Maximum value of this enum.
	*/
	MAX_VALUE = 11,
}

/**
* Defines the `ZydisRegisterKind` enum.
*
* Please note that this enum does not contain a matching entry for all values of the
* `ZydisRegister` enum, but only for those registers where it makes sense to logically group them
* for decoding/encoding purposes.
*
* These are mainly the registers that can be identified by an id within their corresponding
* register-class.
*/
ZydisRegisterKind :: ZydisRegisterKind_

/**
* Defines the `ZydisRegisterClass` enum.
*
* Please note that this enum does not contain a matching entry for all values of the
* `ZydisRegister` enum, but only for those registers where it makes sense to logically group them
* for decoding/encoding purposes.
*
* These are mainly the registers that can be identified by an id within their corresponding
* register-class. The `IP` and `FLAGS` values are exceptions to this rule.
*/
ZydisRegisterClass_ :: enum u32 {
	INVALID   = 0,

	/**
	* 8-bit general-purpose registers.
	*/
	GPR8      = 1,

	/**
	* 16-bit general-purpose registers.
	*/
	GPR16     = 2,

	/**
	* 32-bit general-purpose registers.
	*/
	GPR32     = 3,

	/**
	* 64-bit general-purpose registers.
	*/
	GPR64     = 4,

	/**
	* Floating point legacy registers.
	*/
	X87       = 5,

	/**
	* Floating point multimedia registers.
	*/
	MMX       = 6,

	/**
	* 128-bit vector registers.
	*/
	XMM       = 7,

	/**
	* 256-bit vector registers.
	*/
	YMM       = 8,

	/**
	* 512-bit vector registers.
	*/
	ZMM       = 9,

	/**
	* Matrix registers.
	*/
	TMM       = 10,

	/*
	* Flags registers.
	*/
	FLAGS     = 11,

	/**
	* Instruction-pointer registers.
	*/
	IP        = 12,

	/**
	* Segment registers.
	*/
	SEGMENT   = 13,

	/**
	* Table registers.
	*/
	TABLE     = 14,

	/**
	* Test registers.
	*/
	TEST      = 15,

	/**
	* Control registers.
	*/
	CONTROL   = 16,

	/**
	* Debug registers.
	*/
	DEBUG     = 17,

	/**
	* Mask registers.
	*/
	MASK      = 18,

	/**
	* Bound registers.
	*/
	BOUND     = 19,

	/**
	* Maximum value of this enum.
	*/
	MAX_VALUE = 19,
}

/**
* Defines the `ZydisRegisterClass` enum.
*
* Please note that this enum does not contain a matching entry for all values of the
* `ZydisRegister` enum, but only for those registers where it makes sense to logically group them
* for decoding/encoding purposes.
*
* These are mainly the registers that can be identified by an id within their corresponding
* register-class. The `IP` and `FLAGS` values are exceptions to this rule.
*/
ZydisRegisterClass :: ZydisRegisterClass_

/**
* Defines the `ZydisRegisterWidth` data-type.
*/
ZydisRegisterWidth :: ZyanU16

/**
* Defines the `ZydisRegisterContext` struct.
*/
ZydisRegisterContext_ :: struct {
	/**
	* The values stored in the register context.
	*/
	values: [266]ZyanU64,
}

/**
* Defines the `ZydisRegisterContext` struct.
*/
ZydisRegisterContext :: ZydisRegisterContext_

@(default_calling_convention="c")
foreign lib {
	/**
	* Returns the register specified by the `register_class` and `id` tuple.
	*
	* @param   register_class  The register class.
	* @param   id              The register id.
	*
	* @return  The register specified by the `register_class` and `id` tuple or `ZYDIS_REGISTER_NONE`,
	*          if an invalid parameter was passed.
	*/
	ZydisRegisterEncode :: proc(register_class: ZydisRegisterClass, id: ZyanU8) -> ZydisRegister ---

	/**
	* Returns the id of the specified register.
	*
	* @param   reg The register.
	*
	* @return  The id of the specified register, or -1 if an invalid parameter was passed.
	*/
	ZydisRegisterGetId :: proc(reg: ZydisRegister) -> ZyanI8 ---

	/**
	* Returns the register-class of the specified register.
	*
	* @param   reg The register.
	*
	* @return  The register-class of the specified register.
	*/
	ZydisRegisterGetClass :: proc(reg: ZydisRegister) -> ZydisRegisterClass ---

	/**
	* Returns the width of the specified register.
	*
	* @param   mode    The active machine mode.
	* @param   reg     The register.
	*
	* @return  The width of the specified register, or `ZYDIS_REGISTER_NONE` if the register is
	*          invalid for the active machine-mode.
	*/
	ZydisRegisterGetWidth :: proc(mode: ZydisMachineMode, reg: ZydisRegister) -> ZydisRegisterWidth ---

	/**
	* Returns the largest enclosing register of the given register.
	*
	* @param   mode    The active machine mode.
	* @param   reg     The register.
	*
	* @return  The largest enclosing register of the given register, or `ZYDIS_REGISTER_NONE` if the
	*          register is invalid for the active machine-mode.
	*/
	ZydisRegisterGetLargestEnclosing :: proc(mode: ZydisMachineMode, reg: ZydisRegister) -> ZydisRegister ---

	/**
	* Returns the specified register string.
	*
	* @param   reg The register.
	*
	* @return  The register string or `ZYAN_NULL`, if an invalid register was passed.
	*/
	ZydisRegisterGetString :: proc(reg: ZydisRegister) -> cstring ---

	/**
	* Returns the specified register string as `ZydisShortString`.
	*
	* @param   reg The register.
	*
	* @return  The register string or `ZYAN_NULL`, if an invalid register was passed.
	*
	* The `buffer` of the returned struct is guaranteed to be zero-terminated in this special case.
	*/
	ZydisRegisterGetStringWrapped :: proc(reg: ZydisRegister) -> ^ZydisShortString ---

	/**
	* Returns the width of the specified register-class.
	*
	* @param   mode            The active machine mode.
	* @param   register_class  The register class.
	*
	* @return  The width of the specified register.
	*/
	ZydisRegisterClassGetWidth :: proc(mode: ZydisMachineMode, register_class: ZydisRegisterClass) -> ZydisRegisterWidth ---
}

