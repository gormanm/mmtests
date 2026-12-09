#!/bin/bash
# This is used specifically for executing shellpack files directly. This
# should almost never be executed by a user directly. It is intended for
# use by a client machine controlling a server
set ${MMTESTS_SH_DEBUG:-+x}

DIRNAME=`dirname $0`
export SCRIPTDIR=`cd "$DIRNAME/.." && pwd`
P="config-wrap"
. $SCRIPTDIR/shellpacks/common.sh
. $SCRIPTDIR/shellpacks/common-config.sh

if [ "$MMTESTS" = "" ]; then
	. $SCRIPTDIR/config
fi

# Make user monitor hooks and the current test log directory of a
# run-mmtests.sh --server-mode run available to the server side of benchmarks
. $SCRIPTDIR/shellpacks/user-hooks.sh
export_user_hooks > /dev/null
if [ -e $MMTESTS_SERVER_CTL/current ]; then
	. $MMTESTS_SERVER_CTL/current
fi

mkdir -p $SHELLPACK_LOG_BASE
mkdir -p $SHELLPACK_TEST_MOUNT
mkdir -p $SHELLPACK_SOURCES
eval $@
