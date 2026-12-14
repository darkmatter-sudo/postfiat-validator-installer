| run | entry | charged requests/min | busy-second share | charge units/s (budget <= 100) | warned / requests | local balance mean / max (budget <= 1000) | source of balance | verdict |
|---|---|---|---|---|---|---|---|---|
| validator-run1-before-fix | 172.18.0.1 | 93.4 | 0.985 | 31.1 | 3813 / 6072 | 7786.3 / 8892 | measured (351 reads) | OVER |
| validator-run2-after-fix | 172.18.0.1 | 60.8 | 0.487 | 20.3 | 0 / 3954 | 27.7 / 31 | measured (350 reads) | WITHIN |
| sentry-run1-before-fix | 172.18.0.1 | 0.0 | 0.000 | 0.0 | 0 / 0 | 0 / 0 | model (no charged requests) | WITHIN |
| sentry-run2-after-fix | 172.18.0.1 | 0.0 | 0.000 | 0.0 | 0 / 0 | 0 / 0 | model (no charged requests) | WITHIN |
