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
 * Defines the basic `ZydisDecodedInstruction` and `ZydisDecodedOperand` structs.
 */
package zydis

foreign import lib {
	"../zydis-build/libZydis.a",
	"../zydis-build/zycore/libZycore.a",
}


/**
* Defines the `ZydisOperandAttributes` data-type.
*/
ZydisOperandAttributes :: ZyanU8

/**
* The operand is a `MULTISOURCE4` register operand.
*
* This is a special register operand-type used by `4FMAPS` instructions where the given register
* points to the first register of a register range (4 registers in total).
*
* Example: ZMM3 -> [ZMM3..ZMM6]
*/
ZYDIS_OATTRIB_IS_MULTISOURCE4   :: 0x01 // (1 <<  0)

/**
* Defines the `ZydisMemoryOperandType` enum.
*/
ZydisMemoryOperandType_ :: enum u32 {
	INVALID   = 0,

	/**
	* Normal memory operand.
	*/
	MEM       = 1,

	/**
	* The memory operand is only used for address-generation. No real memory-access is
	* caused.
	*/
	AGEN      = 2,

	/**
	* A memory operand using `SIB` addressing form, where the index register is not used
	* in address calculation and scale is ignored. No real memory-access is caused.
	*/
	MIB       = 3,

	/**
	* A vector `SIB` memory addressing operand (`VSIB`).
	*/
	VSIB      = 4,

	/**
	* Maximum value of this enum.
	*/
	MAX_VALUE = 4,
}

/**
* Defines the `ZydisMemoryOperandType` enum.
*/
ZydisMemoryOperandType :: ZydisMemoryOperandType_

/**
* Extended info for register-operands.
*/
ZydisDecodedOperandReg_ :: struct {
	/**
	* The register value.
	*/
	value: ZydisRegister,
}

/**
* Extended info for register-operands.
*/
ZydisDecodedOperandReg :: ZydisDecodedOperandReg_

/**
* Extended info for memory-operands.
*/
ZydisDecodedOperandMem_ :: struct {
	/**
	* The type of the memory operand.
	*/
	type: ZydisMemoryOperandType,

	/**
	* The segment register.
	*/
	segment: ZydisRegister,

	/**
	* The base register.
	*/
	base: ZydisRegister,

	/**
	* The index register.
	*/
	index: ZydisRegister,

	/**
	* The scale factor.
	*/
	scale: ZyanU8,
	disp:  ZydisDecodedOperandMemDisp_,
}

/**
* Extended info for memory-operands with displacement.
*/
ZydisDecodedOperandMemDisp_ :: struct {
	/**
	* Signals, if the displacement value is used.
	*/
	has_displacement: ZyanBool,

	/**
	* The displacement value
	*/
	value: ZyanI64,
}

/**
* Extended info for memory-operands.
*/
ZydisDecodedOperandMem :: ZydisDecodedOperandMem_

/**
* Extended info for pointer-operands.
*/
ZydisDecodedOperandPtr_ :: struct {
	segment: ZyanU16,
	offset:  ZyanU32,
}

/**
* Extended info for pointer-operands.
*/
ZydisDecodedOperandPtr :: ZydisDecodedOperandPtr_

/**
* Extended info for immediate-operands.
*/
ZydisDecodedOperandImm_ :: struct {
	/**
	* Signals, if the immediate value is signed.
	*/
	is_signed: ZyanBool,

	/**
	* Signals, if the immediate value contains a relative offset. You can use
	* `ZydisCalcAbsoluteAddress` to determine the absolute address value.
	*/
	is_relative: ZyanBool,
	value:       ZydisDecodedOperandImmValue_,
}

/**
* The immediate value.
*/
ZydisDecodedOperandImmValue_ :: struct #raw_union {
	u: ZyanU64,
	s: ZyanI64,
}

/**
* Extended info for immediate-operands.
*/
ZydisDecodedOperandImm :: ZydisDecodedOperandImm_

/**
* Defines the `ZydisDecodedOperand` struct.
*/
ZydisDecodedOperand_ :: struct {
	/**
	* The operand-id.
	*/
	id: ZyanU8,

	/**
	* The visibility of the operand.
	*/
	visibility: ZydisOperandVisibility,

	/**
	* The operand-actions.
	*/
	actions: ZydisOperandActions,

	/**
	* The operand-encoding.
	*/
	encoding: ZydisOperandEncoding,

	/**
	* The logical size of the operand (in bits).
	*/
	size: ZyanU16,

	/**
	* The element-type.
	*/
	element_type: ZydisElementType,

	/**
	* The size of a single element.
	*/
	element_size: ZydisElementSize,

	/**
	* The number of elements.
	*/
	element_count: ZyanU16,

	/*
	* Additional operand attributes.
	*/
	attributes: ZydisOperandAttributes,

	/**
	* The type of the operand.
	*/
	type: ZydisOperandType,

	/*
	* Operand type specific information.
	*
	* The enabled union variant is determined by the `type` field.
	*/
	using _: struct #raw_union {
		reg: ZydisDecodedOperandReg,
		mem: ZydisDecodedOperandMem,
		ptr: ZydisDecodedOperandPtr,
		imm: ZydisDecodedOperandImm,
	},
}

/**
* Defines the `ZydisDecodedOperand` struct.
*/
ZydisDecodedOperand :: ZydisDecodedOperand_

/**
* Defines the `ZydisAccessedFlagsMask` data-type.
*/
ZydisAccessedFlagsMask :: ZyanU32

/**
* @defgroup decoder_cpu_flags CPU flags
* @ingroup decoder
*
* Constants used for testing CPU flags accessed by an instruction.
*
* @{
*/

/**
* Carry flag.
*/
ZYDIS_CPUFLAG_CF    :: (1<<0)

/**
* Parity flag.
*/
ZYDIS_CPUFLAG_PF    :: (1<<2)

/**
* Adjust flag.
*/
ZYDIS_CPUFLAG_AF    :: (1<<4)

/**
* Zero flag.
*/
ZYDIS_CPUFLAG_ZF    :: (1<<6)

/**
* Sign flag.
*/
ZYDIS_CPUFLAG_SF    :: (1<<7)

/**
* Trap flag.
*/
ZYDIS_CPUFLAG_TF    :: (1<<8)

/**
* Interrupt enable flag.
*/
ZYDIS_CPUFLAG_IF    :: (1<<9)

/**
* Direction flag.
*/
ZYDIS_CPUFLAG_DF    :: (1<<10)

/**
* Overflow flag.
*/
ZYDIS_CPUFLAG_OF    :: (1<<11)

/**
* I/O privilege level flag.
*/
ZYDIS_CPUFLAG_IOPL  :: (1<<12)

/**
* Nested task flag.
*/
ZYDIS_CPUFLAG_NT    :: (1<<14)

/**
* Resume flag.
*/
ZYDIS_CPUFLAG_RF    :: (1<<16)

/**
* Virtual 8086 mode flag.
*/
ZYDIS_CPUFLAG_VM    :: (1<<17)

/**
* Alignment check.
*/
ZYDIS_CPUFLAG_AC    :: (1<<18)

/**
* Virtual interrupt flag.
*/
ZYDIS_CPUFLAG_VIF   :: (1<<19)

/**
* Virtual interrupt pending.
*/
ZYDIS_CPUFLAG_VIP   :: (1<<20)

/**
* Able to use CPUID instruction.
*/
ZYDIS_CPUFLAG_ID    :: (1<<21)

/**
* @}
*/

/**
* @defgroup decoder_fpu_flags FPU flags
* @ingroup decoder
*
* Constants used for testing FPU flags accessed by an instruction.
*
* @{
*/

/**
* FPU condition-code flag 0.
*/
ZYDIS_FPUFLAG_C0    :: (1<<0)

/**
* FPU condition-code flag 1.
*/
ZYDIS_FPUFLAG_C1    :: (1<<1)

/**
* FPU condition-code flag 2.
*/
ZYDIS_FPUFLAG_C2    :: (1<<2)

/**
* FPU condition-code flag 3.
*/
ZYDIS_FPUFLAG_C3    :: (1<<3)

/*
* Information about CPU/FPU flags accessed by the instruction.
*/
ZydisAccessedFlags_ :: struct {
	/*
	* As mask containing the flags `TESTED` by the instruction.
	*/
	tested: ZydisAccessedFlagsMask,

	/*
	* As mask containing the flags `MODIFIED` by the instruction.
	*/
	modified: ZydisAccessedFlagsMask,

	/*
	* As mask containing the flags `SET_0` by the instruction.
	*/
	set_0: ZydisAccessedFlagsMask,

	/*
	* As mask containing the flags `SET_1` by the instruction.
	*/
	set_1: ZydisAccessedFlagsMask,

	/*
	* As mask containing the flags `UNDEFINED` by the instruction.
	*/
	undefined: ZydisAccessedFlagsMask,
}

/*
* Information about CPU/FPU flags accessed by the instruction.
*/
ZydisAccessedFlags :: ZydisAccessedFlags_

/**
* Defines the `ZydisBranchType` enum.
*/
ZydisBranchType_ :: enum u32 {
	/**
	* The instruction is not a branch instruction.
	*/
	NONE      = 0,

	/**
	* The instruction is a short (8-bit) branch instruction.
	*/
	SHORT     = 1,

	/**
	* The instruction is a near (16-bit or 32-bit) branch instruction.
	*/
	NEAR      = 2,

	/**
	* The instruction is a far (inter-segment) branch instruction.
	*/
	FAR       = 3,

	/**
	* Maximum value of this enum.
	*/
	MAX_VALUE = 3,
}

/**
* Defines the `ZydisBranchType` enum.
*/
ZydisBranchType :: ZydisBranchType_

/**
* Defines the `ZydisExceptionClass` enum.
*/
ZydisExceptionClass_ :: enum u32 {
	NONE      = 0,

	// TODO: FP Exceptions
	SSE1      = 1,
	SSE2      = 2,
	SSE3      = 3,
	SSE4      = 4,
	SSE5      = 5,
	SSE7      = 6,
	AVX1      = 7,
	AVX2      = 8,
	AVX3      = 9,
	AVX4      = 10,
	AVX5      = 11,
	AVX6      = 12,
	AVX7      = 13,
	AVX8      = 14,
	AVX11     = 15,
	AVX12     = 16,
	E1        = 17,
	E1NF      = 18,
	E2        = 19,
	E2NF      = 20,
	E3        = 21,
	E3NF      = 22,
	E4        = 23,
	E4NF      = 24,
	E5        = 25,
	E5NF      = 26,
	E6        = 27,
	E6NF      = 28,
	E7NM      = 29,
	E7NM128   = 30,
	E9NF      = 31,
	E10       = 32,
	E10NF     = 33,
	E11       = 34,
	E11NF     = 35,
	E12       = 36,
	E12NP     = 37,
	K20       = 38,
	K21       = 39,
	AMXE1     = 40,
	AMXE2     = 41,
	AMXE3     = 42,
	AMXE4     = 43,
	AMXE5     = 44,
	AMXE6     = 45,

	/**
	* Maximum value of this enum.
	*/
	MAX_VALUE = 45,
}

/**
* Defines the `ZydisExceptionClass` enum.
*/
ZydisExceptionClass :: ZydisExceptionClass_

/**
* Defines the `ZydisMaskMode` enum.
*/
ZydisMaskMode_ :: enum u32 {
	INVALID         = 0,

	/**
	* Masking is disabled for the current instruction (`K0` register is used).
	*/
	DISABLED        = 1,

	/**
	* The embedded mask register is used as a merge-mask.
	*/
	MERGING         = 2,

	/**
	* The embedded mask register is used as a zero-mask.
	*/
	ZEROING         = 3,

	/**
	* The embedded mask register is used as a control-mask (element selector).
	*/
	CONTROL         = 4,

	/**
	* The embedded mask register is used as a zeroing control-mask (element selector).
	*/
	CONTROL_ZEROING = 5,

	/**
	* Maximum value of this enum.
	*/
	MAX_VALUE       = 5,
}

/**
* Defines the `ZydisMaskMode` enum.
*/
ZydisMaskMode :: ZydisMaskMode_

/**
* Defines the `ZydisBroadcastMode` enum.
*/
ZydisBroadcastMode_ :: enum u32 {
	INVALID   = 0,
	_1_TO_2   = 1,
	_1_TO_4   = 2,
	_1_TO_8   = 3,
	_1_TO_16  = 4,
	_1_TO_32  = 5,
	_1_TO_64  = 6,
	_2_TO_4   = 7,
	_2_TO_8   = 8,
	_2_TO_16  = 9,
	_4_TO_8   = 10,
	_4_TO_16  = 11,
	_8_TO_16  = 12,

	/**
	* Maximum value of this enum.
	*/
	MAX_VALUE = 12,
}

/**
* Defines the `ZydisBroadcastMode` enum.
*/
ZydisBroadcastMode :: ZydisBroadcastMode_

/**
* Defines the `ZydisRoundingMode` enum.
*/
ZydisRoundingMode_ :: enum u32 {
	INVALID   = 0,

	/**
	* Round to nearest.
	*/
	RN        = 1,

	/**
	* Round down.
	*/
	RD        = 2,

	/**
	* Round up.
	*/
	RU        = 3,

	/**
	* Round towards zero.
	*/
	RZ        = 4,

	/**
	* Maximum value of this enum.
	*/
	MAX_VALUE = 4,
}

/**
* Defines the `ZydisRoundingMode` enum.
*/
ZydisRoundingMode :: ZydisRoundingMode_

/**
* Defines the `ZydisSwizzleMode` enum.
*/
ZydisSwizzleMode_ :: enum u32 {
	INVALID   = 0,
	DCBA      = 1,
	CDAB      = 2,
	BADC      = 3,
	DACB      = 4,
	AAAA      = 5,
	BBBB      = 6,
	CCCC      = 7,
	DDDD      = 8,

	/**
	* Maximum value of this enum.
	*/
	MAX_VALUE = 8,
}

/**
* Defines the `ZydisSwizzleMode` enum.
*/
ZydisSwizzleMode :: ZydisSwizzleMode_

/**
* Defines the `ZydisConversionMode` enum.
*/
ZydisConversionMode_ :: enum u32 {
	INVALID   = 0,
	FLOAT16   = 1,
	SINT8     = 2,
	UINT8     = 3,
	SINT16    = 4,
	UINT16    = 5,

	/**
	* Maximum value of this enum.
	*/
	MAX_VALUE = 5,
}

/**
* Defines the `ZydisConversionMode` enum.
*/
ZydisConversionMode :: ZydisConversionMode_

/**
* Defines the `ZydisPrefixType` enum.
*/
ZydisPrefixType_ :: enum u32 {
	/**
	* The prefix is ignored by the instruction.
	*
	* This applies to all prefixes that are not accepted by the instruction in general or the
	* ones that are overwritten by a prefix of the same group closer to the instruction opcode.
	*/
	IGNORED   = 0,

	/**
	* The prefix is effectively used by the instruction.
	*/
	EFFECTIVE = 1,

	/**
	* The prefix is used as a mandatory prefix.
	*
	* A mandatory prefix is interpreted as an opcode extension and has no further effect on the
	* instruction.
	*/
	MANDATORY = 2,

	/**
	* Maximum value of this enum.
	*/
	MAX_VALUE = 2,
}

/**
* Defines the `ZydisPrefixType` enum.
*/
ZydisPrefixType :: ZydisPrefixType_

/**
* Detailed info about the `REX` prefix.
*/
ZydisDecodedInstructionRawRex_ :: struct {
	/**
	* 64-bit operand-size promotion.
	*/
	W: ZyanU8,

	/**
	* Extension of the `ModRM.reg` field.
	*/
	R: ZyanU8,

	/**
	* Extension of the `SIB.index` field.
	*/
	X: ZyanU8,

	/**
	* Extension of the `ModRM.rm`, `SIB.base`, or `opcode.reg` field.
	*/
	B: ZyanU8,

	/**
	* The offset of the effective `REX` byte, relative to the beginning of the
	* instruction, in bytes.
	*
	* This offset always points to the "effective" `REX` prefix (the one closest to the
	* instruction opcode), if multiple `REX` prefixes are present.
	*
	* Note that the `REX` byte can be the first byte of the instruction, which would lead
	* to an offset of `0`. Please refer to the instruction attributes to check for the
	* presence of the `REX` prefix.
	*/
	offset: ZyanU8,
}

/**
* Detailed info about the `REX` prefix.
*/
ZydisDecodedInstructionRawRex :: ZydisDecodedInstructionRawRex_

/**
* Detailed info about the `XOP` prefix.
*/
ZydisDecodedInstructionRawXop_ :: struct {
	/**
	* Extension of the `ModRM.reg` field (inverted).
	*/
	R: ZyanU8,

	/**
	* Extension of the `SIB.index` field (inverted).
	*/
	X: ZyanU8,

	/**
	* Extension of the `ModRM.rm`, `SIB.base`, or `opcode.reg` field (inverted).
	*/
	B: ZyanU8,

	/**
	* Opcode-map specifier.
	*/
	m_mmmm: ZyanU8,

	/**
	* 64-bit operand-size promotion or opcode-extension.
	*/
	W: ZyanU8,

	/**
	* `NDS`/`NDD` (non-destructive-source/destination) register
	* specifier (inverted).
	*/
	vvvv: ZyanU8,

	/**
	* Vector-length specifier.
	*/
	L: ZyanU8,

	/**
	* Compressed legacy prefix.
	*/
	pp: ZyanU8,

	/**
	* The offset of the first xop byte, relative to the beginning of
	* the instruction, in bytes.
	*/
	offset: ZyanU8,
}

/**
* Detailed info about the `XOP` prefix.
*/
ZydisDecodedInstructionRawXop :: ZydisDecodedInstructionRawXop_

/**
* Detailed info about the `VEX` prefix.
*/
ZydisDecodedInstructionRawVex_ :: struct {
	/**
	* Extension of the `ModRM.reg` field (inverted).
	*/
	R: ZyanU8,

	/**
	* Extension of the `SIB.index` field (inverted).
	*/
	X: ZyanU8,

	/**
	* Extension of the `ModRM.rm`, `SIB.base`, or `opcode.reg` field (inverted).
	*/
	B: ZyanU8,

	/**
	* Opcode-map specifier.
	*/
	m_mmmm: ZyanU8,

	/**
	* 64-bit operand-size promotion or opcode-extension.
	*/
	W: ZyanU8,

	/**
	* `NDS`/`NDD` (non-destructive-source/destination) register specifier
	*  (inverted).
	*/
	vvvv: ZyanU8,

	/**
	* Vector-length specifier.
	*/
	L: ZyanU8,

	/**
	* Compressed legacy prefix.
	*/
	pp: ZyanU8,

	/**
	* The offset of the first `VEX` byte, relative to the beginning of the instruction, in
	* bytes.
	*/
	offset: ZyanU8,

	/**
	* The size of the `VEX` prefix, in bytes.
	*/
	size: ZyanU8,
}

/**
* Detailed info about the `VEX` prefix.
*/
ZydisDecodedInstructionRawVex :: ZydisDecodedInstructionRawVex_

/**
* Detailed info about the `EVEX` prefix.
*/
ZydisDecodedInstructionRawEvex :: struct {
	/**
	* Extension of the `ModRM.reg` field (inverted).
	*/
	R: ZyanU8,

	/**
	* Extension of the `SIB.index/vidx` field (inverted).
	*/
	X: ZyanU8,

	/**
	* Extension of the `ModRM.rm` or `SIB.base` field (inverted).
	*/
	B: ZyanU8,

	/**
	* High-16 register specifier modifier (inverted).
	*/
	R2: ZyanU8,

	/**
	* Opcode-map specifier.
	*/
	mmm: ZyanU8,

	/**
	* 64-bit operand-size promotion or opcode-extension.
	*/
	W: ZyanU8,

	/**
	* `NDS`/`NDD` (non-destructive-source/destination) register specifier
	* (inverted).
	*/
	vvvv: ZyanU8,

	/**
	* Compressed legacy prefix.
	*/
	pp: ZyanU8,

	/**
	* Zeroing/Merging.
	*/
	z: ZyanU8,

	/**
	* Vector-length specifier or rounding-control (most significant bit).
	*/
	L2: ZyanU8,

	/**
	* Vector-length specifier or rounding-control (least significant bit).
	*/
	L: ZyanU8,

	/**
	* Broadcast/RC/SAE context.
	*/
	b: ZyanU8,

	/**
	* High-16 `NDS`/`VIDX` register specifier.
	*/
	V2: ZyanU8,

	/**
	* Embedded opmask register specifier.
	*/
	aaa: ZyanU8,

	/**
	* The offset of the first evex byte, relative to the beginning of the
	* instruction, in bytes.
	*/
	offset: ZyanU8,
}

/**
* Detailed info about the `MVEX` prefix.
*/
ZydisDecodedInstructionRawMvex_ :: struct {
	/**
	* Extension of the `ModRM.reg` field (inverted).
	*/
	R: ZyanU8,

	/**
	* Extension of the `SIB.index/vidx` field (inverted).
	*/
	X: ZyanU8,

	/**
	* Extension of the `ModRM.rm` or `SIB.base` field (inverted).
	*/
	B: ZyanU8,

	/**
	* High-16 register specifier modifier (inverted).
	*/
	R2: ZyanU8,

	/**
	* Opcode-map specifier.
	*/
	mmmm: ZyanU8,

	/**
	* 64-bit operand-size promotion or opcode-extension.
	*/
	W: ZyanU8,

	/**
	* `NDS`/`NDD` (non-destructive-source/destination) register specifier
	*  (inverted).
	*/
	vvvv: ZyanU8,

	/**
	* Compressed legacy prefix.
	*/
	pp: ZyanU8,

	/**
	* Non-temporal/eviction hint.
	*/
	E: ZyanU8,

	/**
	* Swizzle/broadcast/up-convert/down-convert/static-rounding controls.
	*/
	SSS: ZyanU8,

	/**
	* High-16 `NDS`/`VIDX` register specifier.
	*/
	V2: ZyanU8,

	/**
	* Embedded opmask register specifier.
	*/
	kkk: ZyanU8,

	/**
	* The offset of the first mvex byte, relative to the beginning of the
	* instruction, in bytes.
	*/
	offset: ZyanU8,
}

/**
* Detailed info about the `MVEX` prefix.
*/
ZydisDecodedInstructionRawMvex :: ZydisDecodedInstructionRawMvex_

/**
* Extended info for `AVX` instructions.
*/
ZydisDecodedInstructionAvx_ :: struct {
	/**
	* The `AVX` vector-length.
	*/
	vector_length: ZyanU16,
	mask:          ZydisDecodedInstructionAvxMask_,
	broadcast:     ZydisDecodedInstructionAvxBroadcast_,
	rounding:      ZydisDecodedInstructionAvxRounding_,
	swizzle:       ZydisDecodedInstructionAvxSwizzle_,
	conversion:    ZydisDecodedInstructionAvxConversion_,

	/**
	* Signals, if the `SAE` (suppress-all-exceptions) functionality is
	* enabled for the instruction.
	*/
	has_sae: ZyanBool,

	/**
	* Signals, if the instruction has a memory-eviction-hint (`KNC` only).
	*/
	has_eviction_hint: ZyanBool,
}

/**
* Info about the embedded writemask-register (`AVX-512` and `KNC` only).
*/
ZydisDecodedInstructionAvxMask_ :: struct {
	/**
	* The masking mode.
	*/
	mode: ZydisMaskMode,

	/**
	* The mask register.
	*/
	reg: ZydisRegister,
}

/**
* Contains info about the `AVX` broadcast.
*/
ZydisDecodedInstructionAvxBroadcast_ :: struct {
	/**
	* Signals, if the broadcast is a static broadcast.
	*
	* This is the case for instructions with inbuilt broadcast functionality, which is
	* always active and not controlled by the `EVEX/MVEX.RC` bits.
	*/
	is_static: ZyanBool,

	/**
	* The `AVX` broadcast-mode.
	*/
	mode: ZydisBroadcastMode,
}

/**
* Contains info about the `AVX` rounding.
*/
ZydisDecodedInstructionAvxRounding_ :: struct {
	/**
	* The `AVX` rounding-mode.
	*/
	mode: ZydisRoundingMode,
}

/**
* Contains info about the `AVX` register-swizzle (`KNC` only).
*/
ZydisDecodedInstructionAvxSwizzle_ :: struct {
	/**
	* The `AVX` register-swizzle mode.
	*/
	mode: ZydisSwizzleMode,
}

/**
* Contains info about the `AVX` data-conversion (`KNC` only).
*/
ZydisDecodedInstructionAvxConversion_ :: struct {
	/**
	* The `AVX` data-conversion mode.
	*/
	mode: ZydisConversionMode,
}

/**
* Extended info for `AVX` instructions.
*/
ZydisDecodedInstructionAvx :: ZydisDecodedInstructionAvx_

/**
* Instruction meta info.
*/
ZydisDecodedInstructionMeta_ :: struct {
	/**
	* The instruction category.
	*/
	category: ZydisInstructionCategory,

	/**
	* The ISA-set.
	*/
	isa_set: ZydisISASet,

	/**
	* The ISA-set extension.
	*/
	isa_ext: ZydisISAExt,

	/**
	* The branch type.
	*/
	branch_type: ZydisBranchType,

	/**
	* The exception class.
	*/
	exception_class: ZydisExceptionClass,
}

/**
* Instruction meta info.
*/
ZydisDecodedInstructionMeta :: ZydisDecodedInstructionMeta_

/**
* Detailed info about different instruction-parts like `ModRM`, `SIB` or
* encoding-prefixes.
*/
ZydisDecodedInstructionRaw_ :: struct {
	/**
	* The number of legacy prefixes.
	*/
	prefix_count: ZyanU8,
	prefixes:     [15]ZydisDecodedInstructionRawPrefixes_,

	/*
	* Copy of the `encoding` field.
	*
	* This is here to allow the Rust bindings to treat the following union as an `enum`,
	* sparing us a lot of unsafe code. Prefer using the regular `encoding` field in C/C++ code.
	*/
	encoding2: ZydisInstructionEncoding,

	/*
	* Union for things from various mutually exclusive encodings.
	*/
	using _: struct #raw_union {
		rex:  ZydisDecodedInstructionRawRex,
		xop:  ZydisDecodedInstructionRawXop,
		vex:  ZydisDecodedInstructionRawVex,
		evex: ZydisDecodedInstructionRawEvex,
		mvex: ZydisDecodedInstructionRawMvex,
	},

	/*
	* Union for things from various mutually exclusive encodings.
	*/
	modrm: ZydisDecodedInstructionModRm_,
	sib:   ZydisDecodedInstructionRawSib_,
	disp:  ZydisDecodedInstructionRawDisp_,
	imm:   [2]ZydisDecodedInstructionRawImm_,
}

/**
* Detailed info about the legacy prefixes (including `REX`).
*/
ZydisDecodedInstructionRawPrefixes_ :: struct {
	/**
	* The prefix type.
	*/
	type: ZydisPrefixType,

	/**
	* The prefix byte.
	*/
	value: ZyanU8,
}

/**
* Detailed info about the `ModRM` byte.
*/
ZydisDecodedInstructionModRm_ :: struct {
	/**
	* The addressing mode.
	*/
	mod: ZyanU8,

	/**
	* Register specifier or opcode-extension.
	*/
	reg: ZyanU8,

	/**
	* Register specifier or opcode-extension.
	*/
	rm: ZyanU8,

	/**
	* The offset of the `ModRM` byte, relative to the beginning of the
	* instruction, in bytes.
	*/
	offset: ZyanU8,
}

/**
* Detailed info about the `SIB` byte.
*/
ZydisDecodedInstructionRawSib_ :: struct {
	/**
	* The scale factor.
	*/
	scale: ZyanU8,

	/**
	* The index-register specifier.
	*/
	index: ZyanU8,

	/**
	* The base-register specifier.
	*/
	base: ZyanU8,

	/**
	* The offset of the `SIB` byte, relative to the beginning of the
	* instruction, in bytes.
	*/
	offset: ZyanU8,
}

/**
* Detailed info about displacement-bytes.
*/
ZydisDecodedInstructionRawDisp_ :: struct {
	/**
	* The displacement value
	*/
	value: ZyanI64,

	/**
	* The physical displacement size, in bits.
	*/
	size: ZyanU8,

	// TODO: publish cd8 scale
	/**
	* The offset of the displacement data, relative to the beginning of the
	* instruction, in bytes.
	*/
	offset: ZyanU8,
}

/**
* Detailed info about immediate-bytes.
*/
ZydisDecodedInstructionRawImm_ :: struct {
	/**
	* Signals, if the immediate value is signed.
	*/
	is_signed: ZyanBool,

	/**
	* Signals, if the immediate value contains a relative offset. You can use
	* `ZydisCalcAbsoluteAddress` to determine the absolute address value.
	*/
	is_relative: ZyanBool,
	value:       ZydisDecodedInstructionRawImmValue_,

	/**
	* The physical immediate size, in bits.
	*/
	size: ZyanU8,

	/**
	* The offset of the immediate data, relative to the beginning of the
	* instruction, in bytes.
	*/
	offset: ZyanU8,
}

/**
* The immediate value.
*/
ZydisDecodedInstructionRawImmValue_ :: struct #raw_union {
	u: ZyanU64,
	s: ZyanI64,
}

/**
* Detailed info about different instruction-parts like `ModRM`, `SIB` or
* encoding-prefixes.
*/
ZydisDecodedInstructionRaw :: ZydisDecodedInstructionRaw_

/**
* Information about a decoded instruction.
*/
ZydisDecodedInstruction_ :: struct {
	/**
	* The machine mode used to decode this instruction.
	*/
	machine_mode: ZydisMachineMode,

	/**
	* The instruction-mnemonic.
	*/
	mnemonic: ZydisMnemonic,

	/**
	* The length of the decoded instruction.
	*/
	length: ZyanU8,

	/**
	* The instruction-encoding (`LEGACY`, `3DNOW`, `VEX`, `EVEX`, `XOP`).
	*/
	encoding: ZydisInstructionEncoding,

	/**
	* The opcode-map.
	*/
	opcode_map: ZydisOpcodeMap,

	/**
	* The instruction-opcode.
	*/
	opcode: ZyanU8,

	/**
	* The stack width.
	*/
	stack_width: ZyanU8,

	/**
	* The effective operand width.
	*/
	operand_width: ZyanU8,

	/**
	* The effective address width.
	*/
	address_width: ZyanU8,

	/**
	* The number of instruction-operands.
	*
	* Explicit and implicit operands are guaranteed to be in the front and ordered as they are
	* printed by the formatter in `Intel` mode. No assumptions can be made about the order of
	* hidden operands, except that they always located behind the explicit and implicit operands.
	*/
	operand_count: ZyanU8,

	/**
	* The number of explicit (visible) instruction-operands.
	*
	* Explicit and implicit operands are guaranteed to be in the front and ordered as they are
	* printed by the formatter in `Intel` mode.
	*/
	operand_count_visible: ZyanU8,

	/**
	* See @ref instruction_attributes.
	*/
	attributes: ZydisInstructionAttributes,

	/**
	* Information about CPU flags accessed by the instruction.
	*
	* The bits in the masks correspond to the actual bits in the `FLAGS/EFLAGS/RFLAGS`
	* register. See @ref decoder_cpu_flags.
	*/
	cpu_flags: ^ZydisAccessedFlags,

	/**
	* Information about FPU flags accessed by the instruction.
	*
	* See @ref decoder_fpu_flags.
	*/
	fpu_flags: ^ZydisAccessedFlags,

	/**
	* Extended info for `AVX` instructions.
	*/
	avx: ZydisDecodedInstructionAvx,

	/**
	* Meta info.
	*/
	meta: ZydisDecodedInstructionMeta,

	/**
	* Detailed info about different instruction-parts like `ModRM`, `SIB` or
	* encoding-prefixes.
	*/
	raw: ZydisDecodedInstructionRaw,
}

/**
* Information about a decoded instruction.
*/
ZydisDecodedInstruction :: ZydisDecodedInstruction_

/**
* The decoder context is used to preserve some internal state between subsequent decode
* operations for THE SAME instruction.
*
* The context is initialized by @c ZydisDecoderDecodeInstruction and required by e.g.
* @c ZydisDecoderDecodeOperands.
*
* All fields in this struct should be considered as "private". Any changes may lead to unexpected
* behavior.
*
* This struct is neither ABI nor API stable!
*/
ZydisDecoderContext_ :: struct {
	/**
	* A pointer to the internal instruction definition.
	*/
	definition: rawptr,

	/**
	* Contains the effective operand-size index.
	*
	* 0 = 16 bit, 1 = 32 bit, 2 = 64 bit
	*/
	eosz_index: ZyanU8,

	/**
	* Contains the effective address-size index.
	*
	* 0 = 16 bit, 1 = 32 bit, 2 = 64 bit
	*/
	easz_index: ZyanU8,

	vector_unified: struct {
		W:    ZyanU8,
		R:    ZyanU8,
		X:    ZyanU8,
		B:    ZyanU8,
		L:    ZyanU8,
		LL:   ZyanU8,
		R2:   ZyanU8,
		V2:   ZyanU8,
		vvvv: ZyanU8,
		mask: ZyanU8,
	},

	reg_info: struct {
		/**
		* Signals if the `modrm.mod == 3` or `reg` form is forced for the instruction.
		*/
		is_mod_reg: ZyanBool,

		/**
		* The final register id for the `reg` encoded register.
		*/
		id_reg: ZyanU8,

		/**
		* The final register id for the `rm` encoded register.
		*
		* This value is only set, if a register is encoded in `modrm.rm`.
		*/
		id_rm: ZyanU8,

		/**
		* The final register id for the `ndsndd` (`.vvvv`) encoded register.
		*/
		id_ndsndd: ZyanU8,

		/**
		* The final register id for the base register.
		*
		* This value is only set, if a memory operand is encoded in `modrm.rm`.
		*/
		id_base: ZyanU8,

		/**
		* The final register id for the index register.
		*
		* This value is only set, if a memory operand is encoded in `modrm.rm` and the `SIB` byte
		* is present.
		*/
		id_index: ZyanU8,
	},

	evex: struct {
		/**
		* The EVEX tuple-type.
		*/
		tuple_type: ZyanU8,

		/**
		* The EVEX element-size.
		*/
		element_size: ZyanU8,
	},

	mvex: struct {
		/**
		* The MVEX functionality.
		*/
		functionality: ZyanU8,
	},

	/**
	* The scale factor for EVEX/MVEX compressed 8-bit displacement values.
	*/
	cd8_scale: ZyanU8, // TODO: Could make sense to expose this in the ZydisDecodedInstruction
}

/**
* The decoder context is used to preserve some internal state between subsequent decode
* operations for THE SAME instruction.
*
* The context is initialized by @c ZydisDecoderDecodeInstruction and required by e.g.
* @c ZydisDecoderDecodeOperands.
*
* All fields in this struct should be considered as "private". Any changes may lead to unexpected
* behavior.
*
* This struct is neither ABI nor API stable!
*/
ZydisDecoderContext :: ZydisDecoderContext_

