#!/bin/zsh
# Scratch, never committed: the made-up Mac "studio" for the App Store pictures, on this Mac's loopback only.
#   start.sh DIR | stop DIR
# SSH on 127.0.0.1:2222 (macOS's own sshd run as you, keys only from DIR/authorized_keys, as remote-test-servers.sh),
# whose shells start in a made-up home, DIR/Users/alex, with its own prompt; the screen on 127.0.0.1:5959; a stand-in
# helper with the studio sample's status on 127.0.0.1:4796.
set -eu
action=$1
dir=${2:A}
case $action in
start)
    home=$dir/Users/alex
    rm -rf $dir/Users $dir/zdot
    mkdir -p $home/{Desktop,Documents,Movies,Music,Pictures} $home/Projects/photo-site/{photos,scripts} $dir/zdot
    print -l "# Notes" "" "- Renew the domain in March" "- **Back up** the photo library before the trip" > $home/notes.md
    print -l "Ideas for the summer album" > $home/Documents/album-ideas.txt
    site=$home/Projects/photo-site
    print -l "<!doctype html>" "<title>Photos</title>" "<link rel=stylesheet href=style.css>" "<main id=gallery></main>" "<script type=module src=gallery.js></script>" > $site/index.html
    print -l "<!doctype html>" "<title>About</title>" > $site/about.html
    print -l "body { margin: 0; font: 17px system-ui; }" ".row { display: flex; gap: 8px; }" > $site/style.css
    cp $dir/gallery.js $site/gallery.js
    print -l "# Photo site" "" "Albums from home, as a small static site." > $site/README.md
    print -l "User-agent: *" "Allow: /" > $site/robots.txt
    print -l '#!/bin/sh' 'for f in photos/*.jpg; do sips -Z 1600 "$f" --out "public/$f"; done' > $site/scripts/resize.sh
    print -l '#!/bin/sh' 'sh scripts/resize.sh && cp -R *.html *.css *.js public/' > $site/build.sh
    print -l '{' '  "name": "photo-site",' '  "private": true' '}' > $site/package.json
    print -l "public/" ".DS_Store" > $site/.gitignore
    sips -Z 900 $dir/wall-blue.jpg --out $site/photos/lake.jpg > /dev/null
    sips -Z 700 $dir/wall-blue.jpg --out $site/photos/harbour.jpg > /dev/null
    (
        cd $site
        export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
        g() { git -c user.name=Alex -c user.email=alex@example.com -c commit.gpgsign=false "$@" }
        g init -q -b main
        n=0
        for message in "Start the photo site" "Add the gallery page" "Lay out photos in even rows" \
                       "Resize pictures for phones" "Add the summer album" "Fix captions on small screens"; do
            n=$((n + 1))
            export GIT_AUTHOR_DATE="2026-12-$((20 + n))T18:0$n:00" GIT_COMMITTER_DATE="2026-12-$((20 + n))T18:0$n:00"
            print "$message" >> .changes
            g add -A && g commit -q -m "$message"
        done
        rm .changes && g add -A && g commit -q --amend --no-edit
    )
    touch -t 202612291830 $home/notes.md; touch -t 202612220915 $home/Documents/album-ideas.txt
    # The shell: zsh reads ZDOTDIR, set by sshd, for a home and prompt of its own. Nothing of yours is read.
    cat > $dir/zdot/.zshenv <<ZSH
export HOME=$home
export CLICOLOR=1 LSCOLORS=ExGxFxdaCxDaDahbadacec GIT_PAGER=cat PAGER=cat LANG=en_US.UTF-8
ZSH
    cat > $dir/zdot/.zshrc <<'ZSH'
PROMPT='alex@studio %1~ %# '
unset RPROMPT
cd ~
ZSH
    print -l "[color]" "  ui = auto" "[core]" "  pager = cat" > $home/.gitconfig
    : > $dir/authorized_keys
    [[ -f $dir/host_ed25519 ]] || ssh-keygen -q -t ed25519 -N '' -f $dir/host_ed25519
    cat > $dir/sshd_config <<CONF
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
PrintMotd no
PrintLastLog no
SetEnv ZDOTDIR=$dir/zdot
Subsystem sftp /usr/libexec/sftp-server -d $home
CONF
    /usr/sbin/sshd -f $dir/sshd_config -E $dir/sshd.log
    ( cd $dir && nohup /usr/bin/python3 -I $dir/rfb.py $dir 5959 2560 1600 > $dir/rfb.out 2>&1 < /dev/null & echo $! > $dir/rfb.pid )
    ( cd $dir && nohup /usr/bin/python3 -I $dir/helper.py $dir 4796 > $dir/helper.out 2>&1 < /dev/null & echo $! > $dir/helper.pid )
    sleep 1
    print "ssh $(cat $dir/sshd.pid 2>/dev/null || print none) screen $(cat $dir/rfb.pid) helper $(cat $dir/helper.pid)"
    ;;
stop)
    for p in sshd rfb helper; do [[ -f $dir/$p.pid ]] && kill $(cat $dir/$p.pid) 2>/dev/null || true; rm -f $dir/$p.pid; done
    ;;
esac
