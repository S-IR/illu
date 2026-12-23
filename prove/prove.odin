package prove

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import zydis "zydis-odin"

Verdict :: enum {
	Unknown,
	Proven,
	Fail,
}
Report :: struct {
	name:     string,
	entry:    u64,
	verdict:  Verdict,
	message:  string,
	took:     time.Duration,
	finished: sync.Sema,
	target:         string,
	stackIsPrivate: bool,
	theorem:        Maybe(Theorem),
	notReusable:    string,
	reused:         []string,
	progress:       Progress,
	waitsFor:       ^Report,
}
Progress :: enum {
	Waiting,
	Running,
	Done,
}
Run :: struct {
	decoder: zydis.ZydisDecoder,
	shipped: Image,
	harness: Image,
	reports: [dynamic]Report,
	lock:     sync.Mutex,
	someDone: sync.Cond,
}

main :: proc() {
	if len(os.args) != 3 do panic("usage: prove <shipped executable> <harness executable>")
	start := time.tick_now()
	run: Run
	initStatus := zydis.ZydisDecoderInit(&run.decoder, .LONG_64, ._64)
	if initStatus & ZYAN_STATUS_ERROR_BIT != 0 do panic(fmt.tprintf("ZydisDecoderInit: %x", initStatus))
	run.shipped = image_load(os.args[1], SHIPPED_BASE)
	run.harness = image_load(os.args[2], HARNESS_BASE)
	for fn in run.harness.fns {
		if !strings.has_prefix(fn.name, "prove_") || strings.contains(fn.name, ".") do continue
		target, stackIsPrivate := harness_target(&run.decoder, &run.harness, fn.code, fn.addr)
		append(&run.reports, Report{name = fn.name, entry = fn.addr, target = target, stackIsPrivate = stackIsPrivate})
	}

	threads := make([]^thread.Thread, min(len(run.reports), os.get_processor_core_count()))
	for &t in threads do t = thread.create_and_start_with_poly_data(&run, run_harnesses)

	allProven := len(run.reports) > 0
	for &report in run.reports {
		sync.sema_wait(&report.finished)
		fmt.printfln("%-8v%-32s%8.2f ms", report.verdict, report.name, time.duration_milliseconds(report.took))
		if report.verdict != .Proven do fmt.printfln("    %s", report.message)
		for name in report.reused do fmt.printfln("    relies on %s", name)
		if report.notReusable != "" do fmt.printfln("    not reusable: %s", report.notReusable)
		if report.verdict != .Proven do allProven = false
	}
	fmt.printfln("total %.2f ms", time.duration_milliseconds(time.tick_since(start)))
	if !allProven do os.exit(1)
}
run_harnesses :: proc(run: ^Run) {
	for &report in run.reports {
		sync.lock(&run.lock)
		isMine := report.progress == .Waiting
		if isMine do report.progress = .Running
		sync.unlock(&run.lock)
		if isMine do report_fill(run, &report)
	}
}
report_fill :: proc(run: ^Run, report: ^Report) {
	start := time.tick_now()
	report_prove(run, report)
	report.took = time.tick_since(start)
	sync.lock(&run.lock)
	report.progress = .Done
	sync.cond_broadcast(&run.someDone)
	sync.unlock(&run.lock)
	sync.sema_post(&report.finished)
}

Attempt :: struct {
	isReusing, isCareful: bool,
}
report_prove :: proc(run: ^Run, report: ^Report) {
	whyNotReusable: string
	for attempt in ([]Attempt{{true, true}, {true, false}, {false, false}}) {
		p := prover_make(run, report, attempt.isReusing, attempt.isCareful)
		verdict, message := prove(&p)
		report.verdict = verdict
		if verdict != .Unknown || !attempt.isCareful && attempt.isReusing do report.message = message
		if report.verdict == .Fail do return
		if report.verdict == .Unknown {
			if attempt.isCareful do whyNotReusable = p.target.blockedBecause if p.target.blockedBecause != "" else message
			if !attempt.isCareful && len(p.reused) == 0 && len(p.loopHeads) == 0 do return
			continue
		}
		report.reused, _ = slice.map_keys(p.reused)
		if !attempt.isCareful {
			report.notReusable = whyNotReusable
			return
		}
		if theorem, ok := theorem_make(&p); ok {
			report.theorem = theorem
		} else {
			report.notReusable = p.target.blockedBecause
		}
		return
	}
}
prove :: proc(p: ^Prover) -> (verdict: Verdict, message: string) {
	outcome := prove_in_mode(p, .Proving)
	if outcome == .Unknown && len(p.loopHeads) > 0 && !p.isReusing {
		message = p.message
		p.solver.work = 0
		for limit in UNROLL_LIMITS {
			p.tripLimit = limit
			p.wasCutShort = false
			outcome = prove_in_mode(p, .Unrolling)
			if outcome != .Safe || !p.wasCutShort do break
		}
		if outcome == .Unknown || p.wasCutShort && outcome == .Safe do return .Unknown, message
	}
	switch outcome {
	case .Fails:
		return .Fail, p.message
	case .Unknown:
		return .Unknown, p.message
	case .Safe:
		if !p.ranShipped do return .Unknown, "never calls the shipped executable"
		return .Proven, ""
	case .Restart:
	}
	unreachable()
}
prove_in_mode :: proc(p: ^Prover, mode: Mode) -> (outcome: Outcome) {
	p.mode = mode
	outcome = .Restart
	for outcome == .Restart {
		p.steps = 0
		outcome, _ = explore(p, state_make(&p.table, &p.memory, p.entry, p.inputs), NO_LOOP)
	}
	return outcome
}
