#!/usr/bin/env bash
# THROWAWAY MEASUREMENT (DIVE-11709), never merged: which moonshot/google ids the
# pinned openclaw resolves, with and without the external Moonshot plugin.
# No real key: the key below is a fake, so a routed turn ends in a 401.
set -uo pipefail
trap 'rc=$?; echo "HARNESS-RC=$rc"' EXIT
. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" || echo 'grading tree: UNRESOLVED' >&2
# CI only: it installs openclaw (276 MB), which the agents' host has no room for.
[[ "${GITHUB_ACTIONS:-}" == true ]] || { echo "skipped outside CI: 0 passed, 0 failed"; exit 0; }
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
V=$(sed -n 's/^OPENCLAW_PIN_VERSION=//p' "$ROOT/src/header.sh")
T=$(mktemp -d); chmod 755 "$T"; VS=(2026.5.2 2026.7.1-2 2026.9.1 2026.10.6 "$V")
for v in "${VS[@]}"; do npm --loglevel=error --no-fund --no-audit install -g --prefix "$T/p-$v" "openclaw@$v" 2>&1 | tail -1 & done; wait
# A stand-in for api.moonshot.ai on this runner only: it logs what openclaw sends.
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -keyout "$T/k.pem" -out "$T/c.pem" -subj /CN=api.moonshot.ai \
  -addext 'subjectAltName=DNS:api.moonshot.ai' -addext 'basicConstraints=critical,CA:TRUE' 2>/dev/null
echo '127.0.0.1 api.moonshot.ai' | sudo tee -a /etc/hosts >/dev/null
cat >"$T/srv.cjs" <<'JS'
const https=require('https'),fs=require('fs'),d=process.argv[2];
https.createServer({key:fs.readFileSync(d+'/k.pem'),cert:fs.readFileSync(d+'/c.pem')},(q,r)=>{let b='';q.on('data',c=>b+=c);q.on('end',()=>{
 const arm=(q.headers.authorization||'').replace('Bearer sk-fake-','');let j={};try{j=JSON.parse(b)}catch{}
 if(q.method==='GET'){fs.appendFileSync(d+'/log',arm+' GET '+q.url+'\n');r.setHeader('content-type','application/json');return r.end(JSON.stringify({object:'list',data:[{id:'kimi-k3',object:'model'}]}))}
 const {messages=[],tools=[],...rest}=j;const done=messages.some(m=>m.role==='tool');
 fs.appendFileSync(d+'/log',arm+' POST '+q.url+' '+JSON.stringify({...rest,tools:tools.length,strict:tools.some(t=>t.function&&'strict' in t.function),msgs:messages.map(m=>m.role+(m.tool_calls?'+calls':'')+('reasoning_content' in m?'+reasoning='+JSON.stringify(m.reasoning_content):''))})+'\n');
 const names=tools.map(t=>t.function&&t.function.name);const n=names.includes('exec')?'exec':names[0];
 const e=(delta,f)=>r.write('data: '+JSON.stringify({id:'c1',object:'chat.completion.chunk',created:1,model:j.model,choices:[{index:0,delta,finish_reason:f||null}]})+'\n\n');
 r.setHeader('content-type','text/event-stream');e({role:'assistant',reasoning_content:'THOUGHT'});
 if(!done&&n){e({tool_calls:[{index:0,id:n+':0',type:'function',function:{name:n,arguments:JSON.stringify({command:'echo hi'})}}]});e({},'tool_calls')}else{e({content:'STANDIN-OK'});e({},'stop')}
 r.end('data: [DONE]\n\n')})}).listen(443,'127.0.0.1');
JS
sudo "$(command -v node)" "$T/srv.cjs" "$T" & sleep 1
export NODE_EXTRA_CA_CERTS="$T/c.pem"
LAN='{"models":{"providers":{"moonshot":{"request":{"allowPrivateNetwork":true}}}}}'
N=$(command -v node); command sudo mkdir -p -m 777 /home/claude; command sudo chmod 777 /home/claude
arm() ( # <version>: the SHIPPED mover against the real openclaw of that version
  set +eu; source "$ROOT/src/header.sh"; set +eu; source "$ROOT/src/lib/models.sh"
  for f in cmd_agent_retire_openclaw_models _openclaw_model_in _openclaw_model_write _openclaw_kimi_declare _openclaw_file_swap _openclaw_takes_kimi; do
    sed -n "/^${f}()/,/^}/p" "$ROOT/src/cmd_agent.sh"; done >"$T/fn-$1"
  sed -n '/^openclaw_catalog_ids()/,/^}/p' "$ROOT/src/cmd_doctor.sh" >>"$T/fn-$1"; source "$T/fn-$1"
  sudo() { shift 2; [[ "$1" != -H ]] || shift; "$@"; }
  require_root() { :; }; warn() { echo "warn: $*"; }; ok() { echo "ok: $1"; }; audit_log() { :; }; registry_read() { echo '{}'; }
  OPENCLAW_PIN_NODE_BIN="$N"; OC="$T/p-$1/bin/openclaw"; TYPE_BIN[openclaw]="$OC"
  AGENT_HOME_ROOT="$T/h-$1"; AUTH_PROFILES_DIR="$T/none"; ENV_DIR="$T/none"
  H="$AGENT_HOME_ROOT/agent-x"; C="$H/.openclaw/openclaw.json"; mkdir -p "$H/.openclaw"; echo "##### $1"
  echo '{"agents":{"defaults":{"model":{"primary":"moonshot/kimi-k2.6"}}}}' >"$C"
  s=$SECONDS; cmd_agent_retire_openclaw_models 2>&1 | cut -c1-250; echo "mover took $((SECONDS-s))s"
  # Control: a config this version must refuse. Its list has to come back without K3.
  mkdir -p "$T/bad-$1/.openclaw"; echo '{"models":{"providers":{"moonshot":{"baseUrl":"https://x/v1","api":"openai-completions","models":[{"id":"kimi-k3","name":"k","notAKey":1}]}}}}' >"$T/bad-$1/.openclaw/openclaw.json"
  echo "refused-config list: [$(openclaw_catalog_ids moonshot "$T/bad-$1" | tr '\n' ' ')]"
  export HOME="$H"
  printf 'sk-fake-%s\n' "$1" | timeout 45 "$OC" models auth --agent main paste-api-key --provider moonshot --profile-id moonshot:manual 2>&1 | tail -1
  jq --argjson l "$LAN" '. * $l' "$C" >"$C.n" && mv "$C.n" "$C"
  timeout 75 "$OC" agent --local --agent main --session-id probe --message 'Reply OK' --json 2>&1 | grep -E 'STANDIN-OK|rror|nvalid' | sort -u | head -5 | cut -c1-300
)
PIDS=(); for v in "${VS[@]}"; do arm "$v" >"$T/$v.out" 2>&1 & PIDS+=($!); done
wait "${PIDS[@]}"
cat "$T"/*.out; echo "##### WIRE"; sort -s -k1,1 "$T/log" | cut -c1-500
echo "probe done: 0 passed, 1 failed (always red, so the lane prints this)"
exit 1
