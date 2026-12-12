# MLS key schedule fixture

`schedule-004f.json` is the two-epoch suite 79 entry of the
[OpenMLS reference file](https://github.com/openmls/openmls/blob/b792393d8a710632c42cce2a6462d99cac48363c/openmls/test_vectors/key-schedule-pq.json)
(MIT, OpenMLS contributors). The original SHA-256 is
`924494125c0bc720f3cad84fc500651d92952e9a2fa15161e5aab36cc61c4a3d`.
Extract with `jq '.[]|select(.cipher_suite==79)|del(.epochs[].external_pub,.epochs[].exporter)'`.
The test independently computes the SHA-256 schedule from the supplied secrets.
It does not check the external public key, exporter output, KEM or signatures
against external vectors.

Run the commands in the lint workflow after `scripts/build-core-wasm.sh --check`,
passing `$(git rev-parse HEAD)` in place of the CI revision. Both senders and
the public validator use the same OpenMLS release. The native hash identifies
the test executable. This is a build compatibility check only. Independent
interoperability is open. [Draft 08](https://www.ietf.org/archive/id/draft-ietf-mls-pq-ciphersuites-08.html#section-3.1)
requests a different identifier, 0x0010. A codepoint change requires explicit
migration review.
