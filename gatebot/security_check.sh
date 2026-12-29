#!/usr/bin/env bash
# 서버 보안 점검 (읽기만 함, 아무것도 바꾸지 않음): bash security_check.sh
#  SSH 설정 · 로그인 기록 · 공격/차단 · 방화벽 · 열린 포트 · 업데이트 · 계정 · 자동실행(백도어) · 수상한 프로세스 · gatebot
# 비밀 정보(키·토큰·비밀번호)는 출력하지 않습니다.
set -uo pipefail
[ "$(id -u)" -eq 0 ] || { echo "root 로 실행하세요 (sudo bash security_check.sh)"; exit 1; }
export LC_ALL=C.UTF-8
WARN=0; BAD=0
ok()   { echo "  ✅ $*"; }
warn() { echo "  ⚠️  $*"; WARN=$((WARN+1)); }
bad()  { echo "  🚨 $*"; BAD=$((BAD+1)); }
info() { echo "     $*"; }
sec()  { echo; echo "━━ $* ━━"; }
DAYS="${DAYS:-30}"
# SSH 로그는 수십만 줄이라 메모리에 담지 않고 한 번만 훑어서 '성공한 로그인' 줄과 실패 건수만 남김 (1GB 서버 대비)
sshlog() {
  if journalctl -u ssh -u sshd -n 1 --no-pager -q 2>/dev/null | grep -q .; then
    timeout 120 nice journalctl -u ssh -u sshd --since "-${DAYS} days" --no-pager -o short 2>/dev/null
  else
    timeout 120 nice grep -h sshd /var/log/auth.log /var/log/auth.log.1 2>/dev/null
  fi
}
J="$(sshlog | awk '/Accepted (password|publickey|keyboard-interactive)/{print; next}
  /Failed password|Invalid user|authentication failure|preauth/{n++} END{print "FAILCOUNT " n+0}')"

sec "1. SSH 설정"
T="$(sshd -T 2>/dev/null)"
if [ -z "$T" ]; then bad "sshd 설정을 읽지 못함 → sshd -t 로 오류 확인"; else
v() { awk -v k="$1" '$1==k{print $2; exit}' <<<"$T"; }
[ "$(v passwordauthentication)" = no ] && ok "비밀번호 로그인 차단 (키로만 접속)" || bad "비밀번호 로그인 허용 중 → bash ~/ssh_harden.sh 로 키 전용 설정"
case "$(v permitrootlogin)" in
  no|prohibit-password|without-password) ok "root 는 키로만 로그인 ($(v permitrootlogin))";;
  *) bad "root 비밀번호 로그인 허용 ($(v permitrootlogin))";;
esac
[ "$(v kbdinteractiveauthentication)" = no ] && ok "키보드 대화형 인증 꺼짐" || warn "키보드 대화형 인증 켜짐 ($(v kbdinteractiveauthentication))"
[ "$(v permitemptypasswords)" = no ] && ok "빈 비밀번호 금지" || bad "빈 비밀번호 허용"
info "SSH 포트: $(awk '$1=="port"{print $2}' <<<"$T" | paste -sd, -) · MaxAuthTries $(v maxauthtries)"
fi
for f in /root/.ssh/authorized_keys /home/*/.ssh/authorized_keys; do
  [ -s "$f" ] || continue
  n=$(grep -cvE '^\s*(#|$)' "$f")
  info "등록된 키 ($f): ${n}개 — 내가 만든 키만 있어야 함"
  ssh-keygen -lf "$f" 2>/dev/null | awk '{printf "       %s %s %s\n", $4, $2, $3}'
  [ "$(stat -c %a "$f")" -le 600 ] || warn "$f 권한이 너무 넓음 ($(stat -c %a "$f")) → chmod 600 $f"
done

sec "2. 로그인 기록 (최근 ${DAYS}일)"
ACC="$(grep -E 'Accepted (password|publickey|keyboard-interactive)' <<<"$J")"
if [ -z "$ACC" ]; then info "기록 없음 (로그 보관 기간이 짧을 수 있음)"; else
  sed -E 's/.*Accepted ([a-z-]+) for ([^ ]+) from ([^ ]+).*/\1 \2 \3/' <<<"$ACC" | sort | uniq -c | sort -rn | head -15 \
    | awk '{printf "     %3s회  방식 %-10s 계정 %-8s IP %s\n", $1, $2, $3, $4}'
  info "↑ IP 가 전부 내 통신사(SKT 211.235.x / 223.39.x 등)·내 와이파이인지 확인"
  grep -q 'Accepted password' <<<"$ACC" && bad "비밀번호로 성공한 로그인이 있음 — 본인인지 확인 필요" || ok "성공한 로그인은 모두 키 방식"
fi
info "마지막 로그인 5개:"
last -n 5 -a -i 2>/dev/null | grep -vE '^(wtmp|$)' | sed 's/^/       /'
info "지금 접속 중: $(who | awk '{print $1"("$5")"}' | paste -sd' ' -)"

sec "3. 공격 시도와 차단"
info "로그인 실패/잘못된 계정 시도: $(awk '$1=="FAILCOUNT"{print $2}' <<<"$J")건 (최근 ${DAYS}일, 많아도 정상 — 인터넷 전체가 자동으로 두드림)"
if systemctl is-active --quiet fail2ban 2>/dev/null; then
  S="$(fail2ban-client status sshd 2>/dev/null)"
  ok "fail2ban 작동 중 — 지금 차단 $(awk -F: '/Currently banned/{gsub(/ /,"",$2);print $2}' <<<"$S")개 · 누적 $(awk -F: '/Total banned/{gsub(/ /,"",$2);print $2}' <<<"$S")개"
  fail2ban-client status 2>/dev/null | grep -q recidive && ok "상습범 장기 차단(recidive) 켜짐" || warn "recidive 꺼짐 → printf 'y\\nn\\nn\\nn\\n' | bash ~/ssh_harden.sh"
else
  bad "fail2ban 꺼짐 → systemctl enable --now fail2ban"
fi

sec "4. 방화벽 · 열린 포트"
if command -v ufw >/dev/null && ufw status | grep -q 'Status: active'; then
  ok "ufw 방화벽 켜짐 — 허용: $(ufw status | awk '/ALLOW/ && !/\(v6\)/{print $1}' | sort -u | paste -sd' ' -)"
else
  warn "ufw 방화벽 꺼짐 (네이버 ACG 만 사용 중) → ufw allow 22/tcp && ufw --force enable"
fi
info "외부에서 접속 가능한 포트 (0.0.0.0 / ::):"
PUB="$(ss -H -tulnp 2>/dev/null | awk '$5 !~ /^(127\.|\[::1\]|::1)/' )"
[ -n "$PUB" ] && awk '{split($5,a,":"); p=a[length(a)]; match($0,/users:\(\("[^"]+"/); prog=substr($0,RSTART+9,RLENGTH-10); printf "       %-4s %-6s %s\n", $1, p, prog}' <<<"$PUB" | sort -u
UFW_ON=0; command -v ufw >/dev/null && ufw status | grep -q 'Status: active' && UFW_ON=1
ALLOWED=" $(ufw status 2>/dev/null | awk '/ALLOW/{split($1,a,"/"); print a[1]}' | sort -u | paste -sd' ' -) "
EXTRA=""; BLOCKED=""
for p in $(awk '{split($5,a,":"); print a[length(a)], $0}' <<<"$PUB" | grep -vE 'sshd|systemd-resolve|chronyd|dhclient|systemd-network|"ssh"' | awk '{print $1}' | sort -un); do
  if [ "$UFW_ON" = 1 ] && [[ "$ALLOWED" != *" $p "* ]]; then BLOCKED+="$p "; else EXTRA+="$p "; fi
done
[ -z "$EXTRA" ] && ok "SSH 외에 외부에서 들어올 수 있는 서비스 없음" || warn "SSH 외에 외부로 열린 포트: ${EXTRA}— 모르는 프로그램이면 알려주세요"
[ -n "$BLOCKED" ] && info "${BLOCKED}포트는 프로그램이 열어 뒀지만 ufw 가 막고 있음 (안전)"
if ss -H -tlnp 2>/dev/null | grep -q '"rpcbind"'; then
  info "rpcbind(111) 는 NFS 용이라 이 서버엔 필요 없음 → 꺼도 됨: systemctl disable --now rpcbind rpcbind.socket"
fi

sec "5. 업데이트"
UP="$(apt list --upgradable 2>/dev/null | grep -c upgradable)"
SECUP="$(apt list --upgradable 2>/dev/null | grep -c -- '-security')"
LAST="$(stat -c %Y /var/lib/apt/periodic/update-success-stamp /var/lib/apt/lists/*_InRelease 2>/dev/null | sort -n | tail -1)"
AGE=0; [ -n "$LAST" ] && AGE=$(( ( $(date +%s) - LAST ) / 86400 ))
[ "$SECUP" -eq 0 ] && ok "대기 중인 보안 업데이트 없음 (전체 대기 ${UP}개)" || warn "보안 업데이트 ${SECUP}개 대기 (전체 ${UP}개) → 아래 '조치' 명령"
if [ "$AGE" -gt 3 ]; then
  warn "업데이트 목록이 ${AGE}일 전 것 (자동 업데이트가 안 돌고 있음) → systemctl enable --now apt-daily.timer apt-daily-upgrade.timer"
  info "타이머 상태: apt-daily $(systemctl is-enabled apt-daily.timer 2>/dev/null) · apt-daily-upgrade $(systemctl is-enabled apt-daily-upgrade.timer 2>/dev/null)"
fi
[ -f /var/run/reboot-required ] && warn "재시작 필요 ($(paste -sd' ' /var/run/reboot-required.pkgs 2>/dev/null | cut -c1-80)) → reboot" || ok "재시작 필요 없음"
systemctl is-enabled --quiet unattended-upgrades 2>/dev/null && grep -q '"1"' /etc/apt/apt.conf.d/20auto-upgrades 2>/dev/null \
  && ok "자동 보안 업데이트 켜짐" || warn "자동 보안 업데이트 꺼짐 → dpkg-reconfigure -f noninteractive unattended-upgrades"
info "커널 $(uname -r) · 켜진 지 $(uptime -p | sed 's/up //')"

sec "6. 계정"
U0="$(awk -F: '$3==0 && $1!="root"{print $1}' /etc/passwd)"
[ -z "$U0" ] && ok "root 권한(UID 0) 계정은 root 하나뿐" || bad "root 권한 계정이 더 있음: $U0"
LOGIN="$(awk -F: '$7 !~ /(nologin|false|sync|shutdown|halt)$/ {print $1}' /etc/passwd | paste -sd' ' -)"
info "로그인 가능한 계정: $LOGIN"
[ "$LOGIN" = root ] && ok "로그인 가능한 계정은 root 뿐" || warn "root 외 로그인 가능 계정: $(tr ' ' '\n' <<<"$LOGIN" | grep -vx root | paste -sd' ' -) — 내가 만든 게 아니면 알려주세요"
PW="$(awk -F: '$2 ~ /^\$/ {print $1}' /etc/shadow | paste -sd' ' -)"
info "비밀번호가 설정된 계정: ${PW:-없음} (키 전용이라 SSH 로는 못 씀)"
SUDO="$(getent group sudo admin wheel 2>/dev/null | awk -F: '{print $4}' | tr ',' '\n' | grep -v '^$' | sort -u | paste -sd' ' -)"
[ -z "$SUDO" ] && ok "sudo 그룹 사용자 없음" || warn "sudo 권한 사용자: $SUDO"
NEWF="$(find /etc/passwd /etc/shadow /etc/group /etc/sudoers /etc/sudoers.d -newermt '-7 days' 2>/dev/null | paste -sd' ' -)"
[ -z "$NEWF" ] && ok "최근 7일간 계정·sudo 설정 변경 없음" || warn "최근 7일 안에 바뀐 계정 파일: $NEWF (업데이트나 내가 한 작업이면 정상)"

sec "7. 자동 실행 (백도어 흔적)"
[ -s /etc/ld.so.preload ] && bad "/etc/ld.so.preload 존재 (루트킷 흔적일 수 있음): $(cat /etc/ld.so.preload)" || ok "ld.so.preload 없음"
CR=""
for u in $(cut -d: -f1 /etc/passwd); do
  c="$(crontab -l -u "$u" 2>/dev/null | grep -vE '^\s*(#|$)')"; [ -n "$c" ] && CR+="$u: $c"$'\n'
done
CRD="$(grep -lvE '^\s*(#|$)' /etc/cron.d/* 2>/dev/null | xargs -r -n1 basename | grep -vE '^(e2scrub_all|sysstat|popularity-contest|\.placeholder)$' | paste -sd' ' -)"
[ -z "$CR" ] && ok "사용자 crontab 없음" || { warn "사용자 crontab 있음 — 내가 넣은 게 아니면 알려주세요:"; sed 's/^/       /' <<<"$CR"; }
[ -z "$CRD" ] && ok "/etc/cron.d 에 낯선 작업 없음" || info "/etc/cron.d: $CRD"
UNITS="$(find /etc/systemd/system /lib/systemd/system /usr/lib/systemd/system -maxdepth 1 -name '*.service' -newermt '-30 days' 2>/dev/null | xargs -r -n1 basename | sort -u | paste -sd' ' -)"
CUSTOM="$(find /etc/systemd/system -maxdepth 1 -type f -name '*.service' 2>/dev/null | xargs -r -n1 basename | paste -sd' ' -)"
info "직접 만든 서비스(/etc/systemd/system): ${CUSTOM:-없음} (nsight-agent = 네이버 클라우드 모니터링 에이전트)"
OTHER="$(tr ' ' '\n' <<<"$CUSTOM" | grep -vE '^(gatebot\.service|upgrade-now\.service|nsight-agent\.service)?$' | paste -sd' ' -)"
[ -z "$OTHER" ] && ok "gatebot 외에 직접 만든 서비스 없음" || warn "모르는 서비스면 알려주세요: $OTHER"
[ -n "$UNITS" ] && info "최근 30일 새로 생기거나 바뀐 서비스: $UNITS (업데이트로 바뀐 것도 포함)"
KEYS_NEW="$(find /root/.ssh /home/*/.ssh -name authorized_keys -newermt '-30 days' 2>/dev/null | paste -sd' ' -)"
[ -z "$KEYS_NEW" ] && ok "최근 30일간 SSH 키 파일 변경 없음" || info "최근 30일 안에 바뀐 키 파일: $KEYS_NEW (내가 키를 추가했으면 정상)"
for rc in /root/.bashrc /root/.profile; do
  grep -qE 'curl|wget|base64 -d|/dev/tcp|nc -e' "$rc" 2>/dev/null && bad "$rc 에 수상한 명령 (다운로드/역접속)"
done

sec "8. 수상한 프로세스"
info "CPU 사용 상위 5:"
ps -eo pid,user,pcpu,pmem,etime,comm --sort=-pcpu | head -6 | sed 's/^/       /'
HOT="$(ps -eo pcpu=,comm= --sort=-pcpu | awk '$1>70{print $2"("$1"%)"}' | paste -sd' ' -)"
[ -z "$HOT" ] && ok "CPU 를 계속 많이 쓰는 프로세스 없음 (채굴기 흔적 없음)" || warn "CPU 70% 이상: $HOT — 채굴기 의심, 알려주세요"
EXES="$(for d in /proc/[0-9]*; do x="$(readlink "$d/exe" 2>/dev/null)" || continue; echo "${d#/proc/} $x"; done)"
SUS="$(grep -E ' /(tmp|var/tmp|dev/shm|run/user)/| \(deleted\)' <<<"$EXES" | grep -vE 'memfd:|/snap/' \
  | grep -vE ' /usr/(s?bin|lib|libexec)/[^ ]+ \(deleted\)$' | head -5)"
STALE="$(grep -E ' /usr/(s?bin|lib|libexec)/[^ ]+ \(deleted\)$' <<<"$EXES" | awk '{print $2}' | xargs -r -n1 basename | sort -u | paste -sd' ' -)"
[ -z "$SUS" ] && ok "임시 폴더나 지워진 낯선 파일에서 도는 프로세스 없음" || { bad "수상한 실행 위치 (PID 경로):"; sed 's/^/       /' <<<"$SUS"; }
[ -n "$STALE" ] && warn "업데이트로 교체된 프로그램이 옛 버전으로 실행 중: ${STALE} — 해킹 아님, reboot 하면 해결"
info "root 로 오래 도는 python (내 봇이 아니면 무엇인지 확인):"
ps -eo pid=,user=,etime=,args= | awk '$2=="root" && $4 ~ /python/' | cut -c1-110 | sed 's/^/       /' | head -5
EXE="$(find /tmp /var/tmp /dev/shm -type f -perm -u+x 2>/dev/null | head -5 | paste -sd' ' -)"
[ -z "$EXE" ] && ok "임시 폴더에 실행 파일 없음" || warn "임시 폴더 실행 파일: $EXE"
info "외부와 연결 중인 프로그램:"
ss -H -tnp state established 2>/dev/null | awk '{match($0,/users:\(\("[^"]+"/); prog=substr($0,RSTART+9,RLENGTH-10); print prog}' | sort | uniq -c | sort -rn | head -8 \
  | awk '{printf "       %s개  %s\n", $1, $2}'
info "(sshd = 내 접속, python3 = gatebot 이면 정상)"

sec "9. gatebot"
if systemctl list-unit-files gatebot.service >/dev/null 2>&1 && [ -d /opt/gatebot ]; then
  systemctl is-active --quiet gatebot && ok "gatebot 작동 중 (재시작 $(systemctl show gatebot -p NRestarts --value)회)" || warn "gatebot 꺼짐 → systemctl status gatebot"
  [ "$(systemctl show gatebot -p User --value)" = gatebot ] && ok "전용 계정 gatebot 으로 실행 (root 아님)" || warn "gatebot 이 root 로 실행 중 → 설치 스크립트 다시 실행"
  E=/opt/gatebot/.env
  if [ -f "$E" ]; then
    P="$(stat -c '%a %U' "$E")"
    [[ "$P" =~ ^(600|400)\  ]] && ok ".env 권한 $P (나만 읽기)" || bad ".env 권한이 넓음 ($P) → chmod 600 $E"
    g() { grep -E "^$1=" "$E" | tail -1 | cut -d= -f2- | sed -E 's/[[:space:]]+#.*//' | tr -d '"'"'"' '; }
    info "DRY_RUN=$(g DRY_RUN) · MANUAL_TRADING=$(g MANUAL_TRADING) · MANUAL_MAX_USDT=$(g MANUAL_MAX_USDT) · 하루 손실 한도 $(g DAILY_LOSS_LIMIT_USDT) USDT"
  else warn ".env 없음"; fi
  H="$(grep -cE 'GATE_(KEY|SECRET)|TELEGRAM_TOKEN|KIS_' /root/.bash_history 2>/dev/null)"; H="${H:-0}"
  [ "$H" -eq 0 ] && ok "명령 기록(.bash_history)에 키 흔적 없음" || warn "명령 기록에 키 관련 줄 ${H}개 → 설치 스크립트를 다시 실행하면 지워짐"
  ERR="$(journalctl -u gatebot --since '-24 hours' --no-pager 2>/dev/null | grep -ciE 'error|오류|traceback')"
  info "최근 24시간 봇 로그의 오류: ${ERR}건 (Gate.io 일시 장애면 정상)"
  info "API 키 권한 확인은 Gate.io 웹에서: 출금 꺼짐 · IP 화이트리스트 = $(curl -fsS -m 5 https://api.ipify.org 2>/dev/null || echo '서버 공인 IP')"
else
  info "gatebot 미설치"
fi
if [ -e /root/kis-bot ] || [ -f /etc/systemd/system/kisbot.service ]; then warn "옛 KIS 봇이 남아 있음 (키가 들어 있을 수 있음) → 설치 스크립트를 다시 실행하면 정리됨"; fi

sec "10. 자원"
info "디스크 $(df -h / | awk 'NR==2{print $5" 사용 ("$4" 남음)"}') · 메모리 $(free -m | awk '/Mem/{printf "%d/%dMB", $3, $2}') · 스왑 $(free -m | awk '/Swap/{printf "%d/%dMB", $3, $2}')"
[ "$(df --output=pcent / | tail -1 | tr -dc 0-9)" -lt 85 ] && ok "디스크 여유 충분" || warn "디스크 85% 이상 사용"
OOM="$(journalctl -k --since '-7 days' --no-pager 2>/dev/null | grep -ci 'out of memory')"
[ "$OOM" -eq 0 ] && ok "최근 7일 메모리 부족(OOM) 없음" || warn "최근 7일 메모리 부족 ${OOM}회"

echo
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
if [ "$BAD" -gt 0 ]; then echo "  결과: 🚨 위험 ${BAD}개 · ⚠️ 주의 ${WARN}개 — 🚨 항목을 화면 그대로 보내 주세요"
elif [ "$WARN" -gt 0 ]; then echo "  결과: 위험 없음 · ⚠️ 주의 ${WARN}개 (각 줄의 → 뒤 명령으로 조치)"
else echo "  결과: ✅ 전부 정상"; fi
echo "  보안 업데이트 한 번에: DEBIAN_FRONTEND=noninteractive apt-get update -qq && apt-get -y -o Dpkg::Options::=--force-confold upgrade"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
