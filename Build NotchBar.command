#!/bin/bash
cd "$(dirname "$0")"
chmod +x build.sh
./build.sh > build.log 2>&1
echo "exit=$?" >> build.log
cat build.log
echo "=== DONE ==="
