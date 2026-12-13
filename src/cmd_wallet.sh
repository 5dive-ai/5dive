# shellcheck shell=bash
# ---- DIVE-10565: the box's wallet (Vault > Wallet) --------------------------
#
# A crypto wallet an AI employee can pay from, behind the owner's guard.
# lodar 2026-12-13: "can add web3 wallets too". Design note on the row.
#
# Solana + USDC, one wallet per box. The key is made here (openssl ed25519,
# /etc/5dive/wallet/key.pem, 0400 root, linked into place so it is never
# overwritten), never printed, never on a command line, and has no export verb.
# openssl signs, reading the key from its file. The agent never hands the signer
# bytes: it names a recipient and an amount, and the signer builds the ONE shape
# it signs (open the recipient's USDC account if missing + one USDC transfer),
# then decodes it again, simulates it, and checks only that amount leaves.
#
# The owner's guard (policy.json, owner-only to change): a cap per payment
# ($5 by default), a cap per UTC day ($20), and ASK by default: a seat's
# `wallet pay` files the exact payment and exits 73; the owner's Approve in the
# app SENDS that payment, so there is nothing for the agent to re-run or alter.
# Anyone can freeze; only the owner unfreezes. "The owner" is the caller
# _people_caller_seat names as nobody: the app (shelld), a login shell, root.
#
# WHAT IT IS NOT: a wall against root, the same as the Vault. A seat with a root
# shell can read the key. Against an agent misled by a page the caps and the ask
# hold; the owner's real limit is how much they put in.
#
# The guard and the signer are the python below, stdlib only. Each guard line
# carries `@check NAME`; tests/wallet_guard_unit.sh switches each one off in turn
# and needs its [NAME] arms to go red.
WALLET_DIR_DEFAULT="/etc/5dive/wallet"

_wallet_usage() {
  cat >&2 <<'USAGE'
5dive wallet — the box's USDC wallet on Solana, behind the owner's caps (DIVE-10565)

  5dive wallet [show] [--json]            name, address, USDC and SOL balance, caps,
                                          what was spent today, asks waiting, last payments
  sudo 5dive wallet pay --to=<address> --usd=<amount> --for="<what it pays for>"
      Pay in USDC. Over a cap it is refused. With ask on (the default) it waits
      for the owner: exit 73 and an ask id; their Approve in the app sends it.
      Never re-run it to get past the ask: a second ask is a second payment.
  sudo 5dive wallet freeze [--reason="<why>"]   anyone can stop every payment

  The owner only (the app's Vault, or their own shell; refused from a seat):
  sudo 5dive wallet create [--name="<name>"]
  sudo 5dive wallet caps [--per-payment=<usd>] [--per-day=<usd>] [--ask=on|off] [--name="<name>"]
  sudo 5dive wallet approve <id> | decline <id>
  sudo 5dive wallet unfreeze

  Fund it by sending USDC and a little SOL (for network fees, about 0.01) to its
  address. Keep in it only what you would let your agents spend.
USAGE
}

cmd_wallet() {
  local sub="${1:-show}"; [[ $# -gt 0 ]] && shift
  case "$sub" in
    -h|--help|help) _wallet_usage; return 0 ;;
    show|create|caps|pay|approve|decline|freeze|unfreeze) ;;
    *) fail "$E_USAGE" "unknown wallet command: $sub (show|pay|freeze|create|caps|approve|decline|unfreeze)" ;;
  esac
  local -a args=()
  local a
  for a in "$@"; do
    case "$a" in
      --json) ;;
      --to=*|--usd=*|--for=*|--name=*|--reason=*|--per-payment=*|--per-day=*|--ask=*) args+=("$a") ;;
      --*) fail "$E_USAGE" "unknown flag: $a" ;;
      *)
        [[ "$sub" == approve || "$sub" == decline ]] && [[ "$a" =~ ^[0-9a-f]{10}$ ]] && (( ${#args[@]} == 0 )) \
          || fail "$E_USAGE" "unexpected '$a' (see: 5dive wallet --help)"
        args+=("--id=$a") ;;
    esac
  done
  if [[ "$sub" == approve || "$sub" == decline ]] && (( ${#args[@]} != 1 )); then
    fail "$E_USAGE" "usage: sudo 5dive wallet $sub <id>"
  fi
  require_root wallet "$sub"
  command -v python3 >/dev/null 2>&1 || fail "$E_NOT_INSTALLED" "python3 is missing on this box"
  local seat caller; seat=$(_people_caller_seat)
  if [[ -z "$seat" ]]; then caller=owner; else caller="seat:${seat}"; fi
  local dir="$WALLET_DIR_DEFAULT" out rc=0
  install -d -m 700 -o root -g root "$dir" 2>/dev/null || true
  # Writers take the lock; a payment holds it while it confirms (up to a minute).
  # `show` reads without it: every state file is replaced whole (os.replace), so
  # the Vault never waits behind a payment.
  if [[ "$sub" != show ]]; then
    exec 8>"$dir/.lock"
    flock -w 120 8 || fail "$E_TIMEOUT" "another wallet command is still running"
  fi
  out=$(python3 -I -c "$(_wallet_py)" "$sub" "--dir=$dir" "--caller=$caller" "${args[@]}") || rc=$?
  [[ "$sub" != show ]] && exec 8>&-
  _wallet_answer "$sub" "$rc" "$out"
}

# One JSON line from the python in, the CLI's own envelope or prose out.
_wallet_answer() {  # <sub> <rc> <json>
  local sub="$1" rc="$2" out="$3" err
  if (( rc != 0 )); then
    err=$(jq -r '.error // empty' <<<"$out" 2>/dev/null)
    [[ -n "$err" ]] || err="the wallet stopped unexpectedly (exit $rc)"
    if (( JSON_MODE )); then
      jq -c --argjson rc "$rc" '{ok:false, error:.error, code:.code, exit:$rc}' <<<"$out" 2>/dev/null \
        || printf '{"ok":false,"error":"the wallet stopped unexpectedly","exit":%d}\n' "$rc"
      mark_reported; exit "$rc"
    fi
    fail "$rc" "$err"
  fi
  if (( JSON_MODE )); then
    jq -c '{ok:true, data:.}' <<<"$out"; return 0
  fi
  case "$sub" in
    pay|approve) jq -r '"OK — \(.status): \(.usd) USDC to \(.to) (\(.sig))"' <<<"$out" ;;
    decline) jq -r '"OK — declined \(.id)"' <<<"$out" ;;
    *) jq -r 'if .exists == false then "No wallet on this box yet. The owner adds one in the app (Vault > Add a wallet)." else
        "\(.name)\(if .frozen then " (FROZEN)" else "" end)\n  address: \(.address)\n  balance: \(.usdc // "?") USDC, \(.sol // "?") SOL\(if .balanceError then " (\(.balanceError))" else "" end)\n  caps: \(.perPayment) USDC a payment, \(.perDay) a day (\(.spentToday) spent today); ask: \(if .ask then "every payment" else "off" end)" +
        (if (.pending | length) > 0 then "\n  waiting for the owner:" + ([.pending[] | "\n    \(.id)  \(.usd) USDC to \(.to) for \"\(.for)\""] | add) else "" end) +
        (if (.recent | length) > 0 then "\n  last payments:" + ([.recent[] | "\n    \(.status)  \(.usd) USDC to \(.to) for \"\(.for)\""] | add) else "" end) end' <<<"$out" ;;
  esac
}

_wallet_py() {
  cat <<'PY'
# DIVE-10565 — the box's wallet: a Solana USDC signer behind the owner's guard.
# Embedded into the bundle by src/cmd_wallet.sh (WALLET_PY) and run as
# `python3 -I -c "$WALLET_PY" <op> --dir=<wallet dir> --caller=<owner|seat> ...`.
# stdlib only. The key never leaves its file: openssl signs, reading it there.
#
# Every guard line is tagged `@check NAME`. tests/wallet_guard_unit.sh switches
# each one off in turn (`if X:` -> `if False and (X):`) and requires the arms
# tagged [NAME] to go red (wiki: a-wallet-guard-is-proven-by-switching-each-check-off).
import base64, datetime, hashlib, json, os, re, subprocess, sys, tempfile, time, urllib.request

USDC = 'EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v'
TOKEN = 'TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA'
TOKEN_2022 = 'TokenzQdBNbLqP5VEhdkAS6EPFLC1PHnBqCXEpPxuEb'
ATA_PROG = 'ATokenGPvbdGVxr1b2hvZbsiqW5xWH25efTNsLJA8knL'
SYSTEM = '11111111111111111111111111111111'
BUDGET = 'ComputeBudget111111111111111111111111111111'
RPC_DEFAULT = 'https://api.mainnet-beta.solana.com'
DECIMALS = 6
CU_LIMIT = 80000
CU_PRICE = 20000                 # micro-lamports per CU: 0.0000016 SOL at the limit
CU_PRICE_MAX = 200000
FEE_FLOOR = 20000                # lamports kept for one signature + priority fee
ATA_RENT = 2039280               # lamports to open the recipient's USDC account
ASK_TTL = 1800
DEFAULTS = {'perPayment': 5_000_000, 'perDay': 20_000_000, 'ask': True}
E_USAGE, E_VALIDATION, E_NOT_FOUND, E_CONFLICT, E_PERMISSION, E_ASK = 2, 3, 4, 5, 10, 73

class Refuse(Exception):
    def __init__(self, rc, code, msg):
        super().__init__(msg); self.rc, self.code, self.msg = rc, code, msg

# ---- base58 and keys --------------------------------------------------------
B58 = '123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz'
def b58e(b):
    n = int.from_bytes(b, 'big'); s = ''
    while n: n, r = divmod(n, 58); s = B58[r] + s
    return '1' * (len(b) - len(b.lstrip(b'\0'))) + s
def b58d(s):
    if not isinstance(s, str) or not s or any(c not in B58 for c in s): raise ValueError('not base58')
    n = 0
    for c in s: n = n * 58 + B58.index(c)
    raw = n.to_bytes((n.bit_length() + 7) // 8, 'big') if n else b''
    return b'\0' * (len(s) - len(s.lstrip('1'))) + raw
def pubkey(s):
    b = b58d(s)
    if len(b) != 32: raise ValueError('not 32 bytes')
    return b

P = 2**255 - 19
D = (-121665 * pow(121666, P - 2, P)) % P
def on_curve(b):
    y = int.from_bytes(b, 'little') & ((1 << 255) - 1)
    if y >= P: return False
    u, v = (y * y - 1) % P, (D * y * y + 1) % P
    x2 = u * pow(v, P - 2, P) % P
    if x2 == 0: return True
    x = pow(x2, (P + 3) // 8, P)
    if (x * x - x2) % P != 0:
        x = x * pow(2, (P - 1) // 4, P) % P
    return (x * x - x2) % P == 0
def pda(seeds, program):
    for bump in range(255, -1, -1):
        h = hashlib.sha256(b''.join(seeds) + bytes([bump]) + program + b'ProgramDerivedAddress').digest()
        if not on_curve(h): return h
    raise ValueError('no program address')
def ata(owner, mint=None):
    return pda([owner, pubkey(TOKEN), mint or pubkey(USDC)], pubkey(ATA_PROG))

def key_path(d): return os.path.join(d, 'key.pem')
def key_address(d):
    der = subprocess.run(['openssl', 'pkey', '-in', key_path(d), '-pubout', '-outform', 'DER'], stdin=subprocess.DEVNULL,
                         capture_output=True, check=True).stdout
    return b58e(der[-32:])
def sign(d, msg):
    # openssl signs ed25519 in one shot and needs a real file to size it, not a pipe.
    # The message is public (it goes on chain); only the key is secret, and it stays in its file.
    fd, path = tempfile.mkstemp(dir=d, prefix='.msg.')
    try:
        with os.fdopen(fd, 'wb') as f: f.write(msg)
        sig = subprocess.run(['openssl', 'pkeyutl', '-sign', '-rawin', '-inkey', key_path(d), '-in', path],
                             capture_output=True, check=True, stdin=subprocess.DEVNULL).stdout
    finally:
        os.unlink(path)
    if len(sig) != 64: raise Refuse(1, 'sign_failed', 'the signer did not sign')
    return sig

# ---- the one transaction shape this signer builds ---------------------------
def cu16(n):
    out = b''
    while True:
        b = n & 0x7f; n >>= 7
        if n: out += bytes([b | 0x80])
        else: return out + bytes([b])
def rd16(m, i):
    n = s = 0
    while True:
        b = m[i]; i += 1; n |= (b & 0x7f) << s; s += 7
        if not b & 0x80: return n, i

def build_message(own, to, micro, blockhash):
    o, t = pubkey(own), pubkey(to)
    keys = [o, ata(o), ata(t), t, pubkey(USDC), pubkey(SYSTEM), pubkey(TOKEN), pubkey(ATA_PROG), pubkey(BUDGET)]
    ix = [
        (8, [], bytes([2]) + CU_LIMIT.to_bytes(4, 'little')),
        (8, [], bytes([3]) + CU_PRICE.to_bytes(8, 'little')),
        (7, [0, 2, 3, 4, 5, 6], bytes([1])),                       # create the recipient's account if missing
        (6, [1, 4, 2, 0], bytes([12]) + micro.to_bytes(8, 'little') + bytes([DECIMALS])),
    ]
    m = bytes([1, 0, 6]) + cu16(len(keys)) + b''.join(keys) + pubkey(blockhash) + cu16(len(ix))
    for prog, accts, data in ix:
        m += bytes([prog]) + cu16(len(accts)) + bytes(accts) + cu16(len(data)) + data
    return m

def check_message(m, own, to, micro):
    """Decode what is about to be signed and refuse anything but the one shape asked for."""
    o, t = pubkey(own), pubkey(to)
    if m[0] & 0x80: raise Refuse(1, 'tx_shape', 'not a legacy transaction')
    nsig, i = m[0], 3
    n, i = rd16(m, i)
    keys = [m[i + 32 * k: i + 32 * (k + 1)] for k in range(n)]; i += 32 * n + 32
    if nsig != 1 or keys[0] != o:  # @check tx_signer
        raise Refuse(1, 'tx_signer', 'the transaction wants a signer other than this wallet')
    allowed = {pubkey(TOKEN), pubkey(ATA_PROG), pubkey(BUDGET)}
    nix, i = rd16(m, i); transfers = 0
    for _ in range(nix):
        prog = keys[m[i]]; i += 1
        na, i = rd16(m, i); acc = [keys[a] for a in m[i:i + na]]; i += na
        nd, i = rd16(m, i); data = m[i:i + nd]; i += nd
        if prog not in allowed:  # @check tx_program
            raise Refuse(1, 'tx_program', 'the transaction calls a program this wallet never uses')
        if prog == pubkey(BUDGET):
            if data[:1] == b'\x03' and int.from_bytes(data[1:9], 'little') > CU_PRICE_MAX:  # @check tx_fee
                raise Refuse(1, 'tx_fee', 'the priority fee is over the cap')
        elif prog == pubkey(ATA_PROG):
            if data != b'\x01' or acc[0] != o or acc[2] != t or acc[3] != pubkey(USDC):  # @check tx_open
                raise Refuse(1, 'tx_open', 'the account it opens is not the recipient\'s USDC account')
        else:
            if data[:1] != b'\x0c':  # @check tx_token_op
                raise Refuse(1, 'tx_token_op', 'a token instruction other than one transfer')
            amount = int.from_bytes(data[1:9], 'little')
            if amount != micro or data[9:10] != bytes([DECIMALS]):  # @check tx_amount
                raise Refuse(1, 'tx_amount', 'the transfer amount is not the one asked for')
            if acc[0] != ata(o) or acc[1] != pubkey(USDC) or acc[2] != ata(t) or acc[3] != o:  # @check tx_accounts
                raise Refuse(1, 'tx_accounts', 'the transfer moves other money or to another account')
            transfers += 1
    if transfers != 1:  # @check tx_one_transfer
        raise Refuse(1, 'tx_one_transfer', 'the transaction must hold exactly one transfer')
    return True

# ---- chain ------------------------------------------------------------------
def rpc(pol, method, params):
    body = json.dumps({'jsonrpc': '2.0', 'id': 1, 'method': method, 'params': params}).encode()
    req = urllib.request.Request(pol.get('rpc') or RPC_DEFAULT, body, {'Content-Type': 'application/json'})
    with urllib.request.urlopen(req, timeout=20) as r:
        out = json.load(r)
    if 'error' in out: raise Refuse(1, 'rpc', 'the Solana network answered: %s' % out['error'].get('message', 'error'))
    return out['result']
def balances(pol, own):
    sol = rpc(pol, 'getBalance', [own, {'commitment': 'confirmed'}])['value']
    acc = rpc(pol, 'getAccountInfo', [b58e(ata(pubkey(own))), {'encoding': 'base64', 'commitment': 'confirmed'}])['value']
    usdc = int.from_bytes(base64.b64decode(acc['data'][0])[64:72], 'little') if acc else 0
    return sol, usdc
def account_exists(pol, addr):
    return rpc(pol, 'getAccountInfo', [addr, {'encoding': 'base64', 'commitment': 'confirmed'}])['value'] is not None

def recipient_guard(pol, to):
    """The address must be a wallet someone signs for. The signer pays ata(to): given a USDC account (invoices and
    deposit pages often show one), ata(that) is an account no key can ever move, and the money is gone."""
    acc = rpc(pol, 'getAccountInfo', [to, {'encoding': 'base64', 'commitment': 'confirmed'}])['value']
    owner = acc.get('owner') if acc is not None else None
    if owner in (TOKEN, TOKEN_2022):  # @check recipient_kind
        data = base64.b64decode((acc.get('data') or [''])[0] or '')
        # Only a token ACCOUNT names its wallet (bytes 32-64; 165 bytes, or a Token-2022 account whose type byte says 2).
        # A mint is 82 bytes and those bytes are not a wallet: no hint there.
        is_acct = len(data) == 165 or (len(data) > 165 and data[165] == 2)
        hint = ' (it belongs to the wallet %s: pay that)' % b58e(data[32:64]) if is_acct else ''
        raise Refuse(E_VALIDATION, 'recipient_is_token_account', 'that address is a token account, not a wallet%s. Paying it would lose the money.' % hint)
    if (acc is not None and owner != SYSTEM) or (acc is None and not on_curve(pubkey(to))):  # @check recipient_wallet
        raise Refuse(E_VALIDATION, 'recipient_not_wallet', 'that address is not a wallet anyone signs for (a program owns it, or no key can). Paying it would lose the money.')

# ---- state ------------------------------------------------------------------
def load(path, dflt):
    try:
        with open(path) as f: return json.load(f)
    except FileNotFoundError: return dflt
def save(path, obj):
    tmp = path + '.tmp'
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, 'w') as f: json.dump(obj, f)
    os.replace(tmp, path)
def policy(d): return {**DEFAULTS, **load(os.path.join(d, 'policy.json'), {})}
def ledger(d): return load(os.path.join(d, 'ledger.json'), [])
def now(): return int(os.environ.get('WALLET_NOW') or time.time())
def day(ts): return datetime.datetime.fromtimestamp(ts, datetime.timezone.utc).strftime('%Y-%m-%d')
def spent_today(led, t):
    return sum(p['micro'] for p in led if p['status'] in ('sent', 'sending', 'unconfirmed') and day(p.get('sentAt', p['at'])) == day(t))
def usd(micro): return ('%d.%06d' % divmod(micro, 10**6)).rstrip('0').rstrip('.') if micro % 10**6 else str(micro // 10**6)
def parse_usd(s):
    if not isinstance(s, str) or not re.fullmatch(r'\d{1,9}(\.\d{1,6})?', s): return None
    a, _, b = s.partition('.'); return int(a) * 10**6 + int((b + '000000')[:6])

# ---- the guard --------------------------------------------------------------
def guard(pol, led, own, req, t, approved=False):
    """Refusals that need no network. Raises Refuse; returns None when the payment may go."""
    micro = req.get('micro')
    if not isinstance(micro, int) or micro <= 0:  # @check amount
        raise Refuse(E_VALIDATION, 'amount', 'the amount must be more than 0 USDC, at most 6 decimals')
    if pol.get('frozen'):  # @check frozen
        raise Refuse(E_PERMISSION, 'frozen', 'the wallet is frozen; only the owner can unfreeze it')
    try: to = pubkey(req.get('to'))
    except ValueError: to = None
    if to is None:  # @check address
        raise Refuse(E_VALIDATION, 'address', 'that is not a Solana address')
    if to == pubkey(own) or to == ata(pubkey(own)):  # @check not_self
        raise Refuse(E_VALIDATION, 'not_self', 'that is this wallet\'s own address')
    if micro > pol['perPayment']:  # @check per_payment
        raise Refuse(E_PERMISSION, 'per_payment', 'over the owner\'s cap of %s USDC per payment' % usd(pol['perPayment']))
    if spent_today(led, t) + micro > pol['perDay']:  # @check per_day
        raise Refuse(E_PERMISSION, 'per_day', 'over the owner\'s cap of %s USDC a day (%s spent today, UTC)' % (usd(pol['perDay']), usd(spent_today(led, t))))
    if pol['ask'] and not approved:  # @check ask
        raise Refuse(E_ASK, 'ask', 'the owner approves each payment')
    return None

def chain_guard(pol, own, to, micro, sol, usdc, dest_exists):
    need = FEE_FLOOR + (0 if dest_exists else ATA_RENT)
    if sol < need:  # @check gas
        raise Refuse(E_PERMISSION, 'gas', 'not enough SOL for the network fee: the wallet needs %d lamports, holds %d' % (need, sol))
    if usdc < micro:  # @check funds
        raise Refuse(E_PERMISSION, 'funds', 'not enough USDC: %s held, %s asked' % (usd(usdc), usd(micro)))

def send(d, pol, own, p):
    recipient_guard(pol, p['to'])   # again at send: an approve reaches here, and an account can change in 30 minutes
    sol, usdc = balances(pol, own)
    dest_exists = account_exists(pol, b58e(ata(pubkey(p['to']))))
    chain_guard(pol, own, p['to'], p['micro'], sol, usdc, dest_exists)
    bh = rpc(pol, 'getLatestBlockhash', [{'commitment': 'confirmed'}])['value']['blockhash']
    m = build_message(own, p['to'], p['micro'], bh)
    check_message(m, own, p['to'], p['micro'])
    tx = cu16(1) + sign(d, m) + m
    b64 = base64.b64encode(tx).decode()
    sim = rpc(pol, 'simulateTransaction', [b64, {'encoding': 'base64', 'commitment': 'confirmed',
          'accounts': {'encoding': 'base64', 'addresses': [b58e(ata(pubkey(own)))]}}])['value']
    if sim.get('err') is not None:
        raise Refuse(1, 'simulate', 'the network would refuse this payment: %s' % json.dumps(sim['err']))
    after = int.from_bytes(base64.b64decode(sim['accounts'][0]['data'][0])[64:72], 'little')
    if usdc - after != p['micro']:  # @check sim_moves
        raise Refuse(1, 'sim_moves', 'the payment would move %s USDC, not %s' % (usd(usdc - after), usd(p['micro'])))
    return rpc(pol, 'sendTransaction', [b64, {'encoding': 'base64', 'preflightCommitment': 'confirmed'}])

def confirm(pol, sig, wait):
    end = time.time() + wait
    while True:
        st = rpc(pol, 'getSignatureStatuses', [[sig]])['value'][0]
        if st and st.get('err') is not None: return 'failed'
        if st and st.get('confirmationStatus') in ('confirmed', 'finalized'): return 'sent'
        if time.time() >= end: return 'unconfirmed'
        time.sleep(2)

# ---- verbs ------------------------------------------------------------------
def owner_only(caller, verb):
    if caller != 'owner':  # @check owner_only
        raise Refuse(E_PERMISSION, 'owner_only', 'only the owner can %s (from the app\'s Vault, or their own shell)' % verb)

def view(d, pol, led, own, t, chain=True):
    out = {'exists': True, 'name': pol.get('name') or 'Wallet', 'address': own, 'chain': 'solana', 'coin': 'USDC',
           'perPayment': usd(pol['perPayment']), 'perDay': usd(pol['perDay']), 'ask': bool(pol['ask']),
           'frozen': bool(pol.get('frozen')), 'frozenReason': pol.get('frozenReason'),
           'spentToday': usd(spent_today(led, t)), 'usdc': None, 'sol': None,
           'pending': [], 'recent': []}
    for p in led:
        if p['status'] == 'pending' and p['at'] + ASK_TTL < t: p['status'] = 'expired'
    out['pending'] = [{k: p.get(k) for k in ('id', 'to', 'for', 'by', 'at')} | {'usd': usd(p['micro'])} for p in led if p['status'] == 'pending']
    out['recent'] = [{k: p.get(k) for k in ('id', 'to', 'for', 'by', 'at', 'status', 'sig')} | {'usd': usd(p['micro'])}
                     for p in reversed(led) if p['status'] != 'pending'][:5]
    if chain:
        try:
            sol, usdc = balances(pol, own); out['usdc'], out['sol'] = usd(usdc), '%.4f' % (sol / 1e9)
        except Exception as e:
            out['balanceError'] = 'could not read the balance: %s' % (getattr(e, 'msg', None) or type(e).__name__)
    return out

def run(argv):
    op, args = argv[0], dict(a[2:].split('=', 1) for a in argv[1:] if a.startswith('--') and '=' in a)
    d, caller, t = args['dir'], args.get('caller', ''), now()
    pol_path, led_path = os.path.join(d, 'policy.json'), os.path.join(d, 'ledger.json')
    exists = os.path.exists(key_path(d))
    if op == 'create':
        owner_only(caller, 'make the wallet')
        if exists: raise Refuse(E_CONFLICT, 'exists', 'this box already has a wallet')
        name = args.get('name') or 'Wallet'
        if not re.fullmatch(r'[\w .\'-]{1,40}', name): raise Refuse(E_VALIDATION, 'name', 'a name is 1-40 letters, digits, spaces')
        os.makedirs(d, mode=0o700, exist_ok=True)
        tmp = os.path.join(d, '.key.%d' % os.getpid())
        old = os.umask(0o077)
        try:
            subprocess.run(['openssl', 'genpkey', '-algorithm', 'ed25519', '-out', tmp], check=True, capture_output=True, stdin=subprocess.DEVNULL)
            os.chmod(tmp, 0o400)
            os.link(tmp, key_path(d))      # fails if a key is already there: never overwrite one
        finally:
            os.umask(old)
            if os.path.exists(tmp): os.unlink(tmp)
        save(pol_path, {**DEFAULTS, 'name': name})
        return view(d, policy(d), [], key_address(d), t, chain=False)
    if not exists:
        if op == 'show': return {'exists': False}
        raise Refuse(E_NOT_FOUND, 'no_wallet', 'this box has no wallet yet; the owner adds one in the app\'s Vault')
    pol, led, own = policy(d), ledger(d), key_address(d)
    if op == 'show':
        return view(d, pol, led, own, t, chain=args.get('chain') != 'no')
    if op == 'caps':
        owner_only(caller, 'change the caps')
        for k, a in (('perPayment', 'per-payment'), ('perDay', 'per-day')):
            if a in args:
                v = parse_usd(args[a])
                if not v: raise Refuse(E_VALIDATION, 'cap', '--%s takes an amount in USDC, more than 0' % a)
                pol[k] = v
        if 'ask' in args:
            if args['ask'] not in ('on', 'off'): raise Refuse(E_VALIDATION, 'ask', '--ask is on or off')
            pol['ask'] = args['ask'] == 'on'
        if 'name' in args:
            if not re.fullmatch(r'[\w .\'-]{1,40}', args['name']): raise Refuse(E_VALIDATION, 'name', 'a name is 1-40 letters, digits, spaces')
            pol['name'] = args['name']
        save(pol_path, pol); return view(d, pol, led, own, t, chain=False)
    if op == 'freeze':
        pol['frozen'], pol['frozenReason'] = True, (args.get('reason') or '')[:200] or None
        save(pol_path, pol); return view(d, pol, led, own, t, chain=False)
    if op == 'unfreeze':
        owner_only(caller, 'unfreeze the wallet')
        pol['frozen'], pol['frozenReason'] = False, None
        save(pol_path, pol); return view(d, pol, led, own, t, chain=False)
    if op == 'pay':
        # The owner reads --for in the app and on a terminal (`wallet show`): no control characters.
        why = re.sub(r'[\x00-\x1f\x7f-\x9f]', ' ', args.get('for') or '').strip()
        if not why: raise Refuse(E_USAGE, 'for', '--for="<what it pays for>" is required: the owner reads it')
        p = {'id': hashlib.sha256(os.urandom(16)).hexdigest()[:10], 'to': args.get('to', ''), 'micro': parse_usd(args.get('usd', '')),
             'for': why[:200], 'by': caller, 'at': t, 'status': 'pending'}
        try:
            guard(pol, led, own, p, t, approved=False); asked = False
        except Refuse as r:
            if r.code != 'ask': raise
            asked = True
        recipient_guard(pol, p['to'])   # before an ask is filed: the owner never sees one the signer would refuse
        if asked:
            led.append(p); save(led_path, led)
            raise Refuse(E_ASK, 'ask', 'asked the owner: pay %s USDC to %s for "%s". It goes out once they approve it in the app (Vault > Wallet), within 30 minutes. Ask id %s.' % (usd(p['micro']), p['to'], p['for'], p['id']))
        return deliver(d, pol, led, led_path, own, p, t, int(args.get('wait', 60)))
    if op in ('approve', 'decline'):
        owner_only(caller, '%s a payment' % op)
        p = next((x for x in led if x['id'] == args.get('id')), None)
        if not p: raise Refuse(E_NOT_FOUND, 'ask_id', 'no ask with that id')
        if p['status'] != 'pending' or p['at'] + ASK_TTL < t:
            raise Refuse(E_CONFLICT, 'ask_state', 'that ask is no longer waiting (%s)' % ('expired' if p['status'] == 'pending' else p['status']))
        if op == 'decline':
            p['status'] = 'declined'; save(led_path, led); return {'id': p['id'], 'status': 'declined'}
        guard(pol, [x for x in led if x is not p], own, p, t, approved=True)
        return deliver(d, pol, led, led_path, own, p, t, int(args.get('wait', 60)))
    raise Refuse(E_USAGE, 'op', 'unknown wallet command: %s' % op)

def deliver(d, pol, led, led_path, own, p, t, wait):
    if p not in led: led.append(p)
    p['status'], p['sentAt'] = 'sending', t; save(led_path, led)   # counts toward the day before it leaves
    try:
        p['sig'] = send(d, pol, own, p)
    except Refuse as r:
        p['status'], p['error'] = 'failed', r.msg; save(led_path, led); raise
    except Exception as e:
        p['status'], p['error'] = 'unconfirmed', type(e).__name__; save(led_path, led); raise
    p['status'] = confirm(pol, p['sig'], wait); save(led_path, led)
    return {'id': p['id'], 'status': p['status'], 'sig': p['sig'], 'usd': usd(p['micro']), 'to': p['to']}

if __name__ == '__main__':
    try:
        print(json.dumps(run(sys.argv[1:])))
    except Refuse as r:
        print(json.dumps({'error': r.msg, 'code': r.code})); sys.exit(r.rc)
PY
}
