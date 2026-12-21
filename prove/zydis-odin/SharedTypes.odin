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
 * Defines decoder/encoder-shared macros and types.
 */
package zydis

foreign import lib {
	"../zydis-build/libZydis.a",
	"../zydis-build/zycore/libZycore.a",
}


/* ============================================================================================== */
/* Macros                                                                                         */
/* ============================================================================================== */

/* ---------------------------------------------------------------------------------------------- */
/* Constants                                                                                      */
/* ---------------------------------------------------------------------------------------------- */
ZYDIS_MAX_INSTRUCTION_LENGTH    :: 15
ZYDIS_MAX_OPERAND_COUNT         :: 10 // TODO: Auto generate
ZYDIS_MAX_OPERAND_COUNT_VISIBLE  :: 5 // TODO: Auto generate

/**
* Defines the `ZydisMachineMode` enum.
*/
ZydisMachineMode_ :: enum u32 {
	/**
	* 64 bit mode.
	*/
	LONG_64        = 0,

	/**
	* 32 bit protected mode.
	*/
	LONG_COMPAT_32 = 1,

	/**
	* 16 bit protected mode.
	*/
	LONG_COMPAT_16 = 2,

	/**
	* 32 bit protected mode.
	*/
	LEGACY_32      = 3,

	/**
	* 16 bit protected mode.
	*/
	LEGACY_16      = 4,

	/**
	* 16 bit real mode.
	*/
	REAL_16        = 5,

	/**
	* Maximum value of this enum.
	*/
	MAX_VALUE      = 5,
}

/**
* Defines the `ZydisMachineMode` enum.
*/
ZydisMachineMode :: ZydisMachineMode_

/**
* Defines the `ZydisStackWidth` enum.
*/
ZydisStackWidth_ :: enum u32 {
	_16       = 0,
	_32       = 1,
	_64       = 2,

	/**
	* Maximum value of this enum.
	*/
	MAX_VALUE = 2,
}

/**
* Defines the `ZydisStackWidth` enum.
*/
ZydisStackWidth :: ZydisStackWidth_

/**
* Defines the `ZydisElementType` enum.
*/
ZydisElementType_ :: enum u32 {
	INVALID   = 0,

	/**
	* A struct type.
	*/
	STRUCT    = 1,

	/**
	* Unsigned integer value.
	*/
	UINT      = 2,

	/**
	* Signed integer value.
	*/
	INT       = 3,

	/**
	* 16-bit floating point value (`half`).
	*/
	FLOAT16   = 4,

	/**
	* 32-bit floating point value (`single`).
	*/
	FLOAT32   = 5,

	/**
	* 64-bit floating point value (`double`).
	*/
	FLOAT64   = 6,

	/**
	* 80-bit floating point value (`extended`).
	*/
	FLOAT80   = 7,

	/**
	* 16-bit brain floating point value.
	*/
	BFLOAT16  = 8,

	/**
	* Binary coded decimal value.
	*/
	LONGBCD   = 9,

	/**
	* A condition code (e.g. used by `CMPPD`, `VCMPPD`, ...).
	*/
	CC        = 10,

	/**
	* Maximum value of this enum.
	*/
	MAX_VALUE = 10,
}

/**
* Defines the `ZydisElementType` enum.
*/
ZydisElementType :: ZydisElementType_

/**
* Defines the `ZydisElementSize` datatype.
*/
ZydisElementSize :: ZyanU16

/**
* Defines the `ZydisOperandType` enum.
*/
ZydisOperandType_ :: enum u32 {
	/**
	* The operand is not used.
	*/
	UNUSED    = 0,

	/**
	* The operand is a register operand.
	*/
	REGISTER  = 1,

	/**
	* The operand is a memory operand.
	*/
	MEMORY    = 2,

	/**
	* The operand is a pointer operand with a segment:offset lvalue.
	*/
	POINTER   = 3,

	/**
	* The operand is an immediate operand.
	*/
	IMMEDIATE = 4,

	/**
	* Maximum value of this enum.
	*/
	MAX_VALUE = 4,
}

/**
* Defines the `ZydisOperandType` enum.
*/
ZydisOperandType :: ZydisOperandType_

/**
* Defines the `ZydisOperandEncoding` enum.
*/
ZydisOperandEncoding_ :: enum u32 {
	NONE         = 0,
	MODRM_REG    = 1,
	MODRM_RM     = 2,
	OPCODE       = 3,
	NDSNDD       = 4,
	IS4          = 5,
	MASK         = 6,
	DISP8        = 7,
	DISP16       = 8,
	DISP32       = 9,
	DISP64       = 10,
	DISP16_32_64 = 11,
	DISP32_32_64 = 12,
	DISP16_32_32 = 13,
	UIMM8        = 14,
	UIMM16       = 15,
	UIMM32       = 16,
	UIMM64       = 17,
	UIMM16_32_64 = 18,
	UIMM32_32_64 = 19,
	UIMM16_32_32 = 20,
	SIMM8        = 21,
	SIMM16       = 22,
	SIMM32       = 23,
	SIMM64       = 24,
	SIMM16_32_64 = 25,
	SIMM32_32_64 = 26,
	SIMM16_32_32 = 27,
	JIMM8        = 28,
	JIMM16       = 29,
	JIMM32       = 30,
	JIMM64       = 31,
	JIMM16_32_64 = 32,
	JIMM32_32_64 = 33,
	JIMM16_32_32 = 34,

	/**
	* Maximum value of this enum.
	*/
	MAX_VALUE    = 34,
}

/**
* Defines the `ZydisOperandEncoding` enum.
*/
ZydisOperandEncoding :: ZydisOperandEncoding_

/**
* Defines the `ZydisOperandVisibility` enum.
*/
ZydisOperandVisibility_ :: enum u32 {
	INVALID   = 0,

	/**
	* The operand is explicitly encoded in the instruction.
	*/
	EXPLICIT  = 1,

	/**
	* The operand is part of the opcode, but listed as an operand.
	*/
	IMPLICIT  = 2,

	/**
	* The operand is part of the opcode, and not typically listed as an operand.
	*/
	HIDDEN    = 3,

	/**
	* Maximum value of this enum.
	*/
	MAX_VALUE = 3,
}

/**
* Defines the `ZydisOperandVisibility` enum.
*/
ZydisOperandVisibility :: ZydisOperandVisibility_

/**
* Defines the `ZydisOperandAction` enum.
*/
ZydisOperandAction_ :: enum u32 {
	/* ------------------------------------------------------------------------------------------ */
	/* Elemental actions                                                                          */
	/* ------------------------------------------------------------------------------------------ */
	
	/**
	* The operand is read by the instruction.
	*/
	READ               = 1,

	/**
	* The operand is written by the instruction (must write).
	*/
	WRITE              = 2,

	/**
	* The operand is conditionally read by the instruction.
	*/
	CONDREAD           = 4,

	/**
	* The operand is conditionally written by the instruction (may write).
	*/
	CONDWRITE          = 8,

	/* ------------------------------------------------------------------------------------------ */
	/* Combined actions                                                                           */
	/* ------------------------------------------------------------------------------------------ */
	
	/**
	* The operand is read (must read) and written by the instruction (must write).
	*/
	READWRITE          = 3,

	/**
	* The operand is conditionally read (may read) and conditionally written by
	* the instruction (may write).
	*/
	CONDREAD_CONDWRITE = 12,

	/**
	* The operand is read (must read) and conditionally written by the
	* instruction (may write).
	*/
	READ_CONDWRITE     = 9,

	/**
	* The operand is written (must write) and conditionally read by the
	* instruction (may read).
	*/
	CONDREAD_WRITE     = 6,

	/**
	* Mask combining all reading access flags.
	*/
	MASK_READ          = 5,

	/**
	* Mask combining all writing access flags.
	*/
	MASK_WRITE         = 10,
}

/**
* Defines the `ZydisOperandAction` enum.
*/
ZydisOperandAction :: ZydisOperandAction_

/**
* Defines the `ZydisOperandActions` data-type.
*/
ZydisOperandActions :: ZyanU8

/**
* Defines the `ZydisInstructionEncoding` enum.
*/
ZydisInstructionEncoding_ :: enum u32 {
	/**
	* The instruction uses the legacy encoding.
	*/
	LEGACY    = 0,

	/**
	* The instruction uses the AMD 3DNow-encoding.
	*/
	_3DNOW    = 1,

	/**
	* The instruction uses the AMD XOP-encoding.
	*/
	XOP       = 2,

	/**
	* The instruction uses the VEX-encoding.
	*/
	VEX       = 3,

	/**
	* The instruction uses the EVEX-encoding.
	*/
	EVEX      = 4,

	/**
	* The instruction uses the MVEX-encoding.
	*/
	MVEX      = 5,

	/**
	* Maximum value of this enum.
	*/
	MAX_VALUE = 5,
}

/**
* Defines the `ZydisInstructionEncoding` enum.
*/
ZydisInstructionEncoding :: ZydisInstructionEncoding_

/**
* Defines the `ZydisOpcodeMap` enum.
*/
ZydisOpcodeMap_ :: enum u32 {
	DEFAULT   = 0,
	_0F       = 1,
	_0F38     = 2,
	_0F3A     = 3,
	MAP4      = 4, // not used
	MAP5      = 5,
	MAP6      = 6,
	MAP7      = 7, // not used
	_0F0F     = 8,
	XOP8      = 9,
	XOP9      = 10,
	XOPA      = 11,

	/**
	* Maximum value of this enum.
	*/
	MAX_VALUE = 11,
}

/**
* Defines the `ZydisOpcodeMap` enum.
*/
ZydisOpcodeMap :: ZydisOpcodeMap_

/**
* Defines the `ZydisInstructionAttributes` data-type.
*/
ZydisInstructionAttributes :: ZyanU64

/**
* The instruction has the `ModRM` byte.
*/
ZYDIS_ATTRIB_HAS_MODRM                  :: (1<<0)

/**
* The instruction has the `SIB` byte.
*/
ZYDIS_ATTRIB_HAS_SIB                    :: (1<<1)

/**
* The instruction has the `REX` prefix.
*/
ZYDIS_ATTRIB_HAS_REX                    :: (1<<2)

/**
* The instruction has the `XOP` prefix.
*/
ZYDIS_ATTRIB_HAS_XOP                    :: (1<<3)

/**
* The instruction has the `VEX` prefix.
*/
ZYDIS_ATTRIB_HAS_VEX                    :: (1<<4)

/**
* The instruction has the `EVEX` prefix.
*/
ZYDIS_ATTRIB_HAS_EVEX                   :: (1<<5)

/**
* The instruction has the `MVEX` prefix.
*/
ZYDIS_ATTRIB_HAS_MVEX                   :: (1<<6)

/**
* The instruction has one or more operands with position-relative offsets.
*/
ZYDIS_ATTRIB_IS_RELATIVE                :: (1<<7)

/**
* The instruction is privileged.
*
* Privileged instructions are any instructions that require a current ring level below 3.
*/
ZYDIS_ATTRIB_IS_PRIVILEGED              :: (1<<8)

/**
* The instruction accesses one or more CPU-flags.
*/
ZYDIS_ATTRIB_CPUFLAG_ACCESS             :: (1<<9)

/**
* The instruction may conditionally read the general CPU state.
*/
ZYDIS_ATTRIB_CPU_STATE_CR               :: (1<<10)

/**
* The instruction may conditionally write the general CPU state.
*/
ZYDIS_ATTRIB_CPU_STATE_CW               :: (1<<11)

/**
* The instruction may conditionally read the FPU state (X87, MMX).
*/
ZYDIS_ATTRIB_FPU_STATE_CR               :: (1<<12)

/**
* The instruction may conditionally write the FPU state (X87, MMX).
*/
ZYDIS_ATTRIB_FPU_STATE_CW               :: (1<<13)

/**
* The instruction may conditionally read the XMM state (AVX, AVX2, AVX-512).
*/
ZYDIS_ATTRIB_XMM_STATE_CR               :: (1<<14)

/**
* The instruction may conditionally write the XMM state (AVX, AVX2, AVX-512).
*/
ZYDIS_ATTRIB_XMM_STATE_CW               :: (1<<15)

/**
* The instruction accepts the `LOCK` prefix (`0xF0`).
*/
ZYDIS_ATTRIB_ACCEPTS_LOCK               :: (1<<16)

/**
* The instruction accepts the `REP` prefix (`0xF3`).
*/
ZYDIS_ATTRIB_ACCEPTS_REP                :: (1<<17)

/**
* The instruction accepts the `REPE`/`REPZ` prefix (`0xF3`).
*/
ZYDIS_ATTRIB_ACCEPTS_REPE               :: (1<<18)

/**
* The instruction accepts the `REPE`/`REPZ` prefix (`0xF3`).
*/
ZYDIS_ATTRIB_ACCEPTS_REPZ               :: ZYDIS_ATTRIB_ACCEPTS_REPE

/**
* The instruction accepts the `REPNE`/`REPNZ` prefix (`0xF2`).
*/
ZYDIS_ATTRIB_ACCEPTS_REPNE              :: (1<<19)

/**
* The instruction accepts the `REPNE`/`REPNZ` prefix (`0xF2`).
*/
ZYDIS_ATTRIB_ACCEPTS_REPNZ              :: ZYDIS_ATTRIB_ACCEPTS_REPNE

/**
* The instruction accepts the `BND` prefix (`0xF2`).
*/
ZYDIS_ATTRIB_ACCEPTS_BND                :: (1<<20)

/**
* The instruction accepts the `XACQUIRE` prefix (`0xF2`).
*/
ZYDIS_ATTRIB_ACCEPTS_XACQUIRE           :: (1<<21)

/**
* The instruction accepts the `XRELEASE` prefix (`0xF3`).
*/
ZYDIS_ATTRIB_ACCEPTS_XRELEASE           :: (1<<22)

/**
* The instruction accepts the `XACQUIRE`/`XRELEASE` prefixes (`0xF2`, `0xF3`)
* without the `LOCK` prefix (`0x0F`).
*/
ZYDIS_ATTRIB_ACCEPTS_HLE_WITHOUT_LOCK   :: (1<<23)

/**
* The instruction accepts branch hints (0x2E, 0x3E).
*/
ZYDIS_ATTRIB_ACCEPTS_BRANCH_HINTS       :: (1<<24)

/**
* The instruction accepts the `CET` `no-track` prefix (`0x3E`).
*/
ZYDIS_ATTRIB_ACCEPTS_NOTRACK            :: (1<<25)

/**
* The instruction accepts segment prefixes (`0x2E`, `0x36`, `0x3E`, `0x26`,
* `0x64`, `0x65`).
*/
ZYDIS_ATTRIB_ACCEPTS_SEGMENT            :: (1<<26)

/**
* The instruction has the `LOCK` prefix (`0xF0`).
*/
ZYDIS_ATTRIB_HAS_LOCK                   :: (1<<27)

/**
* The instruction has the `REP` prefix (`0xF3`).
*/
ZYDIS_ATTRIB_HAS_REP                    :: (1<<28)

/**
* The instruction has the `REPE`/`REPZ` prefix (`0xF3`).
*/
ZYDIS_ATTRIB_HAS_REPE                   :: (1<<29)

/**
* The instruction has the `REPE`/`REPZ` prefix (`0xF3`).
*/
ZYDIS_ATTRIB_HAS_REPZ                   :: ZYDIS_ATTRIB_HAS_REPE

/**
* The instruction has the `REPNE`/`REPNZ` prefix (`0xF2`).
*/
ZYDIS_ATTRIB_HAS_REPNE                  :: (1<<30)

/**
* The instruction has the `REPNE`/`REPNZ` prefix (`0xF2`).
*/
ZYDIS_ATTRIB_HAS_REPNZ                  :: ZYDIS_ATTRIB_HAS_REPNE

/**
* The instruction has the `BND` prefix (`0xF2`).
*/
ZYDIS_ATTRIB_HAS_BND                    :: (1<<31)

/**
* The instruction has the `XACQUIRE` prefix (`0xF2`).
*/
ZYDIS_ATTRIB_HAS_XACQUIRE               :: (1<<32)

/**
* The instruction has the `XRELEASE` prefix (`0xF3`).
*/
ZYDIS_ATTRIB_HAS_XRELEASE               :: (1<<33)

/**
* The instruction has the branch-not-taken hint (`0x2E`).
*/
ZYDIS_ATTRIB_HAS_BRANCH_NOT_TAKEN       :: (1<<34)

/**
* The instruction has the branch-taken hint (`0x3E`).
*/
ZYDIS_ATTRIB_HAS_BRANCH_TAKEN           :: (1<<35)

/**
* The instruction has the `CET` `no-track` prefix (`0x3E`).
*/
ZYDIS_ATTRIB_HAS_NOTRACK                :: (1<<36)

/**
* The instruction has the `CS` segment modifier (`0x2E`).
*/
ZYDIS_ATTRIB_HAS_SEGMENT_CS             :: (1<<37)

/**
* The instruction has the `SS` segment modifier (`0x36`).
*/
ZYDIS_ATTRIB_HAS_SEGMENT_SS             :: (1<<38)

/**
* The instruction has the `DS` segment modifier (`0x3E`).
*/
ZYDIS_ATTRIB_HAS_SEGMENT_DS             :: (1<<39)

/**
* The instruction has the `ES` segment modifier (`0x26`).
*/
ZYDIS_ATTRIB_HAS_SEGMENT_ES             :: (1<<40)

/**
* The instruction has the `FS` segment modifier (`0x64`).
*/
ZYDIS_ATTRIB_HAS_SEGMENT_FS             :: (1<<41)

/**
* The instruction has the `GS` segment modifier (`0x65`).
*/
ZYDIS_ATTRIB_HAS_SEGMENT_GS             :: (1<<42)

/**
* The instruction has a segment modifier.
*/
ZYDIS_ATTRIB_HAS_SEGMENT                :: (ZYDIS_ATTRIB_HAS_SEGMENT_CS|ZYDIS_ATTRIB_HAS_SEGMENT_SS|ZYDIS_ATTRIB_HAS_SEGMENT_DS|ZYDIS_ATTRIB_HAS_SEGMENT_ES|ZYDIS_ATTRIB_HAS_SEGMENT_FS|ZYDIS_ATTRIB_HAS_SEGMENT_GS)

/**
* The instruction has the operand-size override prefix (`0x66`).
*/
ZYDIS_ATTRIB_HAS_OPERANDSIZE            :: (1<<43) // TODO: rename

/**
* The instruction has the address-size override prefix (`0x67`).
*/
ZYDIS_ATTRIB_HAS_ADDRESSSIZE            :: (1<<44) // TODO: rename

/**
* The instruction has the `EVEX.b` bit set.
*
* This attribute is mainly used by the encoder.
*/
ZYDIS_ATTRIB_HAS_EVEX_B                 :: (1<<45) // TODO: rename

