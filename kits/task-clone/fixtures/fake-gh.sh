#!/bin/sh
set -eu
fixture=${0%/*}
remote="$fixture/fixture.git"

git() {
    /usr/bin/env -i PATH=/usr/bin:/bin GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$fixture/gitconfig" \
        GIT_ALLOW_PROTOCOL=file /usr/bin/git "$@"
}

if [ "${0##*/}" = git ]; then
    git "$@"
    exit
fi

case "${1-} ${2-}" in
    'seed fixture')
        git config --global credential.https://github.com.helper '!gh auth git-credential'
        git init -b main "$fixture/source"
        printf '%s\n' 'Initial checkout' > "$fixture/source/README.md"
        git -C "$fixture/source" add README.md
        git -C "$fixture/source" -c user.name=Fixture -c user.email=fixture@localhost commit -m Seed
        git clone --bare "$fixture/source" "$remote"
        git -C "$remote" config uploadpack.allowFilter true
        ;;
    'auth status') ;;
    'api --paginate')
        [ "$3" = --include ] && [ "${4%%\?*}" = user/repos ] || exit 2
        /bin/cat <<'JSON'
[
    {"full_name":"owner/catalog","owner":{"login":"owner"},"name":"catalog","private":true,"archived":false,"fork":false,"default_branch":"main"},
    {"full_name":"moss/catalog-tools","owner":{"login":"moss"},"name":"catalog-tools","private":false,"archived":false,"fork":false,"default_branch":"trunk"},
    {"full_name":"reed/dashboard","owner":{"login":"reed"},"name":"dashboard","private":false,"archived":false,"fork":false,"default_branch":"main"}
]
JSON
        ;;
    'repo clone')
        case "$3" in owner/x|owner/catalog) ;; *) exit 2 ;; esac
        origin="https://github.com/$3.git"
        destination=$4
        shift 4
        [ "$1" = --no-upstream ] && [ "$2" = -- ] || exit 2
        shift 2
        local_remote="file://$remote"
        git clone "$@" "$local_remote" "$destination"
        git -C "$destination" config --local "url.$local_remote.insteadOf" "$origin"
        git -C "$destination" remote set-url origin "$origin"
        ;;
    *) exit 2 ;;
esac
