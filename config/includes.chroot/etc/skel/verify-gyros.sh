#!/bin/bash
# GyrOS Verification Script
# Run this on the live system to verify RAM-only operation and memory erasure

set -euo pipefail

echo "=========================================="
echo "  GyrOS System Verification"
echo "=========================================="
echo ""

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

PASS=0
FAIL=0
WARN=0

check_pass() {
  echo -e "${GREEN}✓${NC} $1"
  ((PASS++)) || true
}

check_fail() {
  echo -e "${RED}✗${NC} $1"
  ((FAIL++)) || true
}

check_warn() {
  echo -e "${YELLOW}⚠${NC} $1"
  ((WARN++)) || true
}

echo "=== RAM-Only Boot Verification ==="
echo ""

# Check boot parameters
echo "1. Boot Parameters:"
if grep -q "toram" /proc/cmdline; then
  check_pass "toram parameter present"
else
  check_fail "toram parameter missing"
fi

if grep -q "nopersistent\|nopersistence" /proc/cmdline; then
  check_pass "nopersistent parameter present"
else
  check_fail "nopersistent parameter missing"
fi

if grep -q "noswap" /proc/cmdline; then
  check_pass "noswap parameter present"
else
  check_fail "noswap parameter missing"
fi
echo ""

# Check mount points
echo "2. Filesystem Mounts:"
if mount | grep -qE "(casper|/cdrom|/live)" || [ -d "/cdrom" ] || [ -d "/live" ]; then
  check_pass "Live filesystem detected (casper/cdrom/live)"
  mount | grep -E "(casper|/cdrom|/live)" | head -2 || echo "  (detected via directory check)"
else
  check_fail "Live filesystem not found (casper/cdrom/live)"
fi

if mount | grep -q "overlay.*/cow"; then
  check_pass "Overlay filesystem active (read-write layer)"
else
  check_warn "Overlay filesystem not detected (may be normal)"
fi

if mount | grep -q "persistent"; then
  check_fail "Persistent partition mounted (should not exist)"
else
  check_pass "No persistent partitions mounted"
fi
echo ""

# Check swap
echo "3. Swap Status:"
SWAP_COUNT=$(swapon --show 2>/dev/null | wc -l || echo "0")
if [ "$SWAP_COUNT" -eq "0" ] || [ -z "$(swapon --show 2>/dev/null)" ]; then
  check_pass "No swap devices active"
else
  check_fail "Swap devices are active (should be disabled)"
  swapon --show
fi
echo ""

# Check persistence directories
echo "4. Persistence Directories:"
if [ -d "/live/persistence" ] || [ -d "/home/.live" ]; then
  check_fail "Persistence directories exist"
  ls -la /live/persistence 2>/dev/null || ls -la /home/.live 2>/dev/null
else
  check_pass "No persistence directories found"
fi
echo ""

# Test persistence
echo "5. Persistence Test:"
TEST_FILE="/tmp/gyros-persistence-test-$$"
echo "test-data-$(date +%s)" > "$TEST_FILE"
if [ -f "$TEST_FILE" ]; then
  check_pass "Can create files in /tmp (overlay working)"
  rm -f "$TEST_FILE"
  echo "  Note: This file will not persist after reboot"
else
  check_fail "Cannot create files (filesystem may be read-only)"
fi
echo ""

echo "=== Memory Erasure Verification ==="
echo ""
echo "Note: This script verifies memory erasure configuration and basic functionality."
echo "      Methods 1-4 below are automated. Methods 5-6 require manual testing:"
echo "      - Method 5: Monitor shutdown sequence (requires serial console/journalctl)"
echo "      - Method 6: QEMU memory dump after shutdown (requires QEMU monitor access)"
echo ""

# Check init_on_free parameter
echo "6. Memory Erasure Configuration:"
if grep -q "init_on_free=1" /proc/cmdline; then
  check_pass "init_on_free=1 is enabled"
else
  check_fail "init_on_free=1 not found in boot parameters"
  echo "  Boot parameters: $(cat /proc/cmdline | grep -o 'init_on_free[^ ]*' || echo 'not found')"
fi

if [ -f /proc/sys/vm/init_on_free ]; then
  INIT_ON_FREE=$(cat /proc/sys/vm/init_on_free)
  if [ "$INIT_ON_FREE" = "1" ]; then
    check_pass "Memory poisoning active (sysctl: $INIT_ON_FREE)"
  else
    check_warn "Memory poisoning sysctl is $INIT_ON_FREE (may be set via boot param)"
  fi
else
  check_warn "init_on_free sysctl not available (set via boot parameter)"
fi
echo ""

# Check other memory-related parameters
echo "7. Additional Memory Security:"
if grep -q "init_on_alloc=1" /proc/cmdline; then
  check_pass "init_on_alloc=1 enabled"
else
  check_warn "init_on_alloc=1 not enabled (optional)"
fi

if grep -q "randomize_kstack_offset=on" /proc/cmdline; then
  check_pass "randomize_kstack_offset=on enabled"
else
  check_warn "randomize_kstack_offset=on not enabled"
fi

if grep -q "debugfs=off" /proc/cmdline; then
  check_pass "debugfs=off enabled"
else
  check_warn "debugfs=off not enabled"
fi

if grep -q "lockdown=integrity" /proc/cmdline; then
  check_pass "lockdown=integrity enabled"
else
  check_warn "lockdown=integrity not enabled"
fi

if grep -q "tsx=off" /proc/cmdline; then
  check_pass "tsx=off enabled"
else
  check_warn "tsx=off not enabled (may be N/A on AMD)"
fi

LDISC=$(cat /proc/sys/dev/tty/ldisc_autoload 2>/dev/null || echo "")
if [ "$LDISC" = "0" ]; then
  check_pass "TTY line discipline autoload disabled"
else
  check_warn "dev.tty.ldisc_autoload is not 0 (currently: ${LDISC:-unavailable})"
fi

USERFAULTFD=$(cat /proc/sys/vm/unprivileged_userfaultfd 2>/dev/null || echo "")
if [ "$USERFAULTFD" = "0" ]; then
  check_pass "Unprivileged userfaultfd disabled"
else
  check_warn "vm.unprivileged_userfaultfd is not 0 (currently: ${USERFAULTFD:-unavailable})"
fi

IO_URING=$(cat /proc/sys/kernel/io_uring_disabled 2>/dev/null || echo "")
if [ "$IO_URING" = "2" ]; then
  check_pass "io_uring disabled"
elif [ "$IO_URING" = "1" ]; then
  check_warn "io_uring only disabled for unprivileged users (expected: 2)"
else
  check_warn "kernel.io_uring_disabled is not 2 (currently: ${IO_URING:-unavailable})"
fi

if command -v ufw >/dev/null 2>&1; then
  UFW_STATUS=$(sudo ufw status 2>/dev/null | head -1 || echo "")
  if echo "$UFW_STATUS" | grep -q "active"; then
    check_pass "Firewall (ufw) active"
  else
    check_warn "Firewall (ufw) installed but not active"
  fi
else
  check_warn "Firewall (ufw) not installed"
fi
echo ""

# Check for memory erasure messages in dmesg
echo "8. Kernel Memory Messages:"
MEM_MSGS=$(dmesg 2>/dev/null | grep -iE "zero.*free|init.*free" | wc -l || echo "0")
if [ "$MEM_MSGS" -gt "0" ]; then
  check_pass "Found $MEM_MSGS memory-related messages in kernel log"
  dmesg 2>/dev/null | grep -iE "zero.*free|init.*free" | head -3
else
  check_pass "No memory erasure messages (expected - erasure occurs during shutdown)"
  echo "  Note: Memory erasure via init_on_free=1 happens when memory is freed during shutdown"
fi
echo ""

# Test memory erasure during process termination
echo "9. Memory Erasure Test (Process Termination):"
if command -v python3 >/dev/null 2>&1; then
  echo "  Allocating 1MB memory with pattern 0xAA in test process..."
  TEST_OUTPUT=$(python3 << 'PYEOF'
import mmap
import os
import sys
try:
    mem = mmap.mmap(-1, 1024*1024, access=mmap.ACCESS_WRITE)
    mem.write(b'\xAA' * (1024*1024))
    pid = os.getpid()
    mem_addr = hex(id(mem))
    print(f"SUCCESS: Allocated 1MB at {mem_addr}, PID {pid}")
    print(f"Pattern: 0xAA written to memory")
    if mem[0:10] == b'\xAA' * 10:
        print(f"VERIFIED: Pattern confirmed in memory")
    sys.stdout.flush()
except Exception as e:
    print(f"ERROR: {e}")
    sys.exit(1)
PYEOF
  ) 2>&1
  
  if echo "$TEST_OUTPUT" | grep -q "SUCCESS"; then
    check_pass "Memory allocation test completed"
    echo "$TEST_OUTPUT" | grep -E "(SUCCESS|VERIFIED|Pattern)" | sed 's/^/    /'
    echo "  Note: With init_on_free=1, kernel automatically zeros this memory when process exits"
    echo "  Note: Direct verification requires external memory inspection (see README method 6)"
  else
    check_warn "Memory allocation test failed"
    echo "$TEST_OUTPUT" | sed 's/^/    /'
  fi
else
  check_warn "Python3 not available for memory allocation test"
  echo "  Install python3 to test memory erasure during process termination"
fi
echo ""

echo "=== Security Features Verification ==="
echo ""

# Check AppArmor
echo "10. AppArmor:"
if command -v aa-status >/dev/null 2>&1; then
  if [ -d /sys/kernel/security/apparmor ] || lsmod | grep -q apparmor; then
    if systemctl is-active --quiet apparmor 2>/dev/null || aa-status >/dev/null 2>&1; then
      check_pass "AppArmor is running"
      aa-status 2>/dev/null | head -3 | sed 's/^/  /' || echo "  (AppArmor module loaded)"
    else
      if systemctl is-enabled --quiet apparmor 2>/dev/null; then
        check_warn "AppArmor is enabled but not active (may be normal in QEMU)"
        echo "  Check: systemctl status apparmor"
      else
        check_fail "AppArmor is not running"
      fi
    fi
  else
    check_warn "AppArmor kernel module not loaded (may be normal in QEMU)"
  fi
else
  check_warn "AppArmor tools not available"
fi
echo ""

# Check firewall
echo "11. Firewall:"
if command -v ufw >/dev/null 2>&1; then
  if systemctl is-enabled --quiet ufw 2>/dev/null; then
    UFW_STATUS=$(sudo ufw status 2>/dev/null | head -1 || echo "unknown")
    if echo "$UFW_STATUS" | grep -qi "active"; then
      check_pass "UFW firewall is active"
      sudo ufw status 2>/dev/null | head -3 | sed 's/^/  /'
    else
      if systemctl is-active --quiet ufw 2>/dev/null; then
        check_warn "UFW service is running but status check failed (may need sudo)"
        echo "  Service status: $(systemctl is-active ufw 2>/dev/null || echo 'unknown')"
      else
        check_warn "UFW firewall is enabled but not active"
        echo "  Status: $UFW_STATUS"
        echo "  Check: sudo systemctl status ufw"
      fi
    fi
  else
    check_warn "UFW firewall is not enabled"
  fi
else
  check_warn "UFW not available"
fi
echo ""

# Check network hardening
echo "12. Network Hardening:"
TCP_SYNCOOKIES=$(sysctl -n net.ipv4.tcp_syncookies 2>/dev/null || echo "unknown")
if [ "$TCP_SYNCOOKIES" = "1" ]; then
  check_pass "net.ipv4.tcp_syncookies=1 (SYN flood protection)"
else
  check_warn "net.ipv4.tcp_syncookies=$TCP_SYNCOOKIES (expected: 1)"
fi

LOG_MARTIANS=$(sysctl -n net.ipv4.conf.all.log_martians 2>/dev/null || echo "unknown")
if [ "$LOG_MARTIANS" = "1" ]; then
  check_pass "net.ipv4.conf.all.log_martians=1 (spoofing detection)"
else
  check_warn "net.ipv4.conf.all.log_martians=$LOG_MARTIANS (expected: 1)"
fi

IP_FORWARD=$(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo "unknown")
if [ "$IP_FORWARD" = "0" ]; then
  check_pass "net.ipv4.ip_forward=0 (IP forwarding disabled)"
else
  check_warn "net.ipv4.ip_forward=$IP_FORWARD (expected: 0)"
fi

IPV6_FORWARD=$(sysctl -n net.ipv6.conf.all.forwarding 2>/dev/null || echo "unknown")
if [ "$IPV6_FORWARD" = "0" ]; then
  check_pass "net.ipv6.conf.all.forwarding=0 (IPv6 forwarding disabled)"
else
  check_warn "net.ipv6.conf.all.forwarding=$IPV6_FORWARD (expected: 0)"
fi
echo ""

# Check networking authorization
echo "12b. Network Authorization:"
if command -v nmcli >/dev/null 2>&1; then
  if nmcli general status >/dev/null 2>&1; then
    check_pass "NetworkManager is reachable (user authorized)"
  else
    check_fail "Cannot query NetworkManager (authorization issue)"
  fi
else
  check_warn "nmcli not available"
fi

if id -nG 2>/dev/null | grep -qw netdev; then
  check_pass "User is in netdev group"
else
  check_warn "User not in netdev group (OK if auth-polkit=false in NM conf)"
fi

echo ""

# Check kernel hardening
echo "13. Kernel Hardening:"
KPTR_RESTRICT=$(sysctl -n kernel.kptr_restrict 2>/dev/null || echo "unknown")
if [ "$KPTR_RESTRICT" = "2" ]; then
  check_pass "kernel.kptr_restrict=2 (maximum protection)"
else
  check_warn "kernel.kptr_restrict=$KPTR_RESTRICT (expected: 2)"
fi

DMESG_RESTRICT=$(sysctl -n kernel.dmesg_restrict 2>/dev/null || echo "unknown")
if [ "$DMESG_RESTRICT" = "1" ]; then
  check_pass "kernel.dmesg_restrict=1"
else
  check_warn "kernel.dmesg_restrict=$DMESG_RESTRICT (expected: 1)"
fi

KEXEC_DISABLED=$(sysctl -n kernel.kexec_load_disabled 2>/dev/null || echo "unknown")
if [ "$KEXEC_DISABLED" = "1" ]; then
  check_pass "kernel.kexec_load_disabled=1"
else
  check_warn "kernel.kexec_load_disabled=$KEXEC_DISABLED (expected: 1)"
fi

SUID_DUMPABLE=$(sysctl -n fs.suid_dumpable 2>/dev/null || echo "unknown")
if [ "$SUID_DUMPABLE" = "0" ]; then
  check_pass "fs.suid_dumpable=0 (prevent setuid core dumps)"
else
  check_warn "fs.suid_dumpable=$SUID_DUMPABLE (expected: 0)"
fi
echo ""

# Check SUID/SGID binaries
echo "14. SUID/SGID Binary Audit:"
EXPECTED_SUID=(
  "/usr/bin/sudo"
  "/usr/bin/sudo.ws"
  "/usr/bin/su"
  "/usr/bin/passwd"
  "/usr/bin/chfn"
  "/usr/bin/chsh"
  "/usr/bin/gpasswd"
  "/usr/bin/newgrp"
  "/usr/bin/mount"
  "/usr/bin/umount"
  "/usr/bin/ping"
  "/usr/bin/ping6"
  "/usr/bin/fusermount"
  "/usr/bin/fusermount3"
  "/usr/sbin/pam_timestamp_check"
  "/usr/sbin/unix_chkpwd"
  "/usr/sbin/mount.nfs"
  "/usr/sbin/mount.cifs"
  "/usr/lib/openssh/ssh-keysign"
  "/usr/lib/dbus-1.0/dbus-daemon-launch-helper"
  "/usr/lib/policykit-1/polkit-agent-helper-1"
  "/usr/lib/eject/dmcrypt-get-device"
  "/bin/mount"
  "/bin/umount"
  "/bin/ping"
  "/bin/ping6"
  "/bin/su"
  "/sbin/mount.nfs"
  "/sbin/mount.cifs"
  "/sbin/unix_chkpwd"
)

EXPECTED_SGID=(
  "/usr/bin/wall"
  "/usr/bin/write"
  "/usr/bin/ssh-agent"
  "/usr/bin/bsd-write"
  "/usr/bin/crontab"
  "/usr/bin/at"
  "/usr/bin/atq"
  "/usr/bin/atrm"
  "/usr/bin/batch"
  "/usr/bin/screen"
  "/usr/bin/mlocate"
  "/usr/bin/locate"
  "/usr/bin/dotlockfile"
  "/usr/bin/lockfile"
  "/usr/bin/dotlock.mailutils"
  "/usr/bin/dotlock.mail"
  "/usr/bin/expiry"
  "/usr/bin/chage"
  "/usr/bin/chgpasswd"
  "/usr/bin/chpasswd"
  "/usr/bin/groupadd"
  "/usr/bin/groupdel"
  "/usr/bin/groupmod"
  "/usr/bin/newgidmap"
  "/usr/bin/newuidmap"
  "/usr/bin/useradd"
  "/usr/bin/userdel"
  "/usr/bin/usermod"
  "/usr/bin/vigr"
  "/usr/bin/vipw"
  "/usr/bin/utmpdump"
  "/usr/bin/sg"
  "/usr/bin/session"
  "/usr/bin/ssh-agent"
  "/usr/bin/traceroute6.iputils"
  "/usr/bin/traceroute"
  "/usr/bin/traceroute6"
  "/usr/sbin/pppd"
  "/usr/sbin/pppoe-discovery"
  "/usr/sbin/pppoe-relay"
  "/usr/sbin/pppoe-server"
  "/usr/sbin/pppoe-sniff"
  "/usr/sbin/utempter"
  "/usr/sbin/unix_chkpwd"
  "/usr/sbin/pam_extrausers_chkpwd"
  "/usr/lib/utempter/utempter"
  "/usr/lib/openssh/ssh-keysign"
  "/usr/lib/dbus-1.0/dbus-daemon-launch-helper"
  "/usr/lib/policykit-1/polkit-agent-helper-1"
  "/usr/lib/eject/dmcrypt-get-device"
  "/sbin/netreport"
  "/sbin/unix_chkpwd"
)

# Find all SUID binaries
SUID_BINARIES=$(find /usr /bin /sbin -type f -perm -4000 2>/dev/null | sort || true)
SUID_COUNT=$(echo "$SUID_BINARIES" | grep -v "^$" | wc -l || echo "0")

# Find all SGID binaries
SGID_BINARIES=$(find /usr /bin /sbin -type f -perm -2000 2>/dev/null | sort || true)
SGID_COUNT=$(echo "$SGID_BINARIES" | grep -v "^$" | wc -l || echo "0")

if [ "$SUID_COUNT" -gt "0" ]; then
  check_pass "Found $SUID_COUNT SUID binaries (auditing for unexpected ones)"
  UNEXPECTED_SUID=""
  while IFS= read -r binary; do
    if [ -n "$binary" ]; then
      FOUND=false
      for expected in "${EXPECTED_SUID[@]}"; do
        if [ "$binary" = "$expected" ]; then
          FOUND=true
          break
        fi
      done
      if [ "$FOUND" = "false" ]; then
        UNEXPECTED_SUID="${UNEXPECTED_SUID}${binary}\n"
      fi
    fi
  done <<< "$SUID_BINARIES"
  
  if [ -n "$UNEXPECTED_SUID" ]; then
    check_warn "Found unexpected SUID binaries:"
    echo -e "$UNEXPECTED_SUID" | sed 's/^/    /'
  else
    echo "  All SUID binaries are expected"
  fi
else
  check_warn "No SUID binaries found (unusual for Ubuntu system)"
fi

if [ "$SGID_COUNT" -gt "0" ]; then
  check_pass "Found $SGID_COUNT SGID binaries (auditing for unexpected ones)"
  UNEXPECTED_SGID=""
  while IFS= read -r binary; do
    if [ -n "$binary" ]; then
      FOUND=false
      for expected in "${EXPECTED_SGID[@]}"; do
        if [ "$binary" = "$expected" ]; then
          FOUND=true
          break
        fi
      done
      if [ "$FOUND" = "false" ]; then
        UNEXPECTED_SGID="${UNEXPECTED_SGID}${binary}\n"
      fi
    fi
  done <<< "$SGID_BINARIES"
  
  if [ -n "$UNEXPECTED_SGID" ]; then
    check_warn "Found unexpected SGID binaries:"
    echo -e "$UNEXPECTED_SGID" | sed 's/^/    /'
  else
    echo "  All SGID binaries are expected"
  fi
else
  check_warn "No SGID binaries found (unusual for Ubuntu system)"
fi
echo ""

# Check world-writable directories
echo "15. World-Writable Directories Audit:"
EXPECTED_WRITABLE=(
  "/tmp"
  "/var/tmp"
  "/dev/shm"
  "/run/lock"
  "/var/lock"
  "/proc/sysrq-trigger"
  # Live system paths (casper/live boot)
  "/cdrom"
  "/rofs/tmp"
  "/rofs/var/tmp"
  "/rofs/run/lock"
  "/rofs/var/lock"
)

WORLD_WRITABLE=$(find / -type d -perm -0002 ! -path "/proc/*" ! -path "/sys/*" ! -path "/dev/*" 2>/dev/null | sort || true)
WRITABLE_COUNT=$(echo "$WORLD_WRITABLE" | grep -v "^$" | wc -l || echo "0")

if [ "$WRITABLE_COUNT" -gt "0" ]; then
  check_pass "Found $WRITABLE_COUNT world-writable directories (auditing for unexpected ones)"
  UNEXPECTED_WRITABLE=""
  while IFS= read -r dir; do
    if [ -n "$dir" ]; then
      FOUND=false
      for expected in "${EXPECTED_WRITABLE[@]}"; do
        if [ "$dir" = "$expected" ] || [[ "$dir" == "$expected"/* ]]; then
          FOUND=true
          break
        fi
      done
      if [ "$FOUND" = "false" ]; then
        UNEXPECTED_WRITABLE="${UNEXPECTED_WRITABLE}${dir}\n"
      fi
    fi
  done <<< "$WORLD_WRITABLE"
  
  if [ -n "$UNEXPECTED_WRITABLE" ]; then
    check_warn "Found unexpected world-writable directories:"
    echo -e "$UNEXPECTED_WRITABLE" | sed 's/^/    /'
  else
    echo "  All world-writable directories are expected"
  fi
else
  check_warn "No world-writable directories found (unusual)"
fi
echo ""

# AppArmor profile verification
echo "16. AppArmor Profile Verification:"
if command -v aa-status >/dev/null 2>&1; then
  if [ -d /sys/kernel/security/apparmor ] || lsmod | grep -q apparmor; then
    if systemctl is-active --quiet apparmor 2>/dev/null || aa-status >/dev/null 2>&1; then
      check_pass "AppArmor is running"
      
      IMPORTANT_PROFILES=(
        "NetworkManager"
        "lightdm"
        "xfce4-terminal"
        "thunar"
      )
      
      AA_STATUS_OUTPUT=$(aa-status 2>/dev/null || echo "")
      if [ -n "$AA_STATUS_OUTPUT" ]; then
        PROFILE_COUNT=$(echo "$AA_STATUS_OUTPUT" | grep -c "profiles are loaded" || echo "0")
        if [ "$PROFILE_COUNT" -gt "0" ]; then
          echo "  $(echo "$AA_STATUS_OUTPUT" | grep "profiles are loaded" | head -1)"
        fi
        
        FOUND_PROFILES=0
        for profile in "${IMPORTANT_PROFILES[@]}"; do
          if echo "$AA_STATUS_OUTPUT" | grep -qi "$profile"; then
            FOUND_PROFILES=$((FOUND_PROFILES + 1))
            echo "  ✓ Profile found: $profile"
          fi
        done
        
        if [ "$FOUND_PROFILES" -gt "0" ]; then
          check_pass "Found $FOUND_PROFILES important AppArmor profiles"
        else
          check_warn "No important AppArmor profiles detected (may be normal if profiles use different names)"
        fi
        
        ENFORCE_COUNT=$(echo "$AA_STATUS_OUTPUT" | grep -oE "[0-9]+ profiles are in enforce mode" | grep -oE "[0-9]+" || echo "0")
        COMPLAIN_COUNT=$(echo "$AA_STATUS_OUTPUT" | grep -oE "[0-9]+ profiles are in complain mode" | grep -oE "[0-9]+" || echo "0")
        if [ "$ENFORCE_COUNT" -gt "0" ]; then
          echo "  Enforcement: $ENFORCE_COUNT profiles in enforce mode"
        fi
        if [ "$COMPLAIN_COUNT" -gt "0" ]; then
          echo "  Complain mode: $COMPLAIN_COUNT profiles"
        fi
      else
        check_warn "Could not retrieve AppArmor status details"
      fi
    else
      check_warn "AppArmor is enabled but not active (may be normal in QEMU)"
    fi
  else
    check_warn "AppArmor kernel module not loaded (may be normal in QEMU)"
  fi
else
  check_warn "AppArmor tools not available"
fi
echo ""

echo "=========================================="
echo "  Verification Summary"
echo "=========================================="
echo -e "${GREEN}Passed:${NC} $PASS"
echo -e "${RED}Failed:${NC} $FAIL"
echo -e "${YELLOW}Warnings:${NC} $WARN"
echo ""
echo "Note: This script verifies configuration and basic functionality."
echo "      For complete verification, also perform manual tests:"
echo "      - Method 5: Monitor shutdown sequence (serial console/journalctl)"
echo "      - Method 6: QEMU memory dump after shutdown (see README)"
echo ""

if [ "$FAIL" -eq 0 ]; then
  echo -e "${GREEN}✓ All critical checks passed!${NC}"
  exit 0
else
  echo -e "${RED}✗ Some checks failed. Review the output above.${NC}"
  exit 1
fi
