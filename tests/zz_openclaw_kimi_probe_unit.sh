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
T=$(mktemp -d); W=2026.7.1-2
echo "node $(node -v) openclaw pin $V, old $W"
for v in "$V" "$W"; do npm --loglevel=error --no-fund --no-audit install -g --prefix "$T/p-$v" "openclaw@$v" 2>&1 | tail -1 & done; wait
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
ROWS='[{"id":"kimi-k3","name":"Kimi K3","reasoning":true,"thinkingLevelMap":{"off":null,"minimal":null,"low":"low","medium":null,"high":"high","xhigh":"max","max":"max"},"input":["text","image"],"contextWindow":1048576,"maxTokens":1048576,"cost":{"input":3,"output":15,"cacheRead":0.3,"cacheWrite":3},"compat":{"supportsReasoningEffort":true,"supportedReasoningEfforts":["low","high","max"],"codeMode":"preferred"}},{"id":"kimi-k2.7-code","name":"Kimi K2.7 Code","reasoning":true,"input":["text","image"],"contextWindow":262144,"maxTokens":262144,"cost":{"input":0.95,"output":4,"cacheRead":0.19,"cacheWrite":0}},{"id":"kimi-k2.7-code-highspeed","name":"Kimi K2.7 Code HighSpeed","reasoning":true,"input":["text","image"],"contextWindow":262144,"maxTokens":262144,"cost":{"input":1.9,"output":8,"cacheRead":0.38,"cacheWrite":0}}]'
LAN='{"models":{"providers":{"moonshot":{"baseUrl":"https://api.moonshot.ai/v1","request":{"allowPrivateNetwork":true}}}}}'
decl() { jq -cn --argjson m "$1" '{models:{mode:"merge",providers:{moonshot:{baseUrl:"https://api.moonshot.ai/v1",api:"openai-completions",models:$m}}}}'; }
patch() { timeout 45 "$OC" config patch --stdin 2>&1 | tail -2 | cut -c1-400; }
PIDS=()
arm() { # <name> <version> <setup>
  ( export HOME="$T/$1"; mkdir -p "$HOME"; OC="$T/p-$2/bin/openclaw"; echo "##### $1 ($2)"
    printf 'sk-fake-%s\n' "$1" | timeout 45 "$OC" models auth --agent main paste-api-key --provider moonshot --profile-id moonshot:manual 2>&1 | tail -1
    case "$3" in
      plugin) timeout 90 "$OC" plugins install "@openclaw/moonshot-provider@$V" 2>&1 | grep -E 'Installed|rror' | tail -2
              timeout 45 "$OC" models set moonshot/kimi-k3 2>&1 | tail -1 ;;
      full)   decl "$ROWS" | patch ;;
      plain)  decl '[{"id":"kimi-k3","name":"Kimi K3","reasoning":true,"input":["text","image"],"contextWindow":1048576,"maxTokens":131072}]' | patch ;;
    esac
    [[ "$3" == plugin ]] || timeout 45 "$OC" config set agents.defaults.model.primary moonshot/kimi-k3 2>&1 | tail -1 | cut -c1-300
    "$OC" models list --provider moonshot --plain 2>/dev/null | sed 's/^/listed: /'
    printf '%s' "$LAN" | patch
    timeout 75 "$OC" agent --local --agent main --session-id probe --message 'Reply OK' --json 2>&1 | grep -E 'STANDIN-OK|rror' | sort -u | head -5 | cut -c1-300
  ) >"$T/$1.out" 2>&1 & PIDS+=($!)
}
arm plugin "$V" plugin; arm full "$V" full; arm plain "$V" plain; arm oldfull "$W" full
wait "${PIDS[@]}"
cat "$T"/*.out; echo "##### WIRE"; sort -s -k1,1 "$T/log" | cut -c1-900
echo "probe done: 0 passed, 1 failed (always red, so the lane prints this)"
exit 1
