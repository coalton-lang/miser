#!/bin/sh
# check-executables.sh -- Save and check executables without SBCL.
#
#   sh tools/check-executables.sh
#       From build/miser-vm and build/miser.mir, make the miser executable,
#       build/miser, check it, and save build/hello from it at level 3.
#       Use build/miser-test to check that both images map without copying.
#   sh tools/check-executables.sh cross HOST
#       Save one portable world on HOST (Linux, macOS, or Windows).
#       Use the release build tool to package it with each VM from
#       build/vm-NAME/, writing the executables to build/saved/.
#   sh tools/check-executables.sh run NAME
#       Run each program in build/saved/ for the platform NAME, and on
#       macOS verify its code signature.
#
# Run from the repository's directory. On Windows, run under Git's sh.

set -eu

case "$(uname -s)" in
    MINGW* | MSYS* | CYGWIN*) exe=.exe ;;
    *) exe= ;;
esac

# The output of a program, without the carriage returns of Windows.
output() {
    "$@" | tr -d '\r'
}

expect() {
    if [ "$1" != "$2" ]; then
        echo "check-executables: expected '$2' but got '$1'" >&2
        exit 1
    fi
}

size() {
    wc -c < "$1" | tr -d ' '
}

case "${1-}" in
    "")
        ./build/miser-vm$exe build/miser.mir tools/build-executable.lisp \
            build/miser$exe build/miser.mir build/miser-vm$exe
        ./build/miser-test$exe mapped build/miser$exe
        output ./build/miser$exe --version
        expect "$(printf '(* 6 7)\n' | output ./build/miser$exe)" 42
        expect "$(printf '(+ 1 2)\n' | output ./build/miser$exe build/miser.mir)" 3
        ./build/miser$exe -e '(defun main () (write-line "Hello, world!"))' \
            -e '(miser-exe:save-executable "build/hello" :toplevel (quote main) :level 3)'
        ./build/miser-test$exe mapped build/hello$exe
        expect "$(output ./build/hello$exe)" "Hello, world!"
        line="| $(uname -s) $(uname -m) | $(size build/miser-vm$exe) | $(size build/miser$exe) | $(size build/hello$exe) |"
        echo "$line"
        if [ -n "${GITHUB_STEP_SUMMARY-}" ]; then
            {
                echo "| Platform | Bare VM | miser | Stripped hello |"
                echo "|---|---:|---:|---:|"
                echo "$line"
            } >> "$GITHUB_STEP_SUMMARY"
        fi
        ;;
    cross)
        case "$2" in
            Linux) host=linux-x64-glibc ;;
            macOS) host=macos-arm64 ;;
            Windows) host=windows-x64-static ;;
            *) echo "check-executables: unknown host $2" >&2; exit 1 ;;
        esac
        mkdir -p build/saved
        host_vm=./build/vm-$host/miser-vm$exe
        chmod +x "$host_vm"
        "$host_vm" build/world/miser.mir -e "(defun main () (write-line \"Hello from $2!\"))" \
            -e '(miser-exe:save-the-world "build/hello.mir" :toplevel (quote main) :level 3 :exit t)'
        for directory in build/vm-*; do
            name=${directory#build/vm-}
            vm=$(ls "$directory"/miser-vm*)
            case "$vm" in
                *.exe) file=build/saved/hello-from-$2-for-$name.exe ;;
                *) file=build/saved/hello-from-$2-for-$name ;;
            esac
            "$host_vm" build/world/miser.mir tools/build-executable.lisp \
                "$file" build/hello.mir "$vm"
            echo "saved $file, $(size "$file") bytes"
        done
        ;;
    run)
        found=
        for file in build/saved/hello-from-*-for-"$2" build/saved/hello-from-*-for-"$2".exe; do
            if [ ! -f "$file" ]; then continue; fi
            found=yes
            chmod +x "$file"
            if [ "$(uname -s)" = Darwin ]; then
                codesign --verify --strict --verbose=2 "$file"
            fi
            from=${file#build/saved/hello-from-}
            expect "$(output "$file")" "Hello from ${from%%-for-*}!"
            echo "ran $file"
        done
        if [ -z "$found" ]; then
            echo "check-executables: nothing was saved for $2" >&2
            exit 1
        fi
        ;;
    *)
        echo "usage: check-executables.sh [cross HOST | run NAME]" >&2
        exit 1
        ;;
esac
