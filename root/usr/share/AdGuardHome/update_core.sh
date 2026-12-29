#!/bin/bash
PATH="/usr/sbin:/usr/bin:/sbin:/bin"
binpath=$(uci get AdGuardHome.AdGuardHome.binpath)
if [ -z "$binpath" ]; then
uci set AdGuardHome.AdGuardHome.binpath="/tmp/AdGuardHome/AdGuardHome"
binpath="/tmp/AdGuardHome/AdGuardHome"
fi
mkdir -p ${binpath%/*}
upxflag=$(uci get AdGuardHome.AdGuardHome.upxflag 2>/dev/null)

check_wgetcurl(){
	echo "Checking for wget or curl..."
	# Set User-Agent as curl 8.0.0, otherwise GitHub may return JSON with no line-breaks
	which wget && downloader="wget -U 'curl/8.0.0' --no-check-certificate -T 20 -O" && return
	which curl && downloader="curl -L -k --retry 2 --connect-timeout 20 -o" && return
	[ -z "$1" ] && opkg update || (echo "Failed to run opkg update" && EXIT 1)
	[ -z "$1" ] && (opkg remove wget wget-nossl --force-depends ; opkg install wget ; check_wgetcurl 1 ;return)
	[ "$1" == "1" ] && (opkg install curl ; check_wgetcurl 2 ; return)
	echo "Error: curl and wget not found" && EXIT 1
}

# Resolve the tag of the newest stable release from a GitHub repository
# ("owner/repo").  The API is only a last resort here: api.github.com allows
# 60 unauthenticated requests per hour per source IP, which a shared proxy exit
# (OpenClash, mihomo, ...) exhausts quickly, and the update then aborts with
# "Failed to check latest version".  Following the releases/latest redirect is
# unlimited and, unlike releases.atom, it skips pre-releases.
latest_release_tag(){
	local repo="$1" tag=""
	if which curl >/dev/null 2>&1; then
		tag="$(curl -k -sIL -m 20 --retry 2 -o /dev/null -w '%{url_effective}' "https://github.com/$repo/releases/latest" 2>/dev/null | sed -n 's#.*/tag/##p')"
	fi
	if [ -z "$tag" ] && which wget >/dev/null 2>&1; then
		tag="$(wget -nv --no-check-certificate -T 20 --spider --server-response "https://github.com/$repo/releases/latest" 2>&1 | awk 'tolower($1)=="location:"{print $NF}' | sed -n 's#.*/tag/##p' | tail -n 1)"
	fi
	[ -z "$tag" ] && tag="$($downloader - "https://api.github.com/repos/$repo/releases/latest" 2>/dev/null | grep -E 'tag_name' | head -n 1 | cut -d '"' -f4)"
	echo "$tag" | tr -d '[:space:]'
}

check_latest_version(){
	check_wgetcurl
	echo "Check for update..."
	latest_ver="$(latest_release_tag AdguardTeam/AdGuardHome)"

	if [ -z "${latest_ver}" ]; then
		echo "Failed to check latest version, please try again later." && EXIT 1
	fi
	local_ver="$($binpath --version 2>/dev/null | grep -m 1 -oE '[v]{0,1}[0-9]+[.][Bbeta0-9\.\-]+')"
	echo "Local version: ${local_ver}. Latest version: ${latest_ver}."
	if [ "${latest_ver}"x != "${local_ver}"x ] || [ "$1" == "force" ]; then
		doupdate_core
	else
		echo "You're already using the latest version."
		if [ ! -z "$upxflag" ]; then
			filesize=$(ls -l $binpath | awk '{ print $5 }')
			if [ $filesize -gt 8000000 ]; then
				doupx
				mkdir -p "/tmp/AdGuardHomeupdate/AdGuardHome" >/dev/null 2>&1
				rm -fr /tmp/AdGuardHomeupdate/AdGuardHome/${binpath##*/}
				/tmp/upx-${upx_latest_ver}-${Arch}_linux/upx $upxflag $binpath -o /tmp/AdGuardHomeupdate/AdGuardHome/${binpath##*/}
				rm -rf /tmp/upx-${upx_latest_ver}-${Arch}_linux
				stop_core
				rm $binpath
				mv -f /tmp/AdGuardHomeupdate/AdGuardHome/${binpath##*/} $binpath
				/etc/init.d/AdGuardHome start
				echo "Finished"
			fi
		fi
		EXIT 0
	fi
}

doupx(){
	echo "Start running upx. It may take some time..."

	um="$(uname -m)"
	OPENWRT_ARCH="$(awk -F'=' '/^OPENWRT_ARCH=/{gsub(/"/,"",$2); split($2,a,"_"); print a[1]}' /etc/os-release)"
	case "$um" in
		i386)    Arch="i386" ;;
		i686)    Arch="i386"; echo "i686 use $Arch may have bug" ;;
		x86_64)  Arch="amd64" ;;
		aarch64) Arch="arm64" ;;
		arm*)    Arch="arm" ;;
		mips*)
			case "$OPENWRT_ARCH" in
				mips64el) Arch="mipsel"; echo "mips64el use $Arch may have bug" ;;   # 64‑bit little‑endian
				mips64)   Arch="mips"; echo "mips64 use $Arch may have bug"   ;;   # 64‑bit big‑endian
				mipsel)   Arch="mipsel"   ;;   # 32‑bit little‑endian
				mips)     Arch="mips"     ;;   # 32‑bit big‑endian
				*) echo "Error: unknown OpenWrt MIPS flavour '$OPENWRT_ARCH'"; exit 1 ;;
			esac
			;;
		ppc*) Arch="powerpc64le" ;;
		*) echo "Error: $um is not supported"; exit 1 ;;
	esac
	upx_ver="$(latest_release_tag upx/upx)"
	upx_latest_ver="${upx_ver#v}"
	$downloader /tmp/upx-${upx_latest_ver}-${Arch}_linux.tar.xz "https://github.com/upx/upx/releases/download/v${upx_latest_ver}/upx-${upx_latest_ver}-${Arch}_linux.tar.xz" 2>&1
	#tar xvJf
	which xz || (opkg list | grep ^xz || opkg update && opkg install xz) || (echo "Failed to install xz, it's required for installing upx." && EXIT 1)
	mkdir -p /tmp/upx-${upx_latest_ver}-${Arch}_linux
	xz -d -c /tmp/upx-${upx_latest_ver}-${Arch}_linux.tar.xz| tar -x -C "/tmp" >/dev/null 2>&1
	if [ ! -e "/tmp/upx-${upx_latest_ver}-${Arch}_linux/upx" ]; then
		echo "Failed to download upx."
		EXIT 1
	fi
	rm /tmp/upx-${upx_latest_ver}-${Arch}_linux.tar.xz
}

# Stop the core so the replacement binary is really loaded.  "stop nobackup" only
# reaches the script's own stop_service() (which restores dnsmasq and skips the
# backup): rc.common forwards the extra word as a procd instance name, so the
# delete fails with "instance nobackup (Not found)" and the running process
# survives on the inode that was just rm'ed.  A version update would then report
# success while the old core keeps serving until the next reboot.
stop_core(){
	local i pid
	# Match the core by the image it actually runs: "pidof AdGuardHome" and
	# "pgrep -f" also report the "/bin/sh /etc/rc.common /etc/init.d/AdGuardHome"
	# invocation and any shell whose command line mentions the path, and BusyBox
	# pgrep -x matches against the whole command line instead of the name.  A
	# "(deleted)" suffix means an earlier update left the core on the old inode.
	core_pids(){
		local d t
		for d in /proc/[0-9]*; do
			t="$(readlink "$d/exe" 2>/dev/null)" || continue
			case "$t" in
				"$binpath"|"$binpath (deleted)") echo "${d#/proc/}" ;;
			esac
		done
	}
	/etc/init.d/AdGuardHome stop nobackup
	ubus call service delete '{ "name": "AdGuardHome" }' >/dev/null 2>&1
	for i in 1 2 3 4 5 6 7 8; do
		[ -z "$(core_pids)" ] && return 0
		sleep 1
	done
	for pid in $(core_pids); do
		echo "Core $pid is still running after procd deleted the service, sending SIGTERM."
		kill "$pid" 2>/dev/null
	done
	for i in 1 2 3 4; do
		[ -z "$(core_pids)" ] && return 0
		sleep 1
	done
	echo "Warning: the core did not stop, the new binary is not active until the next restart."
}

doupdate_core(){
	echo "Updating core..."
	mkdir -p "/tmp/AdGuardHomeupdate"
	rm -rf /tmp/AdGuardHomeupdate/* >/dev/null 2>&1
	Arch=$(uci -q get AdGuardHome.AdGuardHome.arch)
	if [ -z "$Arch" ]; then
	um="$(uname -m)"
	OPENWRT_ARCH="$(awk -F'=' '/^OPENWRT_ARCH=/{gsub(/"/,"",$2); split($2,a,"_"); print a[1]}' /etc/os-release)"
	case "$um" in
		i386|i686)     Arch="386" ;;
		x86_64)        Arch="amd64" ;;
		aarch64)       Arch="arm64" ;;
		armv5*)        Arch="armv5" ;;
		armv6*)        Arch="armv6" ;;
		armv7*|armv8l) Arch="armv7" ;;
		mips*)
			case "$OPENWRT_ARCH" in
				mips64el) Arch="mips64le_softfloat" ;;   # 64‑bit little‑endian
				mips64)   Arch="mips64_softfloat"   ;;   # 64‑bit big‑endian
				mipsel)   Arch="mipsle_softfloat"   ;;   # 32‑bit little‑endian
				mips)     Arch="mips_softfloat"     ;;   # 32‑bit big‑endian
				*) echo "Error: unknown OpenWrt MIPS flavour '$OPENWRT_ARCH'"; exit 1 ;;
			esac
			;;
		ppc*)          Arch="ppc64le" ;;
		riscv|riscv64) Arch="riscv64" ;;
		*) echo "Error: $um is not supported"; exit 1 ;;
	esac
	fi
	echo "Start download..."
	downloadlinks=$(uci get AdGuardHome.AdGuardHome.downloadlinks 2>/dev/null)
	if [ -z "$downloadlinks" ]; then
		echo "No download links configured in UCI"
		EXIT 1
	fi
	# The list is edited in a LuCI textarea, so it usually carries CR line endings
	# (pasted from Windows) plus blank separators.  A separator then survives the
	# empty check below and is handed to wget/curl as a link: wget fails with
	# "Prepended http:// to '<CR>': Invalid host name", curl with "curl: (3) URL
	# rejected", and a file named after the stray CR is created in the update
	# directory.  Keep only lines that start with a URL scheme, which also drops
	# the "#"-commented alternatives, and trim the surrounding blanks.
	echo "$downloadlinks" | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' | grep -E '^[A-Za-z][A-Za-z0-9+._-]*://' >/tmp/AdG_links.txt
	if [ ! -s /tmp/AdG_links.txt ]; then
		echo "No valid download links configured in UCI"
		rm -f /tmp/AdG_links.txt
		EXIT 1
	fi
	while read link
	do
		[ -n "$link" ] || continue
		link="${link//\$\{latest_ver\}/$latest_ver}"
		link="${link//\$\{Arch\}/$Arch}"

		echo "Trying to download from: $link"
		$downloader /tmp/AdGuardHomeupdate/${link##*/} "$link" 2>&1
		if [ "$?" != "0" ]; then
			echo "Download failed. Trying next link..."
			rm -f /tmp/AdGuardHomeupdate/${link##*/}
		else
			local success="1"
			break
		fi
	done < "/tmp/AdG_links.txt"
	rm /tmp/AdG_links.txt
	[ -z "$success" ] && echo "All downloads failed." && EXIT 1
	if [ "${link##*.}" == "gz" ]; then
		tar -zxf "/tmp/AdGuardHomeupdate/${link##*/}" -C "/tmp/AdGuardHomeupdate/"
		if [ ! -e "/tmp/AdGuardHomeupdate/AdGuardHome" ]; then
			echo "Failed to download core."
			rm -rf "/tmp/AdGuardHomeupdate" >/dev/null 2>&1
			EXIT 1
		fi
		downloadbin="/tmp/AdGuardHomeupdate/AdGuardHome/AdGuardHome"
	else
		downloadbin="/tmp/AdGuardHomeupdate/${link##*/}"
	fi
	chmod 755 $downloadbin
	echo "Download successful."
	if [ -n "$upxflag" ]; then
		doupx
		/tmp/upx-${upx_latest_ver}-${Arch}_linux/upx $upxflag $downloadbin
		rm -rf /tmp/upx-${upx_latest_ver}-${Arch}_linux
	fi
	echo "Start copy to ${binpath}"
	stop_core
	rm -f "$binpath"
	mv -f "$downloadbin" "$binpath"
	if [ "$?" == "1" ]; then
		echo "Error: mv failed. Maybe not enough space. Please use upx or change bin path to /tmp/AdGuardHome."
		EXIT 1
	fi
	/etc/init.d/AdGuardHome start
	rm -rf "/tmp/AdGuardHomeupdate" >/dev/null 2>&1
	echo "Core updated successfully. New version: ${latest_ver}."
	EXIT 0
}

EXIT(){
	[ "$1" != "0" ] && touch /var/run/AdG_update_error
	exit $1
}

main(){
	# Check if already running
	if pgrep -f "/usr/share/AdGuardHome/update_core.sh" | grep -v "^$$$" > /dev/null; then
		echo "A task is already running."
		exit 2
	fi

	trap "EXIT 1" SIGTERM SIGINT
	rm /var/run/AdG_update_error 2>/dev/null

	check_latest_version $1
}

main $1
