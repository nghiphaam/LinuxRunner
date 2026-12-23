# Defaults of a Plasma Wayland session. Sourced by plasma-session.sh and
# plasma-wayland.sh; needs $runtime_dir.
#
# Responsiveness defaults (lowest priority, XDG_CONFIG_DIRS): every frame is
# software-rendered through the interpreter, so animations, blur/translucency,
# shadows, file indexing and optional background services cost visible
# latency. Anything the user changes in System Settings (~/.config) wins.
defaults_dir="$runtime_dir/config-defaults"
mkdir -p "$defaults_dir"
cat > "$defaults_dir/kdeglobals" <<'CONF'
[KDE]
AnimationDurationFactor=0
CONF
{
 echo '[Plugins]'
 for effect in blur contrast backgroundcontrast slidingpopups fadingpopups scale fade slide squash maximize magiclamp login logout startupfeedback windowaperture dialogparent frozenapp screenedge kscreen fullscreen outputlocator translucency wobblywindows sheet glide; do
  echo "${effect}Enabled=false"
 done
} > "$defaults_dir/kwinrc"
cat > "$defaults_dir/breezerc" <<'CONF'
[Common]
ShadowSize=ShadowNone
CONF
cat > "$defaults_dir/ksplashrc" <<'CONF'
[KSplash]
Engine=none
Theme=None
CONF
cat > "$defaults_dir/baloofilerc" <<'CONF'
[Basic Settings]
Indexing-Enabled=false
CONF
cat > "$defaults_dir/kwalletrc" <<'CONF'
[Wallet]
Enabled=false
First Use=false
CONF
cat > "$defaults_dir/klaunchrc" <<'CONF'
[BusyCursorSettings]
Bouncing=false
[FeedbackStyle]
BusyCursor=false
CONF
cat > "$defaults_dir/ksmserverrc" <<'CONF'
[General]
loginMode=emptySession
CONF
{
 for module in browserintegrationreminder device_automounter freespacenotifier baloosearchmodule remotenotifier bluedevil kded_bolt printmanager donationmessage smart plasmavault kded_accounts; do
  printf '[Module-%s]\nautoload=false\n\n' "$module"
 done
} > "$defaults_dir/kded6rc"
chmod -R a+rX "$defaults_dir"
export XDG_CONFIG_DIRS="$defaults_dir:${XDG_CONFIG_DIRS:-/etc/xdg}"
