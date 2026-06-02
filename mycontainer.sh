#!/bin/bash

############################
# Default parameters
# If cpu quota is empty - no quota applied
############################
MEMORY_RAW="256M"
CPU_QUOTA=""


###########################
# Functions
###########################
help()
{
    echo "Usage: ./mycontainer.sh [OPTIONS] <command> [args...]"
    echo ""
    echo "Options:"
    echo "  -m <limit>   Memory limit (bytes, or suffix K/M/G). Default: 256M"
    echo "  -c <quota>   CPU quota as percent of one core (1-100). Default: none"
    echo "  -h           Help"
    echo ""
    echo "Examples:"
    echo "  sudo ./mycontainer.sh /bin/bash"
    echo "  sudo ./mycontainer.sh -m 128M /bin/bash"
    echo "  sudo ./mycontainer.sh -m 512M -c 50 /usr/bin/stress"
}

#----------------------------
# Convert to human-readable
# format to bytes
#----------------------------
convert_memory_to_bytes()
{
    HUMAN_READABLE="$1"

    # Get number value and measure
    NUMBER=$(echo "$HUMAN_READABLE" | sed 's/[KkMmGg]$//')

    SUFFIX=$(echo "$HUMAN_READABLE" | grep -o '[KkMmGg]$')
    SUFFIX=$(echo "$SUFFIX" | tr 'a-z' 'A-Z')

    if [ "$SUFFIX" = "K" ]
    then
        echo $(( NUMBER * 1024 ))
    elif [ "$SUFFIX" = "M" ]
    then
        echo $(( NUMBER * 1024 * 1024 ))
    elif [ "$SUFFIX" = "G" ]
    then
        echo $(( NUMBER * 1024 * 1024 * 1024 ))
    else
        # No suffix - treat as bytes
        echo "$NUMBER"
    fi
}

#----------------------------
# Check environment and avaliable tools
#----------------------------
check_env() {
    if [ "$(id -u)" -ne 0 ]
    then
        echo "Run program as root"
        exit 1
    fi

    if [ ! -x "$(command -v unshare)" ]
    then
        echo "'unshare' is not found"
        exit 1
    fi
}

#----------------------------
# Cgroup cleanup
#----------------------------
cleanup()
{
    # unset trigger to avoid refiring
    trap - EXIT INT TERM ERR

    echo ""
    echo "['$CGROUP_NAME'] Cleaning up..."

    # Kill cgroup processes
    if [ -f "$CGROUP_PATH/cgroup.procs" ]
    then
        for pid in $(cat "$CGROUP_PATH/cgroup.procs" 2>/dev/null)
        do
            kill -9 "$pid" 2>/dev/null
        done
    fi

    sleep 0.2

    rmdir "$CGROUP_PATH" 2>/dev/null
    if [ "$?" -eq 0 ]
    then
        echo "['$CGROUP_NAME'] Cgroup removed: $CGROUP_PATH"
    else
        echo "['$CGROUP_NAME'] Could not remove $CGROUP_PATH"
    fi
}

#########################
# Args parsing
#########################
while getopts "m:c:h" OPTION
do
    if [ "$OPTION" = "m" ]
    then
        MEMORY_RAW="$OPTARG"

    elif [ "$OPTION" = "c" ]
    then
        CPU_QUOTA="$OPTARG"

    elif [ "$OPTION" = "h" ]
    then
        help
        exit 0

    elif [ "$OPTION" = "?" ]
    then
        help
        exit 1
    fi
done

# Shift past all the options getopts consumed
shift $(( OPTIND - 1 ))

# Check if there's command left after parsing args
if [ "$#" -lt 1 ]
then
    echo "No command provided to run"
    help
    exit 1
fi

###################
# Args validation
###################
MEMORY_VALID=$(echo "$MEMORY_RAW" | grep -E '^[0-9]+[KkMmGg]?$')
if [ -z "$MEMORY_VALID" ]
then
    echo "Invalid memory value '$MEMORY_RAW'"
    echo "Use a number with optional suffix: K, M, or G. Example: 256M"
    exit 1
fi

# Validate CPU quota: must be a number between 1 and 100
if [ -n "$CPU_QUOTA" ]
then
    CPU_VALID=$(echo "$CPU_QUOTA" | grep -E '^[0-9]+$')
    if [ -z "$CPU_VALID" ]
    then
        echo "Invalid CPU quota '$CPU_QUOTA'. Must be integer"
        exit 1
    fi

    if [ "$CPU_QUOTA" -lt 1 ] || [ "$CPU_QUOTA" -gt 100 ]
    then
        echo "CPU quota must be between 1 and 100"
        exit 1
    fi
fi

#################
# Prepare args
#################
CGROUP_NAME="mycontainer_$$"
CGROUP_V2_ROOT="/sys/fs/cgroup"
CGROUP_PATH="$CGROUP_V2_ROOT/$CGROUP_NAME"

# Convert the memory value to plain bytes now that we know it is valid
MEMORY_LIMIT=$(convert_memory_to_bytes "$MEMORY_RAW")
echo $(convert_memory_to_bytes "$MEMORY_RAW")
# CPU_QUOTA already set

check_env

echo "['$CGROUP_NAME'] Command   : $*"
echo "['$CGROUP_NAME'] Memory    : $MEMORY_RAW  ($MEMORY_LIMIT bytes)"
if [ -n "$CPU_QUOTA" ]
then
    echo "['$CGROUP_NAME'] CPU quota : ${CPU_QUOTA}% of one core"
else
    echo "['$CGROUP_NAME'] CPU quota : unlimited"
fi
echo "['$CGROUP_NAME'] Namespaces: PID, UTS, NET, MNT"
echo "---"

############################
# Setup cgroup 
############################

# Run cleanup on exit or error
trap cleanup EXIT INT TERM ERR

#---------------------------
# Create dir
#---------------------------
mkdir "$CGROUP_PATH"
if [ "$?" -ne 0 ]
then
    echo "Error: could not create cgroup at $CGROUP_PATH"
    exit 1
fi


#---------------------------
# Set memory limit
#---------------------------
echo "+memory" > "$CGROUP_V2_ROOT/cgroup.subtree_control" 2>/dev/null
echo "$MEMORY_LIMIT" > "$CGROUP_PATH/memory.max"
if [ "$?" -ne 0 ]
then
    echo "['$CGROUP_NAME'] Could not write memory.max. Continuing without memory limit"
else
    echo "['$CGROUP_NAME'] Memory limit applied"
fi

#---------------------------
# Set cpu quota
#---------------------------
if [ -n "$CPU_QUOTA" ]
then
    # Period as 100 ms
    CPU_PERIOD=100000
    # quota = (CPU_QUOTA / 100) * period 
    CPU_QUOTA_US=$(( CPU_PERIOD * CPU_QUOTA / 100 ))

    echo "+cpu" > "$CGROUP_V2_ROOT/cgroup.subtree_control" 2>/dev/null
    echo "$CPU_QUOTA_US $CPU_PERIOD" > "$CGROUP_PATH/cpu.max"
    if [ "$?" -ne 0 ]
    then
        echo "['$CGROUP_NAME'] Could not write cpu.max. Continuing without CPU limit"
    else
        echo "['$CGROUP_NAME'] CPU quota set as ${CPU_QUOTA_US}us / ${CPU_PERIOD}us "
    fi
fi


###########################
# Run unshare
###########################
echo "---"

unshare --fork --pid --mount --mount-proc --uts --net --kill-child \
    /bin/bash -c '
        echo $$ > "'"$CGROUP_PATH"'/cgroup.procs"
        hostname "mycontainer-$$" 2>/dev/null

        exec '"$@"'
    '

EXIT_CODE="$?"

echo "---"
echo "[mycontainer] Command exited with code: $EXIT_CODE"

# trap fires cleanup() here automatically
exit "$EXIT_CODE"
