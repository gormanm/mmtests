#!/bin/bash
export SCRIPTDIR="$(dirname "$(realpath -s ${BASH_SOURCE[0]})")"
export MMTESTS_ROOT=$SCRIPTDIR
export PATH="$MMTESTS_ROOT/bin:$PATH"

DEFAULT_CONFIG=config
RUNNING_TEST=
export EXPECT_UNBUFFER=$SCRIPTDIR/bin/unbuffer
export BUILDONLY=false
export DELETE_ON_EXIT_FILE=$(mktemp /tmp/mmtest-cleanup-XXXXXXXXX)
. $SCRIPTDIR/shellpacks/user-hooks.sh

# External optimisations and tuning can be specified via the build-flags
# repository. Set the defaults to use compiler optimisations if available
# but not mpiflags or sysctls. Generally mpiflags and sysctls are used
# for peak configurations on specific platforms
BUILDFLAGS_ENABLE_COMPILEFLAGS=${BUILDFLAGS_ENABLE_COMPILEFLAGS:-yes}
BUILDFLAGS_ENABLE_MPIFLAGS=${BUILDFLAGS_ENABLE_MPIFLAGS:-no}
BUILDFLAGS_ENABLE_SYSCTL=${BUILDFLAGS_ENABLE_SYSCTL:-no}

INTERRUPT_COUNT=0
clean_exit()
{
	while read file; do
		[ -n "$file" ] && rm -rf $file
	done < $DELETE_ON_EXIT_FILE
	rm -f $DELETE_ON_EXIT_FILE
	if [ "$MMTESTS_SESSION_ID" != "" ]; then
		rm -f /tmp/packages.$MMTESTS_SESSION_ID
	fi

	if [ "$OFFLINED_MEMORY" = "1" ]; then
		online-memory
	fi

	if [ "$OFFLINED_CPUS" = "1" ]; then
		online-cpus
	fi
}

exit_handler()
{
	if declare -F finish_server_run > /dev/null; then
		finish_server_run abort
	fi
	clean_exit
}

begin_shutdown() {
	INTERRUPT_COUNT=$((INTERRUPT_COUNT+1))
	TEST_PID=
	if [ "$RUNNING_TEST" != "" ]; then
		echo Interrupt received, shutting down $RUNNING_TEST
		ps auxwww | grep shellpack-bench-$RUNNING_TEST | grep -v grep
		TEST_PID=`ps auxwww | grep shellpack-bench-$RUNNING_TEST | grep -v grep | awk '{print $2}'`
		if [ "$TEST_PID" = "" ]; then
			TEST_PID=`ps auxwww | grep shellpack-install-$RUNNING_TEST | grep -v grep | awk '{print $2}'`
		fi
	fi
	if [ "$TEST_PID" != "" ]; then
		echo Sending shutdown request to running test pid $TEST_PID
		/bin/kill $TEST_PID

		if [ $INTERRUPT_COUNT -gt 3 ]; then
			echo Fine, force killing running test
			/bin/kill -9 $TEST_PID
		fi
	else
		echo Interrupt received but test not running to shutdown
	fi

	if [ $INTERRUPT_COUNT -gt 10 ]; then
		echo OK, bailing without any attempt at cleanup
		exit -1
	fi
	clean_exit
}

trap begin_shutdown SIGTERM
trap begin_shutdown SIGINT
trap exit_handler EXIT

usage() {
	echo "$0 [-mnpbh] [-c path_to_config] runname"
	echo
	echo "-m|--run-monitor Force enable monitor."
	echo "-n|--no-monitor  Force disable monitor."
	echo "-p|--performance Force performance CPUFreq governor before starting the tests."
	echo "-c|--config      Use MMTests config, default is ./config, more than one can be specified"
	echo "-b|--build-only  Only build the software to test, don't run"
	echo "   --mount-only  Only mount test disk."
	echo "   --no-mount    Don't mount test disk."
	echo "   --server-mode Run as the server side of a client/server benchmark (started by the client)."
	echo "   --continue    Continue a run interrupted by a reboot requested due to MMTEST_BOOTS."
	echo "   --ignore-boots Ignore MMTEST_BOOTS, run all iterations in a single boot."
	echo "-h|--help        Prints this help."
}

# In server mode the test list and iteration settings come from the server's
# own config, which the client checks against its config before starting the
# server run. The server run must not start a server run of its own.
apply_server_mode() {
	[ "$SERVER_MODE" != "yes" ] && return
	unset REMOTE_SERVER_HOST
}

# Server mode: publish the current test, signal readiness and wait for the
# client to finish the test (or to abort the run)
server_mode_wait_test() {
	local tag=$MMTEST_ITERATION-$TEST

	mkdir -p $SHELLPACK_LOG/$TEST/logs
	echo "export SHELLPACK_LOG=$SHELLPACK_LOG LOGDIR_RESULTS=$SHELLPACK_LOG/$TEST/logs" > $MMTESTS_SERVER_CTL/current
	touch $MMTESTS_SERVER_CTL/ready-$tag
	echo Server ready for $TEST iteration $((MMTEST_ITERATION+1)), waiting for the client
	EXIT_CODE=$SHELLPACK_SUCCESS
	while [ ! -e $MMTESTS_SERVER_CTL/done-$tag ]; do
		if [ -e $MMTESTS_SERVER_CTL/abort ]; then
			echo Client aborted the run
			INTERRUPT_COUNT=$((INTERRUPT_COUNT+1))
			EXIT_CODE=$SHELLPACK_ERROR
			break
		fi
		sleep 1
	done
	rm -f $MMTESTS_SERVER_CTL/current $MMTESTS_SERVER_CTL/ready-$tag $MMTESTS_SERVER_CTL/done-$tag
}

SERVER_RUN_PID=
SERVER_SSH="ssh -o StrictHostKeyChecking=no -o ServerAliveInterval=900 -o ServerAliveCountMax=100"

# Client: the server run uses the server's own config. Its test list and
# iteration settings must match the client's, otherwise both runs would wait
# for each other forever. config-wrap.sh evaluates the config on the server.
check_server_config() {
	local server_cfg expected

	server_cfg=$($SERVER_SSH -n $REMOTE_SERVER_USER@$REMOTE_SERVER_HOST \
		"$SCRIPTDIR/bin/config-wrap.sh 'echo SERVERCFG: iterations \${MMTEST_ITERATIONS:-1} boots \${MMTEST_BOOTS:-1} tests \$MMTESTS'" 2>/dev/null |
		grep '^SERVERCFG:')
	if [ "$server_cfg" = "" ]; then
		die "Failed to read the config on server $REMOTE_SERVER_HOST"
	fi
	server_cfg=$(echo $server_cfg)
	expected=$(echo SERVERCFG: iterations $MMTEST_ITERATIONS boots $CONFIG_MMTEST_BOOTS tests $MMTESTS)
	if [ "$server_cfg" != "$expected" ]; then
		die "Config on server $REMOTE_SERVER_HOST does not match the client: server '${server_cfg#SERVERCFG: }', client '${expected#SERVERCFG: }'"
	fi
}

# Client: start run-mmtests.sh --server-mode on REMOTE_SERVER_HOST
start_server_run() {
	local args="--server-mode"

	server_run_enabled || return 0
	if [ "$RUN_MONITOR" = "no" ]; then
		args+=" --no-monitor"
	else
		args+=" --run-monitor"
	fi
	[ "$FORCE_PERFORMANCE_SETUP" = "yes" ] && args+=" --performance"
	[ "$NOMOUNT" = "true" ] && args+=" --no-mount"
	[ "$CONTINUE_RUN" = "yes" ] && args+=" --continue"
	[ "$IGNORE_BOOTS" = "yes" ] && args+=" --ignore-boots"

	echo Starting server side run-mmtests.sh on $REMOTE_SERVER_HOST
	check_server_config
	# Do not break a server run of another client that is still active
	if $SERVER_SSH -n $REMOTE_SERVER_USER@$REMOTE_SERVER_HOST \
		"test -e $MMTESTS_SERVER_CTL/pid && grep -qa -- --server-mode /proc/\`cat $MMTESTS_SERVER_CTL/pid\`/cmdline"; then
		die "Another run-mmtests.sh --server-mode is active on $REMOTE_SERVER_HOST, only one client per server is supported"
	fi
	$SERVER_SSH -n $REMOTE_SERVER_USER@$REMOTE_SERVER_HOST "rm -rf $MMTESTS_SERVER_CTL" ||
		die "Failed to access server $REMOTE_SERVER_HOST"
	$SERVER_SSH -n $REMOTE_SERVER_USER@$REMOTE_SERVER_HOST \
		"cd $SCRIPTDIR && ./run-mmtests.sh $args $RUNNAME" \
		>> $SHELLPACK_LOG_RUNBASE/server-run-mmtests.log 2>&1 &
	SERVER_RUN_PID=$!
	mmtests_activity_log "run-mmtests: server run start :: $REMOTE_SERVER_HOST"
}

# Client: wait until the server is ready for the current test
wait_server_ready() {
	[ "$SERVER_RUN_PID" = "" ] && return 0
	echo Waiting for server $REMOTE_SERVER_HOST to be ready for $TEST
	while ! $SERVER_SSH -n $REMOTE_SERVER_USER@$REMOTE_SERVER_HOST "test -e $MMTESTS_SERVER_CTL/ready-$MMTEST_ITERATION-$TEST"; do
		if ! kill -0 $SERVER_RUN_PID 2>/dev/null; then
			SERVER_RUN_PID=
			die "Server side run-mmtests.sh on $REMOTE_SERVER_HOST exited, see $SHELLPACK_LOG_RUNBASE/server-run-mmtests.log"
		fi
		sleep 5
	done
}

# Client: tell the server the current test is done
signal_server_done() {
	[ "$SERVER_RUN_PID" = "" ] && return 0
	$SERVER_SSH -n $REMOTE_SERVER_USER@$REMOTE_SERVER_HOST "touch $MMTESTS_SERVER_CTL/done-$MMTEST_ITERATION-$TEST" ||
		die "Failed to signal end of $TEST to server $REMOTE_SERVER_HOST"
}

# Client: copy server logs of iterations $1..$2 (0-based, inclusive)
copy_server_logs() {
	local iter

	for (( iter = $1; iter <= $2; iter++ )); do
		mkdir -p $SHELLPACK_LOG_RUNBASE/iter-$iter/server
		$SERVER_SSH -n $REMOTE_SERVER_USER@$REMOTE_SERVER_HOST "tar -C $SHELLPACK_LOG_RUNBASE/iter-$iter -cf - ." |
			tar -C $SHELLPACK_LOG_RUNBASE/iter-$iter/server -xf -
		if [ $? -ne 0 ]; then
			echo WARNING: Failed to copy logs of iteration $((iter+1)) from server $REMOTE_SERVER_HOST
		fi
	done
	$SERVER_SSH -n $REMOTE_SERVER_USER@$REMOTE_SERVER_HOST "cat $SHELLPACK_LOG_RUNBASE/mmtests-activity" \
		> $SHELLPACK_LOG_RUNBASE/server-mmtests-activity
}

# Client: wait for the server run to finish and collect its logs. Aborts
# the server run first if $1 is "abort" or the client was interrupted.
finish_server_run() {
	local waited=0
	local rc

	[ "$SERVER_RUN_PID" = "" ] && return 0
	if [ "$1" = "abort" -o "$INTERRUPT_COUNT" -gt 0 ]; then
		$SERVER_SSH -n $REMOTE_SERVER_USER@$REMOTE_SERVER_HOST "touch $MMTESTS_SERVER_CTL/abort"
		while kill -0 $SERVER_RUN_PID 2>/dev/null && [ $waited -lt 600 ]; do
			sleep 5
			waited=$((waited+5))
		done
		kill $SERVER_RUN_PID 2>/dev/null
	fi
	wait $SERVER_RUN_PID
	rc=$?
	SERVER_RUN_PID=
	mmtests_activity_log "run-mmtests: server run end :: $REMOTE_SERVER_HOST $rc"
	copy_server_logs $START_ITERATION $((END_ITERATION-1))
	if [ "$INTERRUPT_COUNT" -eq 0 -a "$1" != "abort" ]; then
		local server_last=`tail -n 1 $SHELLPACK_LOG_RUNBASE/server-mmtests-activity`
		local expected="status ::"
		if [ $END_ITERATION -lt $MMTEST_ITERATIONS ]; then
			expected="reboot-request :: boot $((CURRENT_BOOT + 1))/$MMTEST_BOOTS iteration $((END_ITERATION + 1))/$MMTEST_ITERATIONS"
		fi
		if [[ "$server_last" != *"$expected"* ]]; then
			echo "WARNING: Server run on $REMOTE_SERVER_HOST ended with '$server_last', expected '$expected'"
			mmtests_activity_log "run-mmtests: server run mismatch :: $server_last"
		fi
	fi
}

# For `getopt`, which is needed *now*!
install-depends util-linux

ORIG_ARGS=("$@")

# Parse command-line arguments
ARGS=`getopt -o pmnc:bh --long performance,help,run-monitor,no-monitor,config: \
			--long build-only,mount-only,no-mount,server-mode,continue,ignore-boots \
			-n run-mmtests -- "$@"`
declare -a CONFIGS
export CONFIGS
eval set -- "$ARGS"
while true; do
	case "$1" in
		-h|--help)
			perldoc ${BASH_SOURCE[0]}
			exit $SHELLPACK_SUCCESS
			;;
		-p|--performance)
			export FORCE_PERFORMANCE_SETUP=yes
			shift
			;;
		-m|--run-monitor)
			export FORCE_RUN_MONITOR=yes
			shift
			;;
		-n|--no-monitor)
			export FORCE_RUN_MONITOR=no
			shift
			;;
		-c|--config)
			DEFAULT_CONFIG=
			CONFIGS+=( "$2" )
			shift 2
			;;
		-b|--build-only)
		        BUILDONLY=true
		        shift
			;;
		--no-mount)
			NOMOUNT=true
			shift
			;;
		--server-mode)
			SERVER_MODE=yes
			shift
			;;
		--mount-only)
			MOUNTONLY=true
			shift
			;;
		--continue)
			CONTINUE_RUN=yes
			shift
			;;
		--ignore-boots)
			export IGNORE_BOOTS=yes
			shift
			;;
		--)
			break
			;;
		*)
			echo ERROR: Unrecognised option $1
			usage
			exit $SHELLPACK_ERROR
			;;
	esac
done

if ! [ -z $DEFAULT_CONFIG ]; then
	CONFIGS=( "$DEFAULT_CONFIG" )
fi

# Take the unparsed option as the parameter
shift
export RUNNAME=$1

if [ -z "$RUNNAME" ]; then
	echo "ERROR: Runname parameter must be specified"
	usage
	exit -1
fi

if [ "$SERVER_MODE" = "yes" ] && ( $BUILDONLY || [ "$MOUNTONLY" = "true" ] ); then
	echo "ERROR: --server-mode cannot be combined with --build-only or --mount-only"
	exit -1
fi

if [ "$CONTINUE_RUN" = "yes" ] && ( $BUILDONLY || [ "$MOUNTONLY" = "true" ] ); then
	echo "ERROR: --continue cannot be combined with --build-only or --mount-only"
	exit -1
fi

# Remove stale bash_arrays file
rm -f $SCRIPTDIR/bash_arrays

# Remove stale shellpacks
rm -f $SCRIPTDIR/shellpacks/shellpack-*

# Remove stale merged install directories
if [ -d $SCRIPTDIR/work/sources/ ]; then
	find $SCRIPTDIR/work/sources/ -maxdepth 1 -type d -name "*deps-installed" -exec rm -rf {} \;
fi

# required in common.sh
install-depends gawk

. $SCRIPTDIR/shellpacks/common.sh
. $SCRIPTDIR/shellpacks/common-config.sh
. $SCRIPTDIR/shellpacks/monitors.sh
export SHELLPACK_ADDON=$SCRIPTDIR/shellpack_src/addon

# Required in get_numa_details when importing config
install-depends numactl

# Import MMTests configuration files
import_configs
apply_server_mode
mmtests_validate_boots
if [ $MMTEST_BOOTS -gt 1 ]; then
	if [ "$LOGDISK_FILESYSTEM" = "tmpfs" ] || [[ "$LOGDISK_PARTITION" == /dev/ram* ]]; then
		die "MMTEST_BOOTS > 1 requires logs to survive reboot, LOGDISK on tmpfs or ramdisk is not supported"
	fi
fi

# Create directories that must exist
cd $SHELLPACK_TOPLEVEL

setup_slurm_env
setup_dirs

# Mount the log directory on the requested partition if requested
if [ "$LOGDISK_PARTITION" != "" ]; then
	echo Unmounting log partition: $SHELLPACK_LOG_BASE
	umount $SHELLPACK_LOG_BASE

	echo $LOGDISK_PARTITION | grep \/ram
	if [ $? -eq 0 ]; then
		modprobe brd
	fi

	if [ "$CONTINUE_RUN" != "yes" -a "$LOGDISK_FILESYSTEM" != "" -a "$LOGDISK_FILESYSTEM" != "tmpfs" ]; then
		echo Formatting log disk: $LOGDISK_FILESYSTEM
		mkfs.$LOGDISK_FILESYSTEM $LOGDISK_MKFS_PARAM $LOGDISK_PARTITION
		if [ $? -ne 0 ]; then
			echo Forcing creating of filesystem if possible
			mkfs.$LOGDISK_FILESYSTEM -F $LOGDISK_MKFS_PARAM $LOGDISK_PARTITION || exit
		fi
	fi

	echo Mounting log disk
	if [ "$LOGDISK_MOUNT_ARGS" = "" ]; then
		mount -t $LOGDISK_FILESYSTEM $LOGDISK_PARTITION $SHELLPACK_LOG_BASE || exit
	else
		mount -t $LOGDISK_FILESYSTEM $LOGDISK_PARTITION $SHELLPACK_LOG_BASE -o $LOGDISK_MOUNT_ARGS || exit
	fi
fi

# Check state of the run being continued after a reboot
if [ "$CONTINUE_RUN" = "yes" ]; then
	CONTINUE_ACTIVITY="$SHELLPACK_LOG_BASE/$RUNNAME/mmtests-activity"
	if [ ! -f "$CONTINUE_ACTIVITY" ]; then
		die "--continue: $CONTINUE_ACTIVITY does not exist"
	fi
	if ! mmtests_pending_reboot "$CONTINUE_ACTIVITY"; then
		die "--continue: run $RUNNAME has no pending reboot request, it is either finished or aborted"
	fi
	if [ "$IGNORE_BOOTS" != "yes" ]; then
		if ! mmtests_boots_config "$CONTINUE_ACTIVITY" ||
		   [ "$RECORDED_ITERATIONS" != "$MMTEST_ITERATIONS" -o "$RECORDED_BOOTS" != "$MMTEST_BOOTS" ]; then
			die "--continue: run $RUNNAME was started with MMTEST_ITERATIONS=$RECORDED_ITERATIONS MMTEST_BOOTS=$RECORDED_BOOTS but config now has MMTEST_ITERATIONS=$MMTEST_ITERATIONS MMTEST_BOOTS=$MMTEST_BOOTS"
		fi
	fi
fi

# Force artificial date is requested
if ! $BUILDONLY && [ "$MMTESTS_FORCE_DATE" != "" ]; then
	killall -STOP ntpd
	MMTESTS_FORCE_DATE_BASE=`date +%s`
	date -s "$MMTESTS_FORCE_DATE"
	MMTESTS_FORCE_DATE_START=`date +%s`
	echo Forcing reset of date: `date`
fi

# Install packages that are generally needed by a large number of tests
perldoc -l Time::HiRes &>/dev/null
if [ $? -ne 0 ]; then
	install-depends perl-Time-HiRes
fi
install-depends autoconf automake bc binutils-devel btrfsprogs bzip2	\
	coreutils cpupower e2fsprogs expect expect-devel gcc hdparm	\
	hwloc libtool make patch psmisc tcl	\
	time wget xfsprogs xfsprogs-devel xz which perl-File-Slurp netcat-openbsd \
	gzip hostname iproute2

# if we're running in a vm, and the firewall seems on, let's (try to) whitelist
# the host, so we can communicate with it. this should work fine if we're using
# firewalld/firewall-cmd. if not, for now, we just (desperately) try something
# with iptables, but I can't be sure it'll work equally well.
if [ ! -z "$MMTESTS_HOST_IP" ]; then
	if command -v firewall-cmd &> /dev/null && [ "$(firewall-cmd --state)" = "running" ]; then
		#firewall-cmd  --add-rich-rule='rule family="ipv4" source address="${MMTESTS_HOST_IP}" port protocol="tcp" port="4321" accept'
		firewall-cmd --zone=trusted --add-source=${MMTESTS_HOST_IP}
	elif command -v iptables &> /dev/null; then
		iptables -A INPUT -p tcp --dport ${MMTESTS_GUEST_PORT:-4321} -j ACCEPT
	fi
fi

# Set some basic performance cpu frequency settings.
if ! $BUILDONLY && [ "$FORCE_PERFORMANCE_SETUP" = "yes" ]; then
	FORCE_PERFORMANCE_SCALINGGOV_BASE=`cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor`
	NOTURBO="/sys/devices/system/cpu/intel_pstate/no_turbo"
	[ -f $NOTURBO ] && FORCE_PERFORMANCE_NOTURBO_BASE=`cat $NOTURBO`
	force_performance_setup
fi

if [ "$MMTESTS_LIMIT_MEMORY" != "" ]; then
	offline-memory --limit $MMTESTS_LIMIT_MEMORY || die "Failed to limit memory to $MMTESTS_LIMIT_MEMORY bytes"
	OFFLINED_MEMORY=1
fi

OFFLINED_CPUS=0
if [ "$MMTESTS_LIMIT_CPUS" != "" ]; then
	offline-cpus --limit $MMTESTS_LIMIT_CPUS || die "Failed to limit CPUs to $MMTESTS_LIMIT_CPUS"
	OFFLINED_CPUS=1
	NUM_LOGICAL_CPUS=`ls -d /sys/devices/system/cpu/cpu[0-9]* | wc -l`
	echo Reimporting configs
	import_configs
	apply_server_mode
	mmtests_validate_boots
fi

# Check monitoring
if ! $BUILDONLY && [ "$FORCE_RUN_MONITOR" != "" ]; then
	RUN_MONITOR=$FORCE_RUN_MONITOR
fi
if [ "$RUN_MONITOR" = "no" ]; then
	# Disable monitor
	unset MONITORS_GZIP
	unset MONITORS_WITH_LATENCY
	unset MONITORS_TRACER
else
	# Check at least one monitor is enabled
	if [ "$MONITORS_ALWAYS" = "" -a "$MONITORS_GZIP" = "" -a "$MONITORS_WITH_LATENCY" = "" -a "$MONITORS_TRACER" = "" ]; then
		echo WARNING: Monitors enabled but none configured
	fi
fi

# Generate shellpack from template
export SHELLPACK_LOG_RUNBASE=$SHELLPACK_LOG_BASE/$RUNNAME
export SHELLPACK_LOG=$SHELLPACK_LOG_RUNBASE/iter-1
echo Building shellpacks
for TEST in $MMTESTS; do
	$SHELLPACK_TOPLEVEL/shellpack_src/src/refresh.sh $TEST
done
echo

# Validate systemtap installation if it exists
MONITORS_INKERNEL="bpftrace"
export MONITOR_INKERNEL=
check_monitor_inkernel

if $BUILDONLY; then
    export INSTALL_ONLY=yes
    for TEST in $MMTESTS; do
	./bin/run-single-test.sh $TEST ${RUNNAME}
	if [ $? -ne 0 ]; then
            die "Installation step failed for $TEST"
        fi
    done
    exit 0
fi

# If profiling is enabled, make sure the necessary oprofile helpers are
# available and that there is a unable vmlinux file in the expected
# place
export EXPANDED_VMLINUX=no
if [ -n "$MONITOR_HOOKS" ]; then
	VMLINUX=/boot/vmlinux-`uname -r`
	if [ ! -e $VMLINUX -a -e $VMLINUX.gz ]; then
		echo Expanding vmlinux.gz file
		gunzip $VMLINUX.gz || die "Failed to expand vmlinux file for profiling"
		export EXPANDED_VMLINUX=yes
	fi

	if [ "`cat /proc/sys/kernel/nmi_watchdog`" = "1" ]; then
		echo Disabling NMI watchdog for profiling
		echo 0 > /proc/sys/kernel/nmi_watchdog
	fi
fi

# Exposes user defined hooks to test driver.
export_user_hooks

# Disable any inadvertent profiling going on right now
if [ "`lsmod | grep oprofile`" != "" ]; then
	opcontrol --stop > /dev/null 2> /dev/null
	opcontrol --deinit > /dev/null 2> /dev/null
fi

if [ "$TESTDISK_NOMOUNT" == "true" ] ; then
    NOMOUNT="true"
fi

install_numad
install_tuned

export SHELLPACK_LOG_RUNBASE=$SHELLPACK_LOG_BASE/$RUNNAME
export MMTESTS_ACTIVITY="$SHELLPACK_LOG_RUNBASE/mmtests-activity"
if [ "$CONTINUE_RUN" = "yes" ]; then
	CURRENT_BOOT=$CONTINUE_BOOT
	START_ITERATION=$((CONTINUE_ITERATION - 1))
else
	# Delete old runs
	rm -rf $SHELLPACK_LOG_RUNBASE &>/dev/null
	mkdir -p $SHELLPACK_LOG_RUNBASE
	mmtests_activity_log "run-mmtests: Boots config :: iterations $MMTEST_ITERATIONS boots $MMTEST_BOOTS"
	mmtests_activity_log "run-mmtests: Cmdline :: $(printf '%q ' "${ORIG_ARGS[@]}")"
	CURRENT_BOOT=1
	START_ITERATION=0
fi
if [ "$IGNORE_BOOTS" = "yes" ]; then
	# Run all remaining iterations in this boot
	END_ITERATION=$MMTEST_ITERATIONS
	SEGMENT_BOOTS=$CURRENT_BOOT
else
	END_ITERATION=$(mmtests_boot_last_iteration $MMTEST_ITERATIONS $MMTEST_BOOTS $CURRENT_BOOT)
	SEGMENT_BOOTS=$MMTEST_BOOTS
fi

mmtests_wait_token "mmtests_start"

if [ "$SERVER_MODE" = "yes" ]; then
	rm -rf $MMTESTS_SERVER_CTL
	mkdir -p $MMTESTS_SERVER_CTL || die "Failed to create $MMTESTS_SERVER_CTL"
	echo $$ > $MMTESTS_SERVER_CTL/pid
fi

call_user_hooks init

BOOT_ID=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
mmtests_activity_log "run-mmtests: Boot $CURRENT_BOOT/$SEGMENT_BOOTS start :: iterations $((START_ITERATION + 1))-$END_ITERATION boot_id $BOOT_ID"

start_server_run

for (( MMTEST_ITERATION = START_ITERATION; MMTEST_ITERATION < END_ITERATION; MMTEST_ITERATION++ )); do
	export SHELLPACK_LOG=$SHELLPACK_LOG_RUNBASE/iter-$MMTEST_ITERATION
	export SHELLPACK_ACTIVITY="$SHELLPACK_LOG/tests-activity"
	mkdir -p $SHELLPACK_LOG
	activity_log "run-mmtests: Start"

	# Test interrupted? Abort iteration
	if [ "$INTERRUPT_COUNT" -gt 0 ]; then
		break
	fi
	create_testdisk

	# Create test disk(s)
	if [ "$TESTDISK_PARTITION" != "" ]; then
		# override any TESTDISK_PARTITIONS configuration (for backwards compatibility)
		TESTDISK_PARTITIONS=($TESTDISK_PARTITION)
	fi

	if [ -n "${TESTDISK_MIN_SIZE}" ] ; then
		for disk in ${TESTDISK_PARTITION[*]} ; do
			SIZE=`blockdev --getsize64 $disk`
			if [ "$SIZE" = "" -o "$SIZE" = "0" ]; then
				echo "`hostname`: Tried blockdev --getsize64 $disk"
				fail_log "Unable to detect test partition $disk size ($SIZE)"
				die "Unable to detect test partition $disk size ($SIZE)"
			fi

			if [ $SIZE -le $TESTDISK_MIN_SIZE ]; then
				fail_log "Test disk partition is too small $SIZE le $TESTDISK_MIN_SIZE"
				die "Test disk partition is too small"
			fi
		done
	fi

	if [ -n "${SYSTEM_MIN_MEMORY}" ] ; then
		if [ ${MEMTOTAL_BYTES} -lt ${SYSTEM_MIN_MEMORY} ]; then
			fail_log "System has insufficient memory $MEMTOTAL_BYTES le $SYSTEM_MIN_MEMORY"
			die "System has insufficient memory"
		fi
	fi

	# Export variables needed for successful setup of filesystems
	export STORAGE_CACHE_TYPE STORAGE_CACHING_DEVICE STORAGE_BACKING_DEVICE
	export TESTDISK_PARTITIONS
	export TESTDISK_FILESYSTEM
	export TESTDISK_FS_SIZE
	export TESTDISK_MKFS_PARAM
	export TESTDISK_MOUNT_ARGS
	export TESTDISK_NOMOUNT
	export TESTDISK_NFS_MOUNT
	export SHELLPACK_TEST_MOUNTS
	export SHELLPACK_DATA_DIRS

	setup_io_scheduler

	# format disk, mount testdisk
	if [ "$NOMOUNT" != "true" ]; then
		create_filesystems
		if [ "$MOUNTONLY" = "true" ]; then
			exit 0;
		fi
	fi

	# Prepared environment in a directory, does not work together with
	# TESTDISK_PARTITION and co.
	if [ "$TESTDISK_DIR" != "" ]; then
		if [ "$SHELLPACK_TEST_MOUNT" != "" -a ${#TESTDISK_PARTITIONS[*]} -gt 0 ]; then
			die "Can't use TESTDISK_PARTITION(S) together with TESTDISK_DIR"
		fi
		if ! [ -d "$TESTDISK_DIR" ]; then
			die "Can't find TESTDISK_DIR $TESTDISK_DIR"
		fi
		echo "Using directory $TESTDISK_DIR for test"
		SHELLPACK_DATA=$TESTDISK_DIR
	else
		if [ ${#SHELLPACK_TEST_MOUNTS[*]} -gt 0 -a ${#TESTDISK_PARTITIONS[*]} -gt 0 ]; then
			for i in ${!SHELLPACK_TEST_MOUNTS[*]}; do
				if [ $i -eq 0 ]; then
					SHELLPACK_DATA_DIRS[$i]="$SHELLPACK_DATA"
				else
					SHELLPACK_DATA_DIRS[$i]="${SHELLPACK_TEST_MOUNTS[$i]}/data"
				fi
				echo "Using ${SHELLPACK_DATA_DIRS[$i]}"
			done
		else
			echo "Using default SHELLPACK_DATA"
			# In case no special data storage is defined, we default to
			# SHELLPACK_TEMP which gets automatically cleaned up
			SHELLPACK_DATA="$SHELLPACK_TEMP"
		fi
	fi

	if [ "$SWAP_CONFIGURATION" = "" ]; then
		export SWAP_CONFIGURATION=default
	fi

	# Configure swap
	case $SWAP_CONFIGURATION in
	partitions)
		echo Disabling existing swap
		swapoff -a
		for SWAP_PART in $SWAP_PARTITIONS; do
			echo Enabling swap on partition $SWAP_PART
			swapon $SWAP_PART
			if [ $? -ne 0 ]; then
				mkswap $SWAP_PART || die Failed to mkswap $SWAP_PART
				swapon $SWAP_PART || die Failed to enable swap on $SWAP_PART
			fi
		done
		;;
	swapfile)
		echo Disabling existing swap
		swapoff -a

		CREATE_SWAP=no
		if [ -e $SHELLPACK_TEMP/swapfile ]; then
			EXISTING_SIZE=`stat $SHELLPACK_TEMP/swapfile | grep Size: | awk '{print $2}'`
			EXISTING_SIZE=$((EXISTING_SIZE/1048576))
			if [ $EXISTING_SIZE -ne $SWAP_SWAPFILE_SIZEMB ]; then
				CREATE_SWAP=yes
			fi
		else
			CREATE_SWAP=yes
		fi
		if [ "$CREATE_SWAP" = "yes" ]; then
			echo Creating local swapfile
			dd if=/dev/zero of=$SHELLPACK_TEMP/swapfile ibs=1048576 count=$SWAP_SWAPFILE_SIZEMB
			mkswap $SHELLPACK_TEMP/swapfile || die Failed to mkswap $SHELLPACK_TEMP/swapfile
		fi
		echo Activating swap
		swapon $SHELLPACK_TEMP/swapfile || die Failed to activate $SHELLPACK_TEMP/swapfile
		echo Activated swap
		;;
	NFS)
		if [ "$SWAP_NFS_MOUNT" = "" ]; then
			die "SWAP_NFS_MOUNT not specified in config"
		fi

		/etc/init.d/rpcbind start
		MNTPNT=$SHELLPACK_TOPLEVEL/work/nfs-swapfile
		mkdir -p $MNTPNT || die "Failed to create NFS mount for swap"
		mount $SWAP_NFS_MOUNT $MNTPNT || die "Failed to mount NFS mount for swap"

		echo Disabling existing swap
		swapoff -a

		CREATE_SWAP=no
		if [ -e $MNTPNT/swapfile ]; then
			EXISTING_SIZE=`stat $MNTPNT/swapfile | grep Size: | awk '{print $2}'`
			EXISTING_SIZE=$((EXISTING_SIZE/1048576))
			if [ $((EXISTING_SIZE/20)) -ne $((SWAP_SWAPFILE_SIZEMB/20)) ]; then
				echo Slightly annoying: $EXISTING_SIZE -ne $SWAP_SWAPFILE_SIZEMB
				CREATE_SWAP=yes
			fi
		else
			CREATE_SWAP=yes
		fi
		if [ "$CREATE_SWAP" = "yes" ]; then
			echo Creating nfs swapfile
			dd if=/dev/zero of=$MNTPNT/swapfile ibs=1048576 count=$SWAP_SWAPFILE_SIZEMB
			mkswap $MNTPNT/swapfile || die Failed to mkswap $MNTPNT/swapfile
		fi
		echo Activating swap
		swapon $MNTPNT/swapfile || die Failed to activate $MNTPNT/swapfile
		echo Activated swap
		;;
	nbd)
		modprobe nbd || exit
		nbd-client -d $SWAP_NBD_DEVICE
		echo Connecting NBD client $SWAP_NBD_HOST $SWAP_NBD_PORT $SWAP_NBD_DEVICE
		nbd-client $SWAP_NBD_HOST -swap $SWAP_NBD_PORT $SWAP_NBD_DEVICE || exit

		echo Disabling existing swap
		swapoff -a

		echo Formatting as swap
		mkswap $SWAP_NBD_DEVICE

		echo Activating swap
		swapon $SWAP_NBD_DEVICE || die Failed to activate NBD swap
		;;
	default)
		;;
	esac

	if [ "$SWAP_CONFIGURATION" != "default" ]; then
		echo Swap configuration
		swapon -s
	fi

	# Save bash arrays (marked as exported) to separate file. They are
	# read-in via common.sh in subshells. This quirk is req'd as bash
	# doesn't support export of arrays. Note that the file needs to be
	# updated whenever an array is modified after this point.
	# Currently required for:
	# - SHELLPACK_TEST_MOUNTS, TESTDISK_PARTITIONS, SHELLPACK_DATA_DIRS
	declare -p | grep "\-ax" > $SCRIPTDIR/bash_arrays

	export SHELLPACK_LOGFILE="$SHELLPACK_LOG/tests-timestamp"
	export SHELLPACK_SYSSTATEFILE="$SHELLPACK_LOG/tests-sysstate"
	activity_log "run-mmtests: Iteration $((MMTEST_ITERATION+1)) start"

	start_numad
	start_tuned

	EXIT_CODE=$SHELLPACK_SUCCESS

	# Run tests in single mode
	rm -f $SHELLPACK_LOGFILE $SHELLPACK_SYSSTATEFILE
	teststate_log "start :: `date +%s`"
	if [ "$RAID_CREATE_END" != "" ]; then
		teststate_log "raid-create :: $((RAID_CREATE_END-RAID_CREATE_START))"
	fi
	sysstate_log_basic_info
	teststate_log "boot :: $CURRENT_BOOT/$SEGMENT_BOOTS $BOOT_ID"
	collect_hardware_info
	collect_kernel_info
	collect_sysconfig_info

	for TEST in $MMTESTS; do
		export CURRENT_TEST=$TEST
		# Configure transparent hugepage support as configured
		reset_transhuge

		if [ "$SERVER_MODE" != "yes" ]; then
			# Run installation-only steps
			echo Installing test $TEST
			export INSTALL_ONLY=yes
			./bin/run-single-test.sh $TEST ${RUNNAME}
			if [ $? -ne 0 ]; then
				die "Installation step failed for $TEST"
			fi
			unset INSTALL_ONLY
		fi

		# Run the test
		echo Starting test $TEST
		teststate_log "test begin :: $TEST `date +%s`"
		activity_log "run-mmtests: test start :: $TEST `date +%s`"

		# Record some basic information at start of test
		sysstate_log_proc_files "start"
		if [ -e /proc/lock_stat ]; then
			echo 0 > /proc/lock_stat
		fi
		if [ "`cat /proc/sys/kernel/stack_tracer_enabled 2> /dev/null`" = "1" ]; then
			sysstate_log "file start :: /sys/kernel/debug/tracing/stack_trace"
			sysstate_log "`cat /sys/kernel/debug/tracing/stack_trace`"
		fi
		RUNNING_TEST=$TEST

		# Set CPU idle latency limits
		CSTATE_PID=
		if [ "$CPUIDLE_CSTATE" != "" ]; then
			$EXPECT_UNBUFFER set-cstate-latency.pl --cstate $CPUIDLE_CSTATE &
			CSTATE_PID=$!
		fi
		if [ "$CPUIDLE_LATENCY" != "" ]; then
			$EXPECT_UNBUFFER set-cstate-latency.pl --latency $CPUIDLE_LATENCY &
			CSTATE_PID=$!
		fi
		if [ "$CPUIDLE_INDEX" != "" ]; then
			$EXPECT_UNBUFFER set-cstate-latency.pl --index $CPUIDLE_INDEX &
			CSTATE_PID=$!
		fi
		if [ "$CSTATE_PID" != "" ]; then
			ps -p $CSTATE_PID
			if [ $? -ne 0 ]; then
				die "CPU Cstate latency script is not running"
			fi
		fi

		# Run single test
		sync
		wait_server_ready
		start_monitors

		mmtests_wait_token "test_do"

		if [ "$SERVER_MODE" = "yes" ]; then
			server_mode_wait_test
		else
			setup_cgroups
			export cg_tasks=${CGROUP_TASKS[@]}
			if [ ${#CGROUP_TASKS[@]} -gt 0 ]; then
				bash -c "for i in $cg_tasks; do echo \$$ > \${i}; done &&
					/usr/bin/time -f \"time :: $TEST %U user %S system %e elapsed\" \
					-o $SHELLPACK_LOG/timestamp ./bin/run-single-test.sh $TEST ${RUNNAME}"
			else
				/usr/bin/time -f "time :: $TEST %U user %S system %e elapsed" -o $SHELLPACK_LOG/timestamp \
					./bin/run-single-test.sh $TEST ${RUNNAME}
			fi
			EXIT_CODE=$?
		fi

		sync
		stop_monitors
		signal_server_done

		mmtests_wait_token "test_done"

		# Kill CPU idle limited
		if [ -e /tmp/mmtests-cstate.pid ]; then
			kill -INT `cat /tmp/mmtests-cstate.pid`
			sleep 2
			if [ -e /tmp/mmtests-cstate.pid ]; then
				kill -9 `cat /tmp/mmtests-cstate.pid`
			fi
		fi

		# Record some basic information at end of test
		sysstate_log_proc_files "end"
		if [ "`cat /proc/sys/kernel/stack_tracer_enabled 2> /dev/null`" = "1" ]; then
			sysstate_log "file end :: /sys/kernel/debug/tracing/stack_trace"
			sysstate_log "`cat /sys/kernel/debug/tracing/stack_trace`"
		fi
		if [ -e /proc/lock_stat ]; then
			sysstate_log "file end :: /proc/lock_stat"
			sysstate_log "`cat /proc/lock_stat`"
		fi

		# Mark the finish of the test
		echo test exit :: $TEST $EXIT_CODE
		activity_log "run-mmtests: test end :: $TEST `date +%s` $EXIT_CODE"
		teststate_log "test end :: $TEST `date +%s` $EXIT_CODE"
		if [ -e $SHELLPACK_LOG/timestamp ]; then
			teststate_log "`cat $SHELLPACK_LOG/timestamp`"
			rm $SHELLPACK_LOG/timestamp
		fi

		# Reset some parameters in case tests are sloppy
		hugeadm --pool-pages-min DEFAULT:0 2> /dev/null
		if [ "`lsmod | grep oprofile`" != "" ]; then
			opcontrol --stop   > /dev/null 2> /dev/null
			opcontrol --deinit > /dev/null 2> /dev/null
		fi

		if [ "$SERVER_MODE" = "yes" -a "$INTERRUPT_COUNT" -gt 0 ]; then
			break
		fi

	done
	teststate_log "finish :: `date +%s`"

	if [ -e /sys/kernel/debug/sched/preempt ]; then
		cat /sys/kernel/debug/sched/preempt > $SHELLPACK_LOG/preempt-dynamic
	fi

	if [ -e /sys/kernel/security/lsm ]; then
		cat /sys/kernel/security/lsm > $SHELLPACK_LOG/security-lsm
	fi

	dmesg > $SHELLPACK_LOG/dmesg
	gzip -f $SHELLPACK_LOG/dmesg
	journalctl -k 2>/dev/null > $SHELLPACK_LOG/journalctl-kernel
	gzip -f $SHELLPACK_LOG/journalctl-kernel
	cp /etc/os-release $SHELLPACK_LOG/

	shutdown_numad
	shutdown_tuned

	activity_log "run-mmtests: Iteration $((MMTEST_ITERATION+1)) end"
	echo Cleaning up

	if [ "$RUN_MONITOR" = "yes" ]; then
		for STRAY in `ps auxw | grep watch- | grep unbuffer | awk '{print $2}'`; do
			echo o Killing stray monitor $STRAY
			kill -9 $STRAY
		done
	fi

	if [ "$MEMCG_SIZE" != "" ]; then
		echo $$ >/cgroups/tasks
		rmdir /cgroups/[0-9]*
		umount /cgroups
	fi

	# Unconfigure swap
	case $SWAP_CONFIGURATION in
	partitions | swapfile)
		swapoff -a
		;;
	NFS)
		swapoff -a
		umount $SWAP_NFS_MOUNT
		;;
	nbd)
		swapoff -a
		nbd-client -d $SWAP_NBD_DEVICE
		;;
	default)
		;;
	esac

	# Unmount test disks
	if [ "$NOMOUNT" != "true" ]; then
		umount_filesystems
	fi

	destroy_testdisk
	gzip -f $SHELLPACK_SYSSTATEFILE
done

finish_server_run

call_user_hooks end

mmtests_wait_token "mmtests_end"

if [ "$EXPANDED_VMLINUX" = "yes" ]; then
	echo Recompressing vmlinux
	gzip /boot/vmlinux-`uname -r`
fi

if [ "$FORCE_PERFORMANCE_SETUP" = "yes" ]; then
	restore_performance_setup $FORCE_PERFORMANCE_SCALINGGOV_BASE $FORCE_PERFORMANCE_NOTURBO_BASE
fi


if [ "$MMTESTS_FORCE_DATE" != "" ]; then
	MMTESTS_FORCE_DATE_END=`date +%s`
	OFFSET=$((MMTESTS_FORCE_DATE_END-MMTESTS_FORCE_DATE_START))
	date -s "$(echo $((MMTESTS_FORCE_DATE_BASE+OFFSET)) | awk '{print strftime("%c", $0)}')"
	echo Restoring after forced date update: `date`
	killall -CONT ntpd
fi

mmtests_activity_log "run-mmtests: Boot $CURRENT_BOOT/$SEGMENT_BOOTS end"
if [ "$INTERRUPT_COUNT" -eq 0 -a $END_ITERATION -lt $MMTEST_ITERATIONS ]; then
	mmtests_activity_log "reboot-request :: boot $((CURRENT_BOOT + 1))/$MMTEST_BOOTS iteration $((END_ITERATION + 1))/$MMTEST_ITERATIONS"
	CONTINUE_CMD="./run-mmtests.sh --continue"
	for ARG in "${ORIG_ARGS[@]}"; do
		[ "$ARG" = "--continue" ] && continue
		CONTINUE_CMD+=" $(printf '%q' "$ARG")"
	done
	echo
	echo "MMTEST_BOOTS: iterations $((START_ITERATION + 1))-$END_ITERATION of $MMTEST_ITERATIONS complete (boot $CURRENT_BOOT/$MMTEST_BOOTS)."
	echo "Reboot the machine and then run:"
	echo "  cd $SCRIPTDIR && $CONTINUE_CMD"
	exit $EXIT_CODE
fi

activity_log "run-mmtests: End"
mmtests_activity_log "status :: $EXIT_CODE"
exit $EXIT_CODE

: <<=cut
=pod

=head1 NAME

run-mmtests.sh - Install and execute a set of tests as specified by a configuration file

=head1 SYNOPSIS

run-mmtests B<[options]> test-name

 Options:
 -m, --run-monitors	Run with monitors enabled as specified by the configuration
 -n, --no-monitor	Only execute the benchmark, do not monitor it
 -p, --performance	Set the performance cpufreq governor before starting
 -c, --config		Configuration file to read (default: config)
 -b, --build-only	Only build the benchmark, do not execute it
     --mount-only	Only mount test disk
     --no-mount		Don't mount test disk
     --server-mode	Run as the server side of a client/server benchmark (started by the client)
     --continue		Continue a run interrupted by a reboot requested due to MMTEST_BOOTS
     --ignore-boots	Ignore MMTEST_BOOTS, run all iterations in a single boot
 -h, --help		Print this help

=head1 DESCRIPTION

B<run-mmtests.sh> is for test installation and execution. If monitors
are enabled, they start monitoring after the benchmark has been installed
and configured.

When REMOTE_SERVER_HOST is set, run-mmtests.sh starts run-mmtests.sh
--server-mode on the server, which prepares the server and runs monitors
for every test while the client runs the benchmark. The --server-mode
option is not meant to be used directly.

When MMTEST_BOOTS is set in the configuration, MMTests can spread the
requested MMTEST_ITERATIONS over several machine boots. At each boot
boundary, execution pauses and records a reboot-request in the activity log.
After rebooting the machine, the run can be resumed using the --continue
option with the same arguments. Alternatively, --ignore-boots can be used to
force all iterations to run in a single boot.

The B<test-name> can be anything and only specifies the name of the
directory under B<work/log> so uniquely identify the test. An obvious
example is using the kernel name or the name of a patch. It could also
be based on changing userspace packages, the benchmark configuration,
system tuning or different machine names.

The work/log/test-name directory will have all the raw logs of the
benchmark itself, any monitoring and some basic information about the
machine configuration for offline analysis.

=head1 EXAMPLE

$ ./bin/autogen-configs

$ ./run-mmtests.sh --no-monitor --config configs/config-pagealloc-performance 5.8-vanilla

$ ./run-mmtests.sh --no-monitor --config configs/config-pagealloc-performance 5.9-vanilla

=head1 AUTHOR

B<Mel Gorman <mgorman@techsingularity.net>>

=head1 REPORTING BUGS

Report bugs to the author.
