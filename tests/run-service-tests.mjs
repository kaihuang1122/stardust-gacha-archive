// Runs every PowerShell regression test and the service smoke test side by side.
import { execFile } from "node:child_process";
import { existsSync } from "node:fs";
import { readdir } from "node:fs/promises";
import { fileURLToPath } from "node:url";

const tests = fileURLToPath(new URL(".", import.meta.url));
const run = (command, args) => new Promise((resolve) => {
  execFile(command, args, { windowsHide: true, timeout: 180_000 }, (error, stdout, stderr) => {
    resolve({ ok: !error, output: `${stdout}${error ? stderr : ""}`.trim() });
  });
});

const desktopBuilt = existsSync(new URL("../desktop/bin", import.meta.url));
const jobs = (await readdir(tests))
  .filter((name) => name.endsWith("-regression.ps1"))
  .filter((name) => {
    if (name !== "desktop-host-regression.ps1" || desktopBuilt) return true;
    console.log("SKIP desktop-host-regression.ps1 (run desktop\\build.ps1 first)");
    return false;
  })
  .map((name) => [name, run("powershell.exe", [
    "-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", tests + name,
  ])]);
jobs.push(["service-smoke.mjs", run(process.execPath, [`${tests}service-smoke.mjs`])]);

for (const [name, job] of jobs) {
  const { ok, output } = await job;
  console.log(`${ok ? "PASS" : "FAIL"} ${name}\n  ${output.replaceAll("\n", "\n  ")}`);
  if (!ok) process.exitCode = 1;
}
