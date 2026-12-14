import assert from "node:assert/strict"
import { spawn, spawnSync } from "node:child_process"
import { once } from "node:events"
import { createHash } from "node:crypto"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import { fileURLToPath } from "node:url"
import { beginControllerPlan, flushExactReceipt, initializeGuardCustody, readCapacityReport, registerControllerReport, sealControllerPlan } from "../lib/process-custody.ts"
import { allocateHostScratch, recordNativeScratch, scratchReclamationState, writeScratchOwner } from "../lib/owned-scratch-host.mjs"

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..")
const temporary = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "burin-custody-test-")))
const runtime = process.env.HARN_BIN ?? path.join(root, "Sources/BurinCore/Resources/bin/harn")
const runner = path.join(root, "scripts/run-parallel-checks.ts")

async function assertNativeBirthTimeoutIsNamed(): Promise<void> {
  const directory = path.join(temporary, "native-birth-timeout")
  const bin = path.join(directory, "bin")
  fs.mkdirSync(bin, {recursive: true, mode: 0o700})
  const identity = path.join(directory, "identity-request.json")
  const prepared = path.join(directory, "payload-prepared")
  const payload = path.join(directory, "payload-ran")
  const guard = path.join(directory, "guard.json")
  const owner = process.env.BURIN_CUSTODY_BIRTH_FIXTURE_MODULE ?? new URL("../lib/process-custody.ts", import.meta.url).href
  fs.writeFileSync(path.join(bin, "python3"), `#!${process.execPath}
const fs = require('node:fs');
const request = JSON.parse(fs.readFileSync(0,'utf8'));
fs.writeFileSync(${JSON.stringify(identity)},JSON.stringify({pid:process.pid,request,helper_args:process.argv.slice(2)}),{flag:'wx'});
process.stdout.write('fixture-private-helper-output');
process.stderr.write('fixture-private-helper-stderr');
setTimeout(()=>{},2000);
`, {mode: 0o700})
  const script = path.join(directory, "control.mjs")
  fs.writeFileSync(script, `
import assert from 'node:assert/strict';
import fs from 'node:fs';
import childProcess from 'node:child_process';
import {once} from 'node:events';
import {syncBuiltinESMExports} from 'node:module';
import {fileURLToPath} from 'node:url';
const originalSpawn=childProcess.spawn;
const guardians=[];
const signals=[];
childProcess.spawn=(...args)=>{
  const child=originalSpawn(...args); guardians.push(child);
  const kill=child.kill.bind(child);
  child.kill=signal=>{signals.push(signal);return kill(signal);};
  child.on('error',()=>{});
  child.stdout?.resume(); child.stderr?.resume(); return child;
};
syncBuiltinESMExports();
const owner=await import(${JSON.stringify(owner)});
owner.initializeGuardCustody(${JSON.stringify(guard)});
let failure;
try {
  owner.startOwnedProcess({runtime:${JSON.stringify(runtime)},cwd:${JSON.stringify(root)},
    argv:[process.execPath,'-e',${JSON.stringify(`require('node:fs').writeFileSync(${JSON.stringify(payload)},'ran')`)},'fixture-private-argv-value'],
    env:{FIXTURE_PRIVATE_VALUE:'fixture-private-env-value'},label:'native-birth-timeout-fixture',identityDeadlineMs:1000,
    prepareArgv:()=>{fs.writeFileSync(${JSON.stringify(prepared)},'prepared');return [process.execPath,'-e','process.exit(0)'];}});
} catch(error) { failure=error; }
assert.equal(guardians.length,1,'actual native guardian spawn was reached');
const guardian=guardians[0];
let timer;
const settled=guardian.exitCode!==null || guardian.signalCode!==null || await Promise.race([
  once(guardian,'close').then(()=>true),new Promise(resolve=>{timer=setTimeout(()=>resolve(false),5000);}),
]);
clearTimeout(timer);
if(!settled) {
  // Test-only direct-child cleanup cannot turn failed production settlement green.
  guardian.kill('SIGKILL'); await once(guardian,'close');
}
assert.equal(settled,true,'guardian must settle after the failed birth');
assert.ok(signals.includes('SIGTERM'),'existing production cleanup signal was sent');
const measured=JSON.parse(fs.readFileSync(${JSON.stringify(identity)},'utf8'));
assert.equal(measured.request.action,'identity');
assert.equal(measured.request.pid,guardian.pid,'helper queried the actual guardian');
assert.deepEqual(measured.helper_args,[fileURLToPath(new URL('./parallel-check-processes.py',${JSON.stringify(owner)}))]);
assert.throws(()=>process.kill(measured.pid,0),error=>error.code==='ESRCH','timed-out helper was reaped');
assert.throws(()=>process.kill(guardian.pid,0),error=>error.code==='ESRCH','guardian was reaped');
assert.equal(fs.existsSync(${JSON.stringify(prepared)}),false,'dispatch preparation never ran');
assert.equal(fs.existsSync(${JSON.stringify(payload)}),false,'payload never ran');
const admissions=fs.readdirSync(${JSON.stringify(`${guard}.admissions`)}).filter(name=>name!=='guard.json');
assert.equal(admissions.length,1,'pending native admission was actually created');
const admission=JSON.parse(fs.readFileSync(${JSON.stringify(`${guard}.admissions/`)}+admissions[0],'utf8'));
assert.equal(fs.existsSync(admission.directory+'/request.json'),false,'no payload request was published');
const observation=owner.readCapacityReport(${JSON.stringify(guard)},true);
assert.equal(observation.state,'required_unknown','unmeasured birth cannot release capacity');
assert.ok(observation.reasons.some(reason=>reason.endsWith(': native_launch_pending')));
console.log(JSON.stringify({message:failure?.message,code:failure?.code,cause_code:failure?.cause?.code,
  birth_observation:failure?.birthObservation,
  guardian_pid:guardian.pid,helper_pid:measured.pid,helper_reached:true,guardian_settled:true,helper_settled:true,
  payload_dispatched:false,guard_state:observation.state}));
assert.ok(failure instanceof Error);
assert.equal(failure.code,'ETIMEDOUT');
assert.match(failure.message,/native guardian birth failed for "native-birth-timeout-fixture": phase=guardian_birth mode=job/);
assert.ok(failure.message.includes('helper=python3:'+measured.helper_args[0]));
assert.ok(failure.message.includes('deadline_ms=1000 guardian_pid='+guardian.pid));
assert.ok(failure.message.includes('cause_code=ETIMEDOUT'));
assert.ok(failure.cause instanceof Error);
assert.equal(failure.cause.code,'ETIMEDOUT');
assert.match(String(failure.cause.stdout),/fixture-private-helper-output/);
assert.match(String(failure.cause.stderr),/fixture-private-helper-stderr/);
assert.doesNotMatch(failure.message,/fixture-private-/);
`)
  const result = spawnSync(process.execPath, ["--experimental-strip-types", "--no-warnings", script], {
    cwd: root, encoding: "utf8", timeout: 10000,
    env: {...process.env, PATH: `${bin}${path.delimiter}${process.env.PATH}`, TMPDIR: directory,
      BURIN_PROCESS_CUSTODY_REPORT: undefined, BURIN_PROCESS_CUSTODY_GUARD: guard},
  })
  assert.ifError(result.error)
  assert.equal(result.status, 0, `${result.stdout}\n${result.stderr}`)
  assert.doesNotMatch(result.stdout + result.stderr, /fixture-private-/)
  const observed = JSON.parse(result.stdout.trim())
  assert.equal(observed.helper_reached, true)
  assert.equal(observed.guardian_settled, true)
  assert.equal(observed.helper_settled, true)
  assert.equal(observed.birth_observation?.schema, "burin.native-birth-observation.v1")
  assert.equal(observed.birth_observation.deadline_ms, 1000)
  assert.ok(observed.birth_observation.elapsed_ms >= 900)
  assert.equal(observed.birth_observation.python, fs.realpathSync(path.join(bin, "python3")))
  assert.ok(Array.isArray(observed.birth_observation.before.unmeasured))
  assert.ok(Array.isArray(observed.birth_observation.after.unmeasured))
  const membership = process.platform === "linux"
    ? fs.readFileSync("/proc/self/cgroup", "utf8").split("\n").find(line => line.startsWith("0::")) : undefined
  const measuredGroup = membership ? path.join("/sys/fs/cgroup", membership.slice(3)) : undefined
  if (measuredGroup && fs.existsSync(path.join(measuredGroup, "cpu.max"))) {
    assert.equal(observed.birth_observation.before.cgroup, fs.realpathSync(measuredGroup), "independent OS controller anchor")
    assert.notEqual(observed.birth_observation.before.cpu_stat, null, "known CPU controller must provide a non-null read")
    assert.ok(observed.birth_observation.before.cpu_stat.nr_throttled >= 0)
    if (observed.birth_observation.after.cpu_stat && observed.birth_observation.after.identity === observed.birth_observation.before.identity) {
      assert.ok(observed.birth_observation.after.cpu_stat.nr_throttled >= observed.birth_observation.before.cpu_stat.nr_throttled)
    }
  }
  console.log(JSON.stringify({native_birth_timeout: observed}))
}

if (process.argv.includes("--birth-timeout-only")) {
  await assertNativeBirthTimeoutIsNamed()
  process.exit(0)
}

function run(name: string, args: string[], report = path.join(temporary, `${name}.json`), guard?: string) {
  const result = spawnSync(process.execPath, ["--experimental-strip-types", "--no-warnings", runner, ...args], {
    cwd: root, encoding: "utf8", timeout: 30_000,
    env: {...process.env, HARN_BIN: runtime, BURIN_PROCESS_CUSTODY_REPORT: report, BURIN_PROCESS_CUSTODY_GUARD: guard},
  })
  assert.ifError(result.error)
  return {result, report, row: JSON.parse(fs.readFileSync(report, "utf8"))}
}

const command = (source: string): string => `${JSON.stringify(process.execPath)} -e ${JSON.stringify(source)}`
type MutableReport = {invocations: {context: Record<string, unknown>}[]}
const normal = run("normal", ["--job", "normal", command("console.log('canonical-payload-reached')")])
assert.equal(normal.result.status, 0, normal.result.stderr)
assert.match(normal.result.stdout, /canonical-payload-reached/)
assert.equal(normal.row.sealed, true)
assert.deepEqual(normal.row.planned, ["normal"])
assert.equal(normal.row.invocations.length, 1)
const normalVerdict = readCapacityReport(normal.report)
const native = normal.row.invocations[0].transport === "native"
assert.equal(normalVerdict.state, native ? "complete" : "routine_unknown")
assert.equal(normalVerdict.pending, native ? 0 : null)

// A slow start under CPU pressure is not a failed check: the identity helper
// takes past the old 1000 ms limit here and the check still runs and passes.
{
  const bin = path.join(temporary, "slow-python")
  fs.mkdirSync(bin, {recursive: true, mode: 0o700})
  const realPython = spawnSync("python3", ["-c", "import sys; print(sys.executable)"], {encoding: "utf8"}).stdout.trim()
  assert.ok(realPython, "the real interpreter was found")
  fs.writeFileSync(path.join(bin, "python3"), `#!/bin/bash\nsleep 1.5\nexec ${JSON.stringify(realPython)} "$@"\n`, {mode: 0o700})
  const report = path.join(temporary, "slow-start.json")
  const started = Date.now()
  const slow = spawnSync(process.execPath, ["--experimental-strip-types", "--no-warnings", runner, "--job", "slow-start", command("console.log('slow-start-payload-reached')")], {
    cwd: root, encoding: "utf8", timeout: 60_000,
    env: {...process.env, PATH: `${bin}${path.delimiter}${process.env.PATH}`, HARN_BIN: runtime, BURIN_PROCESS_CUSTODY_REPORT: report, BURIN_PROCESS_CUSTODY_GUARD: undefined},
  })
  assert.ifError(slow.error)
  assert.equal(slow.status, 0, slow.stderr)
  assert.match(slow.stdout, /slow-start-payload-reached/)
  assert.doesNotMatch(slow.stdout + slow.stderr, /guardian birth failed/)
  assert.ok(Date.now() - started >= 1500, "the slow helper was actually reached")
  // A missed deadline during the launcher probe falls back without failing, so
  // the check passing is not enough: it must keep the same owner as a fast start.
  assert.equal(JSON.parse(fs.readFileSync(report, "utf8")).invocations[0].transport, normal.row.invocations[0].transport)
}

// The canonical host freshness handoff starts two controllers, not two writers
// of one report. Each expected report is registered before its payload starts.
const planFile = path.join(temporary, "controller-plan.json")
initializeGuardCustody(planFile)
let planSha = beginControllerPlan(planFile, ["admission", "launch"])
assert.notEqual(readCapacityReport(planFile, true).state, "complete", "empty unsealed plan refuses")
const firstController = registerControllerReport(planFile, planSha, "admission")
planSha = firstController.sha256
assert.notEqual(readCapacityReport(planFile, true).state, "complete", "registered but missing controller refuses")
const admission = run("admission", ["--job", "admission", command("console.log('admission-reached')")], firstController.report_path, planFile)
assert.equal(admission.result.status, 0, admission.result.stderr)
assert.match(admission.result.stdout, /admission-reached/)
assert.throws(() => registerControllerReport(planFile, planSha, "admission"), /duplicate/)
assert.throws(() => registerControllerReport(planFile, "0".repeat(64), "launch"), /changed/)
const secondController = registerControllerReport(planFile, planSha, "launch")
planSha = secondController.sha256
const launch = run("launch", ["--job", "launch", command("console.log('launch-reached')")], secondController.report_path, planFile)
assert.equal(launch.result.status, 0, launch.result.stderr)
assert.match(launch.result.stdout, /launch-reached/)
assert.notEqual(firstController.report_path, secondController.report_path)
assert.notEqual(readCapacityReport(planFile, true).state, "complete", "two settled controllers do not seal the host plan")
sealControllerPlan(planFile, planSha)
assert.equal(readCapacityReport(planFile, true).state, native ? "complete" : "routine_unknown")
const sealedPlan = fs.readFileSync(planFile, "utf8")
type PlanFixture = {controllers?: {label: string; report_path: string}[]; sealed: boolean}
for (const [name, change] of [
  ["duplicate", (row: PlanFixture) => { row.controllers!.push(row.controllers![0]) }],
  ["foreign", (row: PlanFixture) => { row.controllers![0].report_path = normal.report }],
  ["unsealed", (row: PlanFixture) => { row.sealed = false }],
  ["partial", (row: PlanFixture) => { delete row.controllers }],
] as const) {
  const row = JSON.parse(sealedPlan)
  change(row)
  fs.writeFileSync(planFile, JSON.stringify(row))
  assert.notEqual(readCapacityReport(planFile, true).state, "complete", `${name} controller census refuses`)
}
fs.writeFileSync(planFile, sealedPlan)
const launchBytes = fs.readFileSync(secondController.report_path, "utf8")
fs.unlinkSync(secondController.report_path)
assert.notEqual(readCapacityReport(planFile, true).state, "complete", "lost registered report refuses")
fs.writeFileSync(secondController.report_path, "{partial")
assert.notEqual(readCapacityReport(planFile, true).state, "complete", "partial registered report refuses")
const unsealedController = JSON.parse(launchBytes)
unsealedController.sealed = false
fs.writeFileSync(secondController.report_path, JSON.stringify(unsealedController))
assert.notEqual(readCapacityReport(planFile, true).state, "complete", "unsealed registered report refuses")
const foreignGuardController = JSON.parse(launchBytes)
assert.ok(foreignGuardController.invocations[0].context, "foreign guard control reaches a bound native or diagnostic context")
foreignGuardController.invocations[0].context.guard_report_path = normal.report
fs.writeFileSync(secondController.report_path, JSON.stringify(foreignGuardController))
assert.notEqual(readCapacityReport(planFile, true).state, "complete", "foreign controller guard refuses")
fs.writeFileSync(secondController.report_path, launchBytes)
assert.equal(readCapacityReport(planFile, true).state, native ? "complete" : "routine_unknown")

// A controller refusal must fail even when cleanup publication rejects again.
const refusedController = spawnSync(process.execPath, ["--experimental-strip-types", "--no-warnings", runner,
  "--harn-command", "--stdin-none", process.execPath, "run"], {
  cwd: root, encoding: "utf8", timeout: 5000,
  env: {...process.env, BURIN_PROCESS_CUSTODY_REPORT: normal.report, BURIN_PROCESS_CUSTODY_GUARD: undefined},
})
assert.ifError(refusedController.error)
assert.equal(refusedController.status, 1, refusedController.stderr)
assert.match(refusedController.stderr, /replaced outside its owner/)

// Rename establishes this writer's latest bytes even if namespace flushing
// fails afterward. A changed finalization must recover, not accuse itself of
// replacing the report. The flush error itself must still reach the caller.
const repairReport = path.join(temporary, "namespace-repair.json")
const repairScript = path.join(temporary, "namespace-repair.mjs")
fs.writeFileSync(repairScript, `
import assert from 'node:assert/strict';
import fs from 'node:fs';
import {beginCustodyReport,recordDiagnosticCustody,finalizeCustodyReport,initializeGuardCustody,beginControllerPlan,registerControllerReport,sealControllerPlan,readCapacityReport} from ${JSON.stringify(new URL("../lib/process-custody.ts", import.meta.url).href)};
const report = process.env.BURIN_PROCESS_CUSTODY_REPORT;
const original = fs.fsyncSync;
let injected = false;
fs.fsyncSync = fd => {
  if (!injected && fs.fstatSync(fd).isDirectory() && fs.existsSync(report)) {
    injected = true;
    throw new Error('fixture-post-rename-namespace-flush');
  }
  original(fd);
};
assert.throws(() => beginCustodyReport(['repair']), /fixture-post-rename-namespace-flush/);
assert.equal(injected, true);
assert.equal(JSON.parse(fs.readFileSync(report,'utf8')).sealed, false);
fs.fsyncSync = original;
recordDiagnosticCustody('repair');
await finalizeCustodyReport();
const final = JSON.parse(fs.readFileSync(report,'utf8'));
assert.equal(final.sealed,true);
assert.equal(final.invocations.length,1);
const planFile = report+'.plan';
initializeGuardCustody(planFile);
const oldDigest = beginControllerPlan(planFile,['admission','launch']);
injected = false;
fs.fsyncSync = fd => {
  if (!injected && fs.fstatSync(fd).isDirectory()) {
    injected = true;
    throw new Error('fixture-plan-post-rename-flush');
  }
  original(fd);
};
assert.throws(() => registerControllerReport(planFile,oldDigest,'admission'), /fixture-plan-post-rename-flush/);
fs.fsyncSync = original;
assert.equal(injected,true);
const pendingPlan = JSON.parse(fs.readFileSync(planFile,'utf8'));
assert.equal(pendingPlan.controllers.length,1);
assert.equal(pendingPlan.sealed,false);
assert.throws(() => sealControllerPlan(planFile,oldDigest), /changed outside its owner/);
const observation = readCapacityReport(planFile,true);
assert.notEqual(observation.state,'complete');
assert.ok(observation.reasons.includes('controller_census_unsealed'));
assert.ok(observation.reasons.includes('admission: invocation_census_missing'));
assert.ok(!observation.reasons.includes('strict_admission_inventory_unmeasured'));
console.log('post-rename flush error propagated; changed finalization recovered');
`)
const repaired = spawnSync(process.execPath, ["--experimental-strip-types", "--no-warnings", repairScript], {
  cwd: root, encoding: "utf8", timeout: 5000,
  env: {...process.env, BURIN_PROCESS_CUSTODY_REPORT: repairReport, BURIN_PROCESS_CUSTODY_GUARD: undefined},
})
assert.ifError(repaired.error)
assert.equal(repaired.status, 0, repaired.stderr)
assert.match(repaired.stdout, /changed finalization recovered/)

// Reach both phases through the actual harnw host handoff. The fixture runtime
// requests the real control transition; only the Git transport is local, and
// the runtime deliberately withholds native capability instead of forging it.
const handoffTools = path.join(temporary, "handoff-tools")
fs.mkdirSync(handoffTools)
const fakeRuntime = path.join(handoffTools, "harn")
const handoffLog = path.join(temporary, "handoff-phases.jsonl")
const version = fs.readFileSync(path.join(root, ".harn-version"), "utf8").trim().replace(/^v/, "")
const revision = fs.existsSync(path.join(root, ".harn-revision")) ? fs.readFileSync(path.join(root, ".harn-revision"), "utf8").trim() : null
if (revision) fs.writeFileSync(path.join(handoffTools, ".harn-source-revision"), revision)
fs.writeFileSync(fakeRuntime, String.raw`#!${process.execPath}
const fs = require('node:fs');
const args = process.argv.slice(2);
if (args[0] === '-V') { console.log(${JSON.stringify(`harn ${version}`)}); process.exit(0); }
if (args[0] === 'version') {
  console.log(JSON.stringify({schemaVersion:1,ok:true,data:{name:'harn-cli',version:${JSON.stringify(version)},source_revision:${JSON.stringify(revision)}},error:null,warnings:[]}));
  process.exit(0);
}
if (args.includes(${JSON.stringify(path.join(root, "scripts/lib/process-custody.harn"))})) process.exit(0);
if (!args.includes(${JSON.stringify(path.join(root, "scripts/run-eval.harn"))})) process.exit(91);
if (process.env.BURIN_PROCESS_CUSTODY_REPORT) process.exit(92);
const file = process.env.BURIN_EVAL_HOST_ORIGIN_HANDOFF;
const before = fs.readFileSync(file, 'utf8');
const phase = before === '' ? 'admission' : 'launch';
if (phase === 'admission') fs.writeFileSync(file, JSON.stringify({schema:'burin.eval.origin-main-host-handoff/v1',request:'fetch-origin-main'}));
else if (!JSON.parse(before).commit) process.exit(93);
fs.appendFileSync(${JSON.stringify(handoffLog)}, JSON.stringify({phase})+'\n');
`, {mode: 0o700})
const realGit = fs.realpathSync(spawnSync("which", ["git"], {encoding: "utf8"}).stdout.trim())
fs.writeFileSync(path.join(handoffTools, "git"), `#!${process.execPath}
const {spawnSync} = require('node:child_process');
const args = process.argv.slice(2);
const fetch = args.indexOf('fetch');
let selected = args;
if (fetch >= 0) {
  const destination = args.at(-1).split(':').at(-1);
  if (!destination.startsWith('refs/burin/eval-origin/')) process.exit(94);
  selected = ['-C', ${JSON.stringify(root)}, 'update-ref', destination, 'HEAD'];
}
const result = spawnSync(${JSON.stringify(realGit)}, selected, {stdio:'inherit'});
process.exit(result.status ?? 95);
`, {mode: 0o700})
const handoffReport = path.join(temporary, "host-handoff.json")
initializeGuardCustody(handoffReport)
const hostHandoff = spawnSync(process.env.BURIN_CUSTODY_FIXTURE_HARNW ?? path.join(root, "scripts/harnw"), ["run", path.join(root, "scripts/run-eval.harn"), "--no-sandbox"], {
  cwd: root, encoding: "utf8", timeout: 20000,
  env: {...process.env, PATH: `${handoffTools}${path.delimiter}${process.env.PATH}`,
    BURIN_HARN_BINARY: fakeRuntime, BURIN_HARN_ALLOW_VERSION_ONLY_RUNTIME: "1",
    BURIN_PROCESS_CUSTODY_REPORT: handoffReport, BURIN_PROCESS_CUSTODY_GUARD: handoffReport,
    GH_TOKEN: undefined, GITHUB_TOKEN: undefined},
})
assert.ifError(hostHandoff.error)
assert.equal(hostHandoff.status, 0, hostHandoff.stderr)
assert.deepEqual(fs.readFileSync(handoffLog, "utf8").trim().split("\n").map(line => JSON.parse(line).phase), ["admission", "launch"])
const actualPlan = JSON.parse(fs.readFileSync(handoffReport, "utf8"))
assert.equal(actualPlan.sealed, true)
assert.deepEqual(actualPlan.planned, ["admission", "launch"])
assert.equal(new Set(actualPlan.controllers.map((row: {report_path: string}) => row.report_path)).size, 2)
assert.deepEqual(actualPlan.not_started, [])
assert.ok(readCapacityReport(handoffReport, true).reasons.every(reason => reason.includes("capability") || reason.includes("diagnostic_transport")),
  "fixture transport remains explicitly diagnostic, without a native custody claim")

const failed = run("failed", ["--job", "failed", command("process.exit(7)")])
assert.equal(failed.result.status, 1, failed.result.stderr)
assert.match(failed.result.stderr, /failed/)
assert.equal(readCapacityReport(failed.report).state, native ? "complete" : "routine_unknown",
  "quality failure and native cleanup authority are independent")

for (const [name, change] of [
  ["missing", (row: MutableReport) => { row.invocations = [] }],
  ["partial", (row: MutableReport) => { row.invocations[0].context = {directory: temporary} }],
  ["wrong-source", (row: MutableReport) => { row.invocations[0].context.source_sha256 = "0".repeat(64) }],
] as const) {
  const row = structuredClone(normal.row)
  change(row)
  const file = path.join(temporary, `${name}.json`)
  fs.writeFileSync(file, JSON.stringify(row))
  const refusal = readCapacityReport(file)
  assert.notEqual(refusal.state, "complete", name)
  assert.equal(refusal.pending, null, name)
  assert.ok(refusal.reasons.length > 0, name)
}

const scratch = run("scratch", ["--harn-command", "--stdin-none", runtime, "run", "--environment-policy", "granted",
  path.join(root, "scripts/tests/fixtures/process-custody-launch.harn")])
assert.equal(scratch.result.status, 0, scratch.result.stderr)
const reached = JSON.parse(scratch.result.stdout.trim())
assert.equal(reached.payload_reached, true)
assert.equal(reached.native, native)
assert.equal(fs.existsSync(reached.scratch_root), false, "ordinary unsupported work must not freeze scratch")
assert.equal(readCapacityReport(scratch.report).state, native ? "complete" : "routine_unknown")

// Even a positively reaped direct child and empty group cannot clear an
// allocation that was admitted to the native path but has no complete receipt.
const allocation = allocateHostScratch([root])
const ended = spawn(process.execPath, ["-e", "process.exit(0)"], {detached: true})
await once(ended, "close")
assert.equal(ended.exitCode, 0)
assert.ok(ended.pid)
writeScratchOwner(allocation.directory, ended.pid, ended.pid)
recordNativeScratch(allocation.directory)
const retained = scratchReclamationState(allocation.directory)
assert.equal(retained.state, "unmeasured")
assert.equal(retained.reason, "native-custody-unknown")
assert.equal(fs.existsSync(allocation.directory), true)

const guardedReport = path.join(temporary, "guarded-report.json")
initializeGuardCustody(guardedReport)
const admissionPath = path.join(`${guardedReport}.admissions`, "native-fixture.json")
const strictContext = {...normal.row.invocations[0].context, guard_report_path: guardedReport, admission_path: admissionPath}
fs.writeFileSync(admissionPath, JSON.stringify({schema: "burin.native-admission.v1", phase: "bound", context: strictContext}))
assert.equal(readCapacityReport(guardedReport, true).state, "required_unknown", "lost census must retain strict admission")
assert.ok(!readCapacityReport(guardedReport, true).reasons.includes("strict_admission_inventory_unmeasured"), "the independent admission inventory was actually read")
fs.writeFileSync(guardedReport, "{partial")
assert.equal(readCapacityReport(guardedReport, true).state, "required_unknown", "partial census must retain strict admission")

const immutable = path.join(temporary, "immutable.json")
const bytes = JSON.stringify({context: normal.row.invocations[0].context})
const digest = createHash("sha256").update(bytes).digest("hex")
fs.writeFileSync(immutable, bytes)
const inode = fs.statSync(immutable).ino
flushExactReceipt(immutable, digest)
assert.equal(fs.statSync(immutable).ino, inode, "reflush does not replace the immutable receipt")
fs.writeFileSync(immutable, "{divergent")
assert.throws(() => flushExactReceipt(immutable, digest))
fs.writeFileSync(immutable, bytes)
const link = path.join(temporary, "linked.json")
fs.linkSync(immutable, link)
assert.throws(() => flushExactReceipt(immutable, digest), "hardlinked receipt must refuse")
const symlink = path.join(temporary, "symlink.json")
fs.symlinkSync(immutable, symlink)
assert.throws(() => flushExactReceipt(symlink, digest), "symlink receipt must refuse")
await assertNativeBirthTimeoutIsNamed()
console.log(JSON.stringify({canonical_jobs: 3, native, missing_partial_wrong_source_refused: 3,
  controller_reports: 2, controller_census_refusals: ["empty", "missing", "duplicate", "stale-owner", "foreign", "unsealed", "partial", "lost-report", "partial-report", "unsealed-report", "foreign-guard"],
  real_host_handoff_phases: ["admission", "launch"], controller_refusal_exit_code: refusedController.status,
  post_rename_namespace_flush_recovered: true, plan_failed_flush_stale_digest_refused: true,
  native_unknown_retained: true, ordinary_scratch_settled: true, artifacts: temporary,
  lost_strict_census_refused: true, exact_reflush_and_divergent_link_refusals: true,
  retained_negative_fixture: allocation.directory}))
