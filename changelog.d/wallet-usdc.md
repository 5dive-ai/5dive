## Unreleased — feat(wallet): a USDC wallet your agents can pay from, behind your caps (DIVE-10565)

`5dive wallet` gives the box one wallet on Solana that holds USDC. The key is made on the box and never leaves it: no command prints or exports it. An agent pays with `sudo 5dive wallet pay --to=<address> --usd=<amount> --for="<why>"`. Each payment is held to the owner's caps (5 USDC a payment and 20 a day by default) and, by default, waits for the owner's Approve in the app, which sends exactly that payment. Anyone can freeze the wallet; only the owner unfreezes it, changes the caps or approves.

The signer builds the one transaction it signs (one USDC transfer, opening the recipient's account if needed), decodes it again before signing, simulates it, and refuses unless exactly that amount leaves. It pays wallets only: an address that is a token account (as invoices and exchange deposit pages often show) or that no key signs for is refused before any ask is filed, because money sent there is lost. `tests/wallet_guard_unit.sh` switches each of the 21 checks off in turn and requires its tests to go red.

Fund it by sending USDC and a little SOL for network fees to the address `5dive wallet` shows. Keep in it only what you would let your agents spend: like the Vault, it is not a wall against someone with a root shell on the box.
