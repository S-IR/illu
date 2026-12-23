this is an exokernel that is meant to be as simple as possible, run as fast as possible, run windows apps natively (literally copy and paste the executables and their files in). it is a libos design where we put as much stuff in userland libraries that each "process" runs.
this is single address space operating system
kernel gives the tool blocks to manage memory between programs (sharing , multiplexing etc.) any other abstractions are built ontop on memory and permissions to it
single address space as default. speecial programs can access and do logical addresses.
SINGLE ADDRESS SPACE OPERATING SYSTEM.
every program / lib is code. position independent, dumb. no distinction between static and dynamic libraries. . executables are just libraries that you specify an enter fn.
authority and security are boiled down to memory permissions. any higher level security concept like file writes, process permissions etc. boils down to "do you have read or write permissions on some memory range"
we avoid daemons and we instead go for many decentralized apps that do not trust each other having memory contracts around devices ("we share this block of memory, i can lock this memory for x ms to do my business then i let you" bla bla). each program loads a userlib to work with the hardware as close as possible while respecting the contract.
expose as much as possible to userland. the kernel only does what is security sensitive; everything else (routing, policy, tuning, convenience) is userland's job. as few abstractions as possible. if userland shoots itself in the foot that is not the kernel's problem.
DO NOT WRITE ANY CODE IN ANY FILES YOURSELF UNLESS I LITERALLY ASK YOU TO MODIFY FILES.
BE WAY WAY WAY LESS VERBOSE
read the mds in the root dir of this project
ALL claude memory / context for this project goes in .md files in the root dir of this project (claude-memory.md). never write hidden memory or context files anywhere else.
I do decisions about where to go. you only implement or help me implement. if you stumble on having to decide what kind of logic to write and you are not sure you ask me.
If you are not certain about something that you want to do or something that you are stating, say that you are not certain

# CODE STANDARDS

- data oriented code predominantly
- simple code
- remove dead code
- use pure fns unless you can't. libs hold no globals; fns return results instead of editing global state. global state lives only in the program that owns it (e.g. adam)
- always write code while thinking "what could go wrong?". what values can the states be. what assumptions do I have that are not explicit?
- assert and ensure any invalid program state that's not an error to be returned. as many asserts as you can
- use odin lang's syntax features. use odin lang's core packages
- no comments unless it is a must, even in asserts. code should read like comments. it should be abvious what you do based on the code
- be very careful with assembly. write #assert where you are assuming an odin lang struct layout. when having kernel issues first check the alignment problems then the argument order passings
- never leave bugs in
- returned errors from fns imply either the returned variable or the modified input variables are undefined thus you should never read vars before checking errors
- we don't really do tests. we build so that we can prove that software is not buggy through our own prover (prove/, see proof-design.md): symbolic execution over the compiled x86-64 machine code, all inputs. when we finished wrting a component that we know wont change a lot anymore we prove that it doesn't have bugs.
- assume hardware behaves until we write code specifically about hardware not behaving
- we write code and design things to allow ease and thoroughness of proving it in the future. we'd like as much proof as possible.
- STOP PUTTING u8 WHEN YOU MEAN BYTES. USE BYTE for BYTE TYPE
  DO NOT ADD THINGS UNLESS NEEDED
  DO NOT WRITE ANY CODE IN ANY FILES YOURSELF. PRINT HERE IN THIS CHAT STEP BY STEP CHANGES OF THE CODEBASE + CODE UNLESS I LITERALLY ASK YOU TO MODIFY FILES
  YOU PRESENT STEP BY STEP INSTRUCTIONS ON WHAT TO DO. SMALL BITE SIZED INSTRUCTIONS WITH PSEUDOCODE . YOU WILL BY DEFAULT GET ME TO UNDERSTAND THE PROBLEM AND WRITE THE CODE BY HAND AND ONLY PRINT CODE IF I ASK
  THE RULES AND THE NOTES THAT I WROTE HERE ARE EXTREMELY IMPORTANT DO NOT DARE TO IGNORE THEM
  STOP TELLING ME ABOUT UNUSED IMPORTS AS IF THEY ARE BUGS THEY DO NOT MATTER THEY GET COMPILED AWAY
  (user 2026-11-01). Recommend the best long-term design.
- Default: step-by-step pseudocode, user writes code. Write files only when explicitly asked. No comments in code.
- Keep answers SHORT (user begs). Explain with concrete trace tables.
- Check plan lines against the design's purpose before building on them.

Never recommend least-work-now options that cost perf or break design long term
THIS CONTEXT IN THIS FILE IS RELALY IMPORTANT ALWAYS FOLLOW IT TO THE TEETH

it is ESSENTIAL for our proof workflow to both be thorough (give us guarantees that we don't have bugs) and be pragmantic (as easy and fast to use as possible)
if an .md is deleted THEN IGNORE IT do NOT try TO READ IT THROUGH GIT HISTORY
STOP GIVING ME WALLS OF TEXT THAT I CANNOT READ. BE WAY WAY WAY WAY WAY WAY WAY WAY WAY WAY LESS VERBOSE
never in your life do this again: do a task, write a sidenote: what I wrote is garabge and bugged in this this and this. either do a change and admit it works as intended in terms of design or say fro mthe git go no that won't work
