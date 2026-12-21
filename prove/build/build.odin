package build

import "core:fmt"
import "core:os"

BUILD_DIR :: "prove/build-dir"
SAMPLE_EXE :: BUILD_DIR + "/sample"
PROVE_EXE :: BUILD_DIR + "/prove"

main :: proc() {
	os.make_directory_all(BUILD_DIR)
	exec({"odin", "build", "prove/sample", "-o:speed", "-out:" + SAMPLE_EXE})
	exec({"odin", "build", "prove", "-debug", "-out:" + PROVE_EXE})
	exec({PROVE_EXE, SAMPLE_EXE})
}

exec :: proc(command: []string) {
	state, stdout, stderr, err := os.process_exec(
		os.Process_Desc{working_dir = ".", command = command},
		allocator = context.temp_allocator,
	)
	if err != {} do panic(fmt.tprintf("error executing %v: %s", command, os.error_string(err)))
	fmt.print(string(stdout), string(stderr), sep = "")
	if state.exit_code != 0 do panic(fmt.tprintf("command failed %v", command))
}
