cudy_tr3600_check_image() {
	local image="$1" dir=sysupgrade-cudy_tr3600-v1
	[ "$(tar xOf "$image" "$dir/CONTROL")" = "BOARD=cudy_tr3600-v1" ] &&
		[ "$(identify_tar "$image" cat "$dir/kernel")" = fit ] &&
		[ "$(identify_tar "$image" cat "$dir/root")" = squashfs ] &&
		nand_verify_tar_file "$image" cat
}

cudy_tr3600_write_volume() {
	local file="$1" dev="$2" size expected actual
	size=$(wc -c < "$file") || return 1
	ubiupdatevol "/dev/$dev" "$file" || return 1
	expected=$(sha256sum < "$file") || return 1
	# Dynamic UBI volumes may be larger than their payload.
	actual=$(set -o pipefail; head -c "$size" "/dev/$dev" | sha256sum) || return 1
	[ "$expected" = "$actual" ] || {
		echo "Readback mismatch on $dev"
		return 1
	}
}

cudy_tr3600_stage_config() (
	local data="$1" mp="$2" marker="$2/.tr3600-slot-$3" pending
	mkdir "$mp" && mount -t ubifs "/dev/$data" "$mp" || return 1
	pending=
	trap '[ -z "$pending" ] || rm -f "$pending"; umount "$mp" || exit 1' EXIT
	[ ! -L "$marker" ] && { [ ! -e "$marker" ] || [ -f "$marker" ]; } || return 1
	pending=$(mktemp "$marker.XXXXXX") || return 1
	[ -z "$UPGRADE_BACKUP" ] || cp "$UPGRADE_BACKUP" "$pending" || return 1
	mv -f "$pending" "$marker" || return 1
	pending=
	sync
)

cudy_tr3600_upgrade() (
	local image="$1" params=/sys/module/boot_param/parameters
	local current next suffix kernel root ubi envdev data kdev rdev tmp
	local leb free ksize rsize kneed rneed kgrow rgrow env_slot env_invalid backup_bytes

	cudy_tr3600_check_image "$image" || return 1
	if [ -n "$UPGRADE_BACKUP" ]; then
		[ -f "$UPGRADE_BACKUP" ] && [ -s "$UPGRADE_BACKUP" ] &&
			backup_bytes=$(set -o pipefail; gzip -dc "$UPGRADE_BACKUP" | wc -c) &&
			[ "$backup_bytes" -ge 512 ] &&
			tar tzf "$UPGRADE_BACKUP" > /dev/null || {
			echo "Cannot read the TR3600 configuration backup"
			return 1
		}
	fi
	[ "$(cat "$params/dual_boot")" = Y ] || return 1
	current=$(cat "$params/boot_image_slot") || return 1
	next=$(cat "$params/upgrade_image_slot") || return 1
	case "$current:$next:$(cat "$params/boot_kernel_part"):$(cat "$params/boot_rootfs_part")" in
	0:1:kernel:rootfs) suffix=2 ;;
	1:0:kernel2:rootfs2) suffix= ;;
	*) echo "Inconsistent TR3600 boot slot"; return 1 ;;
	esac
	kernel="kernel$suffix"
	root="rootfs$suffix"
	[ "$(cat "$params/upgrade_kernel_part")" = "$kernel" ] &&
		[ "$(cat "$params/upgrade_rootfs_part")" = "$root" ] &&
		[ "$(cat "$params/env_part")" = u-boot-env ] &&
		[ "$(cat "$params/rootfs_data_part")" = rootfs_data ] || return 1

	ubi=$(nand_find_ubi ubi)
	[ -n "$ubi" ] || return 1
	envdev=$(nand_find_volume "$ubi" u-boot-env)
	data=$(nand_find_volume "$ubi" rootfs_data)
	kdev=$(nand_find_volume "$ubi" "$kernel")
	rdev=$(nand_find_volume "$ubi" "$root")
	[ -n "$envdev" ] && [ -n "$data" ] && [ -n "$kdev" ] && [ -n "$rdev" ] || return 1

	tmp=$(mktemp -d /tmp/tr3600-upgrade.XXXXXX) || return 1
	trap 'rm -f "$tmp/kernel" "$tmp/root" "$tmp/env.config"; rmdir "$tmp/data" "$tmp" 2>/dev/null || :' EXIT
	printf '/dev/%s 0 0x80000 0x80000 1\n' "$envdev" > "$tmp/env.config" || return 1
	env_slot=$(fw_printenv -c "$tmp/env.config" -n dual_boot.current_slot) &&
		env_invalid=$(fw_printenv -c "$tmp/env.config" -n "dual_boot.slot_${current}_invalid") &&
		[ "$env_slot" = "$current" ] && [ "$env_invalid" = 0 ] || return 1

	# Extract fixed members, and finish all capacity checks before touching flash.
	tar xOf "$image" sysupgrade-cudy_tr3600-v1/kernel > "$tmp/kernel" &&
		tar xOf "$image" sysupgrade-cudy_tr3600-v1/root > "$tmp/root" || return 1
	ksize=$(wc -c < "$tmp/kernel") && rsize=$(wc -c < "$tmp/root") || return 1
	leb=$(cat "/sys/class/ubi/$kdev/usable_eb_size") || return 1
	[ "$leb" -gt 0 ] && [ "$(cat "/sys/class/ubi/$rdev/usable_eb_size")" = "$leb" ] || return 1
	free=$(cat "/sys/class/ubi/$ubi/avail_eraseblocks") || return 1
	kneed=$(cat "/sys/class/ubi/$kdev/reserved_ebs") || return 1
	rneed=$(cat "/sys/class/ubi/$rdev/reserved_ebs") || return 1
	kgrow=$(( (ksize + leb - 1) / leb - kneed ))
	rgrow=$(( (rsize + leb - 1) / leb - rneed ))
	[ "$((kgrow + rgrow))" -le "$free" ] || {
		echo "Insufficient free UBI eraseblocks for the inactive TR3600 slot"
		return 1
	}

	# U-Boot must not fall back to a partially written inactive slot.
	fw_setenv -c "$tmp/env.config" "dual_boot.slot_${next}_invalid" 1 || return 1
	nand_remove_ubiblock "$kdev" && nand_remove_ubiblock "$rdev" || return 1
	if [ "$kgrow" -gt "$free" ]; then
		ubirsvol "/dev/$ubi" -N "$root" -s "$rsize" || return 1
	elif [ "$rgrow" -gt "$free" ]; then
		ubirsvol "/dev/$ubi" -N "$kernel" -s "$ksize" || return 1
	fi
	[ "$kgrow" -le 0 ] || ubirsvol "/dev/$ubi" -N "$kernel" -s "$ksize" || return 1
	[ "$rgrow" -le 0 ] || ubirsvol "/dev/$ubi" -N "$root" -s "$rsize" || return 1
	cudy_tr3600_write_volume "$tmp/root" "$rdev" &&
		cudy_tr3600_write_volume "$tmp/kernel" "$kdev" || return 1

	# Stage only this destination slot's configuration. Its first boot consumes it.
	cudy_tr3600_stage_config "$data" "$tmp/data" "$next" || return 1

	fw_setenv -c "$tmp/env.config" -s - <<-EOF
		dual_boot.slot_${next}_invalid 0
		dual_boot.current_slot $next
	EOF
)
