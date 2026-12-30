#!/bin/bash
# Tests the app's camera code against fake_camera.py. macOS only; needs sudo.
cd "$(dirname "$0")/.."
hash=$(python3 -c 'import random,hashlib;print(hashlib.sha256(b"\xff\xd8"+random.Random(1).randbytes(3_499_998)).hexdigest())')
mkdir -p build
swiftc -O Sources/PTP.swift Sources/CameraClient.swift Tests/main.swift -o build/visit || exit 1
failed=0

visit() {  # program, required (1) or for comparison (0), camera options
  local program=$1 required=$2; shift 2
  sudo python3 Tests/fake_camera.py "$@" > build/camera.log 2>&1 &
  sleep 2
  perl -e 'alarm 240; exec @ARGV' "$program" "$hash" > build/visit.log 2>&1
  local code=$?
  sudo pkill -f fake_camera.py; wait 2>/dev/null
  local text="$(basename "$program") [$*] exit $code: $(tr '\n' ' ' < build/visit.log)"
  echo "$text"; cat build/camera.log
  text+=" | $(grep -c 'closed properly' build/camera.log) proper closes; $(grep -m1 SYN build/camera.log)$(grep -A3 Traceback build/camera.log | tr '\n' ' ')"
  if [ $code != 0 ] && [ $required = 1 ]; then failed=1; echo "::error::$text"; else echo "::notice::$text"; fi
}

if [ "$1" = compare ]; then  # earlier versions, for the record
  sw_vers
  for commit in a10b8dd 7a940b7; do
    mkdir -p build/$commit
    for f in PTP CameraClient; do git show $commit:Sources/$f.swift | grep -v requiredInterfaceType > build/$commit/$f.swift; done
    swiftc -O build/$commit/*.swift Tests/main.swift -o build/visit-$commit || exit 1
    for options in "--window 1" "--window 3" "--stale 40"; do visit build/visit-$commit 0 $options; done
  done
  exit 0
fi

visit build/visit 1 --window 1
visit build/visit 1 --window 3
visit build/visit 1 --window 4 --loss 0.01
visit build/visit 1 --stale 60 --quick-close
visit build/visit 1 --no-partial
visit build/visit 1 --fail-over 100000
visit build/visit 1 --stall-at 1500000 --stale 10
exit $failed
