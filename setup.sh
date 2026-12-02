#!/usr/bin/env bash
# Prepares a Debian 13 or Ubuntu 26.04 server for devopsy projects. Run as root:
#
#   curl -fsSL https://raw.githubusercontent.com/hanoii/devopsy-server/main/setup.sh | bash
#
# Every step is idempotent, so the same command sets up a new server and
# brings an old one up to date: its packages, Docker and devopsy. At a
# terminal it asks for each setting, the saved value or the default in
# brackets; without one, or with --yes, it asks nothing. A setting in the
# environment is taken as it is, never asked. Settings are saved to
# $CONFIG_FILE, so a rerun offers them again. --help lists them. See
# README.md.
#
# It prepares the host only: Traefik (devopsy-template-traefik) and projects are
# released onto it with devopsy, like any project.
set -euo pipefail

STEPS=(proxy base llmnr kexec swap docker user upgrades cli)
CONFIG_FILE=/etc/devopsy/server.env
# Settings saved to $CONFIG_FILE. A new one also goes in check_setting,
# default_setting, ask_settings, usage and README.md.
SETTINGS=(
  DEVOPSY_SERVER_USER DEVOPSY_SERVER_SWAP DEVOPSY_SERVER_LLMNR
  DEVOPSY_SERVER_UPGRADES DEVOPSY_SERVER_AUTO_REBOOT_TIME DEVOPSY_SERVER_KDUMP
  DEVOPSY_SERVER_PROXY DEVOPSY_SERVER_NO_PROXY DEVOPSY_SERVER_PROJECT_USERS
)
# The swap step's sysctl file, which also says /swapfile is setup.sh's.
SWAP_SYSCTL=/etc/sysctl.d/90-devopsy-swap.conf
# The proxy step's apt file, which also says the proxy's places are
# setup.sh's, and its drop-in for Docker's daemon.
PROXY_APT=/etc/apt/apt.conf.d/90-devopsy-proxy
PROXY_DOCKER=/etc/systemd/system/docker.service.d/90-devopsy-proxy.conf

usage() {
  cat <<EOF
Prepares a Debian 13 or Ubuntu 26.04 server for devopsy: Docker, the deploy
user, automatic security upgrades and the devopsy CLI. Run it as root, again
at any time: a rerun changes only what differs, and upgrades the packages,
Docker and devopsy.

  curl -fsSL https://raw.githubusercontent.com/hanoii/devopsy-server/main/setup.sh | bash

At a terminal it first asks whether to go on, since it installs or
upgrades the base packages, Docker and devopsy, then asks for each
setting, the saved value or the default in brackets, Enter keeping it.
Without a terminal, or with --yes, it asks nothing (curl -fsSL ... | bash
-s -- --yes). A setting given as a variable is taken as it is and not
asked:

  curl -fsSL ... | DEVOPSY_SERVER_SWAP=2G bash

  DEVOPSY_SERVER_USER              The deploy user, devopsy's login, set by
                                   the first run. Default: devopsy.
  DEVOPSY_SERVER_SWAP              Size of /swapfile, like 2G or 512M, or
                                   none. Default: by the memory, where the
                                   server has no swap of its own.
  DEVOPSY_SERVER_LLMNR             off turns off LLMNR and multicast DNS,
                                   name lookups on the local network, in
                                   systemd-resolved; on leaves them as
                                   the image has them. Default: off.
  DEVOPSY_SERVER_UPGRADES          on installs security updates
                                   automatically (unattended-upgrades),
                                   off turns that off. Default: on.
  DEVOPSY_SERVER_AUTO_REBOOT_TIME  Reboot after upgrades that need it, at
                                   this time, like 04:00, or never; with
                                   upgrades off, nothing reboots on its
                                   own. Default: never.
  DEVOPSY_SERVER_KDUMP             off frees the memory kdump reserves for
                                   a crash kernel, where the image has
                                   kdump-tools, from the next reboot.
                                   Default: on, as the image.
  DEVOPSY_SERVER_PROXY             The HTTP proxy the server reaches the
                                   Internet through, like
                                   http://proxy.example.com:3128 (no login
                                   in it), or none: for apt, Docker's
                                   daemon, the deploy user's containers and
                                   logins. Default: the proxy this run has,
                                   else none.
  DEVOPSY_SERVER_NO_PROXY          Hosts to reach without the proxy, beyond
                                   localhost, comma separated, or none.
                                   Default: the run's no_proxy, else
                                   /etc/environment's, loopback taken out,
                                   else none.
  DEVOPSY_SERVER_PROJECT_USERS     on installs sudo and acl, which
                                   devopsy's project users need, and names
                                   --project-users setup at the end; off
                                   installs nothing and removes nothing.
                                   Default: off.
  DEVOPSY_SERVER_FORCE             1 runs on something other than Debian 13
                                   or Ubuntu 26.04 without asking. Not
                                   saved.

They are saved to $CONFIG_FILE.
EOF
  local saved
  # Read whole, never a grep in a pipe, which fails under pipefail when it
  # matches nothing.
  saved=$(sed -n 's/^DEVOPSY_SERVER_/  &/p' "$CONFIG_FILE" 2>/dev/null) || true
  if [ -n "$saved" ]; then
    printf '\nSaved on this server:\n\n%s\n' "$saved"
  fi
}

# Lines as devopsy says them: the prefix, the level's tag (none for info,
# warning:, error:), the name of the step saying it, the message, then
# each detail on a "| " line, one starting with "$ " a command to copy.
# Colored as devopsy colors them (info cyan, warnings yellow, errors red,
# the bar dim, a command bold) only at a terminal without NO_COLOR:
# cloud-init's log and a pipe get plain lines.
PREFIX='devopsy-server: '

# paints <fd>: whether lines to that descriptor are colored.
paints() { [ -z "${NO_COLOR:-}" ] && [ -t "$1" ]; }

# say <fd> <color> <tag> <message> [<detail>...]: log's, warn's and die's.
say() {
  local fd=$1 color=$2 line f
  line=$PREFIX$3
  shift 3
  # The step whose function says it, however deep the helper.
  for f in "${FUNCNAME[@]}"; do
    case $f in step_*)
      line+="${f#step_}: "
      break
      ;;
    esac
  done
  line+=$1
  shift
  paints "$fd" || color=
  {
    if [ -n "$color" ]; then printf '\033[%sm%s\033[0m\n' "$color" "$line"; else printf '%s\n' "$line"; fi
    for line in "$@"; do
      if [ -z "$color" ]; then
        printf '%s| %s\n' "$PREFIX" "$line"
      elif [[ $line == '$ '* ]]; then
        printf '\033[2m%s|\033[0m $ \033[1m%s\033[0m\n' "$PREFIX" "${line#\$ }"
      else
        printf '\033[2m%s|\033[0m %s\n' "$PREFIX" "$line"
      fi
    done
  } >&"$fd"
}
log() { say 1 '0;36' '' "$@"; }
warn() { say 2 '0;33' 'warning: ' "$@"; }
die() {
  say 2 '0;31' 'error: ' "$@"
  exit 1
}

# Whether to ask: a terminal this run can open (/dev/tty, there under
# curl | bash over ssh, not under cloud-init or ssh -T), and no --yes.
yes=
can_ask() {
  [ -z "$yes" ] && { : </dev/tty; } 2>/dev/null
}

# ask <var> <prompt> [<default>]: sets the variable to the answer, read
# from the terminal, the default when it is empty; the prompt as devopsy's
# (bold cyan), its default in it (ask_value, ask_yes). In the main shell,
# never a command substitution, so its die on no answer (Ctrl-D) ends the
# run.
ask() {
  # A name no caller uses: printf -v sets the innermost variable of that name.
  local ask_reply
  if [ -z "${NO_COLOR:-}" ]; then
    printf '\033[1;36m%s%s \033[0m' "$PREFIX" "$2" >/dev/tty
  else
    printf '%s%s ' "$PREFIX" "$2" >/dev/tty
  fi
  IFS= read -r ask_reply </dev/tty || { echo >/dev/tty; die "no answer: stopped, nothing changed"; }
  printf -v "$1" %s "${ask_reply:-${3:-}}"
}

# ask_yes <var> <question> <y|n>: sets the variable to y or n, the answer
# to a yes or no question, its default on Enter (shown as [Y/n] or
# [y/N]), and asks again on any other answer.
ask_yes() {
  local ask_yes_reply choices='[y/N]'
  [ "$3" = n ] || choices='[Y/n]'
  while :; do
    ask ask_yes_reply "$2 $choices"
    case ${ask_yes_reply:-$3} in
      y | Y | yes)
        printf -v "$1" y
        return
        ;;
      n | N | no)
        printf -v "$1" n
        return
        ;;
    esac
    warn "answer y or n, not '$ask_yes_reply'"
  done
}

# ask_on <key> <question> [off]: an on or off setting asked as a yes or no
# question (ask_yes), its current value the default: yes sets it on, or
# off with a third argument off, for a question to turn something off.
ask_on() {
  local ask_on_answer yes=${3:-on} no=off default=n
  [ "$yes" = on ] || no=on
  [ "${!1}" != "$yes" ] || default=y
  ask_yes ask_on_answer "$2" "$default"
  if [ "$ask_on_answer" = y ]; then printf -v "$1" %s "$yes"; else printf -v "$1" %s "$no"; fi
}

# Settings: the environment first, then the saved file, then the defaults.
# from_env lists those the environment set, which are never asked; saved_*
# hold the file's values.
from_env=' '
load_settings() {
  local key line value
  for key in "${SETTINGS[@]}"; do
    if [ -n "${!key+x}" ]; then from_env+="$key "; fi
  done
  if [ -f "$CONFIG_FILE" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      case $line in '' | '#'*) continue ;; esac
      key=${line%%=*}
      value=${line#*=}
      # Only the settings: another key is ignored.
      [[ " ${SETTINGS[*]} " == *" $key "* ]] || continue
      # Values are saved with printf %q.
      eval "saved_$key=$value"
      [ -n "${!key+x}" ] || eval "$key=$value"
    done <"$CONFIG_FILE"
  fi
  for key in "${SETTINGS[@]}"; do
    [ -n "${!key+x}" ] || printf -v "$key" %s "$(default_setting "$key")"
    printf -v "$key" %s "$(normal_setting "$key" "${!key}")"
  done
}

default_setting() {
  case $1 in
    DEVOPSY_SERVER_USER) deploy_user || echo devopsy ;;
    DEVOPSY_SERVER_SWAP) swap_default ;;
    DEVOPSY_SERVER_UPGRADES | DEVOPSY_SERVER_KDUMP) echo on ;;
    DEVOPSY_SERVER_LLMNR | DEVOPSY_SERVER_PROJECT_USERS) echo off ;;
    DEVOPSY_SERVER_PROXY) proxy_detected ;;
    DEVOPSY_SERVER_NO_PROXY) no_proxy_detected ;;
  esac
}

# proxy_detected: the proxy this run has (https_proxy, else http_proxy,
# either case), which a curl | bash behind one needed; none where it is
# no proxy the setting takes, said (a login masked): a default nobody chose
# never stops a run, and a cloud-init run would otherwise set none without
# a word.
proxy_detected() {
  local p=${https_proxy:-${HTTPS_PROXY:-${http_proxy:-${HTTP_PROXY:-}}}}
  p=${p%/}
  if [ -z "$(check_setting DEVOPSY_SERVER_PROXY "$p")" ]; then
    printf '%s\n' "$p"
  else
    warn "this run's proxy, $(mask_login "$p"), is no proxy DEVOPSY_SERVER_PROXY takes (http:// with no login), so it defaults to none"
  fi
}

# no_proxy_detected: the run's no_proxy, else the login environment's (an
# admin's, which a run under sudo or cloud-init lacks), without loopback,
# which every list starts with (proxy_list); none where the setting takes
# no such list. Split by its commas alone: an entry may be *, which a
# word split would glob.
no_proxy_detected() {
  local list=${no_proxy:-${NO_PROXY:-}} h out='' hosts=()
  if [ -z "$list" ]; then
    list=$(sed -n 's/^[[:space:]]*\(export[[:space:]]\{1,\}\)\{0,1\}\(no_proxy\|NO_PROXY\)=["'\'']\{0,1\}\([^"'\'']*\).*/\3/p' /etc/environment 2>/dev/null) || list=
    list=${list%%$'\n'*}
  fi
  IFS=, read -ra hosts <<<"$list"
  for h in "${hosts[@]}"; do
    # Blanks around an entry, which curl takes ("localhost, intranet").
    h=${h#"${h%%[![:space:]]*}"}
    h=${h%"${h##*[![:space:]]}"}
    case $h in '' | localhost | 127.0.0.1 | ::1) ;; *) out+=${out:+,}$h ;; esac
  done
  if [ -z "$(check_setting DEVOPSY_SERVER_NO_PROXY "$out")" ]; then
    printf '%s\n' "$out"
  else
    warn "the hosts to reach directly this run has, $out, are no list DEVOPSY_SERVER_NO_PROXY takes, so it defaults to none"
  fi
}

# mask_login <url>: the URL with a login in it shown as ***.
mask_login() {
  printf '%s' "$1" | sed 's#//[^@/]*@#//***@#'
}

# deploy_user: the server's deploy user once it exists, the saved one;
# nothing (exit 1) while no user has that name.
deploy_user() {
  local user=${saved_DEVOPSY_SERVER_USER:-}
  [ -n "$user" ] && id "$user" >/dev/null 2>&1 && echo "$user"
}

# none_word <key>: the word a setting takes for none, saved empty: the
# swap's none and the reboot time's never; nothing for the others.
none_word() {
  case $1 in
    DEVOPSY_SERVER_SWAP) echo none ;;
    DEVOPSY_SERVER_AUTO_REBOOT_TIME) echo never ;;
    DEVOPSY_SERVER_PROXY | DEVOPSY_SERVER_NO_PROXY) echo none ;;
  esac
}

# normal_setting <key> <value>: the value as saved, its none word empty, a
# proxy without the trailing / a URL may have.
normal_setting() {
  local none value=$2
  none=$(none_word "$1")
  if [ -n "$none" ] && [ "$value" = "$none" ]; then return; fi
  [ "$1" != DEVOPSY_SERVER_PROXY ] || value=${value%/}
  printf '%s\n' "$value"
}

# shown_setting <key>: the value as asked, empty as its none word.
shown_setting() {
  local value=${!1}
  printf '%s\n' "${value:-$(none_word "$1")}"
}

# check_setting <key> <value>: says what is wrong with the value, else
# nothing. The deploy user is fixed once it exists: another one would
# start with none of the releases, which stay in the first one's home. A
# swap size must fit on the disk.
check_setting() {
  local key=$1 value=$2 user
  case $key in
    DEVOPSY_SERVER_USER)
      if ! [[ $value =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
        echo "$key is a user name (lowercase letters, digits, _ and -), not '$value'"
      elif user=$(deploy_user) && [ "$value" != "$user" ]; then
        echo "$key is $user, this server's deploy user: a server keeps its deploy user, whose home holds the releases"
      fi
      ;;
    DEVOPSY_SERVER_SWAP)
      # Six digits at most: a size bash's arithmetic cannot hold would wrap.
      if ! [[ $value =~ ^([1-9][0-9]{0,5}[MG])?$ ]]; then
        echo "$key is a size in M or G, like 2G or 512M, or none, not '$value'"
      elif ! swap_fits "$value"; then
        echo "$key $value needs $((($(swap_room "$value") + 1048575) / 1048576))M free on /, which has $(($(disk_free) / 1048576))M"
      fi
      ;;
    DEVOPSY_SERVER_AUTO_REBOOT_TIME)
      [[ $value =~ ^(([01][0-9]|2[0-3]):[0-5][0-9])?$ ]] || echo "$key is a time, like 04:00, or never, not '$value'"
      ;;
    DEVOPSY_SERVER_UPGRADES | DEVOPSY_SERVER_KDUMP | DEVOPSY_SERVER_LLMNR | DEVOPSY_SERVER_PROJECT_USERS)
      case $value in on | off) ;; *) echo "$key is on or off, not '$value'" ;; esac
      ;;
    DEVOPSY_SERVER_PROXY)
      # http:// alone, which apt, Go and curl all take the same way. No
      # login: the address reaches /etc/environment, which every user
      # reads, and every container's environment; never shown back.
      if [[ $value == *@* ]]; then
        echo "$key takes no login (user:password@): it would reach every user's environment and every container's"
      elif ! [[ $value =~ ^(http://[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:[0-9]{1,5})?)?$ ]]; then
        echo "$key is an http:// proxy's address, like http://proxy.example.com:3128, or none, not '$value'"
      fi
      ;;
    DEVOPSY_SERVER_NO_PROXY)
      [[ $value =~ ^([][A-Za-z0-9.:/*_-]+(,[][A-Za-z0-9.:/*_-]+)*)?$ ]] ||
        echo "$key is hosts, addresses or ranges, comma separated, like intranet.example.com,10.0.0.0/8, or none, not '$value'"
      ;;
  esac
}

# validate_settings [<keys>...]: rejects bad values before they are saved,
# so a typo does not stick; every setting without keys.
validate_settings() {
  local key problem
  [ $# -gt 0 ] || set -- "${SETTINGS[@]}"
  for key in "$@"; do
    problem=$(check_setting "$key" "${!key}")
    [ -z "$problem" ] || die "$problem"
  done
}

# The questions, for every setting the environment did not set, again on
# every run, each with its current value as the answer Enter gives: a
# rerun is where a setting changes, project users last. The deploy user
# only until it exists, the reboot time only while upgrades are on, kdump
# only where the image has kdump-tools.
ask_settings() {
  local key question value problem shown
  for key in "${SETTINGS[@]}"; do
    [[ $from_env != *" $key "* ]] || continue
    case $key in
      DEVOPSY_SERVER_LLMNR)
        ask_on "$key" "turn off LLMNR and multicast DNS, name lookups on the local network?" off
        continue
        ;;
      DEVOPSY_SERVER_UPGRADES)
        ask_on "$key" "install security updates automatically (unattended-upgrades)?"
        continue
        ;;
      DEVOPSY_SERVER_PROJECT_USERS)
        ask_on "$key" "will this server have devopsy's project users (installs sudo and acl)?"
        continue
        ;;
      DEVOPSY_SERVER_USER)
        ! deploy_user >/dev/null || continue
        question="deploy user, the one devopsy logs in as"
        ;;
      DEVOPSY_SERVER_SWAP) question="swap file size, like 2G or 512M, or none" ;;
      DEVOPSY_SERVER_AUTO_REBOOT_TIME)
        [ "$DEVOPSY_SERVER_UPGRADES" = on ] || continue
        question="when to reboot after an upgrade that needs it, like 04:00, or never"
        ;;
      DEVOPSY_SERVER_KDUMP)
        [ -f /etc/default/grub.d/kdump-tools.cfg ] || continue
        ask_on "$key" "keep the memory kdump reserves for a crash kernel?"
        continue
        ;;
      DEVOPSY_SERVER_PROXY) question="if this server reaches the Internet only through an HTTP proxy, its address, like http://proxy.example.com:3128, or none" ;;
      DEVOPSY_SERVER_NO_PROXY)
        [ -n "$DEVOPSY_SERVER_PROXY" ] || continue
        question="hosts to reach without the proxy, beyond localhost, comma separated, or none"
        ;;
    esac
    shown=$(shown_setting "$key")
    while :; do
      ask value "$question [$shown]:" "$shown"
      value=$(normal_setting "$key" "$value")
      problem=$(check_setting "$key" "$value")
      [ -n "$problem" ] || break
      warn "$problem"
    done
    printf -v "$key" %s "$value"
  done
}

save_settings() {
  local key
  install -d -m 755 "$(dirname "$CONFIG_FILE")"
  {
    echo "# Written by devopsy-server setup.sh. Environment variables override these."
    for key in "${SETTINGS[@]}"; do
      printf '%s=%q\n' "$key" "${!key}"
    done
  } >"$CONFIG_FILE"
  chmod 600 "$CONFIG_FILE"
}

# Writes stdin to $1 only if the content differs, with mode $2 and owner
# $3 (root's otherwise). Returns 1 when unchanged, so callers can restart a
# service only when needed.
write_file() {
  local file=$1 mode=${2:-644} owner=${3:-} tmp
  tmp=$(mktemp)
  cat >"$tmp"
  if [ -f "$file" ] && cmp -s "$tmp" "$file"; then
    rm -f "$tmp"
    return 1
  fi
  install -D -m "$mode" ${owner:+-o "$owner" -g "$owner"} "$tmp" "$file"
  rm -f "$tmp"
  log "wrote $file"
}

# remove_file <file>: removed, said, when it is there.
remove_file() {
  [ -e "$1" ] || return 0
  rm -f "$1"
  log "removed $1"
}

as_user() {
  runuser -u "$DEVOPSY_SERVER_USER" -- env HOME="$(getent passwd "$DEVOPSY_SERVER_USER" | cut -d: -f6)" "$@"
}

apt_install() {
  # needrestart (Ubuntu) would restart services and report on every install:
  # the steps restart what they change themselves.
  DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 apt-get install -y -q --no-install-recommends "$@" >/dev/null
}

preflight() {
  local answer
  [ "$(id -u)" = 0 ] || die "run as root"
  # shellcheck disable=SC1091
  . /etc/os-release
  case ${ID:-}:${VERSION_ID:-} in
    debian:13 | ubuntu:26.04) ;;
    *)
      if [ "${DEVOPSY_SERVER_FORCE:-0}" = 1 ]; then
        warn "this is ${PRETTY_NAME:-unknown}, not Debian 13 or Ubuntu 26.04" "going on, since DEVOPSY_SERVER_FORCE=1"
      elif can_ask; then
        warn "this is ${PRETTY_NAME:-unknown}, not Debian 13 or Ubuntu 26.04"
        ask_yes answer "continue anyway?" n
        [ "$answer" = y ] || die "stopped: nothing changed"
      else
        die "this is ${PRETTY_NAME:-unknown}, not Debian 13 or Ubuntu 26.04" "DEVOPSY_SERVER_FORCE=1 tries anyway"
      fi
      ;;
  esac
}

# proxy_list: what every place leaves to go direct, loopback first (curl
# and libcurl send even localhost to a proxy unless it is named), then
# DEVOPSY_SERVER_NO_PROXY.
proxy_list() {
  printf 'localhost,127.0.0.1,::1%s\n' "${DEVOPSY_SERVER_NO_PROXY:+,$DEVOPSY_SERVER_NO_PROXY}"
}

# proxy_export: the proxy in this run's own environment, for its fetches
# (Docker's key, devopsy's installer, devopsy --upgrade as the deploy
# user): runuser reads no /etc/environment, and a run may start without
# one (cloud-init, ssh -T, a sudo that drops it).
proxy_export() {
  [ -n "$DEVOPSY_SERVER_PROXY" ] || return 0
  local list
  list=$(proxy_list)
  export http_proxy=$DEVOPSY_SERVER_PROXY https_proxy=$DEVOPSY_SERVER_PROXY no_proxy=$list
  export HTTP_PROXY=$DEVOPSY_SERVER_PROXY HTTPS_PROXY=$DEVOPSY_SERVER_PROXY NO_PROXY=$list
}

# A server that reaches the Internet only through an HTTP proxy
# (DEVOPSY_SERVER_PROXY) needs it in four places, each written as
# devopsy-cli's `--server-setup-howto proxy` writes it: apt's, for this
# run's installs and unattended upgrades, which run with no proxy in their
# environment; Docker's daemon, for its pulls; the login environment, for
# SSH sessions (devopsy --upgrade from the operator's machine); and the
# deploy user's Docker client, for every container and build it makes.
# The user step writes the client's part once the user and jq are there,
# and decides then where the proxy step could not (proxy_deferred).
# The apt file says the places are setup.sh's: written first and removed
# last, so a run cut anywhere is finished by the next, and none removes
# only what setup.sh owns. Without it, a place holding another proxy (an
# admin's, Docker's daemon included) leaves every place as it is, warned,
# on every run until that value is the setting or goes; the same proxy is
# taken over.
step_proxy() {
  proxy_apply
}

# proxy_deferred: set while the proxy step left its verdict to the user
# step (no jq yet to read the client's config).
proxy_deferred=
proxy_apply() {
  local taken=0
  if [ -z "$DEVOPSY_SERVER_PROXY" ]; then
    [ -f "$PROXY_APT" ] || return 0
    log "taking it out of apt, Docker, the logins and the deploy user's containers (DEVOPSY_SERVER_PROXY=none)"
    proxy_environment
    proxy_client
    remove_file "$PROXY_DOCKER"
    docker_proxy_apply
    # Kept while Docker still runs with the proxy, so the next run says
    # and finishes it.
    [ -n "$proxy_restart_left" ] || remove_file "$PROXY_APT"
    return 0
  fi
  if [ ! -f "$PROXY_APT" ]; then
    proxy_taken_over || taken=$?
    [ "$taken" != 2 ] || proxy_deferred=1
    [ "$taken" = 0 ] || return 0
  fi
  proxy_deferred=
  proxy_apt | write_file "$PROXY_APT" || true
  proxy_environment
  proxy_client
  proxy_docker | write_file "$PROXY_DOCKER" || true
  docker_proxy_apply
}

# proxy_taken_over: whether every value the places hold is the setting,
# saying each that is not (exit 1); exit 2, saying nothing, while the
# client's config cannot be read yet (no jq before the base step: the user
# step decides).
proxy_taken_over() {
  local place value other='' later=''
  while IFS='|' read -r place value; do
    if [ "$value" = '?' ]; then
      later=1
      continue
    fi
    value=${value%/}
    [ -n "$value" ] && [ "$value" != "$DEVOPSY_SERVER_PROXY" ] || continue
    warn "$place names another one, $(mask_login "$value"), so setup.sh leaves every place as it is" \
      "it takes them over once that is $DEVOPSY_SERVER_PROXY, or gone"
    other=1
  done < <(proxy_places)
  [ -z "$other" ] || return 1
  [ -z "$later" ] || return 2
}

# proxy_places: every proxy each place holds, one "place|value" line each:
# apt's as it reads its configuration (a host's own DIRECT aside), the
# login environment's, the client's for this daemon (proxies.default, by
# jq; "?" while jq is not there), and Docker's daemon's as it runs, for
# https and http, wherever an admin set it (daemon.json, a drop-in of
# their own, a flag). Each read whole, never a pipe into grep or head,
# which fail under pipefail.
proxy_places() {
  local value file
  value=$(apt-config dump 2>/dev/null) || value=
  sed -n 's/^Acquire::https\{0,1\}::Proxy "\(.*\)";$/apt|\1/p' <<<"$value" | sed '/^apt|\(DIRECT\)\{0,1\}$/d'
  sed -n 's/^[[:space:]]*\(export[[:space:]]\{1,\}\)\{0,1\}\(https\{0,1\}_proxy\|HTTPS\{0,1\}_PROXY\)=["'\'']\{0,1\}\([^"'\'']*\).*/\/etc\/environment|\3/p' /etc/environment 2>/dev/null || true
  if id "$DEVOPSY_SERVER_USER" >/dev/null 2>&1; then
    file=$(getent passwd "$DEVOPSY_SERVER_USER" | cut -d: -f6)/.docker/config.json
    if [ -s "$file" ]; then
      if command -v jq >/dev/null; then
        jq -r --arg f "$file" '.proxies.default // {} | (.httpProxy, .httpsProxy, .allProxy) // empty | "\($f)|\(.)"' "$file" 2>/dev/null || true
      else
        printf '%s|?\n' "$file"
      fi
    fi
  fi
  if systemctl is-active --quiet docker 2>/dev/null; then
    value=$(docker info --format '{{.HTTPSProxy}}|{{.HTTPProxy}}' 2>/dev/null) || value=
    printf "Docker's daemon|%s\nDocker's daemon|%s\n" "${value%%|*}" "${value#*|}"
  fi
}

# proxy_direct: DEVOPSY_SERVER_NO_PROXY's host names and addresses, one a
# line, as apt takes them (a host at a time, never a range, a .domain, an
# IPv6 address or *): split by its commas alone, so * is never globbed.
proxy_direct() {
  local h hosts=()
  IFS=, read -ra hosts <<<"$DEVOPSY_SERVER_NO_PROXY"
  for h in "${hosts[@]}"; do
    case $h in '' | */* | .* | *[*:]*) ;; *) printf '%s\n' "$h" ;; esac
  done
}

# proxy_apt: apt's file, the proxy for both schemes and proxy_direct's
# hosts direct: apt reads no no_proxy once a proxy is configured.
proxy_apt() {
  local h p=$DEVOPSY_SERVER_PROXY
  printf 'Acquire::http::Proxy "%s";\nAcquire::https::Proxy "%s";\n' "$p" "$p"
  while IFS= read -r h; do
    printf 'Acquire::http::Proxy::%s "DIRECT";\nAcquire::https::Proxy::%s "DIRECT";\n' "$h" "$h"
  done < <(proxy_direct)
}

# proxy_docker: the drop-in for Docker's daemon; daemon.json's proxies,
# where an admin set them, win over it (docker_proxy_check says so).
proxy_docker() {
  printf '[Service]\nEnvironment="HTTP_PROXY=%s" "HTTPS_PROXY=%s" "NO_PROXY=%s"\n' \
    "$DEVOPSY_SERVER_PROXY" "$DEVOPSY_SERVER_PROXY" "$(proxy_list)"
}

# proxy_environment: /etc/environment's six proxy keys, which pam_env
# gives every login, SSH sessions without a login shell included: taken
# out wherever they are and in whatever form, then the setting's appended,
# none removing them; every other line as it was. grep's exit is no
# failure: it has none to print where the file holds only those keys.
proxy_environment() {
  local file=/etc/environment list
  [ -f "$file" ] || [ -n "$DEVOPSY_SERVER_PROXY" ] || return 0
  list=$(proxy_list)
  {
    grep -vE '^[[:space:]]*(export[[:space:]]+)?(http_proxy|https_proxy|no_proxy|HTTP_PROXY|HTTPS_PROXY|NO_PROXY)=' "$file" 2>/dev/null || true
    if [ -n "$DEVOPSY_SERVER_PROXY" ]; then
      printf '%s\n' "http_proxy=\"$DEVOPSY_SERVER_PROXY\"" "https_proxy=\"$DEVOPSY_SERVER_PROXY\"" "no_proxy=\"$list\"" \
        "HTTP_PROXY=\"$DEVOPSY_SERVER_PROXY\"" "HTTPS_PROXY=\"$DEVOPSY_SERVER_PROXY\"" "NO_PROXY=\"$list\""
    fi
  } | write_file "$file" || true
}

# proxy_client: the deploy user's Docker client, proxies.default in its
# config.json, which Docker gives every container and build that user
# makes, merged with jq, the file's other keys kept (registry logins,
# another daemon's proxies); none takes the three out. Compared as JSON:
# Docker rewrites the file in its own indentation (a docker login), which
# is no change. Nothing until the user and jq are there: the user step
# runs the proxy again. Containers made before keep their old values
# until recreated.
proxy_client() {
  local home file new
  id "$DEVOPSY_SERVER_USER" >/dev/null 2>&1 && command -v jq >/dev/null || return 0
  home=$(getent passwd "$DEVOPSY_SERVER_USER" | cut -d: -f6)
  file=$home/.docker/config.json
  if [ -n "$DEVOPSY_SERVER_PROXY" ]; then
    [ -d "$home/.docker" ] || install -d -m 700 -o "$DEVOPSY_SERVER_USER" -g "$DEVOPSY_SERVER_USER" "$home/.docker"
    # An empty or missing file is an empty object, as Docker reads it.
    new=$({ if [ -s "$file" ]; then cat "$file"; else echo '{}'; fi; } | jq --arg p "$DEVOPSY_SERVER_PROXY" --arg n "$(proxy_list)" \
      '.proxies.default += {httpProxy: $p, httpsProxy: $p, noProxy: $n}' 2>&1) ||
      { warn "$file is no JSON setup.sh can read, so its containers get no proxy" "$new"; return 0; }
  else
    [ -s "$file" ] || return 0
    new=$(jq 'if .proxies.default then .proxies.default |= del(.httpProxy, .httpsProxy, .noProxy)
      | if .proxies.default == {} then del(.proxies.default) else . end
      | if .proxies == {} then del(.proxies) else . end else . end' "$file" 2>&1) ||
      { warn "$file is no JSON setup.sh can read, so its proxy stays" "$new"; return 0; }
  fi
  if [ -s "$file" ] && [ "$(jq -S . "$file" 2>/dev/null)" = "$(jq -S . <<<"$new")" ]; then
    return 0
  fi
  if printf '%s\n' "$new" | write_file "$file" 600 "$DEVOPSY_SERVER_USER" && [ -n "$(docker ps -q 2>/dev/null)" ]; then
    log "containers made before keep their old proxy until recreated" \
      "each environment's, from the operator's machine:" '$ devopsy @<environment> up -d --force-recreate'
  fi
}

# docker_proxy_apply: Docker's daemon on its drop-in, on every run and
# both ways, never only in the run that changed it: systemd reloaded when
# files changed under it (NeedDaemonReload), Docker restarted while it
# started before the drop-in last changed (before the drop-ins' directory,
# once the drop-in is removed), under docker_restart_for_proxy's rule. So a
# run cut anywhere, or a restart left for later, is finished by the next.
# By time, never by comparing the unit's environment with the process's:
# systemd shows a value with * or [ quoted, and an EnvironmentFile= not at
# all, so the two would never agree and every run would restart Docker.
# What else gives Docker another proxy is docker_proxy_check's to say.
# Before Docker is installed the drop-in is there for its first start.
docker_proxy_apply() {
  local started changed
  if [ "$(systemctl show -p NeedDaemonReload --value docker 2>/dev/null)" = yes ]; then
    systemctl daemon-reload
  fi
  systemctl is-active --quiet docker 2>/dev/null || return 0
  # In microseconds: a drop-in written in the second Docker started is
  # common (a run right after a restart), and seconds would read it as
  # read already. In the C locale, and either separator taken out: stat
  # writes the fraction after the locale's (a comma in es_ES).
  started=$(systemctl show -p ActiveEnterTimestamp --value --timestamp=us+utc docker 2>/dev/null) || return 0
  started=$(LC_ALL=C date -d "$started" +%s%6N 2>/dev/null) || return 0
  if [ -e "$PROXY_DOCKER" ]; then
    changed=$(LC_ALL=C stat -c %.6Y "$PROXY_DOCKER")
  else
    changed=$(LC_ALL=C stat -c %.6Y "$(dirname "$PROXY_DOCKER")" 2>/dev/null) || return 0
  fi
  changed=${changed/[.,]/}
  [ "$changed" -gt "$started" ] || return 0
  docker_restart_for_proxy
}

# docker_restart_for_proxy: a restart only where it keeps the containers
# running (live-restore, which devopsy's --server-setup sets) or none runs,
# Docker's configuration checked first; otherwise said, and the next run
# (docker_proxy_apply) says it again until Docker runs with its proxy.
proxy_restart_left=
docker_restart_for_proxy() {
  local out
  if [ "$(docker info --format '{{.LiveRestoreEnabled}}' 2>/dev/null)" != true ] && [ -n "$(docker ps -q 2>/dev/null)" ]; then
    proxy_restart_left=1
    warn "Docker's pulls keep the old one until Docker restarts" \
      "a restart now would stop the running containers (no live-restore)" '$ systemctl restart docker'
    return 0
  fi
  if ! out=$(dockerd --validate 2>&1); then
    proxy_restart_left=1
    warn "Docker's configuration does not validate, so Docker runs on with its old proxy" "$out"
    return 0
  fi
  log "restarting Docker, which reads it only when it starts"
  systemctl restart docker
}

# docker_proxy_check: the proxy Docker's daemon runs with, against the
# setting: what sets another one over the drop-in (daemon.json's proxies,
# another drop-in, a flag) is said, never changed, on every run until they
# agree. A restart left for later says its own.
docker_proxy_check() {
  local running
  [ -n "$DEVOPSY_SERVER_PROXY" ] && [ -f "$PROXY_DOCKER" ] && [ -z "$proxy_restart_left" ] || return 0
  running=$(docker info --format '{{.HTTPSProxy}}|{{.HTTPProxy}}' 2>/dev/null) || return 0
  if [ "${running%%|*}" = "$DEVOPSY_SERVER_PROXY" ] && [ "${running#*|}" = "$DEVOPSY_SERVER_PROXY" ]; then return 0; fi
  [ "${running%%|*}" != "$DEVOPSY_SERVER_PROXY" ] || running=${running#*|}
  running=${running%%|*}
  warn "Docker's pulls go through $(mask_login "${running:-no proxy}"), not $DEVOPSY_SERVER_PROXY" \
    "something sets it over $PROXY_DOCKER: daemon.json's proxies, another drop-in there, or a flag"
}

step_base() {
  log "installing or upgrading the base packages"
  # Another list of Docker's repository than the docker step's (a hand
  # install's, a provider's) goes before the first update: apt refuses
  # every source while two lists of it name different keys.
  # A list is a file apt reads (.list, .sources) with an entry, not a
  # comment, naming it.
  local f
  for f in /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
    if [ "$f" != /etc/apt/sources.list.d/docker.sources ] &&
      grep -qsE '^[[:space:]]*(deb(-src)?[[:space:]]|URIs:).*download\.docker\.com' "$f"; then
      rm -f "$f"
      log "removed $f" "another list of Docker's repository, which apt refuses beside the docker step's"
    fi
  done
  apt-get update -q >/dev/null
  # devopsy's tools (tar, flock, setsid, mkfifo, tail, and chattr and
  # logrotate for its activity log), ssh for a sync across servers, and
  # what the steps here fetch with and run (jq for the deploy user's Docker
  # client config, proxy_client).
  apt_install tar util-linux coreutils e2fsprogs logrotate openssh-client ca-certificates curl unattended-upgrades jq
  # GNU's coreutils, which devopsy's scripts on the server expect (GNU
  # tail, mv -T), where Ubuntu may make Rust's uutils the default. The
  # two packages provide the essential coreutils and conflict, so apt
  # swaps them only when told to remove the other one: installed by hand
  # or by a release upgrade from 24.04, it is never removed otherwise.
  # shellcheck disable=SC1091
  if (. /etc/os-release && [ "${ID:-}" = ubuntu ]); then
    apt_install --allow-remove-essential coreutils-from-gnu coreutils-from-uutils-
  fi
  # What a server with project users needs and devopsy does not install
  # (sudo, visudo, setfacl), devopsy-cli's `--server-setup-howto
  # project-users` step. off removes nothing: an image's default user
  # gets root through sudo.
  if [ "$DEVOPSY_SERVER_PROJECT_USERS" = on ]; then
    log "installing or upgrading sudo and acl, which project users need"
    apt_install sudo acl
  fi
}

# Name lookups on the local network, which a server never needs:
# Debian's systemd-resolved answers LLMNR on port 5355 of every address
# (Ubuntu's has it off), and multicast DNS when turned on.
# DEVOPSY_SERVER_LLMNR=off turns both off on both releases, should a
# default change, with a drop-in written where resolved is missing too,
# for when it comes; on takes the drop-in out, back to the image's.
# resolved restarts when the drop-in changed, or while it is off and 5355
# is still open. A drop-in taken out is renamed (resolved reads only
# .conf) and removed once resolved restarted, so a run cut between the
# two is finished by the next, and an applied one restarts nothing.
step_llmnr() {
  local dropin=/etc/systemd/resolved.conf.d/90-devopsy.conf changed=
  if [ "$DEVOPSY_SERVER_LLMNR" = off ]; then
    write_file "$dropin" <<'EOF' && changed=1
[Resolve]
LLMNR=no
MulticastDNS=no
EOF
  elif [ -e "$dropin" ]; then
    mv "$dropin" "$dropin.removed"
    log "removed $dropin, back to the image's LLMNR and multicast DNS (DEVOPSY_SERVER_LLMNR=on)"
  fi
  if [ -e "$dropin.removed" ]; then changed=1; fi
  if systemctl is-active --quiet systemd-resolved &&
    { [ -n "$changed" ] || { [ "$DEVOPSY_SERVER_LLMNR" = off ] && [ -n "$(ss -Hltun 'sport = :5355')" ]; }; }; then
    if [ "$DEVOPSY_SERVER_LLMNR" = off ]; then
      log "restarting systemd-resolved, without LLMNR or multicast DNS"
    else
      log "restarting systemd-resolved, with the image's LLMNR and multicast DNS"
    fi
    systemctl restart systemd-resolved
  fi
  rm -f "$dropin.removed"
}

# Memory the kernel keeps for kexec, which nothing on a server uses.
# Kexec HandOver's scratch memory, held for movable pages only by a
# kernel that turns it on by default (Ubuntu 26.04's: 646 MB of 2 GB on
# DigitalOcean, 1.25 GB on Vultr), which page tables, slab and socket
# buffers cannot use: kho=off on every server, so a later kernel with it
# on (a release upgrade) has it from its first boot, and one without it
# passes the word to init, which ignores it. kdump's crash kernel, where
# kdump-tools adds crashkernel= (Vultr's Ubuntu: 320 MB), is a setting,
# DEVOPSY_SERVER_KDUMP: off takes crashkernel= out and disables its service
# (it fails without that memory), on puts both back. Drop-ins after
# the image's (zz-), the files and lines devopsy's how-to topics
# (kexec-handover, kdump) write, applied by the next reboot, which the
# restart flag asks for as a kernel update does (DEVOPSY_SERVER_AUTO_REBOOT_TIME
# takes it), only when it changes something: the running kernel holds
# KHO's scratch or a crash kernel to free, or kdump comes back.
# GRUB's config is updated while it does not say what the drop-ins do,
# so a run cut after writing is finished by the next, and an applied
# one updates nothing.
step_kexec() {
  local grubd=/etc/default/grub.d grubcfg=/boot/grub/grub.cfg kdump='' stale='' reboot_kho='' reboot_kdump='' mb
  if [ -f "$grubd/kdump-tools.cfg" ]; then kdump=$DEVOPSY_SERVER_KDUMP; fi
  # shellcheck disable=SC2016 # grub-mkconfig expands them
  echo 'GRUB_CMDLINE_LINUX_DEFAULT="$GRUB_CMDLINE_LINUX_DEFAULT kho=off"' |
    write_file "$grubd/zz-kho-off.cfg" || true
  if [ "$kdump" = off ]; then
    # shellcheck disable=SC2016 # grub-mkconfig expands them
    echo 'GRUB_CMDLINE_LINUX_DEFAULT=$(echo "$GRUB_CMDLINE_LINUX_DEFAULT" | sed "s/crashkernel=[^ ]*//g")' |
      write_file "$grubd/zz-no-crashkernel.cfg" || true
  else
    remove_file "$grubd/zz-no-crashkernel.cfg"
  fi
  if [ -f "$grubcfg" ]; then
    if ! grep -q ' kho=off' "$grubcfg"; then
      stale=1
      # KHO's scratch is the CMA pageblocks of a kernel with no CMA of its
      # own (the rows have the header's four leading words).
      mb=$(awk '/^Pages per block:/ { p = $4 } /^Number of blocks type/ { for (i = 1; i <= NF; i++) if ($i == "CMA") c = i; next }
        c && /^Node/ { n += $c } END { print int(n * p * 4 / 1024) }' /proc/pagetypeinfo 2>/dev/null)
      if [ "${mb:-0}" -gt 0 ]; then
        reboot_kho=1
        log "kho=off from the next reboot, which frees $mb MB" \
          "Kexec HandOver holds it for movable pages only, which page tables, slab and socket buffers cannot use, and nothing here kexecs"
      else
        log "kho=off from the next reboot" \
          "for a later kernel that turns Kexec HandOver on, which this one does not"
      fi
    fi
    if [ "$kdump" = off ] && grep -q ' crashkernel=' "$grubcfg"; then
      stale=1
      mb=$(($(cat /sys/kernel/kexec_crash_size 2>/dev/null || echo 0) / 1048576))
      if [ "$mb" -gt 0 ]; then
        reboot_kdump=1
        log "no crash kernel from the next reboot, which frees the $mb MB kdump reserves (DEVOPSY_SERVER_KDUMP=off)"
      else
        log "no crash kernel from the next reboot (DEVOPSY_SERVER_KDUMP=off)"
      fi
    elif [ "$kdump" = on ] && ! grep -q ' crashkernel=' "$grubcfg"; then
      # Said once update-grub put it back (below).
      stale=1 reboot_kdump=1
    fi
  fi
  if [ -n "$stale" ] && command -v update-grub >/dev/null; then
    update-grub >/dev/null 2>&1 || die "update-grub failed"
    if [ "$kdump" = on ] && [ -n "$reboot_kdump" ]; then
      log "kdump's crash kernel back from the next reboot (DEVOPSY_SERVER_KDUMP=on)"
    fi
    if [ -n "$reboot_kho$reboot_kdump" ]; then
      echo '*** System restart required ***' >/run/reboot-required
      grep -qsx devopsy-server /run/reboot-required.pkgs || echo devopsy-server >>/run/reboot-required.pkgs
      log "raised the restart flag (/run/reboot-required): the next reboot applies it"
    fi
  fi
  if [ "$kdump" = off ] && systemctl is-enabled --quiet kdump-tools.service 2>/dev/null; then
    log "disabling kdump-tools (DEVOPSY_SERVER_KDUMP=off)"
    systemctl disable --quiet kdump-tools.service
  # Enabled only where the crash kernel's memory is kept: without it,
  # kdump-tools fails at boot.
  elif [ "$kdump" = on ] && [ "$(systemctl is-enabled kdump-tools.service 2>/dev/null)" = disabled ]; then
    log "enabling kdump-tools (DEVOPSY_SERVER_KDUMP=on)"
    systemctl enable --quiet kdump-tools.service
  fi
}

# swap_default: /swapfile's size where it is setup.sh's ($SWAP_SYSCTL),
# none where the server has a swap of its own (a /swapfile not marked
# setup.sh's among them), else swap_for_ram, where it fits on the disk:
# a default nobody chose never stops a run.
swap_default() {
  local size
  if [ -f "$SWAP_SYSCTL" ] && [ -f /swapfile ]; then
    swap_size "$(stat -c %s /swapfile)"
  elif [ ! -f /swapfile ] && [ -z "$(own_swaps)" ]; then
    size=$(swap_for_ram "$(awk '/^MemTotal:/ { print $2 }' /proc/meminfo)")
    if [ -n "$size" ] && swap_fits "$size"; then echo "$size"; fi
  fi
}

# swap_for_ram <kB>: as much swap as memory up to 2.5 GB, in steps of
# 512 MB, then 2G up to 8.5 GB, then none: swap keeps a build on the
# server from being killed, and a server that swaps while serving needs
# more memory.
swap_for_ram() {
  local mb=$(($1 / 1024))
  if [ "$mb" -le 2560 ]; then
    swap_size $(((mb + 511) / 512 * 512 * 1048576))
  elif [ "$mb" -le 8704 ]; then
    echo 2G
  fi
}

# swap_size <bytes>: in G when it is whole Gs, else in M.
swap_size() {
  if [ $(($1 % 1073741824)) = 0 ]; then
    echo "$(($1 / 1073741824))G"
  else
    echo "$(($1 / 1048576))M"
  fi
}

# swap_bytes <size>: a setting's size (512M, 2G) in bytes, as fallocate
# takes it.
swap_bytes() {
  local n=${1%[MG]}
  case $1 in
    *G) echo $((n * 1073741824)) ;;
    *M) echo $((n * 1048576)) ;;
  esac
}

# swap_room <size>: the free space on / that changing /swapfile to that
# size needs now, plus 1 GB left over, or nothing (exit 1) where nothing
# changes. A new file takes its size; a resize, the stand-in and the new
# file at once once the old one is gone (step_swap), less a stand-in a
# cut run left on and what step_swap removes before it makes anything (a
# stand-in left off, the files a cut swap_make left).
swap_room() {
  local want old=0 need f gone=0
  [ -n "$1" ] || return 1
  want=$(swap_bytes "$1")
  if [ -f /swapfile ]; then
    old=$(stat -c %s /swapfile)
    [ "$old" != "$want" ] || return 1
  elif [ -n "$(own_swaps)" ]; then
    return 1
  fi
  for f in /swapfile.new /swapfile.tmp.new; do
    if [ -f "$f" ]; then gone=$((gone + $(stat -c %s "$f"))); fi
  done
  if [ ! -f /swapfile ]; then
    need=$want
  elif swap_on /swapfile.tmp; then
    need=$((want - old))
  else
    if [ -f /swapfile.tmp ]; then gone=$((gone + $(stat -c %s /swapfile.tmp))); fi
    need=$((2 * want - old))
    [ "$need" -ge "$want" ] || need=$want
  fi
  need=$((need - gone))
  [ "$need" -ge 0 ] || need=0
  echo $((need + 1073741824))
}

# disk_free: the bytes free on /.
disk_free() {
  df --output=avail -B1 / | tail -n 1 | tr -d ' '
}

# swap_fits <size>: whether / has the room changing /swapfile to that size
# needs (swap_room), true where nothing changes.
swap_fits() {
  local need
  need=$(swap_room "$1") || return 0
  [ "$need" -le "$(disk_free)" ]
}

# swaps: the files and devices the kernel swaps on, one a line. Read whole
# by a command substitution, never piped to grep -q, whose exit at its
# first match fails the pipe (pipefail).
swaps() {
  swapon --show=NAME --noheadings
}

# own_swaps: the server's swaps other than setup.sh's: its stand-in, and
# /swapfile where the sysctl file marks it setup.sh's.
own_swaps() {
  local swap
  while IFS= read -r swap; do
    case $swap in
      /swapfile.tmp | '') ;;
      /swapfile) [ -f "$SWAP_SYSCTL" ] || echo "$swap" ;;
      *) echo "$swap" ;;
    esac
  done <<<"$(swaps)"
}

# swap_on <file>: whether the kernel swaps on it.
swap_on() {
  [[ $'\n'$(swaps)$'\n' == *$'\n'"$1"$'\n'* ]]
}

# swap_make <file> <size>: a swap area of that size, made under another
# name and renamed once it is one, never renamed while on: the kernel
# refuses to rename a file it swaps on.
swap_make() {
  rm -f "$1.new"
  # What fit is not left behind, filling the disk under the sites.
  fallocate -l "$2" "$1.new" || {
    rm -f "$1.new"
    die "$1 of $2 could not be made"
  }
  chmod 600 "$1.new"
  mkswap "$1.new" >/dev/null
  mv "$1.new" "$1"
}

# swap_drop <file> <what then>: turned off and removed; warned, with what
# then, and exit 1, the file left on, where the kernel cannot take its
# pages elsewhere.
swap_drop() {
  if swap_on "$1" && ! swapoff "$1"; then
    warn "$1 could not be turned off" "its pages need more memory than is free: $2, and the next run tries again"
    return 1
  fi
  rm -f "$1"
}

step_swap() {
  local want=$DEVOPSY_SERVER_SWAP
  if [ -z "$want" ]; then
    # None: /swapfile goes only where setup.sh made it, turned off first,
    # then its fstab line, the file and last the sysctl file that says it
    # was setup.sh's, so a run cut between them is finished by the next.
    if [ -f "$SWAP_SYSCTL" ]; then
      log "removing /swapfile (DEVOPSY_SERVER_SWAP=none)"
      # /swapfile first, whose pages a stand-in still on can take; the mark
      # stays while either is left.
      swap_drop /swapfile "it stays" || return 0
      swap_drop /swapfile.tmp "it stays" || return 0
      sed -i '\#^/swapfile #d' /etc/fstab
      rm -f /swapfile.new /swapfile.tmp.new "$SWAP_SYSCTL"
    else
      log "no swap file (DEVOPSY_SERVER_SWAP=none)"
    fi
    return 0
  fi
  # A server with a swap of its own and no /swapfile is left as it is.
  if [ ! -f /swapfile ] && [ -n "$(own_swaps)" ]; then
    log "the server has a swap of its own, left as it is"
    return 0
  fi
  # The sysctl file first: it says /swapfile is setup.sh's, so a run cut
  # once the file is made still removes it with none. Applied on every run,
  # written or not, at the end, so a run failing at sysctl is finished by
  # the next.
  echo 'vm.swappiness = 10' | write_file "$SWAP_SYSCTL" || true
  # A resize: a stand-in of the new size on, the old file off and replaced,
  # the new one on, then the stand-in off and removed, so the server is
  # never without swap. Each part is checked apart, so a run cut at any
  # point is finished by the next; one the memory cannot take leaves the
  # old size, said.
  if [ -f /swapfile ] && [ "$(stat -c %s /swapfile)" != "$(swap_bytes "$want")" ]; then
    log "resizing /swapfile to $want"
    if ! swap_on /swapfile.tmp; then
      swap_make /swapfile.tmp "$want"
      swapon /swapfile.tmp
    fi
    if swap_drop /swapfile "it keeps its size"; then
      swap_make /swapfile "$want"
    fi
  elif [ ! -f /swapfile ]; then
    log "creating /swapfile ($want)"
    swap_make /swapfile "$want"
  fi
  if ! swap_on /swapfile; then
    log "turning on /swapfile"
    swapon /swapfile
  fi
  if [ -f /swapfile.tmp ]; then swap_drop /swapfile.tmp "it stays" || true; fi
  # What a cut swap_make left, never on.
  rm -f /swapfile.new /swapfile.tmp.new
  if ! grep -q '^/swapfile ' /etc/fstab; then
    log "added /swapfile to /etc/fstab, on at every boot"
    echo '/swapfile none swap sw 0 0' >>/etc/fstab
  fi
  sysctl -q -p "$SWAP_SYSCTL"
}

step_docker() {
  # shellcheck disable=SC1091
  . /etc/os-release
  if [ ! -f /etc/apt/keyrings/docker.asc ]; then
    log "adding Docker's apt repository"
    install -d -m 755 /etc/apt/keyrings
    curl -fsSL "https://download.docker.com/linux/$ID/gpg" -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc
  fi
  if write_file /etc/apt/sources.list.d/docker.sources <<EOF; then
Types: deb
URIs: https://download.docker.com/linux/$ID
Suites: $VERSION_CODENAME
Components: stable
Signed-By: /etc/apt/keyrings/docker.asc
EOF
    apt-get update -q >/dev/null
  fi

  # apparmor with it: Docker applies its docker-default profile to
  # containers only when the kernel has AppArmor and apparmor_parser is
  # there, which cloud images vary on and --no-install-recommends never
  # pulls in. The daemon checks once, when it starts (docker_apparmor).
  log "installing or upgrading Docker"
  apt_install apparmor docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

  # daemon.json, the socket buffers and the release root are
  # devopsy's --server-setup's, which main names last.
  systemctl enable --now docker >/dev/null 2>&1
  docker_apparmor
  docker_proxy_check
}

# Docker (containerd's check, behind a sync.Once) looks for AppArmor once
# per daemon, when it starts: a daemon that started before apparmor was
# installed (a server set up before this script installed it) runs every
# container unconfined until it restarts, which nothing else here does on
# a rerun. So restart it when the host supports AppArmor as Docker tests
# it and the running daemon does not report it. live-restore keeps
# containers running meanwhile, so they get the profile only when they
# next start, restarted or recreated. Without AppArmor in the kernel
# (OrbStack, some cloud kernels) there is nothing to restart for.
docker_apparmor() {
  local enabled
  enabled=$(cat /sys/module/apparmor/parameters/enabled 2>/dev/null) || enabled=N
  if [ "$enabled" != Y ] || [ ! -d /sys/kernel/security/apparmor ]; then
    log "no AppArmor in this kernel, containers run without it"
    return 0
  fi
  if [ ! -x /sbin/apparmor_parser ]; then
    warn "no /sbin/apparmor_parser, containers run without AppArmor"
    return 0
  fi
  case $(docker_security_options) in
    *'"name=apparmor'*) return 0 ;;
    '') warn "'docker info' failed, cannot tell whether containers get AppArmor" ;;
    *)
      log "restarting Docker, so new containers get AppArmor" \
        "the daemon started before apparmor was installed" \
        "running containers get it when they next start, restarted or recreated"
      systemctl restart docker
      case $(docker_security_options) in
        *'"name=apparmor'*) ;;
        *) warn "still no AppArmor in 'docker info' after the restart, containers run without it" ;;
      esac
      ;;
  esac
}

# The running daemon's security options (name=apparmor when it applies
# AppArmor), empty when it does not answer.
docker_security_options() {
  docker info --format '{{json .SecurityOptions}}' 2>/dev/null || true
}

step_user() {
  local home keys tmp
  if ! id "$DEVOPSY_SERVER_USER" >/dev/null 2>&1; then
    log "creating $DEVOPSY_SERVER_USER"
    useradd --create-home --shell /bin/bash "$DEVOPSY_SERVER_USER"
  fi
  # The docker group is root-equivalent: this user is trusted.
  if getent group docker >/dev/null; then
    usermod -aG docker "$DEVOPSY_SERVER_USER"
  fi

  # Root's authorized keys, so whoever manages the server can also log in as
  # the deploy user. Keys already there are kept.
  home=$(getent passwd "$DEVOPSY_SERVER_USER" | cut -d: -f6)
  keys=$home/.ssh/authorized_keys
  if [ -s /root/.ssh/authorized_keys ]; then
    install -d -m 700 -o "$DEVOPSY_SERVER_USER" -g "$DEVOPSY_SERVER_USER" "$home/.ssh"
    tmp=$(mktemp)
    {
      if [ -f "$keys" ]; then cat "$keys"; fi
      cat /root/.ssh/authorized_keys
    } | awk 'NF && !seen[$0]++' >"$tmp"
    # Said only when it adds a key: a rerun has them all.
    if ! cmp -s "$tmp" "$keys"; then
      log "copied root's authorized keys to $DEVOPSY_SERVER_USER"
    fi
    install -m 600 -o "$DEVOPSY_SERVER_USER" -g "$DEVOPSY_SERVER_USER" "$tmp" "$keys"
    rm -f "$tmp"
  else
    warn "root has no authorized keys to copy" "add some to $keys to log in as $DEVOPSY_SERVER_USER"
  fi
  # The proxy's part the proxy step could not do before the user and jq
  # were there: the client's config, or the whole verdict it deferred.
  if [ -n "$proxy_deferred" ]; then
    proxy_apply
    docker_proxy_check
  elif [ -n "$DEVOPSY_SERVER_PROXY" ] && [ -f "$PROXY_APT" ]; then
    proxy_client
  fi
}

step_upgrades() {
  # Off undoes what on put: no upgrade runs, so no reboot after one; the
  # package lists still refresh, for apt to show what is pending.
  if [ "$DEVOPSY_SERVER_UPGRADES" = off ]; then
    log "unattended security upgrades off (DEVOPSY_SERVER_UPGRADES=off)"
    write_file /etc/apt/apt.conf.d/20auto-upgrades <<'EOF' || true
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "0";
EOF
    remove_file /etc/apt/apt.conf.d/52devopsy-reboot
    if systemctl is-enabled --quiet unattended-upgrades 2>/dev/null; then
      log "disabling unattended-upgrades"
      systemctl disable --now unattended-upgrades >/dev/null 2>&1
    fi
    return
  fi
  if [ -n "$DEVOPSY_SERVER_AUTO_REBOOT_TIME" ]; then
    log "unattended security upgrades on, rebooting at $DEVOPSY_SERVER_AUTO_REBOOT_TIME after one that needs it"
  else
    log "unattended security upgrades on, never rebooting on their own"
  fi
  write_file /etc/apt/apt.conf.d/20auto-upgrades <<'EOF' || true
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
  if [ -n "$DEVOPSY_SERVER_AUTO_REBOOT_TIME" ]; then
    write_file /etc/apt/apt.conf.d/52devopsy-reboot <<EOF || true
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-Time "$DEVOPSY_SERVER_AUTO_REBOOT_TIME";
EOF
  else
    remove_file /etc/apt/apt.conf.d/52devopsy-reboot
  fi
  systemctl enable --now unattended-upgrades >/dev/null 2>&1
}

step_cli() {
  local dir=/usr/local/lib/devopsy link=/usr/local/bin/devopsy
  # The binary is the deploy user's, in a directory of its own, so it runs
  # `devopsy --upgrade` itself, without root, as this step does on a rerun;
  # the link keeps it in everyone's PATH, SSH sessions without a login shell
  # included. From /: the deploy user cannot read root's working directory.
  if [ -x "$dir/devopsy" ]; then
    log "upgrading devopsy"
    # Not fatal: the host is set up, and the installed devopsy keeps working.
    (cd / && as_user "$dir/devopsy" --upgrade) \
      || warn "could not upgrade devopsy, the one installed keeps working" "to try again, as $DEVOPSY_SERVER_USER:" '$ devopsy --upgrade'
  else
    log "installing devopsy"
    install -d -m 755 -o "$DEVOPSY_SERVER_USER" -g "$DEVOPSY_SERVER_USER" "$dir"
    (cd / && curl -fsSL "https://raw.githubusercontent.com/hanoii/devopsy-cli/main/install.sh" \
      | as_user DEVOPSY_INSTALL_DIR="$dir" sh >/dev/null)
  fi
  if [ "$(readlink "$link" 2>/dev/null)" != "$dir/devopsy" ]; then
    # Renamed into place, so devopsy never goes missing under a release.
    ln -s "$dir/devopsy" "$link.new"
    mv -T "$link.new" "$link"
    log "linked $link to $dir/devopsy"
  fi
}

main() {
  local step
  case ${1:-} in
    -h | --help)
      usage
      exit 0
      ;;
    -y | --yes) yes=1 ;;
    '') ;;
    *) die "'$1': setup.sh takes no arguments but --help and --yes, settings are asked or variables" ;;
  esac
  [ $# -le 1 ] || die "'$2': setup.sh takes one argument at most"
  preflight
  load_settings
  # The environment's are checked before anything is asked, every one
  # after: an answer is checked as it is given, a saved value or a default
  # the questions offer to change.
  # shellcheck disable=SC2086 # one key a word
  [ "$from_env" = ' ' ] || validate_settings $from_env
  if can_ask; then
    local answer
    log "this installs or upgrades the base packages, Docker and devopsy, which every devopsy server needs"
    ask_yes answer "continue?" y
    [ "$answer" = y ] || die "stopped: nothing changed"
    ask_settings
  fi
  validate_settings
  # Saved before running, so a failed run still remembers its settings.
  save_settings
  proxy_export
  for step in "${STEPS[@]}"; do
    "step_$step"
  done
  # What devopsy sets up itself (daemon.json, the socket buffers, the release
  # root and Docker's wait for it, the metadata firewall, and what project
  # users need) runs from the operator's machine, which asks before it
  # changes what someone set.
  local next=("\$ devopsy @$DEVOPSY_SERVER_USER@<server>: --server-setup")
  if [ "$DEVOPSY_SERVER_PROJECT_USERS" = on ]; then
    next+=("then, for project users:" "\$ devopsy @$DEVOPSY_SERVER_USER@<server>: --project-users setup")
  fi
  log "done" "next, devopsy's own setup, from the operator's machine:" "${next[@]}"
}

main "$@"
