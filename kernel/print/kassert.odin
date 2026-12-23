package print

import ah "../../asm_helpers"
import "base:runtime"

kassert_failure_handler :: proc(
	prefix, message: string,
	loc: runtime.Source_Code_Location,
) -> ! {
	serial_write("KASSERT failed: ")
	serial_write(prefix)
	serial_write(": ")
	serial_write(message)
	serial_write(" @ ")
	serial_write(loc.file_path)
	serial_write(":")
	serial_write_u64(u64(loc.line))
	serial_write(":")
	serial_write_u64(u64(loc.column))
	serial_write(" in ")
	serial_writeln(loc.procedure)
	ah.halt()
}

kensure :: proc(
	condition: bool,
	message := #caller_expression(condition),
	loc := #caller_location,
) {
	if !condition {
		serial_write("KERNEL ENSURE FAILURE :( : ")
		serial_write(message)
		serial_write(" @ ")
		serial_write(loc.file_path)
		serial_write(":")
		serial_write_hex(u64(loc.line))
		serial_writeln("")
		ah.halt()
	}
}
