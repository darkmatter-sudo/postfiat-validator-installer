# demo

Run `sudo pft-demo audit --json` hourly; see `demo/pft-demo.sh` and `CURRENT=1 BEHIND=0` in its output.

```bash
sudo pft-demo audit --json
sudo pft-demo apply --yes            # changes things
DEMO_DIR=/tmp/x pft-demo version
sudo ./install.sh --pull
cd demo && bash pft-demo.sh audit
systemctl list-timers pft-demo.timer
```

```
DEMO_DIR=/var/lib/pft-demo
```

```yaml
not_checked: pft-demo bogus --nope
```
