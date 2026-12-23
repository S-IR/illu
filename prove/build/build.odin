package build

import "core:fmt"
import "core:os"

BUILD_DIR :: "prove/build-dir"
SAMPLE_EXE :: BUILD_DIR + "/sample"
PROOFS_EXE :: BUILD_DIR + "/sample-proofs"
PROVE_EXE :: BUILD_DIR + "/prove"

main :: proc() {
	os.make_directory_all(BUILD_DIR)
	builds := [?]os.Process {
		start({"odin", "build", "prove/sample", "-o:speed", "-out:" + SAMPLE_EXE}),
		start({"odin", "build", "prove/sample-proofs", "-o:speed", "-use-separate-modules", "-out:" + PROOFS_EXE}),
		start({"odin", "build", "prove", "-o:speed", "-out:" + PROVE_EXE}),
	}
	for build in builds do if code := wait(build); code != 0 do os.exit(code)
	os.exit(wait(start({PROVE_EXE, SAMPLE_EXE, PROOFS_EXE})))
}

start :: proc(command: []string) -> os.Process {
	process, err := os.process_start({command = command, stdout = os.stdout, stderr = os.stderr})
	if err != nil do panic(fmt.tprintf("error starting %v: %s", command, os.error_string(err)))
	return process
}
wait :: proc(process: os.Process) -> int {
	state, err := os.process_wait(process)
	if err != nil do panic(fmt.tprintf("error waiting: %s", os.error_string(err)))
	return state.exit_code
}
