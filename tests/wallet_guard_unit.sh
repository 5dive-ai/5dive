#!/usr/bin/env bash
# DIVE-10565 — the box wallet's guard and signer (src/cmd_wallet.sh).
#
# Part 1 runs every arm against the real python (taken from _wallet_py), a real
# openssl ed25519 key in a temp dir, and a fake Solana RPC. Part 2 is the
# mutation runner (wiki: a-wallet-guard-is-proven-by-switching-each-check-off):
# for each `@check NAME` line it switches that one check off
# (`if X:` -> `if False and (X):`), runs only the [NAME] arms, and FAILS if they
# all stay green. Each refusal carries its own code, so a backstop with the same
# message cannot hide an unguarded check.
#
# Isolation: no root, no network, a temp dir. Run: bash tests/wallet_guard_unit.sh
set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib/grading_tree.sh" \
  || printf 'grading tree: UNRESOLVED (tests/lib/grading_tree.sh not reachable; no tree named)\n' >&2
trap 'rc=$?; [[ -n "${KEEP_TMP:-}" ]] || rm -rf "${TMP:-}"; echo "HARNESS-RC=$rc"' EXIT
cd "$(dirname "$0")/.." || exit 2
TMP="$(mktemp -d /tmp/wallet-guard-unit.XXXXXX)"

# shellcheck source=/dev/null
source src/cmd_wallet.sh
_wallet_py > "$TMP/wallet.py"

cat > "$TMP/drv.py" <<'PY'
import base64, importlib.util, json, os, sys, tempfile
# Every mutant has the same size and mtime second: a bytecode cache would hand back the first one.
sys.dont_write_bytecode = True
mod_path, only = sys.argv[1], (sys.argv[2] if len(sys.argv) > 2 else '')
spec = importlib.util.spec_from_file_location('wallet', mod_path)
W = importlib.util.module_from_spec(spec); spec.loader.exec_module(W)

class Chain:
    # accounts: address -> what getAccountInfo answers for it. Unnamed: an off-curve address (a USDC account) exists,
    # owned by Token, when dest; an on-curve one is a never-funded wallet (no account).
    def __init__(self, sol=50_000_000, usdc=100_000_000, dest=True, sim_delta=None, accounts=None):
        self.sol, self.usdc, self.dest, self.sim_delta, self.sent = sol, usdc, dest, sim_delta, []
        self.accounts = accounts or {}
    def __call__(self, pol, method, params):
        if method == 'getBalance': return {'value': self.sol}
        if method == 'getAccountInfo':
            if params[0] == self.own_ata:
                return {'value': {'data': [base64.b64encode(bytes(64) + self.usdc.to_bytes(8, 'little') + bytes(93)).decode(), 'base64']}}
            if params[0] in self.accounts: return {'value': self.accounts[params[0]]}
            if W.on_curve(W.pubkey(params[0])): return {'value': None}
            return {'value': {'owner': W.TOKEN, 'data': ['', 'base64']} if self.dest else None}
        if method == 'getLatestBlockhash': return {'value': {'blockhash': W.b58e(bytes(range(32)))}}
        if method == 'simulateTransaction':
            tx = base64.b64decode(params[0]); m = tx[65:]
            amt = self.sim_delta if self.sim_delta is not None else last_amount(m)
            post = self.usdc - amt
            return {'value': {'err': None, 'accounts': [{'data': [base64.b64encode(bytes(64) + post.to_bytes(8, 'little') + bytes(93)).decode(), 'base64']}]}}
        if method == 'sendTransaction': self.sent.append(params[0]); return 'SIG%d' % len(self.sent)
        if method == 'getSignatureStatuses': return {'value': [{'confirmationStatus': 'confirmed', 'err': None}]}
        raise AssertionError(method)

def last_amount(m):
    # the transfer is the last instruction: opcode 12, u64, decimals
    return int.from_bytes(m[-9:-1], 'little')

PASS = FAIL = 0
def arm(tag, name, fn):
    global PASS, FAIL
    if only and tag != only: return
    try:
        fn(); PASS += 1; print('ok   - [%s] %s' % (tag, name))
    except Exception as e:
        FAIL += 1; print('FAIL - [%s] %s: %r' % (tag, name, e))

D = tempfile.mkdtemp(dir=os.environ['TMP'])
def fresh(**pol):
    d = tempfile.mkdtemp(dir=D)
    W.run(['create', '--dir=' + d, '--caller=owner', '--name=Team wallet'])
    if pol: W.save(os.path.join(d, 'policy.json'), {**W.policy(d), **pol})
    return d
def go(d, op, caller='seat:ann', chain=None, **kw):
    ch = chain or Chain(); ch.own_ata = W.b58e(W.ata(W.pubkey(W.key_address(d)))); W.rpc = ch
    args = [op, '--dir=' + d, '--caller=' + caller] + ['--%s=%s' % (k.replace('_', '-'), v) for k, v in kw.items()]
    try: return ('ok', W.run(args), ch)
    except W.Refuse as r: return (r.code, r.rc, ch)
def refused(code, res):
    assert res[0] == code, 'wanted %s, got %r' % (code, res[:2])
    assert not res[2].sent, 'something was sent'

BOB = '9WzDXwBbmkg8ZTbNMqUxvQRAyrZzDsGYdLVL9zYtAWWM'   # on the curve: a wallet a key signs for
def addr(d): return W.key_address(d)

# --- the key ----------------------------------------------------------------
def k_mode():
    d = fresh(); st = os.stat(W.key_path(d))
    assert st.st_mode & 0o777 == 0o400, oct(st.st_mode)
    assert len(W.pubkey(addr(d))) == 32
    assert go(d, 'create', caller='owner')[0] == 'exists'
arm('key', 'create makes one 0400 key, gives its address, never makes a second', k_mode)
def k_never_shown():
    d = fresh(); pem = open(W.key_path(d)).read()
    body = ''.join(pem.splitlines()[1:-1])
    out = json.dumps(go(d, 'show', caller='owner', chain=Chain())[1])
    assert body not in out and 'PRIVATE' not in out
arm('key', 'show never carries the key', k_never_shown)

# --- golden values (cross-checked once against @solana/web3.js, DIVE-10565) --
def g_ata():
    o = W.pubkey('9WzDXwBbmkg8ZTbNMqUxvQRAyrZzDsGYdLVL9zYtAWWM')
    assert W.b58e(W.ata(o)) == os.environ['GOLD_ATA'], W.b58e(W.ata(o))
arm('golden', 'the USDC account address matches the reference library', g_ata)

# --- guard arms -------------------------------------------------------------
arm('amount', 'zero is refused', lambda: refused('amount', go(fresh(ask=False), 'pay', to=BOB, usd='0', **{'for': 'x'})))
arm('amount', 'not a number is refused', lambda: refused('amount', go(fresh(ask=False), 'pay', to=BOB, usd='1e3', **{'for': 'x'})))
def a_frozen():
    d = fresh(ask=False); go(d, 'freeze', reason='odd page')
    refused('frozen', go(d, 'pay', to=BOB, usd='1', **{'for': 'x'}))
arm('frozen', 'a frozen wallet pays nothing', a_frozen)
arm('address', 'a bad address is refused', lambda: refused('address', go(fresh(ask=False), 'pay', to='0OIl', usd='1', **{'for': 'x'})))
arm('address', 'a short address is refused', lambda: refused('address', go(fresh(ask=False), 'pay', to='abc', usd='1', **{'for': 'x'})))
def a_self():
    d = fresh(ask=False); refused('not_self', go(d, 'pay', to=addr(d), usd='1', **{'for': 'x'}))
arm('not_self', 'paying itself is refused', a_self)
def a_self_ata():
    d = fresh(ask=False); refused('not_self', go(d, 'pay', to=W.b58e(W.ata(W.pubkey(addr(d)))), usd='1', **{'for': 'x'}))
arm('not_self', 'paying its own USDC account is refused', a_self_ata)
arm('per_payment', 'over the per-payment cap is refused', lambda: refused('per_payment', go(fresh(ask=False), 'pay', to=BOB, usd='5.01', **{'for': 'x'})))
def a_day():
    d = fresh(ask=False)
    for _ in range(4): assert go(d, 'pay', to=BOB, usd='4.5', **{'for': 'x'})[0] == 'ok'
    refused('per_day', go(d, 'pay', to=BOB, usd='2.5', **{'for': 'x'}))
arm('per_day', '18 spent today + 2.5 is over the 20 a day', a_day)
def a_day_next():
    d = fresh(ask=False)
    for _ in range(4): go(d, 'pay', to=BOB, usd='4.5', **{'for': 'x'})
    os.environ['WALLET_NOW'] = str(W.now() + 86400)
    try: assert go(d, 'pay', to=BOB, usd='2.5', **{'for': 'x'})[0] == 'ok'
    finally: del os.environ['WALLET_NOW']
arm('per_day', 'the next UTC day starts again (positive control)', a_day_next)
def a_ask():
    d = fresh(); res = go(d, 'pay', to=BOB, usd='1', **{'for': 'domain'})
    refused('ask', res); assert res[1] == 73
    led = W.ledger(d); assert len(led) == 1 and led[0]['status'] == 'pending' and led[0]['by'] == 'seat:ann'
arm('ask', 'with ask on a seat files the payment, exit 73, nothing sent', a_ask)
def a_approve():
    d = fresh(); go(d, 'pay', to=BOB, usd='1.25', **{'for': 'domain'}); pid = W.ledger(d)[0]['id']
    res = go(d, 'approve', caller='owner', id=pid)
    assert res[0] == 'ok' and res[1]['status'] == 'sent' and len(res[2].sent) == 1, res[:2]
    assert go(d, 'approve', caller='owner', id=pid)[0] == 'ask_state'
arm('ask', 'the owner\'s approve sends exactly that payment, once (positive control)', a_approve)
def a_approve_caps():
    d = fresh(); go(d, 'pay', to=BOB, usd='5', **{'for': 'x'}); pid = W.ledger(d)[0]['id']
    go(d, 'caps', caller='owner', per_payment='2')
    refused('per_payment', go(d, 'approve', caller='owner', id=pid))
arm('per_payment', 'an approve still passes the caps as they are now', a_approve_caps)
def a_expired():
    d = fresh(); go(d, 'pay', to=BOB, usd='1', **{'for': 'x'}); pid = W.ledger(d)[0]['id']
    os.environ['WALLET_NOW'] = str(W.now() + 1801)
    try: assert go(d, 'approve', caller='owner', id=pid)[0] == 'ask_state'
    finally: del os.environ['WALLET_NOW']
arm('ask', 'an ask older than 30 minutes cannot be approved', a_expired)
for verb, kw in (('caps', {'per_day': '500'}), ('unfreeze', {}), ('create', {})):
    arm('owner_only', 'a seat cannot %s' % verb, lambda verb=verb, kw=kw: refused('owner_only', go(fresh(), verb, **kw)))
def o_approve():
    d = fresh(); go(d, 'pay', to=BOB, usd='1', **{'for': 'x'}); pid = W.ledger(d)[0]['id']
    refused('owner_only', go(d, 'approve', caller='seat:ann', id=pid))
    refused('owner_only', go(d, 'decline', caller='seat:ann', id=pid))
    refused('owner_only', go(d, 'approve', caller='seat:-', id=pid))
arm('owner_only', 'a seat cannot approve or decline (its own ask included)', o_approve)
def o_caps():
    d = fresh(); res = go(d, 'caps', caller='owner', per_payment='12.5', per_day='40', ask='off')
    assert res[0] == 'ok' and res[1]['perPayment'] == '12.5' and res[1]['perDay'] == '40' and res[1]['ask'] is False, res
arm('owner_only', 'the owner sets the caps (positive control)', o_caps)
arm('gas', 'too little SOL for the fee is refused', lambda: refused('gas', go(fresh(ask=False), 'pay', chain=Chain(sol=10_000), to=BOB, usd='1', **{'for': 'x'})))
arm('gas', 'a new recipient needs the account rent too', lambda: refused('gas', go(fresh(ask=False), 'pay', chain=Chain(sol=1_000_000, dest=False), to=BOB, usd='1', **{'for': 'x'})))
arm('funds', 'more than the USDC held is refused', lambda: refused('funds', go(fresh(ask=False), 'pay', chain=Chain(usdc=500_000), to=BOB, usd='1', **{'for': 'x'})))
arm('sim_moves', 'a simulation that moves another amount is refused', lambda: refused('sim_moves', go(fresh(ask=False), 'pay', chain=Chain(sim_delta=2_000_000), to=BOB, usd='1', **{'for': 'x'})))

# --- the recipient is a wallet, not a token account or a program's address (quinn, DIVE-10565 it1) --
BOB_ATA = W.b58e(W.ata(W.pubkey(BOB)))
def token_acct(owner=W.TOKEN):
    return {'owner': owner, 'data': [base64.b64encode(bytes(32) + W.pubkey(BOB) + bytes(101)).decode(), 'base64']}
def hint_of(acc):
    W.rpc = lambda pol, m, p: {'value': acc}
    try: W.recipient_guard({}, BOB_ATA)
    except W.Refuse as r: return r.msg
    raise AssertionError('not refused')
def r_hint():
    assert BOB in hint_of(token_acct()), 'a token account names its wallet'
    mint = {'owner': W.TOKEN, 'data': [base64.b64encode(bytes(32) + W.pubkey(BOB) + bytes(18)).decode(), 'base64']}
    assert 'belongs to' not in hint_of(mint), 'a mint is not anyone\'s account'
arm('recipient_kind', 'the refusal names the wallet a token account belongs to; a mint names none', r_hint)
def nothing_logged(d):
    assert W.ledger(d) == [], 'the ledger holds %r' % W.ledger(d)
def r_ata_direct():
    d = fresh(ask=False); refused('recipient_is_token_account', go(d, 'pay', to=BOB_ATA, usd='1', **{'for': 'x'})); nothing_logged(d)
arm('recipient_kind', 'paying a USDC account (ata(BOB)) is refused, nothing sent or logged', r_ata_direct)
def r_ata_ask():
    d = fresh(); res = go(d, 'pay', to=BOB_ATA, usd='1', **{'for': 'invoice'})
    refused('recipient_is_token_account', res); nothing_logged(d)
arm('recipient_kind', 'with ask on, no ask is filed for a USDC account', r_ata_ask)
def r_2022():
    d = fresh(ask=False); x = W.b58e(W.ata(W.pubkey(BOB), W.pubkey(W.TOKEN)))
    refused('recipient_is_token_account', go(d, 'pay', chain=Chain(accounts={x: token_acct(W.TOKEN_2022)}), to=x, usd='1', **{'for': 'x'}))
arm('recipient_kind', 'a Token-2022 account is refused too', r_2022)
def r_approve():
    d = fresh(); go(d, 'pay', to=BOB, usd='1', **{'for': 'x'}); pid = W.ledger(d)[0]['id']
    refused('recipient_is_token_account', go(d, 'approve', caller='owner', id=pid, chain=Chain(accounts={BOB: token_acct()})))
arm('recipient_kind', 'checked again at send: an approve to an address that became a token account sends nothing', r_approve)
def r_fresh():
    d = fresh(ask=False); res = go(d, 'pay', chain=Chain(dest=False), to=BOB, usd='1', **{'for': 'x'})
    assert res[0] == 'ok' and len(res[2].sent) == 1, res[:2]
arm('recipient_kind', 'a never-funded wallet (no account at all) still pays (positive control)', r_fresh)
OFF = W.b58e(bytes([7]) * 32)   # off the curve: no key exists for it
arm('recipient_wallet', 'an off-curve address with no account is refused',
    lambda: refused('recipient_not_wallet', go(fresh(ask=False), 'pay', chain=Chain(accounts={OFF: None}), to=OFF, usd='1', **{'for': 'x'})))
arm('recipient_wallet', 'an address a program owns (a stake account) is refused',
    lambda: refused('recipient_not_wallet', go(fresh(ask=False), 'pay', chain=Chain(accounts={BOB: {'owner': 'Stake11111111111111111111111111111111111111', 'data': ['', 'base64']}}), to=BOB, usd='1', **{'for': 'x'})))
def r_vault():
    d = fresh(ask=False); res = go(d, 'pay', chain=Chain(accounts={OFF: {'owner': W.SYSTEM, 'data': ['', 'base64']}}), to=OFF, usd='1', **{'for': 'x'})
    assert res[0] == 'ok' and len(res[2].sent) == 1, res[:2]
arm('recipient_wallet', 'a funded System-owned address (a multisig vault) pays (positive control)', r_vault)
def f_clean():
    d = fresh(); go(d, 'pay', to=BOB, usd='1', **{'for': 'domain\x1b[2J\x07 renewal\n'})
    assert W.ledger(d)[0]['for'] == 'domain [2J  renewal', repr(W.ledger(d)[0]['for'])
arm('for_clean', '--for loses its control characters before the owner reads it', f_clean)

# --- the transaction check: the built shape passes, each tampering is refused -
OWN = W.b58e(bytes([9]) * 32)
BH = W.b58e(bytes(range(32)))
def msg(): return bytearray(W.build_message(OWN, BOB, 1_000_000, BH))
def keys_at(m):
    n = m[3]; return 4, n
def tx_refused(code, m):
    try: W.check_message(bytes(m), OWN, BOB, 1_000_000)
    except W.Refuse as r:
        assert r.code == code, 'wanted %s, got %s' % (code, r.code); return
    raise AssertionError('not refused')
arm('tx', 'the built transaction passes its own check (positive control)', lambda: W.check_message(bytes(msg()), OWN, BOB, 1_000_000))
def t_signer():
    m = msg(); m[0] = 2; tx_refused('tx_signer', m)
arm('tx_signer', 'a second signer is refused', t_signer)
def t_program():
    m = msg(); o = 4 + 32 * 8; m[o:o + 32] = W.pubkey(W.SYSTEM); tx_refused('tx_program', m)
arm('tx_program', 'a program it never uses is refused', t_program)
def ix_off(m):
    """offsets of each instruction's (program index, data start, data len)"""
    n = m[3]; i = 4 + 32 * n + 32; cnt = m[i]; i += 1; out = []
    for _ in range(cnt):
        p = i; na = m[i + 1]; i += 2 + na; nd = m[i]; out.append((p, i + 1, nd)); i += 1 + nd
    return out
def t_fee():
    m = msg(); _, ds, _ = ix_off(m)[1]; m[ds + 1:ds + 9] = (10**9).to_bytes(8, 'little'); tx_refused('tx_fee', m)
arm('tx_fee', 'a priority fee over the cap is refused', t_fee)
def t_open():
    m = msg(); p, _, _ = ix_off(m)[2]; m[p + 2 + 2] = 1   # the account it opens names its own USDC account's owner slot -> another key
    tx_refused('tx_open', m)
arm('tx_open', 'opening an account for someone else is refused', t_open)
def t_op():
    m = msg(); _, ds, _ = ix_off(m)[3]; m[ds] = 4; tx_refused('tx_token_op', m)   # Approve
arm('tx_token_op', 'a token Approve in place of the transfer is refused', t_op)
def t_amount():
    m = msg(); _, ds, _ = ix_off(m)[3]; m[ds + 1:ds + 9] = (9_000_000).to_bytes(8, 'little'); tx_refused('tx_amount', m)
arm('tx_amount', 'another amount is refused', t_amount)
def t_accounts():
    m = msg(); p, _, _ = ix_off(m)[3]; m[p + 2 + 2] = 1   # destination -> its own account
    tx_refused('tx_accounts', m)
arm('tx_accounts', 'a transfer to another account is refused', t_accounts)
def t_one():
    m = msg(); off = ix_off(m); n = m[3]; i = 4 + 32 * n + 32
    m[i] = 3; del m[off[3][0]:]   # drop the transfer
    tx_refused('tx_one_transfer', m)
arm('tx_one_transfer', 'no transfer at all is refused', t_one)

print('PASS=%d FAIL=%d' % (PASS, FAIL))
sys.exit(1 if FAIL else 0)
PY

# Cross-checked once against @solana/web3.js PublicKey.findProgramAddressSync
# (DIVE-10565): the USDC account of this well-known address.
export GOLD_ATA=FGETo8T8wMcN2wCjav8VK6eh3dLk63evNDPxzLSJra8B TMP

echo "== part 1: every arm on the real python"
python3 -I "$TMP/drv.py" "$TMP/wallet.py"; r1=$?

echo "== part 2: switch each check off; its arms must go red"
mut_fail=0 n=0
while IFS= read -r name; do
  n=$((n + 1))
  sed -E "s/^([[:space:]]*)if (.*):  # @check ${name}\$/\1if False and (\2):  # @check ${name}/" "$TMP/wallet.py" > "$TMP/mut_${name}.py"
  if cmp -s "$TMP/wallet.py" "$TMP/mut_${name}.py"; then
    printf 'FAIL - %s: the mutation did not apply\n' "$name"; mut_fail=$((mut_fail + 1)); continue
  fi
  out=$(python3 -I "$TMP/drv.py" "$TMP/mut_${name}.py" "$name" 2>&1 </dev/null)
  if grep -q '^FAIL' <<<"$out"; then printf 'ok   - %s off: its arms go red\n' "$name"
  elif ! grep -q '^ok' <<<"$out"; then printf 'FAIL - %s has no [%s] arm\n' "$name" "$name"; mut_fail=$((mut_fail + 1))
  else printf 'FAIL - %s off and every [%s] arm stays green\n' "$name" "$name"; mut_fail=$((mut_fail + 1)); fi
done < <(grep -oE '# @check [a-z_]+$' "$TMP/wallet.py" | awk '{print $3}' | sort -u)
echo "mutation: $n checks, $mut_fail not proven"

# Part 3: the seat grant and the dispatch exist in the tree.
g=0
for c in 'wallet show' 'wallet show \*' 'wallet pay \*' 'wallet freeze' 'wallet freeze \*'; do
  grep -qE "NOPASSWD: /usr/local/bin/5dive ${c}\$" src/cmd_agent_create.sh || { echo "FAIL - seat grant missing: $c"; g=1; }
done
grep -qE 'NOPASSWD: /usr/local/bin/5dive wallet (create|caps|approve|decline|unfreeze)' src/cmd_agent_create.sh && { echo "FAIL - a seat is granted an owner verb"; g=1; }
grep -q 'cmd_wallet "\$@"' src/main.sh && grep -q 'src/cmd_wallet.sh' build.sh || { echo "FAIL - wallet not dispatched or not built"; g=1; }
(( g )) || echo "ok   - seats get show/pay/freeze only; dispatched and built"

# The verdict, as a bash counter the harness-verdict probe can read (DIVE-10565 it3).
fail=0
(( r1 == 0 )) || fail=$((fail+1))
(( mut_fail == 0 && n >= 21 )) || fail=$((fail+1))
(( g == 0 )) || fail=$((fail+1))
exit $fail
