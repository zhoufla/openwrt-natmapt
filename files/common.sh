#!/bin/bash
# Copyright (C) 2023 muink https://github.com/muink
#
# depends curl jsonfilter

CURL="$(command -v natmap-curl)"
# 静默进度条，仅保留错误输出：DDNS/通知每次调用都会刷几十行
# "% Total    % Received ..."，把 1MB 的 syslog 环形缓冲冲掉。
[ -n "$CURL" ] && CURL="$CURL -sS"

# JSON_EXPORT <json>
JSON_EXPORT() {
	for k in $ALL_PARAMS; do
		jsonfilter -qs "$1" -e "$k=@['$k']"
	done
}

# INIT_GLOBAL_VAR <var1> [var2] [var3] ...
INIT_GLOBAL_VAR() {
	for _key in "$@"; do
		eval "$_key=''"
	done
}
