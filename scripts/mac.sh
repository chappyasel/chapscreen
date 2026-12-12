#!/bin/zsh
# Deploy and run chapscreen on each of your Macs. Run it from the Mac you build on.
#
#   scripts/mac.sh <mac> deploy   build, copy the helper over, install the Hammerspoon module, restart
#   scripts/mac.sh <mac> start    start it, and start it whenever Hammerspoon opens
#   scripts/mac.sh <mac> stop     stop it and keep it stopped until start
#   scripts/mac.sh <mac> status
#   scripts/mac.sh <mac> logs     tail the log
#   scripts/mac.sh <mac> serve    publish it over HTTPS on the tailnet with tailscale serve
#   scripts/mac.sh list           the Macs it knows
#   scripts/mac.sh macs           send that list (macs.json) to every Mac's page
#   scripts/mac.sh check          stream 2 s of the small stream from every Mac; one line each, exit 1 if any fail
#
# The Macs come from config.json (config.example.json documents it): $CHAPSCREEN_CONFIG, else
# config.json at the repo root, else ~/.config/chapscreen/config.json. <mac> is a Mac's key, label
# or name there, in any case. Deploy copies the config to the Mac, so `peek` works there too.
#
# Each Mac's Hammerspoon runs the helper (scripts/hammerspoon/chapscreen.lua), so it inherits
# Hammerspoon's Screen Recording and Accessibility permissions. A process started over plain SSH
# has neither. The helper only captures while a phone is connected.
set -euo pipefail
cd "${0:A:h}/.."

config=${CHAPSCREEN_CONFIG:-}
for f in $PWD/config.json ~/.config/chapscreen/config.json; do
  [[ -z $config && -f $f ]] && config=$f
done
[[ -n $config ]] || { print -u2 "No config.json: copy config.example.json to ~/.config/chapscreen/config.json and list your Macs."; exit 2; }
# The config with its defaults filled in: tailnet, macs, accounts, launch_agent and build.
conf=$(mktemp)
trap 'rm -f $conf' EXIT
/usr/bin/python3 - "$config" > $conf <<'PY'
import json, os, shutil, subprocess, sys
c = json.load(open(sys.argv[1]))
macs = c.get("macs")
if macs is None:
    # "hosts": a hosts file, or a list of them where the first one present wins.
    hosts = c.get("hosts") or []
    for h in [hosts] if isinstance(hosts, str) else hosts:
        if os.path.isfile(os.path.expanduser(h)):
            macs = json.load(open(os.path.expanduser(h)))
            break
if not macs:
    sys.exit("%s lists no Macs: add \"macs\", or \"hosts\" naming a file that exists." % sys.argv[1])
tailnet = c.get("tailnet")
if not tailnet:
    # The tailnet's MagicDNS suffix, such as example.ts.net, from the Tailscale CLI.
    cli = shutil.which("tailscale") or "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
    try:
        s = json.loads(subprocess.run([cli, "status", "--json"], capture_output=True, text=True, timeout=10).stdout)
        tailnet = s.get("MagicDNSSuffix") or (s.get("CurrentTailnet") or {}).get("MagicDNSSuffix")
    except Exception:
        tailnet = None
if not tailnet:
    sys.exit("No tailnet name: set \"tailnet\" in %s, or install the tailscale CLI." % sys.argv[1])
json.dump({"tailnet": tailnet.strip("."), "macs": macs, "accounts": c.get("accounts") or {},
           "launch_agent": c.get("launch_agent") or "local.chapscreen", "build": c.get("build") or []}, sys.stdout)
PY
setting() { /usr/bin/python3 -c 'import json, sys; v = json.load(open(sys.argv[1]))[sys.argv[2]]; print("\n".join(v) if isinstance(v, list) else v)' $conf $1; }
tailnet=$(setting tailnet)
# A command the release build runs under, such as a wrapper that picks a less busy Mac.
build=(${(f)"$(setting build)"})

# The Macs as macs.json for the page and the app: label, URL and icon of each Mac.
# Each extra account in the config's "accounts" follows its Mac, at that Mac's tailnet name on its own HTTPS port.
macs_json() {
  /usr/bin/python3 - "$conf" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
hosts, tailnet, accounts = c["macs"], c["tailnet"], c["accounts"]
order = {"daily": 0}
macs = []
for k, h in hosts.items():
    if not h.get("tailscale"):
        continue
    role = h.get("role") or "worker"
    macs.append({"name": h.get("label") or h.get("name") or k, "url": "https://%s.%s/" % (h["tailscale"], tailnet),
                 "symbol": h.get("symbol") or "desktopcomputer", "role": role})
    for a in accounts.get(k, []):
        macs.append({"name": a["label"], "url": "https://%s.%s:%d/" % (h["tailscale"], tailnet, a["https_port"]),
                     "symbol": a.get("symbol") or "person.crop.rectangle", "role": role, "account": a["user"]})
print(json.dumps(sorted(macs, key=lambda m: order.get(m["role"], 1)), indent=2))
PY
}

# Prints "ssh_host ts_name key" for the Mac named $1, with "-" for ssh_host when it's this Mac.
resolve() {
  /usr/bin/python3 - "$conf" "$1" "$(scutil --get LocalHostName)" <<'PY'
import json, sys
hosts, want, here = json.load(open(sys.argv[1]))["macs"], sys.argv[2].lower(), sys.argv[3].lower()
def names(k, h):
    n = (h.get("name") or "").lower()
    return {k.lower(), (h.get("label") or "").lower(), n, n.removeprefix("the ")}
for k, h in hosts.items():
    if want in names(k, h) and h.get("tailscale"):
        hn = {n.lower() for n in h.get("hostnames", [])}
        local = here in hn if hn else here.startswith(k.lower())
        print("-" if local else h["ssh"], h["tailscale"], k); break
PY
}

# Prints "key label ssh_host url" for every Mac and every account, with "-" for ssh_host on this Mac
# and underscores for spaces in the label. An account's key is "<Mac key>/<user>", its ssh_host
# user@<tailnet name>, and its URL carries its HTTPS port.
each_mac() {
  /usr/bin/python3 - "$conf" "$(scutil --get LocalHostName)" <<'EOF'
import json, sys
c, here = json.load(open(sys.argv[1])), sys.argv[2].lower()
hosts, accounts, tailnet = c["macs"], c["accounts"], c["tailnet"]
for k, h in hosts.items():
    if not h.get("tailscale"):
        continue
    hn = {n.lower() for n in h.get("hostnames", [])}
    local = here in hn if hn else here.startswith(k.lower())
    name = "%s.%s" % (h["tailscale"], tailnet)
    print(k, (h.get("label") or k).replace(" ", "_"), "-" if local else h["ssh"], "https://%s" % name)
    for a in accounts.get(k, []):
        print("%s/%s" % (k, a["user"]), a["label"].replace(" ", "_"), "%s@%s" % (a["user"], name),
              "https://%s:%d" % (name, a["https_port"]))
EOF
}

# Writes macs.json into every Mac's page, so the page's and the app's Mac menus follow the config
# without a deploy. A Mac that doesn't answer is skipped and named.
send_macs() {
  local macs=$(mktemp) failed=0
  macs_json > $macs
  while read -r key label ssh url; do
    label=${label//_/ }
    if [[ $ssh == - ]]; then
      if mkdir -p ~/$dir/web && cp $macs ~/$dir/web/macs.json; then print "$label: sent"; else print "$label: failed"; failed=1; fi
    elif rsync -a --timeout=10 -e 'ssh -o BatchMode=yes -o ConnectTimeout=8' $macs $ssh:$dir/web/macs.json 2>/dev/null; then
      print "$label: sent"
    else
      print "$label: skipped, it doesn't answer"; failed=1
    fi
  done < <(each_mac)
  rm -f $macs
  return $failed
}

# Streams 2 seconds of each Mac's small stream through its tailnet URL, as the app's tiles do, and
# writes the result to ~/.local/state/chapscreen/check.json, each Mac's by its key, for a monitor to read.
check_all() {
  local out=~/.local/state/chapscreen/check.json node=${commands[node]:-$HOME/.local/bin/node} code probe
  mkdir -p ${out:h}
  each_mac | while read -r key label ssh url; do
    probe='{}'
    code=$(curl -s -o /dev/null -w '%{http_code}' -m 10 $url/ </dev/null)
    [[ $code == 200 ]] && probe=$($node scripts/probe.mjs "${url/https/wss}/ws?thumb=1" 2 /dev/null </dev/null 2>&1 | tail -1)
    print -r -- "$key"$'\t'"$label"$'\t'"$code"$'\t'"$probe"
  done | /usr/bin/python3 -c '
import json, sys, time, os
macs, bad = {}, 0
for line in sys.stdin:
    key, label, code, probe = line.rstrip("\n").split("\t", 3)
    label = label.replace("_", " ")
    try:
        p = json.loads(probe)
    except ValueError:
        p = {}
    frames = p.get("frames") or 0
    # With two accounts logged in, the one off the console answers but sends no video, as expected.
    away = p.get("onConsole") is False
    if code != "200":
        reason = "the page does not load (%s)" % ("no answer" if code == "000" else "HTTP " + code)
    elif not frames and not away:
        reason = "the page loads but no video comes back"
    else:
        reason = None
    bad += reason is not None
    macs[key] = {"label": label, "ok": reason is None, "reason": reason, "away": away, "frames": frames,
                 "first_frame_ms": p.get("firstFrameMs"), "rtt_ms": p.get("rttMs")}
    if reason is None and away:
        print("%-12s ok, not on screen (another account has it)" % label)
    elif reason is None:
        print("%-12s ok, %d frames, first in %s ms, %s ms round trip" % (label, frames, p.get("firstFrameMs"), p.get("rttMs")))
    else:
        print("%-12s FAIL: %s" % (label, reason))
path = sys.argv[1]
json.dump({"ts": time.time(), "macs": macs}, open(path + ".tmp", "w"), indent=1)
os.replace(path + ".tmp", path)
sys.exit(1 if bad else 0)
' $out
}

usage() { print -u2 "usage: scripts/mac.sh <mac>[/<account>] deploy|start|stop|status|logs|serve, or scripts/mac.sh list|macs|check"; exit 2; }
dir='Library/Caches/chapscreen'
[[ ${1:-} == list ]] && { macs_json; exit 0; }
[[ ${1:-} == macs ]] && { send_macs; exit; }
[[ ${1:-} == check ]] && { check_all; exit; }
[[ -n ${1:-} ]] || usage
# <mac>/<account> is another account on that Mac, from the config's "accounts".
account=
[[ $1 == */* ]] && account=${1#*/}
read -r ssh_host ts_name key <<< "$(resolve "${1%%/*}")"
[[ -n ${ts_name:-} ]] || { print -u2 "No Mac called ${1%%/*} in $config."; usage; }
[[ $ssh_host == - ]] && ssh_host=
origin=https://$ts_name.$tailnet
dir='Library/Caches/chapscreen'
hs=/Applications/Hammerspoon.app/Contents/Frameworks/hs/hs
port=${CHAPSCREEN_PORT:-8765}
if [[ -n $account ]]; then
  read -r port https_port <<< "$(/usr/bin/python3 -c '
import json, sys
for a in json.load(open(sys.argv[1]))["accounts"].get(sys.argv[2], []):
    if a["user"] == sys.argv[3]: print(a["port"], a["https_port"])' $conf $key $account)"
  [[ -n ${https_port:-} ]] || { print -u2 "No account $account for $key in $config."; exit 2; }
  # Your own login on the Mac publishes the account's port; the account itself runs the helper.
  owner_ssh=$ssh_host
  ssh_host=$account@$ts_name.$tailnet
  origin=https://$ts_name.$tailnet:$https_port
fi

# Run a shell command on the chosen Mac.
on_mac() {
  if [[ -n $ssh_host ]]; then ssh -o BatchMode=yes $ssh_host "$1"; else (cd ~ && zsh -c "$1"); fi
}

# An account has no Hammerspoon config, so a launch agent in its login session runs the helper and
# restarts it if it exits. It inherits nothing: macOS asks that account for Screen Recording and
# Accessibility the first time the helper runs while the account is on the screen.
agent=$(setting launch_agent)
install_account() {
  on_mac "mkdir -p $dir ~/Library/LaunchAgents"
  rsync -a -e 'ssh -o BatchMode=yes' .build/release/chapscreen web $ssh_host:$dir/
  local macs=$(mktemp) plist=$(mktemp)
  macs_json > $macs
  put $macs $dir/web/macs.json
  cat > $plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$agent</string>
  <key>ProgramArguments</key><array>
    <string>/Users/$account/$dir/chapscreen</string>
    <string>--port</string><string>$port</string>
    <string>--origin</string><string>$origin</string>
  </array>
  <key>WorkingDirectory</key><string>/Users/$account/$dir</string>
  <key>StandardOutPath</key><string>/Users/$account/$dir/chapscreen.log</string>
  <key>StandardErrorPath</key><string>/Users/$account/$dir/chapscreen.log</string>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>5</integer>
</dict></plist>
PLIST
  put $plist Library/LaunchAgents/$agent.plist
  rm -f $macs $plist
}

# Loads (or reloads) the account's launch agent into its login session.
start_account() {
  # bootout returns before the agent is gone, and bootstrap fails (error 5) until it is.
  on_mac "launchctl bootout gui/\$(id -u)/$agent 2>/dev/null; for i in 1 2 3 4 5 6 7 8 9 10; do launchctl print gui/\$(id -u)/$agent >/dev/null 2>&1 || break; sleep 0.5; done; launchctl bootstrap gui/\$(id -u) ~/Library/LaunchAgents/$agent.plist && echo started"
}

# Copy a local file to a path under the chosen Mac's home folder.
put() {
  if [[ -n $ssh_host ]]; then rsync -a -e 'ssh -o BatchMode=yes' "$1" "$ssh_host:$2"; else rsync -a "$1" ~/"$2"; fi
}

# Run Lua in the chosen Mac's Hammerspoon. `hs` hangs when Hammerspoon isn't running or is busy,
# so check first and give up after 20 seconds. Perl's alarm stands in for timeout, which plain SSH
# doesn't find on every Mac (Homebrew's PATH is missing there). hs reads stdin when it isn't a
# terminal, so give it /dev/null.
lua() {
  on_mac "if pgrep -xq Hammerspoon; then /usr/bin/perl -e 'alarm 20; exec @ARGV' $hs -c '$1' </dev/null || echo \"Hammerspoon did not answer (helper pid: \$(pgrep -x chapscreen || echo none)); restart Hammerspoon to load a new helper.\"; else echo 'Hammerspoon is not running; chapscreen starts when it opens.'; fi"
}

install() {
  on_mac "mkdir -p $dir ~/.hammerspoon"
  rsync_src=(.build/release/chapscreen web)
  if [[ -n $ssh_host ]]; then rsync -a $rsync_src $ssh_host:$dir/; else rsync -a $rsync_src ~/$dir/; fi
  local macs=$(mktemp)
  macs_json > $macs
  put $macs $dir/web/macs.json
  rm -f $macs
  local run=$(mktemp)
  # pkill clears a helper left over from a Hammerspoon config reload, which would hold the port.
  print -r -- "cd ~/$dir && pkill -x chapscreen; exec ./chapscreen --port $port --origin $origin >> chapscreen.log 2>&1" > $run
  put $run $dir/run.sh
  rm -f $run
  put scripts/hammerspoon/chapscreen.lua .hammerspoon/chapscreen.lua
  on_mac "mkdir -p ~/.local/bin ~/.config/chapscreen"
  put scripts/peek .local/bin/peek
  # peek reads the Macs from here. rsync leaves a file copied onto itself as it is.
  put $config .config/chapscreen/config.json
  # Load the module from init.lua once, keeping a backup of the original, and hs.ipc, which the
  # hs command this script restarts the helper with needs.
  on_mac 'grep -q "require(\"chapscreen\")" ~/.hammerspoon/init.lua 2>/dev/null || {
    [ -f ~/.hammerspoon/init.lua ] && cp ~/.hammerspoon/init.lua ~/.hammerspoon/init.lua.bak-$(date +%Y%m%d)-chapscreen
    grep -q "hs.ipc" ~/.hammerspoon/init.lua 2>/dev/null || printf "require(\"hs.ipc\")\n" >> ~/.hammerspoon/init.lua
    printf "\n-- Chapscreen: phone screen sharing over Tailscale (scripts/mac.sh in the chapscreen repo)\nchapscreen = require(\"chapscreen\")\n" >> ~/.hammerspoon/init.lua
  }'
}

# Load the new module into the running Hammerspoon without reloading the rest of its config.
reload_module() {
  lua 'if chapscreenTask then chapscreenTask:terminate(); chapscreenTask = nil end
    package.loaded.chapscreen = nil
    chapscreen = require("chapscreen")
    return chapscreen.restart()'
}

if [[ -n $account ]]; then
  case ${2:-} in
    deploy)
      "${build[@]}" swift build -c release
      install_account
      start_account
      ;;
    start) start_account ;;
    stop) on_mac "launchctl bootout gui/\$(id -u)/$agent && echo stopped" ;;
    status)
      on_mac "launchctl print gui/\$(id -u)/$agent 2>/dev/null | grep -E '^\s+(state|pid) =' || echo 'not loaded'; grep 'screen recording' $dir/chapscreen.log | tail -1; grep -E 'console' $dir/chapscreen.log | tail -1"
      ;;
    logs) on_mac "tail -n ${3:-40} $dir/chapscreen.log" ;;
    serve)
      # Your login publishes the account's port beside the Mac's own 443.
      ssh_host=$owner_ssh on_mac "zsh -lc '/usr/bin/perl -e \"alarm 15; exec @ARGV\" tailscale serve --bg --https=$https_port http://127.0.0.1:$port && tailscale serve status'"
      ;;
    *) usage ;;
  esac
  exit
fi

case ${2:-} in
  deploy)
    "${build[@]}" swift build -c release
    install
    reload_module
    ;;
  start) lua 'return chapscreen.start()' ;;
  stop) lua 'return chapscreen.stop()' ;;
  status) lua 'return chapscreen.status()' ;;
  logs) on_mac "tail -n ${3:-40} $dir/chapscreen.log" ;;
  serve)
    # Publish $origin to tailnet devices only. Needs HTTPS enabled for the tailnet.
    on_mac "zsh -lc '/usr/bin/perl -e \"alarm 15; exec @ARGV\" tailscale serve --bg http://127.0.0.1:$port && tailscale serve status'"
    ;;
  *) usage ;;
esac
