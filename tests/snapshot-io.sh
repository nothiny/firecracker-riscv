#!/bin/sh
# Streamed to the four-vCPU guest by phase7-autorun.sh for a busy snapshot.
# Keep the writer alive across pause and restore. The reference is in tmpfs.
cat > /tmp/writer.sh <<'WRITER'
set -eu
i=0
while [ ! -e /tmp/stop-writer ]; do
  dd if=/tmp/reference of=/root/writer.bin bs=4096 conv=fsync 2>/dev/null
  i=$((i + 1))
  if [ "$i" -eq 1 ]; then echo "WRITER_""ACTIVE"; fi
done
echo "WRITES=$i"
WRITER
sh /tmp/writer.sh &
writer=$!
