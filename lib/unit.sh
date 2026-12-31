# unit: print (never install) a service unit for a long-running agent.

exec_arg() { # quote one argument for ExecStart
  local s=$1
  [[ $s != *$'\n'* ]] || die "unit: newlines are not allowed in the command"
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//%/%%}
  s=${s//\$/\$\$}
  printf '"%s"' "$s"
}

cmd_unit() {
  local scope=${1:-} name=${2:-} user home path line="" a
  local dirs=/usr/local/bin:/usr/bin
  [[ $scope == --user || $scope == --system ]] && [[ $name =~ ^[A-Za-z0-9_][A-Za-z0-9_.@-]*$ && ${3:-} == -- ]] && (($# > 3)) ||
    die "usage: $NAME unit --user|--system NAME -- CMD..."
  shift 3
  [[ -n $1 ]] || die "unit: the command is empty"
  # systemd does not search Environment=PATH for the program itself; env does.
  if [[ $1 == /* ]]; then
    line=$(exec_arg "$1")
  else
    # env would read -x as its own option and A=B as an assignment.
    [[ $1 != -* && $1 != *=* ]] ||
      die "unit: a relative command must not start with '-' or contain '=': $1"
    line="/usr/bin/env $(exec_arg "$1")"
  fi
  shift
  for a; do line+=" $(exec_arg "$a")"; done

  if [[ $scope == --user ]]; then
    path=%h/.local/bin:%h/.cargo/bin:$dirs
  else
    user=${SUDO_USER:-$(id -un)}
    home=$(getent passwd "$user" | cut -d: -f6)
    [[ -n $home ]] || die "unit: no home directory for $user"
    [[ $home == /* ]] || die "unit: the home directory of $user is not absolute"
    # Goes into Environment=PATH=: anything outside this list could split or
    # mangle the unit line (: would split PATH, space or % the unit syntax).
    [[ $home =~ ^[/A-Za-z0-9._@+-]+$ ]] ||
      die "unit: unsafe characters in the home directory of $user: $home"
    path=$home/.local/bin:$home/.cargo/bin:$dirs
  fi

  echo "# $([[ $scope == --user ]] && echo "save as ~/.config/systemd/user/$name.service" || echo "save as /etc/systemd/system/$name.service")"
  echo "[Unit]"
  echo "Description=$name"
  echo "StartLimitIntervalSec=300"
  echo "StartLimitBurst=5"
  [[ $scope == --user ]] || printf 'Wants=network-online.target\nAfter=network-online.target\n'
  echo
  echo "[Service]"
  [[ $scope == --user ]] || echo "User=$user"
  echo "Environment=PATH=$path"
  echo "ExecStart=$line"
  echo "Restart=on-failure"
  echo "RestartSec=10"
  memory_limits
  echo "OOMPolicy=continue"
  echo
  echo "[Install]"
  [[ $scope == --user ]] && echo "WantedBy=default.target" || echo "WantedBy=multi-user.target"
}
