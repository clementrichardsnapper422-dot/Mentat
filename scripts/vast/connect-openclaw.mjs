#!/usr/bin/env node
// Connect Clement's local OpenClaw to the Vast Serverless vLLM endpoint (Vault board 2019/2020).
// Run from the repo root on the computer where OpenClaw lives (Windows, macOS or Linux):
//   node scripts/vast/connect-openclaw.mjs [--base-url URL] [--model-id ID]
// Defaults come from infrastructure/vast/qwen3-coder-30b/endpoint.json.
// The key is asked for with hidden input and written ONLY to ~/.openclaw/.env as VLLM_API_KEY.
// Built-in `vllm` provider only: no OpenAI provider, key or traffic.
import { spawnSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const endpoint = JSON.parse(
  fs.readFileSync("infrastructure/vast/qwen3-coder-30b/endpoint.json", "utf8"),
);
const arg = (name, fallback) => {
  const i = process.argv.indexOf(name);
  return i > -1 ? process.argv[i + 1] : fallback;
};
const baseUrl = arg("--base-url", endpoint.openai_base_url);
const modelId = arg("--model-id", endpoint.model_id);
if (!/^https:\/\/.+\/v1$/.test(baseUrl)) throw new Error(`baseUrl must be https://.../v1, got ${baseUrl}`);

const oc = (...args) => {
  const r = spawnSync("pnpm", ["--silent", "openclaw", ...args], { stdio: "inherit", shell: process.platform === "win32" });
  if (r.status !== 0) throw new Error(`openclaw ${args.join(" ")} failed (${r.status})`);
};

function askHidden(question) {
  return new Promise((resolve) => {
    process.stdout.write(question);
    const stdin = process.stdin;
    stdin.setRawMode?.(true);
    stdin.resume();
    stdin.setEncoding("utf8");
    let value = "";
    // Raw TTY input arrives per key; piped input arrives in one chunk, so walk every char.
    stdin.on("data", function onData(chunk) {
      for (const ch of chunk) {
        if (ch === "\r" || ch === "\n" || ch === "\u0004") {
          stdin.setRawMode?.(false);
          stdin.pause();
          stdin.off("data", onData);
          process.stdout.write("\n");
          return resolve(value.trim());
        }
        if (ch === "\u0003") process.exit(130);
        if (ch === "\u007f" || ch === "\b") value = value.slice(0, -1);
        else value += ch;
      }
    });
  });
}

// 1. Key -> ~/.openclaw/.env only.
const dir = path.join(os.homedir(), ".openclaw");
const envFile = path.join(dir, ".env");
fs.mkdirSync(dir, { recursive: true });
const existing = fs.existsSync(envFile) ? fs.readFileSync(envFile, "utf8") : "";
const hasKey = /^VLLM_API_KEY=.+$/m.test(existing);
const key = hasKey && !process.argv.includes("--new-key") ? null : await askHidden("Vast endpoint key (hidden): ");
if (key !== null && !key) throw new Error("No key entered.");
const lines = existing.split(/\r?\n/).filter(Boolean);
const set = (name, value) => {
  const i = lines.findIndex((l) => l.startsWith(`${name}=`));
  if (i > -1) lines[i] = `${name}=${value}`;
  else lines.push(`${name}=${value}`);
};
if (key !== null) set("VLLM_API_KEY", key);
// Gateway auth token (clears the audit's loopback_no_auth critical); keep an existing one.
if (!lines.some((l) => l.startsWith("OPENCLAW_GATEWAY_TOKEN="))) set("OPENCLAW_GATEWAY_TOKEN", randomBytes(32).toString("hex"));
fs.writeFileSync(envFile, lines.join("\n") + "\n", { mode: 0o600 });
fs.chmodSync(envFile, 0o600);
console.log(`Secrets stored in ${envFile} (not printed).`);

// 2. Provider block with the real endpoint + model id.
const patch = fs
  .readFileSync("config/vast/openclaw-vllm.patch.json5", "utf8")
  .replaceAll("https://vast-endpoint.invalid/v1", baseUrl)
  .replaceAll("vast-model-placeholder", modelId);
const tmp = path.join(os.tmpdir(), `openclaw-vast-${process.pid}.json5`);
fs.writeFileSync(tmp, patch);
try {
  oc("config", "patch", "--file", tmp);
} finally {
  fs.rmSync(tmp, { force: true });
}

// 3. Validate and show the result.
oc("config", "validate");
oc("config", "get", "models.providers.vllm.baseUrl");
oc("config", "get", "agents.defaults.model.primary");
console.log("\nConnected. Check the endpoint with:\n  pnpm openclaw models list --refresh --provider vllm");
