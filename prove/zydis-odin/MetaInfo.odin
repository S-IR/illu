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
 * @brief
 */
package zydis

foreign import lib {
	"../zydis-build/libZydis.a",
	"../zydis-build/zycore/libZycore.a",
}


@(default_calling_convention="c")
foreign lib {
	/**
	* Returns the specified instruction category string.
	*
	* @param   category    The instruction category.
	*
	* @return  The instruction category string or `ZYAN_NULL`, if an invalid category was passed.
	*/
	ZydisCategoryGetString :: proc(category: ZydisInstructionCategory) -> cstring ---

	/**
	* Returns the specified isa-set string.
	*
	* @param   isa_set The isa-set.
	*
	* @return  The isa-set string or `ZYAN_NULL`, if an invalid isa-set was passed.
	*/
	ZydisISASetGetString :: proc(isa_set: ZydisISASet) -> cstring ---

	/**
	* Returns the specified isa-extension string.
	*
	* @param   isa_ext The isa-extension.
	*
	* @return  The isa-extension string or `ZYAN_NULL`, if an invalid isa-extension was passed.
	*/
	ZydisISAExtGetString :: proc(isa_ext: ZydisISAExt) -> cstring ---
}

