#!/bin/sh
# Copyright 2026
# Licensed to the public under the Apache License 2.0.
#
# dockerman-compose 后台作业执行器（LuCI JS / ucode 版）
#
# 用法: compose-job.sh <key> <project-dir> <action>
#
# 说明:
#   docker compose 的 up/build/pull/down 等动作常常需要几十秒到几分钟，
#   直接在前端同步调用会撞上 ubus / uhttpd 的超时（默认 30s 左右），
#   因此这里统一丢到后台执行，把输出写进日志文件，前端只做增量轮询。
#
#   状态文件 /var/run/dockerman-compose/<key>.status 为 key=value 行格式：
#     state=running|done|error
#     action=...
#     dir=...
#     rc=...
#     pid=...
#     started=<epoch>
#     ended=<epoch>
#
#   日志文件 /var/run/dockerman-compose/<key>.log 为纯文本（stdout+stderr 合并）。

PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH
umask 022

KEY="$1"
DIR="$2"
ACTION="$3"

RUNDIR="/var/run/dockerman-compose"
LOG="$RUNDIR/$KEY.log"
STATUS="$RUNDIR/$KEY.status"
LOCK="$RUNDIR/$KEY.lock"

if [ -z "$KEY" ] || [ -z "$DIR" ] || [ -z "$ACTION" ]; then
	echo "usage: $0 <key> <dir> <action>" >&2
	exit 2
fi

mkdir -p "$RUNDIR" 2>/dev/null

# 同一个项目同时只允许一个作业
if ! mkdir "$LOCK" 2>/dev/null; then
	echo "another job is running for $KEY" >&2
	exit 3
fi

STARTED=$(date +%s)
STATUS_TMP="$STATUS.tmp"

write_status() {
	# $1=state $2=rc
	{
		echo "state=$1"
		echo "action=$ACTION"
		echo "dir=$DIR"
		echo "rc=$2"
		echo "pid=$$"
		echo "started=$STARTED"
		echo "ended=$ENDED"
	} > "$STATUS_TMP" 2>/dev/null && mv -f "$STATUS_TMP" "$STATUS" 2>/dev/null
}

cleanup() {
	rmdir "$LOCK" 2>/dev/null
}
trap 'cleanup' EXIT INT TERM HUP

ENDED=""
write_status running ""

# ---------------------------------------------------------------- compose 命令
# 优先使用 docker compose 插件，退回到独立的 docker-compose
compose_cmd() {
	if docker compose version >/dev/null 2>&1; then
		docker compose "$@"
	elif command -v docker-compose >/dev/null 2>&1; then
		docker-compose "$@"
	else
		echo "docker compose: command not found" >&2
		return 127
	fi
}

case "$ACTION" in
	up)      set -- up -d ;;
	build)   set -- build ;;
	pull)    set -- pull ;;
	start)   set -- start ;;
	stop)    set -- stop ;;
	restart) set -- restart ;;
	down)    set -- down --remove-orphans ;;
	config)  set -- config -q ;;
	logs)    set -- logs --tail=200 --no-color ;;
	ps)      set -- ps -a ;;
	*)
		echo "unknown action: $ACTION" >&2
		ENDED=$(date +%s)
		write_status error 2
		exit 2
		;;
esac

cd "$DIR" 2>/dev/null || {
	echo "cannot enter directory: $DIR" >&2
	ENDED=$(date +%s)
	write_status error 1
	exit 1
}

{
	echo "==== $(date '+%Y-%m-%d %H:%M:%S') ===="
	echo "project: $DIR"
	echo "action : $ACTION"
	if docker compose version >/dev/null 2>&1; then
		echo "command: docker compose $*"
	else
		echo "command: docker-compose $*"
	fi
	echo "----------------------------------------"
} > "$LOG"

compose_cmd "$@" >> "$LOG" 2>&1
RC=$?

echo "----------------------------------------" >> "$LOG"
echo "exit code: $RC" >> "$LOG"
echo "==== $(date '+%Y-%m-%d %H:%M:%S') ====" >> "$LOG"

ENDED=$(date +%s)
if [ "$RC" -eq 0 ]; then
	write_status done "$RC"
else
	write_status error "$RC"
fi

exit 0
