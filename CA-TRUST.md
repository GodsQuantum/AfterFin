# Supplemental public trust anchors for legacy iOS

Only used by AfterFin's isolated SSL hostname and chain validation when platform trust fails. Neither root is installed in the system store. Trust must evaluate successfully.

| Certificate | DER SHA-256 | Official source |
| --- | --- | --- |
| GTS Root R4 | 349dfa4058c5e263123b398ae795573c4e1313c83fe68f93556cd5e8031b3c7d | https://pki.goog/repository/ (distribution: Mozilla CA bundle) |
| ISRG Root X1 | 96bcec06264976f37460779acf28c5a7cfe8a3c0aae11a8ffcee05c0bddf08c6 | https://letsencrypt.org/certificates/ |

Certificate fingerprints are checked in the IPA regression tests.
