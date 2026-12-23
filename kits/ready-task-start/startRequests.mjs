import { mkdirSync } from "node:fs";
import { readdir, readFile, rename, rm, stat, writeFile } from "node:fs/promises";
import { join } from "node:path";

const requestName = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}\.request\.json$/;
const resultName = /^[a-f0-9-]{36}\.result\.json(?:\.tmp)?$/;

export function prepareStartRequests(directory) {
  const inbox = join(directory, "start-requests");
  mkdirSync(inbox, { mode: 0o700, recursive: true });
  return inbox;
}

export async function runStartRequests({ directory, socket, log, start }) {
  const attempted = new Set();
  try {
    const dir = prepareStartRequests(directory);
    const names = await readdir(dir, { withFileTypes: true });
    const finished = new Set(names.filter((entry) => entry.isFile() && entry.name.endsWith(".result.json")).map((entry) => entry.name));
    for (const entry of names) {
      if (!entry.isFile()) continue;
      const path = join(dir, entry.name);
      try {
        if (resultName.test(entry.name) && Date.now() - (await stat(path)).mtimeMs > 5 * 60_000) await rm(path, { force: true });
        if (!requestName.test(entry.name)) continue;
        const resultFile = entry.name.replace(/\.request\.json$/, ".result.json");
        if (finished.has(resultFile)) {
          await rm(path, { force: true });
          continue;
        }
        const request = JSON.parse(await readFile(path, "utf8"));
        if (!Number.isSafeInteger(request?.expiresAt) || request.expiresAt <= Date.now()) {
          await rm(path, { force: true });
          continue;
        }
        const valid = request.socket === socket && typeof request.card === "string" && /^CF-[0-9]+$/.test(request.card) && Number.isSafeInteger(request.cardActivity);
        let result = "projectUnavailable";
        if (valid) {
          attempted.add(request.card);
          result = await start(request);
        }
        const response = join(dir, resultFile);
        await writeFile(response + ".tmp", JSON.stringify(result), { mode: 0o600 });
        await rename(response + ".tmp", response);
        await rm(path, { force: true });
      } catch (error) {
        if (error.code !== "ENOENT") log({ error: `start request: ${error.message}` });
      }
    }
  } catch (error) {
    log({ error: `start requests: ${error.message}` });
  }
  return attempted;
}
