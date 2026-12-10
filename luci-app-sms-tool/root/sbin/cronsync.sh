#!/bin/sh

[ -e /etc/crontabs/root ] || touch /etc/crontabs/root

SLED="${1:-$(uci -q get sms_tool.general.lednotify)}"
if [ "x$SLED" != "x1" ]; then
	if grep -q "smsled" /etc/crontabs/root; then
		grep -v "/init.d/smsled" /etc/crontabs/root > /tmp/new_cron
		mv /tmp/new_cron /etc/crontabs/root
		/etc/init.d/cron restart
	fi
	exit 0
fi

if ! grep -q "smsled" /etc/crontabs/root; then
	PTR="${2:-$(uci -q get sms_tool.general.prestart)}"
	[ -n "$PTR" ] || PTR=6
	echo "1 */$PTR * * * /etc/init.d/smsled enable" >> /etc/crontabs/root
	/etc/init.d/cron restart
fi

exit 0
