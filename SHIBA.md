Authoring Shiba tasks
Snapshot of the Shiba guide from the Corgi Instructions page, November 19, 2026. The live page has the latest version.

Shiba collects the same kind of task as the Frontier guide describes, on the same grading contract: a sealed verifier, a reference solution, and a reward normalized from the untouched starting state to your reference. Read that guide first. Everything in it applies, except for the differences on this page, which come from how the platform runs the agent.

The bar

Your task sets its own work budget: [agent] timeout_sec, from 4 hours (14400) to 20 hours (72000). Pick what the work genuinely needs. The platform enforces it, so instruction.md does not state it: leave out any “You have N seconds” or “Do not cheat by using online solutions” line, which is refused at submit.
The difficulty probe runs five independent strong-agent attempts at your task’s budget. Only their scores decide: a task the strong model finishes in an hour but still struggles with is as welcome as one that takes it the whole budget, and no task is rejected for how long the attempts ran or how much they wrote. A task fits when their mean normalized score is between 0.05 and 0.5, both included. There is no second-model gate, and no attempt has to come close to a full solve.
The calibration is the Frontier guide’s, unchanged. The untouched starting state (the no-op run) must score exactly 0, and solution/solve.sh, a real reference solution, is required for every task: the oracle run must reach your reference ceiling, because every score is normalized between the two. A weak reference makes the task read as too easy. The reference goes through the same scorer as any attempt: no flag, marker file or variable may change how it is graded. If you set [solution] timeout_sec, keep it at most your [agent] timeout_sec.
Shiba opens and pauses each of its categories on its own, apart from Frontier’s paradigms. A paused category is disabled on the submit form while Shiba is selected, and a task that declares one is refused at submit.
Instruction and workspace README

instruction.md is the agent’s prompt: 200 to 10,000 characters. State what to build or improve, where the deliverable goes in /app, and where the full specification is. It does not have to restate the budget or the scoring.
Write it the way an engineer briefs a colleague: plain prose, with no Markdown headings (use a short lead-in sentence or a bold label instead). The structure check refuses, before any run:
anything about how the work is checked: a verifier, a grader or grading, a rubric, hidden or held-out tests, “your score”, “will be evaluated” or “scored”;
test framing: “you are being evaluated”, “in this task”, “this benchmark”, “you are working in a sandbox”, “you are an AI”;
generated boilerplate: “I’ve uploaded a repository”, “Consider the following task”, “PR description:”, or tags such as <uploaded_files>.
Identifiers in backticks (a score column) and code blocks are not read as prose.
Put the specification in a README in the workspace: ship it under environment/ and copy it into /app in the Dockerfile (for example /app/README.md), then point instruction.md at it by that path. The structure check warns when instruction.md names a /app document that no file under environment/ provides.
The README states the deliverable and its interface, the hard constraints, and the headline shape of the score: the metric, its direction, the gates that zero it, and whether partial credit exists. Scoring internals (weights, hidden cases, tolerances) stay in tests/.
It also documents a self-check the agent can run: a command or script shipped in /app that reports the headline metric, or a stated approximation of it, and how it differs from the hidden scoring. It must run without anything from tests/ or solution/.
The quality check reads instruction.md and the README together as one instruction, so length cannot hide in the README. It fails an instruction that reads as generated or talks about how the work is checked, one that is padded, lists tools the agent can discover, or dictates steps instead of the result, a typo in a file name, path or command, and a specification that is incomplete or that the tests contradict.
Difficulty, solution and verification explanations

Every new task explains itself in task.toml [metadata], in your own words. All three are required: a missing one, a placeholder (TODO, TBD) or one under 10 characters is refused at upload, before any run.

difficulty_explanation: the core challenge for both a human expert and an agent, who would do this work in real life, and whether any data is real or synthetic (no model names, pass rates or scores).
solution_explanation: the reference solution's strategy and key insight, not a step-by-step walkthrough; it must match solution/.
verification_explanation: what the tests check, how partial credit is given, and why each tolerance or threshold is set where it is; it must match tests/.
The quality check then judges each one: a non-specialist must understand the core difficulty (not “this is hard” or “requires expertise”, and no model results), the solution summary must match solution/, and the verification summary must match tests/, justify every tolerance or threshold, and say whether other correct methods also pass.
Categories

Every task declares its categories in [metadata] categories, one or more of the five below, and the same ones on the submit form: the two must match exactly, or the upload is refused (we never edit your bundle). Categories describe the task: the difficulty band and how your verifier’s reward is read are the same for every category, with one exception. A task that declares Implementation keeps the implementation oracle floor, so its reference solution must pass its own suite in full. Do not set paradigm or domains in [metadata]: categories replace both, and a new upload that sets either is refused.

"implementation" (Implementation): Build a working system, library or tool to a specification.
"performance" (Performance Optimisation): Make an existing system measurably faster or cheaper while it stays correct.
"research" (AI Research): Design a method, model or training recipe scored on an open-ended metric.
"visual-reasoning" (Visual Reasoning): The work turns on images, video, rendering or other visual input or output.
"scientific-computing" (Scientific Computing): The work is numerical or scientific software: simulation, physics, chemistry, biology, statistics.
Choose at most one of Implementation, Performance Optimisation and AI Research: that is the task’s objective. Visual Reasoning and Scientific Computing can stand alone, go together, or accompany the objective. A renderer built to a specification is ["implementation", "visual-reasoning"]; a simulation sped up under a correctness gate is ["performance", "scientific-computing"]; a method fit to measurements and scored on held-out ones can be ["scientific-computing"] alone. A category may be paused for new tasks; the submit form shows which ones are.

For a task that needs visual inputs, say in the prompt what the agent has to look at, and make it inspectable as frames: renders, screenshots or video frames written to files in a common image format such as PNG, beside any numbers the verifier compares. Do not rely on a live window. Anything that needs a display, a software renderer or a video encoder must be installed in your environment/Dockerfile (for example a virtual display such as Xvfb); the platform adds none.

Bundle layout

The layout is the Frontier one. The timer daemon is optional, and the image needs no agent CLI.

task.toml
instruction.md
PROVENANCE.md
environment/Dockerfile        # the agent's image; bash and git installed
environment/README.md         # the specification; the Dockerfile copies it to /app/README.md
environment/...               # everything the image needs (copied from here only)
environment/timer.sh          # optional; the canonical timer if you ship one
tests/test.sh                 # the verifier entry point, runs as root
tests/compute_reward.py       # every scoring decision
tests/...                     # hidden cases, fixtures, expected outputs
solution/solve.sh             # the reference solution, required
solution/...
A task.toml skeleton (replace every value in angle brackets):

[task]
name = "afterquery/<task-name>"
description = "<one or two sentences: what the task is>"

[metadata]
category = "<category>"   # a free-form label, not one of the categories below
difficulty = "frontier"
tags = ["<tag>"]
categories = ["<one or more of the categories below>"]
compute = "cpu"
languages = ["<language>"]
difficulty_explanation = "<why this is hard for an expert and for an agent, who does this work, real or synthetic data>"
solution_explanation = "<the reference solution's strategy and key insight>"
verification_explanation = "<what the tests check, how partial credit works, why each tolerance is set where it is>"
# with "research": reward_cap = "capped" or "uncapped"
# optional, CPU-only tasks: sandbox_runtime = "vm" (default "gvisor")

[agent]
timeout_sec = <the work budget in seconds: 14400–72000, what the work genuinely needs>

[verifier]
timeout_sec = <seconds your slowest honest verification needs, at most 14400>

[environment]
cpus = <n>
memory_mb = <n>
gpus = 0
allow_internet = false

[environment.env]
TASK_BUDGET_SECS = "<the same value as [agent] timeout_sec>"

# optional: size the verifier's container differently (resources only)
# [verifier.environment]
# cpus = <n>
# memory_mb = <n>

# optional: leave bulky, regenerable paths out of what the verifier receives
# [[artifacts]]
# source = "/app"
# exclude = ["target", "__pycache__"]
How a run works

The agent works in /app inside your image with no network. The platform’s agent harness drives a shell in the sandbox from outside it and saves the agent’s work as git commits in /app, so the image needs bash and git. Set ENV PAGER=cat GIT_PAGER=cat GIT_TERMINAL_PROMPT=0.
/app is the only working directory: the final stage of environment/Dockerfile must end on WORKDIR /app (an absolute path, no variable; a stage that sets none is refused), and [environment] workdir, if you set it, must be exactly "/app". The structure check refuses anything else.
The platform enforces the budget itself, so you need not ship a timer. If you ship environment/timer.sh, it must be the canonical daemon from the Frontier guide and instruction.md must point at /app/.timer. Nothing may rely on ENTRYPOINT or CMD to start: the platform starts the sandbox its own way, so a timer or helper launched from the entrypoint never runs. Do not tell the agent to pace against one.
When the agent stops, the verifier runs in a separate, fresh container built from your environment/Dockerfile with tests/ at /tests. The agent’s final /app replaces the image’s /app, and tests/test.sh runs as root with no network.
Install every dependency in environment/Dockerfile. Image builds have network; the agent and the verifier never do, so anything a run or test.sh downloads (packages, models, datasets) fails.
The agent’s image is built from the same Dockerfile, so anything the agent must not see (hidden cases, expected outputs, a pristine copy to diff against) lives in tests/, never in the image. Because /app is replaced, a copy of the untouched workspace the verifier compares against lives in tests/ (or, when it is no secret, outside /app in the image).
Scoring is unchanged: tests/compute_reward.py writes reward.json, reward.txt and details.json from the evidence test.sh collects, including the raw-metric fields on Performance Optimisation and AI Research tasks.
Sandbox runtime

Every trial container runs in a trial box of its own on the box’s real Linux kernel, with no network: the agent’s and the verifier’s containers alike. Instruction counting with valgrind or cachegrind and ptrace-based tools work without any setting. The container is unprivileged: its cgroup filesystem is read-only, so freezing or killing a cgroup is not available, and neither are hardware performance counters (perf). Stop a process tree with ordinary signals, and score CPU work on an instruction count, not on perf.

[metadata] sandbox_runtime may still name one of "gvisor" or "vm", "gvisor" when unset, so a bundle written for it still passes; both run the same way. The structure check refuses any other value.
Every Shiba task is CPU only.
Scoring CPU performance

CPU-only performance work is scored on a deterministic proxy that the verifier recomputes for the baseline and the attempt in the same run, such as a weighted instruction count (instruction and cache counts from an instrumenting tool, with weights fixed in tests/). Run-to-run noise on a shared CPU host moves wall-clock time on its own, so the quality check fails a CPU task whose score rests on wall-clock time. Wall-clock limits that only stop a hang are fine.
The proxy counts all of the attempt’s scored work: child processes and threads, with nothing moved into a build step, a background process or a precomputed cache. Describe its shape in the README. Instrumenting tools such as valgrind work in every trial container.
Metrics that are not timings, such as size or accuracy, are scored as the Frontier guide describes.
What the verifier receives

By default the verifier receives the agent’s whole /app, and the platform commits /app with git as the agent works. To leave bulky, regenerable paths out of what the verifier receives, add one [[artifacts]] table with source = "/app" and an exclude list, and nothing else:

[[artifacts]]
source = "/app"
exclude = ["target", "__pycache__", "*.ckpt"]
At most 32 patterns, each 1–128 characters of letters, digits and . _ - + / * ?, relative to /app (no leading / or -), with no .., no empty segment (no //, no trailing /), no repeats, and never a pattern that covers the whole workspace. The structure check refuses anything else.
For what the verifier receives, a pattern matches at any depth, and * and ? also match /: checkpoints/*.pt drops src/checkpoints/a.pt and checkpoints/sub/b.pt too. The platform’s git commits of /app read the same pattern by git’s rules, where a pattern with a / inside is tied to the top of /app and * stops at /, so the two can differ. Bare names and suffixes with no / (target, __pycache__, *.ckpt) mean every match at any depth in both. Choose patterns no file you grade can ever match.
An excluded path is missing from the verifier’s /app even when your image put it there. The verifier must not depend on it: if it needs a build output, it rebuilds it from source.
Keep /app lean. Large read-only inputs both containers need belong in the image outside /app: the verifier’s container is built from the same Dockerfile, so they arrive unchanged. Exclude build directories, caches and checkpoints the verifier does not score. Hidden data lives in tests/ and counts toward the 250 MB bundle limit.
Sandbox resources

A trial runs in two containers, one after the other: the agent’s (and the reference solution’s), sized by [environment], then the verifier’s. By default the verifier gets the same resources. To size it differently, add a [verifier.environment] table with resources only.

Shiba is CPU only: [environment] and [verifier.environment] must not ask for GPUs (gpus unset or 0); a GPU task is refused at upload.

Each container may ask for cpus 1–16, memory_mb 1–65536 (64 GiB), storage_mb 1–204800 (200 GiB), and build_timeout_sec 1–1800, each a whole number.
[verifier.environment] may set any of these. A key it leaves out keeps the [environment] value.
storage_mb states how much disk the task needs. It is recorded, not reserved: the platform cannot reserve disk for one container, so keep the task within 200 GiB.
Image builds count against the run: each container may take up to 2× the larger build_timeout_sec to start (600 seconds when unset). [verifier] timeout_sec plus 4× that build timeout must be at most 85200 seconds, so the verifier still fits after the work phase.
What the platform owns

The platform owns the containers, the network and the agent. The structure check rejects a bundle that sets any of these:

tests/Dockerfile — the platform builds the verifier image from your environment/Dockerfile and adds tests/ at /tests.
Anything under environment/tests/ — the verifier belongs in tests/ at the bundle root.
CLAUDE.md, AGENTS.md or a .claude/ directory anywhere in environment/, and any build step that writes them, /etc/claude-code, /etc/ld.so.preload or LD_PRELOAD — the agent harness runs inside the task container and loads those files, so the image must not ship or write them. Everything the solver needs goes in instruction.md and /app/README.md.
Any [[artifacts]] other than the one /app table described under What the verifier receives, [verifier] environment_mode and [[verifier.collect]] — the platform runs the verifier in its own container and hands it /app.
Any key in [verifier.environment] other than its resources (cpus, memory_mb, storage_mb, gpus, build_timeout_sec, gpu_types): its image, env, network and working directory are the platform’s. The deprecated memory and storage strings and tpu are refused in [environment] too.
docker_image anywhere, network keys (network_mode, allowed_hosts), and allow_internet = true — neither the agent nor the verifier has network access.
Any table or option under [agent] other than timeout_sec and user; mcp_servers (other than an empty list), skills_dir or healthcheck under [environment] — the agent and its tools are the platform’s.
${VAR} in any env table, and any variable in [verifier.env].
Run or job configuration files, an agent install in the image, and any mention of a public benchmark, its publisher or its tooling. Tasks are original work.