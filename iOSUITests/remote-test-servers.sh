#!/bin/zsh
# Stand-ins for a Mac's Remote Login and Screen Sharing, for testRemoteAccess, on this Mac's loopback only:
#
#   iOSUITests/remote-test-servers.sh start DIR     # SSH on 127.0.0.1:2222, the screen on 127.0.0.1:5959
#   iOSUITests/remote-test-servers.sh stop DIR
#
# The SSH server is macOS's own sshd, run as you, not as root, from a config in DIR: it takes keys only, from
# DIR/authorized_keys (which the test fills with the simulator's key), lets in only you, and starts the files in
# DIR/home. Nothing of the Mac's own sshd, Remote Login or ~/.ssh is used or changed. The screen is rfb-stand-in.py.
set -eu
action=$1
dir=${2:A}
here=${0:A:h}

case $action in
start)
    mkdir -p $dir/home/Folder
    print "A file to open in Quick Look." > $dir/home/hello.txt
    print "Inside a folder." > $dir/home/Folder/inside.txt
    : > $dir/authorized_keys
    [[ -f $dir/host_ed25519 ]] || ssh-keygen -q -t ed25519 -N '' -f $dir/host_ed25519
    cat > $dir/sshd_config <<EOF
ListenAddress 127.0.0.1:2222
HostKey $dir/host_ed25519
PidFile $dir/sshd.pid
AuthorizedKeysFile $dir/authorized_keys
AllowUsers $USER
LogLevel VERBOSE
PerSourcePenalties no
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
StrictModes no
Subsystem sftp /usr/libexec/sftp-server -d $dir/home
EOF
    /usr/sbin/sshd -f $dir/sshd_config -E $dir/sshd.log
    ( cd $dir && nohup /usr/bin/python3 -I $here/rfb-stand-in.py 5959 $dir/screen.log > $dir/rfb.out 2>&1 < /dev/null & echo $! > $dir/rfb.pid )
    sleep 1
    print "ssh: $(cat $dir/sshd.pid 2>/dev/null || print 'did not start, see sshd.log'), screen: $(cat $dir/rfb.pid)"
    ;;
stop)
    [[ -f $dir/sshd.pid ]] && kill $(cat $dir/sshd.pid) 2>/dev/null || true
    [[ -f $dir/rfb.pid ]] && kill $(cat $dir/rfb.pid) 2>/dev/null || true
    rm -f $dir/sshd.pid $dir/rfb.pid
    ;;
esac
