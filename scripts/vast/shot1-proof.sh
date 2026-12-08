#!/usr/bin/env bash
# Shot 1 proof for Clement's OpenClaw on Vast (Vault board 2019/2020).
# Runs against an already built checkout (pnpm install && pnpm build && pnpm ui:build).
# No spend, no real key: the endpoint and model id are placeholders.
set -euo pipefail

note() { # GitHub annotation, readable without the Actions log API
  local title="$1" body="$2"
  body="${body//'%'/'%25'}"; body="${body//$'\n'/'%0A'}"
  echo "::notice title=${title}::${body}"
}

export HOME="${SHOT1_HOME:-$(mktemp -d)}"; mkdir -p "$HOME"
unset OPENAI_API_KEY OPENAI_BASE_URL || true
CFG="$HOME/.openclaw/openclaw.json"
PLACEHOLDER_KEY="shot1-placeholder-not-a-real-key"
oc() { pnpm --silent openclaw "$@"; }

# 1. Baseline setup.
oc setup --baseline
note "1 setup --baseline" "ok; config at $(oc config file)"

# 2. Key lives only in ~/.openclaw/.env.
umask 077
printf 'VLLM_API_KEY=%s\nOPENCLAW_GATEWAY_TOKEN=%s\n' "$PLACEHOLDER_KEY" "$(openssl rand -hex 32)" > "$HOME/.openclaw/.env"

# 3. Declare the built-in vllm provider, gateway local + loopback.
oc config patch --file config/vast/openclaw-vllm.patch.json5

# 4. Validate.
validate="$(oc config validate --json)"
note "2 config validate" "$validate"

# 5. Read back.
provider="$(oc config get models.providers.vllm --json)"
primary="$(oc config get agents.defaults.model --json)"
gw="$(oc config get gateway --json)"
note "3 provider read-back" "$provider"
note "4 default model + gateway" "model=$primary gateway=$gw"

node - "$CFG" "$PLACEHOLDER_KEY" <<'JS'
const fs = require("node:fs");
const [cfgPath, key] = process.argv.slice(2);
const raw = fs.readFileSync(cfgPath, "utf8");
const fail = (m) => { console.error(`::error title=read-back::${m}`); process.exit(1); };
if (raw.includes(key)) fail("endpoint key value leaked into openclaw.json");
if (!raw.includes("${VLLM_API_KEY}")) fail("apiKey is not the ${VLLM_API_KEY} reference");
if (!raw.includes("${OPENCLAW_GATEWAY_TOKEN}")) fail("gateway token is not an env reference");
if (!raw.includes("https://vast-endpoint.invalid/v1")) fail("baseUrl missing");
if (!raw.includes("vllm/vast-model-placeholder")) fail("primary model missing");
if (/"openai"\s*:/.test(raw) || /openai\//.test(raw)) fail("an OpenAI provider/model appears in config");
console.log("::notice title=5 raw file checks::key only as ${VLLM_API_KEY} ref; no key value in file; no openai provider or model");
JS

# 6. Gateway on loopback.
port=18789
oc gateway run --bind loopback --port "$port" > "$HOME/gateway.log" 2>&1 &
gw_pid=$!
trap 'kill "$gw_pid" 2>/dev/null || true' EXIT
for _ in $(seq 1 90); do
  curl -fsS "http://127.0.0.1:$port/healthz" > /dev/null 2>&1 && break
  kill -0 "$gw_pid" 2>/dev/null || { tail -50 "$HOME/gateway.log"; echo "::error title=gateway::exited early"; exit 1; }
  sleep 2
done
health="$(curl -fsS "http://127.0.0.1:$port/healthz")"
listen="$(ss -ltnH "sport = :$port" | awk '{print $4}' | sort -u | tr '\n' ' ')"
if echo "$listen" | grep -Eq '0\.0\.0\.0|\*:|\[::\]'; then
  echo "::error title=gateway::listening beyond loopback: $listen"; exit 1
fi
note "6 gateway loopback" "healthz=$health listeners=$listen"

# 7. Security audit.
audit="$(oc security audit --json || true)"
summary="$(printf '%s' "$audit" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const j=JSON.parse(s);const f=(j.findings||[]).map(x=>`${x.severity} ${x.checkId}`);console.log(JSON.stringify(j.summary)+"\n"+f.join("\n"))}catch{console.log("unparsed: "+s.slice(0,800))}})')"
note "7 security audit" "$summary"

kill "$gw_pid" 2>/dev/null || true
if grep -q "$PLACEHOLDER_KEY" "$HOME/gateway.log"; then echo "::error title=gateway::key value printed in gateway log"; exit 1; fi
note "8 done" "Shot 1 proof complete"
