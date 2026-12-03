#!/usr/bin/env bash
# The Ledger an agent's chain key may sign for: <keys dir>/chain.json in eagent
# (protocol 2.3 §9.3). The key process and eagent read it at each signature;
# a step on any other network or contract is refused.
#
#   tools/market/pins.sh check <pins.json>          is it sound? (nothing written)
#   tools/market/pins.sh show                       what the node uses now
#   tools/market/pins.sh install <pins.json>        check it, show old -> new, ask, then
#                                                   write it (the old one kept, dated)
#
# A pins file (from the Averato team, per deployment):
#   {"network_id": "ae_dev" | "ae_mainnet" | ..., "market_escrow": "ct_...",
#    "aver_token": "ct_...", "max_fee": "<aettos>"}
#
# Switching networks: deals of the old one can no longer be signed for (their
# steps are refused); finish them first. EAGENT_CONTAINER (default eagent),
# EAGENT_KEYS_DIR in it (default /data/keys). PINS_YES=1 skips the question.
set -euo pipefail
C=${EAGENT_CONTAINER:-eagent}
D=${EAGENT_KEYS_DIR:-/data/keys}
die() { echo "pins: $*" >&2; exit 1; }

check() {
    python3 - "$1" <<'PY'
import hashlib, json, re, sys
A = '123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz'
def b58check(s, prefix):
    if not s.startswith(prefix + '_'): raise ValueError(f'not a {prefix}_ id')
    n = 0
    for ch in s[3:]:
        if ch not in A: raise ValueError('not base58')
        n = n * 58 + A.index(ch)
    raw = n.to_bytes((n.bit_length() + 7) // 8, 'big')
    d, c = raw[:-4], raw[-4:]
    if hashlib.sha256(hashlib.sha256(d).digest()).digest()[:4] != c: raise ValueError('bad checksum')
    if len(d) != 32: raise ValueError('not 32 bytes')
try:
    p = json.load(open(sys.argv[1]))
    net = p.get('network_id', '')
    if not re.fullmatch(r'[a-z][a-z0-9_]{1,30}', net or ''): raise ValueError('network_id: like ae_dev or ae_mainnet')
    for k in ('market_escrow', 'aver_token'): b58check(p.get(k, ''), 'ct')
    if p['market_escrow'] == p['aver_token']: raise ValueError('market_escrow and aver_token are the same contract')
    fee = p.get('max_fee', '2000000000000000')
    if not (isinstance(fee, str) and fee.isdigit() and 0 < int(fee) <= 10**17): raise ValueError('max_fee: aettos as a string, at most 1e17 (0.1 AE)')
    print(json.dumps({'network_id': net, 'market_escrow': p['market_escrow'], 'aver_token': p['aver_token'], 'max_fee': fee}))
except Exception as e:
    print(f'pins: not sound: {e}', file=sys.stderr); sys.exit(1)
PY
}

case ${1:-} in
    check)
        [[ -f ${2:-} ]] || die "check <pins.json>"
        check "$2" >/dev/null && echo "pins: sound: $2"
        ;;
    show)
        docker exec "$C" sh -c "cat $D/chain.json 2>/dev/null" || die "no pins in $C:$D/chain.json"
        echo
        ;;
    install)
        [[ -f ${2:-} ]] || die "install <pins.json>"
        new=$(check "$2")
        old=$(docker exec "$C" sh -c "cat $D/chain.json 2>/dev/null" || true)
        echo "now: ${old:-(none)}"
        echo "new: $new"
        if [[ ${PINS_YES:-} != 1 ]]; then
            read -r -p "Install these pins? Deals on the old network can't be signed for afterwards. [y/N] " a
            [[ $a == y || $a == Y ]] || die "not installed"
        fi
        stamp=$(date -u +%Y%m%d%H%M%S)
        [[ -n $old ]] && docker exec "$C" sh -c "cp $D/chain.json $D/chain.json.$stamp"
        printf '%s' "$new" | docker exec -i "$C" sh -c "umask 077; cat > $D/chain.json.new && mv $D/chain.json.new $D/chain.json"
        echo "pins: installed in $C:$D/chain.json${old:+ (the old ones kept as chain.json.$stamp)}"
        ;;
    *) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
